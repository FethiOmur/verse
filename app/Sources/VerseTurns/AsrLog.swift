import Darwin
import Foundation
import os
import VerseSpeech

/// What recognition did in a call, one JSON line per step in the session folder's `asr.jsonl` (mode 0600; text and numbers, never audio):
/// every recognizer result, the loudness of both channels, what the engines said about themselves, the votes about the language, and
/// everything the turn engine was given, in the order it was given, so that `AsrReplay` can run the same call again.
///
/// Every line has the run key (`run`), the kind (`ev`) and the run time in seconds (`t`):
/// - `start`: language, route and turn settings; `listen`: they changed (a switch); `flush`: the open turns were closed
/// - `result`: a recognizer result (`ch`, `text`, `final`, `a0`..`a1` its audio, `engine`, `lang`, `conf`; `added`: it completes that final)
/// - `level`: both channels every 50 ms for one second from `t`, in whole dB (-120: exact silence, null: not measured)
/// - `tick`: the moments (`ms` after `t`) at which the turn engine looked at the clock, with the loudness (`db`) it was told
/// - `turn`: a turn it closed (`closed_by` also tells `cap`, which the brain sees as `quiet`); no text, the replay has it
/// - `status`: a `ListenStatus`; `lang_vote`, `lang_switch`, `lang_switch_failed`: the automatic language
///
/// The call never waits for it: lines are made and written on a queue of its own, and when the disk is full, slow or not there the lines are
/// dropped, which is said once.
final class AsrLog: @unchecked Sendable {
    static let levelStep = 0.05
    static let levelsPerLine = 20
    static let silence = -120.0
    /// Lines that may wait for the disk; more are dropped.
    static let maxWaiting = 2000

    typealias Line = [String: JSONValue]

    private struct State {
        var wall0 = 0.0
        /// Said before the run had a key.
        var early: [(status: ListenStatus, wall: Double)] = []
        var tickStart = 0.0
        var ticks: [(ms: Double, db: Double?)] = []
        var levelStart: Double?
        var levels: [(remote: Double?, me: Double?)] = []
        var waiting = 0
        var dropped = 0
        var saidLost = false
        var closed = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let queue = DispatchQueue(label: "verse.asr-log", qos: .utility)
    private let say: @Sendable (String) -> Void
    private let write: @Sendable (Data) -> Bool
    private let writeEvent: @Sendable (Data) -> Bool

    /// `eventsURL`: the session's `events.jsonl`, which gets the engine lines too. `write`: tests.
    init(url: URL, eventsURL: URL?, say: @escaping @Sendable (String) -> Void, write: (@Sendable (Data) -> Bool)? = nil) {
        self.say = say
        let file = AppendFile(url), events = eventsURL.map(AppendFile.init)
        self.write = write ?? { file.append($0) }
        self.writeEvent = { events?.append($0) ?? true }
    }

    // MARK: what is logged

    func start(wall0: Double, config: TurnConfig, route: AudioRoute, auto: Bool) {
        let early = state.withLock { s in
            s.wall0 = wall0
            defer { s.early = [] }
            return s.early
        }
        put("start", at: 0, ["lang": .string(config.lang), "route": .string(route.rawValue), "auto_lang": .bool(auto),
                             "levels": .number(Self.levelStep), "config": .object(config.logged)])
        for e in early { status(e.status, wall: e.wall) }
    }

    func result(_ e: TranscriptEvent) {
        var o: Line = ["ch": .string(e.channel.rawValue), "text": .string(e.text), "final": .bool(e.isFinal), "a0": num(e.audioStart),
                       "a1": num(e.audioEnd), "lang": .string(e.lang)]
        if let x = e.engine { o["engine"] = .string(x) }
        if let c = e.confidence { o["conf"] = num(c) }
        if let x = e.added { o["added"] = .string(x) }
        put("result", at: e.emittedAt, o)
    }

    func tick(_ t: TimeInterval, db: Double?) {
        let full = state.withLock { s -> Bool in
            if s.ticks.isEmpty { s.tickStart = Text.ms(t) }
            s.ticks.append((((t - s.tickStart) * 1000).rounded(), db))
            return t - s.tickStart >= 1
        }
        if full { putTicks() }
    }

    func level(_ t: TimeInterval, remote: Double?, me: Double?, hasMe: Bool) {
        @Sendable func whole(_ db: Double?) -> Double { db.map { max(Self.silence, $0.rounded()) } ?? Self.silence }
        let full: (Double, [(remote: Double?, me: Double?)])? = state.withLock { s in
            var out: (Double, [(remote: Double?, me: Double?)])?
            // A new line when this one is full, and when the clock left it behind (a busy Mac, another pipeline).
            if let t0 = s.levelStart, t < t0 || t >= t0 + Double(Self.levelsPerLine) * Self.levelStep {
                out = (t0, s.levels)
                s.levelStart = nil
            }
            if s.levelStart == nil { s.levelStart = t; s.levels = [] }
            let i = min(Int(((t - s.levelStart!) / Self.levelStep).rounded()), Self.levelsPerLine - 1)
            while s.levels.count <= i { s.levels.append((nil, nil)) }
            s.levels[i] = (whole(remote), hasMe ? whole(me) : nil)
            return out
        }
        if let (t0, l) = full { putLevels(t0, l) }
    }

    func listen(at t: TimeInterval, lang: String, route: AudioRoute, roomAuto: RoomAuto?, mePartials: Bool) {
        var o: Line = ["lang": .string(lang), "route": .string(route.rawValue), "me_partials": .bool(mePartials)]
        if let roomAuto { o["room_auto"] = .string(roomAuto.rawValue) }
        put("listen", at: t, o)
    }

    func flush(at t: TimeInterval) { put("flush", at: t, [:]) }

    func turn(_ t: TurnEngine.Timed, lag: Double?) {
        guard case .turn(let id, let speaker, _, _, _, let kind) = t.event else { return }
        var o: Line = ["turn_id": .string(id), "speaker": .string(speaker.rawValue), "kind": .string(kind.rawValue)]
        if let r = t.loggedReason { o["closed_by"] = .string(r) }
        if let a = t.wordsStart { o["a0"] = num(a) }
        if let b = t.wordsEnd { o["a1"] = num(b) }
        if let c = t.continues { o["continues"] = .string(c) }
        if let lag { o["lag_s"] = num(lag) }
        put("turn", at: t.at, o)
    }

    func vote(_ v: AutoLangVote) {
        func side(_ s: AutoLangVote.Side?) -> JSONValue? {
            s.map { s in
                var o: Line = ["lang": .string(s.lang), "p": num(s.probability), "words": .number(Double(s.words))]
                if let c = s.confidence { o["conf"] = num(c) }
                return .object(o)
            }
        }
        var o: Line = ["for": .string(v.lang), "current": .string(v.current), "a0": num(v.start), "a1": num(v.end),
                       "finals": .number(Double(v.finals)), "speech_s": num(v.seconds)]
        o["main"] = side(v.main)
        o["shadow"] = side(v.shadow)
        put("lang_vote", at: v.at, o)
    }

    func decision(_ d: AutoLangDecision, at t: TimeInterval) {
        put("lang_switch", at: t, ["from": .string(d.from), "to": .string(d.to), "finals": .number(Double(d.finals)), "speech_s": num(d.seconds)])
    }

    func decisionFailed(to lang: String, at t: TimeInterval) { put("lang_switch_failed", at: t, ["to": .string(lang)]) }

    /// What an engine said about itself. It comes from any thread, also before the run has a key (then it waits for `start`).
    func status(_ s: ListenStatus, wall: Double = Date().timeIntervalSince1970) {
        let wall0 = state.withLock { st -> Double in
            if st.wall0 == 0 { st.early.append((s, wall)) }
            return st.wall0
        }
        guard wall0 > 0 else { return }
        var o = JSONValue.decodeObject(s.jsonLine) ?? [:]
        o["type"] = nil
        put("status", at: wall - wall0, o)
        guard s.state.hasPrefix("engine_") else { return }
        var e: Line = ["t": num(wall), "run": .string(RunKey.of(wall0)), "ev": .string("engine"), "state": .string(s.state)]
        if let x = s.engine { e["engine"] = .string(x) }
        if let x = s.channel { e["channel"] = .string(x.rawValue) }
        if let x = s.loadSec { e["load_s"] = num(x) }
        if let x = s.switchAtSec { e["switch_at_s"] = num(x) }
        enqueue(e, to: writeEvent)
    }

    /// Writes what is still waiting. A disk that hangs is not waited for longer than `seconds`.
    func close(within seconds: Double = 1) {
        putTicks()
        if let (t0, l) = state.withLock({ s -> (Double, [(remote: Double?, me: Double?)])? in
            defer { s.levelStart = nil }
            return s.levelStart.map { ($0, s.levels) }
        }) { putLevels(t0, l) }
        state.withLock { $0.closed = true }
        let done = DispatchGroup()
        done.enter()
        queue.async { done.leave() }
        _ = done.wait(timeout: .now() + seconds)
    }

    // MARK: writing

    private func num(_ x: Double) -> JSONValue { x.isFinite ? .number(Text.ms(x)) : .null }

    private func putTicks() {
        let batch = state.withLock { s -> (Double, [(ms: Double, db: Double?)]) in
            defer { s.ticks = [] }
            return (s.tickStart, s.ticks)
        }
        guard !batch.1.isEmpty else { return }
        send("tick", at: batch.0, ["ms": .array(batch.1.map { .number($0.ms) }), "db": .array(batch.1.map { $0.db.map(num) ?? .null })])
    }

    private func putLevels(_ t0: Double, _ l: [(remote: Double?, me: Double?)]) {
        var o: Line = ["remote": .array(l.map { $0.remote.map { .number($0) } ?? .null })]
        if l.contains(where: { $0.me != nil }) { o["me"] = .array(l.map { $0.me.map { .number($0) } ?? .null }) }
        send("level", at: t0, o)
    }

    /// The ticks before this line go first: the replay reads the file from top to bottom.
    private func put(_ ev: String, at t: TimeInterval, _ fields: Line) {
        putTicks()
        send(ev, at: t, fields)
    }

    private func send(_ ev: String, at t: TimeInterval, _ fields: Line) {
        var o = fields
        o["ev"] = .string(ev)
        o["t"] = num(t)
        o["run"] = .string(RunKey.of(state.withLock { $0.wall0 }))
        enqueue(o, to: write)
    }

    private func enqueue(_ o: Line, to write: @escaping @Sendable (Data) -> Bool) {
        let ok = state.withLock { s -> Bool? in
            if s.closed { return nil }
            if s.waiting >= Self.maxWaiting { return false }
            s.waiting += 1
            return true
        }
        guard let ok else { return }
        guard ok else { lost("the disk is too slow"); return }
        queue.async { [self] in
            let enc = JSONEncoder()
            enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let written = (try? enc.encode(JSONValue.object(o))).map { write($0 + Data("\n".utf8)) } ?? false
            state.withLock { $0.waiting -= 1 }
            if !written { lost("a line could not be written") }
        }
    }

    private func lost(_ why: String) {
        let first = state.withLock { s -> Bool in
            s.dropped += 1
            defer { s.saidLost = true }
            return !s.saidLost
        }
        if first { say("the recognition log is not complete (\(why)); the call is not affected") }
    }

    /// Lines that never reached the file.
    var dropped: Int { state.withLock { $0.dropped } }
}

/// A file that only grows, also while another process appends to it. Used on one queue.
private final class AppendFile: @unchecked Sendable {
    private let path: String
    private var fd: Int32 = -1
    /// The last write stopped in the middle of a line (a full disk): the next line starts on a line of its own.
    private var torn = false
    init(_ url: URL) { path = url.path }
    deinit { if fd >= 0 { Darwin.close(fd) } }

    func append(_ line: Data) -> Bool {
        if fd < 0 { fd = Darwin.open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600) }
        guard fd >= 0 else { return false }
        let data = torn ? Data("\n".utf8) + line : line
        let n = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        if n > 0 { torn = n < data.count }
        return n == data.count
    }
}

extension TurnConfig {
    /// The settings as the log has them: without names.
    var logged: [String: JSONValue] {
        var o = (try? JSONEncoder().encode(self)).flatMap { JSONValue.decodeObject(String(decoding: $0, as: UTF8.self)) } ?? [:]
        for k in ["ownerName", "ownerAliases", "otherNames"] { o[k] = nil }
        return o
    }

    /// `logged` back again. A setting the log does not know yet keeps its default.
    init(logged: [String: JSONValue]) {
        self = TurnConfig(ownerName: "")
        let all = self.logged.merging(logged) { $1 }.merging(["ownerName": "", "ownerAliases": .array([]), "otherNames": .array([])]) { $1 }
        if let d = try? JSONEncoder().encode(JSONValue.object(all)), let c = try? JSONDecoder().decode(TurnConfig.self, from: d) { self = c }
    }
}
