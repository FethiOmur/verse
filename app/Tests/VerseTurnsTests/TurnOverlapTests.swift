import Foundation
import VerseSpeech
@testable import VerseTurns
import XCTest

/// Two speakers at once (two-track replay, eval/twotrack/t01.json): whoever holds the floor keeps their turn; a
/// remote event never closes a me turn, and only the first event of a me turn closes the open remote turn.
final class TurnOverlapTests: XCTestCase {

    /// the owner is still finishing an answer when Ingrid asks the next question; both recognizers deliver volatile results
    /// alternately. Before the fix every event closed the other side's turn.
    func testQuestionStaysWholeWhileUserKeepsTalking() async {
        let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
        var out: [TurnEngine.Timed] = []
        out += await engine.ingestTimed(ev("I tested both on a labelled", at: 10.0, channel: .me, start: 8.0))
        out += await engine.ingestTimed(ev("How did you", at: 10.4, start: 10.0))
        out += await engine.ingestTimed(ev("I tested both on a labelled sample and picked", at: 10.8, channel: .me, start: 8.0))
        out += await engine.ingestTimed(ev("How did you choose between", at: 11.2, start: 10.0))
        out += await engine.ingestTimed(ev("I tested both on a labelled sample and picked the small model", at: 11.6, channel: .me, start: 8.0))
        out += await engine.ingestTimed(ev("How did you choose between small and large models", at: 12.0, start: 10.0))
        out += await engine.advance(to: 14.0)
        let remote = out.turns.filter { $0.speaker == .remote }
        let me = out.turns.filter { $0.speaker == .me }
        XCTAssertEqual(remote.count, 1, "one remote turn for one question: \(remote.map(\.text))")
        XCTAssertEqual(remote.first?.text, "How did you choose between small and large models")
        XCTAssertEqual(remote.first?.addressee, .me, "it follows the owner's speech")
        XCTAssertEqual(out.turnKinds.first, .question)
        XCTAssertEqual(me.count, 1, "one me turn for one utterance: \(me.map(\.text))")
        XCTAssertEqual(me.first?.text, "I tested both on a labelled sample and picked the small model")
    }

    /// The same overlap the other way round: the owner talks over the end of a question that is already open.
    func testUserTalkingOverTheEndOpensOneMeTurnAndClosesTheQuestionOnce() async {
        let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
        var out: [TurnEngine.Timed] = []
        out += await engine.ingestTimed(ev("What are your salary expectations", at: 5.0, start: 3.0))
        out += await engine.ingestTimed(ev("Between", at: 5.1, channel: .me, start: 4.9))          // starts: closes the question now
        out += await engine.ingestTimed(ev("Between seventy eight", at: 5.6, channel: .me, start: 4.9))
        out += await engine.ingestTimed(ev("What are your salary expectations", at: 5.7, final: true, start: 3.0))   // late final: no new turn
        out += await engine.ingestTimed(ev("Between seventy and eighty thousand", at: 6.2, channel: .me, start: 4.9))
        out += await engine.advance(to: 8.0)
        let turns = out.turns
        XCTAssertEqual(turns.map(\.id), ["r1", "m1"], "\(turns.map { "\($0.id): \($0.text)" })")
        XCTAssertEqual(turns.first?.at ?? 0, 5.1, accuracy: 0.001, "the question closed when the owner started")
        XCTAssertEqual(turns.last?.text, "Between seventy and eighty thousand")
    }

    /// the owner interrupts a question that is still open and cut off: closed at once, a fragment (nothing to answer), however
    /// long it already is.
    func testInterruptionMidQuestionClosesItAsAFragment() async {
        let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
        let cutOff = "Could you walk me through the way you handled an"
        XCTAssertGreaterThanOrEqual(Text.tokens(cutOff, lang: "en").count, 10)
        _ = await engine.ingestTimed(ev(cutOff, at: 20.0, start: 17.0))
        let out = await engine.ingestTimed(ev("Sorry", at: 20.3, channel: .me, start: 20.0))
        XCTAssertEqual(out.turns.count, 1)
        XCTAssertEqual(out.turns.first?.speaker, .remote)
        XCTAssertEqual(out.turnFields.first?.closedBy, .me)
        XCTAssertEqual(out.turnKinds, [.fragment], "an interrupted, unfinished question is not answered")
    }

    /// The same long text closed by its own quiet is not an interruption: the long-turn rule labels it by its cue.
    func testLongUnfinishedQuestionClosedByQuietStaysAQuestion() async {
        let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
        _ = await engine.ingestTimed(ev("Could you walk me through the way you handled an", at: 20.0, start: 17.0))
        let out = await engine.advance(to: 30.0)
        XCTAssertEqual(out.turns.count, 1)
        XCTAssertEqual(out.turnFields.first?.closedBy, .quiet)
        XCTAssertEqual(out.turnKinds, [.question])
    }

    /// A me turn ends by its own quiet, also while the interviewer talks; nothing of it goes to the brain as a question.
    func testMeTurnClosesByItsOwnEndpointNotByRemoteEvents() async {
        let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
        _ = await engine.ingestTimed(ev("Mm hmm okay", at: 1.0, channel: .me, start: 0.5))
        let during = await engine.ingestTimed(ev("So a bit about us", at: 1.3, start: 1.0))
        XCTAssertTrue(during.turns.isEmpty, "a remote event leaves the me turn open")
        let later = await engine.advance(to: 2.4)
        XCTAssertEqual(later.turns.filter { $0.speaker == .me }.map(\.id), ["m1"])
    }
}

/// Utterance assembly (wire contract: `continues`, `closed_by`): one spoken question that the owner only acknowledged, or
/// that the recognizer re-sent in part, stays one question; every turn says why it closed.
final class TurnAssemblyTests: XCTestCase {

    /// Plays a timeline the way `verse-run` does: a level tick every 10 ms (loud inside `speech`, silent outside) and every
    /// transcript event at its `emittedAt`.
    private func play(_ engine: TurnEngine, speech: [ClosedRange<Double>], events: [TranscriptEvent], from: Double, until: Double) async -> [TurnEngine.Timed] {
        var out: [TurnEngine.Timed] = []
        var pending = events.sorted { $0.emittedAt < $1.emittedAt }
        var i = Int((from * 100).rounded())
        let end = Int((until * 100).rounded())
        while i <= end {
            let t = Double(i) / 100
            while let e = pending.first, e.emittedAt <= t + 0.0001 {
                out += await engine.ingestTimed(e)
                pending.removeFirst()
            }
            let loud = speech.contains { $0.contains(t) }
            out += await engine.noteRemoteLevel(loud ? -20 : nil, at: t)
            i += 1
        }
        return out
    }

    // MARK: backchannel and one-word owner results

    /// The remote speaker pauses for 0.3 s mid-sentence, the owner says "yeah", she goes on. The "yeah" used to close her
    /// turn and the rest became a second question answered on its own.
    func testBackchannelDuringAPauseKeepsOneRemoteTurn() async {
        let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
        let out = await play(engine, speech: [0.0...2.0, 2.3...4.0], events: [
            ev("we work closely with the founders and many", at: 2.0, start: 0.0),
            ev("yeah", at: 2.1, channel: .me, start: 2.05, end: 2.1),
            ev("others so there could be a lot of room for growth", at: 3.2, start: 2.3),
            ev("others so there could be a lot of room for growth in the team", at: 4.0, start: 2.3),
        ], from: 0.0, until: 6.0)
        let remote = out.turnFields.filter { $0.speaker == .remote }
        if remote.count == 2 {
            XCTAssertEqual(remote[1].continues, remote[0].id, "a second piece must say which turn it continues")
        } else {
            XCTAssertEqual(remote.count, 1, "\(remote)")
            XCTAssertEqual(remote.first?.text, "we work closely with the founders and many others so there could be a lot of room for growth in the team")
            XCTAssertEqual(remote.first?.closedBy, .quiet)
        }
        XCTAssertNotEqual(remote.first?.closedBy, .me, "the backchannel did not close her turn")
        XCTAssertEqual(out.turnFields.filter { $0.speaker == .me }.map(\.text), ["yeah"], "the backchannel is still a me turn")
    }

    /// One word of her own voice in the microphone ("how", which she also said) while her audio is still active: held for
    /// the bleed window and then closed as owner speech before; now it leaves her turn alone until her own endpoint.
    func testOneWordOwnerResultWhileRemoteAudioIsActiveDoesNotCloseTheTurn() async {
        let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
        let out = await play(engine, speech: [0.0...3.6], events: [
            ev("so can you tell me how", at: 1.5, start: 0.0),
            ev("how", at: 1.6, channel: .me, start: 1.4, end: 1.6),
            ev("so can you tell me how the team decided", at: 2.6, start: 0.0),
            ev("so can you tell me how the team decided on the stack", at: 3.6, start: 0.0),
        ], from: 0.0, until: 6.0)
        let remote = out.turnFields.filter { $0.speaker == .remote }
        XCTAssertEqual(remote.map(\.text), ["so can you tell me how the team decided on the stack"])
        XCTAssertEqual(remote.first?.closedBy, .quiet)
    }

    /// Two words that are not a backchannel are the owner starting to talk: her turn closes at once, as before.
    func testTwoRealWordsWhileRemoteAudioIsActiveStillCloseTheTurn() async {
        let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
        let out = await play(engine, speech: [0.0...3.0], events: [
            ev("so tell me about the platform", at: 1.5, start: 0.0),
            ev("well actually", at: 1.6, channel: .me, start: 1.45, end: 1.6),
        ], from: 0.0, until: 1.7)
        let remote = out.turnFields.filter { $0.speaker == .remote }
        XCTAssertEqual(remote.map(\.id), ["r1"])
        XCTAssertEqual(remote.first?.at ?? 0, 1.6, accuracy: 0.001)
        XCTAssertEqual(remote.first?.closedBy, .me)
    }

    /// A backchannel that grows into an answer closes her turn when it does.
    func testBackchannelThatGrowsIntoSpeechClosesTheTurnThen() async {
        let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
        let out = await play(engine, speech: [0.0...2.5], events: [
            ev("so what drew you to this role", at: 2.0, start: 0.0),
            ev("yeah", at: 2.1, channel: .me, start: 2.05, end: 2.1),
            ev("yeah so I would say", at: 2.4, channel: .me, start: 2.05, end: 2.4),
        ], from: 0.0, until: 2.45)
        let remote = out.turnFields.filter { $0.speaker == .remote }
        XCTAssertEqual(remote.map(\.id), ["r1"])
        XCTAssertEqual(remote.first?.at ?? 0, 2.4, accuracy: 0.001, "closed when the owner's words became speech")
        XCTAssertEqual(remote.first?.closedBy, .me)
    }

    // MARK: continues

    /// A piece that starts 1.0 s after the previous remote turn's audio ended, with nothing from the owner in between,
    /// continues that turn.
    func testPieceSoonAfterAClosedTurnCarriesContinues() async {
        let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
        var out: [TurnEngine.Timed] = []
        out += await engine.ingestTimed(ev("what was the hardest part of that project", at: 2.0, start: 0.0))
        out += await engine.advance(to: 2.9)
        out += await engine.ingestTimed(ev("for your own work specifically", at: 4.0, start: 3.0))
        out += await engine.advance(to: 6.0)
        let remote = out.turnFields.filter { $0.speaker == .remote }
        XCTAssertEqual(remote.map(\.id), ["r1", "r2"])
        XCTAssertNil(remote[0].continues)
        XCTAssertEqual(remote[1].continues, "r1")
    }

    /// Every partial of a piece carries the `continues` its closing turn carries (decided when the piece opens); the partials
    /// of a turn that continues nothing carry none.
    func testPartialsCarryTheSameContinuesAsTheirTurn() async {
        let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
        var out: [TurnEngine.Timed] = []
        // the first update of each piece is cut off mid-clause (a fragment waits 1.2 s), so the next one lands in the same turn
        out += await engine.ingestTimed(ev("what was the hardest part of", at: 1.2, start: 0.0))
        out += await engine.ingestTimed(ev("what was the hardest part of that project", at: 2.0, start: 0.0))
        out += await engine.advance(to: 2.9)
        out += await engine.ingestTimed(ev("for your own work and", at: 3.5, start: 3.0))
        out += await engine.ingestTimed(ev("for your own work specifically", at: 4.0, start: 3.0))
        out += await engine.advance(to: 6.0)
        let turnContinues = Dictionary(uniqueKeysWithValues: out.turnFields.map { ($0.id, $0.continues) })
        XCTAssertEqual(turnContinues.count, 2)
        let partials = out.compactMap { t -> (id: String, continues: String?)? in
            if case .partial(let id, _, _, _, _) = t.event { return (id, t.continues) }
            return nil
        }
        XCTAssertEqual(partials.filter { $0.id == "r1" }.count, 2)
        XCTAssertEqual(partials.filter { $0.id == "r2" }.count, 2)
        for p in partials {
            XCTAssertEqual(p.continues, turnContinues[p.id] ?? nil, "partial of \(p.id)")
        }
        XCTAssertEqual(partials.last?.continues, "r1")
        XCTAssertNil(partials.first?.continues)
        XCTAssertTrue(out.allSatisfy { t in
            if case .partial = t.event { return t.closedBy == nil }
            return true
        }, "a partial never carries closed_by")
    }

    /// The same with a backchannel me turn in between: still a continuation.
    func testBackchannelMeTurnInBetweenKeepsTheContinuation() async {
        let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
        var out: [TurnEngine.Timed] = []
        out += await engine.ingestTimed(ev("what was the hardest part of that project", at: 2.0, start: 0.0))
        out += await engine.advance(to: 2.4)
        out += await engine.ingestTimed(ev("mhm okay", at: 2.6, channel: .me, start: 2.4, end: 2.6))
        out += await engine.ingestTimed(ev("for your own work specifically", at: 3.8, start: 3.0))
        out += await engine.advance(to: 6.0)
        let remote = out.turnFields.filter { $0.speaker == .remote }
        XCTAssertEqual(remote.map(\.continues), [nil, "r1"])
    }

    /// An owner turn of three or more real words in between, or a pause of 1.5 s or more: a new turn, no `continues`.
    func testOwnerSpeechOrLongPauseBreaksTheContinuation() async {
        do {
            let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
            var out: [TurnEngine.Timed] = []
            out += await engine.ingestTimed(ev("what was the hardest part of that project", at: 2.0, start: 0.0))
            out += await engine.advance(to: 2.4)
            out += await engine.ingestTimed(ev("I think the data model", at: 2.9, channel: .me, start: 2.4, end: 2.9))
            out += await engine.ingestTimed(ev("and how long did it take", at: 3.8, start: 3.0))
            out += await engine.advance(to: 6.0)
            XCTAssertEqual(out.turnFields.filter { $0.speaker == .remote }.map(\.continues), [nil, nil], "the owner answered in between")
        }
        do {
            let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
            var out: [TurnEngine.Timed] = []
            out += await engine.ingestTimed(ev("what was the hardest part of that project", at: 2.0, start: 0.0))
            out += await engine.advance(to: 2.9)
            out += await engine.ingestTimed(ev("and how long did it take", at: 4.5, start: 3.6))
            out += await engine.advance(to: 7.0)
            XCTAssertEqual(out.turnFields.filter { $0.speaker == .remote }.map(\.continues), [nil, nil], "1.6 s of silence")
        }
    }

    // MARK: late output overlapping a closed turn

    /// Closed turn A..H (audio 0-4 s); the recognizer then re-sends E F G H with two new words (2.0-5.0 s). Only the new
    /// words make the next turn, and it continues the first.
    func testLateResultOverlappingTheClosedTailKeepsOnlyTheNewWords() async {
        let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
        var out: [TurnEngine.Timed] = []
        out += await engine.ingestTimed(ev("alpha bravo charlie delta echo foxtrot golf hotel", at: 4.0, start: 0.0))
        out += await engine.advance(to: 4.8)
        XCTAssertEqual(out.turnFields.map(\.id), ["r1"])
        out += await engine.ingestTimed(ev("echo foxtrot golf hotel india juliet", at: 5.0, start: 2.0, end: 5.0))
        out += await engine.ingestTimed(ev("echo foxtrot golf hotel india juliet kilo", at: 5.3, start: 2.0, end: 5.3))
        out += await engine.advance(to: 7.0)
        let remote = out.turnFields.filter { $0.speaker == .remote }
        XCTAssertEqual(remote.map(\.text), ["alpha bravo charlie delta echo foxtrot golf hotel", "india juliet kilo"])
        XCTAssertEqual(remote.last?.continues, "r1")
    }

    /// Late output that only repeats the closed turn's tail is no turn at all.
    func testLateResultWithNothingNewEmitsNoTurn() async {
        let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
        var out: [TurnEngine.Timed] = []
        out += await engine.ingestTimed(ev("alpha bravo charlie delta echo foxtrot golf hotel", at: 4.0, start: 0.0))
        out += await engine.advance(to: 4.8)
        out += await engine.ingestTimed(ev("foxtrot golf hotel", at: 5.0, start: 2.5, end: 4.5))
        out += await engine.advance(to: 7.0)
        XCTAssertEqual(out.turnFields.map(\.id), ["r1"], "\(out.turnFields.map(\.text))")
    }

    /// A single shared word at the seam is not proof of overlap: kept.
    func testOneSharedWordAtTheSeamIsKept() async {
        let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
        var out: [TurnEngine.Timed] = []
        out += await engine.ingestTimed(ev("we moved the whole stack to the cloud", at: 4.0, start: 0.0))
        out += await engine.advance(to: 4.8)
        out += await engine.ingestTimed(ev("cloud costs went down a lot", at: 5.5, start: 3.5, end: 5.5))
        out += await engine.advance(to: 7.0)
        XCTAssertEqual(out.turnFields.filter { $0.speaker == .remote }.last?.text, "cloud costs went down a lot")
    }

    // MARK: closed_by

    func testEveryTurnSaysWhyItClosed() async {
        // quiet (remote and me), me
        do {
            let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
            var out: [TurnEngine.Timed] = []
            out += await engine.ingestTimed(ev("what are your salary expectations", at: 2.0, start: 0.0))
            out += await engine.advance(to: 3.0)
            out += await engine.ingestTimed(ev("tell me about your last role", at: 5.0, start: 3.5))
            out += await engine.ingestTimed(ev("Actually", at: 5.1, channel: .me, start: 5.0))
            out += await engine.advance(to: 8.0)
            XCTAssertEqual(out.turnFields.map { "\($0.id):\($0.closedBy?.rawValue ?? "nil")" }, ["r1:quiet", "r2:me", "m1:quiet"])
        }
        // gap (and the new piece continues the old one)
        do {
            let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
            let out = await play(engine, speech: [0.0...3.2], events: [
                ev("we shipped the first version last spring", at: 2.0, start: 0.0, end: 1.5),
                ev("then we rewrote the whole backend", at: 3.0, start: 2.2, end: 3.0),
            ], from: 0.0, until: 5.0)
            let remote = out.turnFields
            XCTAssertEqual(remote.map { "\($0.id):\($0.closedBy?.rawValue ?? "nil")" }, ["r1:gap", "r2:quiet"])
            XCTAssertEqual(remote.last?.continues, "r1")
        }
        // me_hold (one ambiguous word, no levels yet) and flush
        do {
            let engine = TurnEngine(config: TurnConfig(), bank: .empty, facts: .empty)
            var out: [TurnEngine.Timed] = []
            out += await engine.ingestTimed(ev("Walk me through your background and", at: 10.0, start: 7.0))
            out += await engine.ingestTimed(ev("And", at: 10.1, channel: .me, start: 10.0))
            out += await engine.advance(to: 11.35)
            out += await engine.ingestTimed(ev("and the stack you used", at: 11.6, start: 11.4))
            out += await engine.ingestTimed(ev("yeah", at: 11.65, channel: .me, start: 11.6))      // a backchannel: r2 stays open
            out += await engine.flush(at: 11.7)
            XCTAssertEqual(Set(out.turnFields.map { "\($0.id):\($0.closedBy?.rawValue ?? "nil")" }),
                           ["r1:me_hold", "m1:quiet", "r2:flush", "m2:flush"])
        }
    }
}

/// The runner writes the assembly fields wherever a turn goes: the brain line, the overlay's outbound object (built from the
/// same line) and transcript.jsonl.
final class TurnAssemblyWireTests: XCTestCase {

    private func object(_ line: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] ?? [:]
    }

    func testTurnLineCarriesContinuesAndClosedBy() {
        let ev = OutboundEvent.turn(turnID: "r2", speaker: .remote, text: "for your own work", addressee: .me, tAudioEnd: 3.5, kind: .fragment)
        let timed = TurnEngine.Timed(at: 4.0, event: ev, lang: "en", continues: "r1", closedBy: .meHold)
        let o = object(VerseRunner.wireLine(ev, lang: "en", fields: VerseRunner.turnFields(timed)))
        XCTAssertEqual(o["type"] as? String, "turn")
        XCTAssertEqual(o["turn_id"] as? String, "r2")
        XCTAssertEqual(o["lang"] as? String, "en")
        XCTAssertEqual(o["continues"] as? String, "r1")
        XCTAssertEqual(o["closed_by"] as? String, "me_hold")

        let row = VerseRunner.transcriptObject(ev, lang: "en", fields: VerseRunner.turnFields(timed), wall0: 0)
        XCTAssertEqual(row?["continues"] as? String, "r1")
        XCTAssertEqual(row?["closed_by"] as? String, "me_hold")
    }

    /// `lag_s` counts from the last word, not from the end of the sound: a recognizer 40 s behind closes its turn on sound that is
    /// current, and `t_audio_end` then looks current too.
    func testATurnSaysHowOldItsWordsAre() async throws {
        let engine = TurnEngine(config: TurnConfig(), bank: Bank(entries: []), facts: FactIndex(facts: [], glossary: []))
        _ = await engine.ingestTimed(TranscriptEvent(channel: .remote, text: "what is your notice period", isFinal: true, audioStart: 3,
                                                     audioEnd: 5, emittedAt: 45, lang: "en"))
        _ = await engine.noteRemoteLevel(-20, at: 45.1)
        var out: [TurnEngine.Timed] = []
        for t in stride(from: 45.2, to: 50, by: 0.05) { out += await engine.noteRemoteLevel(nil, at: t) }
        let turn = try XCTUnwrap(out.first { $0.event.typeName == "turn" })
        guard case .turn(_, _, _, _, let soundEnd, _) = turn.event else { return XCTFail("no turn") }
        XCTAssertGreaterThan(soundEnd, 44)
        let fields = VerseRunner.turnFields(turn, now: 46.5)
        XCTAssertEqual(object(VerseRunner.wireLine(turn.event, lang: "en", fields: fields))["lag_s"] as? Double, 41.5)
        XCTAssertEqual(VerseRunner.transcriptObject(turn.event, lang: "en", fields: fields, wall0: 0)?["lag_s"] as? Double, 41.5)
        XCTAssertEqual(VerseRunner.turnFields(turn, now: 4)["lag_s"], .number(0), "never negative")
    }

    /// One tick at a time waits for the run loop; what the others heard is not lost.
    func testTicksDoNotPileUp() {
        let box = VerseRunner.TickBox()
        XCTAssertTrue(box.offer(1, -50))
        XCTAssertFalse(box.offer(2, -20))
        XCTAssertFalse(box.offer(3, nil))
        XCTAssertEqual(box.take()?.t, 1, "the results queued behind it are later: it keeps its time")
        XCTAssertNil(box.take())
        XCTAssertTrue(box.offer(4, -60))
        let next = box.take()
        XCTAssertEqual(next?.t, 4)
        XCTAssertEqual(next?.db, -20)
        XCTAssertTrue(box.offer(5, nil))
        XCTAssertNil(box.take()?.db)
    }

    /// No fields: the line is exactly today's. A partial carries `continues` (never `closed_by`), and nothing without it.
    func testLinesWithoutFieldsAreUnchanged() {
        let ev = OutboundEvent.turn(turnID: "r1", speaker: .remote, text: "what is your notice period", addressee: .me, tAudioEnd: 2.0, kind: .question)
        let plain = TurnEngine.Timed(at: 2.3, event: ev, lang: "en")
        XCTAssertTrue(VerseRunner.turnFields(plain).isEmpty)
        XCTAssertEqual(VerseRunner.wireLine(ev, lang: "en", fields: [:]), ev.jsonLine(lang: "en"))
        let partialEvent = OutboundEvent.partial(turnID: "r1", speaker: .remote, text: "what is", cue: true, tAudioEnd: 1.0)
        let partial = TurnEngine.Timed(at: 1.0, event: partialEvent, continues: "r0", closedBy: .quiet)
        XCTAssertEqual(VerseRunner.turnFields(partial), ["continues": "r0"], "a partial never says why it closed")
        let po = object(VerseRunner.wireLine(partialEvent, lang: "en", fields: VerseRunner.turnFields(partial)))
        XCTAssertEqual(po["continues"] as? String, "r0")
        XCTAssertEqual(po["type"] as? String, "partial")
        XCTAssertNil(po["closed_by"])
        let plainPartial = TurnEngine.Timed(at: 1.0, event: partialEvent, lang: "en")
        XCTAssertTrue(VerseRunner.turnFields(plainPartial).isEmpty)
        XCTAssertEqual(VerseRunner.wireLine(partialEvent, lang: "en", fields: VerseRunner.turnFields(plainPartial)), partialEvent.jsonLine(lang: "en"),
                       "a partial that continues nothing is today's line")
        let closed = TurnEngine.Timed(at: 2.3, event: ev, lang: "en", closedBy: .quiet)
        let o = object(VerseRunner.wireLine(ev, lang: "en", fields: VerseRunner.turnFields(closed)))
        XCTAssertEqual(o["closed_by"] as? String, "quiet")
        XCTAssertNil(o["continues"], "absent, not null")
    }
}

extension Array where Element == TurnEngine.Timed {
    /// Every turn event with the assembly fields (`continues`, `closed_by`).
    var turnFields: [(at: Double, id: String, speaker: Speaker, text: String, continues: String?, closedBy: TurnCloseReason?)] {
        compactMap {
            if case .turn(let id, let sp, let text, _, _, _) = $0.event { return ($0.at, id, sp, text, $0.continues, $0.closedBy) }
            return nil
        }
    }
}
