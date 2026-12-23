import Foundation
import os
import VerseSpeech
@testable import VerseTurns
import XCTest

/// `asr.jsonl`: what recognition did in a call, and the turn engine run again on it.
final class AsrLogTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("verse-asrlog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private final class Said: Sendable {
        private let lines = OSAllocatedUnfairLock<[String]>(initialState: [])
        func add(_ s: String) { lines.withLock { $0.append(s) } }
        var all: [String] { lines.withLock { $0 } }
    }

    private func objects(_ url: URL) throws -> [[String: JSONValue]] {
        try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map { try XCTUnwrap(JSONValue.decodeObject(String($0)), String($0)) }
    }

    private func numbers(_ v: JSONValue?) -> [Double?] { if case .array(let a)? = v { return a.map(\.double) }; return [] }

    // MARK: a whole run

    /// The real runner on scripted recognizers, with a language switch in the middle: the replay of its log closes the same turns.
    func testTheReplayOfARunClosesTheSameTurnsForTheSameReasonsAtTheSameTimes() async throws {
        let session = try TempSession()
        defer { session.delete() }
        let rig = SwapRig()
        rig.scripts["en|meeting"] = [
            .remote: SwapScenario.utterance("how did you test the release", from: 0.3) + SwapScenario.utterance("we shipped it in may", from: 2.6)
                + SwapScenario.openScript().map { EngineResult(text: $0.text, isFinal: false, start: $0.start + 1.5, end: $0.end + 1.5) },
            .me: SwapScenario.utterance("with a small group of users first", from: 1.9)]
        rig.scripts["it|meeting"] = [.remote: SwapScenario.utterance("come avete provato la nuova versione", from: 0.6)]
        var o = RunOptions(sessionDir: session.dir)
        o.listenEnvironment = rig.environment()
        o.waitForBrainBeforeListening = true
        o.mode = .unprepared
        o.fakeBrain = true
        o.brainDir = try brainDir()
        o.seconds = 60
        o.drainSeconds = 1
        o.quietSeconds = 0.3
        o.stopGraceSeconds = 5
        let log = session.dir.appendingPathComponent("asr.jsonl")
        o.asrLogURL = log
        let rec = SinkRecorder()
        o.sink = rec.sink
        let runner = VerseRunner(options: o)
        let task = Task { await runner.run() }
        let t0 = Date()
        while !rec.all.contains(where: { if case .metric(let m) = $0 { return m[string: "stage"] == "session_t0" }; return false }) {
            if Date().timeIntervalSince(t0) > 60 { runner.requestStop(); _ = await task.value; throw XCTSkip("the brain never became ready") }
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .seconds(5.5))
        let swapped = await runner.switchListening(lang: "it")
        XCTAssertTrue(swapped)
        try await Task.sleep(for: .seconds(3.5))
        runner.requestStop()
        _ = await task.value

        let sent = rec.all.compactMap { e -> [String: JSONValue]? in if case .outbound(let o) = e, o.type == "turn" { return o }; return nil }
        XCTAssertGreaterThanOrEqual(sent.count, 4, "\(sent)")
        let runs = try await AsrReplay.run(file: log)
        XCTAssertEqual(runs.count, 1)
        let run = try XCTUnwrap(runs.first)
        XCTAssertEqual(run.unreadable, 0)
        XCTAssertEqual(run.turns.map(\.id), sent.map { $0[string: "turn_id"] ?? "" })
        XCTAssertEqual(run.turns.map(\.text), sent.map { $0[string: "text"] ?? "" })
        XCTAssertEqual(run.turns.map(\.id), run.logged.map(\.id))
        print("[replay] " + run.logged.map { "\($0.id) \($0.closedBy) \($0.closedAt)" }.joined(separator: ", "))
        XCTAssertTrue(run.logged.contains { $0.closedBy == "flush" }, "the switch cuts a sentence")
        XCTAssertEqual(run.turns.map(\.closedBy), run.logged.map(\.closedBy))
        for (a, b) in zip(run.turns, run.logged) { XCTAssertEqual(a.closedAt, b.closedAt, accuracy: Double(VerseRunner.tickMs) / 1000, a.id) }

        let lines = try objects(log)
        XCTAssertEqual(Set(lines.map { $0[string: "run"] }).count, 1)
        XCTAssertNotNil(lines.first?[string: "run"])
        XCTAssertTrue(lines.contains { $0[string: "ev"] == "result" && $0[string: "engine"] == "swap-fake" })
        XCTAssertTrue(lines.contains { $0[string: "ev"] == "listen" && $0[string: "lang"] == "it" })
        let levels = lines.filter { $0[string: "ev"] == "level" }
        XCTAssertGreaterThanOrEqual(levels.count, 6)
        XCTAssertTrue(levels.allSatisfy { (1...AsrLog.levelsPerLine).contains(numbers($0["remote"]).count) })
        XCTAssertTrue(levels.contains { numbers($0["me"]).contains(AsrLog.silence) })
        let mode = try FileManager.default.attributesOfItem(atPath: log.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    // MARK: the engine on its own

    /// Sound that never stops: the turn is closed by the cap. The log says so, the wire says `quiet`, and the replay agrees to the tick.
    func testACappedTurnIsLoggedAsCapAndSentAsQuietAndIsReplayed() async throws {
        let log = dir.appendingPathComponent("asr.jsonl")
        let asr = AsrLog(url: log, eventsURL: nil, say: { _ in })
        let config = TurnConfig(ownerName: "")
        let engine = TurnEngine(config: config, bank: .empty, facts: .empty)
        asr.start(wall0: 1000, config: config, route: .meeting, auto: false)
        var closed: [TurnEngine.Timed] = []
        func feed(_ from: Double, _ to: Double, _ db: (Int) -> Double) async {
            for i in Int(from / 0.03)..<Int(to / 0.03) {
                let t = Double(i) * 0.03 + 0.0004
                asr.tick(t, db: db(i))
                closed += await engine.noteRemoteLevel(db(i), at: t).filter { $0.closedBy != nil }
            }
        }
        await feed(0, 1) { _ in -60.4 }
        await feed(1, 2) { i in -30.2 - Double(i % 3) }
        let e = ev("we moved the whole thing to the new cluster", at: 2, start: 1)
        asr.result(e)
        closed += await engine.ingestTimed(e).filter { $0.closedBy != nil }
        await feed(2.02, 5) { i in -30.2 - Double(i % 3) }      // music, or a second voice the recognizer does not write
        for t in closed { asr.turn(t, lag: nil) }
        asr.close()

        XCTAssertEqual(closed.count, 1)
        XCTAssertEqual(closed.first?.byCap, true)
        XCTAssertEqual(VerseRunner.turnFields(try XCTUnwrap(closed.first))["closed_by"], .string("quiet"))
        let runs = try await AsrReplay.run(file: log)
        let run = try XCTUnwrap(runs.first)
        XCTAssertEqual(run.logged.map(\.closedBy), ["cap"])
        XCTAssertEqual(run.turns.map(\.closedBy), ["cap"])
        XCTAssertEqual(run.turns.first?.closedAt ?? 0, closed.first?.at ?? -1, accuracy: 0.03)
    }

    func testTheLagOfATurnCountsFromItsLastWord() async throws {
        let engine = TurnEngine(config: TurnConfig(ownerName: ""), bank: .empty, facts: .empty)
        for i in 0..<40 { _ = await engine.noteRemoteLevel(i < 34 ? -30 : -60, at: Double(i) * 0.05) }     // sound until 1.65
        _ = await engine.ingestTimed(ev("we shipped it in may", at: 2, final: true, start: 0.2, end: 1.2))
        var closed: [TurnEngine.Timed] = []
        for i in 41..<80 { closed += await engine.noteRemoteLevel(-60, at: Double(i) * 0.05) }
        let turn = try XCTUnwrap(closed.first { $0.closedBy == .quiet })
        guard case .turn(_, _, _, _, let soundEnd, _) = turn.event else { return XCTFail("no turn") }
        XCTAssertGreaterThan(soundEnd, 1.5, "the sound went on after the last word")
        XCTAssertEqual(try XCTUnwrap(VerseRunner.turnFields(turn, now: 6.2)["lag_s"]?.double), 5.0, accuracy: 0.001)
    }

    func testTheLoggedSettingsComeBackAndUnknownOnesKeepTheirDefault() {
        var c = TurnConfig(ownerName: "Avery", plainEndpointMs: 733)
        c.capWaitsForSpeech = true
        XCTAssertNil(c.logged["ownerName"])
        let back = TurnConfig(logged: c.logged.filter { $0.key != "minTurnWords" })
        XCTAssertEqual(back.plainEndpointMs, 733)
        XCTAssertTrue(back.capWaitsForSpeech)
        XCTAssertEqual(back.minTurnWords, TurnConfig(ownerName: "").minTurnWords)
    }

    // MARK: lines

    func testLevelsAreWholeDecibelsEvery50MsOneLinePerSecond() throws {
        let log = dir.appendingPathComponent("asr.jsonl")
        let asr = AsrLog(url: log, eventsURL: nil, say: { _ in })
        asr.start(wall0: 1000, config: TurnConfig(ownerName: ""), route: .meeting, auto: false)
        for i in 0..<50 where i != 7 { asr.level(Double(i) * 0.05, remote: -31.4, me: i < 20 ? nil : -48.6, hasMe: true) }
        asr.close()
        let levels = try objects(log).filter { $0[string: "ev"] == "level" }
        XCTAssertEqual(levels.map { $0[double: "t"] ?? -1 }, [0, 1, 2])
        XCTAssertEqual(levels.map { numbers($0["remote"]).count }, [20, 20, 10])
        XCTAssertEqual(numbers(levels[0]["remote"])[6], -31)
        XCTAssertNil(numbers(levels[0]["remote"])[7], "a moment nobody measured is not silence")
        XCTAssertEqual(numbers(levels[0]["me"])[0], AsrLog.silence)
        XCTAssertEqual(numbers(levels[1]["me"])[0], -49)
    }

    /// An engine reports while the run has no key yet, and later: both are logged, and `events.jsonl` keeps what the brain wrote.
    func testEngineStatesGoToBothLogsAlsoFromBeforeTheRunHadAKey() throws {
        let log = dir.appendingPathComponent("asr.jsonl"), events = dir.appendingPathComponent("events.jsonl")
        try Data("{\"ev\":\"card\"}\n".utf8).write(to: events)
        let asr = AsrLog(url: log, eventsURL: events, say: { _ in })
        asr.status(ListenStatus(state: "engine_ready", channel: .remote, engine: "local", loadSec: 2.5), wall: 998)
        asr.start(wall0: 1000, config: TurnConfig(ownerName: ""), route: .meeting, auto: false)
        asr.status(ListenStatus(state: "engine_switch", channel: .remote, engine: "local", from: "system", switchAtSec: 4.25), wall: 1005)
        asr.status(ListenStatus(state: "transcription_behind", channel: .remote, lagSec: 4), wall: 1006)
        asr.close()
        let status = try objects(log).filter { $0[string: "ev"] == "status" }
        XCTAssertEqual(status.map { $0[string: "state"] }, ["engine_ready", "engine_switch", "transcription_behind"])
        XCTAssertEqual(status.map { $0[double: "t"] }, [-2, 5, 6])
        let lines = try objects(events)
        XCTAssertEqual(lines.map { $0[string: "ev"] }, ["card", "engine", "engine"])
        XCTAssertEqual(lines[1][double: "load_s"], 2.5)
        XCTAssertEqual(lines[2][double: "switch_at_s"], 4.25)
        XCTAssertEqual(lines[2][string: "run"], "1000.000")
        XCTAssertEqual(lines[2][double: "t"], 1005)
    }

    func testAVoteAboutTheLanguageIsLoggedWithItsScoresAndWithoutText() throws {
        let log = dir.appendingPathComponent("asr.jsonl")
        let asr = AsrLog(url: log, eventsURL: nil, say: { _ in })
        asr.start(wall0: 1000, config: TurnConfig(ownerName: ""), route: .meeting, auto: true)
        var d = AutoLanguageDetector(current: "en", auto: true)
        for i in 0..<2 {
            let t = Double(i) * 4
            d.note(LangFinal(channel: .remote, lang: "en", text: "allora adesso parliamo del progetto che avete fatto insieme", start: t, end: t + 3, confidence: 0.9))
            let decided = d.advance(to: t + 3.5)
            for v in d.takeVotes() { asr.vote(v) }
            if let decided { asr.decision(decided, at: t + 3.5) }
        }
        asr.close()
        let lines = try objects(log)
        let votes = lines.filter { $0[string: "ev"] == "lang_vote" }
        XCTAssertEqual(votes.map { $0[string: "for"] }, ["it", "it"])
        guard case .object(let main)? = votes.first?["main"] else { return XCTFail("no score of the main text") }
        XCTAssertEqual(main[double: "conf"], 0.9)
        XCTAssertEqual(main[double: "words"], 9)
        XCTAssertNil(main["text"])
        XCTAssertEqual(lines.filter { $0[string: "ev"] == "lang_switch" }.map { $0[string: "to"] }, ["it"])
    }

    // MARK: a disk that does not play along

    func testAMissingFolderIsSaidOnceAndNothingElseHappens() {
        let said = Said()
        let asr = AsrLog(url: dir.appendingPathComponent("gone/asr.jsonl"), eventsURL: nil, say: { said.add($0) })
        asr.start(wall0: 1000, config: TurnConfig(ownerName: ""), route: .meeting, auto: false)
        for i in 0..<20 { asr.result(ev("hello", at: Double(i))) }
        asr.close()
        XCTAssertEqual(asr.dropped, 21)
        XCTAssertEqual(said.all.count, 1, "\(said.all)")
    }

    func testADiskThatHangsNeitherBlocksTheCallNorFillsTheMemory() {
        let said = Said()
        let hang = DispatchSemaphore(value: 0)
        let asr = AsrLog(url: dir.appendingPathComponent("asr.jsonl"), eventsURL: nil, say: { said.add($0) }, write: { _ in hang.wait(); hang.signal(); return true })
        defer { hang.signal() }
        asr.start(wall0: 1000, config: TurnConfig(ownerName: ""), route: .meeting, auto: false)
        let t0 = Date()
        for i in 0..<(AsrLog.maxWaiting + 100) { asr.result(ev("hello", at: Double(i))) }
        asr.close(within: 0.2)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 5)
        XCTAssertEqual(asr.dropped, 101)
        XCTAssertEqual(said.all.count, 1, "\(said.all)")
    }

    // MARK: numbers and labels

    private func turn(_ id: String, _ start: Double, _ end: Double, by: String = "quiet", who: Speaker = .remote, kind: TurnKind = .statement) -> AsrReplay.Turn {
        .init(id: id, speaker: who, kind: kind, start: start, end: end, closedAt: end + 0.6, closedBy: by, continues: nil, text: "x")
    }

    func testStatistics() {
        let s = AsrReplay.stats([turn("r1", 0, 1), turn("m1", 1.2, 1.4, who: .me), turn("r2", 2, 3, by: "cap"), turn("r3", 7, 8), turn("r4", 9.5, 10)])
        XCTAssertEqual(s.byReason, ["quiet": 4, "cap": 1])
        XCTAssertEqual(s.gapMedian, 1.5)
        XCTAssertEqual(s.gapP90, 4)
        XCTAssertEqual(s.continued, 1)
        XCTAssertEqual(s.waitMedian ?? 0, 0.6, accuracy: 0.001)
    }

    func testLabelsAreJoinedByTheFolderOrByTheRunKeyWhenThereAreSeveralRecordings() throws {
        let labels = try AsrReplay.labels(csv: "turn,session,label,reply_wanted\nr1,demo,\"question, short\",yes\r\nr9,demo,noise,no\nr1,2000.000,noise,no\n")
        XCTAssertEqual(labels.first, .init(session: "demo", turn: "r1", label: "question, short", replyWanted: "yes"))
        let one = AsrReplay.Run(key: "1000.000", turns: [turn("r1", 0, 1, kind: .question)])
        let report = AsrReplay.report([one], session: "demo", labels: labels)
        XCTAssertTrue(report.contains("question, short, reply yes: 1 turns, 1 taken for a question"), report)
        XCTAssertTrue(report.contains("noise, reply no: 1 turns, 0 taken for a question, 1 not in the replay"), report)
        XCTAssertTrue(report.contains("1 labels belong to no recording"), report)
        XCTAssertEqual(AsrReplay.labels(labels, for: .init(key: "2000.000"), session: "demo", runsInFile: 2).map(\.label), ["noise"])
        XCTAssertThrowsError(try AsrReplay.labels(csv: "session,turn,label\n"))
    }
}
