import Foundation

/// Tuning of the interim AUTO language mode (spec 2.5, "interim AUTO (before C3)").
public struct AutoLangConfig: Sendable, Equatable {
    /// The languages AUTO may pick.
    public var allowed = LanguageID.supported
    /// A switch needs this many judged finals in a row ...
    public var minConsecutive = 2
    /// ... and this many seconds of speech in them. One long final is never enough: a single sentence that a recognizer got
    /// wrong once turned a whole call.
    public var minSpeechSeconds = 4.0
    /// A main final of at least `minVoteWords` words whose text is the current language with this probability is a vote for it,
    /// whatever the engine's confidence or the shadow says: an accent lowers the confidence, not the language.
    public var clearText = 0.9
    /// No second switch this soon after one (or after a pin).
    public var minDwell = 10.0
    /// Text-language probability times the engine's confidence a final needs before it counts for a language.
    public var minScore = 0.6
    /// A final with fewer words abstains: a greeting or a few words never moves the recognizers. The same floor as the brain's
    /// dominant language (brain runtime/lang.py `SUBSTANTIVE_WORDS`), so the recognizers never switch on less evidence than
    /// the answer language needs (owner decision 8): a recognizer in the wrong language tags the other side's words wrongly.
    public var minVoteWords = 6
    /// Clear text in the current language can still be a wrong recognizer's own invention (English words made of Turkish speech). A
    /// shadow that is this sure of the same speech raises a doubt ...
    public var doubtScore = 0.8
    /// ... and this many such finals in a row, with this much speech, switch the call. More than an accent brings together.
    public var doubtFinals = 4
    public var doubtSpeechSeconds = 12.5
    /// A doubt nobody renewed for this long is forgotten.
    public var doubtKeepSeconds = 60.0
    /// A shadow recognizer's text must beat the main recognizer's own text by this much to outvote it.
    public var margin = 0.1
    /// How long a main final waits for the shadow's final of the same speech before it is judged: past the Apple recognizers'
    /// final lag (p90 1.3 s, bench/stt-local), so a shadow text is rarely judged before the main text it competes with.
    public var pairGrace = 1.5
    /// Shadow finals older than this are forgotten.
    public var keepSeconds = 30.0

    public init() {}
}

/// One final result a recognizer produced, as the detector sees it. Times are run seconds.
public struct LangFinal: Sendable, Equatable {
    public var channel: Channel
    /// The language of the recognizer that produced `text` (the session's for the main one, a candidate's for the shadow).
    public var lang: String
    public var text: String
    public var start: TimeInterval
    public var end: TimeInterval
    /// The engine's mean confidence (0...1) where it reports one.
    public var confidence: Double?
    /// True for the shadow recognizer.
    public var shadow: Bool

    public init(channel: Channel, lang: String, text: String, start: TimeInterval, end: TimeInterval,
                confidence: Double? = nil, shadow: Bool = false) {
        self.channel = channel
        self.lang = lang
        self.text = text
        self.start = start
        self.end = end
        self.confidence = confidence
        self.shadow = shadow
    }
}

/// One vote that mattered: for another language than the current one, or for the current one when it ended a run of such votes.
/// Numbers only, for the log.
public struct AutoLangVote: Sendable, Equatable {
    /// A text's side of the vote: its language, the probability of it, the engine's confidence and its length in words.
    public struct Side: Sendable, Equatable {
        public var lang: String
        public var probability: Double
        public var confidence: Double?
        public var words: Int
    }
    public var at: TimeInterval
    public var current: String
    public var lang: String
    public var start: TimeInterval
    public var end: TimeInterval
    /// nil: the main recognizer heard nothing there (or its final was judged before a late shadow came).
    public var main: Side?
    public var shadow: Side?
    /// The open run after this vote (0 when it ended the run).
    public var finals: Int
    public var seconds: Double
}

/// A switch the detector decided on.
public struct AutoLangDecision: Sendable, Equatable {
    public var from: String
    public var to: String
    /// Finals in a row that were judged `to`.
    public var finals: Int
    /// Seconds of speech in that run.
    public var seconds: Double
    public var channel: Channel
}

/// Decides when the language of a call has changed, from the finals of the main recognizer (which speaks the current
/// language) and of a shadow recognizer (which runs a candidate language on the same audio). Pure state machine over run
/// time: no clocks, no audio, no recognizers, so the hysteresis is testable with scripted finals.
///
/// Each main final is judged once, after `pairGrace` has passed for the shadow's final of the same speech to arrive. A final
/// votes for a language, or abstains:
/// - a main text that clearly is the current language (`AutoLangConfig.clearText`) votes for it, and nothing outvotes it;
/// - otherwise the text of the main final is identified (`LanguageID`, probability times engine confidence);
/// - the shadow text counts for its language only when it beats the main text by `margin` (a clean candidate-language text
///   against a garbled current-language one);
/// - a vote for the current language ends any run of votes for another one;
/// - a final of fewer than `minVoteWords` words abstains, and the owner's own microphone (`me`) never votes (owner decision 8: his
///   own speech never changes the call's language; the recognizers follow the other side).
/// - a shadow final alone votes only where the main recognizer heard nothing: while the main one is still writing the same speech
///   (`hear`), the shadow waits for its final. The same speech never counts twice.
/// The language switches when the run of votes for one other language has `minConsecutive` finals and `minSpeechSeconds`,
/// or the longer run of doubts (`doubtFinals`) for a call that started in a language nobody speaks,
/// not within `minDwell` of the last switch, and only while `auto` is on.
public struct AutoLanguageDetector: Sendable {
    public var config: AutoLangConfig
    /// The language the recognizers run in now.
    public private(set) var current: String
    /// Off: the language is pinned and nothing is ever decided.
    public private(set) var auto: Bool
    /// A shadow recognizer is running, so main finals wait for it. Without one they are judged at once.
    public var shadowActive = false
    public private(set) var lastSwitchAt: TimeInterval?

    private struct Run { var lang: String; var finals: Int; var seconds: Double; var channel: Channel; var end: TimeInterval }
    /// What the main recognizer is writing now and has not settled.
    private var open: (start: TimeInterval, end: TimeInterval)?
    private var votes: [AutoLangVote] = []
    private var run: Run?
    /// Finals in a row in which a shadow was sure of another language, also where the main text looked clear (`doubtScore`).
    private var doubt: Run?
    private var units: [LangFinal] = []         // main finals waiting for their shadow
    private var shadows: [(f: LangFinal, used: Bool)] = []
    /// Remote main finals already judged, with their text's best language and score: a shadow final of the same speech
    /// that arrives after its main final was judged is weighed against it instead of voting alone (S3).
    private var judged: [(start: TimeInterval, end: TimeInterval, lang: String?, score: Double)] = []
    private var recentVotes: [String] = []

    public init(current: String, auto: Bool, config: AutoLangConfig = AutoLangConfig()) {
        self.current = current
        self.auto = auto
        self.config = config
    }

    /// The finals judged so far in the open run (for the metric lines).
    public var openRun: (lang: String, finals: Int, seconds: Double)? { run.map { ($0.lang, $0.finals, $0.seconds) } }

    /// The votes since the last call, for the log.
    public mutating func takeVotes() -> [AutoLangVote] {
        defer { votes = [] }
        return votes
    }

    /// Turns AUTO on or off. A run of votes from before is forgotten either way.
    public mutating func setAuto(_ on: Bool) {
        guard on != auto else { return }
        auto = on
        run = nil
        doubt = nil
        units = []
        shadows = []
        judged = []
        open = nil
    }

    /// The recognizers now run in `lang` (a pin from the chip, or a switch applied elsewhere). Counts as a switch for the dwell.
    public mutating func setCurrent(_ lang: String, at t: TimeInterval) {
        guard lang != current else { return }
        current = lang
        lastSwitchAt = t
        run = nil
        doubt = nil
        units = []
        shadows = []
        judged = []
        open = nil
    }

    /// A switch that was decided could not be applied: back to the old language, without a dwell.
    public mutating func revert(to lang: String, lastSwitchAt previous: TimeInterval?) {
        current = lang
        lastSwitchAt = previous
        run = nil
        doubt = nil
    }

    /// Candidate languages for the shadow, most likely first: the language of the open run, then the ones voted for lately,
    /// then the default order (en, it, tr). Never the current language.
    public func shadowOrder() -> [String] {
        var order: [String] = []
        if let r = run { order.append(r.lang) }
        order += recentVotes.reversed()
        order += LanguageID.supported
        var seen = Set<String>([current])
        return order.filter { config.allowed.contains($0) && seen.insert($0).inserted }
    }

    // MARK: input

    /// The main recognizer wrote unsettled text for this stretch of the other side's speech.
    public mutating func hear(start: TimeInterval, end: TimeInterval) {
        guard auto else { return }
        open = (min(open?.start ?? start, start), max(open?.end ?? end, end))
    }

    /// A final result of the main or the shadow recognizer. Returns a language the shadow should look at next, when the
    /// main final's text hints at one (garbled current-language text that looks like another language).
    @discardableResult
    public mutating func note(_ f: LangFinal) -> String? {
        guard auto else { return nil }
        // His own microphone never votes (owner decision 8): only the other side's speech moves the recognizers.
        guard f.channel == .remote else { return nil }
        if f.shadow {
            guard f.channel == .remote, f.lang != current else { return nil }
            shadows.append((f, false))
            return nil
        }
        units.append(f)
        open = nil
        if let doubt { return doubt.lang }       // the shadow keeps listening in the language in doubt
        if let top = LanguageID.hypotheses(f.text, allowed: config.allowed).first(where: { $0.lang != current }), top.confidence >= 0.25 {
            return top.lang
        }
        return nil
    }

    /// Judges what is due at run time `t` and returns the switch, if one is decided. The detector has then already moved on
    /// to the new language (`current`); call `revert` if the switch cannot be applied.
    public mutating func advance(to t: TimeInterval) -> AutoLangDecision? {
        guard auto else { return nil }
        // Main finals first, oldest first, each once its shadow had time to arrive.
        units.sort { $0.end < $1.end }
        var rest: [LangFinal] = []
        for u in units {
            if shadowActive && u.channel == .remote && t < u.end + config.pairGrace { rest.append(u); continue }
            vote(for: u, at: t)
        }
        units = rest
        // Shadow finals nobody overlapped (the main recognizer heard nothing in a language it does not speak). One that
        // arrived after the main final of the same speech was judged (later than `pairGrace`) is weighed against that
        // main text, as the pair would have been: alone it would vote unopposed and could flip the call.
        for i in shadows.indices where !shadows[i].used && t >= shadows[i].f.end + config.pairGrace {
            let s = shadows[i].f
            // Its speech is still being written by the main recognizer, or that final is waiting to be judged with it.
            if let o = open, min(o.end, s.end) - max(o.start, s.start) > 0.2 { continue }
            if units.contains(where: { min($0.end, s.end) - max($0.start, s.start) > 0.2 }) { continue }
            shadows[i].used = true
            let late = judged.filter { min($0.end, s.end) - max($0.start, s.start) > 0.2 }
                .max { $0.score < $1.score }
            vote(for: nil, shadow: s, judgedMain: late.map { ($0.lang, $0.score) }, at: t)
        }
        shadows.removeAll { $0.f.end < t - config.keepSeconds }
        judged.removeAll { $0.end < t - config.keepSeconds }

        let sure = run.flatMap { $0.finals >= config.minConsecutive && $0.seconds >= config.minSpeechSeconds ? $0 : nil }
        let stuck = doubt.flatMap { $0.finals >= config.doubtFinals && $0.seconds >= config.doubtSpeechSeconds ? $0 : nil }
        guard let r = sure ?? stuck, r.lang != current, config.allowed.contains(r.lang) else { return nil }
        if let last = lastSwitchAt, t - last < config.minDwell { return nil }
        let d = AutoLangDecision(from: current, to: r.lang, finals: r.finals, seconds: r.seconds, channel: r.channel)
        current = r.lang
        lastSwitchAt = t
        run = nil
        doubt = nil
        units = []
        shadows = []
        judged = []
        open = nil
        return d
    }

    // MARK: judging

    /// A shadow text's score for its language; 0 for a text under `minVoteWords` words (too short to vote or to outvote).
    private func voteScore(_ text: String, lang: String, confidence: Double?) -> Double {
        guard LanguageID.wordCount(text) >= config.minVoteWords else { return 0 }
        let p = LanguageID.hypotheses(text, allowed: config.allowed).first { $0.lang == lang }?.confidence ?? 0
        return p * (confidence ?? 1)
    }

    /// The text is without doubt the current language. A recognizer that hears a language it does not speak can also write words of
    /// its own, but then it stutters ("do, do, do, do"): the same word three times in a row is not clear text.
    private func isClear(_ text: String) -> Bool {
        let words = text.lowercased().split { !($0.isLetter || $0 == "'" || $0 == "’") }
        guard words.count >= config.minVoteWords else { return false }
        for i in words.indices.dropFirst(2) where words[i] == words[i - 1] && words[i] == words[i - 2] { return false }
        return LanguageID.hypotheses(text, allowed: config.allowed).first.map { $0.lang == current && $0.confidence >= config.clearText } ?? false
    }

    /// A shadow at least as sure as the main recognizer is of its clear text raises the doubt, as does every vote for another language.
    /// The doubt ends when the same shadow hears a sentence and is not sure, not when another candidate happened to listen.
    private mutating func noteDoubt(_ voted: String?, main: LangFinal?, start: TimeInterval, end: TimeInterval, channel: Channel,
                                    shadow: (lang: String, score: Double)?) {
        if let d = doubt, start - d.end > config.doubtKeepSeconds { doubt = nil }
        var lang = voted == current ? nil : voted
        if lang == nil, let s = shadow, s.lang != current, s.score >= config.doubtScore, s.score >= main?.confidence ?? 0 { lang = s.lang }
        guard let lang else {
            if let d = doubt, let s = shadow, s.lang == d.lang { doubt = nil }
            return
        }
        guard var d = doubt, d.lang == lang else {
            doubt = Run(lang: lang, finals: 1, seconds: max(0, end - start), channel: channel, end: end)
            return
        }
        if start >= d.end - 0.2 { d.finals += 1 }
        d.seconds += max(0, end - max(start, d.end))
        d.end = max(d.end, end)
        doubt = d
    }

    private func side(_ f: LangFinal, as lang: String? = nil) -> AutoLangVote.Side {
        let all = LanguageID.hypotheses(f.text, allowed: config.allowed)
        let h = lang.flatMap { l in all.first { $0.lang == l } } ?? all.first
        return .init(lang: lang ?? h?.lang ?? f.lang, probability: h?.confidence ?? 0, confidence: f.confidence, words: LanguageID.wordCount(f.text))
    }

    private mutating func vote(for main: LangFinal?, shadow lone: LangFinal? = nil,
                               judgedMain: (lang: String?, score: Double)? = nil, at t: TimeInterval) {
        // The shadow finals that overlap this main final in time.
        var shadowBest: (lang: String, score: Double)?
        var shadowFinal = lone
        if let u = main {
            for i in shadows.indices where u.channel == .remote {
                let s = shadows[i].f
                let overlap = min(u.end, s.end) - max(u.start, s.start)
                guard overlap > 0.2 else { continue }
                shadows[i].used = true
                let sc = voteScore(s.text, lang: s.lang, confidence: s.confidence)
                if sc > (shadowBest?.score ?? 0) { shadowBest = (s.lang, sc); shadowFinal = s }
            }
        } else if let s = lone {
            shadowBest = (s.lang, voteScore(s.text, lang: s.lang, confidence: s.confidence))
        }
        let channel = main?.channel ?? .remote
        let start = main?.start ?? lone!.start
        let end = main?.end ?? lone!.end

        // Main text: its best language and score.
        var primary: (lang: String, score: Double)?
        if let u = main, LanguageID.wordCount(u.text) >= config.minVoteWords {
            for h in LanguageID.hypotheses(u.text, allowed: config.allowed) {
                let sc = h.confidence * (u.confidence ?? 1)
                if sc > (primary?.score ?? 0) { primary = (h.lang, sc) }
            }
        }
        // A late shadow competes with the main text it missed; that main text already voted for its own language.
        let sP = primary?.score ?? judgedMain?.score ?? 0
        if let u = main, u.channel == .remote { judged.append((u.start, u.end, primary?.lang, sP)) }
        var voted: String?
        if let u = main, isClear(u.text) {
            voted = current
            // A shadow of this speech that is still to come meets a sure text, not one weakened by the engine's confidence.
            judged[judged.count - 1] = (u.start, u.end, current, 1)
        } else if let p = primary, sP >= config.minScore, shadowBest.map({ $0.lang == p.lang || $0.score < sP + config.margin }) ?? true {
            voted = p.lang
        } else if let s = shadowBest, s.score >= config.minScore, s.score >= sP + config.margin || sP < config.minScore,
                  judgedMain?.lang != s.lang || sP < config.minScore {
            voted = s.lang
        }

        noteDoubt(voted, main: main, start: start, end: end, channel: channel, shadow: shadowBest)
        guard let lang = voted else { return }     // abstained: neither starts nor ends a run
        recentVotes.append(lang)
        if recentVotes.count > 4 { recentVotes.removeFirst() }
        let ended = run != nil && lang == current
        if lang == current {
            run = nil
        } else if let r = run, r.lang == lang {
            // The same stretch of speech again (a late shadow, or a main final that covers several shadow finals) is no second final.
            if start >= r.end - 0.2 { run!.finals += 1 }
            run!.seconds += max(0, end - max(start, r.end))
            run!.end = max(r.end, end)
        } else {
            run = Run(lang: lang, finals: 1, seconds: max(0, end - start), channel: channel, end: end)
        }
        if lang != current || ended {
            votes.append(AutoLangVote(at: t, current: current, lang: lang, start: start, end: end, main: main.map { side($0) },
                                      shadow: shadowFinal.map { side($0, as: $0.lang) }, finals: run?.finals ?? 0, seconds: run?.seconds ?? 0))
        }
    }
}
