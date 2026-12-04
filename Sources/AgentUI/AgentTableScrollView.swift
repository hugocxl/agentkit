import AgentCore
import AppKit

/// The source renderer's scroll-area masks the viewport, leaving the scrollbar outside the fade.
@MainActor
final class AgentTableScrollView: NSScrollView {
    private(set) var leadingFade: CGFloat = 0
    private(set) var trailingFade: CGFloat = 0
    private var viewportFocused = false
    private var maskBounds: CGRect?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        contentView.wantsLayer = true
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(updateOverflowFade),
            name: NSView.boundsDidChangeNotification, object: contentView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func scrollWheel(with event: NSEvent) {
        if AgentPassThroughScrollView.passes(event, scroll: self) { nextResponder?.scrollWheel(with: event); return }
        super.scrollWheel(with: event)
    }

    override var acceptsFirstResponder: Bool {
        (documentView?.frame.width ?? 0) > contentView.bounds.width
    }

    override func becomeFirstResponder() -> Bool {
        viewportFocused = true
        updateOverflowFade()
        return true
    }

    override func resignFirstResponder() -> Bool {
        viewportFocused = false
        updateOverflowFade()
        return true
    }

    override func layout() {
        super.layout()
        updateOverflowFade()
    }

    /// Room kept free at the trailing end of the position cue, for controls beside it.
    var indicatorTrailingInset: CGFloat = 0 { didSet { if oldValue != indicatorTrailingInset { updateOverflowFade() } } }
    var indicatorColor: NSColor = .tertiaryLabelColor { didSet { if oldValue != indicatorColor { updateOverflowFade() } } }
    /// A slim bar under content that overflows sideways, showing how much is out of view
    /// and where the viewport is. Overlay scrollers hide until scrolled, which left a
    /// clipped table with nothing but a fade to say there was more.
    private let indicator = NSView()

    /// The position cue's frame in this view, or nil when the content fits.
    var indicatorFrame: NSRect? {
        indicator.isHidden ? nil : indicator.frame
    }

    @objc func updateOverflowFade() {
        applyOverflowFade(focused: viewportFocused)
        updateIndicator()
    }

    private func updateIndicator() {
        let viewport = contentView.bounds
        let document = documentView?.frame ?? .zero
        let track = bounds.width - indicatorTrailingInset
        guard document.width > viewport.width + 0.5, viewport.width > 0, track > 24 else {
            if !indicator.isHidden { indicator.isHidden = true }
            return
        }
        if indicator.superview !== self {
            indicator.wantsLayer = true
            indicator.layer?.cornerRadius = 1.5
            addSubview(indicator, positioned: .above, relativeTo: contentView)
        }
        indicator.isHidden = false
        indicator.layer?.backgroundColor = indicatorColor.cgColor
        let length = max(24, track * viewport.width / document.width)
        let progress = max(0, min(1, (viewport.minX - document.minX) / (document.width - viewport.width)))
        let frame = NSRect(x: ((track - length) * progress).rounded(), y: isFlipped ? bounds.height - 6 : 3, width: length.rounded(), height: 3)
        if indicator.frame != frame { indicator.frame = frame }
    }

    private func applyOverflowFade(focused: Bool) {
        let viewport = contentView.bounds
        let document = documentView?.frame ?? .zero
        let leading = focused ? 0 : min(24, max(0, viewport.minX - document.minX))
        let trailing = focused ? 0 : min(24, max(0, document.maxX - viewport.maxX))
        guard leading != leadingFade || trailing != trailingFade || maskBounds != viewport else { return }
        leadingFade = leading
        trailingFade = trailing
        maskBounds = viewport
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard viewport.width > 0, leadingFade > 0 || trailingFade > 0 else {
            contentView.layer?.mask = nil
            return
        }
        let mask = CAGradientLayer()
        mask.frame = viewport
        mask.startPoint = CGPoint(x: 0, y: 0.5)
        mask.endPoint = CGPoint(x: max(1e-6, leadingFade / viewport.width), y: 0.5)
        let opaque = NSColor.black.cgColor
        let clear = NSColor.clear.cgColor
        mask.colors = [leadingFade > 0 ? clear : opaque, opaque]
        // Separate masks multiply when both fades overlap in a very narrow viewport.
        let trailingMask = CAGradientLayer()
        trailingMask.frame = CGRect(origin: .zero, size: viewport.size)
        trailingMask.startPoint = CGPoint(x: min(1 - 1e-6, 1 - trailingFade / viewport.width), y: 0.5)
        trailingMask.endPoint = CGPoint(x: 1, y: 0.5)
        trailingMask.colors = [opaque, trailingFade > 0 ? clear : opaque]
        mask.mask = trailingMask
        contentView.layer?.mask = mask
    }
}
