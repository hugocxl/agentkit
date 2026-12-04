import AppKit

/// A themed sheet: on the host window when there is one, else a standalone panel.
@MainActor
class AgentSheetWindow: NSPanel {
    private weak var hostWindow: NSWindow?
    var onCancel: (() -> Void)?

    init(content: NSView, width: CGFloat, theme: AgentTheme) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: width, height: 200),
                   styleMask: [.titled, .docModalWindow], backing: .buffered, defer: true)
        appearance = theme.nsAppearance
        let background = AgentDialogBackground(color: theme.raised)
        background.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(content)
        content.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 20),
            content.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -20),
            content.topAnchor.constraint(equalTo: background.topAnchor, constant: 20),
            content.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -16),
            background.widthAnchor.constraint(equalToConstant: width),
        ])
        contentView = background
        isReleasedWhenClosed = false
    }

    /// Shows the sheet on `window`, or alone when there is none.
    func present(on window: NSWindow?) {
        layoutIfNeeded()
        setContentSize(contentView?.fittingSize ?? frame.size)
        hostWindow = window
        if let window {
            window.beginSheet(self)
        } else {
            center()
            makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// Grows or shrinks to fit content that changed.
    func fitContent() {
        guard let size = contentView?.fittingSize, size != frame.size else { return }
        setContentSize(size)
    }

    func dismiss() {
        if let hostWindow {
            hostWindow.endSheet(self)
        } else {
            orderOut(nil)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if let onCancel { onCancel() } else { dismiss() }
    }

    override var canBecomeKey: Bool { true }
}

/// A sheet's background in one color.
final class AgentDialogBackground: NSView {
    private let color: NSColor

    init(color: NSColor) {
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = color.cgColor }
}

/// Builders shared by the dialogs.
@MainActor
enum AgentDialogParts {
    /// The dialog's title, in its own theme's text color: the shared theme may be the
    /// other appearance, which drew the title nearly invisible on the sheet.
    static func title(_ text: String, color: NSColor? = nil) -> NSTextField {
        let label = makeLabel(text, font: AppFont.title, color: color ?? .labelColor)
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 0
        return label
    }

    static func note(_ text: String, color: NSColor) -> NSTextField {
        let label = makeLabel(text, font: AppFont.footnote, color: color)
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 0
        label.isSelectable = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    /// A small label above a control.
    static func field(_ label: String, _ control: NSView, color: NSColor) -> NSStackView {
        let caption = makeLabel(label, font: AppFont.footnoteMedium, color: color)
        let stack = NSStackView(views: [caption, control])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        control.translatesAutoresizingMaskIntoConstraints = false
        control.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    static func column(_ views: [NSView], spacing: CGFloat = 12) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        for view in views {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    static func row(_ views: [NSView], spacing: CGFloat = Metrics.controlGap) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = spacing
        return stack
    }

    static func spacer() -> NSView {
        let view = NSView()
        view.setContentHuggingPriority(.init(1), for: .horizontal)
        view.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return view
    }

    /// Buttons right-aligned, with `leading` on the left.
    static func buttons(leading: [NSView] = [], trailing: [NSView]) -> NSStackView {
        row(leading + [spacer()] + trailing)
    }
}

/// A native bezeled text field that reports every edit.
@MainActor
final class AgentInsetTextField: NSView, NSTextFieldDelegate {
    let field: NSTextField
    var onChange: ((String) -> Void)?

    init(value: String, placeholder: String = "", label: String, monospaced: Bool = false) {
        field = NSTextField(string: value)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.font = monospaced ? AppFont.mono(12) : AppFont.body
        field.placeholderString = placeholder
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.lineBreakMode = .byClipping
        field.setAccessibilityLabel(label)
        field.delegate = self
        addSubview(field)
        field.pinEdges(to: self)
    }

    required init?(coder: NSCoder) { nil }

    var stringValue: String {
        get { field.stringValue }
        set { field.stringValue = newValue }
    }

    func controlTextDidChange(_ notification: Notification) { onChange?(field.stringValue) }
}

/// A native bezeled secure field that reports every edit.
@MainActor
final class AgentInsetSecureField: NSView, NSTextFieldDelegate {
    let field = NSSecureTextField()
    var onChange: (() -> Void)?

    init(placeholder: String, label: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        field.bezelStyle = .roundedBezel
        field.font = AppFont.body
        field.placeholderString = placeholder
        field.setAccessibilityLabel(label)
        field.delegate = self
        addSubview(field)
        field.pinEdges(to: self)
    }

    required init?(coder: NSCoder) { nil }

    var stringValue: String {
        get { field.stringValue }
        set { field.stringValue = newValue }
    }

    func controlTextDidChange(_ notification: Notification) { onChange?() }
}
