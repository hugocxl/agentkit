import AgentCore
import AppKit
import QuartzCore

/// One stretch of the agent's work, everything it did between two pieces of its prose, as
/// one line. While the stretch runs the line says what the agent is doing now, with a
/// sweep of light across the words; once it ends the same line settles into a summary.
/// Opening it lists the steps below it, each a tool row with its own details.
///
/// The bottom of a running turn whose end isn't work, a prompt just sent or an answer being
/// written, is the same line with no steps: `Thinking` and the turn's time.
///
/// The line is always one height for its content, so streaming never moves the rows around
/// it: words change in layers, and the second hand redraws one small text layer.
@MainActor
final class AgentWorkLineRow: AgentTimelineRow {
    enum Phase: Equatable {
        /// The bottom of a running turn with no work at its end; `thinking` when the agent
        /// isn't writing or waiting, so the line can say so.
        case pending(thinking: Bool)
        /// The newest stretch of a running turn.
        case live
        /// A stretch that ended: prose came after it, or its turn ended.
        case settled
    }

    private(set) var phase: Phase = .settled
    private(set) var turn: AgentChatTurn?
    /// A retry, rate limit or usage note from the provider, which explains a wait better
    /// than the step does.
    private(set) var note: String?
    /// Stop was pressed and the turn hasn't ended.
    var stopping = false { didSet { if oldValue != stopping { render() } } }
    /// When the stretch began: the end of what came before it in the turn.
    private(set) var start: Date?
    /// When its last step ended.
    private(set) var end: Date?
    private(set) var items: [AgentChatItem] = []
    private var steps: [AgentWorkPresentation.Step] = []
    private(set) var expanded = false
    private var hovered = false
    private var focused = false
    private var hoverArea: NSTrackingArea?
    private var laneWidth: CGFloat = 0
    private var rendered = false

    private let plate = CALayer()
    private let glyph = ActivityGlyph()
    private let icon = CALayer()
    let label = AgentWorkLabel(frame: .zero)

    /// Left of the text: the glyph's column.
    static let textInset: CGFloat = 22
    static let height: CGFloat = 28
    /// How far the steps of an open line sit in from it.
    static let stepIndent: CGFloat = 22

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        plate.cornerRadius = 7
        plate.cornerCurve = .continuous
        plate.opacity = 0
        layer?.addSublayer(plate)
        icon.contentsGravity = .resizeAspect
        icon.opacity = 0
        layer?.addSublayer(icon)
        glyph.isHidden = true
        addSubview(glyph)
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.disclosureTriangle)
        setAccessibilityRoleDescription("work")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Sets what the row's entry says about the stretch; `update(_:)` then draws it.
    func configure(phase: Phase, turn: AgentChatTurn?, note: String?, start: Date?, end: Date?) {
        self.phase = phase
        self.turn = turn
        self.note = note
        self.start = start
        self.end = end
    }

    override func update(_ items: [AgentChatItem]) {
        self.items = items
        let ended = turn.map { $0.completedAt != nil } ?? true
        steps = items.map { AgentWorkPresentation.step($0, root: workspaceRoot, turnEnded: ended) }
        render()
    }

    var isLive: Bool { phase != .settled }
    /// Whether a step of a settled stretch still runs, such as a command left in the background.
    private var stillRunning: Bool { phase == .settled && steps.contains(where: \.isRunning) }
    private var failed: Bool { steps.contains { $0.failed || $0.interrupted } }
    /// While the stretch runs, what failed in it so far, in the danger color after the time.
    private var liveAlert: String? {
        guard phase == .live, !stopping, note == nil else { return nil }
        let failures = steps.reduce(0) { $0 + ($1.failed ? 1 : 0) }
        return failures == 0 ? nil : failures == 1 ? "1 failed" : "\(failures) failed"
    }

    /// How long the stretch has run, or the turn while nothing at its end is work.
    private func elapsed(now: Date = Date()) -> TimeInterval {
        if case .pending = phase { return turn?.workingTime(at: now) ?? 0 }
        let from = start ?? steps.compactMap(\.started).min() ?? turn?.startedAt ?? now
        return max(0, now.timeIntervalSince(from))
    }

    /// The finished stretch's length, from what came before it to its last step's end.
    var duration: TimeInterval? {
        let from = start ?? steps.compactMap(\.started).min()
        var to = end ?? steps.compactMap(\.ended).max()
        if let ended = turn?.completedAt, let last = to { to = min(last, ended) }
        guard let from, let to, to > from else { return nil }
        return to.timeIntervalSince(from)
    }

    private var font: NSFont { AgentFont.system(13) }

    private var style: AgentWorkPresentation.Style {
        AgentWorkPresentation.Style(font: font, code: AgentFont.mono(12), digits: AgentFont.digits(12),
                                    text: theme.fgDim, strong: theme.fg, danger: theme.danger,
                                    added: theme.diffAdd, removed: theme.diffRemove)
    }

    /// Room for the words: the lane less the glyph and the chevron after them.
    private var textWidth: CGFloat { max(40, laneWidth - Self.textInset - AgentWorkLabel.chevronRoom) }

    /// What the line says now, as text, for VoiceOver and the tooltip.
    private(set) var spokenText = ""

    /// The words for the current phase, fitted to the lane.
    private func words() -> (text: NSAttributedString, time: String?, shimmer: Bool, wraps: Bool) {
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: theme.fgDim]
        if phase != .settled {
            let time = AgentTurnTime.seconds(elapsed())
            if stopping { return (NSAttributedString(string: "Stopping…", attributes: attributes), time, false, false) }
            if let note { return (NSAttributedString(string: note, attributes: attributes), time, false, true) }
            if case .pending(let thinking) = phase {
                return (NSAttributedString(string: thinking ? "Thinking" : "", attributes: attributes), time, thinking, false)
            }
            var phrase = AgentWorkPresentation.live(steps)
            let timeWidth = ceil(((" · " + time + (liveAlert.map { " · " + $0 } ?? "")) as NSString).size(withAttributes: [.font: AgentFont.digits(13)]).width)
            let codeFont = AgentFont.mono(12)
            if let target = phrase.target {
                let leadWidth = ceil(((phrase.lead + " ") as NSString).size(withAttributes: [.font: font]).width)
                phrase.target = AgentWorkPresentation.shortened(target, width: max(40, textWidth - timeWidth - leadWidth), font: phrase.code ? codeFont : font, code: phrase.keepsStart)
            }
            let text = NSMutableAttributedString(string: phrase.lead, attributes: attributes)
            if let target = phrase.target {
                if !phrase.lead.isEmpty { text.append(NSAttributedString(string: " ", attributes: attributes)) }
                text.append(NSAttributedString(string: target, attributes: [.font: phrase.code ? codeFont : font, .foregroundColor: theme.fgDim]))
            }
            return (text, time, true, false)
        }
        let tools = items.filter(AgentWorkPresentation.isToolCall).compactMap(\.tool)
        return (AgentWorkPresentation.summary(steps, tools: tools, duration: duration, width: textWidth, style: style), nil, false, false)
    }

    private func render() {
        guard laneWidth > 0 || !rendered else { return }
        let animated = rendered && window != nil
        rendered = true
        let words = words()
        label.theme = theme
        label.font = font
        label.wraps = words.wraps
        label.set(words.text, time: words.time, alert: liveAlert, animated: animated)
        label.shimmering = words.shimmer && (phase != .settled) && !stopping
        label.showsChevron = !items.isEmpty && (hovered || focused || expanded)
        label.chevronExpanded = expanded
        updateGlyph(animated: animated)
        if phase == .settled {
            // The fullest form, whatever the width shows.
            let tools = items.filter(AgentWorkPresentation.isToolCall).compactMap(\.tool)
            spokenText = AgentWorkPresentation.summary(steps, tools: tools, duration: duration, width: .greatestFiniteMagnitude, style: style).string
        } else {
            spokenText = words.text.string + (words.time.map { (words.text.length > 0 ? ", " : "") + $0 } ?? "")
        }
        toolTip = phase == .settled && !items.isEmpty ? spokenText : nil
        updateAccessibility()
        layoutPlate(animated: animated)
    }

    private func updateGlyph(animated: Bool) {
        let working = phase != .settled || stillRunning
        if working {
            glyph.style = .dots(theme.accent)
            glyph.isHidden = false
        } else {
            let image = failed ? AppIcon.circleX.image(size: 14, scale: AppIcon.inlineScale, theme: theme, tint: theme.danger)
                : AgentWorkPresentation.icon(dominantCategory).image(size: 14, scale: AppIcon.inlineScale, theme: theme, tint: theme.fgDim)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            icon.contents = image
            CATransaction.commit()
        }
        let motion = animated && !AgentWorkLabel.reduceMotion
        Self.fade(icon, to: working ? 0 : 1, animated: motion)
        if let layer = glyph.layer {
            Self.fade(layer, to: working ? 1 : 0, animated: motion) { [weak self] in
                // The dots stop once they faded, so a settled line runs no animation.
                guard let self, self.phase == .settled, !self.stillRunning else { return }
                self.glyph.style = .none
                self.glyph.isHidden = true
            }
        }
    }

    /// Sets a layer's opacity, crossfading from where it stands when `animated`.
    static func fade(_ layer: CALayer, to opacity: Float, animated: Bool, done: (@MainActor () -> Void)? = nil) {
        let from = layer.presentation()?.opacity ?? layer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { MainActor.assumeIsolated { done?() } }
        layer.opacity = opacity
        if animated, from != opacity {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = from
            fade.toValue = opacity
            fade.duration = 0.3
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(fade, forKey: "fade")
        }
        CATransaction.commit()
    }

    /// The icon of the stretch's most telling kind of step.
    private var dominantCategory: AgentToolActivity.Category? {
        let tools = items.filter(AgentWorkPresentation.isToolCall).compactMap(\.tool)
        guard !tools.isEmpty else { return nil }
        return AgentWorkPresentation.actions(tools).first?.category
    }

    private func updateAccessibility() {
        let expandable = !items.isEmpty
        setAccessibilityRole(expandable ? .disclosureTriangle : .staticText)
        setAccessibilityLabel(spokenText.isEmpty ? "Working" : spokenText)
        setAccessibilityValue(expandable ? (expanded ? 1 : 0) as NSNumber : nil)
        setAccessibilityExpanded(expandable && expanded)
        setAccessibilityHelp(expandable ? (expanded ? "Hides the steps" : "Shows the steps") : nil)
        if phase == .live { AgentWorkAnnouncer.shared.announce(AgentWorkPresentation.live(steps).plain, from: self) }
    }

    override func accessibilityPerformPress() -> Bool {
        guard !items.isEmpty else { return false }
        toggle()
        return true
    }

    private func toggle() {
        guard !items.isEmpty else { return }
        expanded.toggle()
        render()
        onDisclosure?()
    }

    // MARK: Layout

    override func preferredHeight(for width: CGFloat) -> CGFloat {
        guard phase != .settled, let note, !stopping else { return Self.height }
        // A long provider note wraps rather than cut off the time it names.
        let box = ((note + " · 0h 00m 00s") as NSString).boundingRect(
            with: NSSize(width: max(1, width - Self.textInset), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin], attributes: [.font: font])
        let lines = max(1, (box.height / AgentWorkLabel.lineHeight).rounded(.up))
        return Self.height + (lines - 1) * AgentWorkLabel.lineHeight
    }

    override func layoutRow(width: CGFloat) {
        let changed = laneWidth != width
        laneWidth = width
        glyph.frame = NSRect(x: 2, y: 8, width: 12, height: 12)
        icon.frame = CGRect(x: 1, y: (Self.height - 14) / 2, width: 14, height: 14)
        label.frame = NSRect(x: Self.textInset, y: 0, width: max(0, width - Self.textInset), height: bounds.height)
        if changed || !rendered {
            // A new width fits the words again without animating them.
            let wasRendered = rendered
            rendered = false
            render()
            rendered = wasRendered || rendered
        }
        layoutPlate(animated: false)
    }

    private func layoutPlate(animated: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.25)
        let width = Self.textInset + label.contentWidth + (label.showsChevron ? AgentWorkLabel.chevronRoom : 4) + 6
        plate.frame = CGRect(x: -6, y: 2, width: min(width, laneWidth + 6), height: Self.height - 4)
        plate.backgroundColor = theme.fg(alpha: 0.06).cgColor
        plate.opacity = !items.isEmpty && (hovered || focused) ? 1 : 0
        plate.borderWidth = focused ? 2 : 0
        plate.borderColor = theme.accent.withAlphaComponent(0.7).cgColor
        CATransaction.commit()
    }

    override func themeDidChange() {
        label.theme = theme
        render()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, isLive || stillRunning else { AgentSecondTicker.shared.unsubscribe(self); return }
        AgentSecondTicker.shared.subscribe(self) { [weak self] in self?.tick() }
    }

    /// Each second only the time's own layer changes: no layout, no measuring.
    private func tick() {
        guard phase != .settled else { AgentSecondTicker.shared.unsubscribe(self); return }
        let time = AgentTurnTime.seconds(elapsed())
        label.setTime(time, alert: liveAlert)
    }

    // MARK: Interaction

    override var acceptsFirstResponder: Bool { !items.isEmpty }
    override var canBecomeKeyView: Bool { !items.isEmpty }

    override func becomeFirstResponder() -> Bool {
        focused = true
        render()
        return true
    }

    override func resignFirstResponder() -> Bool {
        focused = false
        render()
        return true
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 49 || event.keyCode == 76 { toggle() } else { super.keyDown(with: event) }
    }

    override func mouseDown(with event: NSEvent) {
        guard !items.isEmpty else { return super.mouseDown(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        guard !items.isEmpty else { return super.mouseUp(with: event) }
        let point = convert(event.locationInWindow, from: nil)
        if plate.frame.insetBy(dx: -2, dy: -2).contains(point) { toggle() }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Only the line's own content takes clicks; the rest of the lane stays the transcript's.
        guard !items.isEmpty, let superview else { return nil }
        let local = convert(point, from: superview)
        return plate.frame.insetBy(dx: -2, dy: -2).contains(local) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; render() }
    override func mouseExited(with event: NSEvent) { hovered = false; render() }

    override func captureState() -> AgentTimelineRowState { AgentTimelineRowState(expanded: expanded) }

    override func restoreState(_ state: AgentTimelineRowState) {
        guard expanded != state.expanded else { return }
        expanded = state.expanded
        render()
    }

    // MARK: Provider notes

    /// The working line's note: a retry, rate limit or usage warning, which explain a
    /// long wait.
    static func describe(_ activity: AgentChatActivity?) -> String? {
        guard let activity else { return nil }
        let time = activity.resumesAt.map { date -> String in
            let formatter = DateFormatter()
            formatter.timeStyle = .short
            formatter.dateStyle = Calendar.current.isDateInToday(date) ? .none : .short
            return formatter.string(from: date)
        }
        switch activity.kind {
        case .retrying:
            return [retrying(attempt: activity.attempt, of: activity.maxAttempts), activity.message].compactMap { $0 }.joined(separator: " · ")
        case .rateLimited:
            return "Rate limited" + (time.map { " · resumes at \($0)" } ?? "")
        case .rateLimitWarning:
            // The reset time leads, so a narrow column never hides it behind the usage sentence.
            return [time.map { "Resets at \($0)" }, activity.message].compactMap { $0 }.joined(separator: " · ")
        default:
            return nil
        }
    }

    /// `Retrying (2 of 10)…` when the provider says how many attempts it makes, else
    /// `Retrying (attempt 2)…`, or `Retrying…` without an attempt.
    static func retrying(attempt: Int?, of maxAttempts: Int?) -> String {
        guard let attempt, attempt > 0 else { return "Retrying…" }
        if let maxAttempts, maxAttempts >= attempt { return "Retrying (\(attempt) of \(maxAttempts))…" }
        return "Retrying (attempt \(attempt))…"
    }
}

/// The words of a work line, drawn in layers so a change of words crossfades with a short
/// rise, the time after them follows their width, and a band of light sweeps the words
/// while the agent works. Every motion runs in Core Animation; nothing here lays out
/// text per frame. Reduce Motion keeps the crossfade only, without rise or sweep.
@MainActor
final class AgentWorkLabel: NSView {
    override var isFlipped: Bool { true }
    var theme = AgentTheme.shared
    var font = AgentFont.system(13)
    var wraps = false
    static let lineHeight: CGFloat = 16
    /// Room after the words for the chevron.
    static let chevronRoom: CGFloat = 18
    /// How far new words rise into place.
    static let rise: CGFloat = 5
    static let transitionDuration: CFTimeInterval = 0.32
    /// One pass of the sweep and the rest after it.
    static let sweepDuration: CFTimeInterval = 1.5
    static let sweepPeriod: CFTimeInterval = 2.4

    private final class Slot {
        let container = CALayer()
        let base = CATextLayer()
        let highlight = CATextLayer()
        let band = CAGradientLayer()
        var text = NSAttributedString()
        var width: CGFloat = 0
        init() {
            container.addSublayer(base)
            container.addSublayer(highlight)
            highlight.mask = band
            band.startPoint = CGPoint(x: 0, y: 0.5)
            band.endPoint = CGPoint(x: 1, y: 0.5)
            for layer in [container, base, highlight, band] as [CALayer] { layer.actions = AgentWorkLabel.noActions }
        }
    }

    nonisolated static let noActions: [String: CAAction] = [
        "position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "contents": NSNull(),
        "opacity": NSNull(), "hidden": NSNull(), "string": NSNull(), "foregroundColor": NSNull(),
    ]

    private var slot = Slot()
    private var leaving: [Slot] = []
    private let time = CATextLayer()
    private let chevron = CALayer()
    private(set) var text = NSAttributedString()
    /// The words the last change replaced, so a still can show the change half done.
    private var previousText: NSAttributedString?
    private(set) var timeText: String?
    /// The words and the time, as wide as they draw.
    private(set) var contentWidth: CGFloat = 0
    var showsChevron = false { didSet { if oldValue != showsChevron { updateChevron(animated: true) } } }
    var chevronExpanded = false { didSet { if oldValue != chevronExpanded { updateChevron(animated: true) } } }
    var shimmering = false { didSet { if oldValue != shimmering { updateShimmer() } } }
    /// When the sweep began, so the words that replace others sweep in step with them.
    private var sweepEpoch: CFTimeInterval = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.addSublayer(slot.container)
        time.actions = Self.noActions
        layer?.addSublayer(time)
        chevron.contentsGravity = .resizeAspect
        chevron.opacity = 0
        layer?.addSublayer(chevron)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private var scale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        for layer in [slot.base, slot.highlight, time] { layer.contentsScale = scale }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Off screen nothing sweeps; back on screen it starts again.
        updateShimmer()
    }

    /// Whether motion is reduced: the system setting, unless a test says otherwise.
    nonisolated(unsafe) static var prefersReducedMotion: @MainActor () -> Bool = { AccessibilityOptions.current().reduceMotion }
    static var reduceMotion: Bool { prefersReducedMotion() }
    /// Whether the band is sweeping the words now.
    var isSweeping: Bool { slot.band.animation(forKey: "sweep") != nil }

    /// Shows `text`, crossfading from the words before when `animated`, with `time` after it.
    func set(_ text: NSAttributedString, time timeText: String?, alert: String? = nil, animated: Bool) {
        let changed = !text.isEqual(to: self.text)
        self.text = text
        self.timeText = timeText
        let motion = animated && changed && window != nil && self.text.length + slot.text.length > 0
        if changed {
            if motion {
                let outgoing = slot
                previousText = outgoing.text
                leaving.append(outgoing)
                slot = Slot()
                layer?.insertSublayer(slot.container, below: time)
                fill(slot, with: text)
                transition(out: outgoing, in: slot)
            } else {
                fill(slot, with: text)
            }
        }
        setTime(timeText, alert: alert)
        layoutLayers(animated: motion)
        if changed { updateShimmer() }
    }

    /// The time alone, each second: one layer's string, without moving anything else
    /// unless its width changed.
    func setTime(_ timeText: String?, alert: String? = nil) {
        self.timeText = timeText
        let digits = AgentFont.digits(13)
        let attributed = NSMutableAttributedString(string: timeText.map { (text.length > 0 ? " · " : "") + $0 } ?? "",
                                                   attributes: [.font: digits, .foregroundColor: theme.fgDim])
        if let alert {
            attributed.append(NSAttributedString(string: " · ", attributes: [.font: digits, .foregroundColor: theme.fgDim]))
            attributed.append(NSAttributedString(string: alert, attributes: [.font: digits, .foregroundColor: theme.danger]))
        }
        let width = ceil(attributed.size().width) + 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        time.string = attributed
        time.contentsScale = scale
        CATransaction.commit()
        // Only a wider or narrower time moves anything; most seconds change one layer's string.
        if time.bounds.width != width { layoutLayers(animated: false) }
    }

    private func fill(_ slot: Slot, with text: NSAttributedString) {
        slot.text = text
        slot.width = ceil(text.size().width)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        slot.base.string = text
        slot.base.isWrapped = wraps
        slot.base.contentsScale = scale
        let bright = NSMutableAttributedString(attributedString: text)
        bright.addAttribute(.foregroundColor, value: theme.fg, range: NSRange(location: 0, length: bright.length))
        slot.highlight.string = bright
        slot.highlight.isWrapped = wraps
        slot.highlight.contentsScale = scale
        CATransaction.commit()
    }

    /// The words that leave fade and rise away; the new ones fade in, rising from below.
    private func transition(out old: Slot, in new: Slot) {
        let duration = Self.reduceMotion ? 0.2 : Self.transitionDuration
        let rise = Self.reduceMotion ? 0 : Self.rise
        let timing = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
        /// `phase` is where in the change this layer moves, as fractions of the whole, so the
        /// old words are mostly gone before the new ones arrive and the two never read as one.
        func animate(_ layer: CALayer, opacity: (Float, Float), dy: (CGFloat, CGFloat), phase: AgentWorkLabel.Phase, done: (() -> Void)? = nil) {
            CATransaction.begin()
            CATransaction.setCompletionBlock(done)
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = opacity.0
            fade.toValue = opacity.1
            let move = CABasicAnimation(keyPath: "transform.translation.y")
            move.fromValue = dy.0
            move.toValue = dy.1
            for part in [fade, move] {
                part.beginTime = duration * phase.start
                part.duration = duration * phase.length
                part.timingFunction = timing
                part.fillMode = .both
            }
            let group = CAAnimationGroup()
            group.animations = rise > 0 ? [fade, move] : [fade]
            group.duration = duration
            group.fillMode = .both
            group.isRemovedOnCompletion = false
            layer.add(group, forKey: "transition")
            CATransaction.commit()
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        old.container.opacity = 0
        new.container.opacity = 1
        CATransaction.commit()
        // Layers are flipped with the view: a smaller y is higher.
        animate(old.container, opacity: (1, 0), dy: (0, -rise), phase: Self.leavingPhase) { [weak self, weak container = old.container] in
            MainActor.assumeIsolated {
                container?.removeFromSuperlayer()
                self?.leaving.removeAll { $0.container === container }
            }
        }
        animate(new.container, opacity: (0, 1), dy: (rise, 0), phase: Self.arrivingPhase) { [weak container = new.container] in
            MainActor.assumeIsolated { container?.removeAnimation(forKey: "transition") }
        }
    }

    struct Phase {
        var start: CFTimeInterval
        var length: CFTimeInterval
        /// How far this layer has moved, `progress` through the whole change.
        func eased(_ progress: CGFloat) -> CGFloat {
            let local = min(1, max(0, (progress - CGFloat(start)) / CGFloat(length)))
            return 1 - pow(1 - local, 3)
        }
    }
    static let leavingPhase = Phase(start: 0, length: 0.55)
    static let arrivingPhase = Phase(start: 0.2, length: 0.8)
    static let timePhase = Phase(start: 0, length: 0.5)

    override func layout() {
        super.layout()
        layoutLayers(animated: false)
    }

    private func layoutLayers(animated: Bool) {
        let lines: CGFloat
        if wraps, text.length > 0 {
            let box = text.boundingRect(with: NSSize(width: max(1, bounds.width - Self.chevronRoom), height: .greatestFiniteMagnitude),
                                        options: [.usesLineFragmentOrigin])
            lines = max(1, (box.height / Self.lineHeight).rounded(.up))
        } else { lines = 1 }
        let lineBox = ceil(font.ascender - font.descender + font.leading)
        let textHeight = max(lineBox, lines * Self.lineHeight)
        let top = floor((AgentWorkLineRow.height - lineBox) / 2)
        let available = max(1, bounds.width - Self.chevronRoom)
        let width = min(slot.width, available)
        let timeString = (time.string as? NSAttributedString) ?? NSAttributedString()
        let timeWidth = ceil(timeString.size().width)
        let textWidth = wraps ? available - timeWidth : width
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in [slot.container, slot.base, slot.highlight] {
            layer.frame = CGRect(x: 0, y: 0, width: textWidth + 2, height: textHeight)
        }
        slot.container.frame.origin.y = top
        CATransaction.commit()
        let last = wraps ? (lines - 1) * Self.lineHeight : 0
        let lastWidth = wraps ? min(textWidth, lastLineWidth(width: textWidth)) : width
        contentWidth = min(available, wraps ? textWidth : width + timeWidth)
        let moves: [(CALayer, CGRect)] = [
            (time, CGRect(x: lastWidth, y: top + last, width: timeWidth + 2, height: lineBox)),
            (chevron, CGRect(x: contentWidth + 6, y: floor((AgentWorkLineRow.height - 10) / 2), width: 10, height: 10)),
        ]
        for (layer, frame) in moves {
            let from = layer.presentation()?.position ?? layer.position
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.bounds.size = frame.size
            layer.position = CGPoint(x: frame.midX, y: frame.midY)
            CATransaction.commit()
            // The time moves ahead of the new words, so it never sits on them as they arrive.
            guard animated, !Self.reduceMotion, from != layer.position else { continue }
            let move = CABasicAnimation(keyPath: "position")
            move.fromValue = from
            move.toValue = layer.position
            move.duration = Self.transitionDuration * Self.timePhase.length
            move.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
            layer.add(move, forKey: "move")
        }
        layoutBand()
        updateChevron(animated: false)
    }

    private func lastLineWidth(width: CGFloat) -> CGFloat {
        let storage = NSTextStorage(attributedString: text)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        guard manager.numberOfGlyphs > 0 else { return 0 }
        return ceil(manager.lineFragmentUsedRect(forGlyphAt: manager.numberOfGlyphs - 1, effectiveRange: nil).width)
    }

    private func updateChevron(animated: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(!animated || window == nil)
        CATransaction.setAnimationDuration(Self.reduceMotion ? 0 : 0.2)
        chevron.contents = AppIcon.chevronRight.image(size: 10, scale: AppIcon.inlineScale, theme: theme, tint: theme.fgDim)
        chevron.opacity = showsChevron ? 1 : 0
        chevron.setAffineTransform(chevronExpanded ? CGAffineTransform(rotationAngle: .pi / 2) : .identity)
        CATransaction.commit()
    }

    // MARK: Sweep

    /// The band is the bright copy of the words seen through a soft window that crosses
    /// them: a gradient mask whose position alone animates.
    private static let bandHalfWidth: CGFloat = 36

    private func layoutBand() {
        for slot in [slot] + leaving { place(band: slot) }
    }

    private func place(band slot: Slot) {
        let width = max(1, slot.highlight.bounds.width)
        let half = Self.bandHalfWidth
        let total = 2 * width + 2 * half
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        slot.band.bounds = CGRect(x: 0, y: 0, width: total, height: max(1, slot.highlight.bounds.height))
        let clear = NSColor.black.withAlphaComponent(0).cgColor, solid = NSColor.black.cgColor
        slot.band.colors = [clear, clear, solid, clear, clear]
        let edge = Double((total / 2 - half) / total)
        slot.band.locations = [0, NSNumber(value: edge), 0.5, NSNumber(value: 1 - edge), 1]
        slot.band.position = CGPoint(x: Self.bandCenter(progress: 0, width: width), y: slot.highlight.bounds.midY)
        CATransaction.commit()
    }

    /// Where the band's middle is at `progress` through a sweep: from just before the
    /// words to just past them, so it enters and leaves out of sight.
    static func bandCenter(progress: CGFloat, width: CGFloat) -> CGFloat {
        -bandHalfWidth + progress * (width + 2 * bandHalfWidth)
    }

    private var sweeps: Bool { shimmering && window != nil && !Self.reduceMotion && text.length > 0 }

    private func updateShimmer() {
        for slot in [slot] + leaving {
            slot.highlight.isHidden = !sweeps
            slot.band.removeAnimation(forKey: "sweep")
        }
        guard sweeps else { sweepEpoch = 0; return }
        if sweepEpoch == 0 { sweepEpoch = CACurrentMediaTime() }
        place(band: slot)
        let width = max(1, slot.highlight.bounds.width)
        let move = CABasicAnimation(keyPath: "position.x")
        move.fromValue = Self.bandCenter(progress: 0, width: width)
        move.toValue = Self.bandCenter(progress: 1, width: width)
        move.duration = Self.sweepDuration
        move.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        let cycle = CAAnimationGroup()
        cycle.animations = [move]
        cycle.duration = Self.sweepPeriod
        cycle.repeatCount = .infinity
        cycle.beginTime = slot.band.convertTime(sweepEpoch, from: nil)
        cycle.isRemovedOnCompletion = false
        slot.band.add(cycle, forKey: "sweep")
    }

    /// For stills of the motion: the words as they stand `progress` through a change of
    /// words, and the band `sweep` through its pass; nil leaves that motion out.
    func pose(transition progress: CGFloat?, sweep: CGFloat?) {
        layoutLayers(animated: false)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for slot in [slot] + leaving {
            slot.container.removeAnimation(forKey: "transition")
            slot.band.removeAnimation(forKey: "sweep")
        }
        if progress != nil, leaving.isEmpty, let previousText {
            let outgoing = Slot()
            layer?.insertSublayer(outgoing.container, below: slot.container)
            fill(outgoing, with: previousText)
            outgoing.container.frame = slot.container.frame
            for layer in [outgoing.base, outgoing.highlight] { layer.frame = CGRect(origin: .zero, size: CGSize(width: outgoing.width + 2, height: slot.base.bounds.height)) }
            leaving.append(outgoing)
        }
        if let progress, let outgoing = leaving.last {
            let gone = Self.leavingPhase.eased(progress), come = Self.arrivingPhase.eased(progress)
            outgoing.container.opacity = Float(1 - gone)
            outgoing.container.setAffineTransform(CGAffineTransform(translationX: 0, y: -Self.rise * gone))
            slot.container.opacity = Float(come)
            slot.container.setAffineTransform(CGAffineTransform(translationX: 0, y: Self.rise * (1 - come)))
            // The time slides from the old words' end to the new.
            time.frame.origin.x = outgoing.width + (time.frame.origin.x - outgoing.width) * Self.timePhase.eased(progress)
        } else {
            for old in leaving { old.container.removeFromSuperlayer() }
            leaving.removeAll()
            slot.container.opacity = 1
            slot.container.setAffineTransform(.identity)
        }
        for slot in [slot] + leaving {
            slot.highlight.isHidden = sweep == nil
            if let sweep {
                place(band: slot)
                slot.band.position.x = Self.bandCenter(progress: sweep, width: max(1, slot.highlight.bounds.width))
            }
        }
        CATransaction.commit()
    }
}

/// VoiceOver hears what the agent is doing now, politely and at most every few seconds,
/// rather than every step of a fast stretch.
@MainActor
final class AgentWorkAnnouncer {
    static let shared = AgentWorkAnnouncer()
    static let interval: Duration = .seconds(5)
    private var pending: (text: String, element: NSView)?
    private var lastSpoken: String?
    private var waiting: Task<Void, Never>?
    /// Off unless VoiceOver runs; tests turn it on.
    var enabled: () -> Bool = { NSWorkspace.shared.isVoiceOverEnabled }
    /// What was announced, newest last, for tests.
    private(set) var spoken: [String] = []
    var post: (String, NSView) -> Void = { text, element in
        NSAccessibility.post(element: element, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.low.rawValue])
    }

    func announce(_ text: String, from element: NSView) {
        guard enabled(), text != lastSpoken else { return }
        pending = (text, element)
        guard waiting == nil else { return }
        speak()
        waiting = Task { [weak self] in
            try? await Task.sleep(for: Self.interval)
            guard let self, !Task.isCancelled else { return }
            self.waiting = nil
            if self.pending != nil { self.announce(self.pending?.text ?? "", from: self.pending?.element ?? element) }
        }
    }

    private func speak() {
        guard let pending, pending.element.window != nil else { self.pending = nil; return }
        self.pending = nil
        lastSpoken = pending.text
        spoken.append(pending.text)
        post(pending.text, pending.element)
    }

    func reset() {
        waiting?.cancel()
        waiting = nil
        pending = nil
        lastSpoken = nil
        spoken.removeAll()
    }
}
