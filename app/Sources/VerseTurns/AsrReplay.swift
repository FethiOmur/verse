import Foundation
import VerseSpeech

/// Runs the turn engine again on what an `asr.jsonl` (`AsrLog`) recorded, in virtual time: no recognizer, no brain, no waiting. With the
/// same engine and settings the turns are the ones of the call; after a change to the engine they show what the change does to that call.
public enum AsrReplay {
    /// A turn the replay closed. Times are run times in seconds.
    public struct Turn: Sendable, Equatable {
        public var id: String
        public var speaker: Speaker
        public var kind: TurnKind
        /// The turn's first word began, its last word ended.
        public var start: Double
        public var end: Double
        public var closedAt: Double
        /// `TurnCloseReason`, or `cap`.
        public var closedBy: String
        public var continues: String?
        public var text: String
    }

    /// One recording of the file (every Start of a session appends its own).
    public struct Run: Sendable {
        public var key: String
        public var turns: [Turn] = []
        /// The turns the call itself closed, as logged (without text).
        public var logged: [Turn] = []
        /// Lines that could not be read.
        public var unreadable = 0
    }

    public struct Stats: Sendable, Equatable {
        public var turns = 0
        public var byReason: [String: Int] = [:]
        /// Seconds between the last word of a turn of the other side and the first word of their next one.
        public var gapMedian: Double?
        public var gapP90: Double?
        /// Turns of the other side that began within 1.5 s of the end of the one before: often one sentence cut in two.
        public var continued = 0
        /// Seconds from the last word of such a turn until it was closed.
        public var waitMedian: Double?
        public var waitP90: Double?
    }

    public struct Label: Sendable, Equatable {
        public var session: String
        public var turn: String
        public var label: String
        public var replyWanted: String
    }

    public enum Problem: Error, CustomStringConvertible {
        case noRun(String), badLabels(String)
        public var description: String {
            switch self {
            case .noRun(let p): return "no recording in \(p)"
            case .badLabels(let why): return "labels: \(why)"
            }
        }
    }

    // MARK: replay

    /// The names of the session next to the file are used for the texts, as in the call, when they are there.
    public static func run(file: URL) async throws -> [Run] {
        let text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        let material = try? CallMaterial.load(sessionDir: file.deletingLastPathComponent(), meFacts: nil, type: nil)
        let runs = await run(lines: text.split(separator: "\n").map(String.init),
                             material: material ?? CallMaterial(bank: .empty, facts: .empty, names: (.empty, .empty)))
        guard !runs.isEmpty else { throw Problem.noRun(file.path) }
        return runs
    }

    static func run(lines: [String], material: CallMaterial) async -> [Run] {
        var runs: [Run] = []
        var engine: TurnEngine?
        for line in lines {
            guard let o = JSONValue.decodeObject(line), let key = o[string: "run"], let t = o[double: "t"] else {
                if !runs.isEmpty { runs[runs.count - 1].unreadable += 1 }
                continue
            }
            if o[string: "ev"] == "start" {
                guard case .object(let config)? = o["config"] else { continue }
                engine = TurnEngine(config: TurnConfig(logged: config), material: material)
                runs.append(Run(key: key))
                continue
            }
            guard let engine, runs.last?.key == key else { continue }
            var out: [TurnEngine.Timed] = []
            switch o[string: "ev"] {
            case "result":
                guard let ch = o[string: "ch"].flatMap(Channel.init(rawValue:)), let text = o[string: "text"], let final = o[bool: "final"],
                      let a0 = o[double: "a0"], let a1 = o[double: "a1"] else { runs[runs.count - 1].unreadable += 1; continue }
                out = await engine.ingestTimed(TranscriptEvent(channel: ch, text: text, isFinal: final, audioStart: a0, audioEnd: a1, emittedAt: t,
                                                               lang: o[string: "lang"] ?? "en", confidence: o[double: "conf"], engine: o[string: "engine"], added: o[string: "added"]))
            case "tick":
                guard case .array(let ms)? = o["ms"], case .array(let db)? = o["db"], ms.count == db.count else { runs[runs.count - 1].unreadable += 1; continue }
                for (m, d) in zip(ms, db) { out += await engine.noteRemoteLevel(d.double, at: t + (m.double ?? 0) / 1000) }
            case "flush":
                out = await engine.flush(at: t)
            case "listen":
                let route = o[string: "route"].flatMap(AudioRoute.init(rawValue:)) ?? .meeting
                await engine.reconfigure(lang: o[string: "lang"], roomMode: route == .room, roomAuto: o[string: "room_auto"].flatMap(RoomAuto.init(rawValue:)),
                                         emitMePartials: o[bool: "me_partials"])
            case "turn":
                if let turn = logged(o, at: t) { runs[runs.count - 1].logged.append(turn) }
            default: continue
            }
            for t in out {
                if let closed = turn(t) { runs[runs.count - 1].turns.append(closed) }
                if case .turnAmend(let id, let text) = t.event, let i = runs[runs.count - 1].turns.lastIndex(where: { $0.id == id }) {
                    runs[runs.count - 1].turns[i].text = text
                }
            }
        }
        return runs
    }

    private static func turn(_ t: TurnEngine.Timed) -> Turn? {
        guard case .turn(let id, let speaker, let text, _, let audioEnd, let kind) = t.event else { return nil }
        let end = t.wordsEnd ?? audioEnd
        return Turn(id: id, speaker: speaker, kind: kind, start: t.wordsStart ?? end, end: end, closedAt: t.at, closedBy: t.loggedReason ?? "",
                    continues: t.continues, text: text)
    }

    private static func logged(_ o: [String: JSONValue], at t: Double) -> Turn? {
        guard let id = o[string: "turn_id"], let speaker = o[string: "speaker"].flatMap(Speaker.init(rawValue:)),
              let kind = o[string: "kind"].flatMap(TurnKind.init(rawValue:)), let a0 = o[double: "a0"], let a1 = o[double: "a1"] else { return nil }
        return Turn(id: id, speaker: speaker, kind: kind, start: a0, end: a1, closedAt: t, closedBy: o[string: "closed_by"] ?? "",
                    continues: o[string: "continues"], text: "")
    }

    // MARK: statistics

    public static func stats(_ turns: [Turn]) -> Stats {
        var s = Stats(turns: turns.count)
        for t in turns { s.byReason[t.closedBy, default: 0] += 1 }
        let theirs = turns.filter { $0.speaker != .me }
        let gaps = zip(theirs, theirs.dropFirst()).map { max(0, $1.start - $0.end) }
        s.gapMedian = percentile(gaps, 0.5)
        s.gapP90 = percentile(gaps, 0.9)
        s.continued = gaps.filter { $0 < 1.5 }.count
        let waits = theirs.map { $0.closedAt - $0.end }
        s.waitMedian = percentile(waits, 0.5)
        s.waitP90 = percentile(waits, 0.9)
        return s
    }

    /// The smallest value that at least the share `p` of the values does not exceed.
    static func percentile(_ xs: [Double], _ p: Double) -> Double? {
        guard !xs.isEmpty else { return nil }
        let s = xs.sorted()
        return s[min(s.count - 1, max(0, Int((p * Double(s.count)).rounded(.up)) - 1))]
    }

    // MARK: labels

    /// Reads a CSV with the columns session, turn, label and reply_wanted, in any order; quoted fields may hold commas.
    public static func labels(csv: String) throws -> [Label] {
        let rows = csv.split(whereSeparator: \.isNewline).map { fields(String($0)) }
        guard let head = rows.first?.map({ $0.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF} ")).lowercased() }) else { throw Problem.badLabels("the file is empty") }
        let at = try ["session", "turn", "label", "reply_wanted"].map { name in
            guard let i = head.firstIndex(of: name) else { throw Problem.badLabels("no column \(name)") }
            return i
        }
        return rows.dropFirst().map { r in
            let v = at.map { $0 < r.count ? r[$0].trimmingCharacters(in: .whitespaces) : "" }
            return Label(session: v[0], turn: v[1], label: v[2], replyWanted: v[3])
        }
    }

    private static func fields(_ line: String) -> [String] {
        var out = [""], quoted = false
        var rest = line[...]
        while let c = rest.popFirst() {
            if c == "\"" {
                if quoted, rest.first == "\"" { out[out.count - 1].append(c); rest.removeFirst() } else { quoted.toggle() }
            } else if c == ",", !quoted {
                out.append("")
            } else {
                out[out.count - 1].append(c)
            }
        }
        return out
    }

    /// The labels of this recording: those that name its run key, or the session folder when the folder holds one recording only (turn ids
    /// start again with every recording).
    public static func labels(_ all: [Label], for run: Run, session: String, runsInFile: Int) -> [Label] {
        all.filter { $0.session == run.key || (runsInFile == 1 && $0.session == session) }
    }

    // MARK: report

    /// What `verse-run --replay-asr` prints.
    public static func report(_ runs: [Run], session: String, labels all: [Label]? = nil) -> String {
        var out: [String] = []
        var joined = 0
        for run in runs {
            out.append("run \(run.key)" + (run.unreadable > 0 ? " (\(run.unreadable) lines could not be read)" : ""))
            out.append(row(["turn", "who", "kind", "start", "end", "closed", "by", "goes on", "text"]))
            for t in run.turns {
                out.append(row([t.id, t.speaker.rawValue, t.kind.rawValue, s2(t.start), s2(t.end), s2(t.closedAt), t.closedBy, t.continues ?? "-", t.text]))
            }
            let s = stats(run.turns)
            out.append("turns: \(s.turns) (" + s.byReason.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ") + ")")
            out.append("gap between their turns: median \(s2(s.gapMedian)) s, p90 \(s2(s.gapP90)) s; continued within 1.5 s: \(s.continued)")
            out.append("last word to close: median \(s2(s.waitMedian)) s, p90 \(s2(s.waitP90)) s")
            if let all {
                let mine = labels(all, for: run, session: session, runsInFile: runs.count)
                joined += mine.count
                out += table(mine, run.turns)
            }
            out.append("")
        }
        if let all, joined < all.count { out.append("\(all.count - joined) labels belong to no recording in this file") }
        return out.joined(separator: "\n")
    }

    private static func table(_ labels: [Label], _ turns: [Turn]) -> [String] {
        let byID = Dictionary(turns.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out = ["labels:", row(["turn", "label", "reply", "kind", "by", "goes on"])]
        var sums: [String: (n: Int, questions: Int, missing: Int)] = [:]
        for l in labels {
            let t = byID[l.turn]
            out.append(row([l.turn, l.label, l.replyWanted, t?.kind.rawValue ?? "no such turn", t?.closedBy ?? "-", t?.continues ?? "-"]))
            var s = sums["\(l.label), reply \(l.replyWanted)"] ?? (0, 0, 0)
            s.n += 1
            if t?.kind == .question { s.questions += 1 }
            if t == nil { s.missing += 1 }
            sums["\(l.label), reply \(l.replyWanted)"] = s
        }
        for (k, s) in sums.sorted(by: { $0.key < $1.key }) {
            out.append("\(k): \(s.n) turns, \(s.questions) taken for a question" + (s.missing > 0 ? ", \(s.missing) not in the replay" : ""))
        }
        return out
    }

    private static func row(_ c: [String]) -> String { c.joined(separator: "\t") }
    private static func s2(_ x: Double?) -> String { x.map { String(format: "%.2f", $0) } ?? "-" }
}
