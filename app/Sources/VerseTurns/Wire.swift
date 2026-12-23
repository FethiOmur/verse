import Foundation

public enum Speaker: String, Sendable, Codable, Equatable {
    case remote, me
    /// Room route (anytime calls, phase A): the one microphone feeds the remote pipeline, so the other person and the
    /// room are not told apart from the owner. The brain treats it like `remote` with the addressee always `unknown`.
    case room
}

/// How a session was started (`start.mode`). Absent on the wire = prepared.
public enum SessionMode: String, Sendable, Codable, Equatable {
    case prepared, unprepared
}

/// Where the audio comes from (`start.route`). Absent on the wire = meeting.
public enum AudioRoute: String, Sendable, Codable, Equatable, CaseIterable {
    /// A meeting app's output (process tap) plus the microphone as `me`.
    case meeting
    /// A Continuity phone call answered on the Mac (phase B; until then it is not picked).
    case phone
    /// The microphone only, as the `room` speaker (a phone call on speaker next to the Mac).
    case room
}

/// `start.room_auto` (room route only): which room turns get a card by themselves.
public enum RoomAuto: String, Sendable, Codable, Equatable {
    case questions, off
}

/// How the brain writes answers. `single`: one model call that first decides whether he is asked, then writes one short card (the `card`
/// messages of `protocol/messages.json`). `classic`: the older tiers, sent as deltas.
public enum AnswerRoute: String, Sendable, Codable, Equatable, CaseIterable {
    case single, classic
}

/// `start.me`: the files of the permanent "me" layer (`~/Library/Application Support/Verse/profile/`).
public struct MeProfilePaths: Sendable, Equatable {
    public var core: String
    public var library: String
    public var facts: String

    public init(core: String, library: String, facts: String) {
        self.core = core
        self.library = library
        self.facts = facts
    }

    /// The default profile folder.
    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Verse/profile", isDirectory: true)
    }

    public init(directory: URL = MeProfilePaths.defaultDirectory) {
        core = directory.appendingPathComponent("me.md").path
        library = directory.appendingPathComponent("me.library.jsonl").path
        facts = directory.appendingPathComponent("me.facts.jsonl").path
    }
}

public enum Addressee: String, Sendable, Codable, Equatable {
    case me, other, unknown
}

/// What a finished turn is, for the brain to weigh: a question (cue or wh/auxiliary question form), a plain
/// statement, or a fragment (a cut-off clause or fewer than three words).
public enum TurnKind: String, Sendable, Codable, Equatable {
    case question, statement, fragment
}

/// What the turn engine tells the outside world. `partial`, `turn` and `bankHit` encode to exactly the JSON lines
/// the brain reads (plan P1-2, `brain/verse_brain/runtime/protocol.py`); `chip` is for the overlay and never goes to
/// the brain.
public enum OutboundEvent: Codable, Sendable, Equatable {
    case partial(turnID: String, speaker: Speaker, text: String, cue: Bool, tAudioEnd: Double)
    case turn(turnID: String, speaker: Speaker, text: String, addressee: Addressee, tAudioEnd: Double, kind: TurnKind = .statement)
    case bankHit(turnID: String, bankID: String, score: Double)
    case chip(turnID: String, kind: String, text: String, sourceRef: String, factID: String)
    /// The last closed turn of the other side with its text completed (a late `?`, the rest of a cut word). The brain corrects its
    /// transcript; nothing is answered for it. A brain that does not know the message skips it.
    case turnAmend(turnID: String, text: String)

    private enum Key: String, CodingKey {
        case type, turn_id, speaker, text, cue, t_audio_end, addressee, bank_id, score, kind, source_ref, fact_id, lang, cue_why, cue_strong, ack
    }

    /// `JSONEncoder.userInfo` key: the language tag a `partial` or `turn` line carries (spec 2.5, per-turn `lang`).
    static let langInfoKey = CodingUserInfoKey(rawValue: "verse.lang")!
    /// `JSONEncoder.userInfo` key: what set the question cue of a `partial` or `turn` line (`cue_why`, `cue_strong`; room route).
    static let cueInfoKey = CodingUserInfoKey(rawValue: "verse.cue")!

    public var turnID: String {
        switch self {
        case .partial(let id, _, _, _, _), .turn(let id, _, _, _, _, _), .bankHit(let id, _, _), .chip(let id, _, _, _, _), .turnAmend(let id, _): return id
        }
    }

    public var typeName: String {
        switch self {
        case .partial: return "partial"
        case .turn: return "turn"
        case .bankHit: return "bank_hit"
        case .chip: return "chip"
        case .turnAmend: return "turn_amend"
        }
    }

    /// True for the events the brain consumes.
    public var isForBrain: Bool {
        if case .chip = self { return false }
        return true
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(typeName, forKey: .type)
        switch self {
        case .partial(let id, let speaker, let text, let cue, let t):
            try c.encode(id, forKey: .turn_id)
            try c.encode(speaker, forKey: .speaker)
            try c.encode(text, forKey: .text)
            try c.encode(cue, forKey: .cue)
            try c.encode(Text.ms(t), forKey: .t_audio_end)
            try encodeLang(&c, encoder)
        case .turn(let id, let speaker, let text, let addressee, let t, let kind):
            try c.encode(id, forKey: .turn_id)
            try c.encode(speaker, forKey: .speaker)
            try c.encode(text, forKey: .text)
            try c.encode(addressee, forKey: .addressee)
            try c.encode(Text.ms(t), forKey: .t_audio_end)
            try c.encode(kind, forKey: .kind)
            if Self.isAck(text, kind: kind, lang: encoder.userInfo[Self.langInfoKey] as? String) { try c.encode(true, forKey: .ack) }
            try encodeLang(&c, encoder)
        case .bankHit(let id, let bank, let score):
            try c.encode(id, forKey: .turn_id)
            try c.encode(bank, forKey: .bank_id)
            try c.encode((score * 1000).rounded() / 1000, forKey: .score)
        case .chip(let id, let kind, let text, let ref, let factID):
            try c.encode(id, forKey: .turn_id)
            try c.encode(kind, forKey: .kind)
            try c.encode(text, forKey: .text)
            try c.encode(ref, forKey: .source_ref)
            try c.encode(factID, forKey: .fact_id)
        case .turnAmend(let id, let text):
            try c.encode(id, forKey: .turn_id)
            try c.encode(text, forKey: .text)
        }
    }

    /// `"ack": true` on a `turn` line (sent only when true): the turn is nothing but an acknowledgement. An acknowledgement that
    /// answers the owner's question goes out as a statement (`TurnEngine`) and is not marked.
    static func isAck(_ text: String, kind: TurnKind, lang: String?) -> Bool {
        kind == .fragment && Cues.isAcknowledgement(text, lang: lang ?? "en")
    }

    private func encodeLang(_ c: inout KeyedEncodingContainer<Key>, _ encoder: Encoder) throws {
        if let lang = encoder.userInfo[Self.langInfoKey] as? String { try c.encode(lang, forKey: .lang) }
        if let cue = encoder.userInfo[Self.cueInfoKey] as? CueMatch {
            try c.encode(cue.why, forKey: .cue_why)
            try c.encode(cue.strong, forKey: .cue_strong)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        let id = try c.decode(String.self, forKey: .turn_id)
        switch try c.decode(String.self, forKey: .type) {
        case "partial":
            self = .partial(turnID: id, speaker: try c.decode(Speaker.self, forKey: .speaker), text: try c.decode(String.self, forKey: .text),
                            cue: try c.decode(Bool.self, forKey: .cue), tAudioEnd: try c.decode(Double.self, forKey: .t_audio_end))
        case "turn":
            self = .turn(turnID: id, speaker: try c.decode(Speaker.self, forKey: .speaker), text: try c.decode(String.self, forKey: .text),
                         addressee: try c.decode(Addressee.self, forKey: .addressee), tAudioEnd: try c.decode(Double.self, forKey: .t_audio_end),
                         kind: try c.decodeIfPresent(TurnKind.self, forKey: .kind) ?? .statement)
        case "bank_hit":
            self = .bankHit(turnID: id, bankID: try c.decode(String.self, forKey: .bank_id), score: try c.decode(Double.self, forKey: .score))
        case "chip":
            self = .chip(turnID: id, kind: try c.decode(String.self, forKey: .kind), text: try c.decode(String.self, forKey: .text),
                         sourceRef: try c.decode(String.self, forKey: .source_ref), factID: try c.decodeIfPresent(String.self, forKey: .fact_id) ?? "")
        case "turn_amend":
            self = .turnAmend(turnID: id, text: try c.decode(String.self, forKey: .text))
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "unknown event type")
        }
    }

    /// Decodes one line, or nil when it is not a known event. Older and newer builds of the two sides can disagree about
    /// which event types exist; the unknown ones are skipped, never an error for the stream.
    public static func decodeLenient(_ line: String) -> OutboundEvent? {
        guard let d = line.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(OutboundEvent.self, from: d)
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    /// One compact JSON object, no trailing newline.
    public func jsonLine() -> String {
        String(decoding: (try? Self.encoder.encode(self)) ?? Data("{}".utf8), as: UTF8.self)
    }

    /// The same line with `"lang"` ("en" | "it" | "tr") on a `partial` or `turn`: the language of that turn's text, which the brain
    /// answers in. nil leaves the line as `jsonLine()` makes it.
    public func jsonLine(lang: String?) -> String {
        jsonLine(lang: lang, cue: nil)
    }

    /// The same line with `"cue_why"` / `"cue_strong"` on a `partial` or `turn` whose text set a question cue: which words set it and
    /// whether it is unambiguous. The brain's session event log records them, and its room-route card hold waits for a weak cue
    /// while the owner reads the card on screen. nil leaves the line as `jsonLine(lang:)` makes it.
    public func jsonLine(lang: String?, cue: CueMatch?) -> String {
        guard lang != nil || cue != nil else { return jsonLine() }
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if let lang { e.userInfo[Self.langInfoKey] = lang }
        if let cue { e.userInfo[Self.cueInfoKey] = cue }
        return String(decoding: (try? e.encode(self)) ?? Data("{}".utf8), as: UTF8.self)
    }
}

/// One finalized turn of the call as a restarted brain gets it back in `history` (brain/verse_brain/runtime/protocol.py).
public struct HistoryTurn: Sendable, Equatable {
    public var turnID: String
    public var speaker: Speaker
    public var text: String
    public var addressee: Addressee
    public var kind: TurnKind
    public var tAudioEnd: Double
    public var lang: String?
    /// Utterance assembly, as on the live `turn` line: the earlier remote turn this one goes on with, and why it closed.
    /// Sent (`continues`, `closed_by`) only when set.
    public var continues: String?
    public var closedBy: TurnCloseReason?

    public init(turnID: String, speaker: Speaker, text: String, addressee: Addressee, kind: TurnKind, tAudioEnd: Double, lang: String? = nil,
                continues: String? = nil, closedBy: TurnCloseReason? = nil) {
        self.turnID = turnID
        self.speaker = speaker
        self.text = text
        self.addressee = addressee
        self.kind = kind
        self.tAudioEnd = tAudioEnd
        self.lang = lang
        self.continues = continues
        self.closedBy = closedBy
    }

    /// The turn of a `turn` event; nil for any other event.
    public init?(_ ev: OutboundEvent, lang: String?, continues: String? = nil, closedBy: TurnCloseReason? = nil) {
        guard case .turn(let id, let speaker, let text, let addressee, let t, let kind) = ev else { return nil }
        self.init(turnID: id, speaker: speaker, text: text, addressee: addressee, kind: kind, tAudioEnd: t, lang: lang,
                  continues: continues, closedBy: closedBy)
    }

    /// The bounds both sides keep (protocol.py `HISTORY_MAX_TURNS`, `HISTORY_MAX_CHARS`): about 60k tokens of text, far under the
    /// brain's 4 MiB stdin line limit.
    public static let maxTurns = 600
    public static let maxChars = 240_000

    /// The newest turns within the bounds, oldest first.
    public static func bounded(_ turns: [HistoryTurn]) -> [HistoryTurn] {
        var kept: [HistoryTurn] = []
        var chars = 0
        for t in turns.reversed() {
            // Unicode scalars, as Python's len() counts them, so the brain never trims what Swift kept.
            let n = t.text.unicodeScalars.count
            if kept.count >= maxTurns || chars + n > maxChars { break }
            kept.append(t)
            chars += n
        }
        return kept.reversed()
    }

    var object: [String: Any] {
        var o: [String: Any] = ["turn_id": turnID, "speaker": speaker.rawValue, "text": text, "addressee": addressee.rawValue,
                                "kind": kind.rawValue, "t_audio_end": Text.ms(tAudioEnd)]
        if let lang { o["lang"] = lang }
        if let continues { o["continues"] = continues }
        if let closedBy { o["closed_by"] = closedBy.rawValue }
        if OutboundEvent.isAck(text, kind: kind, lang: lang) { o["ack"] = true }
        return o
    }
}

/// The key of one recording: `run_start` of its transcript lines (Unix seconds) with three decimals, as a string. Every line the brain logs
/// about the call carries it as `run`; turn and card ids start again with every run.
public enum RunKey {
    public static func of(_ runStart: Double) -> String { String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), Text.ms(runStart)) }
}

/// What became visible on the island (`shown`), for the session's event log: numbers and short names, never text.
public struct ShownCard: Sendable, Equatable {
    public enum Reason: String, Sendable {
        /// A card or a new version of it, a card that had been held back, the card went away, a message took its place, the card folded away
        /// by itself, he brought it back.
        case new, released, closed, status, folded, reopened
    }

    public var cardID: String
    public var turnID: String
    public var reason: Reason
    public var words: Int
    public var points: Int
    public var bodyHeight: Double
    public var msSinceTurnEnd: Int?
    /// The owner is talking.
    public var meActive: Bool
    /// The reading, as it stood right before the change (so on a replacement: his reading of the card that was replaced). How many words
    /// of the SAY line he had said.
    public var sayWordsSaid: Int
    /// Since his reading last moved, and the line it is on (`say`, `point1`, ...); nil: he had not read that card.
    public var msSinceRead: Int?
    public var readingLine: String?

    public init(cardID: String, turnID: String, reason: Reason, words: Int, points: Int, bodyHeight: Double, msSinceTurnEnd: Int? = nil,
                meActive: Bool = false, sayWordsSaid: Int = 0, msSinceRead: Int? = nil, readingLine: String? = nil) {
        self.cardID = cardID
        self.turnID = turnID
        self.reason = reason
        self.words = words
        self.points = points
        self.bodyHeight = bodyHeight
        self.msSinceTurnEnd = msSinceTurnEnd
        self.meActive = meActive
        self.sayWordsSaid = sayWordsSaid
        self.msSinceRead = msSinceRead
        self.readingLine = readingLine
    }

    var object: [String: Any] {
        var o: [String: Any] = ["type": "shown", "card_id": cardID, "turn_id": turnID, "reason": reason.rawValue, "words": words, "points": points,
                                "body_height": Text.ms(bodyHeight), "me_active": meActive, "say_words_said": sayWordsSaid]
        if let msSinceTurnEnd { o["ms_since_turn_end"] = msSinceTurnEnd }
        if let msSinceRead { o["ms_since_read"] = msSinceRead }
        if let readingLine { o["reading_line"] = readingLine }
        return o
    }
}

/// The messages Swift sends to the brain that are not turn events.
public enum BrainCommand: Sendable, Equatable {
    /// The version of the messages between the app and the brain (`PROTOCOL` in runtime/protocol.py): `start` carries it, and a brain whose
    /// `ready` names another one, or none, does not serve the call. Raised only when an older partner would misread a message.
    public static let protocolNumber = 1

    /// `follow`: the brain may watch the owner's own speech and send follow cards (spec "follow my answer"). Always sent
    /// explicitly, so the brain never has to guess a default.
    ///
    /// The anytime-calls fields (spec 3) are sent only when set; absent means today's behaviour (prepared, meeting,
    /// no me layer), so a session that sets none of them produces exactly the line it always did.
    ///
    /// `langAuto` (AUTO language, owner decisions 7 and 8): the cards follow the call's dominant language, which starts at
    /// `langHint` (the session's prepared language) or else `lang`. Sent only when true (`"lang_auto": true`); `lang_hint` only
    /// with it and when it differs from `lang`.
    ///
    /// `run` (`RunKey`) is known only to a brain restarted in a call that is already heard; the first one is told with `run`.
    /// `answerRoute` is his choice; without it the brain takes its own default.
    case start(sessionDir: String, lang: String, follow: Bool = false, mode: SessionMode? = nil, route: AudioRoute? = nil,
               me: MeProfilePaths? = nil, roomAuto: RoomAuto? = nil, langAuto: Bool = false, langHint: String? = nil, run: String? = nil,
               answerRoute: AnswerRoute? = nil)
    /// The call is heard from now on, and this is its key.
    case run(String)
    /// Something became visible on the island; the brain writes it to events.jsonl.
    case shown(ShownCard)
    case stop
    case summarize
    /// Answer the latest remote/room turn now: the open partial, else the last final.
    case cardNow
    /// The island's Regenerate (⌥⌘R): answer the question of turn `turn` again at once (`control regenerate`). `lang` is the
    /// language of the new answer, `reset` also resets the dominant language to it, `avoid` is the SAY line on screen (the new
    /// answer is a fresh variant). `question` is used only when the brain has no text for the turn. Optional fields are sent only
    /// when set (`reset` only when true).
    case regenerate(turn: String, question: String? = nil, lang: String? = nil, reset: Bool = false, avoid: String? = nil)
    /// The owner's BAD mark on the card on screen, or `cleared` (`card_mark`; older apps also sent `good`, which the brain still reads): the brain writes it to events.jsonl for the
    /// after-call review (persona/rows.py `read_marks`). `card` is the call id of the card's lines.
    case cardMark(card: String, mark: String, turn: String? = nil, question: String? = nil)
    /// The session language from now on (the speech engines restart on the Swift side).
    case setLanguage(String)
    /// AUTO language on or off mid-call (`control lang_auto`): off pins the cards to the session language.
    case setLanguageAuto(Bool)
    /// The audio route of the running call changed (the listen pipeline was swapped in place); the session goes on. `roomAuto`
    /// (room route only) and `follow` (the user's setting, not yet gated by the route) are sent when the brain cannot know
    /// them from `start`: a call that began in the meeting never got `room_auto`, one that began in the room got `follow:false`.
    case setRoute(AudioRoute, roomAuto: RoomAuto? = nil, follow: Bool? = nil)
    /// He chose or changed what kind of call this is (`control call_type`); its `call.json` already says it. The brain reads the session
    /// folder again.
    case setCallType(CallType)
    /// He switched between the short card and the classic answers (`control answer_route`). The brain replies with `answer_route`, the route
    /// in force from then on.
    case setAnswerRoute(AnswerRoute)
    /// A restarted brain's transcript of the call so far (oldest first, bounded by `HistoryTurn.bounded`): the brain stores the
    /// turns and fires nothing for them.
    case history([HistoryTurn])

    public func jsonLine() -> String {
        var obj: [String: Any]
        switch self {
        case .start(let dir, let lang, let follow, let mode, let route, let me, let roomAuto, let langAuto, let langHint, let run, let answerRoute):
            obj = ["type": "start", "session_dir": dir, "lang": lang, "follow": follow, "protocol": Self.protocolNumber]
            if let run { obj["run"] = run }
            if let answerRoute { obj["answer_route"] = answerRoute.rawValue }
            if langAuto {
                obj["lang_auto"] = true
                if let langHint, langHint != lang { obj["lang_hint"] = langHint }
            }
            if let mode { obj["mode"] = mode.rawValue }
            if let route { obj["route"] = route.rawValue }
            if let me { obj["me"] = ["core": me.core, "library": me.library, "facts": me.facts] }
            if let roomAuto { obj["room_auto"] = roomAuto.rawValue }
        case .run(let key): obj = ["type": "control", "action": "run", "run": key]
        case .shown(let card): obj = card.object
        case .stop: obj = ["type": "control", "action": "stop"]
        case .summarize: obj = ["type": "control", "action": "summarize"]
        case .cardNow: obj = ["type": "control", "action": "card_now"]
        case .regenerate(let turn, let question, let lang, let reset, let avoid):
            obj = ["type": "control", "action": "regenerate", "turn": turn]
            if let question, !question.isEmpty { obj["question"] = question }
            if let lang { obj["lang"] = lang }
            if reset { obj["reset"] = true }
            if let avoid, !avoid.isEmpty { obj["avoid"] = avoid }
        case .cardMark(let card, let mark, let turn, let question):
            obj = ["type": "card_mark", "card": card, "mark": mark]
            if let turn, !turn.isEmpty { obj["turn"] = turn }
            if let question, !question.isEmpty { obj["question"] = question }
        case .setLanguage(let lang): obj = ["type": "control", "action": "lang", "lang": lang]
        case .setLanguageAuto(let on): obj = ["type": "control", "action": "lang_auto", "on": on]
        case .setRoute(let route, let roomAuto, let follow):
            obj = ["type": "control", "action": "route", "route": route.rawValue]
            if let roomAuto { obj["room_auto"] = roomAuto.rawValue }
            if let follow { obj["follow"] = follow }
        case .setCallType(let type): obj = ["type": "control", "action": "call_type", "call_type": type.rawValue]
        case .setAnswerRoute(let route): obj = ["type": "control", "action": "answer_route", "answer_route": route.rawValue]
        case .history(let turns):
            obj = ["type": "history", "turns": HistoryTurn.bounded(turns).map(\.object)]
        }
        let d = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        return String(decoding: d, as: UTF8.self)
    }
}

/// One pair of the me layer and the meeting pack that disagree on a number (`notice{kind:"me_conflicts"}`).
public struct MeConflict: Sendable, Equatable {
    public var me: String
    public var pack: String
    public var topic: String
}

/// What the brain tells the front end beyond cards (`notice`, spec 3). Unknown kinds, and unknown event types, decode to
/// nil: an older build of the app must keep working when the brain learns a new notice.
public enum BrainNotice: Sendable, Equatable {
    case meConflicts([MeConflict])
    /// `start.me` named files that do not exist: the session runs without the layer.
    case meMissing

    public init?(_ o: [String: JSONValue]) {
        guard o.type == "notice" else { return nil }
        switch o[string: "kind"] {
        case "me_conflicts":
            let items = (o["items"]?.array ?? []).compactMap { v -> MeConflict? in
                guard case .object(let it) = v, let me = it[string: "me"], let pack = it[string: "pack"] else { return nil }
                return MeConflict(me: me, pack: pack, topic: it[string: "topic"] ?? "")
            }
            self = .meConflicts(items)
        case "me_missing":
            self = .meMissing
        default:
            return nil
        }
    }
}

/// What the call reads, from the brain's `ready` status or its answer to `control call_type` (nil for any other message, and from a brain
/// too old to say).
public struct CallNotes: Sendable, Equatable {
    /// What he prepared; nil: nothing. An empty title is the standing prep.
    public struct Prepared: Sendable, Equatable {
        public var title: String
        public var answers: Int
        public init(title: String, answers: Int) { self.title = title; self.answers = answers }
    }
    public var prepared: Prepared?
    /// His hand-written work notes (`profile/work.md`) are loaded.
    public var work: Bool

    public init(prepared: Prepared? = nil, work: Bool = false) {
        self.prepared = prepared
        self.work = work
    }

    public init?(brain o: [String: JSONValue]) {
        guard (o.type == "status" && o[string: "state"] == "ready") || (o.type == "metric" && o[string: "stage"] == "call_type"),
              let notes = o["notes"] else { return nil }
        if case .object(let n) = notes {
            prepared = Prepared(title: n[string: "title"] ?? "", answers: n["answers"]?.double.map { Int($0) } ?? 0)
        }
        work = o[bool: "work_notes"] ?? false
    }
}

/// The `me` field of the brain's `ready` status: how big the layer is and when it was built (nil: no layer).
public struct MeLayerInfo: Sendable, Equatable {
    public var tokens: Int
    public var builtAt: String

    public init?(readyStatus o: [String: JSONValue]) {
        guard o.type == "status", o[string: "state"] == "ready", case .object(let me)? = o["me"],
              let t = me["tokens"]?.double else { return nil }
        tokens = Int(t)
        builtAt = me[string: "built_at"] ?? ""
    }
}
