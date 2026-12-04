import AgentCore
import AppKit
import ImageIO
import UniformTypeIdentifiers

/// A draft owns bytes, never a client filesystem path, and survives failed sends.
struct AgentDraftAttachment: Identifiable, @unchecked Sendable {
    let id: String
    let name: String
    let mimeType: String
    let data: Data
    let thumbnail: NSImage?
    /// The size shown for it: its bytes, or a queued prompt's attachment the server holds.
    let byteCount: Int

    init(id: String = UUID().uuidString, name: String, mimeType: String, data: Data, thumbnail: NSImage? = nil, byteCount: Int? = nil) {
        self.id = id
        self.name = name
        self.mimeType = mimeType
        self.data = data
        self.thumbnail = thumbnail
        self.byteCount = byteCount ?? data.count
    }
}

/// What an import found: attachments ready for the draft, and images too large for the
/// transport budget that an optimized copy might fit.
struct AgentAttachmentIntake: Sendable {
    var attachments: [AgentDraftAttachment] = []
    var oversizedImages: [AgentOversizedImage] = []
}

/// An image over the attachment budget, kept by reference until the user chooses to optimize it.
struct AgentOversizedImage: Sendable, Equatable {
    enum Source: Sendable, Equatable { case file(URL), data(Data) }
    var name: String
    var source: Source
    var byteCount: Int
}

enum AgentAttachmentImportError: LocalizedError {
    case notRegularFile(String), tooLarge(String), tooManyFiles, batchTooLarge, invalidImage

    var errorDescription: String? {
        switch self {
        case .notRegularFile(let name): return "\(name) is not a regular file. Choose files rather than folders or aliases."
        case .tooLarge(let name): return "\(name) exceeds the attachment size limit (8 MiB)."
        case .tooManyFiles: return "Attach at most 10 files at a time."
        case .batchTooLarge: return "Attachments must total no more than 8 MiB at a time."
        case .invalidImage: return "This image could not be read. Try exporting it as PNG or JPEG."
        }
    }
}

enum AgentAttachmentImporter {
    static let maximumFileSize = AgentChatAttachment.maxFileBytes
    static let maximumBatchSize = AgentChatAttachment.maxTotalBytes
    static let maximumFileCount = AgentChatAttachment.maxCount

    /// Atomic import, bounded even if a file grows after its metadata was checked.
    static func load(urls: [URL], maximumFileSize: Int = maximumFileSize) async throws -> [AgentDraftAttachment] {
        try await intake(urls: urls, maximumFileSize: maximumFileSize, deferOversizedImages: false).attachments
    }

    /// Like `load`, but an image whose file is over the size limit is set aside, unread,
    /// for the user to choose an optimized copy instead of failing the whole import.
    static func intake(urls: [URL], maximumFileSize: Int = maximumFileSize,
                       deferOversizedImages: Bool = true) async throws -> AgentAttachmentIntake {
        guard urls.count <= maximumFileCount else { throw AgentAttachmentImportError.tooManyFiles }
        guard maximumFileSize > 0 else { throw AgentAttachmentImportError.batchTooLarge }
        let worker = Task.detached(priority: .userInitiated) {
            var attachments: [AgentDraftAttachment] = []
            var oversized: [AgentOversizedImage] = []
            var total = 0
            for url in urls {
                try Task.checkCancellation()
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let name = url.lastPathComponent
                guard url.isFileURL else { throw AgentAttachmentImportError.notRegularFile(name) }
                let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentTypeKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true else {
                    throw AgentAttachmentImportError.notRegularFile(name)
                }
                let declaredType = info.contentType ?? UTType(filenameExtension: url.pathExtension)
                if (info.fileSize ?? 0) > maximumFileSize, deferOversizedImages, declaredType?.conforms(to: .image) == true {
                    oversized.append(AgentOversizedImage(name: name, source: .file(url), byteCount: info.fileSize ?? 0))
                    continue
                }
                guard (info.fileSize ?? 0) <= maximumFileSize else { throw AgentAttachmentImportError.tooLarge(name) }
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                var data = Data()
                while true {
                    try Task.checkCancellation()
                    let chunk = try handle.read(upToCount: min(64 * 1024, maximumFileSize - data.count + 1)) ?? Data()
                    if chunk.isEmpty { break }
                    guard data.count + chunk.count <= maximumFileSize else { throw AgentAttachmentImportError.tooLarge(name) }
                    data.append(chunk)
                }
                let type = info.contentType ?? UTType(filenameExtension: url.pathExtension)
                let attachment = try prepare(data: data, name: name, type: type, limit: maximumFileSize)
                total += attachment.data.count
                guard total <= maximumBatchSize else { throw AgentAttachmentImportError.batchTooLarge }
                attachments.append(attachment)
            }
            return AgentAttachmentIntake(attachments: attachments, oversizedImages: oversized)
        }
        return try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
    }

    /// Invoke off-main for clipboard images; normalization can decode image data.
    static func fromImage(data: Data, mimeType: String) throws -> AgentDraftAttachment {
        guard data.count <= maximumFileSize else { throw AgentAttachmentImportError.tooLarge("Pasted image") }
        guard let type = UTType(mimeType: mimeType), type.conforms(to: .image) else {
            throw AgentAttachmentImportError.invalidImage
        }
        return try prepare(data: data, name: "Pasted image.\(type.preferredFilenameExtension ?? "png")", type: type, limit: maximumFileSize)
    }

    /// Lazy popover preview: no full-resolution decode or larger draft cache.
    /// Like draft thumbnails, the immutable image is handed to the main actor
    /// only after the background worker has finished constructing it.
    /// The largest encoded image a preview decodes: attachments are smaller, assistant
    /// Markdown media may reach this bound.
    static let maximumPreviewBytes = max(AgentChatAttachment.maxPayloadBytes, 16 * 1024 * 1024)

    static func previewImage(data: Data, pixels: Int = 1200) async -> NSImage? {
        guard !data.isEmpty, data.count <= maximumPreviewBytes else { return nil }
        let worker = Task.detached(priority: .userInitiated) { () -> PreviewImage? in
            guard !Task.isCancelled,
                  let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
            // NSImageView plays GIF bitmap representations directly. Keep the
            // original frames and timing instead of flattening to frame zero.
            // Bound native decoder allocation independently of compressed size.
            if CGImageSourceGetType(source) as String? == UTType.gif.identifier,
               CGImageSourceGetCount(source) > 1,
               let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
               let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
               width.doubleValue > 0, height.doubleValue > 0,
               width.doubleValue * height.doubleValue * Double(CGImageSourceGetCount(source)) <= 16_777_216,
               let bitmap = NSBitmapImageRep(data: data),
               (bitmap.value(forProperty: .frameCount) as? NSNumber)?.intValue ?? 0 > 1 {
                guard !Task.isCancelled else { return nil }
                let image = NSImage(size: NSSize(width: width.doubleValue, height: height.doubleValue))
                image.addRepresentation(bitmap)
                return PreviewImage(image: image)
            }
            guard let image = makeThumbnail(source, pixels: pixels), !Task.isCancelled else { return nil }
            return PreviewImage(image: NSImage(cgImage: image, size: NSSize(width: CGFloat(image.width), height: CGFloat(image.height))))
        }
        return await withTaskCancellationHandler(operation: { await worker.value?.image }, onCancel: { worker.cancel() })
    }

    private struct PreviewImage: @unchecked Sendable {
        let image: NSImage
    }

    private static func prepare(data: Data, name: String, type: UTType?, limit: Int) throws -> AgentDraftAttachment {
        var bytes = data
        var filename = name
        var mime = type?.preferredMIMEType ?? "application/octet-stream"
        var thumbnail: NSImage?
        if type?.conforms(to: .image) == true {
            guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
                throw AgentAttachmentImportError.invalidImage
            }
            let actualType = (CGImageSourceGetType(source) as String?).flatMap { UTType($0) }
            let actualMIME = actualType?.preferredMIMEType ?? mime
            // Common provider formats remain intact. HEIC/TIFF become an
            // orientation-correct PNG, downsampled to bound decode memory.
            if !["image/png", "image/jpeg", "image/gif", "image/webp"].contains(actualMIME) {
                guard let image = makeThumbnail(source, pixels: 4096) else { throw AgentAttachmentImportError.invalidImage }
                bytes = try pngData(image)
                guard bytes.count <= limit else { throw AgentAttachmentImportError.tooLarge(name) }
                filename = (name as NSString).deletingPathExtension + ".png"
                mime = "image/png"
            } else {
                mime = actualMIME
            }
            guard let image = makeThumbnail(source, pixels: 128) else { throw AgentAttachmentImportError.invalidImage }
            thumbnail = NSImage(cgImage: image, size: NSSize(width: CGFloat(image.width), height: CGFloat(image.height)))
        }
        return AgentDraftAttachment(name: filename, mimeType: mime, data: bytes, thumbnail: thumbnail)
    }

    private static func makeThumbnail(_ source: CGImageSource, pixels: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }

    private static func pngData(_ image: CGImage) throws -> Data {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
            throw AgentAttachmentImportError.invalidImage
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw AgentAttachmentImportError.invalidImage }
        return output as Data
    }
}

/// Shared paste/drop interpretation. Finder file URLs outrank incidental text
/// or image representations. Remote URLs remain ordinary text.
@MainActor
enum AgentAttachmentPasteboard {
    enum Payload {
        case files([URL])
        case image(Data, String)
    }

    static let types: [NSPasteboard.PasteboardType] = [.fileURL, .png, .tiff]

    static func canRead(_ pasteboard: NSPasteboard) -> Bool {
        if !fileURLs(pasteboard).isEmpty { return true }
        return pasteboard.availableType(from: [.png, .tiff]) != nil
    }

    /// With `preferText`, as when pasting, a pasteboard that has text too is text: Excel,
    /// Numbers, Keynote and Notes add a picture of what they copied beside it. A browser's
    /// Copy Image is still an image: the text it adds is only the image's address.
    static func payload(_ pasteboard: NSPasteboard, preferText: Bool = false) -> Payload? {
        let urls = fileURLs(pasteboard)
        if !urls.isEmpty { return .files(urls) }
        if preferText, let text = pasteboard.string(forType: .string), !text.isEmpty, !isImageCopy(pasteboard, text: text) { return nil }
        if let data = pasteboard.data(forType: .png) { return .image(data, "image/png") }
        // Conversion belongs on the import worker, not in the AppKit event loop.
        if let data = pasteboard.data(forType: .tiff) { return .image(data, "image/tiff") }
        return nil
    }

    /// Whether text beside an image only names it: one address, which the pasteboard also
    /// holds as a URL (Safari) or whose HTML is only an `<img>` (Chrome, Firefox).
    static func isImageCopy(_ pasteboard: NSPasteboard, text: String) -> Bool {
        let address = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, !address.contains(where: \.isWhitespace),
              let url = URL(string: address), let scheme = url.scheme?.lowercased(),
              ["http", "https", "data", "file", "blob"].contains(scheme) else { return false }
        if let named = pasteboard.string(forType: .URL)?.trimmingCharacters(in: .whitespacesAndNewlines), named == address { return true }
        guard let html = pasteboard.string(forType: .html) else { return false }
        return isImageOnlyHTML(html)
    }

    /// HTML whose only content is one or more images, as a browser writes for Copy Image.
    static func isImageOnlyHTML(_ html: String) -> Bool {
        guard html.range(of: "<img", options: .caseInsensitive) != nil else { return false }
        let withoutTags = html.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
        return withoutTags.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func fileURLs(_ pasteboard: NSPasteboard) -> [URL] {
        (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    @discardableResult
    static func receive(_ pasteboard: NSPasteboard, preferText: Bool = false, onFiles: (([URL]) -> Void)?, onImage: ((Data, String) -> Void)?) -> Bool {
        switch payload(pasteboard, preferText: preferText) {
        case .files(let urls): onFiles?(urls); return true
        case .image(let data, let mime): onImage?(data, mime); return true
        case nil: return false
        }
    }
}

@MainActor
final class AgentAttachmentStrip: NSView {
    var onRemove: ((String) -> Void)?
    var onPreview: ((String) -> Void)? { didSet { rebuild() } }
    /// Offers Replace… on each attachment, as a queued prompt's editor does.
    var onReplace: ((String) -> Void)? { didSet { rebuild() } }
    private(set) var hasAttachments = false
    private var chatTheme: AgentTheme = .shared
    private let scroll = NSScrollView()
    private let content = NSView()
    private var attachments: [AgentDraftAttachment] = []
    private var chips: [AgentAttachmentChip] = []
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: hasAttachments ? 76 : 0) }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = content
        scroll.wantsLayer = true
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(stripDidScroll), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        addSubview(scroll)
        setAccessibilityLabel("Message attachments")
    }

    @objc private func stripDidScroll() { updateFade() }

    /// The widest a chip grows, and the narrowest it shrinks to in a narrow composer.
    static let chipWidth: CGFloat = 218
    static let minimumChipWidth: CGFloat = 150
    static let chipGap: CGFloat = 8
    /// How far the trailing edge fades while more chips lie past it.
    static let fadeWidth: CGFloat = 28

    /// How much of the next chip shows past a narrow strip's edge, so it reads as a row
    /// that scrolls.
    static let peek: CGFloat = 48

    /// A chip's width in a strip `width` wide: whole while two fit, else narrow enough
    /// that the next chip's start shows at the edge.
    static func chipWidth(in width: CGFloat, count: Int) -> CGFloat {
        guard count > 1, chipWidth * 2 + chipGap > width else { return min(chipWidth, max(1, width)) }
        return max(min(minimumChipWidth, width), min(chipWidth, width - chipGap - peek))
    }

    /// Fades the strip's trailing edge until it is scrolled to its end, so a chip cut by
    /// the edge reads as one that scrolls rather than one that is clipped.
    private func updateFade() {
        let clip = scroll.contentView
        let overflows = content.frame.width > clip.bounds.width + 0.5 && clip.bounds.maxX < content.frame.width - 1
        guard overflows, scroll.bounds.width > Self.fadeWidth * 2 else { scroll.layer?.mask = nil; return }
        let mask = (scroll.layer?.mask as? CAGradientLayer) ?? CAGradientLayer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mask.frame = scroll.bounds
        mask.startPoint = CGPoint(x: 0, y: 0.5)
        mask.endPoint = CGPoint(x: 1, y: 0.5)
        mask.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.black.withAlphaComponent(0.1).cgColor]
        mask.locations = [0, NSNumber(value: Double(1 - Self.fadeWidth / scroll.bounds.width)), 1]
        scroll.layer?.mask = mask
        CATransaction.commit()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func update(_ attachments: [AgentDraftAttachment], theme: AgentTheme) {
        let sameDrafts = self.attachments.map(\.id) == attachments.map(\.id)
        self.attachments = attachments
        chatTheme = theme
        hasAttachments = !attachments.isEmpty
        // Streaming/theme refreshes must not replace focused Remove buttons or
        // interrupt the user's horizontal scroll through an unchanged draft.
        if sameDrafts {
            chips.forEach { $0.chatTheme = theme }
        } else {
            rebuild()
        }
        invalidateIntrinsicContentSize()
    }

    func updateTheme(_ theme: AgentTheme) {
        chatTheme = theme
        chips.forEach { $0.chatTheme = theme }
    }

    private func rebuild() {
        chips.forEach { $0.removeFromSuperview() }
        chips = attachments.map { attachment in
            let chip = AgentAttachmentChip(attachment: attachment)
            chip.chatTheme = chatTheme
            chip.onRemove = { [weak self] in self?.onRemove?(attachment.id) }
            if onPreview != nil { chip.onPreview = { [weak self] in self?.onPreview?(attachment.id) } }
            if onReplace != nil { chip.onReplace = { [weak self] in self?.onReplace?(attachment.id) } }
            content.addSubview(chip)
            return chip
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let width = max(0, bounds.width)
        let height = max(0, min(76, bounds.height))
        scroll.isHidden = width == 0 || height == 0
        scroll.frame = NSRect(x: bounds.minX, y: bounds.minY, width: width, height: height)
        let chipWidth = Self.chipWidth(in: width, count: chips.count)
        let step = chipWidth + Self.chipGap
        content.frame = NSRect(x: 0, y: 0, width: max(width, CGFloat(chips.count) * step - Self.chipGap), height: height)
        // The same height as a sent file card, centered in the strip.
        let chipHeight = max(0, min(52, height - 16))
        for (index, chip) in chips.enumerated() {
            chip.frame = NSRect(x: CGFloat(index) * step, y: max(0, (height - chipHeight) / 2), width: chipWidth, height: chipHeight)
        }
        updateFade()
    }
}

/// A draft attachment, drawn like a sent file card: an icon or thumbnail box, the name,
/// and its kind and size.
@MainActor
private final class AgentAttachmentChip: NSView {
    var onRemove: (() -> Void)?
    var onPreview: (() -> Void)? { didSet { preview.isEnabled = onPreview != nil } }
    var onReplace: (() -> Void)? { didSet { updateMenu() } }
    var chatTheme: AgentTheme = .shared { didSet { applyTheme() } }
    private let attachment: AgentDraftAttachment
    private let attachmentName: String
    private let thumbnail = AgentAttachmentThumbnail()
    private let name = NSTextField(labelWithString: "")
    private let size = NSTextField(labelWithString: "")
    private let remove = NSButton()
    private let preview = NSButton()
    override var isFlipped: Bool { true }

    init(attachment: AgentDraftAttachment) {
        self.attachment = attachment
        attachmentName = attachment.name
        super.init(frame: .zero)
        thumbnail.image = attachment.thumbnail
        name.stringValue = attachment.name
        name.font = AppFont.system(14, weight: .medium)
        name.lineBreakMode = .byTruncatingMiddle
        size.stringValue = AgentFileAttachmentCard.detail(name: attachment.name, byteCount: attachment.byteCount)
        size.font = AppFont.system(12)
        size.lineBreakMode = .byTruncatingTail
        remove.image = AppIcon.close.image(size: 12, scale: AppIcon.inlineScale)
        remove.isBordered = false
        remove.target = self
        remove.action = #selector(removePressed)
        remove.toolTip = "Remove \(attachment.name)"
        remove.setAccessibilityLabel("Remove \(attachment.name)")
        preview.isBordered = false
        preview.title = ""
        preview.isEnabled = false
        preview.target = self
        preview.action = #selector(previewPressed)
        preview.setAccessibilityLabel("Preview \(attachment.name)")
        for view in [thumbnail, name, size, preview, remove] { addSubview(view) }
        toolTip = "\(attachment.name) — \(size.stringValue)"
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("\(attachment.name), \(size.stringValue), attachment")
        applyTheme()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func applyTheme() {
        AgentMediaStyle.applyCard(to: self, theme: chatTheme)
        thumbnail.fill = AgentMediaStyle.iconFill(chatTheme)
        thumbnail.icon = attachment.thumbnail == nil ? FileIcon.image(for: attachment.name, theme: chatTheme, size: 16) : nil
        name.textColor = chatTheme.fg
        size.textColor = chatTheme.fgMuted
        remove.contentTintColor = chatTheme.fgMuted
    }

    override func layout() {
        super.layout()
        let box = AgentMediaStyle.iconBox
        thumbnail.frame = NSRect(x: 8, y: (bounds.height - box) / 2, width: box, height: box)
        let textX = 8 + box + 12, textWidth = max(0, bounds.width - textX - 30)
        name.frame = NSRect(x: textX, y: bounds.midY - 18, width: textWidth, height: 20)
        size.frame = NSRect(x: textX, y: bounds.midY + 2, width: textWidth, height: 16)
        preview.frame = NSRect(x: 0, y: 0, width: max(0, bounds.width - 28), height: max(0, bounds.height))
        remove.frame = NSRect(x: max(0, bounds.width - 30), y: (bounds.height - 24) / 2, width: 24, height: 24)
    }
    @objc private func removePressed() { onRemove?() }
    @objc private func previewPressed() { onPreview?() }
    @objc private func replacePressed() { onReplace?() }

    /// Replace… and Remove, from the context menu and as VoiceOver actions.
    private func updateMenu() {
        guard onReplace != nil else { menu = nil; setAccessibilityCustomActions(nil); return }
        let menu = NSMenu()
        menu.addItem(withTitle: "Replace \(attachmentName)…", action: #selector(replacePressed), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Remove \(attachmentName)", action: #selector(removePressed), keyEquivalent: "").target = self
        self.menu = menu
        setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: "Replace \(attachmentName)") { [weak self] in self?.onReplace?(); return true },
        ])
    }
}

/// A card's icon box: an image thumbnail filling it, or a file icon centered on a fill.
@MainActor
private final class AgentAttachmentThumbnail: NSView {
    var image: NSImage? { didSet { needsDisplay = true } }
    var icon: NSImage? { didSet { needsDisplay = true } }
    var fill = NSColor.clear { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8)
        fill.setFill()
        path.fill()
        if let image, image.size.width > 0, image.size.height > 0 {
            NSGraphicsContext.saveGraphicsState()
            path.addClip()
            let scale = max(bounds.width / image.size.width, bounds.height / image.size.height)
            let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
            image.draw(in: NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height),
                       from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
        } else if let icon {
            icon.draw(in: NSRect(x: bounds.midX - 8, y: bounds.midY - 8, width: 16, height: 16),
                      from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }
}
