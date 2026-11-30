import AgentCore
import AppKit

/// Like the source renderer's ContextWindowMeter, measures the latest prompt, not lifetime billed tokens.
@MainActor
final class AgentContextIndicator: AgentComposerButton {
    var chatTheme: AgentTheme = .shared { didSet { needsDisplay = true; recolorDetails() } }
    private(set) var usedTokens: Int?
    private(set) var contextWindow: Int?
    private(set) var popover: NSPopover?
    /// The details popover's views, kept in the conversation's theme while it shows.
    private(set) var details: (background: ThemedBackground, heading: NSTextField, detail: NSTextField)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title = "Context window"
        isBordered = false
        setButtonType(.momentaryPushIn)
        target = self
        action = #selector(showDetails)
        update(usedTokens: nil, contextWindow: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override var isFlipped: Bool { true }

    var fractionUsed: Double? {
        guard let usedTokens, let contextWindow, contextWindow > 0 else { return nil }
        return Double(usedTokens) / Double(contextWindow)
    }

    private var summary: String {
        guard let usedTokens else { return "Usage will appear when the provider reports it." }
        let count = usedTokens.formatted()
        guard let contextWindow, let fractionUsed else { return "\(count) tokens used · capacity not reported" }
        let percentage = (fractionUsed * 100).formatted(.number.precision(.fractionLength(0...(fractionUsed < 0.1 ? 1 : 0))))
        return "\(percentage)% used · \(count) / \(contextWindow.formatted()) tokens"
    }

    func update(usedTokens: Int?, contextWindow: Int?) {
        let used = usedTokens.flatMap { $0 >= 0 ? $0 : nil }
        let capacity = contextWindow.flatMap { $0 > 0 ? $0 : nil }
        let changed = self.usedTokens != used || self.contextWindow != capacity
        self.usedTokens = used
        self.contextWindow = capacity
        toolTip = "Context window\n\(summary)"
        setAccessibilityLabel("Context window")
        setAccessibilityValue(summary)
        if changed { popover?.close() }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        drawControlFill(chatTheme)
        // In a split capsule the ring sits off the rounded end, centered in the circle it bounds.
        let center = NSPoint(x: segment == .trailing ? bounds.maxX - bounds.height / 2 : bounds.midX, y: bounds.midY)
        let radius: CGFloat = 8
        guard let fractionUsed else {
            // Capacity unknown: a dashed ring instead of an empty meter.
            let side: CGFloat = 22
            AppIcon.circleDashed.image(size: side, color: chatTheme.fgDim)?.draw(
                in: NSRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side),
                from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            return
        }
        chatTheme.fg.withAlphaComponent(0.18).setStroke()
        let track = NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        track.lineWidth = 2.5
        track.stroke()
        guard fractionUsed > 0 else { return }
        (fractionUsed > 0.9 ? chatTheme.danger : chatTheme.fgMuted).setStroke()
        let arc = NSBezierPath()
        arc.appendArc(withCenter: center, radius: radius, startAngle: -90,
                      endAngle: -90 + CGFloat(min(1, fractionUsed)) * 360, clockwise: false)
        arc.lineWidth = 2.5
        arc.lineCapStyle = .round
        arc.stroke()
    }

    /// Compacts the conversation through the provider's own command; nil when the
    /// provider has none or can't run it now.
    var onCompact: (() -> Void)?

    @objc private func showDetails() {
        guard window != nil else { return }
        if popover?.isShown == true { popover?.close(); return }
        let controller = NSViewController()
        let background = ThemedBackground(color: { $0.floating })
        background.theme = chatTheme
        background.frame = NSRect(x: 0, y: 0, width: 310, height: onCompact == nil ? 100 : 136)
        let heading = makeLabel("Context window", font: AppFont.system(13, weight: .medium))
        heading.textColor = chatTheme.fg
        heading.frame = NSRect(x: 16, y: 14, width: 278, height: 20)
        background.addSubview(heading)
        let detail = NSTextField(wrappingLabelWithString: summary)
        detail.font = AppFont.small
        detail.textColor = chatTheme.fgMuted
        detail.frame = NSRect(x: 16, y: 42, width: 278, height: 42)
        background.addSubview(detail)
        if let onCompact {
            let compact = PillButton("Compact conversation", style: .normal)
            compact.toolTip = "Summarize the conversation so far to free context"
            compact.frame = NSRect(x: 16, y: 96, width: 180, height: 28)
            compact.onPress = { [weak self] in
                self?.popover?.close()
                onCompact()
            }
            background.addSubview(compact)
        }
        controller.view = background
        let panel = NSPopover()
        panel.behavior = .transient
        panel.contentViewController = controller
        panel.appearance = chatTheme.nsAppearance
        popover = panel
        details = (background, heading, detail)
        panel.show(relativeTo: bounds, of: self, preferredEdge: .minY)
    }

    /// Draws the details in the conversation's theme, a replaced one or one changed in place.
    private func recolorDetails() {
        guard let details else { return }
        if details.background.theme !== chatTheme { details.background.theme = chatTheme }
        details.heading.textColor = chatTheme.fg
        details.detail.textColor = chatTheme.fgMuted
        popover?.appearance = chatTheme.nsAppearance
    }
}
