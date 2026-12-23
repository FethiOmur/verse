import Foundation
import VerseAudio
import VerseTurns

/// A fact chip on the card: `€42K budget · prep note`.
public struct OverlayChip: Equatable, Sendable, Identifiable {
    public var id: String { text }
    public var text: String
    /// Where it comes from, for the second half of the chip ("prep note", "glossary", "vault", "commit").
    public var source: String
    public var kind: String

    public init(text: String, source: String, kind: String) {
        self.text = text
        self.source = source
        self.kind = kind
    }

    /// `prep:L13` -> "prep note", a glossary term -> "glossary".
    static func sourceLabel(kind: String, ref: String) -> String {
        if kind == "term" { return L10n.tr("glossary") }
        let prefix = ref.split(separator: ":").first.map(String.init) ?? ref
        switch prefix {
        case "prep": return L10n.tr("prep note")
        case "vault": return "vault"
        case "commit": return "commit"
        case "me": return L10n.tr("my profile")
        case "": return L10n.tr("notes")
        default: return prefix
        }
    }
}

/// The question card under the notch.
public struct OverlayCard: Equatable, Sendable {
    public var turnID: String
    public var question: String
    /// The line to say first (P opener, then the selected S or the F answer). nil until something arrives.
    public var say: String?
    /// Which tier the SAY line came from: "P", "S", "F", "D" (corrected) or "C" (follow card).
    public var sayTier: String?
    /// D said the shown opener was wrong; `say` is D's first line now.
    public var sayCorrected = false
    /// Up to 3 points under the SAY line.
    public var bullets: [String] = []
    public var chips: [OverlayChip] = []
    /// Sonnet's detail points, under the divider.
    public var deepPoints: [String] = []
    /// "Follow my answer": The owner went his own way and `say`/`bullets` are the C tier's continuation of his line, not the
    /// answer to the question. The view marks the card "following you".
    public var following = false
    /// While `following`: the follow card on screen (the brain's `card_id`). Each one is an answer of its own for the answer
    /// history (`AnswerHistory.key(for:)`). nil otherwise.
    public var followCardID: String?
    /// Indices into `bullets` that the owner has already said (the brain's `covered`); the view strikes them through.
    public var struck: Set<Int> = []
    /// AUTO language: the language this card's answer is written in (the brain's `answer_lang` for its turn); nil when the brain
    /// did not say (AUTO off, or before its first call for the turn). Compare with `OverlayState.dominantLang`.
    public var answerLang: String?
    /// The id of the brain call whose SAY line the card shows: the follow card's call while `following`, D's when its correction
    /// replaced the opener (OPENER_WRONG), else the selected S or the F, else D. nil while the SAY line is the bank's opener (even
    /// with F's points under it). The id a BAD mark names (`CardMarks.cardID`): the after-call review banks that call's text.
    public var cardID: String?
    /// Set on a card of the short-answer route (`LiveCards`); nil on a classic one.
    public var short: ShortCard?

    public init(turnID: String, question: String) {
        self.turnID = turnID
        self.question = question
    }

    public var isEmpty: Bool { say == nil && bullets.isEmpty && chips.isEmpty && deepPoints.isEmpty }
}

/// The status chip in the capsule.
public enum OverlayStatus: Equatable, Sendable {
    case offline
    case rateLimited
    case creditExhausted(String)
    case restarting
    /// A plain sentence for the panel, and the few words that say the same in the wing (nil: "Error"). Never the raw text of a
    /// failure: that is in the log.
    case error(String, wing: String? = nil)
    /// Audio recording ("audioCapture") or microphone permission is missing; the overlay offers System Settings.
    case permission(String)
    /// ⌥⌘V was pressed once while a session runs: "Press ⌥⌘V again to stop" for `StopConfirm.window` seconds.
    case stopConfirm
    /// The brain could not find the "me" profile files: the session runs without them (`notice{kind:"me_missing"}`).
    case meMissing
    /// A capture or a recognizer stopped mid-call and came back by itself (`capture_recovered`, `speech_recovered`): a few
    /// seconds of transcript may be missing. Shown for `OverlayConfig.noticeDuration`, gives way to a card, no buttons.
    case reconnected(Set<Recovered>)
    /// The recognizer is some seconds behind the call (`transcription_behind`): what the cards and the transcript know is old. In the
    /// wing only, until it has caught up.
    case transcriptBehind

    /// What came back, for `reconnected`.
    public enum Recovered: String, Sendable, Hashable {
        case microphone
        case meetingAudio
        /// A capture whose issue text named no channel.
        case audio
        /// A recognizer (either channel) restarted.
        case transcription
    }

    private static func reconnectedTitle(_ parts: Set<Recovered>) -> String {
        let audio = parts.subtracting([.transcription])
        if audio.isEmpty { return L10n.tr("Transcription restarted") }
        if audio == [.microphone] { return L10n.tr("Microphone reconnected") }
        if audio == [.meetingAudio] { return L10n.tr("Meeting audio reconnected") }
        return L10n.tr("Audio reconnected")
    }

    /// The short text in the capsule chip.
    public var title: String {
        switch self {
        case .offline: return L10n.tr("No connection")
        case .rateLimited: return L10n.tr("Rate limited")
        case .creditExhausted: return L10n.tr("Max API credit used up")
        case .restarting: return L10n.tr("Restarting")
        case .error: return L10n.tr("Error")
        case .permission(let k): return k == "microphone" ? L10n.tr("Microphone access needed") : L10n.tr("Audio recording access needed")
        case .stopConfirm: return L10n.tr("Press ⌥⌘V again to stop")
        case .meMissing: return L10n.tr("Your profile was not found")
        case .reconnected(let parts): return Self.reconnectedTitle(parts)
        case .transcriptBehind: return L10n.tr("Transcript is behind")
        }
    }

    /// The few words that fit the capsule's wing.
    public var shortTitle: String {
        switch self {
        case .offline: return L10n.tr("No connection")
        case .rateLimited: return L10n.tr("Rate limited")
        case .creditExhausted: return L10n.tr("No credit")
        case .restarting: return L10n.tr("Restarting")
        case .error(_, let wing): return wing ?? L10n.tr("Error")
        case .permission: return L10n.tr("Needs access")
        case .stopConfirm: return L10n.tr("Stop?")
        case .meMissing: return L10n.tr("No profile")
        case .reconnected(let parts): return parts.subtracting([.transcription]).isEmpty ? L10n.tr("Restarted") : L10n.tr("Reconnected")
        case .transcriptBehind: return title
        }
    }

    /// The longer explanation, when there is one.
    public var detail: String? {
        switch self {
        case .creditExhausted(let m), .error(let m, _): return m.isEmpty ? nil : m
        case .permission(let k):
            return k == "microphone"
                ? L10n.tr("Verse needs the microphone to hear your side of the call. Allow it in System Settings, then press Start again.")
                : L10n.tr("Verse needs System Audio Recording to hear the meeting app. Allow it in System Settings, then press Start again.")
        case .restarting: return L10n.tr("Answers are starting again. The transcript goes on.")
        case .stopConfirm: return L10n.tr("Verse keeps listening if you don't.")
        case .meMissing: return L10n.tr("Verse answers without it. Build it on the Me page.")
        case .reconnected: return L10n.tr("A few seconds may be missing from the transcript.")
        default: return nil
        }
    }

    /// Statuses that need a bigger message than the capsule chip.
    public var needsPanel: Bool {
        switch self {
        case .permission, .creditExhausted, .error, .stopConfirm, .meMissing, .reconnected: return true
        default: return false
        }
    }

    /// How the wing draws it: something is limited (amber), something stopped (coral), or only said (white).
    var wingTone: IslandWing.Tone {
        switch self {
        case .error: return .failed
        case .stopConfirm, .reconnected: return .plain
        default: return .limited
        }
    }

    /// A short notice that goes by itself (no buttons, nothing to answer).
    public var isTransientNotice: Bool {
        if case .reconnected = self { return true }
        return false
    }
}

/// What the wing says about a key he pressed. It shows in the same call as the press.
public enum KeyNote: Equatable, Sendable {
    /// ⌥⌘↩ and ⌥⌘R: on their way, until the first line.
    case answering
    case newAnswer
    /// The two ways ⌥⌘↩ and ⌥⌘R end without a line.
    case nothingHeard
    case noAnswer
    /// ⌥⌘↓, set and taken back.
    case markedBad
    case markRemoved
    /// ⌥⌘R or ⌥⌘↓ with no answer on screen.
    case noCard
    /// ⌥⌘↑ in a session without a prepared update.
    case noUpdate
    /// ⌥⌘↑ while the prompter shows a script.
    case scriptOpen
    /// Not keys, but said in the same place: what they may want from him, a question his notes do not answer, a card that folded away.
    case hint(String)
    case notInNotes
    case folded
    /// He switched the kind of answers in the call.
    case shortCard
    case classicAnswers
    /// A proxy is set up, and live requests go around it: it is signed out, or it does not work.
    case proxySignedOut
    case proxyFailed

    var isWaiting: Bool { self == .answering || self == .newAnswer }

    /// How long a note that does not wait for anything stays.
    var duration: TimeInterval {
        switch self {
        case .nothingHeard, .noAnswer, .folded: return 4
        case .hint: return 5
        case .notInNotes: return LiveCards.nothingDuration
        case .proxySignedOut, .proxyFailed: return 6
        case .shortCard, .classicAnswers: return 2.5
        default: return 1.5
        }
    }

    /// Something was asked or answered: the dot is lit.
    var isAboutQuestion: Bool {
        switch self {
        case .hint, .notInNotes, .folded: return true
        default: return false
        }
    }

    var wing: IslandWing {
        switch self {
        case .answering: return IslandWing(L10n.tr("Answering…"))
        case .newAnswer: return IslandWing(L10n.tr("New answer…"))
        case .nothingHeard: return IslandWing(L10n.tr("Nothing heard yet"))
        case .noAnswer: return IslandWing(L10n.tr("No answer · ⌥⌘↩ again"), short: L10n.tr("No answer"))
        case .markedBad: return IslandWing(L10n.tr("Marked bad"))
        case .markRemoved: return IslandWing(L10n.tr("Mark removed"))
        case .noCard: return IslandWing(L10n.tr("No answer on screen"), short: L10n.tr("No answer"))
        case .noUpdate: return IslandWing(L10n.tr("No update prepared"), short: L10n.tr("No update"))
        case .scriptOpen: return IslandWing(L10n.tr("Close the script first"), short: L10n.tr("Script open"))
        case .hint(let ask): return IslandWing("\(ask) · ⌥⌘↩", short: ask, reach: IslandWidth.maxHint)     // the question matters more than the key
        case .notInNotes: return IslandWing(L10n.tr("Not in your notes"), short: L10n.tr("Not in notes"))
        case .folded: return IslandWing(L10n.tr("Last answer ⌥⌘→"), short: "⌥⌘→")
        case .shortCard: return IslandWing(L10n.tr("Short card on"), short: L10n.tr("Short card"))
        case .proxySignedOut: return IslandWing(L10n.tr("Proxy signed out · direct API"), short: L10n.tr("Proxy signed out"), tone: .limited)
        case .proxyFailed: return IslandWing(L10n.tr("Proxy not working · direct API"), short: L10n.tr("Proxy down"), tone: .limited)
        case .classicAnswers: return IslandWing(L10n.tr("Classic answers on"), short: L10n.tr("Classic"))
        }
    }
}

/// A few words in the island's right wing.
struct IslandWing: Equatable {
    enum Tone { case plain, limited, failed }
    var text: String
    /// Says the same where `text` does not fit (a narrow card).
    var short: String?
    var tone = Tone.plain
    /// How wide the capsule may get for it.
    var reach: CGFloat

    init(_ text: String, short: String? = nil, tone: Tone = .plain, reach: CGFloat = IslandWidth.maxListening) {
        self.text = text
        self.short = short
        self.tone = tone
        self.reach = reach
    }
}

/// What the capsule dot says.
public enum OverlayActivity: String, Equatable, Sendable {
    /// No session running.
    case idle
    case warming
    case listening
    /// A question for the owner is being answered and nothing is visible yet.
    case thinking
    case offline
}

/// Everything the overlay draws. Pure value; `OverlayReducer` changes it.
public struct OverlayState: Equatable, Sendable {
    public var running = false
    public var lang = "en"
    public var activity = OverlayActivity.idle
    /// `for you`, `for Marco`; nil when the last question was for nobody in particular.
    public var addresseeTag: String?
    /// The tag names someone else (shown dimmed, no SAY line).
    public var tagDimmed = false
    public var status: OverlayStatus?
    /// ⌥⌘V was pressed once: the island asks for the second press, whatever else it shows.
    public var stopArmed = false
    /// The answer to the key he pressed last, in the wing for a moment.
    public var keyNote: KeyNote?
    public var card: OverlayCard?
    /// Topic chips (F4, `chip` with `kind:"topic"`) while no card is open: a slim row under the capsule.
    public var topics: [OverlayChip] = []
    /// What the start panel knows of this call. It is kept up to date for the whole call, open or not; nil when none runs.
    public var start: StartupPanel?
    public var startOpen = false
    /// The start panel while it is open. It closes with the first card, a click, or by itself (`OverlayReducer.tick`).
    public var startup: StartupPanel? {
        get { startOpen ? start : nil }
        set {
            startOpen = newValue != nil
            if let newValue { start = newValue }
        }
    }
    /// A practice interview is running (S4): the capsule shows its progress and the panel under it its line,
    /// controls and coach notes. nil in meetings.
    public var sim: SimOverlay?
    /// The last run was a practice interview: its error message offers no Retry (that would start a meeting).
    public var practiceEnded = false
    /// A question under the notch with two buttons: "Meeting detected · Start Verse?" before a session, "Save summary to
    /// the vault?" after one. Set by `MeetingCoordinator`, never by runner events.
    public var meetingPrompt: MeetingPrompt?
    /// Level bars on the island (UI redesign spec 3.2): the last three levels, 0...1, newest last, of the meeting's audio
    /// (`remoteBars`) and of my microphone (`meBars`). About ten samples a second, so three bars are the last 300 ms.
    public var remoteBars: [Double] = [0, 0, 0]
    public var meBars: [Double] = [0, 0, 0]
    /// The meeting's audio was audible within `audibleHold` seconds: the idle capsule widens to the listening one.
    public var remoteSpeaking = false
    /// Anytime calls: where the running session listens (nil for a session started the old way, from a meeting prompt).
    public var route: AudioRoute?
    /// An adhoc session: no meeting pack. The island's right wing says "Unprepared".
    public var unprepared = false
    /// The call's time cue (`call.json`, `CallCue`): "1 min left" in the last minute, "wrap up" at the end. nil otherwise.
    public var timeCue: TimeCue?
    /// AUTO language: the call's dominant language as the brain last reported it (`lang_dominant`), the language new answers are
    /// written in. nil when AUTO is off or before the brain said.
    public var dominantLang: String?
    /// AUTO language: the language of most of the other side's speech so far (`lang_majority`, and `majority` on `lang_dominant`).
    /// It differs from `dominantLang` after a short run in another language flipped the cards; Regenerate targets it. nil when AUTO
    /// is off or before the brain said.
    public var majorityLang: String?
    /// A regenerate (the island's button, ⌥⌘R) is on its way and its answer has not finished: another press is ignored.
    public var regenerating = false
    /// A live nudge from the prep note (`nudge` brain event): the island body while no card is open, the card's first point
    /// (amber) while one is. Apart from `card`: never in the answer history, Regenerate, the marks or the teleprompter.
    public var nudge: OverlayNudge?
    /// The newest remote turn (not a fragment, not addressed to someone else) when it has no card of its own (a statement the brain only acknowledged, a question
    /// whose continuation is still waiting for its SAY line); nil when that turn has a card or there is none yet. Regenerate then
    /// asks for a card-now answer instead of answering the card on screen again.
    public var newestUnansweredRemoteTurnID: String?
    /// How the brain writes answers now.
    public var answerRoute = AnswerRoute.classic

    public init() {}

    /// A status message takes the island's body (the first rule of `IslandKind.resolve`). Never the place of an answer in a
    /// running call: the status is in the wing then, and its panel opens when the card closes. A practice interview has no
    /// status in its wing, so it keeps the panel.
    var statusPanelShowing: Bool {
        guard let st = status, st.needsPanel else { return false }
        return !(running && card != nil && sim == nil)
    }

    /// The wing's answer to a key: the stop question first, then the note.
    var pressWing: IslandWing? {
        if stopArmed || status == .stopConfirm { return IslandWing(L10n.tr("⌥⌘V again to stop"), short: L10n.tr("Stop? ⌥⌘V")) }
        return keyNote?.wing
    }

    /// What the capsule says about the start of the call when the start panel is closed.
    var startWing: IslandWing? { running && !startOpen && sim == nil ? start?.wing : nil }

    /// What the wing says before any tag: a key's answer, else the status.
    var wing: IslandWing? {
        pressWing ?? status.map { IslandWing($0.shortTitle, tone: $0.wingTone) }
    }

    /// `en · for you`, or `practice · Q3/8` during a practice interview.
    public var capsuleTag: String {
        if let sim { return sim.capsuleTag }
        return [lang, addresseeTag].compactMap { $0 }.joined(separator: " · ")
    }
}

/// The panel after Start: what kind of call it is and whether help is there.
public struct StartupPanel: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// Brain warming / models loading; `step` says which.
        case starting(step: String)
        /// Brain ready and the listen session is up.
        case ready
        /// The meeting app's audio is being transcribed.
        case listening
    }
    public var phase: Phase
    public var session: String
    /// The meeting app being listened to ("Comet"); nil when none of the known apps is running.
    public var app: String?
    /// The recognizer has produced text from the meeting's audio (separate from `.listening`, which follows the sound).
    public var transcribing = false
    /// Anytime calls: the route this session listens on. Non-nil makes the panel the start card, with the route
    /// chip (spec 2.1).
    public var route: AudioRoute?
    /// The session language (no longer drawn on the start card: language has no chip).
    public var lang = "en"
    /// The interim AUTO language mode is on: `lang` is then the language it picked.
    public var autoLang = false
    /// What kind of call this is; nil while it is open (`asksCallType`) or nobody says.
    public var callType: CallType?
    /// A prepared session whose type nobody has chosen: the panel asks.
    public var asksCallType = false
    /// What the line under the title says.
    public var readiness = Readiness()

    public init(phase: Phase, session: String, app: String?, transcribing: Bool = false, route: AudioRoute? = nil, lang: String = "en",
                autoLang: Bool = false, callType: CallType? = nil, asksCallType: Bool = false, readiness: Readiness = Readiness()) {
        self.phase = phase
        self.session = session
        self.app = app
        self.transcribing = transcribing
        self.route = route
        self.lang = lang
        self.autoLang = autoLang
        self.callType = callType
        self.asksCallType = asksCallType
        self.readiness = readiness
    }

    /// The start card of an anytime session (route chip) rather than the plain start-up panel.
    public var isStartCard: Bool { route != nil }

    public var isStarting: Bool { if case .starting = phase { return true } else { return false } }

    public var title: String {
        if isStarting { return L10n.tr("Starting…") }
        if let callType { return L10n.tr("Listening · \(callType.label)") }
        // The folder of an unprepared call has a made-up name.
        return session.isEmpty || SessionCatalog.isAdhoc(session) ? L10n.tr("Listening") : L10n.tr("Listening · \(session)")
    }

    public var subtitle: String {
        if case .starting(let step) = phase { return step }
        return readiness.parts.map(\.text).joined(separator: " · ")
    }

    /// Something is limited, or the question is open.
    var tone: Readiness.Tone { asksCallType ? .problem : readiness.tone }

    /// What the capsule keeps saying once the panel has closed.
    var wing: IslandWing? {
        if asksCallType { return IslandWing(CallType.question, tone: .limited) }
        switch readiness.answers {
        case .notConfirmed where !isStarting: return IslandWing(L10n.tr("Not confirmed"), tone: .limited)
        case .off: return IslandWing(L10n.tr("Transcript only"), tone: .limited)
        default: break
        }
        return readiness.notes == .profileMissing && !isStarting ? IslandWing(L10n.tr("No profile"), tone: .limited) : nil
    }
}

/// Settings the reducer needs.
public struct OverlayConfig: Equatable, Sendable {
    /// Seconds without new content after which the card collapses to the capsule. `.infinity` (the default): never;
    /// the card stays until the next card replaces it or the user dismisses it.
    public var cardTimeout: TimeInterval = .infinity
    /// Other participants, to name them in the capsule tag (`for Marco`).
    public var otherNames: [String] = []
    public var maxBullets = 3
    public var maxDeepPoints = 4
    /// Topic chips (no question card open) fade after this many seconds. They are hints, not answers, so they never
    /// follow `cardTimeout` (whose default is "never").
    public var topicTimeout: TimeInterval = 15
    /// The meeting's audio counts as sound above this level (dBFS over the last 200 ms; speech through the tap sits far
    /// above, digital silence reads as nil). The "Listening" label follows it.
    public var audibleDbfs: Double = -50
    /// The label goes back to "Ready" after this many seconds without sound.
    public var audibleHold: TimeInterval = 2.5
    /// How long a "reconnected" notice stays (`OverlayStatus.reconnected`).
    public var noticeDuration: TimeInterval = 4
    /// How long the start panel stays once everything is there, and how long when something is not. While it still waits (for the
    /// brain, for the first sound) it stays open.
    public var startGoodDuration: TimeInterval = 6
    public var startProblemDuration: TimeInterval = 12
    /// For this long after the start the pointer over the capsule brings the start panel back.
    public var startHoverWindow: TimeInterval = 60
    /// A key press that asked for an answer says "No answer" when no line came within this many seconds.
    public var keyAnswerWait: TimeInterval = 6
    /// A continuation whose only SAY line is a bank opener waits at most this long for its own S/F answer before the opener
    /// takes the card anyway (`OverlayReducer.promoteContinuation`). The brain hedges a slow F at 1.5 s (`hedge_after_s`) and
    /// D waits 3 s for F's BANK line (`bank_verdict_wait_s`): an F that has no SAY line by then is not coming soon. The clock
    /// runs once a second (`OverlayModel.startClock`), so the opener shows 3 to 4 s after it was held back at the latest.
    public var continuationOpenerWait: TimeInterval = 3
    /// Short cards: an old one folds away by itself (`CardFold`).
    public var cardFolds = true
    /// Short cards: every press ends in a card or in a message that none comes, after a second try too. This is only for a brain that says nothing.
    public var shortKeyWait: TimeInterval = 12

    public init(cardTimeout: TimeInterval = .infinity, otherNames: [String] = []) {
        self.cardTimeout = cardTimeout
        self.otherNames = otherNames
    }
}

/// The bank entries the overlay can show at once on a hit (P tier).
public struct BankOpener: Equatable, Sendable {
    public var opener: String
    public var points: [String]

    public init(opener: String, points: [String]) {
        self.opener = opener
        self.points = points
    }

    /// Reads `<session>/bank.jsonl` for the overlay: id -> opener + points.
    public static func load(sessionDir: URL) -> [String: BankOpener] {
        let url = sessionDir.appendingPathComponent("bank.jsonl")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var out: [String: BankOpener] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let o = JSONValue.decodeObject(String(line)), let id = o[string: "id"], let opener = o[string: "opener"] else { continue }
            out[id] = BankOpener(opener: opener, points: o["points"]?.array?.compactMap(\.string) ?? [])
        }
        return out
    }
}

/// The overlay state machine (plan P1-5): runner events in, `OverlayState` out. No clock of its own: `now` comes
/// with every call, so tests drive time.
public struct OverlayReducer: Sendable {
    public private(set) var state = OverlayState()
    public var config: OverlayConfig
    public var bank: [String: BankOpener]
    /// The `.error` on screen came from the brain in a running call and is about one call: the next card with content
    /// clears it (`clearPerCallStatus`).
    private var clearableError = false
    /// What failed for good, per channel: a capture (`capture_failed`) and a recognizer (`speech_failed`) are tracked apart, so
    /// one channel's recovery never takes down another channel's (or the other kind's) failure, and a second failure never
    /// replaces the first. The panel shows every entry still here.
    private var failures: Set<ChannelFailure> = []
    /// The `.error` the failures last put up, so a recovery only takes down (or rewrites) its own panel.
    private var failurePanel: OverlayStatus?
    /// When the "reconnected" notice on screen goes.
    private var noticeUntil: TimeInterval?
    /// The runner's `transcription_behind` holds.
    private var transcriptBehind = false
    /// The other side was transcribed in this call.
    private var transcriptHeard = false
    /// When the start panel began to say what it says now (`tone`), for closing by itself.
    private var startToneSince: (tone: Readiness.Tone, at: TimeInterval)?
    /// Session start, for `startHoverWindow`.
    private var startedAt: TimeInterval = -.infinity
    /// The pointer opened the start panel, so it closes it again.
    private var startOpenedByPointer = false

    /// The answer a key press waits for.
    private struct KeyWait: Sendable {
        var note: KeyNote
        var since: TimeInterval
        /// The card-now turn the brain opened for it; nil until its first message.
        var turn: String?
    }
    private var keyWait: KeyWait?
    /// The turn of a press that already got "No answer": a line that comes after all takes the note down.
    private var givenUpTurn: String?
    /// A note that goes by itself. It covers a wait, which goes on under it.
    private var keyFlash: (note: KeyNote, until: TimeInterval)?

    /// One channel's permanent failure. `channel` nil: the issue text named no channel.
    private struct ChannelFailure: Hashable, Sendable {
        enum Kind: Int, Sendable { case capture, speech }
        var kind: Kind
        var channel: Channel?

        /// Panel order: the meeting channel first, then the microphone, then unknown; capture before recognition.
        var order: Int {
            let c: Int
            switch channel { case .remote?: c = 0; case .me?: c = 1; case nil: c = 2 }
            return c * 2 + kind.rawValue
        }

        var sentence: String {
            switch (kind, channel) {
            case (.capture, .remote?): return L10n.tr("Verse cannot hear the meeting.")
            case (.capture, .me?): return L10n.tr("Verse cannot hear your microphone.")
            case (.capture, nil): return L10n.tr("Verse lost the audio.")
            case (.speech, .remote?): return L10n.tr("The other side is no longer transcribed.")
            case (.speech, .me?): return L10n.tr("Your side is no longer transcribed.")
            case (.speech, nil): return L10n.tr("The transcript stopped.")
            }
        }

        var wing: String {
            switch (kind, channel) {
            case (.capture, .remote?): return L10n.tr("No meeting audio")
            case (.capture, .me?): return L10n.tr("Mic stopped")
            case (.capture, nil): return L10n.tr("No audio")
            case (.speech, _): return L10n.tr("Transcript stopped")
            }
        }
    }

    /// Streamed text per call id: finished lines and the line being written.
    private struct Lines: Sendable {
        var tier: String
        var turnID: String
        /// The brain call these lines came from (the delta's `id`).
        var callID = ""
        var done: [String] = []
        var current = ""
        var all: [String] { current.isEmpty ? done : done + [current] }
    }

    /// What is known about a turn before (and after) its card exists.
    private struct TurnInfo: Sendable {
        /// The bank entry to show as the P opener: Swift's n-gram hit (outbound) or the brain's paraphrase hit
        /// (`bank_hit` with `via:"embed"`), whichever came last.
        var bankHit: String?
        /// Entries Haiku's `BANK:` check disagreed with (`bank_verdict agree:false`): never shown for this turn.
        var rejectedBankIDs: Set<String> = []
        var chips: [OverlayChip] = []
        var selectedS: String?
        var fID: String?
        var dID: String?
        var openerOK: Bool?
        /// Follow my answer: the newest follow card the brain announced for this turn (`follow.card_id`) ...
        var followCardID: String?
        /// ... the newest one that already has a SAY line (the card keeps showing the previous follow card, or the
        /// original, until the new one has something to show) ...
        var shownFollowID: String?
        /// ... every follow card id announced for the turn (the rest of `covered` belongs to the original card) ...
        var followIDs: Set<String> = []
        /// ... and the points the owner covered, by card id (`covered.card_id` -> point indices).
        var covered: [String: Set<Int>] = [:]

        /// A new remote question: nothing of the follow state carries over.
        mutating func endFollow() {
            followCardID = nil
            shownFollowID = nil
            followIDs = []
            covered = [:]
        }
    }

    private var lines: [String: Lines] = [:]
    private var turns: [String: TurnInfo] = [:]
    /// AUTO language: the language the brain wrote each turn's answer in (`answer_lang`), by turn id.
    private var answerLangs: [String: String] = [:]
    /// Regenerate: the question each regenerated card-now turn answers again (the brain's `regenerate` metric), by turn id.
    private var regenQuestions: [String: String] = [:]
    /// When the regenerate in flight was pressed (or last confirmed busy); `RegenerateRule.inFlightTimeout` after it, it no longer blocks.
    private var regenSince: TimeInterval = 0
    /// Remote `statement` turns not addressed to someone else, by turn id: (text, addressee). The brain may still
    /// answer one as a question; its first S/F SAY line then opens the card.
    private var statements: [String: (text: String, addressee: String)] = [:]
    /// The newest remote turn that is not a fragment: it may open a card late, even when a fragment came after it.
    private var lastRemoteTurnID: String?
    /// The newest remote turn of any kind: a fragment that is the very newest turn may open its card late too.
    private var newestRemoteTurnID: String?
    /// Turns that got a card of their own (`openCard`), for `OverlayState.newestUnansweredRemoteTurnID`.
    private var cardTurns: Set<String> = []
    /// A question turn that continues the turn whose card is on screen (`continues`): that card keeps its text until this turn's
    /// first SAY line, then becomes its card (`promoteContinuation`; a bank opener alone does not replace an answer the card
    /// already shows). Only the newest such turn waits.
    private var pendingContinuation: PendingContinuation?

    private struct PendingContinuation {
        var turnID: String
        var question: String
        var addressee: String
        /// When its bank opener was first held back from a card that shows an answer (`promoteContinuation`).
        var openerHeldSince: TimeInterval?
        /// Its fast answer is over without a SAY line it could show: its F (or selected S) call finished, or F was never
        /// launched (the brain's `done` / `dropped_rate_bucket` metrics). No S/F SAY line is coming.
        var fastOver = false
    }
    /// The turn whose card had to wait before it was shown (`promoteContinuation`).
    private(set) var releasedTurn: String?
    /// Cards a regenerated card took the island from, by turn id: they keep streaming off screen (the history records them),
    /// so the answer to a newer question is neither frozen nor lost while the regenerated one is shown.
    private(set) var backgroundCards: [String: OverlayCard] = [:]
    /// What the other side said last (the open partial, else the last final): the question a card-now answer is for.
    private var lastHeard = ""
    /// The cards of the short-answer route. In use while `state.answerRoute` is `single`; everything about tiers above is then at rest.
    private var live = LiveCards()
    /// The last three answers failed: the island says so once and no more about each one, until a request works.
    private var answersFailing = false
    /// That live requests go around the proxy is said once in a call.
    private var proxySaid = false
    private var lastContent: TimeInterval = 0
    /// When each topic chip (by text) was last seen.
    private var topicSeen: [String: TimeInterval] = [:]
    /// The turn each topic chip (by text) came from, so a bank hit in that turn can take it down again.
    private var topicTurn: [String: String] = [:]
    /// When the meeting's audio was last above `config.audibleDbfs` (or text from it arrived).
    private var lastAudible: TimeInterval = -.infinity
    /// The session's time cue, when its `call.json` has one.
    private var callCue: CallCue?
    /// The teleprompter is open (`setPrompterOpen`): a nudge that arrives meanwhile is dropped. Not part of a session, so
    /// `reset` keeps it.
    private(set) var prompterOpen = false

    public init(config: OverlayConfig = OverlayConfig(), bank: [String: BankOpener] = [:]) {
        self.config = config
        self.bank = bank
    }

    /// The island's Regenerate was pressed: no other press counts until the brain says it is done (or the timeout passes).
    public mutating func beginRegenerate(now: TimeInterval) {
        state.regenerating = true
        regenSince = now
    }

    /// The brain could not be asked (no brain running): the press did not happen.
    public mutating func cancelRegenerate() {
        state.regenerating = false
    }

    // MARK: the answer to a key press

    /// ⌥⌘↩ or ⌥⌘R asked for an answer: the wing says so until the first line, "Nothing heard yet", or "No answer".
    mutating func keyAsked(_ note: KeyNote, now: TimeInterval) {
        keyWait = KeyWait(note: note, since: now)
        keyFlash = nil
        givenUpTurn = nil
        showKeyNote()
    }

    /// A note that needs no answer from the brain.
    mutating func keyFlashed(_ note: KeyNote, now: TimeInterval) {
        keyFlash = (note, now + note.duration)
        showKeyNote()
    }

    /// The press got no answer. A status that says why (no connection, no credit) is left to speak: pressing again would not help.
    mutating func keyFailed(now: TimeInterval) {
        guard let w = keyWait else { return }
        keyWait = nil
        givenUpTurn = w.turn
        keyFlash = nil
        if !answersStopped { keyFlash = (.noAnswer, now + KeyNote.noAnswer.duration) }
        showKeyNote()
    }

    /// When the note on screen changes by itself; nil: it does not.
    var keyNoteDeadline: TimeInterval? {
        [keyFlash?.until, keyWait.map { $0.since + keyAnswerWait }].compactMap { $0 }.min()
    }

    private var keyAnswerWait: TimeInterval { state.answerRoute == .single ? config.shortKeyWait : config.keyAnswerWait }

    private mutating func showKeyNote() { state.keyNote = keyFlash?.note ?? keyWait?.note }

    private mutating func clearKeyNotes() {
        keyWait = nil
        keyFlash = nil
        givenUpTurn = nil
        showKeyNote()
    }

    /// No answer can come until this status goes.
    private var answersStopped: Bool {
        if answersFailing { return true }
        switch state.status {
        case .offline?, .creditExhausted?, .restarting?: return true
        case .error?: return ["no_api_key", "invalid_api_key", Self.answersOffReason].contains { state.status == Self.errorStatus(reason: $0) }
        default: return false
        }
    }

    /// The first message about a card-now turn nobody knew before belongs to the press that waits. Read before the message is
    /// applied (which makes the turn known).
    private mutating func claimKeyTurn(_ o: [String: JSONValue]) {
        guard keyWait != nil, keyWait?.turn == nil, let tid = o[string: "turn_id"], Self.isNowTurn(tid), turns[tid] == nil else { return }
        keyWait?.turn = tid
    }

    /// Ends the wait when the brain's message `o` (already applied) brought a line, or the news that none comes.
    private mutating func settleKey(_ o: [String: JSONValue], now: TimeInterval) {
        let stage = o.type == "metric" ? o[string: "stage"] : nil
        if stage == "card_now_empty" {
            clearKeyNotes()
            keyFlashed(.nothingHeard, now: now)
            return
        }
        // The brain is still writing the previous new answer: that is the one to wait for.
        if stage == "regenerate_busy", let by = o[string: "by"] { keyWait?.turn = by }
        if let tid = keyWait?.turn ?? givenUpTurn, hasLine(tid) {
            keyWait = nil
            givenUpTurn = nil
            if keyFlash?.note == .noAnswer { keyFlash = nil }
            showKeyNote()
            return
        }
        guard let wait = keyWait else { return }
        switch o.type {
        case "status":
            guard ["error", "offline", "credit_exhausted"].contains(o[string: "state"] ?? "") else { return }
            // An error about another turn's call says nothing about this one.
            if let tid = o[string: "turn_id"], !tid.isEmpty, tid != wait.turn { return }
            keyFailed(now: now)
        case "metric":
            if stage == "regenerate_empty" || (stage == "regenerate_done" && o[string: "turn_id"] == wait.turn) { keyFailed(now: now) }
        default:
            break
        }
    }

    /// Something of turn `tid`'s answer can be read.
    private func hasLine(_ tid: String) -> Bool {
        if let c = state.card, c.turnID == tid, !c.isEmpty { return true }
        return lines.values.contains { l in
            guard l.turnID == tid else { return false }
            let p = Self.parseLines(l)
            return p.say != nil || !p.items.isEmpty
        }
    }

    public mutating func reset(lang: String) {
        state = OverlayState()
        state.lang = lang
        lines = [:]
        turns = [:]
        answerLangs = [:]
        regenQuestions = [:]
        regenSince = 0
        statements = [:]
        lastRemoteTurnID = nil
        newestRemoteTurnID = nil
        cardTurns = []
        pendingContinuation = nil
        releasedTurn = nil
        backgroundCards = [:]
        lastHeard = ""
        live = LiveCards()
        answersFailing = false
        proxySaid = false
        topicSeen = [:]
        topicTurn = [:]
        lastAudible = -.infinity
        callCue = nil
        clearableError = false
        clearKeyNotes()
        failures = []
        failurePanel = nil
        noticeUntil = nil
        transcriptBehind = false
        transcriptHeard = false
        startToneSince = nil
        startedAt = -.infinity
        startOpenedByPointer = false
    }

    /// The teleprompter opened or closed. Opening it takes a nudge down (the prompter takes the island's body), and while it
    /// is open new nudges are dropped.
    public mutating func setPrompterOpen(_ open: Bool) {
        prompterOpen = open
        if open { state.nudge = nil }
    }

    /// A tap on the nudge (the island body or its amber point on the card): only the nudge goes.
    public mutating func dismissNudge() {
        state.nudge = nil
    }

    /// While the prompter, a practice interview or a status panel is showing, an incoming nudge is dropped (not kept for
    /// later: it is about this moment of the call).
    private var nudgeBlocked: Bool {
        !state.running || prompterOpen || state.sim != nil || state.statusPanelShowing
    }

    /// Sets (or, with nil, removes) the call's time cue. `tick` moves `state.timeCue` with the clock.
    public mutating func setCallCue(_ cue: CallCue?, now: TimeInterval) {
        callCue = cue
        state.timeCue = cue?.phase(now: now)
    }

    // MARK: events

    public mutating func apply(_ e: RunnerEvent, now: TimeInterval) {
        if case .brain(let o) = e, let route = o[string: "answer_route"].flatMap(AnswerRoute.init(rawValue:)) {
            if o.type == "answer_route" { answerRouteChanged(to: route, now: now); return }
            if o.type == "status" { setAnswerRoute(route) }
        }
        switch e {
        case .brain(let o) where state.answerRoute == .single:
            applyBrainSingle(o, now: now)
        case .chip where state.answerRoute == .single:
            break       // a short card has no chips, and a topic alone is nothing he asked for
        case .brain(let o):
            claimKeyTurn(o)
            applyBrain(o, now: now)
            refreshBackground(o[string: "turn_id"])
            promoteContinuation(o[string: "turn_id"], now: now)
            settleKey(o, now: now)
        case .chip(let o):
            applyChip(o, now: now)
            refreshBackground(o[string: "turn_id"])
            promoteContinuation(o[string: "turn_id"], now: now)
        case .outbound(let o):
            applyOutbound(o, now: now)
            refreshBackground(o[string: "turn_id"])
            promoteContinuation(o[string: "turn_id"], now: now)
        case .status(let st, let m):
            // The runner's own `error` is one thing: it gave the brain up, no answers for the rest of the call.
            applyStatus(st, message: m, reason: st == "error" ? Self.answersOffReason : nil)
            if st == "error" || st == "restarting" { brainEnded(now: now) }
            if st == "error" || st == "restarting" { keyFailed(now: now) }
            if st == "transcription_behind" || st == "transcription_current" { setTranscriptBehind(st == "transcription_behind") }
        case .issue(let code, let m, let channel):
            applyIssue(code, message: m, channel: channel, now: now)
        case .level(let remote, let me): applyLevel(remoteDbfs: remote, meDbfs: me, now: now)
        case .metric(let o):
            if o[string: "stage"] == "session_t0" {
                state.running = true
                if state.activity == .idle || state.activity == .warming { state.activity = .listening }
                state.start?.phase = .ready
            }
        case .ended(let code):
            state.running = false
            state.regenerating = false
            state.activity = .idle
            state.card = nil
            state.nudge = nil
            state.topics = []
            state.startOpen = false
            state.start = nil
            state.addresseeTag = nil
            state.tagDimmed = false
            state.remoteSpeaking = false
            state.remoteBars = [0, 0, 0]
            state.meBars = [0, 0, 0]
            state.stopArmed = false
            clearKeyNotes()
            setTranscriptBehind(false)
            if state.meetingPrompt?.kind == .roomRoute { state.meetingPrompt = nil }
            if state.status?.isTransientNotice == true { state.status = nil; noticeUntil = nil }
            if code != 0, state.status == nil { state.status = Self.endStatus(code: code) }
            if code == 0, state.status == .restarting || state.status == .offline || state.status == .rateLimited { state.status = nil }
        }
        if case .ended = e {
            pendingContinuation = nil
            live = LiveCards()
        }
        // On the short-answer route most turns have no card because they need none.
        state.newestUnansweredRemoteTurnID = state.answerRoute == .single ? nil : lastRemoteTurnID.flatMap { cardTurns.contains($0) ? nil : $0 }
    }

    /// Collapses a card that has had no new content for `cardTimeout`, or folds an old short card. `hold`: what keeps a short card open.
    public mutating func tick(now: TimeInterval) { tick(now: now, hold: CardFold.Hold()) }

    mutating func tick(now: TimeInterval, hold: CardFold.Hold) {
        if state.regenerating, now - regenSince >= RegenerateRule.inFlightTimeout { state.regenerating = false }
        if callCue != nil || state.timeCue != nil { state.timeCue = callCue?.phase(now: now) }
        if let until = noticeUntil, now >= until {
            noticeUntil = nil
            if state.status?.isTransientNotice == true { state.status = nil }
        }
        if transcriptBehind { setTranscriptBehind(true) }      // another status had its place
        if let w = keyWait, now - w.since >= keyAnswerWait { keyFailed(now: now) }
        if let f = keyFlash, now >= f.until {
            keyFlash = nil
            showKeyNote()
        }
        if state.remoteSpeaking, now - lastAudible >= config.audibleHold {
            state.remoteSpeaking = false
            state.remoteBars = [0, 0, 0]
        }
        // A continuation opener held back for its own S/F answer takes the card once `continuationOpenerWait` has passed.
        if let p = pendingContinuation, p.openerHeldSince != nil { promoteContinuation(p.turnID, now: now) }
        if state.answerRoute == .single {
            if live.tick(now: now, folds: config.cardFolds, hold: hold, answerComing: keyWait != nil || state.regenerating) { keyFlashed(.folded, now: now) }
            showLive(now: now)
        } else if state.card != nil, now - lastContent >= config.cardTimeout {
            state.card = nil
            pendingContinuation = nil
            if state.activity == .thinking { state.activity = .listening }
        }
        closeStartPanel(now: now)
        if !state.topics.isEmpty {
            state.topics.removeAll { now - (topicSeen[$0.text] ?? now) >= config.topicTimeout }
            topicSeen = topicSeen.filter { now - $0.value < config.topicTimeout }
        }
    }

    /// Marks the start of a session (Start pressed): the capsule shows warming until the brain is ready, and the
    /// start-up panel stays open until the first card or until the user collapses it.
    public mutating func sessionStarting(lang: String, session: String = "", app: String? = nil, route: AudioRoute? = nil,
                                         unprepared: Bool = false, auto: Bool = false, callType: CallType? = nil,
                                         asksCallType: Bool = false, profileMissing: Bool = false, answerRoute: AnswerRoute = .classic,
                                         now: TimeInterval = 0) {
        reset(lang: lang)
        state.answerRoute = answerRoute       // what he chose; the brain says in its `ready` whether it is so
        startedAt = now
        state.running = true
        state.activity = .warming
        state.route = route
        state.unprepared = unprepared
        state.startup = StartupPanel(phase: .starting(step: L10n.tr("Loading speech recognition and answers")), session: session, app: app,
                                     route: route, lang: lang, autoLang: auto, callType: callType, asksCallType: asksCallType,
                                     readiness: Readiness(notes: profileMissing ? .profileMissing : .unknown))
    }

    /// He said what kind of call this is, or changed it.
    public mutating func callTypeChosen(_ type: CallType) {
        state.start?.callType = type
        state.start?.asksCallType = false
        startToneSince = nil
        if state.status == Self.callTypeNotSaved {
            state.status = answersFailing ? Self.errorStatus(reason: Self.answersFailingReason) : nil
            clearableError = false
        }
        // An empty card of a turn that nobody will answer now. One he asked for with the key is still answered.
        if state.answerRoute == .classic, !type.hasAutomaticCards, let c = state.card, c.say == nil, c.bullets.isEmpty, !Self.isNowTurn(c.turnID) {
            state.card = nil
            pendingContinuation = nil
            if state.activity == .thinking { state.activity = .listening }
        }
    }

    /// The start panel goes by itself: soon when all is well, later when something is limited (the capsule then keeps saying it).
    private mutating func closeStartPanel(now: TimeInterval) {
        guard let p = state.startup, !p.isStarting, !startOpenedByPointer, state.card == nil else {
            startToneSince = nil
            return
        }
        if startToneSince?.tone != p.tone { startToneSince = (p.tone, now) }
        guard let since = startToneSince?.at, p.tone != .waiting else { return }
        if now - since >= (p.tone == .good ? config.startGoodDuration : config.startProblemDuration) {
            state.startOpen = false
            startToneSince = nil
        }
    }

    /// The pointer rests on the capsule, or has left the island. In the first minute, and while something is limited, it shows the start
    /// panel again for as long as it stays.
    public mutating func pointerOver(_ over: Bool, now: TimeInterval) {
        if over {
            guard state.running, !state.startOpen, state.sim == nil, state.card == nil, let p = state.start,
                  p.tone == .problem || now - startedAt < config.startHoverWindow else { return }
            state.startOpen = true
            startOpenedByPointer = true
        } else if startOpenedByPointer {
            state.startOpen = false
            startOpenedByPointer = false
        }
    }

    private mutating func refreshTranscript() {
        state.start?.readiness.transcript = !failures.isEmpty ? .stopped : transcriptBehind ? .behind : transcriptHeard ? .on : .waiting
    }

    /// A request worked: the model answered.
    private mutating func answersProven() {
        switch state.start?.readiness.answers {
        case .notConfirmed?, .off(.connection)?: state.start?.readiness.answers = .on
        default: break
        }
    }

    /// Reads what the brain says about the call's notes and the state of its first request.
    private mutating func readReadiness(_ o: [String: JSONValue]) {
        if let notes = CallNotes(brain: o) {
            // A missing profile stays missing until the brain names one it loaded (`me`); the same message always names the notes.
            let hasProfile = if case .object? = o["me"] { true } else { false }
            if hasProfile || state.start?.readiness.notes != .profileMissing { state.start?.readiness.notes = .loaded(notes) }
        }
        switch o.type {
        case "delta": answersProven()
        case "metric":
            if let stage = o[string: "stage"], stage == "keepalive" || stage == "rewarm" { answersProven() }
        case "status" where o[string: "state"] == "ready":
            if o[bool: "degraded"] == true { state.start?.readiness.answers = .notConfirmed }
        case "notice" where o[string: "kind"] == "me_missing":
            state.start?.readiness.notes = .profileMissing
        default: break
        }
    }

    /// A mid-call route or language switch: the labels follow, nothing else moves. The open card, the topic chips and what the
    /// reducer remembers of the turns belong to the call, which goes on.
    public mutating func listeningChanged(route: AudioRoute, lang: String, app: String?, auto: Bool? = nil) {
        state.route = route
        state.lang = lang
        state.start?.route = route
        state.start?.lang = lang
        if let auto { state.start?.autoLang = auto }
        state.start?.app = app
    }

    /// The user collapsed the open panel or card (click on the capsule). A nudge goes with it; when the nudge was the body
    /// (no card open), that click closes only the nudge. A click on the bare capsule of a call brings back the card that folded away, else it
    /// opens the start panel.
    public mutating func collapse(now: TimeInterval = 0) {
        let hadNudge = state.nudge != nil
        state.nudge = nil
        if state.card != nil, state.answerRoute == .single {
            live.close()
            showLive(now: now)
        } else if state.card != nil {
            state.card = nil
            pendingContinuation = nil
            if state.activity == .thinking { state.activity = .listening }
        } else if hadNudge {
            return
        } else if reopenFolded(now: now) {
            return
        } else if !state.topics.isEmpty {
            state.topics = []
            topicSeen = [:]
        } else {
            state.startOpen = !state.startOpen && state.running && state.sim == nil && state.start != nil
            startOpenedByPointer = false
            startToneSince = nil
        }
    }

    private mutating func touch(_ now: TimeInterval) { lastContent = now }

    mutating func setStatus(_ s: OverlayStatus?) { state.status = s }

    mutating func setStopArmed(_ on: Bool) { state.stopArmed = on }

    mutating func setPrompt(_ p: MeetingPrompt?) { state.meetingPrompt = p }

    /// The runner gave the brain up: no answers for the rest of the call.
    static let answersOffReason = "answers_off"
    /// The brain's: three answers in a row failed. It says `ready` when a request works again.
    static let answersFailingReason = "answers_failing"

    /// What an `error` says, by its `reason` (brain/verse_brain/runtime/engine.py: NO_API_KEY, INVALID_API_KEY, BAD_SESSION;
    /// `answersOffReason` is the runner's). `aboutCall`: the brain named the call that failed. The raw message is never shown:
    /// the controller logs it.
    static func errorStatus(reason: String?, aboutCall: Bool = false) -> OverlayStatus {
        switch reason {
        case "no_api_key"?:
            return .error(L10n.tr("No Anthropic API key. Add it in Settings, then start again."), wing: L10n.tr("No API key"))
        case "invalid_api_key"?:
            return .error(L10n.tr("The Anthropic API key was not accepted. Check it in Settings, then start again."), wing: L10n.tr("Key rejected"))
        case "bad_session"?:
            return .error(L10n.tr("The files of this session cannot be read. Prepare it again, or start unprepared."))
        case VerseRunner.protocolMismatch?:
            return .error(L10n.tr("Verse and its answer engine are different versions. Install Verse again."), wing: L10n.tr("Versions differ"))
        case answersFailingReason?:
            return .error(L10n.tr("Answers do not come through. The transcript goes on, and Verse keeps trying."), wing: L10n.tr("No answers now"))
        case answersOffReason?:
            return .error(L10n.tr("Answers are off for the rest of this call. The transcript goes on."), wing: L10n.tr("Answers are off"))
        default:
            return aboutCall ? .error(L10n.tr("That answer failed. Verse keeps listening."), wing: L10n.tr("Answer failed"))
                             : .error(L10n.tr("Something went wrong. The details are in the log."))
        }
    }

    /// Why listening did not start (or did not come back after a switch), by `ListenError.code`.
    static func listenStatus(code: String) -> OverlayStatus {
        switch code {
        case "tap_failed": return .error(L10n.tr("Verse cannot reach the meeting app's audio. Open the call, then start again."))
        case "mic_failed": return .error(L10n.tr("The microphone did not open. Check the input device, then start again."))
        case "speech_unavailable": return .error(L10n.tr("Speech recognition did not start. Try again, or choose another call language in Settings."))
        default: return .error(L10n.tr("Verse could not start listening. Try again."))
        }
    }

    /// A run that ended with an exit code and no status of its own (`VerseRunner.run`: 2 is an unreadable session folder).
    static func endStatus(code: Int32) -> OverlayStatus {
        code == 2 ? errorStatus(reason: "bad_session") : .error(L10n.tr("The session ended with an error."))
    }

    private mutating func applyStatus(_ st: String, message: String, reason: String? = nil, aboutCall: Bool = false) {
        switch st {
        case "warming":
            state.activity = .warming
            state.start?.readiness.answers = .warming
        case "ready":
            if answersFailing { state.start?.readiness.answers = .on }       // this one says that a request worked
            clearAnswerErrors()
            // After the warm-up a request has worked. Later in a call `ready` only means that the connection is back.
            switch state.start?.readiness.answers {
            case .warming?: state.start?.readiness.answers = .on
            case .off(.connection)?: state.start?.readiness.answers = .notConfirmed
            default: break
            }
            if state.start?.isStarting == true { state.start?.phase = .starting(step: L10n.tr("Answers ready · starting speech recognition")) }
            if state.activity == .warming || state.activity == .offline || state.activity == .idle { state.activity = .listening }
            if state.status == .offline || state.status == .rateLimited || state.status == .restarting { state.status = nil }
        case "offline":
            state.status = .offline
            state.activity = .offline
            state.start?.readiness.answers = .off(.connection)
        case "rate_limited": state.status = .rateLimited
        case "credit_exhausted":
            state.start?.readiness.answers = .off(.credit)
            state.status = .creditExhausted(L10n.tr("Your Anthropic credit is used up. Add credit, then start again."))
        case "refusal": break   // the fast tiers show nothing; D still answers
        case "restarting":
            state.status = .restarting
            state.start?.readiness.answers = .warming
        case "error":
            state.status = Self.errorStatus(reason: reason, aboutCall: aboutCall)
            switch reason {
            case "no_api_key"?: state.start?.readiness.answers = .off(.noKey)
            case "invalid_api_key"?: state.start?.readiness.answers = .off(.key)
            case "no_credit"?: state.start?.readiness.answers = .off(.credit)
            case Self.answersFailingReason?:
                answersFailing = true
                if keyFlash?.note == .noAnswer { keyFlash = nil }
                showKeyNote()
                state.start?.readiness.answers = .notConfirmed
            case Self.answersOffReason?, VerseRunner.protocolMismatch?: state.start?.readiness.answers = .off(.other)
            default: break
            }
            // A brain error in a running call (one failed request, an internal error) goes away with the next card that has
            // content. A missing or rejected key, no credit or a bad session folder stays until dismissed.
            clearableError = state.running && !Self.lastingErrorReasons.contains(reason ?? "")
            return
        case "permission_denied": state.status = .permission(message)
        case "listen_failed": state.status = Self.listenStatus(code: message)
        default: break
        }
        // Any other status replaces the error; `listen_failed` is an error of its own that no card can clear.
        if st == "listen_failed" { clearableError = false } else if case .error? = state.status {} else { clearableError = false }
    }

    /// A runtime problem of the listen session (VerseRunner `issue`). Review H5/H8: a channel whose capture or recognizer died
    /// for good is an error no card clears, like `listen_failed`; a capture that came back takes its own error down. A recovered
    /// capture or recognizer then says so briefly ("Microphone reconnected", `OverlayStatus.reconnected`): there was a gap in
    /// the transcript. Failures are kept per channel and kind (the issue's own `channel`; only when it has none, the channel the
    /// text names, see `ListenError.channel(inIssueMessage:)`): the panel stays until every failed channel has recovered and
    /// names the ones still down.
    private mutating func applyIssue(_ code: String, message m: String, channel field: Channel?, now: TimeInterval) {
        let channel = field ?? ListenError.channel(inIssueMessage: m)
        switch code {
        case "permission_denied": state.status = .permission(m.contains("microphone") ? "microphone" : "audioCapture")
        case "capture_failed", "speech_failed":
            failures.insert(ChannelFailure(kind: code == "capture_failed" ? .capture : .speech, channel: channel))
            showFailures()
            refreshTranscript()
            clearableError = false
        case "capture_recovered":
            recover(.capture, channel: channel)
            let part: OverlayStatus.Recovered = channel == .me ? .microphone : channel == .remote ? .meetingAudio : .audio
            showReconnected(part, now: now)
        case "speech_recovered":
            recover(.speech, channel: channel)
            showReconnected(.transcription, now: now)
        default: break
        }
    }

    /// "Transcript is behind", where nothing else has to be said.
    private mutating func setTranscriptBehind(_ on: Bool) {
        transcriptBehind = on
        if on, state.running, state.status == nil { state.status = .transcriptBehind }
        if !on, state.status == .transcriptBehind { state.status = nil }
        refreshTranscript()
    }

    /// The "reconnected" notice, in a running call, only where nothing else is showing (an error, a permission message, "No
    /// connection" stay) or another such notice is (the two merge and the time starts again).
    private mutating func showReconnected(_ part: OverlayStatus.Recovered, now: TimeInterval) {
        guard state.running else { return }
        switch state.status {
        case nil: state.status = .reconnected([part])
        case .transcriptBehind?: state.status = .reconnected([part])
        case .reconnected(let parts)?: state.status = .reconnected(parts.union([part]))
        default: return
        }
        noticeUntil = now + config.noticeDuration
    }

    /// Puts up every failure still standing, one sentence each, in a fixed order; the wing names the first.
    private mutating func showFailures() {
        let standing = failures.sorted { $0.order < $1.order }
        guard let first = standing.first else { return }
        let text = standing.map(\.sentence) + [L10n.tr("If it does not come back, stop and start again.")]
        let panel = OverlayStatus.error(text.joined(separator: " "), wing: first.wing)
        state.status = panel
        failurePanel = panel
    }

    /// A channel's capture or recognizer works again: its failure goes; the panel shows what is left, or goes too. A recovery
    /// whose text names no channel is applied only when exactly one failure of that kind stands (nothing to guess between).
    private mutating func recover(_ kind: ChannelFailure.Kind, channel: Channel?) {
        let key: ChannelFailure
        if let channel {
            key = ChannelFailure(kind: kind, channel: channel)
        } else {
            let ofKind = failures.filter { $0.kind == kind }
            guard ofKind.count == 1, let only = ofKind.first else { return }
            key = only
        }
        guard failures.remove(key) != nil else { return }
        refreshTranscript()
        // Only the panel the failures put up is changed; a status that replaced it since stays.
        guard let shown = failurePanel, state.status == shown else { return }
        if failures.isEmpty {
            state.status = nil
            failurePanel = nil
        } else {
            showFailures()
        }
    }

    /// `reason`s of a brain `status error` that are not about one call (brain/verse_brain/runtime/engine.py).
    static let lastingErrorReasons: Set<String> = ["no_api_key", "invalid_api_key", "no_credit", "bad_session", VerseRunner.protocolMismatch, answersOffReason,
                                                    answersFailingReason]

    /// A new card with content proves the brain answers again: a per-call error and the rate-limit chip go (review H6; the
    /// brain never sends the `ready` that would clear `rate_limited`).
    private mutating func clearPerCallStatus() {
        guard state.running else { return }
        if state.status == .rateLimited {
            state.status = nil
        } else if clearableError, case .error? = state.status {
            state.status = nil
            clearableError = false
        }
    }

    /// Answers work again, or come another way now: what was said about failed ones no longer holds.
    private mutating func clearAnswerErrors() {
        let failing = state.status == Self.errorStatus(reason: Self.answersFailingReason)
        answersFailing = false
        guard failing || clearableError, case .error? = state.status, state.status != Self.callTypeNotSaved else { return }
        state.status = nil
        clearableError = false
    }

    private static var callTypeNotSaved: OverlayStatus {
        .error(L10n.tr("The kind of call could not be saved. It counts for this call only."), wing: L10n.tr("Not saved"))
    }

    /// His choice counts for the running call, but the session's folder could not be written. Said until the next card or a choice that is saved.
    mutating func callTypeNotSaved() {
        state.status = Self.callTypeNotSaved
        clearableError = true
    }

    /// Raw level of the meeting's audio (about ten a second): the start-up panel says "Listening" while there is sound,
    /// within a poll or two of it starting, and "Ready" again after `audibleHold` without. The text signal
    /// (`transcribing`) is separate and arrives later.
    private mutating func applyLevel(remoteDbfs: Double?, meDbfs: Double?, now: TimeInterval) {
        state.remoteBars = Array((state.remoteBars + [Self.barLevel(remoteDbfs)]).suffix(3))
        state.meBars = Array((state.meBars + [Self.barLevel(meDbfs)]).suffix(3))
        if let db = remoteDbfs, db > config.audibleDbfs { lastAudible = now }
        let speaking = now - lastAudible < config.audibleHold
        if state.remoteSpeaking != speaking {
            state.remoteSpeaking = speaking
            if !speaking { state.remoteBars = [0, 0, 0] }
        }
        guard let panel = state.start else { return }
        if case .starting = panel.phase { return }
        if let db = remoteDbfs, db > config.audibleDbfs {
            lastAudible = now
            if panel.phase == .ready { state.start?.phase = .listening }
        } else if panel.phase == .listening, lastAudible.isFinite, now - lastAudible >= config.audibleHold {
            state.start?.phase = .ready
            state.start?.transcribing = false
        }
    }

    /// -60 dBFS (and nil: no signal) is an empty bar, -20 dBFS and above a full one.
    static func barLevel(_ dbfs: Double?) -> Double {
        guard let db = dbfs else { return 0 }
        return min(1, max(0, (db + 60) / 40))
    }

    /// The other side of the call: `remote` in a meeting, `room` on the room route (the one microphone, nobody told apart).
    private static func isOtherSide(_ speaker: String?) -> Bool { speaker == "remote" || speaker == "room" }

    /// Card-now answers (⌥⌘↩) come as plain deltas on a turn id `now-<n>` for which no `turn` was ever sent.
    private static func isNowTurn(_ id: String) -> Bool { id.hasPrefix("now-") }

    private mutating func applyOutbound(_ o: [String: JSONValue], now: TimeInterval) {
        if (o.type == "partial" || o.type == "turn"), Self.isOtherSide(o[string: "speaker"]), let text = o[string: "text"], !text.isEmpty {
            lastHeard = text
        }
        if (o.type == "partial" || o.type == "turn"), Self.isOtherSide(o[string: "speaker"]), state.start != nil {
            // The meeting app's audio is being transcribed (text implies sound: the label stays on for the hold time).
            if state.start?.phase == .ready { state.start?.phase = .listening }
            if state.start?.phase == .listening { state.start?.transcribing = true }
            transcriptHeard = true
            refreshTranscript()
            lastAudible = now
        }
        guard let tid = o[string: "turn_id"] else { return }
        if state.answerRoute == .single {
            if o.type == "turn" { hearSingle(tid, o, now: now) }
            return
        }
        switch o.type {
        case "bank_hit":
            guard let bid = o[string: "bank_id"] else { return }
            turns[tid, default: TurnInfo()].bankHit = bid
            bankHitLanded(turnID: tid, now: now)
        case "turn":
            guard Self.isOtherSide(o[string: "speaker"]) else { return }
            let who = o[string: "addressee"] ?? "unknown"
            let kind = o[string: "kind"] ?? "question"
            let text = o[string: "text"] ?? ""
            newestRemoteTurnID = tid
            // A fragment never takes the "newest turn" from the turn before it: a late SAY line or bank hit of that turn still
            // opens its card.
            // A turn addressed to someone else is nobody's question to answer: not the newest unanswered turn either.
            if kind != "fragment", who != "other" { lastRemoteTurnID = tid }
            if who == "other" {
                state.addresseeTag = otherName(in: text).map { L10n.tr("for \($0)") } ?? L10n.tr("for someone else")
                state.tagDimmed = true
                return
            }
            // No card by itself: a private call, or words from long ago (the brain has the same two rules). ⌥⌘↩ still asks for one.
            if state.start?.callType?.hasAutomaticCards == false || (o[double: "lag_s"] ?? 0) > Self.maxLag { return }
            guard kind == "question" else {
                // A statement or a fragment waits: the brain answers it when a prepared question matched it (its bank
                // hit), or when it takes a statement as a question. Nothing else opens a card for it.
                statements[tid] = (text, who)
                if turns[tid]?.bankHit != nil { openCard(turnID: tid, question: text, addressee: who, now: now) }
                return
            }
            // The next piece of the question on screen (`continues`): the card keeps its text until this turn's first SAY line.
            if let c = o[string: "continues"], state.card != nil, c == state.card?.turnID || c == pendingContinuation?.turnID {
                pendingContinuation = PendingContinuation(turnID: tid, question: text, addressee: who)
                return
            }
            openCard(turnID: tid, question: text, addressee: who, now: now)
        default:
            break
        }
    }

    /// A late card (a statement the brain answers anyway, a late bank hit) is opened only for the newest remote turn: the newest
    /// that is not a fragment, or a fragment that is itself the newest turn.
    private func mayOpenLate(_ tid: String) -> Bool { tid == lastRemoteTurnID || tid == newestRemoteTurnID }

    /// The waiting continuation takes the card once it has a SAY line of its own (P, the selected S, F, or D's correction).
    ///
    /// A bank opener alone (P) does not take the card from a card that already shows an answer of its own (S, F, D or a
    /// follow line): the next piece of a question is often only a tail ("can you tell me a bit about that"), and the brain's
    /// paraphrase matcher sees that piece without the question it belongs to, so its prepared opener can be for a different
    /// question. The continuation then waits for its own S/F answer. A card that shows a P opener itself, or no SAY line
    /// yet, still gives way to the continuation's P opener as before.
    ///
    /// The wait ends once no S/F SAY line is coming soon (`openerMayTakeCard`): its fast call finished without one or was
    /// never launched, its D has started streaming (D is decided after F and answers later), or `continuationOpenerWait`
    /// passed since the opener was held back (`tick`). Then the opener takes the card after all: the turn is a new question
    /// (the brain did not drop it as a tail: `dropped_tail` ends the wait with the old card kept), and an opener for it is
    /// better than the previous question's answer.
    private mutating func promoteContinuation(_ tid: String?, now: TimeInterval) {
        guard var p = pendingContinuation, tid == p.turnID, let shown = state.card,
              let next = assemble(OverlayCard(turnID: p.turnID, question: p.question)), next.say != nil else { return }
        if next.sayTier == "P", let shownTier = shown.sayTier, shown.say != nil, shownTier != "P", !openerMayTakeCard(p, now: now) {
            if p.openerHeldSince == nil {
                p.openerHeldSince = now
                pendingContinuation = p
            }
            return
        }
        if next.sayTier == "P", p.openerHeldSince != nil { releasedTurn = p.turnID }
        openCard(turnID: p.turnID, question: p.question, addressee: p.addressee, now: now)
    }

    /// A held-back continuation opener may take the card: no S/F SAY line of its turn is coming soon.
    private func openerMayTakeCard(_ p: PendingContinuation, now: TimeInterval) -> Bool {
        if p.fastOver || turns[p.turnID]?.dID != nil { return true }
        guard let since = p.openerHeldSince else { return false }
        return now - since >= config.continuationOpenerWait
    }

    /// The brain's per-call metrics for the waiting continuation: its fast call is over (`done` of its F, or of the S it
    /// selected) or was never launched (`dropped_rate_bucket` for F); a `dropped_tail` turn asks nothing new, so nothing is
    /// launched for it and the card on screen stays (its opener, if any, never takes over).
    private mutating func continuationMetric(_ o: [String: JSONValue], stage: String) {
        guard var p = pendingContinuation, o[string: "turn_id"] == p.turnID else { return }
        let tier = o[string: "tier"]
        switch stage {
        case "done":
            let selected = turns[p.turnID]?.selectedS
            guard tier == "F" || (tier == "S" && selected != nil && o[string: "id"] == selected) else { return }
        case "dropped_rate_bucket":
            guard tier == "F" else { return }
        case "dropped_tail":
            pendingContinuation = nil
            return
        default:
            return
        }
        p.fastOver = true
        pendingContinuation = p
    }

    /// `nudgeTurn`: the turn the card answers, for the nudge rule (nil: `tid`). `keepNudge`: a regenerated card answers an
    /// earlier card again, so the nudge on screen stays whatever its turn.
    private mutating func openCard(turnID tid: String, question: String, addressee who: String, now: TimeInterval,
                                   nudgeTurn: String? = nil, keepNudge: Bool = false) {
        // A card for a later turn than the one that triggered the nudge takes it down; the same turn's card keeps it.
        if !keepNudge, let n = state.nudge, n.isOutdated(byCardFor: nudgeTurn ?? tid) { state.nudge = nil }
        statements[tid] = nil
        backgroundCards[tid] = nil
        cardTurns.insert(tid)
        pendingContinuation = nil
        // A new remote question ends follow mode for the card it replaces.
        if let previous = state.card?.turnID, previous != tid { turns[previous]?.endFollow() }
        state.addresseeTag = who == "me" ? L10n.tr("for you") : nil
        state.tagDimmed = false
        state.card = OverlayCard(turnID: tid, question: question)
        if state.status == .meMissing { state.status = nil }
        state.startOpen = false
        startOpenedByPointer = false
        state.topics = []
        topicSeen = [:]
        state.activity = .thinking
        touch(now)
        refreshCard(now: now)
    }

    /// A statement the brain answers anyway: an S or F stream with a complete `SAY:` prefix means it took the turn
    /// as a question. Only the newest remote turn qualifies, so a late answer never takes over a newer card.
    private mutating func openReclassifiedStatement(turnID tid: String, tier: String, lines l: Lines, now: TimeInterval) {
        guard state.card?.turnID != tid, mayOpenLate(tid), let st = statements[tid],
              tier == "S" || tier == "F",
              l.all.contains(where: { let t = $0.trimmingCharacters(in: .whitespaces); return t.hasPrefix("SAY:") && !ModelLine.isSentinel(t) }) else { return }
        openCard(turnID: tid, question: st.text, addressee: st.addressee, now: now)
    }

    private func otherName(in text: String) -> String? {
        let words = Set(text.lowercased().split { !$0.isLetter && $0 != "'" }.map(String.init))
        return config.otherNames.first { name in
            let parts = name.lowercased().split(separator: " ").map(String.init)
            return !parts.isEmpty && parts.allSatisfy { words.contains($0) }
        }
    }

    /// A bank entry matched the turn (the engine's n-gram hit or the brain's paraphrase hit). The brain answers a turn
    /// with a hit whatever Swift called it, so a statement or fragment that is still waiting (the hit came after the turn
    /// closed) opens its card now, the newest turn only. The turn's topic chips go: it has an answer of its own.
    private mutating func bankHitLanded(turnID tid: String, now: TimeInterval) {
        let gone = state.topics.filter { topicTurn[$0.text] == tid }.map(\.text)
        if !gone.isEmpty {
            state.topics.removeAll { gone.contains($0.text) }
            for t in gone { topicSeen[t] = nil; topicTurn[t] = nil }
        }
        if state.card?.turnID != tid, mayOpenLate(tid), let st = statements[tid] {
            openCard(turnID: tid, question: st.text, addressee: st.addressee, now: now)
        } else if state.card?.turnID == tid {
            refreshCard(now: now)
        }
    }

    private mutating func applyChip(_ o: [String: JSONValue], now: TimeInterval) {
        guard let tid = o[string: "turn_id"], let text = o[string: "text"], !text.isEmpty else { return }
        let kind = o[string: "kind"] ?? ""
        // A turn with a bank hit has its answer: a topic chip that was already on its way is dropped. A hit the brain rejected
        // (`bank_verdict agree:false`) is no answer, so its turn keeps its topic chips.
        if kind == "topic", let bid = turns[tid]?.bankHit, turns[tid]?.rejectedBankIDs.contains(bid) != true { return }
        let chip = OverlayChip(text: text, source: OverlayChip.sourceLabel(kind: kind, ref: o[string: "source_ref"] ?? ""), kind: kind)
        if kind == "topic", state.card == nil || state.card?.turnID != tid {
            // A topic can come up with no question card open: it goes to the slim row under the capsule.
            topicSeen[text] = now
            topicTurn[text] = tid
            if !state.topics.contains(where: { $0.text == text }) { state.topics.append(chip) }
            return
        }
        var info = turns[tid, default: TurnInfo()]
        if !info.chips.contains(where: { $0.text == chip.text }) { info.chips.append(chip) }
        turns[tid] = info
        if state.card?.turnID == tid { refreshCard(now: now) }
    }

    static let maxLag = VerseRunner.maxLag

    private mutating func applyBrain(_ o: [String: JSONValue], now: TimeInterval) {
        readReadiness(o)
        switch o.type {
        case "bank_hit":
            // The brain's paraphrase matcher (F3): shown exactly like Swift's n-gram hit.
            guard let tid = o[string: "turn_id"], let bid = o[string: "bank_id"] else { return }
            turns[tid, default: TurnInfo()].bankHit = bid
            bankHitLanded(turnID: tid, now: now)
        case "delta":
            guard let id = o[string: "id"], let tid = o[string: "turn_id"], let tier = o[string: "tier"] else { return }
            // A statement acknowledgement ("Sure, go ahead.") is no answer: it never opens a card or changes the one on screen.
            if o[bool: "ack"] == true { return }
            // A C line belongs to a follow card: it is kept by that card's id, apart from the original card's lines.
            let key = tier == "C" ? Self.followKey(o[string: "card_id"] ?? id) : id
            var l = lines[key] ?? Lines(tier: tier, turnID: tid, callID: id)
            l.current += o[string: "text"] ?? ""
            if o[bool: "line_done"] == true {
                let s = l.current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { l.done.append(s) }
                l.current = ""
            }
            lines[key] = l
            // The first delta of a card-now turn opens its card, for what the other side said last. A card the user closed
            // stays closed: later deltas of that turn find the turn known.
            let opensNowCard = Self.isNowTurn(tid) && turns[tid] == nil && state.card?.turnID != tid
            var info = turns[tid, default: TurnInfo()]
            if tier == "F", info.fID == nil { info.fID = id }
            if tier == "D", info.dID == nil { info.dID = id }
            turns[tid] = info
            if opensNowCard {
                if let q = regenQuestions[tid] {
                    // A regenerated card asks the question of the card it answers again. It answers an earlier card while the call
                    // goes on, so it is not the newest remote turn (a waiting statement or a late bank hit of that one still opens
                    // its card), and the card it takes the island from keeps streaming off screen into the history.
                    if let shown = state.card, shown.turnID != tid { backgroundCards[shown.turnID] = shown }
                    openCard(turnID: tid, question: q, addressee: "me", now: now, keepNudge: true)
                } else {
                    // A plain card-now card answers what was said last: it is the newest turn. For the nudge it is the turn it
                    // answers (the newest remote one), not its own `now-<n>` id.
                    let answered = lastRemoteTurnID
                    lastRemoteTurnID = tid
                    newestRemoteTurnID = tid
                    openCard(turnID: tid, question: lastHeard, addressee: "me", now: now, nudgeTurn: answered)
                }
            }
            openReclassifiedStatement(turnID: tid, tier: tier, lines: l, now: now)
            if state.card?.turnID == tid { refreshCard(now: now) }
        case "select":
            guard let tid = o[string: "turn_id"], let id = o[string: "id"] else { return }
            turns[tid, default: TurnInfo()].selectedS = id
            if state.card?.turnID == tid { refreshCard(now: now) }
        case "opener_status":
            guard let tid = o[string: "turn_id"] else { return }
            turns[tid, default: TurnInfo()].openerOK = o[bool: "ok"]
            if state.card?.turnID == tid { refreshCard(now: now) }
        case "bank_verdict":
            guard let tid = o[string: "turn_id"], o[bool: "agree"] == false else { return }
            var info = turns[tid, default: TurnInfo()]
            if let bid = o[string: "bank_id"] ?? info.bankHit { info.rejectedBankIDs.insert(bid) }
            turns[tid] = info
            if state.card?.turnID == tid { refreshCard(now: now) }
        case "follow":
            // The owner left the card: a new card version (the C deltas of `card_id`) replaces the visible text. Only the open
            // card's turn counts; a late message for an earlier question changes nothing.
            guard let tid = o[string: "turn_id"], let cid = o[string: "card_id"], !cid.isEmpty, state.card?.turnID == tid else { return }
            var info = turns[tid, default: TurnInfo()]
            info.followCardID = cid
            info.followIDs.insert(cid)
            turns[tid] = info
            refreshCard(now: now)
        case "covered":
            guard let tid = o[string: "turn_id"], let cid = o[string: "card_id"], let p = o[double: "point"], p >= 0, p < 1000,
                  state.card?.turnID == tid else { return }
            turns[tid, default: TurnInfo()].covered[cid, default: []].insert(Int(p))
            refreshCard(now: now)
        case "status":
            applyStatus(o[string: "state"] ?? "", message: o[string: "message"] ?? "", reason: o[string: "reason"],
                        aboutCall: o[string: "turn_id"]?.isEmpty == false)
            sayProxy(o[string: "route_reason"], now: now)
        case "metric":
            // AUTO language (brain runtime/lang.py): the call's dominant language and the language each turn's answer is in.
            switch o[string: "stage"] {
            case "lang_dominant"?:
                if let l = o[string: "lang"], Self.answerLanguages.contains(l) { state.dominantLang = l }
                if let l = o[string: "majority"], Self.answerLanguages.contains(l) { state.majorityLang = l }
            case "lang_majority"?:
                if let l = o[string: "lang"], Self.answerLanguages.contains(l) { state.majorityLang = l }
            case "lang_auto"?:
                if o[bool: "on"] == false {
                    state.dominantLang = nil
                    state.majorityLang = nil
                }
            case "regenerate"?:
                // Sent before the new turn's first delta: that delta opens the card with this question.
                if let tid = o[string: "turn_id"], !tid.isEmpty, let q = o[string: "question"], !q.isEmpty { regenQuestions[tid] = q }
            case "regenerate_done"?, "regenerate_empty"?:
                state.regenerating = false
            case "regenerate_busy"?:
                // The brain still streams the previous one: wait for its `regenerate_done`.
                if state.regenerating { regenSince = now }
            case "answer_lang"?:
                guard let tid = o[string: "turn_id"], !tid.isEmpty, let l = o[string: "lang"], Self.answerLanguages.contains(l) else { return }
                // Kept apart from `turns`: a card-now turn opens its card on its first delta only while `turns` does not know it.
                answerLangs[tid] = l
                if state.card?.turnID == tid { refreshCard(now: now) }
            case let stage? where stage == "done" || stage == "dropped_rate_bucket" || stage == "dropped_tail":
                // `apply` then calls `promoteContinuation` for the same turn
                continuationMetric(o, stage: stage)
            default:
                break
            }
        case "notice":
            // `me_missing`: the profile files named in `start` do not exist. A status that never covers a card (openCard
            // takes it down). The other notice (`me_conflicts`) is for the Me page, not the island.
            if o[string: "kind"] == "me_missing", state.status == nil { state.status = .meMissing }
        case "nudge":
            // A cue from the prep note: replaces the one on screen. An open card keeps its place (the nudge becomes its first,
            // amber point). No timer: it stays until a newer one, its `nudge_clear`, a tap, collapse, stop, reset, or a card for a
            // later turn (`openCard`).
            guard !nudgeBlocked, let n = OverlayNudge(event: o) else { return }
            state.nudge = n
        case "nudge_clear":
            // Only the nudge it names: a clear for an older one never takes down a newer one.
            guard let id = o[string: "id"], state.nudge?.id == id else { return }
            state.nudge = nil
        default:
            break   // unknown message types (and unknown fields) are ignored
        }
    }

    private mutating func sayProxy(_ reason: String?, now: TimeInterval) {
        guard !proxySaid, let note: KeyNote = reason == "proxy_auth" ? .proxySignedOut : reason == "proxy_failed" ? .proxyFailed : nil else { return }
        proxySaid = true
        keyFlashed(note, now: now)
    }

    // MARK: the short-answer route

    /// The brain says which route is in force. Another one than until now: the card on screen goes (it is in the history), and nothing the
    /// other route left behind counts any more.
    private mutating func setAnswerRoute(_ route: AnswerRoute) {
        guard route != state.answerRoute else { return }
        state.answerRoute = route
        state.card = nil
        pendingContinuation = nil
        backgroundCards = [:]
        live.leave()
        clearAnswerErrors()
        state.regenerating = false
        state.addresseeTag = nil
        state.tagDimmed = false
        if state.activity == .thinking { state.activity = .listening }
        clearKeyNotes()
    }

    /// He asked for the other kind of answers in the call.
    private mutating func answerRouteChanged(to route: AnswerRoute, now: TimeInterval) {
        setAnswerRoute(route)
        keyFlashed(route == .single ? .shortCard : .classicAnswers, now: now)
    }

    private mutating func applyBrainSingle(_ o: [String: JSONValue], now: TimeInterval) {
        switch o.type {
        case "card":
            if let m = CardMessage(o) { applyCard(m, now: now) }
        case "delta", "select", "opener_status", "bank_verdict", "bank_hit", "follow", "covered":
            break       // of the other route, on their way when it changed
        default:
            applyBrain(o, now: now)
            settleKey(o, now: now)
        }
    }

    private mutating func applyCard(_ m: CardMessage, now: TimeInterval) {
        let again = live.hasEnded(m.id)       // sent again with a point he has said: it answers no press that came after it
        let effect = live.apply(m, now: now)
        if m.say != nil {
            answersProven()
            clearPerCallStatus()
        }
        // The answer to a press is a card of its own, but any answer he can read ends the waiting.
        if effect == .answered || (m.origin != .auto && m.say != nil && !again) { clearKeyNotes() }
        switch effect {
        case .none, .answered: break
        case .nothingInNotes:
            clearKeyNotes()
            keyFlashed(.notInNotes, now: now)
        case .hint(let ask):
            if keyWait == nil { keyFlashed(.hint(ask), now: now) }
        case .nothingHeard:
            clearKeyNotes()
            keyFlashed(.nothingHeard, now: now)
        case .failed:
            if m.origin == .auto, keyWait != nil { break }        // the press is still being answered
            clearKeyNotes()
            if !answersStopped { keyFlashed(.noAnswer, now: now) }
        }
        if m.origin == .regenerate, !again, ![.waiting, .partial].contains(m.state) { state.regenerating = false }
        showLive(now: now)
    }

    /// A finished turn of the call: the words a card answers, and what an old card folds by.
    private mutating func hearSingle(_ tid: String, _ o: [String: JSONValue], now: TimeInterval) {
        let text = o[string: "text"] ?? ""
        guard Self.isOtherSide(o[string: "speaker"]) else {
            live.turn(tid, text: text, own: true, now: now)
            return
        }
        live.turn(tid, text: text, own: false, now: now)
        // Kept for a switch to the classic answers, which may still answer this turn.
        let who = o[string: "addressee"] ?? "unknown"
        newestRemoteTurnID = tid
        if who != "other" {
            statements[tid] = (text, who)
            if o[string: "kind"] != "fragment" { lastRemoteTurnID = tid }
        } else if state.card == nil, !live.answerComing {
            state.addresseeTag = otherName(in: text).map { L10n.tr("for \($0)") } ?? L10n.tr("for someone else")
            state.tagDimmed = true
        }
    }

    /// The island shows what the short cards say now.
    private mutating func showLive(now: TimeInterval) {
        let before = state.card
        state.card = live.onScreen(lang: answerLangs)
        if let card = state.card {
            if card.cardID != before?.cardID, !state.regenerating, let n = state.nudge, n.isOutdated(byCardFor: card.turnID) { state.nudge = nil }
            if state.status == .meMissing { state.status = nil }
            state.startOpen = false
            startOpenedByPointer = false
            state.topics = []
        }
        if state.card != nil || live.header != nil {
            state.addresseeTag = L10n.tr("for you")
            state.tagDimmed = false
        } else if before != nil {
            state.addresseeTag = nil
        }
        if live.header != nil { state.activity = .thinking } else if state.activity == .thinking { state.activity = .listening }
    }

    /// The brain ended or restarts: no header gets its answer any more.
    private mutating func brainEnded(now: TimeInterval) {
        guard state.answerRoute == .single else { return }
        live.brainEnded()
        state.regenerating = false
        showLive(now: now)
    }

    /// The card that folded away is back. False: there is none.
    mutating func reopenFolded(now: TimeInterval) -> Bool {
        guard state.answerRoute == .single, live.reopen(now: now) else { return false }
        if keyFlash?.note == .folded { keyFlash = nil }
        showKeyNote()
        showLive(now: now)
        return true
    }

    /// The id of the card that folded away and can come back.
    var foldedCardID: String? { live.folded?.id }

    /// Short cards that changed while they were not on the island, for the history.
    mutating func takeOffScreenCards() -> [OverlayCard] { live.takeOffScreen(lang: answerLangs) }

    private static func followKey(_ cardID: String) -> String { "C|" + cardID }

    /// The languages an answer can be in.
    static let answerLanguages: Set<String> = ["en", "it", "tr"]

    // MARK: card assembly

    /// One display line: SAY or a point. Streaming lines that are still only "SAY" / "-" show nothing yet.
    private enum Line { case say(String), point(String) }

    private static func parse(_ raw: String) -> Line? {
        let s = raw.trimmingCharacters(in: .whitespaces)
        if ModelLine.isSentinel(s) { return nil }      // "NONE", "SAY: NONE", "- none": never on a card
        if s.hasPrefix("SAY:") {
            let body = s.dropFirst(4).trimmingCharacters(in: .whitespaces)
            return body.isEmpty ? nil : .say(body)
        }
        if "SAY:".hasPrefix(s) { return nil }
        if s.hasPrefix("-") || s.hasPrefix("•") {
            let body = s.dropFirst().trimmingCharacters(in: .whitespaces)
            return body.isEmpty ? nil : .point(body)
        }
        return s.isEmpty ? nil : .point(s)
    }

    /// A displayed point and its number for `covered`. The brain numbers the lines that start with `- ` (dash and space), 0-based,
    /// in arrival order on one card; a second SAY line, a line with no dash or a `•` line may still be shown (the display is
    /// tolerant) but has no number, so a `covered` index can never land on it.
    private struct Item { var text: String; var point: Int? }

    private static func isNumbered(_ raw: String) -> Bool { raw.trimmingCharacters(in: .whitespaces).hasPrefix("- ") }

    /// SAY line and displayed points of one streamed call: the first SAY line, then every other line, each point with the
    /// brain's number when it has one.
    private static func parseLines(_ l: Lines?) -> (say: String?, items: [Item]) {
        var say: String?, items: [Item] = [], n = 0
        for raw in l?.all ?? [] {
            switch parse(raw) {
            case .say(let s)?:
                if say == nil { say = s } else { items.append(Item(text: s, point: nil)) }
            case .point(let p)?:
                if isNumbered(raw) { items.append(Item(text: p, point: n)); n += 1 } else { items.append(Item(text: p, point: nil)) }
            case nil: break
            }
        }
        return (say, items)
    }

    /// A card off screen (`backgroundCards`) is rebuilt like the one on screen when its turn changes.
    private mutating func refreshBackground(_ tid: String?) {
        guard let tid, state.card?.turnID != tid, let card = backgroundCards[tid], let built = assemble(card) else { return }
        backgroundCards[tid] = built
    }

    /// Rebuilds the card from what is known about its turn. Text is replaced in place (never animated).
    private mutating func refreshCard(now: TimeInterval) {
        guard let before = state.card, let card = assemble(before) else { return }
        if card != before {
            touch(now)
            if card.say != nil || !card.bullets.isEmpty, state.activity == .thinking { state.activity = .listening }
            if card.say != nil || !card.bullets.isEmpty || !card.deepPoints.isEmpty { clearPerCallStatus() }
        }
        state.card = card
    }

    /// `card` rebuilt from what is known about its turn; nil when nothing is known of it yet.
    private mutating func assemble(_ shown: OverlayCard) -> OverlayCard? {
        var card = shown
        guard let info = turns[card.turnID] else { return nil }

        // Fast tier: the selected S; F only when no S was selected.
        var say: String?, sayTier: String?, bullets: [Item] = []
        var cardID: String?
        let fastID = info.selectedS ?? info.fID
        if let fid = fastID, let l = lines[fid] {
            cardID = fid
            let parsed = Self.parseLines(l)
            say = parsed.say
            if say != nil { sayTier = l.tier }
            bullets = parsed.items
        }
        // P: the bank opener until the fast tier has a SAY line of its own (and only while the brain has not rejected it).
        if say == nil, let bid = info.bankHit, !info.rejectedBankIDs.contains(bid), let p = bank[bid] {
            say = p.opener
            sayTier = "P"
            cardID = nil            // the opener on screen is the bank's: a mark names it by its turn (`P-<turn>`)
            if bullets.isEmpty { bullets = p.points.enumerated().map { Item(text: $1, point: $0) } }
        }
        // D: points under the divider; on OPENER_WRONG its first line replaces the SAY line.
        var deep: [String] = []
        var corrected = false
        if let did = info.dID, let l = lines[did] {
            var points: [String] = []
            for raw in l.all {
                switch Self.parse(raw) {
                case .say(let s)?: points.append(s)
                case .point(let p)?: points.append(p)
                case nil: break
                }
            }
            if info.openerOK == false, let first = points.first {
                say = first
                sayTier = "D"
                corrected = true
                points.removeFirst()
                cardID = did        // the SAY line on screen is D's, not the opener it replaced
            }
            deep = points
            if cardID == nil, sayTier != "P" { cardID = did }
        }
        // Follow my answer: once the newest follow card has a SAY line, its text replaces the question's answer (SAY and
        // points; the D points of the answer he follows stay under the divider). Until then the card keeps what it shows.
        var fi = info
        var following = false
        var coveredNow: Set<Int>
        if let cid = fi.followCardID, Self.parseLines(lines[Self.followKey(cid)]).say != nil { fi.shownFollowID = cid }
        if let shown = fi.shownFollowID {
            let c = Self.parseLines(lines[Self.followKey(shown)])
            if let csay = c.say {
                say = csay
                sayTier = "C"
                cardID = lines[Self.followKey(shown)]?.callID ?? cardID
                bullets = c.items
                corrected = false
                following = true
            }
        }
        if following, let shown = fi.shownFollowID {
            coveredNow = fi.covered[shown] ?? []
        } else {
            // The original card: whatever was reported for a card that is not a follow card.
            coveredNow = fi.covered.filter { !fi.followIDs.contains($0.key) }.reduce(into: Set<Int>()) { $0.formUnion($1.value) }
        }
        turns[card.turnID] = fi
        card.say = say
        card.sayTier = sayTier
        card.sayCorrected = corrected
        let shownItems = Array(bullets.prefix(config.maxBullets))
        card.bullets = shownItems.map(\.text)
        card.chips = info.chips
        card.deepPoints = Array(deep.prefix(config.maxDeepPoints))
        card.following = following
        card.followCardID = following ? fi.shownFollowID : nil
        card.answerLang = answerLangs[card.turnID]
        card.cardID = cardID
        // `covered` counts the brain's numbered points; the card strikes the displayed line that has that number.
        card.struck = Set(shownItems.enumerated().compactMap { i, item in item.point.flatMap { coveredNow.contains($0) ? i : nil } })
        return card
    }
}

// MARK: practice interview (S4)

/// What the overlay shows during a practice interview. Pure value; `OverlayReducer.simApply` changes it.
public struct SimOverlay: Equatable, Sendable {
    /// `sim_progress` (1-based); 0 before the first question.
    public var qIndex = 0
    public var qTotal = 0
    /// When the interview started, for the elapsed timer.
    public var startedAt: Date
    /// The interviewer voice (`VoiceKind` raw value): `text` shows every line as a card.
    public var voice: String
    /// The interviewer's current line (sentences joined as they arrive) and its id from the brain.
    public var lineID: String?
    public var line = ""
    /// The one-line caption in voice modes (toggle).
    public var showCaption: Bool
    /// A line is playing.
    public var speaking = false
    /// The mic is open for an answer.
    public var listening = false
    /// The answer as heard so far.
    public var answer = ""
    /// The latest coach note (coach mode), citations stripped; cleared at the next question.
    public var coach: [String] = []
    /// A cloud voice failed at least once and the Apple voice spoke instead (shown as a chip).
    public var voiceFellBack = false
    /// The interview is over and the report is being written.
    public var closing = false

    public init(startedAt: Date, voice: String, showCaption: Bool) {
        self.startedAt = startedAt
        self.voice = voice
        self.showCaption = showCaption
    }

    public var capsuleTag: String { qTotal > 0 ? L10n.tr("practice · Q\(qIndex)/\(qTotal)") : L10n.tr("practice") }

    public var textMode: Bool { voice == "text" }

    /// The interviewer's line is on screen: always in text mode, as a caption when the toggle is on.
    public var showsLine: Bool { !line.isEmpty && (textMode || showCaption) }

    /// The "AI-generated voice" note: whenever a cloud voice (ElevenLabs, OpenAI) is speaking.
    public var showsAIDisclosure: Bool { speaking && (voice == "elevenlabs" || voice == "openai") }

    /// `12:05` since the start.
    public static func elapsed(from start: Date, now: Date = Date()) -> String {
        let s = max(0, Int(now.timeIntervalSince(start)))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

extension OverlayReducer {
    /// A practice interview starts: the capsule shows `practice`, the panel the sim controls.
    public mutating func simStarting(voice: String, showCaption: Bool, now: Date = Date()) {
        reset(lang: "en")
        state.running = true
        state.activity = .warming
        state.sim = SimOverlay(startedAt: now, voice: voice, showCaption: showCaption)
    }

    /// A practice interview's status carries no `reason` (`SimEvent.status`): the two the owner can fix are read from the text.
    private static func simReason(_ message: String) -> String? {
        if message.hasPrefix("No API key") { return "no_api_key" }
        return message.hasPrefix("API key rejected") ? "invalid_api_key" : nil
    }

    public mutating func simToggleCaption() {
        state.sim?.showCaption.toggle()
    }

    public mutating func simApply(_ e: SimEvent) {
        if case .ended(let code) = e {
            state.sim = nil
            state.practiceEnded = true
            state.running = false
            state.activity = .idle
            state.card = nil
            state.nudge = nil
            state.addresseeTag = nil
            if code != 0, state.status == nil { state.status = .error(L10n.tr("The practice interview ended with an error.")) }
            return
        }
        guard var sim = state.sim else { return }
        switch e {
        case .status(let st, let m):
            if st == "voice_error" { sim.voiceFellBack = true } else { applyStatus(st, message: m, reason: Self.simReason(m)) }
        case .progress(let i, let n):
            sim.qIndex = i
            sim.qTotal = n
            sim.coach = []
            if state.activity == .warming { state.activity = .thinking }
        case .say(let id, let text, _):
            if sim.lineID != id {
                sim.lineID = id
                sim.line = text
            } else {
                sim.line = [sim.line, text].filter { !$0.isEmpty }.joined(separator: " ")
            }
            sim.listening = false
            if state.activity == .warming { state.activity = .thinking }
        case .speaking(let id):
            sim.speaking = id != nil
        case .spoken:
            break
        case .listening:
            sim.listening = true
            sim.answer = ""
            state.activity = .listening
        case .answerText(let t):
            sim.answer = t
        case .answerSent:
            sim.listening = false
            state.activity = .thinking
        case .coach(_, let lines):
            sim.coach = lines
        case .voiceFallback:
            sim.voiceFellBack = true
        case .report:
            sim.closing = true
        case .ended:
            break
        }
        state.sim = sim
    }
}
