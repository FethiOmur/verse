import Foundation
import VerseSpeech
@testable import VerseTurns
import XCTest

/// A final that the recognizer completes later (a late "?", the rest of a cut word): it goes into the turn it belongs to, and no turn ends
/// sooner or later for it.
final class TurnAmendTests: XCTestCase {
    private func engine() -> TurnEngine { TurnEngine(config: TurnConfig(ownerName: ""), bank: .empty, facts: .empty) }

    /// The final (`start`..`end`) once more at `at`, with `added` at its end.
    private func more(_ text: String, _ added: String, at: Double, start: Double, end: Double, channel: Channel = .remote) -> TranscriptEvent {
        var e = ev(text + added, at: at, channel: channel, final: true, start: start, end: end)
        e.added = added
        return e
    }

    private func amends(_ out: [TurnEngine.Timed]) -> [String] {
        out.compactMap { if case .turnAmend(let id, let text) = $0.event { return "\(id) \(text)" }; return nil }
    }

    func testALateQuestionMarkOfAClosedTurnIsSentAsAnAmendmentAndOpensNothing() async {
        let e = engine()
        _ = await e.ingestTimed(ev("you keep the old boats for the summer", at: 2, final: true, start: 0.5, end: 2))
        let closed = await e.advance(to: 4)
        XCTAssertEqual(closed.turns.map(\.id), ["r1"])
        let late = await e.ingestTimed(more("you keep the old boats for the summer", "?", at: 5, start: 0.5, end: 2))
        XCTAssertEqual(amends(late), ["r1 you keep the old boats for the summer?"])
        XCTAssertEqual(late.count, 1)
        let open = await e.openRemoteText
        XCTAssertNil(open)
        // The next words are a turn of their own, and the first one is no longer amended.
        var next = await e.ingestTimed(ev("we sold two", at: 6, final: true, start: 5, end: 6))
        next += await e.advance(to: 8)
        XCTAssertEqual(next.turns.map(\.text), ["we sold two"])
        let tooLate = await e.ingestTimed(more("you keep the old boats for the summer", "!", at: 9, start: 0.5, end: 2))
        XCTAssertEqual(amends(tooLate), [], "only the last turn")
    }

    /// The same words with and without the late "?": the turn closes at the same time, and has the mark.
    func testTheMarkGoesIntoTheOpenTurnAndItsEndStaysWhereItWas() async {
        for levels in [false, true] {
            for said in ["how did you test the release", "you keep the old boats for the summer", "we moved all of it to the"] {
                var closedAt: [Double] = [], texts: [String] = []
                for late in [false, true] {
                    let e = engine()
                    var out: [TurnEngine.Timed] = []
                    func pass(_ from: Double, _ to: Double) async {
                        for i in Int(from * 50)..<Int(to * 50) {
                            let t = Double(i) / 50
                            if levels { out += await e.noteRemoteLevel(t < 2 ? -30 : -70, at: t) } else { out += await e.advance(to: t) }
                        }
                    }
                    await pass(0, 2)
                    out += await e.ingestTimed(ev(said, at: 2, final: true, start: 0.5, end: 1.9))
                    await pass(2, 2.12)
                    if late { out += await e.ingestTimed(more(said, "?", at: 2.12, start: 0.5, end: 1.9)) }
                    await pass(2.12, 5)
                    closedAt += out.turns.map(\.at)
                    texts += out.turns.map(\.text)
                    XCTAssertEqual(amends(out), [])
                }
                XCTAssertEqual(texts, [said, said + "?"])
                XCTAssertEqual(closedAt.first, closedAt.last, "\(said), levels \(levels)")
            }
        }
    }

    func testTheRestOfAWordJoinsItAndTheOwnersTurnIsCompletedInSilence() async {
        let e = engine()
        _ = await e.ingestTimed(ev("tell me about the migra", at: 2, final: true, start: 0.5, end: 2))
        _ = await e.advance(to: 5)
        let late = await e.ingestTimed(more("tell me about the migra", "tion", at: 5.2, start: 0.5, end: 2))
        XCTAssertEqual(amends(late), ["r1 tell me about the migration"])
        _ = await e.ingestTimed(ev("we moved it in ma", at: 7, channel: .me, final: true, start: 6, end: 7))
        let mine = await e.ingestTimed(more("we moved it in ma", "y", at: 7.2, start: 6, end: 7, channel: .me))
        XCTAssertEqual(mine.count, 0)
        let closed = await e.advance(to: 10)
        XCTAssertEqual(closed.turns.map(\.text), ["we moved it in may"])
    }

    /// The real runner and the real brain process (canned replies): the brain is told, no card comes of it, and the log can be replayed.
    func testTheRunnerTellsTheBrainAndTheReplayKnowsIt() async throws {
        let session = try TempSession()
        defer { session.delete() }
        let rig = SwapRig()
        let said = SwapScenario.utterance("you keep the old boats for the summer", from: 0.3)
        var late = try XCTUnwrap(said.last)
        late.text += "?"
        late.added = "?"
        // The rig says a result when the audio has reached its end; the engine that says this one goes by `due`.
        rig.late = [(due: late.end + 2, result: late)]
        rig.scripts["en|meeting"] = [.remote: said]
        var o = RunOptions(sessionDir: session.dir)
        o.listenEnvironment = rig.environment()
        o.waitForBrainBeforeListening = true
        o.mode = .unprepared
        o.fakeBrain = true
        o.brainDir = try brainDir()
        o.seconds = 6
        o.drainSeconds = 1
        o.quietSeconds = 0.3
        o.stopGraceSeconds = 5
        o.asrLogURL = session.dir.appendingPathComponent("asr.jsonl")
        let rec = SinkRecorder()
        o.sink = rec.sink
        let tapped = TapBox()
        o.transcriptTap = { tapped.add($0) }
        _ = await VerseRunner(options: o).run()
        let sent = rec.all.compactMap { e -> [String: JSONValue]? in if case .outbound(let o) = e, o.type != "partial" { return o }; return nil }
        XCTAssertEqual(sent.map(\.type), ["turn", "turn_amend"])
        XCTAssertEqual(sent.last?[string: "text"], "you keep the old boats for the summer?")
        XCTAssertFalse(tapped.all.contains { $0.added != nil }, "no new words for the other readers")
        let events = try String(contentsOf: session.dir.appendingPathComponent("events.jsonl"), encoding: .utf8)
        XCTAssertTrue(events.contains("\"ev\":\"turn_amend\""), events)
        let runs = try await AsrReplay.run(file: try XCTUnwrap(o.asrLogURL))
        XCTAssertEqual(runs.first?.turns.map(\.text), ["you keep the old boats for the summer?"])
    }
}
