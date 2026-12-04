import AppKit

/// Holds a scroll view whose lines may run past its right edge, such as a diff, and fades
/// that edge while more lies beyond it, so a cut line reads as one that scrolls sideways
/// rather than one that ends there. The fade goes once the reader scrolls to the end.
@MainActor
final class AgentHorizontalFadeView: NSView {
    let scroll: NSScrollView
    /// How far the trailing edge fades.
    static let fadeWidth: CGFloat = 24

    init(scroll: NSScrollView) {
        self.scroll = scroll
        super.init(frame: .zero)
        wantsLayer = true
        addSubview(scroll)
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(contentDidScroll), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        updateFade()
    }

    @objc private func contentDidScroll() { updateFade() }

    /// Whether lines run past the visible width and the view isn't scrolled to their end.
    var fades: Bool {
        let clip = scroll.contentView.bounds
        let documentWidth = scroll.documentView?.frame.width ?? 0
        return documentWidth > clip.width + 0.5 && clip.maxX < documentWidth - 1 && bounds.width > Self.fadeWidth * 3
    }

    func updateFade() {
        guard fades else { layer?.mask = nil; return }
        let mask = (layer?.mask as? CAGradientLayer) ?? CAGradientLayer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mask.frame = bounds
        mask.startPoint = CGPoint(x: 0, y: 0.5)
        mask.endPoint = CGPoint(x: 1, y: 0.5)
        mask.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.black.withAlphaComponent(0.12).cgColor]
        mask.locations = [0, NSNumber(value: Double(1 - Self.fadeWidth / bounds.width)), 1]
        layer?.mask = mask
        CATransaction.commit()
    }
}
