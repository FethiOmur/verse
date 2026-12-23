import Combine
import Foundation
import VerseTurns

/// The overlay's observable state for SwiftUI. All logic is in `OverlayReducer`; this only publishes it and runs the
/// timeout clock.
@MainActor
public final class OverlayModel: ObservableObject {
    /// The island's state. Changes announce themselves (`objectWillChange`) only when something other than the level
    /// bars moved: the bars change about ten times a second for the whole call, and they are drawn from `levels` by the
    /// bars alone, so they must not re-evaluate the whole island (card included) each time (review V8).
    public private(set) var state = OverlayState() {
        willSet {
            if !newValue.equalIgnoringLevels(state) { objectWillChange.send() }
        }
        didSet { levels.update(remote: state.remoteBars, me: state.meBars) }
    }
    /// The level bars, published on their own for the bars views (`LiveLevelBars`).
    public let levels = IslandLevels()
    /// The running session is shutting down (the Stop controls show "Stopping…" and take no clicks). The controller sets it.
    @Published public private(set) var stopping = false
    /// The answers the notch showed in this session, and whether the island shows one of them instead of the live card.
    /// Recorded from `state.card` after every change; `state` itself stays the live state (the controller and the prompter
    /// read it), and only the view draws `displayState`.
    @Published public private(set) var history = AnswerHistory()
    /// The BAD marks of this session, by card (the island's button shows them; ⌥⌘↓ sets them too).
    @Published public private(set) var marks = CardMarks()
    /// "My update" (⌥⌘↑): the prepared pages of this session, and the one that is open. Like `history` it is no part of `state`: the live
    /// card goes on behind the page, and what acts on a card never sees the page.
    private var updatePages: [UpdatePage] = []
    @Published public private(set) var updateIndex: Int?
    /// What the live answer was about when the update opened (`AnswerHistory.subject`): an answer to something else is waiting behind it.
    private var answeredAtOpen: String?
    /// The pointer is over the island, from its first moment on: an old card does not fold under it.
    private var pointerInside = false
    private var shown = ShownTracker()
    private var shownTimer: (timer: Timer, due: TimeInterval)?
    /// The height of the island's body as it is laid out; the view sets it.
    var bodyHeight = 0.0
    /// How many deep points the card left out to fit (at least: more than it has means all); the view sets it.
    var hiddenDeepPoints = 0
    private var reducer: OverlayReducer
    private let clock: () -> TimeInterval
    private var timer: Timer?
    private var pointerRest: Task<Void, Never>?
    /// Fires when the key note on screen is due to change: the one-second clock would keep a 1.5 s note for up to 2.5 s.
    private var noteTimer: (timer: Timer, due: TimeInterval)?
    /// The order in which turn ids first appeared in this session (remote turns as sent to the brain, card-now turns on their
    /// first brain line), for "newer than the card on screen" in `regenerate`.
    private var turnOrder: [String: Int] = [:]

    public init(config: OverlayConfig = OverlayConfig(), bank: [String: BankOpener] = [:],
                clock: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 }) {
        reducer = OverlayReducer(config: config, bank: bank)
        self.clock = clock
    }

    public var config: OverlayConfig {
        get { reducer.config }
        set { reducer.config = newValue }
    }

    public var bank: [String: BankOpener] {
        get { reducer.bank }
        set { reducer.bank = newValue }
    }

    public func apply(_ e: RunnerEvent) {
        noteTurnOrder(e)
        shown.note(e)
        reducer.apply(e, now: clock())
        publish()
    }

    private func noteTurnOrder(_ e: RunnerEvent) {
        let o: [String: JSONValue]
        switch e {
        case .outbound(let x) where x.type == "turn": o = x
        case .brain(let x) where x.type == "delta": o = x
        default: return
        }
        guard let tid = o[string: "turn_id"], !tid.isEmpty, turnOrder[tid] == nil else { return }
        turnOrder[tid] = turnOrder.count
    }

    /// `turn` first appeared after `than` (a turn never seen is not newer; a card whose turn was never seen is older).
    private func isTurn(_ turn: String, newerThan than: String) -> Bool {
        guard let t = turnOrder[turn] else { return false }
        guard let o = turnOrder[than] else { return true }
        return t > o
    }

    /// Runs the card timeout (call it on a timer; tests call it with a moved clock).
    public func tick() {
        reducer.tick(now: clock(), hold: cardHold)
        publish()
    }

    /// What keeps an old short card open: he reads it, the pointer is over it, or something covers it.
    private var cardHold: CardFold.Hold {
        let reading = readingNow?() ?? ReadingProgress()
        let read = reading.say != nil && reading.say == state.card?.say ? reading.msSinceRead : nil
        return CardFold.Hold(sinceRead: read.map { Double($0) / 1000 }, pointer: pointerInside,
                             covered: updateIndex != nil || history.isPinned || reducer.prompterOpen)
    }

    /// The running call's time cue (from its `call.json`); nil when it has none.
    public func setCallCue(_ cue: CallCue?) {
        reducer.setCallCue(cue, now: clock())
        publish()
    }

    public func sessionStarting(lang: String, session: String = "", app: String? = nil, route: AudioRoute? = nil, unprepared: Bool = false,
                                auto: Bool = false, callType: CallType? = nil, asksCallType: Bool = false, profileMissing: Bool = false,
                                answerRoute: AnswerRoute = .classic) {
        reducer.sessionStarting(lang: lang, session: session, app: app, route: route, unprepared: unprepared, auto: auto,
                                callType: callType, asksCallType: asksCallType, profileMissing: profileMissing,
                                answerRoute: answerRoute, now: clock())
        history.clear()
        turnOrder = [:]
        marks = CardMarks()
        updatePages = []
        updateIndex = nil
        shown = ShownTracker()
        publish()
    }

    /// The running call now listens on another route and/or in another language (the listen pipeline was swapped in place).
    /// Only the labels move: the card, the topics, the transcript state and the clock are the call's, untouched.
    public func listeningChanged(route: AudioRoute, lang: String, app: String? = nil, auto: Bool? = nil) {
        reducer.listeningChanged(route: route, lang: lang, app: app, auto: auto)
        publish()
    }

    /// He said what kind of call this is, or changed it.
    public func callTypeChosen(_ type: CallType) {
        reducer.callTypeChosen(type)
        publish()
    }

    /// The choice counts for the running call, but the session's folder could not be written.
    public func callTypeNotSaved() {
        reducer.setStatus(.error(L10n.tr("The kind of call could not be saved. It counts for this call only."),
                                 wing: L10n.tr("Not saved")))
        publish()
    }

    /// The pointer is over the island, or has left it. It has to rest there: one that only passes to the menu bar opens nothing.
    public func pointer(over: Bool) {
        pointerRest?.cancel()
        pointerRest = nil
        pointerInside = over
        guard over else {
            reducer.pointerOver(false, now: clock())
            publish()
            return
        }
        pointerRest = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled else { return }
            reducer.pointerOver(true, now: clock())
            publish()
        }
    }

    /// The stop question on or off. The wing asks it whatever the island shows. It is also a status, so that it has a panel when
    /// no card is open, but never in place of a real one (an error or a permission message stays; a "reconnected" notice gives
    /// way); taking it down leaves any other status alone.
    public func setStopConfirm(_ on: Bool) {
        reducer.setStopArmed(on)
        if on {
            let s = reducer.state.status
            if s == nil || s == .meMissing || s?.isTransientNotice == true { reducer.setStatus(.stopConfirm) }
        } else if reducer.state.status == .stopConfirm {
            reducer.setStatus(nil)
        }
        publish()
    }

    // MARK: the answer to a key press

    /// ⌥⌘↩ was pressed: the wing says "Answering…" until the first line.
    public func cardNowAsked() {
        closeUpdate(by: "cardnow")
        reducer.keyAsked(.answering, now: clock())
        publish()
    }

    /// The press reached no brain.
    public func cardNowNotSent() {
        reducer.keyFailed(now: clock())
        publish()
    }

    private func flash(_ note: KeyNote) {
        reducer.keyFlashed(note, now: clock())
        publish()
    }

    /// What the island's Stop button does: the controller's `stop()`, like the menu item.
    public var stopActions: (() -> Void)?

    public func setStopping(_ on: Bool) {
        if stopping != on { stopping = on }
    }

    /// The island's Stop control: only while a session runs and is not already stopping.
    public var canStop: Bool { SessionStop.canStop(running: state.running, stopping: stopping) }

    public func stopSession() {
        guard canStop else { return }
        stopActions?()
    }

    /// What the start card's chips do; the `VerseController` sets it.
    public var startChipActions: ((StartChipAction) -> Void)?

    public func startChipAction(_ a: StartChipAction) {
        startChipActions?(a)
    }

    /// Click on the capsule: closes the open card, else the start-up panel. While an earlier answer is shown, the click puts
    /// the live island back instead (the live card stays as it was). An open update closes first, and only that.
    public func collapse() {
        if closeUpdate(by: "click") { return }
        if history.isPinned {
            moveHistory(by: "click") { $0.returnToLive() }
            return
        }
        reducer.collapse(now: clock())
        publish()
    }

    /// A tap on the nudge (the island body or its amber point on the card): only the nudge goes.
    public func dismissNudge() {
        reducer.dismissNudge()
        publish()
    }

    /// The teleprompter opened or closed (the notch panel follows `PrompterModel.isOpen`): while it is open, nudges are dropped.
    public func setPrompterOpen(_ open: Bool) {
        reducer.setPrompterOpen(open)
        publish()
    }

    // MARK: earlier answers

    /// What the island draws: the live state, or the live state with the pinned earlier answer or a page of his update in place of the card.
    public var displayState: OverlayState {
        guard let i = updateIndex, let page = updateOnScreen else { return history.display(state) }
        var s = state
        s.card = page.card(number: i + 1)
        if state.answerRoute == .single { s.card?.short = ShortCard(phase: .answer) }     // the look of the cards around it
        s.nudge = nil               // it would read as a point of his update; it is still there when he closes the page
        s.addresseeTag = ""         // the wing names whom an answer is for, and this is none
        return s
    }

    /// Back (the island's button, the menu): one answer older. Only while a meeting session runs.
    public func showEarlierAnswer() {
        guard state.running, state.sim == nil else { return }
        closeUpdate(by: "back")
        // The card that folded away is the last one: it comes back as it was.
        if reopenFolded(by: "back") { return }
        moveHistory(by: "back") { $0.back() }
    }

    private func reopenFolded(by: String) -> Bool {
        guard !history.isPinned, reducer.reopenFolded(now: clock()) else { return false }
        historyLog?("history reopened by=\(by)")
        publish()
        return true
    }

    /// Forward (the island's button, ⌥⌘→): one answer newer, then live again. On live it brings back the card that folded away.
    public func showNewerAnswer() {
        guard state.running else { return }
        if closeUpdate(by: "newer") { return }
        if reopenFolded(by: "forward") { return }
        moveHistory(by: "forward") { $0.forward() }
    }

    public func showLiveAnswer() {
        moveHistory(by: "live") { $0.returnToLive() }
    }

    /// Where Back, Forward and every return to live are written, with the entry they land on (the app log); the controller sets it.
    public var historyLog: ((String) -> Void)?

    /// Applies a history move and writes it when the island lands somewhere else: `history <by> key=<entry>` on a pinned entry,
    /// `history live key=<live entry, or -> by=<by>` back on the live card.
    private func moveHistory(by: String, _ move: (inout AnswerHistory) -> Void) {
        var h = history
        move(&h)
        let before = history.pinnedKey
        if h != history { history = h }
        logHistoryMove(from: before, by: by)
        trackShown()
    }

    private func logHistoryMove(from before: String?, by: String) {
        guard before != history.pinnedKey else { return }
        if let k = history.pinnedKey {
            historyLog?("history \(by) key=\(k)")
        } else {
            historyLog?("history live key=\(history.liveKey ?? "-") by=\(by)")
        }
    }

    // MARK: my update

    /// The session's prepared update; the controller sets it after `sessionStarting`.
    public func setUpdate(_ pages: [UpdatePage]) { updatePages = pages }

    /// Renders only: a page over the state shown last; an answer in that state counts as one that is waiting.
    func showUpdateForPreview(_ pages: [UpdatePage], page: Int) {
        updatePages = pages
        updateIndex = page
    }

    /// The page of his update that covers the live card.
    public var updateOnScreen: UpdatePage? {
        guard let updateIndex, updatePages.indices.contains(updateIndex) else { return nil }
        return updatePages[updateIndex]
    }

    /// An answer to another turn than the one he left came while the update was open.
    var answerWaiting: Bool {
        guard updateIndex != nil, let card = state.card, AnswerHistory.isAnswer(card) else { return false }
        return AnswerHistory.subject(of: card) != answeredAtOpen
    }

    /// The quiet line above a page.
    var updateMarker: String? {
        guard let updateIndex else { return nil }
        let place = "\(updateIndex + 1)/\(updatePages.count)"
        return answerWaiting ? L10n.tr("Your update \(place) · new answer waiting") : L10n.tr("Your update \(place)")
    }

    /// A page opened, turned or closed: his reading has another text now. The controller sets it.
    public var updateChanged: (() -> Void)?

    /// ⌥⌘↑: opens the update, turns to its next page, and closes it after the last one. `scriptOpen`: he reads a script in the prompter,
    /// which stays; the wing says why no page comes.
    public func stepUpdate(scriptOpen: Bool = false) {
        guard state.running, state.sim == nil, !stopping else { return }
        guard !updatePages.isEmpty else {
            historyLog?("update none prepared")
            flash(.noUpdate)
            return
        }
        guard !scriptOpen else {
            historyLog?("update not shown: a script is open")
            flash(.scriptOpen)
            return
        }
        let next = updateIndex.map { $0 + 1 } ?? 0
        guard next < updatePages.count else {
            closeUpdate(by: "key")
            return
        }
        if updateIndex == nil { answeredAtOpen = state.card.flatMap { AnswerHistory.isAnswer($0) ? AnswerHistory.subject(of: $0) : nil } }
        historyLog?("update \(updateIndex == nil ? "open" : "turn") page=\(next + 1)")
        updateIndex = next
        trackShown()
        updateChanged?()
    }

    /// The live card is back as it is by now. False: no page was open.
    @discardableResult
    private func closeUpdate(by: String) -> Bool {
        guard updateIndex != nil else { return false }
        historyLog?("update close by=\(by) waiting=\(answerWaiting ? "yes" : "no")")
        updateIndex = nil
        trackShown()
        updateChanged?()
        return true
    }

    // MARK: what was on screen

    /// Where the `shown` records go (the brain's events.jsonl), and his reading at this moment; the controller sets both.
    public var shownActions: ((ShownCard) -> Void)?
    var readingNow: (() -> ReadingProgress)?

    /// Compares what the island draws with what it drew before and passes on the records that are due.
    private func trackShown() {
        let now = clock()
        let reading = readingNow?() ?? ReadingProgress()
        var view = ShownTracker.View()
        view.folded = reducer.foldedCardID
        if state.running, state.sim == nil {
            let drawn = displayState
            switch IslandKind.resolve(drawn, prompterOpen: reducer.prompterOpen) {
            case .card(let c): view.face = ShownTracker.Face(c, nudge: drawn.nudge)
            case .statusPanel: view.message = true
            default: break
            }
            if updateIndex != nil || history.isPinned { view.behind = state.card.map { ShownTracker.Face($0, nudge: nil).key } }
        }
        let released = view.face.map { !$0.turnID.isEmpty && $0.turnID == reducer.releasedTurn } ?? false
        for card in shown.observe(view, released: released, reading: reading, height: bodyHeight, hidden: hiddenDeepPoints, now: now) { shownActions?(card) }
        scheduleShown()
    }

    /// One look at the moment the next record is due, while the clock runs.
    private func scheduleShown() {
        let due = timer == nil ? nil : shown.deadline
        guard due != shownTimer?.due else { return }
        shownTimer?.timer.invalidate()
        shownTimer = nil
        guard let due else { return }
        let t = Timer(timeInterval: max(0, due - clock()) + 0.01, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.shownTimer = nil
                self?.trackShown()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        shownTimer = (t, due)
    }

    // MARK: live controls on the answer card

    /// What Regenerate asks of the brain; the controller sets it. False: no brain to ask (the press is undone).
    public var regenerateActions: ((RegenerateRequest) -> Bool)?
    /// Where a mark change goes (the brain's events.jsonl); the controller sets it.
    public var markActions: ((CardMarkEvent) -> Void)?

    /// The answer card on screen (the live one, or the earlier one shown with Back) while a meeting session runs. A page of his update is none.
    public var answerOnScreen: OverlayCard? {
        guard state.running, state.sim == nil, updateIndex == nil, let c = displayState.card, AnswerHistory.isAnswer(c) else { return nil }
        return c
    }

    /// Regenerate is offered: an answer is on screen, the session is not stopping and no regenerate is in flight.
    public var canRegenerate: Bool { answerOnScreen != nil && !stopping && !state.regenerating }

    /// Regenerate (the island's button, ⌥⌘R): the question of the card on screen is answered again at once, in the language of
    /// most of the other side's speech when the card is not in it (`RegenerateRule`; the brain's majority language, else its
    /// dominant one from an older brain). The island goes back to live, where the new answer arrives; the
    /// card it replaces stays in the history (Back). Ignored while one is in flight. Returns what was asked, nil when ignored.
    ///
    /// When the newest remote turn after the card on screen has no card of its own (a statement the brain only acknowledged, a
    /// question whose card never came), the press asks for the card-now answer for that turn instead (`RegenerateRequest.cardNow`):
    /// the owner presses it because the question just asked is unanswered, not to hear the old card again.
    @discardableResult
    public func regenerate() -> RegenerateRequest? {
        guard canRegenerate, let card = answerOnScreen else {
            if state.running, state.sim == nil, !stopping {
                // One is on its way (the wing may say so already), or there is nothing to answer again.
                if !state.regenerating { flash(.noCard) } else if state.keyNote != .newAnswer { flash(.newAnswer) }
            }
            return nil
        }
        reducer.keyAsked(.newAnswer, now: clock())
        if let unanswered = state.newestUnansweredRemoteTurnID, isTurn(unanswered, newerThan: card.turnID) {
            let req = RegenerateRequest(turn: unanswered, question: "", lang: nil, reset: false, avoid: nil, cardNow: true)
            moveHistory(by: "regenerate") { $0.returnToLive() }
            let sent = regenerateActions?(req) != false
            if !sent { reducer.keyFailed(now: clock()) }
            publish()
            return sent ? req : nil
        }
        let req = RegenerateRule.request(for: card, dominant: state.majorityLang ?? state.dominantLang)
        reducer.beginRegenerate(now: clock())
        moveHistory(by: "regenerate") { $0.returnToLive() }
        if regenerateActions?(req) == false {
            reducer.cancelRegenerate()
            reducer.keyFailed(now: clock())
            publish()
            return nil
        }
        publish()
        return req
    }

    /// The mark on the card on screen, for the island's button.
    public var markOnScreen: CardMark? { answerOnScreen.flatMap { marks.mark(for: $0) } }

    /// BAD (the island's button, ⌥⌘↓) on the card on screen; the same mark again clears it. Nothing else moves: listening and the
    /// cards go on. Every change goes to `markActions` (a `cleared` names the id the card's mark was sent under). Returns the last change, nil when no answer is on screen.
    @discardableResult
    public func mark(_ m: CardMark) -> CardMarkEvent? {
        guard !stopping else { return nil }
        guard let card = answerOnScreen else {
            if state.running, state.sim == nil { flash(.noCard) }
            return nil
        }
        let events = marks.press(m, on: card)
        for e in events { markActions?(e) }
        flash(marks.mark(for: card) == nil ? .markRemoved : .markedBad)
        return events.last
    }

    /// Shows an error message (with Retry) for a run that ended without saying why.
    public func showError(_ message: String) { showStatus(.error(message)) }

    func showStatus(_ s: OverlayStatus) {
        reducer.setStatus(s)
        publish()
    }

    /// Clears the status chip (the user closed the message).
    public func dismissStatus() {
        var s = reducer
        s.clearStatus()
        reducer = s
        publish()
    }

    /// Sets a state directly (screenshot renderer and previews).
    public func show(_ s: OverlayState) {
        state = s
    }

    public func startClock() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        scheduleNote()
    }

    public func stopClock() {
        timer?.invalidate()
        timer = nil
        scheduleNote()
        scheduleShown()
    }

    /// One tick at the moment the key note changes by itself, while the clock runs.
    private func scheduleNote() {
        let due = timer == nil ? nil : reducer.keyNoteDeadline
        guard due != noteTimer?.due else { return }
        noteTimer?.timer.invalidate()
        noteTimer = nil
        guard let due else { return }
        let t = Timer(timeInterval: max(0, due - clock()) + 0.02, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.noteTimer = nil
                self?.tick()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        noteTimer = (t, due)
    }

    // MARK: practice interview (S4)

    /// What the sim panel's buttons do; the sim controller sets it while an interview runs.
    public var simActions: ((SimUIAction) -> Void)?

    public func simStarting(voice: String, showCaption: Bool) {
        reducer.simStarting(voice: voice, showCaption: showCaption)
        publish()
    }

    public func simApply(_ e: SimEvent) {
        reducer.simApply(e)
        publish()
    }

    /// A button in the sim panel. The caption toggle is local; the rest goes to the sim controller.
    public func simAction(_ a: SimUIAction) {
        if a == .toggleCaption {
            reducer.simToggleCaption()
            publish()
        }
        simActions?(a)
    }

    // MARK: meeting prompt

    /// What the prompt's buttons do; the `MeetingCoordinator` sets it.
    public var promptActions: ((PromptAction) -> Void)?

    /// Shows (or, with nil, removes) the notch prompt. A running session replaces it by itself (`sessionStarting`).
    public func showPrompt(_ p: MeetingPrompt?) {
        reducer.setPrompt(p)
        publish()
    }

    public func promptAction(_ a: PromptAction) {
        promptActions?(a)
    }

    private func publish() {
        if state != reducer.state { state = reducer.state }
        recordHistory()
        trackShown()
        scheduleNote()
    }

    /// The history follows the live card of a meeting session; a session that is not running (stopped, or not started yet)
    /// keeps none. Practice interviews keep none either.
    private func recordHistory() {
        var h = history
        if !state.running || state.sim != nil {
            h.clear()
            updatePages = []
            if updateIndex != nil { updateIndex = nil }
            if !marks.marks.isEmpty { marks = CardMarks() }
        } else {
            h.observe(state.card)
            for card in reducer.takeOffScreenCards() { h.record(card) }
            for card in reducer.backgroundCards.values.sorted(by: { $0.turnID < $1.turnID }) { h.record(card) }
        }
        let before = history.pinnedKey
        let observed = state.running && state.sim == nil
        if h != history { history = h }
        // A pin the answer to a newer question ended (a stopped session's clear is not a move of its own).
        if observed { logHistoryMove(from: before, by: "newer-turn") }
    }
}

extension OverlayReducer {
    mutating func clearStatus() { setStatus(nil) }
}

/// The island's level bars (the last 300 ms of the meeting's and of my audio), apart from `OverlayState`'s other fields
/// so that only the bars views observe their ten updates a second.
@MainActor
public final class IslandLevels: ObservableObject {
    @Published public private(set) var remote: [Double] = [0, 0, 0]
    @Published public private(set) var me: [Double] = [0, 0, 0]

    public init() {}

    func update(remote r: [Double], me m: [Double]) {
        if remote != r { remote = r }
        if me != m { me = m }
    }
}

extension OverlayState {
    /// Equal in everything but the level bars.
    func equalIgnoringLevels(_ other: OverlayState) -> Bool {
        var a = self, b = other
        a.remoteBars = []; a.meBars = []
        b.remoteBars = []; b.meBars = []
        return a == b
    }
}

/// The start panel's chips: the route chip changes the route, the kind-of-call choice sets the
/// kind of call. There is no language chip.
public enum StartChipAction: Equatable, Sendable {
    case cycleRoute
    case callType(CallType)
}

/// The sim panel's controls.
public enum SimUIAction: Equatable, Sendable {
    case skip, `repeat`, end, doneAnswering, toggleCaption
}
