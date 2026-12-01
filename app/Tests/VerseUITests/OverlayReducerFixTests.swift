import Foundation
import VerseTurns
@testable import VerseUI
import XCTest

/// Reducer rules for split utterances and non-answer lines: a continuation keeps the card on screen until its own SAY line,
/// an acknowledgement line never opens or replaces a card, a fragment never blocks the late card of the turn before it, and
/// the state names the newest remote turn that has no card. All lines are short scripted JSON, as the runner hands them over.
@MainActor
final class OverlayReducerFixTests: XCTestCase {

    private func model() -> OverlayModel {
        let m = OverlayModel(config: OverlayConfig(cardTimeout: .infinity), clock: { 1000 })
        m.sessionStarting(lang: "en")
        m.apply(status("ready"))
        m.apply(.metric(obj(["type": "metric", "stage": "session_t0", "turn_id": ""])))
        return m
    }

    /// A remote turn with the optional wire fields `continues` and `closed_by`.
    private func remote(_ id: String, _ text: String, kind: String = "question", continues: String? = nil,
                        closedBy: String? = nil, addressee: String = "me") -> RunnerEvent {
        var d: [String: Any] = ["type": "turn", "turn_id": id, "speaker": "remote", "text": text, "addressee": addressee, "kind": kind,
                                "t_audio_end": 1.0, "dir": "to_brain"]
        if let continues { d["continues"] = continues }
        if let closedBy { d["closed_by"] = closedBy }
        return .outbound(obj(d))
    }

    private func ackDelta(_ id: String, _ tid: String, _ text: String) -> RunnerEvent {
        .brain(obj(["type": "delta", "id": id, "turn_id": tid, "tier": "F", "text": text, "line_done": true, "ack": true]))
    }

    private func say(_ m: OverlayModel, _ id: String, _ tid: String, _ line: String, tier: String = "F") {
        for e in stream(id, tid, tier, line) { m.apply(e) }
    }

    // MARK: 1. continuation keeps the card

    func testContinuationKeepsTheCardUntilItsOwnSayLine() throws {
        let m = model()
        m.apply(remote("r1", "How did you plan the"))
        say(m, "f1", "r1", "SAY: I plan in short loops.")
        say(m, "f1", "r1", "- weekly check-ins")

        m.apply(remote("r2", "How did you plan the rollout for the second team", continues: "r1", closedBy: "quiet"))
        var card = try XCTUnwrap(m.state.card, "the card stays on screen")
        XCTAssertEqual(card.turnID, "r1")
        XCTAssertEqual(card.say, "I plan in short loops.", "no reset to an empty thinking card")
        XCTAssertEqual(card.bullets, ["weekly check-ins"])

        // an unselected S, and points before any SAY line, change nothing yet
        say(m, "s2", "r2", "SAY: speculative", tier: "S")
        say(m, "f2", "r2", "- staged by region")
        XCTAssertEqual(m.state.card?.turnID, "r1")
        XCTAssertEqual(m.state.card?.say, "I plan in short loops.")

        // the first SAY line of the new turn: the card becomes its card
        say(m, "f2", "r2", "SAY: We rolled out one region at a time.")
        card = try XCTUnwrap(m.state.card)
        XCTAssertEqual(card.turnID, "r2")
        XCTAssertEqual(card.question, "How did you plan the rollout for the second team")
        XCTAssertEqual(card.say, "We rolled out one region at a time.")
        XCTAssertEqual(card.bullets, ["staged by region"])
    }

    func testContinuationChainAndInterruptions() throws {
        // a chain: r3 continues r2, which still waits; the r1 card stays until r3's SAY line
        let m = model()
        m.apply(remote("r1", "What did you"))
        say(m, "f1", "r1", "SAY: First answer.")
        m.apply(remote("r2", "What did you build", continues: "r1"))
        m.apply(remote("r3", "What did you build last year", continues: "r2"))
        XCTAssertEqual(m.state.card?.say, "First answer.")
        say(m, "f2", "r2", "SAY: Stale piece answer.")
        XCTAssertEqual(m.state.card?.turnID, "r1", "the superseded piece never takes the card")
        say(m, "f3", "r3", "SAY: A billing service.")
        XCTAssertEqual(m.state.card?.turnID, "r3")
        XCTAssertEqual(m.state.card?.say, "A billing service.")

        // a plain question while a continuation waits: it opens its own card, and the waiting piece never takes over
        let p = model()
        p.apply(remote("r1", "Tell me about"))
        say(p, "f1", "r1", "SAY: First answer.")
        p.apply(remote("r2", "Tell me about the team", continues: "r1"))
        p.apply(remote("r3", "Which database do you use?"))
        XCTAssertEqual(p.state.card?.turnID, "r3")
        XCTAssertNil(p.state.card?.say)
        say(p, "f2", "r2", "SAY: Late piece answer.")
        XCTAssertEqual(p.state.card?.turnID, "r3")

        // `continues` naming a turn that is not on screen: today's behaviour, a fresh card
        let q = model()
        q.apply(remote("r1", "What is your notice period?"))
        say(q, "f1", "r1", "SAY: One month.")
        q.apply(remote("r5", "and the start date", continues: "r4"))
        XCTAssertEqual(q.state.card?.turnID, "r5")
        XCTAssertNil(q.state.card?.say)

        // no `continues`: a fresh card as before
        let n = model()
        n.apply(remote("r1", "What is your notice period?"))
        say(n, "f1", "r1", "SAY: One month.")
        n.apply(remote("r2", "And when could you start?"))
        XCTAssertEqual(n.state.card?.turnID, "r2")
        XCTAssertNil(n.state.card?.say)
    }

    // MARK: 2. acknowledgement lines

    func testAckDeltaNeverOpensOrReplacesACard() throws {
        let m = model()
        m.apply(remote("r58", "What tools do you use for tracing?"))
        say(m, "f1", "r58", "SAY: Mostly open tracing libraries.")
        m.apply(remote("r59", "Let me just share my screen", kind: "statement"))
        m.apply(ackDelta("f2", "r59", "SAY: Sure, go ahead."))
        XCTAssertEqual(m.state.card?.turnID, "r58", "an acknowledgement opens no card")
        XCTAssertEqual(m.state.card?.say, "Mostly open tracing libraries.")

        // on a card-now turn it opens nothing either
        m.apply(ackDelta("f3", "now-1", "SAY: Sure."))
        XCTAssertEqual(m.state.card?.turnID, "r58")

        // a statement whose card is open (a bank hit) keeps its opener
        let b = OverlayModel(config: OverlayConfig(cardTimeout: .infinity),
                             bank: ["b1": BankOpener(opener: "Happy to walk through it.", points: [])], clock: { 1000 })
        b.sessionStarting(lang: "en")
        b.apply(remote("r60", "I would like to hear about the project", kind: "statement"))
        b.apply(.brain(obj(["type": "bank_hit", "turn_id": "r60", "bank_id": "b1", "via": "embed"])))
        XCTAssertEqual(b.state.card?.say, "Happy to walk through it.")
        b.apply(ackDelta("f4", "r60", "SAY: Sounds good."))
        XCTAssertEqual(b.state.card?.say, "Happy to walk through it.", "an acknowledgement never replaces a card's text")

        // without the flag the reclassified statement still opens its card
        m.apply(remote("r61", "So you have run that at scale", kind: "statement"))
        say(m, "f5", "r61", "SAY: Yes, for two years.")
        XCTAssertEqual(m.state.card?.turnID, "r61")
    }

    // MARK: 3. fragments do not move the newest turn

    func testFragmentDoesNotBlockTheLateCardOfTheTurnBeforeIt() throws {
        let m = model()
        m.apply(remote("r10", "We had a large migration last spring", kind: "statement"))
        m.apply(remote("r11", "and so", kind: "fragment"))
        say(m, "f1", "r10", "SAY: That sounds like a big project.")
        XCTAssertEqual(m.state.card?.turnID, "r10", "a fragment just before the SAY line does not block the card")

        // the same for a late bank hit
        let b = OverlayModel(config: OverlayConfig(cardTimeout: .infinity),
                             bank: ["b1": BankOpener(opener: "Short version first.", points: [])], clock: { 1000 })
        b.sessionStarting(lang: "en")
        b.apply(remote("r20", "I want to hear about your last role", kind: "statement"))
        b.apply(remote("r21", "like", kind: "fragment"))
        b.apply(.brain(obj(["type": "bank_hit", "turn_id": "r20", "bank_id": "b1", "via": "embed"])))
        XCTAssertEqual(b.state.card?.turnID, "r20")

        // a newer non-fragment turn still wins over the late one
        let n = model()
        n.apply(remote("r30", "We had a large migration", kind: "statement"))
        n.apply(remote("r31", "We also changed vendors", kind: "statement"))
        say(n, "f1", "r30", "SAY: stale")
        XCTAssertNil(n.state.card)
    }

    // MARK: 5. newest unanswered remote turn

    func testNewestUnansweredRemoteTurn() throws {
        let m = model()
        XCTAssertNil(m.state.newestUnansweredRemoteTurnID)
        m.apply(remote("r1", "What did you ship last quarter?"))
        XCTAssertNil(m.state.newestUnansweredRemoteTurnID, "the question has its card")

        m.apply(remote("r2", "We ship every week here", kind: "statement"))
        XCTAssertEqual(m.state.newestUnansweredRemoteTurnID, "r2")
        m.apply(remote("r3", "and the", kind: "fragment"))
        XCTAssertEqual(m.state.newestUnansweredRemoteTurnID, "r2", "a fragment is not counted")
        m.apply(ackDelta("f1", "r2", "SAY: Nice."))
        XCTAssertEqual(m.state.newestUnansweredRemoteTurnID, "r2", "an acknowledgement is no card")
        say(m, "f2", "r2", "SAY: Weekly works well for me.")
        XCTAssertEqual(m.state.card?.turnID, "r2")
        XCTAssertNil(m.state.newestUnansweredRemoteTurnID, "the reclassified statement has its card")

        // a continuation waiting for its SAY line has no card of its own yet
        m.apply(remote("r4", "We ship every week here and on", continues: "r2"))
        XCTAssertEqual(m.state.card?.turnID, "r2")
        XCTAssertEqual(m.state.newestUnansweredRemoteTurnID, "r4")
        say(m, "f4", "r4", "SAY: Fridays are fine.")
        XCTAssertNil(m.state.newestUnansweredRemoteTurnID)

        // a card-now answer covers the newest turn
        m.apply(remote("r5", "That is our release rhythm", kind: "statement"))
        XCTAssertEqual(m.state.newestUnansweredRemoteTurnID, "r5")
        say(m, "f5", "now-1", "SAY: Got it.")
        XCTAssertEqual(m.state.card?.turnID, "now-1")
        XCTAssertNil(m.state.newestUnansweredRemoteTurnID)
    }

    /// A turn addressed to someone else is not the turn Regenerate falls back to.
    func testNewestUnansweredRemoteTurnSkipsTurnsAddressedToSomeoneElse() throws {
        let m = model()
        m.apply(remote("r1", "We ship every week here", kind: "statement"))
        XCTAssertEqual(m.state.newestUnansweredRemoteTurnID, "r1")
        m.apply(remote("r2", "Dana, could you update the board on the launch plan?", kind: "question", addressee: "other"))
        XCTAssertNil(m.state.card, "no card for a question put to someone else")
        XCTAssertEqual(m.state.newestUnansweredRemoteTurnID, "r1", "the turn for someone else is skipped")
        m.apply(remote("r3", "Dana will cover that, she owns the plan", kind: "statement", addressee: "other"))
        XCTAssertEqual(m.state.newestUnansweredRemoteTurnID, "r1")

        let only = model()
        only.apply(remote("r9", "Dana, how is the launch plan coming?", kind: "statement", addressee: "other"))
        XCTAssertNil(only.state.newestUnansweredRemoteTurnID, "nothing of ours to answer")
    }
}
