import Foundation
@testable import VerseUI
import XCTest

/// The Answers tab after a call: which utterances it lists and which card stands beside each. All logs are invented.
final class SessionAnswersTests: XCTestCase {
    private let run1 = 1_792_100_000.0, run2 = 1_792_103_600.0

    private func turn(_ run: Double, _ id: String, _ end: Double, _ text: String, _ kind: String = "statement", speaker: String = "remote",
                      after: String? = nil) -> [String: Any] {
        var o: [String: Any] = ["turn_id": id, "speaker": speaker, "text": text, "kind": kind, "run_start": run, "t_audio_end": end, "t_wall": run + end]
        if let after { o["continues"] = after }
        return o
    }

    private func event(_ run: Double, _ at: Double, _ ev: String, _ turn: String, _ fields: [String: Any]) -> [String: Any] {
        fields.merging(["t": run + at, "ev": ev, "turn": turn, "run": String(format: "%.3f", run)]) { a, _ in a }
    }

    /// Reads the two files of a session folder, as the page does. `events` nil: the session has no log.
    private func answers(_ turns: [[String: Any]], _ events: [[String: Any]]?) throws -> SessionAnswers {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("verse-answers-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func write(_ objects: [[String: Any]], _ name: String) throws {
            let lines = try objects.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
            try Data(lines.joined(separator: "\n").utf8).write(to: dir.appendingPathComponent(name))
        }
        try write(turns, "transcript.jsonl")
        if let events { try write([["t": run1 - 1, "ev": "start"]] + events, "events.jsonl") }
        return SessionAnswers.load(sessionDir: dir, ownerName: "Dana")
    }

    func testTwoRunsWithTheSameTurnIDsKeepTheirOwnCards() throws {
        let a = try answers([
            turn(run1, "r1", 5, "When can", "question"), turn(run1, "r1", 6, "When can you start?", "question"),
            turn(run1, "m1", 12, "How big is the team?", "question", speaker: "me"), turn(run1, "r2", 20, "Fine, thanks."),
            turn(run2, "r1", 5, "Who owns the release?", "question"), turn(run2, "m1", 12, "I do.", speaker: "me"),
        ], [
            event(run1, 7, "card_done", "r1", ["tier": "F", "id": "f1", "say": "In the spring.", "points": ["After the notice period"]]),
            event(run1, 9, "card_done", "r1", ["tier": "D", "id": "d1", "points": ["Or earlier"]]),
            event(run2, 7, "card_done", "r1", ["tier": "F", "id": "f1", "say": "The two of us.", "points": []]),
        ])
        XCTAssertEqual(a.questions.map(\.title), ["When can you start?", "Who owns the release?"])
        XCTAssertEqual(a.questions.map { $0.answer?.firstLine }, ["In the spring.", "The two of us."])
        XCTAssertEqual(a.questions[0].answer?.rest, ["After the notice period", "Or earlier"], "both tiers of a turn wrote one card")
        XCTAssertEqual(a.questions[0].earlier, [])
        XCTAssertEqual(a.remarks, [])
        XCTAssertTrue(a.isRecorded)
    }

    func testAnUtteranceInPiecesIsOneQuestionWithItsCard() throws {
        let a = try answers([
            turn(run1, "r1", 5, "We read your note."), turn(run1, "m1", 6, "Good.", speaker: "me"),
            turn(run1, "r2", 9, "How did you move the ferries?", "question", after: "r1"),
            turn(run1, "r3", 11, "The small ones.", "fragment", after: "r2"),
        ], [event(run1, 12, "card_done", "r3", ["tier": "F", "id": "f1", "say": "One route at a time.", "points": []])])
        XCTAssertEqual(a.questions.map(\.heard), ["We read your note. How did you move the ferries? The small ones."])
        XCTAssertEqual(a.questions.first?.answer?.say, "One route at a time.")
        XCTAssertEqual(a.questions.first?.stamp, "0:05")
        XCTAssertEqual(a.remarks, [])
    }

    func testACardOnAStatementIsAlsoAnswered() throws {
        let a = try answers([turn(run1, "r1", 5, "I would like to hear more about the harbour."), turn(run1, "r2", 9, "Okay.")],
                            [event(run1, 6, "card_done", "r1", ["tier": "F", "id": "f1", "say": "It is a small one.", "points": []])])
        XCTAssertEqual(a.questions, [])
        XCTAssertEqual(a.remarks.map(\.title), ["I would like to hear more about the harbour."])
    }

    func testTheShortAnswerRoute() throws {
        let a = try answers([
            turn(run1, "r1", 5, "So how was it with the timetable?", "question"), turn(run1, "r2", 20, "And when did it start?", "question"),
            turn(run1, "r3", 40, "How many boats were there?", "question"), turn(run1, "r4", 60, "Shall we take a break?", "question", speaker: "room"),
        ], [
            event(run1, 7, "card_done", "r1", ["tier": "W", "id": "k1", "ask": "How you moved the timetable", "say": "All at once.", "points": []]),
            event(run1, 7, "decision", "r1", ["verdict": "answer", "ask": "How you moved the timetable"]),
            event(run1, 9, "card_done", "r1", ["tier": "W", "id": "k2", "ask": "Moving the timetable", "say": "One route at a time.", "points": ["It took a year."]]),
            event(run1, 22, "card_done", "r2", ["tier": "W", "id": "k3", "ask": "When it started", "say": "In spring.", "points": [], "add": "the exact month"]),
            event(run1, 42, "decision", "r3", ["verdict": "nofact", "ask": "The number of boats"]),
            event(run1, 62, "decision", "r4", ["verdict": "skip"]),
        ])
        XCTAssertEqual(a.questions.map(\.title), ["Moving the timetable", "When it started", "The number of boats", "Shall we take a break?"])
        XCTAssertEqual(a.questions[0].answer?.say, "One route at a time.", "the last card is the answer")
        XCTAssertEqual(a.questions[0].earlier.map(\.say), ["All at once."])
        XCTAssertEqual(a.questions[0].answer?.tierLabel, "")
        XCTAssertEqual(a.questions[1].answer?.add, "the exact month")
        XCTAssertEqual(a.questions.map { $0.noFact != nil }, [false, false, true, false])
        XCTAssertEqual(a.questions.map { $0.answer == nil }, [false, false, true, true])
        XCTAssertEqual(a.questions.map(\.isRoom), [false, false, false, true])
    }

    /// The classic key card has no turn of its own and hangs on the row before it, here his own words.
    func testACardFromTheKeyAnswersWhatHeHeardLast() throws {
        let a = try answers([turn(run1, "r1", 5, "What did it cost?", "question"), turn(run1, "m1", 9, "Let me think.", speaker: "me")],
                            [event(run1, 10, "card_done", "now-1", ["tier": "F", "id": "f1", "say": "Forty a month.", "points": []])])
        XCTAssertEqual(a.questions.map { $0.answer?.say }, ["Forty a month."])
    }

    func testASessionWithoutALogDoesNotClaimThatNothingWasShown() throws {
        let a = try answers([turn(run1, "r1", 5, "What did it cost?", "question")], nil)
        XCTAssertEqual(a.questions.count, 1)
        XCTAssertFalse(a.isRecorded)
    }
}
