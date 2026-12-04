import AppKit
import QuartzCore
import AgentCore

/// The agent's questions above the composer, one step per question: its options as cards,
/// a written answer, and the form's own decisions. Next and Back slide between steps, the
/// dots in the footer jump to one, and the last step submits. A form retains local edits
/// while unrelated streaming snapshots arrive.
@MainActor
final class AgentQuestionView: ThemedView, NSTextFieldDelegate {
    var onAnswer: ((String, [String: [String]], Bool) -> Void)?
    /// Answers a form whose request offered decisions, such as an MCP server's: the decision's
    /// token, with the answers when it submits them.
    var onDecision: ((String, String, [String: [String]]?) -> Void)?
    var onChange: (() -> Void)?
    /// Asks the pane to lay the form out again after a step changed its height, animated
    /// over the given duration when it isn't zero.
    var onResize: ((TimeInterval) -> Void)?
    /// The Submit Answers shortcut as the user's keymap shows it, for the footer's hint.
    var submitKey: String? { didSet { if submitKey != oldValue { updateFooter() } } }
    /// Option cards line up with the other panels' rows, and text with their icon column.
    private static let inset = AgentPanelMetrics.inset
    private static let footerHeight: CGFloat = 48
    /// How far a step slides as it comes in or leaves.
    private static let slide: CGFloat = 36
    /// A choice in a single-choice question moves on after this pause, so the click shows.
    private static let advanceDelay: Duration = .milliseconds(240)
    private let card = AgentSurfaceCard(.panel)
    private let scroll = NSScrollView()
    private let content = AgentFlippedView()
    private let footerRule = NSView()
    /// Next on every step but the last, where it submits.
    private let primary = PillButton("Submit answers", style: .primary)
    private let back = PillButton("Back", style: .normal)
    private let cancel = PillButton("Cancel", style: .plain)
    private let decline = PillButton("Decline", style: .plain)
    /// Cancel and Decline, when the footer is too narrow to show them as buttons.
    private let more = PillButton("", style: .plain)
    private let steps = AgentStepIndicator()
    private var submitTitle = "Submit answers"
    private var submitToolTip: String?
    private var interaction: AgentApprovalRequest?
    /// The request whose saved answers were put back; later snapshots never overwrite edits.
    private var restoredRequest: String?
    /// The form's shortcut, or why it can't move on yet.
    private let status = makeLabel("", font: AppFont.footnote)
    private var failure: String?
    private var blocks: [AgentQuestionBlock] = []
    private var requestID: String?
    private var form: AgentQuestionnaire?
    /// The question on screen.
    private var step = 0
    /// The steps sliding out and in; layout leaves both to their animation.
    private var transition: (leaving: AgentQuestionBlock, entering: AgentQuestionBlock)?
    private var autoAdvance: Task<Void, Never>?
    /// The height the pane last asked for, so typing relays the pane out only on a new line.
    private var reportedHeight: CGFloat = 0

    private var lastStep: Bool { step >= blocks.count - 1 }
    private var current: AgentQuestionBlock? { blocks.indices.contains(step) ? blocks[step] : nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        isHidden = true
        content.wantsLayer = true
        scroll.documentView = content
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        footerRule.wantsLayer = true
        status.lineBreakMode = .byTruncatingTail
        addSubview(card)
        decline.isHidden = true
        back.isHidden = true
        back.toolTip = "Previous question"
        more.isHidden = true
        more.imagePosition = .imageOnly
        more.toolTip = "More choices"
        more.setAccessibilityLabel("More choices")
        more.onPress = { [weak self] in self?.showMoreMenu() }
        for view in [scroll, footerRule, steps, primary, back, cancel, decline, more, status] as [NSView] {
            card.addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = true
        }
        // Next and Submit read as the step forward by weight too, which holds when an
        // inactive window greys the accent bezel; Decline and Cancel stay borderless.
        primary.font = AppFont.system(13, weight: .semibold)
        primary.onPress = { [weak self] in self?.advance() }
        back.onPress = { [weak self] in guard let self else { return }; self.go(to: self.step - 1) }
        cancel.onPress = { [weak self] in
            guard let self else { return }
            if self.interaction?.only(.cancel) != nil { self.decide(.cancel) } else { self.answer(cancelled: true) }
        }
        decline.onPress = { [weak self] in self?.decide(.decline) }
        steps.onSelect = { [weak self] index in self?.go(to: index) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The current step's full height at `width`; the pane caps it and the step scrolls.
    func preferredHeight(for width: CGFloat) -> CGFloat {
        guard form != nil, let current else { return 0 }
        reportedHeight = Self.inset * 2 + current.height(for: width - Self.inset * 2) + 8 + footerHeight(for: footerPlan(width: width))
        return reportedHeight
    }

    /// How the footer fits a width: on one row with the dots, or with the dots and hint on
    /// a row above the buttons, and with Cancel and Decline folded into a menu and the
    /// primary title shortened when even the buttons alone don't fit.
    struct FooterPlan: Equatable {
        var stacked = false
        var collapsed = false
        var shortTitle = false
    }

    /// The footer's room for buttons, from the trailing margin to the leading one.
    private static func buttonRoom(_ width: CGFloat) -> CGFloat { width - (inset + AgentPanelMetrics.iconX - 4) - inset - AgentPanelMetrics.iconX }

    func footerPlan(width: CGFloat) -> FooterPlan {
        let room = Self.buttonRoom(width)
        let stepsWidth = steps.isHidden ? 0 : steps.preferredWidth + 12
        var plan = FooterPlan()
        if buttonsWidth(plan) + stepsWidth <= room { return plan }
        plan.stacked = !steps.isHidden || !status.stringValue.isEmpty
        if buttonsWidth(plan) <= room { return plan }
        if !cancel.isHidden || !decline.isHidden { plan.collapsed = true }
        if buttonsWidth(plan) <= room { return plan }
        plan.shortTitle = lastStep && submitTitle == "Submit answers"
        return plan
    }

    private func footerHeight(for plan: FooterPlan) -> CGFloat { Self.footerHeight + (plan.stacked ? Self.stackedRow : 0) }
    /// The row the dots and hint take above the buttons in a narrow footer.
    private static let stackedRow: CGFloat = 22

    /// The footer's buttons, trailing first, with their padding, as `plan` shows them.
    private func footerButtons(_ plan: FooterPlan) -> [(PillButton, CGFloat)] {
        var buttons: [(PillButton, CGFloat)] = [(primary, 8)]
        if !back.isHidden { buttons.append((back, 8)) }
        if plan.collapsed { buttons.append((more, 0)) }
        else {
            if !cancel.isHidden { buttons.append((cancel, 0)) }
            if !decline.isHidden { buttons.append((decline, 8)) }
        }
        return buttons
    }

    private func buttonsWidth(_ plan: FooterPlan) -> CGFloat {
        let buttons = footerButtons(plan)
        return buttons.reduce(0) { $0 + buttonWidth($1.0, padding: $1.1, plan: plan) } + CGFloat(max(0, buttons.count - 1)) * 6
    }

    private func buttonWidth(_ button: PillButton, padding: CGFloat, plan: FooterPlan) -> CGFloat {
        if button === more { return 28 }
        guard button === primary else { return ceil(button.fittingSize.width) + padding }
        // Measured for the title the step wants, whatever the button shows now.
        func text(_ title: String) -> CGFloat { (title as NSString).size(withAttributes: [.font: primary.font ?? AppFont.body]).width }
        let wanted = plan.shortTitle ? "Submit" : lastStep ? submitTitle : "Next"
        return ceil(primary.fittingSize.width - text(primary.title) + text(wanted)) + padding
    }

    /// Cancel and Decline as a menu, for a footer too narrow for them.
    private func showMoreMenu() {
        var items: [NSMenuItem] = []
        for button in [decline, cancel] where !button.isHidden {
            let item = ClosureMenuItem(button.title) { [weak button] in button?.onPress?() }
            item.toolTip = button.toolTip
            item.isEnabled = button.isEnabled
            items.append(item)
        }
        NSMenu.make(items).popUp(below: more)
    }

    /// The footer's choices folded into its menu, by title, for tests and VoiceOver checks.
    var foldedChoices: [String] { more.isHidden ? [] : [decline, cancel].filter { !$0.isHidden }.map(\.title) }

    func update(_ item: AgentChatItem?, enabled: Bool) {
        primary.isEnabled = enabled
        back.isEnabled = enabled
        cancel.isEnabled = enabled
        decline.isEnabled = enabled
        steps.isEnabled = enabled
        blocks.forEach { $0.isEnabled = enabled }
        guard requestID != item?.id || form != item?.questionnaire else { return }
        if requestID != item?.id { step = 0 }
        requestID = item?.id
        form = item?.questionnaire
        // An MCP form offers its own submit, decline and cancel; a question form the usual two.
        interaction = item?.interaction
        decline.title = interaction?.only(.decline)?.label ?? "Decline"
        decline.toolTip = interaction?.only(.decline)?.consequence
        decline.isHidden = interaction?.only(.decline) == nil
        submitTitle = interaction?.only(.submit)?.label ?? "Submit answers"
        submitToolTip = interaction?.only(.submit)?.consequence
        cancel.title = interaction?.only(.cancel)?.label ?? "Cancel"
        cancel.toolTip = interaction?.only(.cancel)?.consequence
        endTransition()
        autoAdvance?.cancel()
        blocks.forEach { $0.removeFromSuperview() }
        blocks = []
        failure = nil
        guard let form else { isHidden = true; return }
        isHidden = false
        let count = form.questions.count
        blocks = form.questions.enumerated().map { index, question in
            let block = AgentQuestionBlock(question: question, position: count > 1 ? (index + 1, count) : nil,
                                           target: self, action: #selector(choiceChanged(_:)))
            block.field.delegate = self
            block.isEnabled = enabled
            content.addSubview(block)
            return block
        }
        step = min(step, max(0, count - 1))
        applyColors()
        updateControls(animated: false)
        needsLayout = true
    }

    var answers: [String: [String]] {
        Dictionary(uniqueKeysWithValues: blocks.map { ($0.question.id, $0.answer) })
    }

    /// Secrets are deliberately excluded from persisted local form drafts.
    var savedAnswers: [String: [String: [String]]] {
        guard let requestID, let form else { return [:] }
        let secrets = Set(form.questions.filter(\.secret).map(\.id))
        return [requestID: answers.filter { !secrets.contains($0.key) }]
    }

    /// Puts a form's saved answers back once, when it is first shown, and opens the first
    /// question still without an answer; edits made since are never replaced by an older draft.
    func restore(_ saved: [String: [String: [String]]]) {
        guard let requestID, restoredRequest != requestID, let values = saved[requestID] else { return }
        restoredRequest = requestID
        for (id, answers) in values {
            guard let block = blocks.first(where: { $0.question.id == id }) else { continue }
            let labels = Set(block.choices.map(\.title))
            let written = answers.filter { !labels.contains($0) }.joined(separator: ", ")
            // A single choice is either an option or a written answer, never both.
            let chosen = block.question.multiple || written.isEmpty ? answers : []
            block.choices.forEach { $0.state = chosen.contains($0.title) ? .on : .off }
            block.field.stringValue = written
            block.refresh()
        }
        go(to: blocks.firstIndex { $0.answer.isEmpty } ?? max(0, blocks.count - 1), animated: false)
        updateControls(animated: false)
        needsLayout = true
    }

    @objc private func choiceChanged(_ sender: NSButton) {
        guard let block = blocks.first(where: { $0.choices.contains { $0 === sender } }) else { return }
        restoredRequest = requestID
        if !block.question.multiple, sender.state == .on {
            block.choices.filter { $0 !== sender }.forEach { $0.state = .off }
            block.field.stringValue = ""
            needsLayout = true
        }
        block.refresh()
        failure = nil
        updateControls(animated: true)
        onChange?()
        // Clicking an option of a single-choice question answers it, so the form moves on;
        // arrow keys only move the choice and leave the step where it is.
        if !block.question.multiple, sender.state == .on, block === current, !lastStep,
           NSApp.currentEvent?.type == .leftMouseUp {
            autoAdvance?.cancel()
            let from = step
            autoAdvance = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.advanceDelay)
                guard let self, !Task.isCancelled, self.step == from, self.current === block, !block.answer.isEmpty else { return }
                self.go(to: from + 1)
            }
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        // Writing an answer to a single-choice question replaces the chosen option, so
        // what the form shows is what it sends.
        restoredRequest = requestID
        autoAdvance?.cancel()
        if let field = obj.object as? NSTextField, let block = blocks.first(where: { $0.field === field }) {
            if !block.question.multiple, !field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                block.choices.forEach { $0.state = .off }
            }
            block.refresh()
        }
        failure = nil
        updateControls(animated: true)
        needsLayout = true
        // A written answer that wraps to another line grows the step.
        let reported = reportedHeight
        if preferredHeight(for: bounds.width) != reported { onResize?(0) }
        onChange?()
    }

    func controlTextDidBeginEditing(_ obj: Notification) { focusChanged(obj, editing: true) }
    func controlTextDidEndEditing(_ obj: Notification) { focusChanged(obj, editing: false) }

    private func focusChanged(_ obj: Notification, editing: Bool) {
        guard let field = obj.object as? NSTextField, let block = blocks.first(where: { $0.field === field }) else { return }
        block.fieldFocused = editing
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        // Return adds a line to a written answer; the Submit Answers shortcut moves on.
        guard commandSelector == #selector(NSResponder.insertNewline(_:)), !(control is NSSecureTextField) else { return false }
        textView.insertNewlineIgnoringFieldEditor(nil)
        return true
    }

    /// Moves to the next question, or submits on the last, as the primary button does;
    /// false when there's no form.
    @discardableResult
    func submitAnswers() -> Bool {
        guard !isHidden, form != nil, primary.isEnabled else { return false }
        advance()
        return true
    }

    /// Next: a required question needs its answer first. On the last step, Submit.
    private func advance() {
        autoAdvance?.cancel()
        guard let current else { return }
        if lastStep { answer(cancelled: false); return }
        guard !current.question.required || !current.answer.isEmpty else {
            fail("Answer this question to continue.", at: current)
            return
        }
        go(to: step + 1)
    }

    private func answer(cancelled: Bool) {
        guard let requestID, let form else { return }
        do { try form.validate(answers: answers, cancelled: cancelled) } catch {
            let missing = blocks.filter { $0.question.required && $0.answer.isEmpty }
            let message = missing.count == 1 && blocks.count > 1 ? "One required question has no answer yet."
                : missing.count > 1 ? "\(missing.count) required questions have no answer yet." : "Answer each required question first."
            if let first = missing.first, let index = blocks.firstIndex(where: { $0 === first }) { go(to: index) }
            fail(message, at: missing.first)
            return
        }
        if !cancelled, let submit = interaction?.only(.submit) {
            onDecision?(requestID, submit.id, answers)
            return
        }
        onAnswer?(requestID, cancelled ? [:] : answers, cancelled)
    }

    private func decide(_ kind: AgentApprovalDecision.Kind) {
        guard let requestID, let decision = interaction?.only(kind) else { return }
        onDecision?(requestID, decision.id, nil)
    }

    private func fail(_ message: String, at block: AgentQuestionBlock?) {
        failure = message
        updateFooter()
        if let block { focus(block) }
        NSAccessibility.post(element: status, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    // MARK: Steps

    /// Shows question `target`: the current one slides out on one side as it slides in on
    /// the other, and the card grows or shrinks to the new question's height alongside.
    private func go(to target: Int, animated: Bool = true) {
        guard blocks.indices.contains(target), target != step || transition != nil, let leaving = current else { return }
        autoAdvance?.cancel()
        endTransition()
        guard target != step else { return }
        let forward = target > step
        let hadFocus = ownsFocus
        step = target
        failure = nil
        let entering = blocks[step]
        let duration = animated && window != nil ? InterfaceMotion.duration(theme.interface.animationStyle) : 0
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        updateControls(animated: duration > 0)
        entering.isHidden = false
        entering.alphaValue = 1
        let width = max(1, bounds.width - Self.inset * 2)
        let final = NSRect(x: Self.inset, y: 4, width: width, height: entering.height(for: width))
        if duration > 0 {
            // Both steps stay where the animation puts them until it ends.
            transition = (leaving, entering)
            let dx = forward ? Self.slide : -Self.slide
            entering.frame = final.offsetBy(dx: dx, dy: 0)
            entering.alphaValue = 0
            onResize?(duration)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
                entering.animator().frame = final
                entering.animator().alphaValue = 1
                leaving.animator().frame = leaving.frame.offsetBy(dx: -dx, dy: 0)
                leaving.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.transition?.entering === entering else { return }
                    self.endTransition()
                }
            }
        } else {
            leaving.isHidden = true
            entering.frame = final
            needsLayout = true
            onResize?(0)
        }
        if hadFocus { focus(entering) }
        if animated {
            NSAccessibility.post(element: entering, notification: .announcementRequested, userInfo: [
                .announcement: "Question \(step + 1) of \(blocks.count): \(entering.question.title)",
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ])
        }
    }

    /// Settles a running step change: the leaving step hides and both go back to layout.
    private func endTransition() {
        guard let (leaving, entering) = transition else { return }
        transition = nil
        leaving.isHidden = leaving !== current
        leaving.alphaValue = 1
        entering.alphaValue = 1
        needsLayout = true
    }

    private var ownsFocus: Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return responder.isDescendant(of: self)
    }

    private func focus(_ block: AgentQuestionBlock) {
        window?.makeFirstResponder(block.choices.first { $0.state == .on } ?? block.choices.first ?? block.field)
    }

    /// Back, Next or Submit, and the dots, for the current step.
    private func updateControls(animated: Bool) {
        back.isHidden = step == 0
        let title = lastStep ? submitTitle : "Next"
        if primary.title != title { primary.title = title }
        primary.toolTip = lastStep ? submitToolTip : "Next question"
        steps.isHidden = blocks.count < 2
        steps.update(count: blocks.count, current: step, answered: blocks.map { !$0.answer.isEmpty },
                     duration: animated ? InterfaceMotion.duration(theme.interface.animationStyle) : 0)
        updateFooter()
        needsLayout = true
    }

    /// The footer says how to move on, or what the form still needs.
    private func updateFooter() {
        if let failure {
            status.stringValue = failure
        } else if let submitKey {
            status.stringValue = lastStep ? "\(submitKey) to submit" : "\(submitKey) for next"
        } else {
            status.stringValue = ""
        }
        status.toolTip = status.stringValue
        status.setAccessibilityValue(status.stringValue)
        status.textColor = failure != nil ? theme.danger : theme.fgDim
    }

    override func layout() {
        super.layout()
        card.frame = bounds
        let inset = Self.inset
        let width = max(1, bounds.width - inset * 2)
        let buttonY = bounds.height - 10 - 28
        let plan = footerPlan(width: bounds.width)
        let primaryTitle = plan.shortTitle ? "Submit" : lastStep ? submitTitle : "Next"
        if primary.title != primaryTitle { primary.title = primaryTitle }
        primary.setAccessibilityLabel(plan.shortTitle ? submitTitle : nil)
        more.isHidden = !plan.collapsed
        if plan.collapsed {
            more.image = AppIcon.ellipsis.image(size: 14, scale: AppIcon.inlineScale)
            cancel.frame = .zero
            decline.frame = .zero
        }
        // The footer's buttons line up from the trailing edge: the primary one, Back, Cancel,
        // then the request's own Decline, or the menu that holds those two.
        var x = bounds.width - (inset + AgentPanelMetrics.iconX - 4)
        for (button, padding) in footerButtons(plan) {
            let buttonWidth = buttonWidth(button, padding: padding, plan: plan)
            x -= buttonWidth
            button.frame = NSRect(x: x, y: buttonY, width: buttonWidth, height: 28)
            x -= 6
        }
        for button in [back, cancel, decline] where button.isHidden { button.frame = .zero }
        // Hidden under the menu, Cancel and Decline stay out of the key loop and VoiceOver.
        cancel.alphaValue = plan.collapsed ? 0 : 1
        decline.alphaValue = plan.collapsed ? 0 : 1
        cancel.setAccessibilityElement(!plan.collapsed)
        decline.setAccessibilityElement(!plan.collapsed)
        cancel.refusesFirstResponder = plan.collapsed
        decline.refusesFirstResponder = plan.collapsed
        let textX = inset + AgentPanelMetrics.iconX
        var statusX = textX
        // In a narrow footer the dots and hint sit on their own row, above the buttons.
        let textY = plan.stacked ? buttonY - Self.stackedRow : buttonY
        let textEnd = plan.stacked ? bounds.width - textX : x - 2
        if !steps.isHidden {
            steps.frame = NSRect(x: textX, y: textY + 9, width: steps.preferredWidth, height: 10)
            statusX = steps.frame.maxX + 12
        }
        status.frame = NSRect(x: statusX, y: textY + 6, width: max(0, textEnd - statusX), height: 16)
        let footerTop = bounds.height - footerHeight(for: plan)
        scroll.frame = NSRect(x: 0, y: inset, width: bounds.width, height: max(0, footerTop - inset))
        var height: CGFloat = 0
        for (index, block) in blocks.enumerated() {
            if let transition, block === transition.leaving { continue }
            block.isHidden = index != step
            guard index == step else { continue }
            height = block.height(for: width)
            if transition == nil { block.frame = NSRect(x: inset, y: 4, width: width, height: height) }
        }
        content.frame = NSRect(x: 0, y: 0, width: max(1, scroll.contentSize.width), height: max(1, height + 8))
        // A hairline marks where the question scrolls under the footer, only when it does.
        footerRule.isHidden = content.frame.height <= scroll.frame.height + 1
        footerRule.frame = NSRect(x: 0, y: footerTop, width: bounds.width, height: 1)
    }

    private func applyColors() {
        cancel.setTitleColor(theme.fgMuted)
        decline.setTitleColor(theme.fgMuted)
        footerRule.layer?.backgroundColor = theme.separator.cgColor
        steps.palette = theme
        blocks.forEach { $0.apply(theme) }
        status.textColor = failure != nil ? theme.danger : theme.fgDim
    }

    override func themeDidChange() {
        appearance = theme.nsAppearance
        card.theme = theme
        applyColors()
    }
}

/// A dot per question under the form: the current one is a wider accent capsule and the
/// answered ones are brighter. Its layers animate between steps; a click opens that step.
@MainActor
private final class AgentStepIndicator: NSView {
    var onSelect: ((Int) -> Void)?
    var isEnabled = true
    var palette: AgentTheme = .shared { didSet { refresh(duration: 0) } }
    private var dots: [CALayer] = []
    private var current = 0
    private var answered: [Bool] = []
    private static let dot: CGFloat = 6
    private static let wide: CGFloat = 18
    private static let gap: CGFloat = 5

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        // The step's own line says which question this is; the dots only show it.
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var preferredWidth: CGFloat {
        dots.isEmpty ? 0 : Self.wide + CGFloat(dots.count - 1) * (Self.dot + Self.gap)
    }

    func update(count: Int, current: Int, answered: [Bool], duration: TimeInterval) {
        if dots.count != count {
            dots.forEach { $0.removeFromSuperlayer() }
            dots = (0..<count).map { _ in
                let dot = CALayer()
                dot.cornerRadius = Self.dot / 2
                dot.cornerCurve = .continuous
                layer?.addSublayer(dot)
                return dot
            }
        }
        let changed = current != self.current || answered != self.answered
        self.current = current
        self.answered = answered
        refresh(duration: changed ? duration : 0)
    }

    override func layout() {
        super.layout()
        refresh(duration: 0)
    }

    private func refresh(duration: TimeInterval) {
        CATransaction.begin()
        CATransaction.setDisableActions(duration == 0)
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1))
        var x: CGFloat = 0
        let y = floor((bounds.height - Self.dot) / 2)
        for (index, dot) in dots.enumerated() {
            let width = index == current ? Self.wide : Self.dot
            dot.frame = CGRect(x: x, y: y, width: width, height: Self.dot)
            let done = answered.indices.contains(index) && answered[index]
            dot.backgroundColor = (index == current ? palette.accent
                : palette.fg.withAlphaComponent(done ? 0.55 : 0.18)).cgColor
            x += width + Self.gap
        }
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        let x = convert(event.locationInWindow, from: nil).x
        // Each dot owns the gap after it, so a click between two never misses.
        guard let index = dots.firstIndex(where: { x < $0.frame.maxX + Self.gap / 2 }) else { return }
        onSelect?(index)
    }

    override func resetCursorRects() {
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }
}


/// One question: a line of its header and position, its title, an option card per choice
/// and a written answer.
@MainActor
private final class AgentQuestionBlock: NSView {
    let question: AgentQuestionnaire.Question
    let meta: NSTextField
    let title: NSTextField
    let choices: [AgentQuestionOption]
    let answerBox: AgentAnswerBox
    var field: NSTextField { answerBox.field }
    private let position: (Int, Int)?
    private static let titleX = AgentPanelMetrics.iconX
    private static let optionGap: CGFloat = 4

    override var isFlipped: Bool { true }

    var isEnabled = true {
        didSet {
            choices.forEach { $0.isEnabled = isEnabled }
            field.isEnabled = isEnabled
        }
    }

    var fieldFocused: Bool {
        get { answerBox.focused }
        set { answerBox.focused = newValue }
    }

    /// What the question sends: its chosen options, then the written answer; a written
    /// answer to a single choice replaces the option.
    var answer: [String] {
        var values = choices.filter { $0.state == .on }.map(\.title)
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { values = question.multiple ? values + [text] : [text] }
        return values
    }

    init(question: AgentQuestionnaire.Question, position: (Int, Int)?, target: AnyObject, action: Selector) {
        self.question = question
        self.position = position
        meta = makeLabel("", font: AppFont.footnoteMedium)
        title = NSTextField(wrappingLabelWithString: question.title)
        title.font = AppFont.header
        title.isSelectable = true
        choices = question.options.map { AgentQuestionOption(option: $0, multiple: question.multiple, target: target, action: action) }
        answerBox = AgentAnswerBox(secret: question.secret)
        answerBox.field.placeholderString = question.options.isEmpty ? "Your answer" : "Or write your own answer"
        answerBox.field.setAccessibilityLabel(question.title)
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(question.header ?? question.title)
        for view in [meta, title, answerBox] + choices as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(view)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The small line above the title: the provider's header, the question's place in
    /// the form, and how it is answered.
    private var metaParts: (header: String?, rest: String) {
        var rest: [String] = []
        if let position { rest.append("\(position.0) of \(position.1)") }
        if question.multiple, !question.options.isEmpty { rest.append("Choose any") }
        if !question.required { rest.append("Optional") }
        return (question.header, rest.joined(separator: " · "))
    }

    private var hasMeta: Bool { metaParts.header != nil || !metaParts.rest.isEmpty }

    /// Shows the answer's state after its options or text changed.
    func refresh() {
        answerBox.chosen = !question.multiple && !question.options.isEmpty
            && !field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        choices.forEach { $0.needsDisplay = true }
    }

    func height(for width: CGFloat) -> CGFloat { place(width: width, apply: false) }

    override func layout() {
        super.layout()
        _ = place(width: bounds.width, apply: true)
    }

    /// Measures, and optionally positions, every control at `width`.
    private func place(width: CGFloat, apply: Bool) -> CGFloat {
        var y: CGFloat = 0
        let textWidth = max(1, width - Self.titleX * 2)
        meta.isHidden = !hasMeta
        if hasMeta {
            if apply { meta.frame = NSRect(x: Self.titleX, y: y, width: textWidth, height: 15) }
            y += 15 + 4
        }
        let titleHeight = max(17, measureText(title.attributedStringValue, textWidth))
        if apply { title.frame = NSRect(x: Self.titleX - 2, y: y, width: textWidth + 4, height: titleHeight + 2) }
        y += titleHeight + 10
        for choice in choices {
            let height = choice.height(for: width)
            if apply { choice.frame = NSRect(x: 0, y: y, width: width, height: height) }
            y += height + Self.optionGap
        }
        if !choices.isEmpty { y += 2 }
        let boxHeight = answerBox.height(for: width)
        if apply { answerBox.frame = NSRect(x: 0, y: y, width: width, height: boxHeight) }
        return y + boxHeight
    }

    func apply(_ theme: AgentTheme) {
        let parts = metaParts
        let line = NSMutableAttributedString()
        if let header = parts.header {
            line.append(NSAttributedString(string: header.uppercased(), attributes: [
                .font: AppFont.footnoteMedium, .foregroundColor: theme.accent, .kern: 0.4,
            ]))
        }
        if !parts.rest.isEmpty {
            line.append(NSAttributedString(string: (parts.header == nil ? "" : "  ·  ") + parts.rest,
                                           attributes: [.font: AppFont.footnote, .foregroundColor: theme.fgDim]))
        }
        meta.attributedStringValue = line
        title.textColor = theme.fg
        choices.forEach { $0.palette = theme }
        answerBox.apply(theme)
    }
}

/// One option of a question as a card: an indicator, its label, a Recommended badge when
/// the provider marks one, and its description; the whole card toggles. It stays a real
/// radio button or checkbox, so state, keyboard and accessibility come from AppKit, and
/// its title stays the provider's label, which is what the answer sends.
@MainActor
private final class AgentQuestionOption: NSButton {
    let option: AgentQuestionnaire.Option
    let multiple: Bool
    private let label: NSTextField
    private let detail: NSTextField?
    /// The label without a trailing "(Recommended)", which shows as a badge instead.
    private let shownLabel: String
    private let recommended: Bool
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    var palette: AgentTheme = .shared { didSet { applyColors() } }

    private static let padX: CGFloat = AgentPanelMetrics.iconX
    private static let padY: CGFloat = 8
    private static let textX: CGFloat = AgentPanelMetrics.textX
    private static let indicator: CGFloat = 16
    private static let badgeText = "Recommended"
    private static var badgeSize: NSSize {
        let size = (badgeText as NSString).size(withAttributes: [.font: AppFont.footnoteMedium])
        return NSSize(width: ceil(size.width) + 14, height: 18)
    }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { false }
    override var state: NSControl.StateValue { didSet { applyColors() } }
    override var isHighlighted: Bool { didSet { needsDisplay = true } }
    override var isEnabled: Bool { didSet { alphaValue = isEnabled ? 1 : 0.55 } }

    init(option: AgentQuestionnaire.Option, multiple: Bool, target: AnyObject, action: Selector) {
        self.option = option
        self.multiple = multiple
        let (shown, recommended) = Self.split(option.label)
        shownLabel = shown
        self.recommended = recommended
        label = NSTextField(wrappingLabelWithString: shown)
        label.font = AppFont.bodyMedium
        if let description = option.description, !description.isEmpty {
            let detail = NSTextField(wrappingLabelWithString: description)
            detail.font = AppFont.small
            self.detail = detail
        } else {
            detail = nil
        }
        super.init(frame: .zero)
        setButtonType(multiple ? .switch : .radio)
        isBordered = false
        title = option.label
        self.target = target
        self.action = action
        focusRingType = .default
        toolTip = option.description
        setAccessibilityHelp(option.description)
        for view in [label, detail].compactMap({ $0 }) {
            view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(view)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// A trailing "(Recommended)" in any case becomes the badge.
    private static func split(_ label: String) -> (String, Bool) {
        let suffix = "(recommended)"
        let trimmed = label.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasSuffix(suffix) else { return (label, false) }
        let shown = String(trimmed.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
        return shown.isEmpty ? (label, false) : (shown, true)
    }

    /// The labels and badge sit in the card; a click anywhere on it is the button's.
    override func hitTest(_ point: NSPoint) -> NSView? {
        !isHidden && frame.contains(point) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    private var labelWidth: (CGFloat) -> CGFloat {
        { [recommended] width in max(1, width - Self.textX - Self.padX - (recommended ? Self.badgeSize.width + 8 : 0)) }
    }

    func height(for width: CGFloat) -> CGFloat {
        var height = Self.padY + max(Self.indicator, measureText(label.attributedStringValue, labelWidth(width)))
        if let detail { height += 2 + measureText(detail.attributedStringValue, max(1, width - Self.textX - Self.padX)) }
        return ceil(height + Self.padY)
    }

    override func layout() {
        super.layout()
        let labelHeight = measureText(label.attributedStringValue, labelWidth(bounds.width))
        label.frame = NSRect(x: Self.textX - 2, y: Self.padY, width: labelWidth(bounds.width) + 4, height: labelHeight + 1)
        if let detail {
            let width = max(1, bounds.width - Self.textX - Self.padX)
            let height = measureText(detail.attributedStringValue, width)
            detail.frame = NSRect(x: Self.textX - 2, y: Self.padY + max(Self.indicator, labelHeight) + 2, width: width + 4, height: height + 1)
        }
    }

    private func applyColors() {
        label.textColor = palette.fg
        detail?.textColor = state == .on ? palette.fgMuted : palette.fgDim
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let theme = palette
        let selected = state == .on
        let radius = AgentPanelMetrics.rowRadius
        let card = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        let fill: NSColor = selected ? theme.accent.withAlphaComponent(isHighlighted ? 0.22 : 0.14)
            : isHighlighted ? theme.selection : hovered && isEnabled ? theme.rowFill : .clear
        fill.setFill()
        card.fill()
        (selected ? theme.accent.withAlphaComponent(0.6) : theme.rowBorder).setStroke()
        card.lineWidth = 1
        card.stroke()

        // The indicator centers on the label's first line.
        let lineHeight = ceil(AppFont.bodyMedium.ascender - AppFont.bodyMedium.descender + AppFont.bodyMedium.leading)
        let side = Self.indicator
        let box = NSRect(x: Self.padX, y: Self.padY + floor((lineHeight - side) / 2) + 1, width: side, height: side)
        if multiple {
            let shape = NSBezierPath(roundedRect: box.insetBy(dx: 1, dy: 1), xRadius: 4, yRadius: 4)
            if selected {
                theme.accent.setFill(); shape.fill()
                AppIcon.check.image(size: 10, theme: theme, tint: theme.accentForeground)?
                    .draw(in: box.insetBy(dx: 3, dy: 3), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            } else {
                theme.fgDim.setStroke(); shape.lineWidth = 1.5; shape.stroke()
            }
        } else {
            let ring = NSBezierPath(ovalIn: box.insetBy(dx: 1, dy: 1))
            if selected {
                theme.accent.setFill(); ring.fill()
                theme.accentForeground.setFill()
                NSBezierPath(ovalIn: box.insetBy(dx: 5, dy: 5)).fill()
            } else {
                theme.fgDim.setStroke(); ring.lineWidth = 1.5; ring.stroke()
            }
        }

        if recommended {
            let size = Self.badgeSize
            let badge = NSRect(x: bounds.width - Self.padX - size.width, y: Self.padY + floor((lineHeight - size.height) / 2),
                               width: size.width, height: size.height)
            theme.accent.withAlphaComponent(0.16).setFill()
            NSBezierPath(roundedRect: badge, xRadius: size.height / 2, yRadius: size.height / 2).fill()
            let text = NSAttributedString(string: Self.badgeText, attributes: [.font: AppFont.footnoteMedium, .foregroundColor: theme.accent])
            let textSize = text.size()
            text.draw(at: NSPoint(x: badge.midX - textSize.width / 2, y: badge.midY - textSize.height / 2))
        }
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        let radius = AgentPanelMetrics.rowRadius
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }
}

/// The written answer: a borderless field in a card like the options', outlined in the
/// accent while it is edited or when it is the question's chosen answer.
@MainActor
private final class AgentAnswerBox: NSView {
    let field: NSTextField
    private let secret: Bool
    private var palette: AgentTheme = .shared
    var focused = false { didSet { if focused != oldValue { needsDisplay = true } } }
    var chosen = false { didSet { if chosen != oldValue { needsDisplay = true } } }
    private static let padX: CGFloat = AgentPanelMetrics.iconX
    private static let padY: CGFloat = 7

    override var isFlipped: Bool { true }

    init(secret: Bool) {
        self.secret = secret
        field = secret ? NSSecureTextField() : NSTextField()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = AppFont.body
        if !secret {
            // A written answer can run to several lines; Return adds one, Command-Return submits.
            field.usesSingleLineMode = false
            field.cell?.wraps = true
            field.cell?.isScrollable = false
            field.lineBreakMode = .byWordWrapping
        }
        super.init(frame: .zero)
        field.translatesAutoresizingMaskIntoConstraints = true
        addSubview(field)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func fieldHeight(for width: CGFloat) -> CGFloat {
        let line = ceil(AppFont.body.ascender - AppFont.body.descender + AppFont.body.leading) + 1
        guard !secret else { return line }
        let text = NSAttributedString(string: field.stringValue.isEmpty ? " " : field.stringValue, attributes: [.font: AppFont.body])
        return min(80, max(line, measureText(text, max(1, width - Self.padX * 2 - 4)) + 1))
    }

    func height(for width: CGFloat) -> CGFloat { fieldHeight(for: width) + Self.padY * 2 }

    /// Clicks on the card's padding edit the field.
    override func mouseDown(with event: NSEvent) {
        guard field.isEnabled else { return }
        window?.makeFirstResponder(field)
    }

    override func layout() {
        super.layout()
        field.frame = NSRect(x: Self.padX - 2, y: Self.padY, width: max(1, bounds.width - Self.padX * 2 + 4), height: fieldHeight(for: bounds.width))
    }

    func apply(_ theme: AgentTheme) {
        palette = theme
        field.textColor = theme.fg
        if let placeholder = field.placeholderString {
            field.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [.font: AppFont.body, .foregroundColor: theme.fgDim])
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = AgentPanelMetrics.rowRadius
        let card = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        (chosen ? palette.accent.withAlphaComponent(0.14) : palette.rowFill).setFill()
        card.fill()
        (focused || chosen ? palette.accent.withAlphaComponent(0.6) : palette.rowBorder).setStroke()
        card.lineWidth = 1
        card.stroke()
    }
}

/// The height `text` wraps to at `width`.
@MainActor
private func measureText(_ text: NSAttributedString, _ width: CGFloat) -> CGFloat {
    ceil(text.boundingRect(with: NSSize(width: max(1, width), height: 100_000),
                           options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
}

@MainActor
final class AgentFlippedView: NSView {
    override var isFlipped: Bool { true }
}
