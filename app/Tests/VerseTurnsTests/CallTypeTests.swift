import Foundation
@testable import VerseTurns
import XCTest

/// The kind of call on the Swift side: `call.json`, the control line, and what the turn engine may show by itself. Invented data.
final class CallTypeTests: XCTestCase {
    private func folder(_ files: [String: String] = [:]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("verse-calltype-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        for (name, text) in files { try text.write(to: url.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        return url
    }

    func testOnlyAnUnpreparedCallIsWorkWithoutBeingAsked() throws {
        for (json, prepared, unprepared) in [(#"{"call_type":"interview"}"#, CallType.interview, CallType.interview), (#"{"call_type":"private"}"#, .personal, .personal),
                                             (#"{"call_type":"career"}"#, nil, .work), ("{}", nil, .work), ("{broken", nil, .work)] as [(String, CallType?, CallType?)] {
            let d = try folder(["call.json": json])
            XCTAssertEqual(CallType.running(sessionDir: d, mode: .prepared), prepared, json)
            XCTAssertEqual(CallType.running(sessionDir: d, mode: .unprepared), unprepared, json)
        }
        XCTAssertNil(CallType.running(sessionDir: try folder(), mode: .prepared))
    }

    func testSavingTheTypeKeepsTheOtherKeysAndNeverOverwritesABrokenFile() throws {
        let d = try folder(["call.json": #"{"card_lines":2,"walkthrough_end":"14:07"}"#])
        XCTAssertTrue(CallFile.save(.work, in: d))
        let o = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: d.appendingPathComponent("call.json"))) as? [String: Any])
        XCTAssertEqual(o["call_type"] as? String, "work")
        XCTAssertEqual(o["card_lines"] as? Int, 2)
        XCTAssertEqual(o["walkthrough_end"] as? String, "14:07")
        let broken = try folder(["call.json": "{\"card_lines\": 2,"])
        XCTAssertFalse(CallFile.save(.work, in: broken))
        XCTAssertEqual(try String(contentsOf: broken.appendingPathComponent("call.json"), encoding: .utf8), "{\"card_lines\": 2,")
    }

    func testTheControlLine() {
        XCTAssertEqual(BrainCommand.setCallType(.personal).jsonLine(), #"{"action":"call_type","call_type":"private","type":"control"}"#)
    }

    func testWhatReadyAndTheAnswerToAChangeSayAboutTheNotes() throws {
        func notes(_ json: String) -> CallNotes? { JSONValue.decodeObject(json).flatMap(CallNotes.init(brain:)) }
        XCTAssertEqual(notes(#"{"type":"status","state":"ready","notes":{"title":"Harbor review","answers":34},"work_notes":false}"#),
                       CallNotes(prepared: .init(title: "Harbor review", answers: 34)))
        XCTAssertEqual(notes(#"{"type":"metric","stage":"call_type","notes":null,"work_notes":true}"#), CallNotes(work: true))
        XCTAssertNil(notes(#"{"type":"status","state":"ready"}"#), "an older brain says nothing about notes")
        XCTAssertNil(notes(#"{"type":"status","state":"warming","notes":null}"#))
    }

    private let bank = #"{"id":"b001","lang":"en","question":"How does the harbor schedule work?","paraphrases":{},"opener":"By tide.","points":[]}"#
    private let question = "How does the harbor schedule work?"

    /// What the engine shows by itself for the prepared question and for a number of the profile.
    private func shown(_ engine: TurnEngine, at t: Double) async -> (hits: Int, chips: [String]) {
        var out = await engine.ingestTimed(ev(question, at: t, final: true, start: t - 2))
        out += await engine.flush(at: t + 2)
        out += await engine.ingestTimed(ev("so it was about 41,000 boats in the end", at: t + 6, final: true, start: t + 4))
        out += await engine.flush(at: t + 9)
        return (out.bankHits.count, out.chips.map(\.factID))
    }

    func testTheEngineShowsOnlyWhatTheTypeAllows() async throws {
        let d = try folder(["bank.jsonl": bank])
        let me = try folder(["me.facts.jsonl": #"{"id":"m401","kind":"number","text":"41,000 boats","value":"41000"}"#]).appendingPathComponent("me.facts.jsonl")
        func engine(_ type: CallType?) throws -> TurnEngine {
            TurnEngine(config: TurnConfig(), material: try .load(sessionDir: d, meFacts: me, type: type))
        }
        let interview = await shown(try engine(.interview), at: 3)
        XCTAssertGreaterThan(interview.hits, 0)
        XCTAssertEqual(interview.chips, ["m401"])
        for type in [CallType.work, nil] {
            let got = await shown(try engine(type), at: 3)
            XCTAssertGreaterThan(got.hits, 0, "his own prep is there")
            XCTAssertEqual(got.chips, [], "the numbers of his career profile are for interviews")
        }
        let e = try engine(.personal)
        let quiet = await shown(e, at: 3)
        XCTAssertEqual(quiet.hits, 0)
        XCTAssertEqual(quiet.chips, [])
        // Changed during the call: from the next turn on.
        await e.setMaterial(try .load(sessionDir: d, meFacts: me, type: .interview))
        let after = await shown(e, at: 30)
        XCTAssertGreaterThan(after.hits, 0)
        XCTAssertEqual(after.chips, ["m401"])
    }
}
