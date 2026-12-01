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

    /// A model with two prepared openers.
    private func bankModel() -> OverlayModel {
        let m = OverlayModel(config: OverlayConfig(cardTimeout: .infinity),
                             bank: ["b1": BankOpener(opener: "Here is the short version of my background.", points: ["Bank point one."]),
                                    "b2": BankOpener(opener: "Happy to walk through the plan.", points: [])],
                             clock: { 1000 })
        m.sessionStarting(lang: "en")
        m.apply(status("ready"))
        m.apply(.metric(obj(["type": "metric", "stage": "session_t0", "turn_id": ""])))
        return m
    }

    private func bankHit(_ tid: String, _ bid: String) -> RunnerEvent {
        .brain(obj(["type": "bank_hit", "turn_id": tid, "bank_id": bid, "via": "embed"]))
    }

    func testContinuationBankOpenerDoesNotReplaceAnAnswerOnScreen() throws {
        // the card shows F's own answer; the tail piece gets a bank hit: the card keeps its answer
        let m = bankModel()
        m.apply(remote("r1", "What was the hardest part of the migration you led"))
        say(m, "f1", "r1", "SAY: Moving the billing data without downtime.")
        m.apply(remote("r2", "can you say a bit more about that", continues: "r1", closedBy: "quiet"))
        m.apply(bankHit("r2", "b1"))
        var card = try XCTUnwrap(m.state.card)
        XCTAssertEqual(card.turnID, "r1", "a bank opener alone does not take the card from an F answer")
        XCTAssertEqual(card.say, "Moving the billing data without downtime.")
        XCTAssertEqual(card.sayTier, "F")

        // the continuation's own F answer takes the card
        say(m, "f2", "r2", "SAY: We ran both stores side by side for a month.")
        card = try XCTUnwrap(m.state.card)
        XCTAssertEqual(card.turnID, "r2")
        XCTAssertEqual(card.say, "We ran both stores side by side for a month.")

        // the hit lands before the turn line (the brain's matcher runs on the partial): the turn line does not promote it either
        let e = bankModel()
        e.apply(remote("r1", "How do you test the release pipeline"))
        say(e, "f1", "r1", "SAY: Every change runs the full smoke suite.")
        e.apply(bankHit("r2", "b1"))
        e.apply(remote("r2", "tell me a little about that", continues: "r1"))
        XCTAssertEqual(e.state.card?.turnID, "r1")
        XCTAssertEqual(e.state.card?.say, "Every change runs the full smoke suite.")
    }

    func testContinuationBankOpenerStillTakesACardWithoutAnAnswerOfItsOwn() throws {
        // the card on screen shows only its own bank opener: the continuation's opener takes over as before
        let m = bankModel()
        m.apply(remote("r1", "So tell me about"))
        m.apply(bankHit("r1", "b1"))
        XCTAssertEqual(m.state.card?.sayTier, "P")
        m.apply(remote("r2", "So tell me about the plan for next quarter", continues: "r1"))
        m.apply(bankHit("r2", "b2"))
        XCTAssertEqual(m.state.card?.turnID, "r2")
        XCTAssertEqual(m.state.card?.say, "Happy to walk through the plan.")

        // the card on screen has no SAY line yet: the continuation's opener takes over as before
        let n = bankModel()
        n.apply(remote("r1", "Could you walk me through"))
        n.apply(remote("r2", "Could you walk me through the plan", continues: "r1"))
        XCTAssertEqual(n.state.card?.turnID, "r1")
        n.apply(bankHit("r2", "b2"))
        XCTAssertEqual(n.state.card?.turnID, "r2")
        XCTAssertEqual(n.state.card?.say, "Happy to walk through the plan.")

        // a turn that is not a continuation opens its own card with the opener as before, whatever the card on screen shows
        let q = bankModel()
        q.apply(remote("r1", "What was the hardest part of the migration"))
        say(q, "f1", "r1", "SAY: Moving the billing data.")
        q.apply(remote("r2", "Tell me a little about yourself"))
        q.apply(bankHit("r2", "b1"))
        XCTAssertEqual(q.state.card?.turnID, "r2")
        XCTAssertEqual(q.state.card?.say, "Here is the short version of my background.")
    }

    // MARK: 1b. a held-back continuation opener is never stuck

    /// `bankModel` on a clock the test moves (for `tick`).
    private func bankModel(clock c: Clock) -> OverlayModel {
        let m = OverlayModel(config: OverlayConfig(cardTimeout: .infinity),
                             bank: ["b1": BankOpener(opener: "Here is the short version of my background.", points: ["Bank point one."]),
                                    "b2": BankOpener(opener: "Happy to walk through the plan.", points: [])],
                             clock: { c.t })
        m.sessionStarting(lang: "en")
        m.apply(status("ready"))
        m.apply(.metric(obj(["type": "metric", "stage": "session_t0", "turn_id": ""])))
        return m
    }

    /// One of the brain's per-call metrics (`Call._stage` and the launch drops), as the runner hands it over.
    private func callMetric(_ stage: String, _ tid: String, tier: String, id: String? = nil) -> RunnerEvent {
        var d: [String: Any] = ["type": "metric", "turn_id": tid, "stage": stage, "t": 1.0, "tier": tier]
        if let id { d["id"] = id }
        return .brain(obj(d))
    }

    /// r1's card shows its F answer; r2 continues r1 and has a bank hit (b2) but no SAY line of its own yet.
    private func heldOpener(_ c: Clock) -> OverlayModel {
        let m = bankModel(clock: c)
        m.apply(remote("r1", "Which part of the launch did you own"))
        say(m, "f1", "r1", "SAY: I owned the payments cutover.")
        m.apply(remote("r2", "and what would you change in the plan next time", continues: "r1", closedBy: "quiet"))
        m.apply(bankHit("r2", "b2"))
        XCTAssertEqual(m.state.card?.turnID, "r1", "the opener is held back first")
        XCTAssertEqual(m.state.card?.say, "I owned the payments cutover.")
        return m
    }

    func testHeldContinuationOpenerGivesWayToItsOwnFastAnswer() throws {
        let c = Clock()
        let m = heldOpener(c)
        c.t += 1; m.tick()
        XCTAssertEqual(m.state.card?.turnID, "r1", "within the wait the opener does not flash over the answer on screen")
        say(m, "f2", "r2", "SAY: I would start the dry runs a week earlier.")
        let card = try XCTUnwrap(m.state.card)
        XCTAssertEqual(card.turnID, "r2")
        XCTAssertEqual(card.say, "I would start the dry runs a week earlier.")
        XCTAssertEqual(card.sayTier, "F")
    }

    func testHeldContinuationOpenerTakesTheCardWhenItsFastCallEndsWithoutASayLine() throws {
        // F finished with nothing it could show (a sentinel, an error): its `done` metric ends the wait at once
        let c = Clock()
        let m = heldOpener(c)
        say(m, "f2", "r2", "SAY: NONE")
        XCTAssertEqual(m.state.card?.turnID, "r1")
        m.apply(callMetric("done", "r2", tier: "F", id: "f2"))
        var card = try XCTUnwrap(m.state.card)
        XCTAssertEqual(card.turnID, "r2")
        XCTAssertEqual(card.say, "Happy to walk through the plan.")
        XCTAssertEqual(card.sayTier, "P")
        XCTAssertEqual(card.question, "and what would you change in the plan next time")

        // F was never launched (the client-side token bucket was empty): no F is coming either
        let n = heldOpener(Clock())
        n.apply(callMetric("dropped_rate_bucket", "r2", tier: "F"))
        card = try XCTUnwrap(n.state.card)
        XCTAssertEqual(card.turnID, "r2")
        XCTAssertEqual(card.sayTier, "P")

        // the fast call ended before the hit landed: the opener takes the card as soon as it lands
        let e = bankModel(clock: Clock())
        e.apply(remote("r1", "Which part of the launch did you own"))
        say(e, "f1", "r1", "SAY: I owned the payments cutover.")
        e.apply(remote("r2", "and what would you change in the plan next time", continues: "r1"))
        e.apply(callMetric("done", "r2", tier: "F", id: "f2"))
        XCTAssertEqual(e.state.card?.turnID, "r1")
        e.apply(bankHit("r2", "b2"))
        XCTAssertEqual(e.state.card?.turnID, "r2")
        XCTAssertEqual(e.state.card?.say, "Happy to walk through the plan.")

        // the end of a speculative S that was not selected, of the hidden verdict check (V), of D, or of another turn's F says
        // nothing about this turn's fast answer: the opener still waits
        let w = heldOpener(Clock())
        w.apply(callMetric("done", "r2", tier: "S", id: "s9"))
        w.apply(callMetric("done", "r2", tier: "V", id: "v2"))
        w.apply(callMetric("done", "r1", tier: "F", id: "f1"))
        w.apply(callMetric("dropped_rate_bucket", "r2", tier: "D"))
        XCTAssertEqual(w.state.card?.turnID, "r1")
        XCTAssertEqual(w.state.card?.say, "I owned the payments cutover.")
    }

    func testHeldContinuationOpenerTakesTheCardWhenDArrives() throws {
        // D confirms the opener (OPENER_OK) and streams its points: the card becomes r2's, the opener with D's points
        let c = Clock()
        let m = heldOpener(c)
        m.apply(.brain(obj(["type": "opener_status", "turn_id": "r2", "ok": true])))
        XCTAssertEqual(m.state.card?.turnID, "r1", "the opener status alone is no line on screen")
        say(m, "d2", "r2", "- Book the vendor review before the freeze.", tier: "D")
        var card = try XCTUnwrap(m.state.card)
        XCTAssertEqual(card.turnID, "r2")
        XCTAssertEqual(card.say, "Happy to walk through the plan.")
        XCTAssertEqual(card.sayTier, "P")
        XCTAssertEqual(card.deepPoints, ["Book the vendor review before the freeze."])

        // D corrects the opener (OPENER_WRONG): its first line is the card's SAY line
        let n = heldOpener(Clock())
        n.apply(.brain(obj(["type": "opener_status", "turn_id": "r2", "ok": false])))
        say(n, "d2", "r2", "SAY: I would cut the scope of the first release.", tier: "D")
        card = try XCTUnwrap(n.state.card)
        XCTAssertEqual(card.turnID, "r2")
        XCTAssertEqual(card.say, "I would cut the scope of the first release.")
        XCTAssertEqual(card.sayTier, "D")

        // F arrives after D took the card: its SAY line replaces the opener on the same card, as on any turn
        say(m, "f2", "r2", "SAY: I would start the dry runs a week earlier.")
        XCTAssertEqual(m.state.card?.turnID, "r2")
        XCTAssertEqual(m.state.card?.sayTier, "F")
    }

    func testHeldContinuationOpenerTakesTheCardAfterABoundedWait() throws {
        // no signal at all (every call of the turn lost): the opener takes the card once the wait has passed
        let c = Clock()
        let m = heldOpener(c)
        let wait = m.config.continuationOpenerWait
        XCTAssertEqual(wait, 3)
        c.t += wait - 0.5; m.tick()
        XCTAssertEqual(m.state.card?.turnID, "r1")
        c.t += 0.5; m.tick()
        let card = try XCTUnwrap(m.state.card)
        XCTAssertEqual(card.turnID, "r2")
        XCTAssertEqual(card.say, "Happy to walk through the plan.")

        // the hit landed before the turn line (Swift's matcher runs on the piece): the wait starts at the turn line, when the
        // brain launches F
        let d = Clock()
        let e = bankModel(clock: d)
        e.apply(remote("r1", "Which part of the launch did you own"))
        say(e, "f1", "r1", "SAY: I owned the payments cutover.")
        e.apply(bankHit("r2", "b2"))
        d.t += 10; e.tick()
        e.apply(remote("r2", "and what would you change in the plan next time", continues: "r1"))
        XCTAssertEqual(e.state.card?.turnID, "r1", "the time before the turn line does not count")
        d.t += wait - 0.5; e.tick()
        XCTAssertEqual(e.state.card?.turnID, "r1")
        d.t += 0.5; e.tick()
        XCTAssertEqual(e.state.card?.turnID, "r2")

        // the wait ran out while the brain rejected the opener (`bank_verdict agree:false`): nothing to show, the card stays
        // until r2's own SAY line
        let r = Clock()
        let v = heldOpener(r)
        v.apply(.brain(obj(["type": "bank_verdict", "turn_id": "r2", "bank_id": "b2", "agree": false])))
        r.t += wait; v.tick()
        XCTAssertEqual(v.state.card?.turnID, "r1")
        say(v, "f2", "r2", "SAY: I would start the dry runs a week earlier.")
        XCTAssertEqual(v.state.card?.turnID, "r2")
        XCTAssertEqual(v.state.card?.sayTier, "F")
    }

    func testTailContinuationKeepsTheCardOnScreen() throws {
        // the brain dropped the continuation as a tail (it asks nothing new): nothing is launched for it, the card on screen
        // stays, and its opener never takes over, however long it waits
        let c = Clock()
        let m = heldOpener(c)
        m.apply(callMetric("dropped_tail", "r2", tier: "F"))
        c.t += 30; m.tick()
        m.apply(callMetric("done", "r2", tier: "F", id: "f2"))
        m.apply(bankHit("r2", "b2"))
        XCTAssertEqual(m.state.card?.turnID, "r1")
        XCTAssertEqual(m.state.card?.say, "I owned the payments cutover.")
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
