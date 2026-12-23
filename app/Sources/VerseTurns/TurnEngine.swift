import Foundation
import VerseAudio
import VerseSpeech

/// Thresholds and names the turn logic needs. Every number is a config value (plan P1-4).
public struct TurnConfig: Sendable, Codable {
    /// The owner's name and spellings the recognizer is known to produce for it (a short name often comes back as one syllable).
    public var ownerName: String
    public var ownerAliases: [String]
    /// Other participants; a question that names one of them is not for the owner.
    public var otherNames: [String]
    /// Quiet time after a complete-clause question before the turn is declared over.
    public var cueEndpointMs: Int
    /// Quiet time for everything else.
    public var plainEndpointMs: Int
    /// Quiet time (no result of the microphone recognizer at all) before a me turn is closed. Longer than the remote
    /// endpoint on purpose: the recognizer delivers volatile text in bursts up to ~1.1 s apart while the speaker goes on,
    /// and a me turn that closed between two bursts made the next burst look like the owner starting to talk again.
    public var meEndpointMs: Int
    public var matchThreshold: Double
    public var matchMargin: Double
    /// "en" | "it" | "tr".
    public var lang: String
    /// A gap this long between the previous words of a turn and new, non-overlapping audio starts a new turn.
    public var newTurnSilenceMs: Int
    /// A question that starts within this many seconds after the owner stopped talking is for the owner.
    public var meFollowSeconds: Double
    /// Consecutive transcript events that must agree on the same bank entry before `bank_hit` is sent, when the word check
    /// is off (`matchCoverage` 0). With it on, one event whose words confirm the entry is enough.
    public var matchConsecutive: Int
    /// A lexical bank hit also needs the turn's words to stand for the entry: `BankMatcher.coverage` at least this
    /// (0 turns the check off and leaves the n-gram score alone, as before 2026-11-12).
    public var matchCoverage: Double = 0.6
    /// Correct near-miss spellings of the session's own names in recognizer text (`TermCorrector`). Off: the text as heard.
    public var correctTerms = true
    /// Remote audio counts as speech above this loudness (RMS dBFS over 100 ms) or `floor + speechAboveFloorDb`,
    /// whichever is higher but never above `speechCeilingDbfs`. Only used once `noteRemoteLevel` has been called.
    public var speechFloorDbfs: Double
    public var speechAboveFloorDb: Double
    public var speechCeilingDbfs: Double
    /// With audio levels: the longest the endpoint waits (after the last text change) for the audio to go quiet or the
    /// recognizer to catch up with it. Without levels the endpoint is purely text based and this is not used. It only
    /// matters for audio that never goes quiet (music under the voice), so it must stay longer than the longest gap
    /// between two recognizer results inside one sentence: Nemotron delivered results 1.13 s apart in a recorded run
    /// (a 1.0 s cap split that sentence).
    public var audioWaitCapMs: Int
    /// With audio levels: a turn is never closed sooner than this after its last text change, so the rest of a burst of
    /// recognizer results (several events in the same millisecond) still lands in it.
    public var burstSettleMs: Int
    /// With audio levels: the recognizer has caught up with the audio once it delivered any result (also one without
    /// new words, e.g. a final) at least this long after the remote audio went quiet. Its chunks are decoded whole, so
    /// a result that comes after the quiet began has seen the end of the speech (38 recorded Nemotron utterances: the
    /// words of a result 0.1 s after the quiet never changed afterwards; at 0.0 s two of them did).
    public var recognizerSettleMs: Int
    /// With audio levels, when no such result arrives: close this long after the audio went quiet anyway (the 560 ms
    /// chunk of the recognizer plus its compute time), instead of waiting out `audioWaitCapMs`.
    public var recognizerCatchUpMs: Int
    /// A remote turn with fewer words than this, or one cut off in the middle of a clause (it ends on a conjunction,
    /// article, preposition or subject pronoun), is only closed after `fragmentHoldMs` of silence.
    public var minTurnWords: Int
    public var fragmentHoldMs: Int
    /// Topic trigger (plan F4): remote speech without a question cue that comes close to a bank entry or a fact/glossary
    /// topic becomes a `chip{kind:"topic"}`. Similarity is the bank's n-gram matcher over the last `topicWindowSeconds`
    /// of remote speech with its own, lower threshold and margin.
    public var topicThreshold: Double
    public var topicMargin: Double
    public var topicWindowSeconds: Double
    /// At most one topic chip per this many seconds ...
    public var topicCooldownSeconds: Double
    /// ... and the same id (bank entry, fact or glossary term) at most once per this many seconds.
    public var topicSameIDSeconds: Double
    /// A bank question is shortened to this many characters for the chip label.
    public var topicLabelMax: Int
    public var topicEnabled: Bool
    /// Text guard against speaker bleed (`EchoGuard`): a me result whose words are mostly, in order, what the remote channel
    /// said within `echoWindowSeconds` of it is dropped. Off: `verse-run --no-echo-guard`.
    public var echoGuardEnabled: Bool
    public var echoWindowSeconds: Double
    public var echoSimilarity: Double
    /// A me result with fewer words is never judged an echo (one common word of the question proves nothing).
    public var echoMinWords: Int
    /// A me result that the text guard cannot (yet) call an echo but whose words are mostly what the remote channel said
    /// nearby (`EchoGuard.suspicion` >= `echoHoldSimilarity`: one word, or the microphone recognizer a few words ahead of the
    /// remote one) could be speaker bleed. It opens the me turn at once but may keep the open remote turn open for at most
    /// `meCloseHoldMs` (1200 ms: the recognizers deliver in bursts about a second apart, and the remote words that settle the
    /// question arrive with the next burst; 500 and 800 ms were measured too short): the remote turn closes when the me turn has `echoMinWords` words that are not echo-like, or when the
    /// window is over; a me turn discarded as echo never closes it. 0: close the remote turn at once. A result with fewer
    /// matching words (the owner's own words) closes the remote turn at once as before.
    public var meCloseHoldMs: Int
    public var echoHoldSimilarity: Double
    /// "Follow my answer": also emit a `partial` for the owner's speech (speaker `me`) whenever the open me turn's text
    /// changes, so the brain can see what he is saying while he says it. Off (the default): only the closed `me` turn
    /// goes to the brain, exactly as before. Emitting it changes no turn logic.
    ///
    /// The brain cannot take a partial back, and the echo guard may call a me turn bleed after the fact (the microphone
    /// recognizer is often ahead of the remote one), so a partial is only sent for a turn that has passed the echo check: at
    /// least `mePartialMinWords` words, not `echoHoldSimilarity`-suspicious, no remote turn open or held, and the remote
    /// channel quiet for `mePartialSettleMs` (its recognizer has caught up with the audio the microphone heard).
    public var emitMePartials: Bool
    public var mePartialMinWords: Int
    public var mePartialSettleMs: Int
    /// Room route (anytime calls, phase A): the microphone is the only channel and arrives as `remote`. Its turns and
    /// partials go to the brain with speaker `room`, the addressee is always `unknown` (nobody can be told from the room),
    /// and no turn is treated as following the owner's own speech.
    public var roomMode: Bool
    /// Room route: with `.questions` a turn is a question for the brain only when it carries a question cue and has at least
    /// `roomMinWords` words, so a room full of talk does not fill the island with cards (⌥⌘↩ answers anything). With `.off`
    /// no room turn is a question; the card-now hot key is the only way to a card.
    public var roomAuto: RoomAuto
    public var roomMinWords: Int
    /// Utterance assembly: a remote turn that starts less than this long after the previous remote turn's audio ended, with no
    /// owner turn of `continueBreakWords` or more non-backchannel words in between, carries `continues` (the brain joins it
    /// to that turn). 0 turns it off.
    public var continueWithinMs: Int = 1500
    public var continueBreakWords: Int = 3
    /// The remote audio counts as still active this long after its level was last above the speech threshold. While it is,
    /// a one-word owner result (her own voice in the microphone, or "yeah") does not close her turn. Needs audio levels.
    public var remoteActiveMs: Int = 300
    /// Do not cut a turn while they still talk: two rules, each off by default and without effect until it is switched on.
    /// Both need audio levels.
    ///
    /// The gap rule goes by the recognizer's token times, and a token ends up to half a second before its sound does, so a short
    /// breath can look like `newTurnSilenceMs`. On: new words start a turn of their own only when the audio really was quiet
    /// that long in between, or (noise that never goes quiet) the token gap reaches `gapWithoutQuietMs`.
    public var gapNeedsQuiet = false
    public var gapWithoutQuietMs: Int = 1500
    /// On: while the audio is still active when `audioWaitCapMs` runs out, the endpoint waits up to `speakingCapMs` after the
    /// last text change (the recognizer is behind, the sentence goes on).
    public var capWaitsForSpeech = false
    public var speakingCapMs: Int = 2500

    public init(ownerName: String = OwnerProfile.current.addresseeName, ownerAliases: [String] = [], otherNames: [String] = [],
                cueEndpointMs: Int = 300, plainEndpointMs: Int = 600, meEndpointMs: Int = 1200,
                matchThreshold: Double = 0.55, matchMargin: Double = 0.08,
                lang: String = "en", newTurnSilenceMs: Int = 600, meFollowSeconds: Double = 3.0, matchConsecutive: Int = 2,
                speechFloorDbfs: Double = -55, speechAboveFloorDb: Double = 10, speechCeilingDbfs: Double = -42,
                audioWaitCapMs: Int = 1500, burstSettleMs: Int = 80,
                recognizerSettleMs: Int = 100, recognizerCatchUpMs: Int = 800, minTurnWords: Int = 3, fragmentHoldMs: Int = 1200,
                topicThreshold: Double = 0.30, topicMargin: Double = 0.05, topicWindowSeconds: Double = 12,
                topicCooldownSeconds: Double = 12, topicSameIDSeconds: Double = 300, topicLabelMax: Int = 60,
                topicEnabled: Bool = true,
                echoGuardEnabled: Bool = true, echoWindowSeconds: Double = 1.5, echoSimilarity: Double = 0.6, echoMinWords: Int = 2, meCloseHoldMs: Int = 1200, echoHoldSimilarity: Double = 0.4,
                emitMePartials: Bool = false, mePartialMinWords: Int = 3, mePartialSettleMs: Int = 800,
                roomMode: Bool = false, roomAuto: RoomAuto = .questions, roomMinWords: Int = 6) {
        self.roomMode = roomMode
        self.roomAuto = roomAuto
        self.roomMinWords = roomMinWords
        self.emitMePartials = emitMePartials
        self.mePartialMinWords = mePartialMinWords
        self.mePartialSettleMs = mePartialSettleMs
        self.ownerName = ownerName
        self.ownerAliases = ownerAliases
        self.otherNames = otherNames
        self.cueEndpointMs = cueEndpointMs
        self.plainEndpointMs = plainEndpointMs
        self.meEndpointMs = meEndpointMs
        self.matchThreshold = matchThreshold
        self.matchMargin = matchMargin
        self.lang = lang
        self.newTurnSilenceMs = newTurnSilenceMs
        self.meFollowSeconds = meFollowSeconds
        self.matchConsecutive = matchConsecutive
        self.speechFloorDbfs = speechFloorDbfs
        self.speechAboveFloorDb = speechAboveFloorDb
        self.speechCeilingDbfs = speechCeilingDbfs
        self.audioWaitCapMs = audioWaitCapMs
        self.burstSettleMs = burstSettleMs
        self.recognizerSettleMs = recognizerSettleMs
        self.recognizerCatchUpMs = recognizerCatchUpMs
        self.minTurnWords = minTurnWords
        self.fragmentHoldMs = fragmentHoldMs
        self.topicThreshold = topicThreshold
        self.topicMargin = topicMargin
        self.topicWindowSeconds = topicWindowSeconds
        self.topicCooldownSeconds = topicCooldownSeconds
        self.topicSameIDSeconds = topicSameIDSeconds
        self.topicLabelMax = topicLabelMax
        self.topicEnabled = topicEnabled
        self.echoGuardEnabled = echoGuardEnabled
        self.echoWindowSeconds = echoWindowSeconds
        self.echoSimilarity = echoSimilarity
        self.echoMinWords = echoMinWords
        self.meCloseHoldMs = meCloseHoldMs
        self.echoHoldSimilarity = echoHoldSimilarity
    }
}

/// Why a turn closed (`closed_by` on a `turn` line).
public enum TurnCloseReason: String, Sendable, Equatable {
    /// Its own endpoint: the speaker went quiet.
    case quiet
    /// New remote audio after a long gap started a turn of its own.
    case gap
    /// The owner started talking.
    case me
    /// The owner started with a result that might have been speaker bleed; the remote turn was held open and closed when
    /// the owner's speech became credible or the hold window ran out.
    case meHold = "me_hold"
    /// End of stream (`flush`).
    case flush
}

/// Turns the two-channel transcript stream into the events the brain and the overlay need:
/// `partial` for every remote update, a predictive `turn` endpoint, the addressee, bank hits and fact chips.
///
/// Time is session time (`TranscriptEvent.emittedAt`). The engine never reads a clock: `ingest` moves it to the
/// event's time, and `advance(to:)` moves it forward when no event arrives (the endpoint is a timer, so the caller
/// has to poll it, e.g. every 10-20 ms).
public actor TurnEngine {
    /// An event with the session time it was due.
    public struct Timed: Sendable, Equatable {
        public var at: TimeInterval
        public var event: OutboundEvent
        /// The language of the text of a `partial` or `turn` ("en" | "it" | "tr"): the text's own when the language
        /// recognizer is confident (>= 0.8), else the engine's. Sent to the brain as `lang`, which answers in it.
        public var lang: String? = nil
        /// The words that set the question cue of a `partial` or `turn`, and whether the cue is unambiguous (nil: no cue).
        public var cue: CueMatch? = nil
        /// A remote `turn` that goes on with the previous remote turn (`continues` on the wire): it started soon after that
        /// turn's audio ended and the owner said nothing of substance in between. The `partial`s of that turn carry the same
        /// value (decided when the turn opens). nil for every other event.
        public var continues: String? = nil
        /// Why a `turn` closed (`closed_by` on the wire); nil for every other event.
        public var closedBy: TurnCloseReason? = nil
        /// Session time of the end of a `turn`'s last recognized word, for `lag_s`. The event's `t_audio_end` is the end of the
        /// sound where the audio level knows it, which looks current also when the words are half a minute old.
        public var wordsEnd: TimeInterval? = nil
        /// Session time at which a `turn`'s first recognized word began.
        public var wordsStart: TimeInterval? = nil
        /// A `turn` that closed (`quiet`) because the longest wait for the audio ran out (`audioWaitCapMs`). For the log only.
        public var byCap = false

        /// `closedBy` as the recognition log has it: also `cap`, which nobody else is told.
        var loggedReason: String? { byCap ? "cap" : closedBy?.rawValue }
    }

    /// The language of one turn's text (spec 2.5, per-turn `lang`). In AUTO the speech engine can lag behind the language that is
    /// being spoken by a few seconds; the cue lists, the addressee forms and the brain's answer follow the words, not the engine.
    func turnLang(_ text: String) -> String {
        LanguageID.turnLang(text, engineLang: config.lang)
    }

    private struct Segment {
        var start: Double, end: Double
        var text: String
        var isFinal: Bool
        /// Session time of the result that last set this segment (the topic trigger's window runs on it).
        var at: Double
        /// The text before a late `?` or the rest of its last word completed it (`amend`).
        var heard: String? = nil
    }

    private struct Turn {
        var id: String
        var segments: [Segment] = []
        var startedAt: Double
        var lastChange: Double
        /// Session time of the last recognizer result that went into this turn, also one that changed nothing.
        var lastResult: Double
        var text = ""
        var cue = false
        var audioEnd = 0.0
        var chipIDs: Set<String> = []
        var hitCandidate: String?
        var hitCount = 0
        var sentHitID: String?
        var sentHitScore = 0.0
        /// The brain's paraphrase matcher (F3) hit a bank entry in this turn (`noteBrainBankHit`).
        var brainHit = false
        /// The words of the previous turn that a cumulative recognizer result still repeats at its start.
        var stripPrefix: [String]?
        var stripBelow = 0.0
        var followsMe = false
        /// The remote turn this one goes on with (`Timed.continues`).
        var continues: String?
        /// The owner's turn right before this one, with no other remote turn in between.
        var answersMe: String?

        /// The text the end of the turn is judged by. A late completion is no new speech: it neither shortens nor lengthens the wait.
        var heardText: String { segments.contains { $0.heard != nil } ? TurnEngine.joined(segments.map { $0.heard ?? $0.text }) : text }
    }

    private struct Closed {
        var tokens: [String]
        var audioEnd: Double
        /// The turn as it was sent, for `amend`. nil: it was not sent.
        var id: String? = nil
        var segments: [Segment] = []
        /// The words in front of `tokens` that belong to an earlier turn.
        var stripped: [String] = []
    }

    private var config: TurnConfig
    private var matcher: MatchCache
    private var bank: Bank
    private var facts: FactIndex
    /// What the session knows by name, for short noun-phrase questions ("Notice period").
    private var terms: SessionTerms
    private var corrector: TermCorrector
    private var topic: TopicTrigger
    private var echo = EchoGuard()
    private var echoDrops: [EchoDrop] = []

    private var now: TimeInterval = 0
    private var remote: Turn?
    private var me: Turn?
    private var closedRemote: Closed?
    /// The same memory for the microphone channel: its recognizer also repeats a closed me turn's words at the start of
    /// later results.
    private var closedMe: Closed?
    private var remoteCount = 0
    private var meCount = 0
    private var lastMeEnd: TimeInterval?
    /// The last closed me turn: its id and whether it asked something.
    private var lastMe: (id: String, asked: Bool)?
    /// The me turn that already has a remote turn after it (`Turn.answersMe`): what she says next is not the answer to it.
    private var answeredMe: String?
    private var remoteSinceMe = 0
    /// Session time a me result that may be bleed started while a remote turn was open; the remote turn stays open until the
    /// me turn is credible, discarded, or `meCloseHoldMs` passed.
    private var remoteCloseHeldSince: TimeInterval?
    /// The open me turn is so far only a backchannel, or one word while the remote audio is active: it does not close the open
    /// remote turn until it grows into more.
    private var remoteCloseDeferred = false
    /// The last remote turn sent and its `t_audio_end`, for `continues`.
    private var lastRemoteSent: (id: String, audioEnd: Double)?
    /// The owner said `continueBreakWords` or more non-backchannel words since `lastRemoteSent` closed.
    private var ownerSpokeSinceRemote = false
    /// Follow my answer: the text of the open me turn as last sent to the brain in a `me` partial.
    private var mePartialSent = ""
    /// Session time of the last remote recognizer result.
    private var lastRemoteResult: TimeInterval = -.infinity
    // Remote audio activity (optional input, see noteRemoteLevel).
    private var levelsSeen = false
    private var lastActive: TimeInterval = -.infinity
    private var levelHistory: [(t: TimeInterval, db: Double)] = []
    /// The stretches of at least `newTurnSilenceMs` without speech in the remote audio, of the last 8 s (`gapNeedsQuiet`).
    private var quietStretches: [(start: TimeInterval, end: TimeInterval)] = []

    public init(config: TurnConfig, bank: Bank, facts: FactIndex) {
        self.init(config: config, bank: bank, facts: facts, names: (bank, facts))
    }

    private init(config: TurnConfig, bank: Bank, facts: FactIndex, names: (bank: Bank, facts: FactIndex)) {
        self.config = config
        self.bank = bank
        self.matcher = MatchCache(BankMatcher(bank: bank, lang: config.lang))
        self.facts = facts
        self.terms = SessionTerms(bank: names.bank, facts: names.facts)
        self.corrector = TermCorrector(bank: names.bank, facts: names.facts)
        self.topic = TopicTrigger(config: config, bank: bank, bankMatches: matcher, facts: facts)
    }

    init(config: TurnConfig, material m: CallMaterial) {
        self.init(config: config, bank: m.bank, facts: m.facts, names: m.names)
    }

    // MARK: public API

    /// The call became another kind of call: from now on it matches and shows `m`. The open turns and the numbering stay.
    func setMaterial(_ m: CallMaterial) {
        bank = m.bank
        facts = m.facts
        matcher = MatchCache(BankMatcher(bank: bank, lang: config.lang))
        topic = TopicTrigger(config: config, bank: bank, bankMatches: matcher, facts: facts)
        terms = SessionTerms(bank: m.names.bank, facts: m.names.facts)
        corrector = TermCorrector(bank: m.names.bank, facts: m.names.facts)
    }

    /// The brain found a prepared question in this turn with its paraphrase matcher (`bank_hit` with `via:"embed"`; the
    /// engine only knows its own n-gram hits). The turn already has a card, so it gets no more topic chips and its text
    /// does not stay in the topic window.
    public func noteBrainBankHit(turnID: String) {
        if var t = remote, t.id == turnID {
            t.brainHit = true
            remote = t
        } else {
            topic.forget(turn: turnID)
        }
    }

    /// A mid-call route or language switch (the listen pipeline was swapped in place, the call goes on): the settings that
    /// depend on them change, everything the engine knows stays. Turn numbers go on (`r7` is followed by `r8`, never by a second
    /// `r1`), the topic and echo memory of the call stay, and so does time, because the caller keeps feeding session time that
    /// continues across the swap.
    ///
    /// Call `flush(at:)` first: it closes the turns that are open, so no partial of the old pipeline is left to be continued
    /// by the new one. What this drops is only what could mistake the new recognizer's first words for a continuation of the
    /// old one: the memory of the last closed turn of each channel (`closedRemote`, `closedMe`, which strip repeated words) and an unsent follow
    /// partial. Nil leaves a setting as it is.
    public func reconfigure(lang: String? = nil, roomMode: Bool? = nil, roomAuto: RoomAuto? = nil, emitMePartials: Bool? = nil) {
        let langChanged = lang.map { $0 != config.lang } ?? false
        if let lang { config.lang = lang }
        if let roomMode { config.roomMode = roomMode }
        if let roomAuto { config.roomAuto = roomAuto }
        if let emitMePartials { config.emitMePartials = emitMePartials }
        if langChanged {
            // The bank's n-gram matcher is per language; the topic trigger's windows are in the old language's words.
            matcher = MatchCache(BankMatcher(bank: bank, lang: config.lang))
            topic = TopicTrigger(config: config, bank: bank, bankMatches: matcher, facts: facts)
        }
        closedRemote = nil
        closedMe = nil
        lastRemoteSent = nil
        mePartialSent = ""
    }

    /// The settings the engine runs with now (for tests and logs).
    public var currentConfig: TurnConfig { config }

    /// What the text guard discarded since the last call (for the runner's metric lines).
    public func takeEchoDrops() -> [EchoDrop] {
        defer { echoDrops = [] }
        return echoDrops
    }

    /// Plan signature: the events caused by `e`, in order.
    public func ingest(_ e: TranscriptEvent) -> [OutboundEvent] {
        ingestTimed(e).map(\.event)
    }

    public func ingestTimed(_ e: TranscriptEvent) -> [Timed] {
        var out = advance(to: e.emittedAt)
        let heard = e.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !heard.isEmpty else { return out }
        if let added = e.added { return out + amend(e, added: added) }
        // The session's own names, spelled as the session spells them ("l'anterna" -> "Lantern"): cues, bank hits, chips and
        // the brain all see the corrected text.
        let text = config.correctTerms ? corrector.correct(heard, lang: config.lang) : heard
        switch e.channel {
        case .remote:
            echo.noteRemote(text: text, start: e.audioStart, end: e.audioEnd, now: now, lang: config.lang)
            lastRemoteResult = now
            out += ingestRemote(e, text: text)
            discardEchoedMeTurn()
        case .me: out += ingestMe(e, text: text)
        }
        // An event can be the one the endpoint was waiting for (the recognizer caught up with the audio).
        return out + advance(to: now)
    }

    /// Feeds the loudness of the remote channel (RMS dBFS over the last ~100 ms; nil for exact silence) and moves
    /// time forward. Call it every 10-20 ms. Once it has been called, the endpoint follows the audio instead of only
    /// the text: the recognizer delivers its volatile text in bursts about a second apart, so "the text did not change
    /// for 300 ms" is true between two bursts while the speaker is still talking.
    public func noteRemoteLevel(_ rmsDbfs: Double?, at t: TimeInterval) -> [Timed] {
        levelsSeen = true
        now = max(now, t)
        if let db = rmsDbfs {
            if levelHistory.last.map({ t - $0.t >= 0.05 }) ?? true { levelHistory.append((t, db)) }
            levelHistory.removeAll { t - $0.t > 8 }
        }
        let floor = levelHistory.map(\.db).min() ?? -.infinity
        let threshold = min(max(floor + config.speechAboveFloorDb, config.speechFloorDbfs), config.speechCeilingDbfs)
        if let db = rmsDbfs, db > threshold {
            // Half the level window is the uncertainty of `lastActive`, as in `closeRemote`.
            if t - lastActive >= quietNeeded - 0.05 {
                quietStretches.append((lastActive - 0.05, t))
                quietStretches.removeAll { t - $0.end > 8 }
            }
            lastActive = max(lastActive, t)
        }
        return advance(to: t)
    }

    /// Moves time forward and returns the endpoints that came due, each stamped with its due time.
    public func advance(to t: TimeInterval) -> [Timed] {
        now = max(now, t)
        var out: [Timed] = []
        if let held = remoteCloseHeldSince, remote != nil, held + Double(config.meCloseHoldMs) / 1000 <= now {
            // The me result never became credible speech within the window, yet it is still there: the owner is talking.
            out += closeRemote(at: held + Double(config.meCloseHoldMs) / 1000, reason: .meHold)
        }
        if let r = remote, case let end = endpoint(r, remote: true), end.at <= now {
            out += closeRemote(at: max(end.at, r.lastChange), reason: .quiet, byCap: end.cap)
        }
        if let m = me, deadline(m, remote: false) <= now {
            out += closeMe(at: max(deadline(m, remote: false), m.lastChange), reason: .quiet)
        }
        out += releaseMePartial()
        return out.sorted { $0.at < $1.at }
    }

    /// The session time of the next endpoint, nil when no turn is open.
    public var nextDeadline: TimeInterval? {
        let held = remoteCloseHeldSince.flatMap { h in remote == nil ? nil : h + Double(config.meCloseHoldMs) / 1000 }
        // A me partial waiting for the remote channel to settle is also a reason to wake up.
        let settle = (config.emitMePartials && me != nil && lastRemoteResult.isFinite)
            ? lastRemoteResult + Double(config.mePartialSettleMs) / 1000 : nil
        return [remote.map { deadline($0, remote: true) }, me.map { deadline($0, remote: false) }, held,
                settle.flatMap { $0 > now ? $0 : nil }].compactMap { $0 }.min()
    }

    /// Follow my answer: the `me` partial of the open me turn, when its text moved on since the last one and the turn is
    /// credibly the owner's own speech (see `TurnConfig.emitMePartials`). Checked on every event and every tick, so a partial
    /// held back for the remote channel to settle goes out as soon as it may.
    private func releaseMePartial() -> [Timed] {
        guard config.emitMePartials, let m = me, let first = m.segments.first, m.text != mePartialSent else { return [] }
        guard Text.tokens(m.text, lang: config.lang).count >= config.mePartialMinWords else { return [] }
        guard remote == nil, remoteCloseHeldSince == nil,
              now - lastRemoteResult >= Double(config.mePartialSettleMs) / 1000 else { return [] }
        if config.echoGuardEnabled,
           echo.suspicion(text: m.text, start: first.start, end: m.audioEnd, windowSeconds: config.echoWindowSeconds, lang: config.lang) >= config.echoHoldSimilarity {
            return []
        }
        mePartialSent = m.text
        return [Timed(at: now, event: .partial(turnID: m.id, speaker: .me, text: m.text, cue: false, tAudioEnd: m.audioEnd), lang: turnLang(m.text))]
    }

    /// End of stream: closes whatever is open now.
    public func flush(at t: TimeInterval? = nil) -> [Timed] {
        let at = max(t ?? now, now)
        now = at
        var out: [Timed] = []
        if remote != nil { out += closeRemote(at: at, reason: .flush) }
        if me != nil { out += closeMe(at: at, reason: .flush) }
        return out
    }

    /// The text of the open remote turn, for logs and tests.
    public var openRemoteText: String? { remote?.text }

    // MARK: endpoint

    private func endpointMs(_ t: Turn) -> Int {
        let text = t.heardText
        let cue = text == t.text ? t.cue : Cues.hasCue(text, lang: turnLang(text))
        return cue && Cues.endsComplete(text, lang: config.lang) ? config.cueEndpointMs : config.plainEndpointMs
    }

    /// A remote turn that is not finished yet: too short or cut off in the middle of a clause.
    private func isFragment(_ t: Turn) -> Bool {
        Cues.isFragment(t.heardText, lang: config.lang, minWords: config.minTurnWords)
    }

    /// When the turn is over. Text only: `T` after the last text change. With audio levels: `T` after the remote audio
    /// went quiet, once the recognizer has processed that audio, and never later than `audioWaitCapMs` after the last
    /// text change. A fragment waits `fragmentHoldMs` instead of `T` (and its cap moves out by the same amount).
    ///
    /// "The recognizer has processed the audio" is not "its result range reaches the end of the audio": the range ends
    /// at the last token, which for an RNN-T decoder lies up to half a second before the end of the sound, so that
    /// condition never held and every turn waited out the cap. The recognizer decodes whole chunks and delivers a result
    /// per chunk (a final too), so a result that arrived `recognizerSettleMs` after the quiet began has seen the end of
    /// the speech. When none arrives, `recognizerCatchUpMs` after the quiet is long enough for one chunk.
    private func deadline(_ t: Turn, remote isRemote: Bool) -> TimeInterval { endpoint(t, remote: isRemote).at }

    /// `deadline`, and whether it is the cap that ends the turn.
    private func endpoint(_ t: Turn, remote isRemote: Bool) -> (at: TimeInterval, cap: Bool) {
        var T = Double(isRemote ? endpointMs(t) : config.meEndpointMs) / 1000
        let fragment = isRemote && isFragment(t)
        if fragment { T = max(T, Double(config.fragmentHoldMs) / 1000) }
        let textDue = (isRemote ? t.lastChange : max(t.lastChange, t.lastResult)) + T
        guard isRemote, levelsSeen, lastActive.isFinite, lastActive >= t.startedAt - 3 else { return (textDue, false) }
        var cap = t.lastChange + (fragment ? T : 0) + max(T, Double(config.audioWaitCapMs) / 1000)
        // Judged by where the audio stood when the cap ran out, not by the clock: once extended, a turn stays extended, and the
        // quiet that follows closes it the ordinary way.
        if config.capWaitsForSpeech, lastActive >= cap - Double(config.remoteActiveMs) / 1000 {
            cap += Double(max(0, config.speakingCapMs - config.audioWaitCapMs)) / 1000
        }
        let caughtUp = t.audioEnd >= lastActive - 0.05 || t.lastResult >= lastActive + Double(config.recognizerSettleMs) / 1000
        var due = lastActive + (caughtUp ? T : max(T, Double(config.recognizerCatchUpMs) / 1000))
        due = max(due, t.lastChange + Double(config.burstSettleMs) / 1000)
        return cap < due ? (cap, true) : (due, false)
    }

    // MARK: remote channel

    private func ingestRemote(_ e: TranscriptEvent, text: String) -> [Timed] {
        var out: [Timed] = []
        // A remote event does not close an open me turn. Whoever holds the floor keeps it until their own quiet endpoint:
        // when both talk at once, every event of one side used to close the other side's turn, which chopped a question
        // into pieces and the owner's answer into duplicate me turns (two-track replay, eval/twotrack/t01.json).

        guard case let .new(start, end, body, stripped) = stripRepeated(start: e.audioStart, end: e.audioEnd, body: text,
                                                                         open: remote, closed: closedRemote) else { return out }

        if remote == nil {
            remoteCount += 1
            var t = Turn(id: "r\(remoteCount)", startedAt: now, lastChange: now, lastResult: now)
            // The owner is still talking, or stopped a moment ago: this question follows his speech.
            t.followsMe = remoteSinceMe == 0 && (me != nil || lastMeEnd.map { now - $0 <= config.meFollowSeconds } == true)
            if let mine = me?.id ?? lastMe?.id, mine != answeredMe { t.answersMe = mine }
            if let p = stripped { t.stripPrefix = p.tokens; t.stripBelow = p.below }
            t.continues = continuation(startingAt: start)
            remote = t
        }
        guard var turn = remote else { return out }

        // A long gap before non-overlapping audio: the previous words were a turn of their own.
        // (A cut-off turn only splits after the longer fragment silence: "Okay so we" + 0.8 s + "shipped it" is one turn.)
        let gapNeeded = Double(isFragment(turn) ? max(config.newTurnSilenceMs, config.fragmentHoldMs) : config.newTurnSilenceMs) / 1000
        if !turn.segments.isEmpty, config.newTurnSilenceMs > 0,
           start - turn.audioEnd >= gapNeeded,
           !turn.segments.contains(where: { Self.replaces($0, start: start, end: end) }),
           !config.gapNeedsQuiet || gapWasQuiet(from: turn.audioEnd, to: start) {
            out += closeRemote(at: now, reason: .gap)
            remoteCount += 1
            var t = Turn(id: "r\(remoteCount)", startedAt: now, lastChange: now, lastResult: now)
            t.followsMe = false
            t.continues = continuation(startingAt: start)
            remote = t
            turn = t
        }
        return out + applyRemote(&turn, start: start, end: end, body: body, e: e)
    }

    private var quietNeeded: Double { Double(config.newTurnSilenceMs) / 1000 }

    /// Was the remote audio quiet for `newTurnSilenceMs` between the last word of a turn and the next one? A token gap of
    /// `gapWithoutQuietMs` counts without it, and so does any gap when there are no levels to ask.
    private func gapWasQuiet(from end: Double, to start: Double) -> Bool {
        guard levelsSeen, start - end < Double(config.gapWithoutQuietMs) / 1000 else { return true }
        return (quietStretches + [(lastActive - 0.05, now)]).contains { min($0.end, start) - max($0.start, end) >= quietNeeded - 0.001 }
    }

    /// What a recognizer result adds beyond the words of the channel's last closed turn (`stripRepeated`).
    private enum Fresh {
        /// Nothing: late output of the closed turn (the final that settles it, a correction), or only its words again.
        case repeated
        /// The result's new words and their audio range; `stripped` is the closed turn's words cut from its start, which the
        /// turn it opens keeps cutting from every later update of the same cumulative result.
        case new(start: Double, end: Double, body: String, stripped: (tokens: [String], below: Double)?)
    }

    /// Which earlier words does this result repeat? A recognizer's cumulative results keep the words of a turn that is
    /// already closed at their start (the turn closed in a pause, the recognizer went on with the same segment); a turn
    /// opened by such a result remembers them and strips them from every update. Both channels use it: `open` and `closed`
    /// are the channel's open turn and the memory of its last closed one.
    private func stripRepeated(start: Double, end: Double, body: String, open: Turn?, closed: Closed?) -> Fresh {
        var (start, end, body) = (start, end, body)
        var prefix: (tokens: [String], below: Double)?
        var fromClosed = false
        if let turn = open, let p = turn.stripPrefix {
            prefix = (p, turn.stripBelow)
        } else if open == nil, let closed {
            // Late recognizer output for a turn that is already closed (the final that settles it, a correction).
            if end <= closed.audioEnd + Self.slack { return .repeated }
            prefix = (closed.tokens, closed.audioEnd)
            fromClosed = true
        }
        var stripped: (tokens: [String], below: Double)?
        if let p = prefix, start < p.below - Self.slack {
            // The result repeats the closed turn from its first word, or (late output that starts inside it) its last words.
            var cut: (tokens: [String], rest: String)?
            if let rest = Self.dropPrefix(body, prefix: p.tokens, lang: config.lang) {
                cut = (p.tokens, rest)
            } else if fromClosed, let tail = Self.dropTailOverlap(body, closed: p.tokens, lang: config.lang) {
                cut = (tail.overlap, tail.rest)
            }
            if let cut {
                if cut.rest.isEmpty { return .repeated }    // nothing new beyond the closed turn
                body = cut.rest
                start = max(start, p.below)
                end = max(end, start)
                stripped = (cut.tokens, p.below)
            }
        }
        return .new(start: start, end: end, body: body, stripped: stripped)
    }

    private func applyRemote(_ turn: inout Turn, start: Double, end: Double, body: String, e: TranscriptEvent) -> [Timed] {
        let changed = Self.apply(&turn, start: start, end: end, text: body, isFinal: e.isFinal, now: now)
        turn.lastResult = max(turn.lastResult, e.emittedAt)
        remote = turn
        guard changed || !e.isFinal else { return [] }
        var out: [Timed] = []
        let lang = turnLang(turn.text)
        let match = Cues.cueMatch(turn.text, lang: lang)
        turn.cue = match != nil
        remote = turn
        let sendsCue = turn.cue && roomAutoAllows(turn.text, lang: lang)
        // `continues` is decided when the turn opens (`continuation(startingAt:)`) and never changes, so every partial carries
        // the same value its closing `turn` will.
        out.append(Timed(at: now, event: .partial(turnID: turn.id, speaker: remoteSpeaker, text: turn.text,
                                                  cue: sendsCue, tAudioEnd: e.audioEnd), lang: lang, cue: sendsCue ? match : nil,
                         continues: turn.continues))
        // Fact chips: once per fact per turn.
        for c in facts.chips(in: turn.text) where !turn.chipIDs.contains(c.id) {
            turn.chipIDs.insert(c.id)
            out.append(Timed(at: now, event: .chip(turnID: turn.id, kind: c.kind, text: c.text, sourceRef: c.sourceRef, factID: c.id)))
        }
        // Bank hit: the same entry, clear of the runner-up, and words that stand for it. With the word check on, words
        // that confirm the entry stand in for the second agreeing event: the recognizer delivers in bursts about a second
        // apart, and a candidate whose confirming word was the last of a burst waited for the next one (`matchConsecutive`
        // still applies with the check off).
        if let (cand, matchedText) = bestCandidate(turn.text) {
            if turn.hitCandidate == cand.id { turn.hitCount += 1 } else { turn.hitCandidate = cand.id; turn.hitCount = 1 }
            if turn.hitCount >= (config.matchCoverage > 0 ? 1 : config.matchConsecutive), wordsConfirm(cand, text: matchedText),
               turn.sentHitID != cand.id || abs(cand.score - turn.sentHitScore) >= 0.08 {
                turn.sentHitID = cand.id
                turn.sentHitScore = cand.score
                out.append(Timed(at: now, event: .bankHit(turnID: turn.id, bankID: cand.id, score: cand.score)))
            }
        } else {
            turn.hitCandidate = nil
            turn.hitCount = 0
        }
        // Topic chip: a statement near a prepared topic. Never in a turn that has a question cue or a bank hit (or a
        // hit candidate that may become one): those already produce a card.
        if !turn.cue, turn.hitCandidate == nil, turn.sentHitID == nil, !turn.brainHit,
           let hit = topic.evaluate(now: now, current: Self.pieces(of: turn), skip: turn.chipIDs) {
            out.append(Timed(at: now, event: .chip(turnID: turn.id, kind: "topic", text: hit.text, sourceRef: hit.sourceRef, factID: hit.id)))
        }
        remote = turn
        return out
    }

    private static func pieces(of turn: Turn) -> [TopicTrigger.Piece] {
        turn.segments.map { TopicTrigger.Piece(at: $0.at, text: $0.text, turn: turn.id) }
    }

    /// The best bank entry for the turn text (whole text or its last sentence, whichever matches better) and the text it
    /// was found in, or nil when it is below the threshold or too close to the runner-up.
    private func bestCandidate(_ text: String) -> (cand: BankMatcher.Candidate, text: String)? {
        guard !matcher.isEmpty else { return nil }
        var texts = [text]
        let sentences = text.split(whereSeparator: { ".?!".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if sentences.count > 1, let last = sentences.last { texts.append(last) }
        var best: [BankMatcher.Candidate] = []
        var bestText = text
        for t in texts {
            let top = matcher.top2(t)
            if let f = top.first, f.score > (best.first?.score ?? -1) { best = top; bestText = t }
        }
        guard let first = best.first, first.score >= config.matchThreshold else { return nil }
        if best.count > 1, first.score - best[1].score < config.matchMargin { return nil }
        return (first, bestText)
    }

    /// The words of `text` stand for the entry too, not only its spelling (`BankMatcher.coverage`).
    private func wordsConfirm(_ cand: BankMatcher.Candidate, text: String, turnEnded: Bool = false) -> Bool {
        config.matchCoverage <= 0 || matcher.coverage(text, id: cand.id, turnEnded: turnEnded) >= config.matchCoverage
    }

    /// The last look at a turn that closes without a lexical card: its final text, judged as finished
    /// (`BankMatcher.coverage(turnEnded:)` forgives a name the recognizer lost: "Che risultati ha portato l'H"). Sent just
    /// before the turn itself, at the same time.
    private func endpointBankHit(_ turn: Turn, at t: TimeInterval) -> Timed? {
        guard config.matchCoverage > 0, turn.sentHitID == nil, !turn.brainHit,
              let (cand, matchedText) = bestCandidate(turn.text),
              wordsConfirm(cand, text: matchedText, turnEnded: true) else { return nil }
        return Timed(at: t, event: .bankHit(turnID: turn.id, bankID: cand.id, score: cand.score))
    }

    /// `reason == .quiet`: the turn ended because the audio went quiet (not because the owner or a new utterance started),
    /// so the end of the sound is known and becomes the turn's `t_audio_end`.
    private func closeRemote(at t: TimeInterval, reason: TurnCloseReason, byCap: Bool = false) -> [Timed] {
        guard let turn = remote else { return [] }
        let byQuiet = reason == .quiet
        remote = nil
        remoteCloseHeldSince = nil
        remoteCloseDeferred = false
        let endHit = endpointBankHit(turn, at: t)
        if !turn.cue, turn.sentHitID == nil, endHit == nil, !turn.brainHit { topic.noteClosed(Self.pieces(of: turn), now: now) }
        let tokens = Text.tokens(turn.text, lang: config.lang)
        // A turn that was opened by stripping an earlier turn's words keeps them in front, so the chain of turns of one
        // cumulative recognizer result can be stripped again.
        closedRemote = Closed(tokens: (turn.stripPrefix ?? []) + tokens, audioEnd: turn.audioEnd, segments: turn.segments, stripped: turn.stripPrefix ?? [])
        // Nothing but fillers: not worth a model call.
        if tokens.isEmpty || Cues.isOnlyHesitation(turn.text, lang: config.lang) { return [] }
        remoteSinceMe += 1
        if let mine = turn.answersMe { answeredMe = mine }
        let turnLanguage = turnLang(turn.text)
        let who = classify(turn, lang: turnLanguage)
        // The recognizer's range ends at its last token, up to half a second before the sound ended. Half the 100 ms
        // level window is the uncertainty of `lastActive`.
        var audioEnd = turn.audioEnd
        if byQuiet, levelsSeen, lastActive.isFinite, lastActive >= turn.startedAt - 3 { audioEnd = max(audioEnd, lastActive - 0.05) }
        lastRemoteSent = (turn.id, audioEnd)
        closedRemote?.id = turn.id
        ownerSpokeSinceRemote = false
        return [endHit].compactMap { $0 } + [Timed(at: t, event: .turn(turnID: turn.id, speaker: remoteSpeaker, text: turn.text, addressee: who, tAudioEnd: audioEnd,
                                          kind: remoteKind(turn, lang: turnLanguage, closedBy: reason)), lang: turnLanguage,
                      cue: Cues.cueMatch(turn.text, lang: turnLanguage), continues: turn.continues, closedBy: reason,
                      wordsEnd: turn.audioEnd, wordsStart: turn.segments.first?.start, byCap: byCap)]
    }

    /// The remote turn a new one starting at audio time `start` goes on with: the last one sent, when it ended less than
    /// `continueWithinMs` before and the owner said nothing of substance since (also not in a me turn still open).
    private func continuation(startingAt start: Double) -> String? {
        guard config.continueWithinMs > 0, let prev = lastRemoteSent, !ownerSpokeSinceRemote,
              start - prev.audioEnd < Double(config.continueWithinMs) / 1000 else { return nil }
        if let m = me, substantiveWords(m.text) >= config.continueBreakWords { return nil }
        return prev.id
    }

    /// Owner words that are not backchannels or hesitations ("yeah okay" has none).
    private func substantiveWords(_ text: String) -> Int {
        let lang = turnLang(text)
        return Text.tokens(text, lang: config.lang).filter { !Cues.isBackchannelOnly($0, lang: lang) && !Cues.isHesitation($0, lang: lang) }.count
    }

    /// The remote audio is still active (see `TurnConfig.remoteActiveMs`); always false without audio levels.
    private var remoteAudioActive: Bool {
        levelsSeen && lastActive.isFinite && now - lastActive <= Double(config.remoteActiveMs) / 1000
    }

    /// A me result that does not end the remote turn: one or two backchannel words, or one word while her audio is active.
    private func isSoftOwnerResult(_ text: String) -> Bool {
        let toks = Text.tokens(text, lang: config.lang)
        if toks.count == 1, remoteAudioActive { return true }
        return (1...2).contains(toks.count) && Cues.isBackchannelOnly(text, lang: turnLang(text))
    }

    // MARK: room route

    /// The label the remote pipeline's turns carry: `room` when the microphone is the only channel.
    private var remoteSpeaker: Speaker { config.roomMode ? .room : .remote }

    /// May this text start a card by itself in the room route? Always true outside it. With `roomAuto == .questions`:
    /// a question cue and enough words; with `.off`: never.
    private func roomAutoAllows(_ text: String, lang: String) -> Bool {
        guard config.roomMode else { return true }
        switch config.roomAuto {
        case .off: return false
        case .questions:
            return Cues.hasCue(text, lang: lang) && Text.tokens(text, lang: config.lang).count >= config.roomMinWords
        }
    }

    /// The kind a closed remote turn is sent with. In the room route a question that fails the cue gate is demoted, so the
    /// brain fires nothing for it by itself: to a statement in `questions` mode (the brain skips its probe there), to a
    /// fragment when automatic cards are off.
    ///
    /// A turn the owner closed (`me`, `me_hold`) that still reads as unfinished was cut off by the interruption: it stays a
    /// fragment whatever its length (`Cues.kind` labels a long unfinished turn by its cue, because the endpoint finished it).
    ///
    /// A "yes" right after the owner asked something is her answer, not an acknowledgement: a statement.
    private func remoteKind(_ turn: Turn, lang: String, closedBy reason: TurnCloseReason) -> TurnKind {
        if answersOwnerQuestion(turn), Cues.isAcknowledgement(turn.text, lang: lang) { return .statement }
        if reason == .me || reason == .meHold, !Cues.isCompleteYouQuestion(turn.text, lang: lang),
           Cues.isFragment(turn.text, lang: lang, minWords: config.minTurnWords) { return .fragment }
        let kind = Cues.kind(of: turn.text, lang: lang, minWords: config.minTurnWords, terms: terms)
        guard config.roomMode else { return kind }
        switch config.roomAuto {
        case .off: return .fragment
        case .questions:
            if kind == .question, !roomAutoAllows(turn.text, lang: lang) { return .statement }
            return kind
        }
    }

    /// The owner's turn right before this one was a question. It may still be open: his endpoint is longer than her "yes".
    private func answersOwnerQuestion(_ turn: Turn) -> Bool {
        guard !config.roomMode, let id = turn.answersMe else { return false }
        if let m = me, m.id == id { return asks(m.text) }
        return lastMe?.id == id && lastMe?.asked == true
    }

    private func asks(_ text: String) -> Bool {
        Cues.kind(of: text, lang: turnLang(text), minWords: config.minTurnWords, terms: terms) == .question
    }

    // MARK: me channel

    private func ingestMe(_ e: TranscriptEvent, text: String) -> [Timed] {
        var out: [Timed] = []
        // Speaker bleed: the remote voice in the microphone is not the owner. Dropped before it can open a me turn or close the
        // remote one; an open me turn that started inside the same echo goes with it.
        if config.echoGuardEnabled,
           let sim = echo.similarity(text: text, start: e.audioStart, end: e.audioEnd, windowSeconds: config.echoWindowSeconds, minWords: config.echoMinWords, lang: config.lang),
           sim >= config.echoSimilarity {
            echoDrops.append(EchoDrop(text: text, isFinal: e.isFinal, audioStart: e.audioStart, audioEnd: e.audioEnd, at: now, similarity: sim))
            if let m = me, let first = m.segments.first, abs(first.start - e.audioStart) < 0.4 { discardMe() }
            return out
        }
        // The microphone recognizer goes on delivering cumulative text for the segment of a me turn that already closed (it
        // closes after `meEndpointMs` without a result, in a pause): only the words beyond that turn are new. Late output with
        // nothing new is neither a new me turn nor the owner starting to talk.
        guard case let .new(start, end, body, stripped) = stripRepeated(start: e.audioStart, end: e.audioEnd, body: text,
                                                                         open: me, closed: closedMe) else { return out }
        // The owner starts talking: the remote question is over, right now. Only the first event of a me turn does this;
        // the later events of the same utterance (the owner talking over the interviewer) leave the remote turn alone.
        // Exception: a result that is mostly words the remote channel said nearby may be the remote voice coming out of the
        // speakers that the guard cannot call yet (one word proves nothing; or the microphone recognizer is ahead of the
        // remote one and the rest of the words has not arrived). The remote turn then stays open for `meCloseHoldMs` at most;
        // a me turn that turns out to be real speech closes it, one discarded as echo never does.
        // A backchannel ("yeah"), or one word while her audio is still going, is not the owner taking the floor: the remote
        // turn stays open until the me turn grows into more (then the same rule as for a first result applies).
        if me == nil, remote != nil {
            if isSoftOwnerResult(body) {
                remoteCloseDeferred = true
            } else {
                out += ownerStarts(text: body, start: start, end: end)
            }
        }
        if me == nil {
            meCount += 1
            var t = Turn(id: "m\(meCount)", startedAt: now, lastChange: now, lastResult: now)
            if let p = stripped { t.stripPrefix = p.tokens; t.stripBelow = p.below }
            me = t
            mePartialSent = ""
        }
        guard var turn = me else { return out }
        _ = Self.apply(&turn, start: start, end: end, text: body, isFinal: e.isFinal, now: now)
        turn.lastResult = max(turn.lastResult, e.emittedAt)
        me = turn
        if remoteCloseDeferred, remote != nil, let first = turn.segments.first, !isSoftOwnerResult(turn.text) {
            remoteCloseDeferred = false
            out += ownerStarts(text: turn.text, start: first.start, end: turn.audioEnd)
        }
        // The held result grew into speech that is not echo-like: the question was interrupted when it started.
        if remoteCloseHeldSince != nil, remote != nil, let first = turn.segments.first,
           Text.tokens(turn.text, lang: config.lang).count >= config.echoMinWords,
           echo.suspicion(text: turn.text, start: first.start, end: turn.audioEnd, windowSeconds: config.echoWindowSeconds, lang: config.lang) < config.echoHoldSimilarity {
            out += closeRemote(at: now, reason: .meHold)
        }
        return out
    }

    /// The owner's speech starts while a remote turn is open: close it now, or hold it for `meCloseHoldMs` when the words may
    /// be the remote voice in the microphone.
    private func ownerStarts(text: String, start: Double, end: Double) -> [Timed] {
        if config.echoGuardEnabled, config.meCloseHoldMs > 0,
           echo.suspicion(text: text, start: start, end: end, windowSeconds: config.echoWindowSeconds, lang: config.lang) >= config.echoHoldSimilarity {
            remoteCloseHeldSince = now
            return []
        }
        return closeRemote(at: now, reason: .me)
    }

    /// Drops the open me turn unsent (it was bleed); a remote turn kept open for it stays whole.
    private func discardMe() {
        me = nil
        remoteCloseHeldSince = nil
        remoteCloseDeferred = false
    }

    /// The microphone recognizer can be a result ahead of the remote one, so an echo is sometimes not recognizable as such
    /// until the remote words arrive. Each remote result therefore re-checks the open me turn; one that turns out to be an
    /// echo is discarded unsent.
    private func discardEchoedMeTurn() {
        guard config.echoGuardEnabled, let m = me, let first = m.segments.first else { return }
        guard let sim = echo.similarity(text: m.text, start: first.start, end: m.audioEnd, windowSeconds: config.echoWindowSeconds, minWords: config.echoMinWords, lang: config.lang),
              sim >= config.echoSimilarity else { return }
        echoDrops.append(EchoDrop(text: m.text, isFinal: false, audioStart: first.start, audioEnd: m.audioEnd, at: now, similarity: sim))
        discardMe()
    }

    private func closeMe(at t: TimeInterval, reason: TurnCloseReason) -> [Timed] {
        guard let turn = me else { return [] }
        me = nil
        remoteCloseHeldSince = nil
        remoteCloseDeferred = false
        lastMeEnd = turn.lastChange
        lastMe = (turn.id, asks(turn.text))
        remoteSinceMe = 0
        let tokens = Text.tokens(turn.text, lang: config.lang)
        // As `closeRemote`: the words the turn stripped stay in front, so a chain of me turns cut from one cumulative
        // recognizer result is stripped again.
        closedMe = Closed(tokens: (turn.stripPrefix ?? []) + tokens, audioEnd: turn.audioEnd)
        guard !tokens.isEmpty else { return [] }
        if substantiveWords(turn.text) >= config.continueBreakWords { ownerSpokeSinceRemote = true }
        let lang = turnLang(turn.text)
        return [Timed(at: t, event: .turn(turnID: turn.id, speaker: .me, text: turn.text, addressee: .unknown, tAudioEnd: turn.audioEnd,
                                          kind: Cues.kind(of: turn.text, lang: lang, minWords: config.minTurnWords, terms: terms)), lang: lang,
                      closedBy: reason, wordsEnd: turn.audioEnd, wordsStart: turn.segments.first?.start)]
    }

    // MARK: addressee

    private func classify(_ turn: Turn, lang: String) -> Addressee {
        if config.roomMode { return .unknown }
        let toks = Text.foldedTokens(turn.text)
        func names(_ n: String) -> Bool { FactIndex.contains(toks, Text.foldedTokens(n)) }
        if ([config.ownerName] + config.ownerAliases).contains(where: { !$0.isEmpty && names($0) }) { return .me }
        if config.otherNames.contains(where: { !$0.isEmpty && names($0) }) { return .other }
        if Self.hasSecondPerson(toks, lang: lang) { return .me }
        if turn.followsMe { return .me }
        return .unknown
    }

    static func hasSecondPerson(_ toks: [String], lang: String) -> Bool {
        switch lang {
        case "it":
            return toks.contains { ["tu", "lei", "ti", "le"].contains($0) }
        case "tr":
            return toks.contains { t in
                if ["sen", "siz", "senin", "sizin", "seni", "sizi", "sana", "size"].contains(t) { return true }
                return t.count >= 6 && ["sin", "sun", "sünüz", "siniz", "sunuz", "sınız", "sın", "sün"].contains { t.hasSuffix($0) }
            }
        default:
            return toks.contains { ["you", "your", "yours", "yourself", "you're", "you'd", "you've", "you'll"].contains($0) }
        }
    }

    // MARK: a final that is completed later

    /// The recognizer completed a final it had already delivered (`TranscriptEvent.added`). The words go into the open turn, or into the
    /// last closed turn of the other side, which is sent again as `turn_amend`. No time of any turn changes.
    private func amend(_ e: TranscriptEvent, added: String) -> [Timed] {
        func complete(_ segments: inout [Segment]) -> String? {
            guard let i = segments.lastIndex(where: { abs($0.end - e.audioEnd) <= 0.1 }) else { return nil }
            let whole = segments[i].text + added
            segments[i].heard = segments[i].heard ?? segments[i].text
            segments[i].text = config.correctTerms && added.contains(where: \.isLetter) ? corrector.correct(whole, lang: config.lang) : whole
            return Self.joined(segments.map(\.text))
        }
        if e.channel == .me {
            if var mine = me, let text = complete(&mine.segments) {
                mine.text = text
                me = mine
            }
            return []
        }
        if var turn = remote, let text = complete(&turn.segments) {
            turn.text = text
            remote = turn
            let lang = turnLang(text)
            let match = Cues.cueMatch(text, lang: lang)
            let sendsCue = match != nil && roomAutoAllows(text, lang: lang)
            return [Timed(at: now, event: .partial(turnID: turn.id, speaker: remoteSpeaker, text: text, cue: sendsCue, tAudioEnd: e.audioEnd), lang: lang,
                          cue: sendsCue ? match : nil, continues: turn.continues)]
        }
        guard var closed = closedRemote, let id = closed.id, let text = complete(&closed.segments) else { return [] }
        closed.tokens = closed.stripped + Text.tokens(text, lang: config.lang)
        closedRemote = closed
        return [Timed(at: now, event: .turnAmend(turnID: id, text: text))]
    }

    // MARK: segments

    private static func joined(_ texts: [String]) -> String {
        texts.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static let slack = 0.08

    /// Does a new result (start...end) replace the stored segment? Volatile results grow the same range; a final
    /// settles it; a result starting where the old one ended is new material.
    private static func replaces(_ old: Segment, start: Double, end: Double) -> Bool {
        let overlap = min(old.end, end) - max(old.start, start)
        if overlap <= 0 { return abs(old.start - start) < 0.02 }
        let shortest = max(min(old.end - old.start, end - start), 0.02)
        return overlap >= 0.5 * shortest || (old.start >= start - 0.05 && old.start < end)
    }

    /// Returns whether the assembled text changed.
    private static func apply(_ turn: inout Turn, start: Double, end: Double, text: String, isFinal: Bool, now: Double) -> Bool {
        turn.segments.removeAll { replaces($0, start: start, end: end) }
        turn.segments.append(Segment(start: start, end: end, text: text, isFinal: isFinal, at: now))
        turn.segments.sort { $0.start < $1.start }
        let joined = joined(turn.segments.map(\.text))
        turn.audioEnd = max(turn.audioEnd, end)
        if joined != turn.text {
            turn.text = joined
            turn.lastChange = now
            return true
        }
        return false
    }

    /// `body` without its first `prefix.count` words when those words match the prefix (within a few edits, since a
    /// final may correct them); nil when it does not start with the prefix.
    static func dropPrefix(_ body: String, prefix: [String], lang: String) -> String? {
        let chunks = body.split(whereSeparator: \.isWhitespace).map(String.init)
        var seen = 0
        var head: [String] = []
        var i = 0
        while i < chunks.count, seen < prefix.count {
            let t = Text.tokens(chunks[i], lang: lang)
            head += t
            seen += t.count
            i += 1
        }
        guard seen >= prefix.count || seen > 0 else { return nil }
        let k = prefix.count
        let allowed = max(1, k / 5)
        guard Text.editDistance(Array(head.prefix(k)), prefix) <= allowed, head.count >= max(1, k - allowed) else { return nil }
        return chunks[i...].joined(separator: " ")
    }

    /// Late recognizer output that starts inside a closed turn: the longest run of the closed turn's last words that `body`
    /// starts with, and `body` without it. Runs under 5 words must match exactly, longer ones within `dropPrefix`'s edits. A
    /// single shared word proves nothing unless it is all of `body`. nil when there is no such overlap.
    static func dropTailOverlap(_ body: String, closed: [String], lang: String) -> (overlap: [String], rest: String)? {
        let head = Text.tokens(body, lang: lang)
        let longest = min(closed.count, head.count)
        guard longest >= 1 else { return nil }
        for k in stride(from: longest, through: 1, by: -1) {
            let tail = Array(closed.suffix(k))
            let start = Array(head.prefix(k))
            guard k >= 5 ? Text.editDistance(start, tail) <= k / 5 : start == tail else { continue }
            if k < 2, k < head.count { return nil }
            guard let rest = dropPrefix(body, prefix: tail, lang: lang) else { return nil }
            return (tail, rest)
        }
        return nil
    }
}
