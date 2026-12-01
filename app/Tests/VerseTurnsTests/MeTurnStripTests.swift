import Foundation
import VerseSpeech
@testable import VerseTurns
import XCTest

/// The microphone recognizer keeps delivering cumulative text for a segment after the me turn that held it closed in a pause.
/// Like the remote channel, each closed me turn carries only its new words: no owner sentence is sent twice.
final class MeTurnStripTests: XCTestCase {

    private func meTurns(_ out: [TurnEngine.Timed]) -> [String] {
        out.turns.filter { $0.speaker == .me }.map(\.text)
    }

    /// One cumulative segment over two pauses: three me turns, each with only the words it added.
    func testCumulativeResultsAfterAPauseCarryOnlyTheNewWords() async {
        let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
        var out: [TurnEngine.Timed] = []
        out += await engine.ingestTimed(ev("I built the ingestion service", at: 2.0, channel: .me, start: 0.0))
        out += await engine.advance(to: 3.5)                         // 1.2 s without a result: m1 closes
        out += await engine.ingestTimed(ev("I built the ingestion service and then moved it", at: 4.0, channel: .me, start: 0.0))
        out += await engine.ingestTimed(ev("I built the ingestion service and then moved it to streaming", at: 4.5, channel: .me, start: 0.0))
        out += await engine.advance(to: 6.0)                         // m2 closes
        out += await engine.ingestTimed(ev("I built the ingestion service and then moved it to streaming last spring", at: 6.5,
                                           channel: .me, start: 0.0))
        out += await engine.advance(to: 9.0)
        XCTAssertEqual(meTurns(out), ["I built the ingestion service", "and then moved it to streaming", "last spring"])
        XCTAssertEqual(out.turns.filter { $0.speaker == .me }.map(\.id), ["m1", "m2", "m3"])
    }

    /// The final that settles a closed me turn, with nothing new, is no turn at all.
    func testLateFinalOfAClosedMeTurnIsDropped() async {
        let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
        var out: [TurnEngine.Timed] = []
        out += await engine.ingestTimed(ev("We shipped it in two weeks", at: 2.0, channel: .me, start: 0.0))
        out += await engine.advance(to: 3.5)
        out += await engine.ingestTimed(ev("We shipped it in two weeks", at: 3.7, channel: .me, final: true, start: 0.0, end: 2.0))
        out += await engine.advance(to: 6.0)
        XCTAssertEqual(meTurns(out), ["We shipped it in two weeks"])
    }

    /// Late output of a closed me turn that arrives while the other side asks something does not cut her question off.
    func testLateRepeatDoesNotCloseAnOpenRemoteTurn() async {
        let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
        var out: [TurnEngine.Timed] = []
        out += await engine.ingestTimed(ev("We shipped it in two weeks", at: 2.0, channel: .me, start: 0.0))
        out += await engine.advance(to: 3.5)
        out += await engine.ingestTimed(ev("And how did you", at: 4.0, start: 3.6))
        out += await engine.ingestTimed(ev("We shipped it in two weeks", at: 4.1, channel: .me, final: true, start: 0.0, end: 2.0))
        // within the 300 ms cue endpoint of the open question
        out += await engine.ingestTimed(ev("And how did you test it before the launch", at: 4.25, start: 3.6))
        out += await engine.advance(to: 8.0)
        let remote = out.turnFields.filter { $0.speaker == .remote }
        XCTAssertEqual(remote.map(\.text), ["And how did you test it before the launch"])
        XCTAssertEqual(remote.first?.closedBy, .quiet, "the repeat is not the owner starting to talk")
        XCTAssertEqual(meTurns(out), ["We shipped it in two weeks"])
    }

    /// A new utterance (audio after the closed turn) keeps all its words, also when they are the same words again.
    func testNewUtteranceIsNeverStripped() async {
        let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
        var out: [TurnEngine.Timed] = []
        out += await engine.ingestTimed(ev("that is right", at: 1.0, channel: .me, start: 0.2))
        out += await engine.advance(to: 3.0)
        out += await engine.ingestTimed(ev("that is right", at: 4.0, channel: .me, start: 3.2))
        out += await engine.advance(to: 6.0)
        XCTAssertEqual(meTurns(out), ["that is right", "that is right"])
    }

    /// Late output that starts inside the closed turn (a new segment that repeats its last words) keeps only what follows them.
    func testLateResultOverlappingTheClosedTailKeepsOnlyTheNewWords() async {
        let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
        var out: [TurnEngine.Timed] = []
        out += await engine.ingestTimed(ev("the cache sat in front of the database layer", at: 4.0, channel: .me, start: 0.0))
        out += await engine.advance(to: 5.5)
        out += await engine.ingestTimed(ev("front of the database layer and cut reads by half", at: 6.0, channel: .me, start: 2.0, end: 6.0))
        out += await engine.advance(to: 8.0)
        XCTAssertEqual(meTurns(out), ["the cache sat in front of the database layer", "and cut reads by half"])
    }

    /// Follow my answer: the me partials of the turn opened by a cumulative result carry its new words only.
    func testMePartialsCarryOnlyTheNewWords() async {
        let engine = TurnEngine(config: TurnConfig(emitMePartials: true), bank: .empty, facts: .empty)
        var out: [TurnEngine.Timed] = []
        out += await engine.ingestTimed(ev("I built the ingestion service", at: 2.0, channel: .me, start: 0.0))
        out += await engine.advance(to: 3.5)
        out += await engine.ingestTimed(ev("I built the ingestion service and then moved it to streaming", at: 4.0, channel: .me, start: 0.0))
        out += await engine.advance(to: 6.0)
        let mePartials = out.compactMap { t -> (String, String)? in
            if case .partial(let id, .me, let text, _, _) = t.event { return (id, text) }
            return nil
        }
        XCTAssertEqual(mePartials.map(\.0), ["m1", "m2"])
        XCTAssertEqual(mePartials.map(\.1), ["I built the ingestion service", "and then moved it to streaming"])
    }

    /// A route or language switch forgets the closed me turn: the new recognizer's first words are never cut.
    func testReconfigureForgetsTheClosedMeTurn() async {
        let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
        var out: [TurnEngine.Timed] = []
        out += await engine.ingestTimed(ev("I built the ingestion service", at: 2.0, channel: .me, start: 0.0))
        out += await engine.flush(at: 2.5)
        await engine.reconfigure(lang: "en")
        out += await engine.ingestTimed(ev("I built the ingestion service again", at: 4.0, channel: .me, start: 0.0))
        out += await engine.advance(to: 6.0)
        XCTAssertEqual(meTurns(out), ["I built the ingestion service", "I built the ingestion service again"])
    }
}
