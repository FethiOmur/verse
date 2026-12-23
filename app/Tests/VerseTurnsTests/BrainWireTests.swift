import Darwin
import Foundation
import os
import VerseSpeech
import VerseTurns
import XCTest

/// Lines collected from an AsyncStream in the background, with their arrival time.
final class LineCollector: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var items: [(t: Date, line: String)] = []
    private var task: Task<Void, Never>?

    init(_ stream: AsyncStream<String>) {
        task = Task { [weak self] in
            for await l in stream { self?.lock.withLockUnchecked { self?.items.append((Date(), l)) } }
        }
    }

    var all: [(t: Date, line: String)] { lock.withLockUnchecked { items } }

    func json() -> [[String: Any]] {
        all.compactMap { (try? JSONSerialization.jsonObject(with: Data($0.line.utf8))) as? [String: Any] }
    }

    func waitFor(timeout: TimeInterval, _ predicate: ([String: Any]) -> Bool) async -> [String: Any]? {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if let hit = json().first(where: predicate) { return hit }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    func cancel() { task?.cancel() }
}

func processIsGone(_ pid: Int32) -> Bool {
    // kill(pid, 0) fails with ESRCH once the process is gone (a zombie we still own would still answer, but
    // Foundation reaps its children).
    kill(pid, 0) != 0 && errno == ESRCH
}

final class BrainWireTests: XCTestCase {

    /// Every event the engine produces for the brain parses with the brain's own `parse_line`; chips are not brain
    /// messages and are rejected.
    func testWireFormat() throws {
        let events: [OutboundEvent] = [
            .partial(turnID: "r1", speaker: .remote, text: "Can you walk me through \"Lantern\" — übung", cue: true, tAudioEnd: 12.346),
            .turn(turnID: "r1", speaker: .remote, text: "Can you walk me through it", addressee: .me, tAudioEnd: 13.0, kind: .question),
            .turn(turnID: "m1", speaker: .me, text: "Sure", addressee: .unknown, tAudioEnd: 14.2),
            .turn(turnID: "r2", speaker: .remote, text: "Marco, can you", addressee: .other, tAudioEnd: 15, kind: .fragment),
            .bankHit(turnID: "r1", bankID: "b004", score: 0.712),
        ]
        var lines = events.map { $0.jsonLine() }
        lines.append(BrainCommand.start(sessionDir: "/tmp/x y", lang: "en").jsonLine())
        lines.append(BrainCommand.summarize.jsonLine())
        lines.append(BrainCommand.stop.jsonLine())
        let chip = OutboundEvent.chip(turnID: "r1", kind: "number", text: "42K", sourceRef: "prep:L9", factID: "f001")
        lines.append(chip.jsonLine())

        let script = """
        import sys, json
        from verse_brain.runtime.protocol import parse_line
        out = []
        for line in sys.stdin:
            try:
                m = parse_line(line)
                out.append({"ok": True, "msg": m})
            except ValueError as e:
                out.append({"ok": False, "err": str(e)})
        print(json.dumps(out))
        """
        let result = try runBrainPython(script, stdin: lines.joined(separator: "\n") + "\n")
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.utf8)) as? [[String: Any]], result)
        XCTAssertEqual(parsed.count, lines.count)
        for (i, p) in parsed.enumerated().dropLast() {
            XCTAssertEqual(p["ok"] as? Bool, true, "line \(i) rejected: \(lines[i]) -> \(p)")
        }
        XCTAssertEqual(parsed.last?["ok"] as? Bool, false, "chip must not be accepted as a brain message")

        // Exact field names and types, as the plan's protocol lists them.
        let msgs = parsed.dropLast().compactMap { $0["msg"] as? [String: Any] }
        XCTAssertEqual(Set(msgs[0].keys), ["type", "turn_id", "speaker", "text", "cue", "t_audio_end"])
        XCTAssertEqual(msgs[0]["cue"] as? Bool, true)
        XCTAssertEqual(msgs[0]["t_audio_end"] as? Double, 12.346)
        XCTAssertEqual(msgs[0]["text"] as? String, "Can you walk me through \"Lantern\" — übung")
        // `kind` is an extra field for the brain's later use; `parse_line` passes unknown keys through.
        XCTAssertEqual(Set(msgs[1].keys), ["type", "turn_id", "speaker", "text", "addressee", "t_audio_end", "kind"])
        XCTAssertEqual(msgs[1]["addressee"] as? String, "me")
        XCTAssertEqual(msgs[1]["kind"] as? String, "question")
        XCTAssertEqual(msgs[2]["kind"] as? String, "statement")
        XCTAssertEqual(msgs[3]["kind"] as? String, "fragment")
        XCTAssertEqual(msgs[2]["speaker"] as? String, "me")
        XCTAssertEqual(msgs[3]["addressee"] as? String, "other")
        XCTAssertEqual(Set(msgs[4].keys), ["type", "turn_id", "bank_id", "score"])
        XCTAssertEqual(msgs[4]["bank_id"] as? String, "b004")
        XCTAssertEqual(msgs[5]["type"] as? String, "start")
        XCTAssertEqual(msgs[5]["session_dir"] as? String, "/tmp/x y")
        XCTAssertEqual(msgs[6]["action"] as? String, "summarize")
        XCTAssertEqual(msgs[7]["action"] as? String, "stop")
        // and they round-trip through Codable
        for e in events { XCTAssertEqual(try JSONDecoder().decode(OutboundEvent.self, from: Data(e.jsonLine().utf8)), e) }
        XCTAssertTrue(events.allSatisfy(\.isForBrain))
        XCTAssertFalse(chip.isForBrain)
    }

    /// `ack` is on the line only for a pure acknowledgement, live and in a restarted brain's history, and the brain reads the line.
    func testAckOnTheWire() throws {
        func turn(_ text: String, _ kind: TurnKind) -> OutboundEvent {
            .turn(turnID: "r1", speaker: .remote, text: text, addressee: .unknown, tAudioEnd: 2, kind: kind)
        }
        let rows: [(OutboundEvent, String, Bool)] = [
            (turn("Yeah, okay", .fragment), "en", true), (turn("Tamam, anladım", .fragment), "tr", true),
            (turn("Yes", .statement), "en", false),          // the answer to the owner's question
            (turn("And we", .fragment), "en", false), (turn("What is the plan", .question), "en", false),
        ]
        for (e, lang, ack) in rows {
            let line = e.jsonLine(lang: lang)
            let o = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            XCTAssertEqual(o["ack"] as? Bool, ack ? true : nil, line)
            XCTAssertEqual(OutboundEvent.decodeLenient(line), e)
            let history = BrainCommand.history([try XCTUnwrap(HistoryTurn(e, lang: lang))]).jsonLine()
            XCTAssertEqual(history.contains(#""ack":true"#), ack, history)
        }
        let script = "import sys\nfrom verse_brain.runtime.protocol import parse_line\nprint(parse_line(sys.stdin.readline())['ack'])"
        let read = try runBrainPython(script, stdin: rows[0].0.jsonLine(lang: "en") + "\n")
        XCTAssertEqual(read.trimmingCharacters(in: .whitespacesAndNewlines), "True")
    }

    /// Both sides have the same protocol number, and the brain reads the run key and logs every field of a `shown` line.
    func testProtocolNumberRunKeyAndShownFitTheBrain() throws {
        XCTAssertEqual(RunKey.of(1_767_000_000.25), "1767000000.250")
        XCTAssertEqual(RunKey.of(1_767_000_000), "1767000000.000")
        // The transcript holds the rounded time, and its key is the one of the raw time: here printf alone would round down.
        let raw = 1_767_000_000.0625
        XCTAssertEqual(RunKey.of(raw), "1767000000.063")
        XCTAssertEqual(RunKey.of((raw * 1000).rounded() / 1000), RunKey.of(raw))
        let full = BrainCommand.shown(ShownCard(cardID: "f0012", turnID: "r7", reason: .released, words: 41, points: 2, bodyHeight: 212.5,
                                                msSinceTurnEnd: 1800, meActive: true, sayWordsSaid: 9, msSinceRead: 350, readingLine: "point1"))
        let short = BrainCommand.shown(ShownCard(cardID: "f0012", turnID: "r7", reason: .closed, words: 0, points: 0, bodyHeight: 0))
        let start = BrainCommand.start(sessionDir: "/tmp/x", lang: "en", run: RunKey.of(1_767_000_000.25))
        let script = """
        import sys, json
        from verse_brain.runtime.events import run_key
        from verse_brain.runtime.protocol import PROTOCOL, parse_line, shown_fields
        start, run, *shown = [parse_line(l) for l in sys.stdin]
        print(json.dumps([start["protocol"] == PROTOCOL, run_key(start["run"]) == run_key(run["run"]) == "1767000000.250",
                          *[sorted(set(m) - set(shown_fields(m))) for m in shown]]))
        """
        let lines = [start, .run(RunKey.of(1_767_000_000.25)), full, short].map { $0.jsonLine() }
        let read = try runBrainPython(script, stdin: lines.joined(separator: "\n") + "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(read, #"[true, true, ["type"], ["type"]]"#)
        XCTAssertFalse(short.jsonLine().contains("ms_since_read"))
    }

    /// What the app sends keeps the rules of `protocol/messages.json`: every field is one of the message, with its type and one of its
    /// values, and what a message or its case needs is there.
    func testWhatTheAppSendsFollowsTheContract() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../protocol/messages.json").standardizedFileURL
        let spec = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let messages = try XCTUnwrap(spec["messages"] as? [String: [String: Any]])
        XCTAssertEqual(spec["protocol"] as? Int, BrainCommand.protocolNumber)

        func problems(_ line: String) throws -> [String] {
            let o = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            let type = o["type"] as? String ?? ""
            guard let m = messages[type], let fields = m["fields"] as? [String: [String: Any]] else { return ["no message \(type)"] }
            var out: [String] = m["from"] as? String == "app" ? [] : ["\(type) is not the app's"]
            for (name, value) in o {
                guard let f = fields[name] else { out.append("\(type).\(name) is unknown"); continue }
                let fits: Bool
                switch f["type"] as? String {
                case "string": fits = value is String
                case "bool": fits = CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID()
                case "int": fits = (value as? Double).map { $0 == $0.rounded() } ?? false
                case "number": fits = value is Double
                case "object": fits = value is [String: Any]
                default: fits = false
                }
                if !fits { out.append("\(type).\(name) has another type") }
                if let values = f["values"] as? [String], let v = value as? String, !values.contains(v) { out.append("\(type).\(name) is \(v)") }
            }
            var needed = fields.filter { $0.value["required"] as? Bool == true }.map(\.key)
            if let by = m["by"] as? String, let v = o[by] as? String {
                guard let c = (m["cases"] as? [String: [String: Any]])?[v] else { return out + ["\(type) \(v) is unknown"] }
                let needs = c["needs"] as? [String] ?? [], may = c["may"] as? [String] ?? []
                out += o.keys.filter { !needed.contains($0) && !needs.contains($0) && !may.contains($0) }.map { "\(type) \(v) has \($0)" }
                needed += needs
            }
            return out + needed.filter { o[$0] == nil }.map { "\(type) lacks \($0)" }
        }

        let me = MeProfilePaths(core: "/tmp/me.md", library: "/tmp/l", facts: "/tmp/f")
        let reasons: [ShownCard.Reason] = [.new, .released, .closed, .status, .folded, .reopened]
        var sent: [BrainCommand] = [
            .start(sessionDir: "/tmp/x", lang: "en"),
            .start(sessionDir: "/tmp/x", lang: "en", follow: true, mode: .unprepared, route: .room, me: me, roomAuto: .questions, langAuto: true, langHint: "it",
                   run: RunKey.of(1), answerRoute: .single),
            .run(RunKey.of(1)), .stop, .summarize, .cardNow, .setLanguage("tr"), .setLanguageAuto(false), .setRoute(.room, roomAuto: .off, follow: false),
            .regenerate(turn: "r1"), .regenerate(turn: "r1", question: "Why?", lang: "it", reset: true, avoid: "So."),
            .cardMark(card: "k1", mark: "bad", turn: "r1", question: "Why?"), .cardMark(card: "k1", mark: "cleared"),
        ]
        sent += AnswerRoute.allCases.map { .setAnswerRoute($0) } + CallType.allCases.map { .setCallType($0) }
        sent += reasons.map { .shown(ShownCard(cardID: "k1", turnID: "r1", reason: $0, words: 12, points: 2, bodyHeight: 210.5, msSinceTurnEnd: 900,
                                               msSinceRead: 40, readingLine: "point3")) }
        for c in sent { XCTAssertEqual(try problems(c.jsonLine()), [], c.jsonLine()) }
        let turn = OutboundEvent.turn(turnID: "r1", speaker: .remote, text: "Yeah, okay", addressee: .unknown, tAudioEnd: 2, kind: .fragment)
        XCTAssertEqual(try problems(turn.jsonLine(lang: "en")), [])
        let amended = OutboundEvent.turnAmend(turnID: "r1", text: "How did you test it?")
        XCTAssertEqual(try problems(amended.jsonLine(lang: "en")), [])
        XCTAssertTrue(amended.isForBrain)
        XCTAssertEqual(OutboundEvent.decodeLenient(amended.jsonLine()), amended)
        XCTAssertEqual(try problems(#"{"type":"control","action":"answer_route","answer_route":"both","lang":"en"}"#).count, 2, "the check itself finds faults")
    }

    /// Follow my answer: `start` carries the flag (always explicit), and a `me` partial is a line the brain accepts.
    func testStartFlagAndMePartialAreBrainMessages() throws {
        let on = BrainCommand.start(sessionDir: "/tmp/x", lang: "en", follow: true).jsonLine()
        let off = BrainCommand.start(sessionDir: "/tmp/x", lang: "en").jsonLine()
        let mePartial = OutboundEvent.partial(turnID: "m1", speaker: .me, text: "so for the other project", cue: false, tAudioEnd: 21.5).jsonLine()
        let script = """
        import sys, json
        from verse_brain.runtime.protocol import parse_line
        print(json.dumps([parse_line(l) for l in sys.stdin]))
        """
        let result = try runBrainPython(script, stdin: [on, off, mePartial].joined(separator: "\n") + "\n")
        let msgs = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.utf8)) as? [[String: Any]], result)
        XCTAssertEqual(msgs[0]["follow"] as? Bool, true)
        XCTAssertEqual(msgs[1]["follow"] as? Bool, false, "default is explicit false, not absent")
        XCTAssertEqual(Set(msgs[2].keys), ["type", "turn_id", "speaker", "text", "cue", "t_audio_end"])
        XCTAssertEqual(msgs[2]["speaker"] as? String, "me")
    }

    /// The brain (canned replies, no network) really takes our lines and answers: start -> ready -> turn -> F deltas.
    func testBrainFakeRoundTripAndShutdown() async throws {
        let s = try TempSession()
        defer { s.delete() }
        let brain = try BrainProcess(brainDir: try brainDir(), extraArgs: ["--fake"])
        try brain.start()
        let pid = brain.pid
        let lines = LineCollector(brain.lines)
        defer { lines.cancel() }

        brain.send(BrainCommand.start(sessionDir: s.dir.path, lang: "en").jsonLine())
        let ready = await lines.waitFor(timeout: 15) { $0["type"] as? String == "status" && $0["state"] as? String == "ready" }
        XCTAssertNotNil(ready, "brain never reported ready: \(lines.all.map(\.line))")

        brain.send(OutboundEvent.partial(turnID: "r1", speaker: .remote, text: "what did the pilot achieve", cue: true, tAudioEnd: 1).jsonLine())
        brain.send(OutboundEvent.turn(turnID: "r1", speaker: .remote, text: "what did the pilot achieve", addressee: .me, tAudioEnd: 1, kind: .question).jsonLine())
        let delta = await lines.waitFor(timeout: 5) { $0["type"] as? String == "delta" && $0["turn_id"] as? String == "r1" }
        XCTAssertNotNil(delta, "no delta for r1: \(lines.all.map(\.line))")
        XCTAssertTrue(["S", "F"].contains(delta?["tier"] as? String ?? ""))

        await brain.shutdown()
        XCTAssertTrue(processIsGone(pid), "brain process \(pid) still alive after shutdown")
    }

    /// `killAll()` (what the signal handler and the error paths call) ends the brain even when nobody asked it to stop.
    func testKillAllEndsBrain() async throws {
        let brain = try BrainProcess(brainDir: try brainDir(), extraArgs: ["--fake"])
        try brain.start()
        let pid = brain.pid
        XCTAssertTrue(brain.isRunning)
        BrainProcess.killAll()
        let end = Date().addingTimeInterval(3)
        while !processIsGone(pid), Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(processIsGone(pid), "brain process \(pid) survived killAll")
    }

    /// A write to a brain that already exited must not end this process with SIGPIPE (review H3): the pipe's write end
    /// is set to F_SETNOSIGPIPE, the write error is swallowed and later sends are no-ops. Without that the test runner
    /// itself dies with status 141 at the first `send`.
    func testSendToExitedBrainDoesNotRaiseSIGPIPE() async throws {
        // An unknown flag makes argparse exit at once (status 2) without reading stdin.
        let brain = try BrainProcess(brainDir: try brainDir(), extraArgs: ["--no-such-flag"])
        try brain.start()
        let end = Date().addingTimeInterval(10)
        while brain.isRunning, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(brain.isRunning, "the brain was expected to exit on a bad flag")
        for i in 0..<50 {
            brain.send(OutboundEvent.partial(turnID: "r\(i)", speaker: .remote, text: "still talking", cue: false, tAudioEnd: Double(i)).jsonLine())
        }
        await brain.shutdown()   // sends `stop` to the dead pipe as well
        XCTAssertFalse(brain.isRunning)
    }

    /// Review H1: only a missing/rejected key, no credit, an unreadable session folder, a dead brain or no answer end the run
    /// at start. A transient pre-warm failure (`ready` with `degraded`, `offline`, `rate_limited`) or an `internal` error
    /// does not.
    func testOnlyKeyCreditAndSessionErrorsAreFatalAtStart() {
        XCTAssertTrue(VerseRunner.fatalAtStart(state: nil, reason: nil), "timeout")
        XCTAssertTrue(VerseRunner.fatalAtStart(state: "exited", reason: nil))
        XCTAssertTrue(VerseRunner.fatalAtStart(state: "credit_exhausted", reason: "no_credit"))
        for r in ["no_api_key", "invalid_api_key", "bad_session", "protocol_mismatch"] { XCTAssertTrue(VerseRunner.fatalAtStart(state: "error", reason: r), r) }
        XCTAssertFalse(VerseRunner.fatalAtStart(state: "error", reason: nil), "an error without a fatal reason lets the call run")
        XCTAssertFalse(VerseRunner.fatalAtStart(state: "error", reason: "internal"))
        for s in ["ready", "offline", "rate_limited"] { XCTAssertFalse(VerseRunner.fatalAtStart(state: s, reason: nil), s) }
    }

    // MARK: helper

    private func runBrainPython(_ code: String, stdin: String) throws -> String {
        let dir = try brainDir()
        let p = Process()
        p.executableURL = dir.appendingPathComponent(".venv/bin/python")
        p.arguments = ["-c", code]
        p.currentDirectoryURL = dir      // `-c` puts the cwd on sys.path, so verse_brain imports
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        try p.run()
        inPipe.fileHandleForWriting.write(Data(stdin.utf8))
        try inPipe.fileHandleForWriting.close()
        let out = outPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        return String(decoding: out, as: UTF8.self)
    }
}
