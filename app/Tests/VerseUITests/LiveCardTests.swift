import AppKit
import SwiftUI
import VerseTurns
@testable import VerseUI
import XCTest

/// The cards of the short-answer route on the island, driven by the messages of `protocol/messages.json` and by variations of them.
@MainActor
final class LiveCardTests: XCTestCase {
    private final class Clock { var t: TimeInterval = 1000 }

    private struct Island {
        var model: OverlayModel
        var clock: Clock

        @MainActor func card(_ id: String, _ state: String, rev: Int = 1, turn: String = "r1", ask: String? = nil, say: String? = nil, points: [String] = [],
                             add: String? = nil, covered: [Int] = [], origin: String = "auto", reason: String? = nil) {
            var o: [String: JSONValue] = ["type": "card", "card_id": .string(id), "turn_id": .string(turn), "rev": .number(Double(rev)), "origin": .string(origin),
                                          "state": .string(state), "points": .array(points.map { .string($0) }), "covered": .array(covered.map { .number(Double($0)) })]
            if let ask { o["ask"] = .string(ask) }
            if let say { o["say"] = .string(say) }
            if let add { o["add"] = .string(add) }
            if let reason { o["reason"] = .string(reason) }
            model.apply(.brain(o))
        }

        @MainActor func turn(_ id: String, _ speaker: String, _ text: String, addressee: String = "unknown") {
            model.apply(.outbound(["type": "turn", "turn_id": .string(id), "speaker": .string(speaker), "text": .string(text), "addressee": .string(addressee),
                                   "kind": "statement", "t_audio_end": .number(1)]))
        }

        @MainActor func ready(_ route: String, card: Bool = true) {
            model.apply(.brain(["type": "status", "state": "ready", "message": "warm", "answer_route": .string(route), "capabilities": .array(card ? ["card"] : [])]))
        }

        @MainActor func after(_ seconds: TimeInterval) {
            clock.t += seconds
            model.tick()
        }

        @MainActor var say: String? { model.state.card?.say }
        @MainActor var note: KeyNote? { model.state.keyNote }
        @MainActor var phase: ShortCard.Phase? { model.state.card?.short?.phase }
    }

    private func island(_ route: AnswerRoute = .single) -> Island {
        let clock = Clock()
        let m = OverlayModel(config: OverlayConfig(), clock: { clock.t })
        m.sessionStarting(lang: "en", session: "harbour", answerRoute: route)
        m.apply(.metric(["type": "metric", "stage": "session_t0", "t": .number(1000)]))
        let i = Island(model: m, clock: clock)
        i.ready(route.rawValue)
        return i
    }

    // MARK: the contract

    private struct Example { var name: String; var steps: [(from: String, message: [String: JSONValue])] }

    private func examples() throws -> [Example] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../protocol/messages.json").standardizedFileURL
        guard let spec = JSONValue.decodeObject(try String(contentsOf: url, encoding: .utf8)) else { throw XCTSkip("not an object") }
        return (spec["examples"]?.array ?? []).compactMap { e in
            guard case .object(let o) = e else { return nil }
            let steps = (o["steps"]?.array ?? []).compactMap { s -> (String, [String: JSONValue])? in
                guard case .object(let step) = s, let (from, m) = step.first, case .object(let message) = m else { return nil }
                return (from, message)
            }
            return Example(name: o[string: "name"] ?? "", steps: steps)
        }
    }

    /// Every card of the contract is read with all its fields, and leaves the island as the contract says.
    func testEveryExampleOfTheContract() throws {
        let all = try examples()
        var cards = 0, checked: Set<String> = []
        for e in all where e.steps.contains(where: { $0.message.type == "card" }) {
            let i = island()
            for (from, o) in e.steps {
                i.clock.t += 0.2
                switch (from, o.type) {
                case ("app", "turn"): i.model.apply(.outbound(o))
                case ("app", "control") where o[string: "action"] == "card_now": i.model.cardNowAsked()
                case ("brain", _): i.model.apply(.brain(o))
                default: break
                }
                guard o.type == "card" else { continue }
                cards += 1
                let m = try XCTUnwrap(CardMessage(o), e.name)
                XCTAssertEqual([m.id, m.turnID, m.state.rawValue, m.origin.rawValue], [o[string: "card_id"], o[string: "turn_id"], o[string: "state"], o[string: "origin"]], e.name)
                XCTAssertEqual([m.ask, m.say, m.add, m.reason?.rawValue], [o[string: "ask"], o[string: "say"], o[string: "add"], o[string: "reason"]], e.name)
                XCTAssertEqual(m.points.count, o["points"]?.array?.count, e.name)
                if let say = m.say {
                    XCTAssertEqual(i.say, say, e.name)
                    XCTAssertEqual(i.model.state.card?.question, m.ask ?? "", e.name)
                    XCTAssertEqual(i.model.state.card?.struck, m.covered, e.name)
                    XCTAssertEqual(i.model.state.card?.short?.add, m.add, e.name)
                }
                checked.insert(m.state.rawValue)
            }
            guard let last = e.steps.last(where: { $0.message.type == "card" }).flatMap({ CardMessage($0.message) }) else { continue }
            switch last.state {
            case .partial, .final: break
            case .nofact:
                XCTAssertEqual(i.phase, .nothingInNotes, e.name)
                XCTAssertEqual(i.note, .notInNotes, e.name)
            case .hint:
                XCTAssertNil(i.model.state.card, e.name)
                XCTAssertEqual(i.note, .hint(last.ask ?? ""), e.name)
            case .waiting: XCTFail("a card without an end: \(e.name)")
            case .none where e.steps.contains { $0.message.type == "answer_route" }: XCTAssertNil(i.model.state.card, e.name)
            case .none:
                XCTAssertNil(i.model.state.card, e.name)
                XCTAssertEqual(i.note, last.reason == .failed ? .noAnswer : last.reason == .nothingHeard ? .nothingHeard : nil, e.name)
            }
        }
        XCTAssertEqual(checked, ["waiting", "partial", "final", "nofact", "hint", "none"])
        XCTAssertGreaterThan(cards, 40)
    }

    // MARK: what stays on screen

    func testAHeaderNeverTakesTheAnswerAway() {
        let i = island()
        i.card("k1", "final", ask: "One", say: "First.")
        i.card("k2", "waiting", turn: "r2", ask: "Two")
        XCTAssertEqual(i.say, "First.", "the old card stays until the new one has a line")
        XCTAssertEqual(i.model.state.activity, .thinking)
        i.card("k2", "none", turn: "r2", reason: "withdrawn")
        XCTAssertEqual(i.say, "First.")
        XCTAssertEqual(i.model.state.activity, .listening)
        XCTAssertNil(i.note, "withdrawn says nothing")
        i.card("k3", "waiting", turn: "r3", ask: "Three")
        i.card("k3", "partial", turn: "r3", ask: "Three", say: "Third.")
        XCTAssertEqual(i.say, "Third.")
    }

    func testAHeaderAloneShowsAndClosesAgain() {
        let i = island()
        i.card("k1", "waiting", ask: "One")
        XCTAssertEqual(i.phase, .waiting)
        XCTAssertEqual(i.model.state.card?.question, "One")
        i.card("k1", "none", rev: 2, reason: "failed")
        XCTAssertNil(i.model.state.card)
        XCTAssertEqual(i.note, .noAnswer)
        i.after(4)
        XCTAssertNil(i.note)
    }

    func testOldLostAndRepeatedMessages() {
        let i = island()
        i.card("k1", "waiting", ask: "One")
        i.card("k1", "waiting", rev: 3, turn: "r2", ask: "One and more")      // rev 2 was lost
        i.card("k1", "partial", rev: 1, ask: "One", say: "Too late.")
        XCTAssertEqual(i.model.state.card?.question, "One and more")
        XCTAssertNil(i.say)
        i.card("k1", "final", rev: 3, turn: "r2", ask: "One and more", say: "Yes.", points: ["A."])
        i.card("k1", "final", rev: 3, turn: "r2", ask: "One and more", say: "Yes.", points: ["A."])
        i.card("k1", "waiting", rev: 3, turn: "r2", ask: "One and more")
        i.card("k1", "none", rev: 3, turn: "r2", reason: "failed")
        XCTAssertEqual(i.say, "Yes.", "after its SAY line a card only grows")
        XCTAssertEqual(i.model.history.entries.count, 1)
    }

    func testAnOlderCardGrowsInTheHistoryOnly() {
        let i = island()
        i.card("k1", "final", ask: "One", say: "First.", points: ["A."])
        i.card("k2", "final", turn: "r2", ask: "Two", say: "Second.")
        i.card("k1", "final", ask: "One", say: "First.", points: ["A."], covered: [0])
        XCTAssertEqual(i.say, "Second.")
        XCTAssertEqual(i.model.history.entries.map(\.card.say), ["First.", "Second."])
        XCTAssertEqual(i.model.history.entries.first?.card.struck, [0])
    }

    /// The brain sends a card again when he has said one of its points, also long after the island let go of it.
    func testAnAnswerThatLeftTheIslandDoesNotComeBackByItself() {
        let gone = island()
        gone.card("k1", "final", ask: "One", say: "First.", points: ["A."])
        gone.card("k2", "nofact", turn: "r2", ask: "Two")
        gone.card("k1", "final", ask: "One", say: "First.", points: ["A."], covered: [0])
        XCTAssertEqual(gone.phase, .nothingInNotes)
        gone.after(6)
        XCTAssertNil(gone.model.state.card)
        gone.card("k3", "hint", turn: "r3", ask: "Three")
        gone.card("k1", "final", ask: "One", say: "First.", points: ["A.", "B."], covered: [0])
        XCTAssertNil(gone.model.state.card)
        XCTAssertEqual(gone.note, .hint("Three"), "and it takes no message away")
        XCTAssertEqual(gone.model.history.entries.map(\.card.struck), [[0]], "Back finds it as it is now")
        gone.card("k4", "final", turn: "r4", ask: "Four", say: "Fourth.")
        XCTAssertEqual(gone.say, "Fourth.")

        let closed = island()
        closed.card("k1", "partial", ask: "One", say: "First.")
        closed.card("k2", "final", turn: "r2", ask: "Two", say: "Second.")
        closed.model.collapse()
        closed.card("k1", "final", ask: "One", say: "First.", points: ["A."])
        XCTAssertNil(closed.model.state.card, "he closed the newer one; the older one does not take its place")
        XCTAssertEqual(closed.model.history.entries.first?.card.bullets, ["A."])
    }

    /// The first line of an answer is news however late it comes: it was never on the island.
    func testALateFirstLineStillShowsAfterNotInYourNotes() {
        let i = island()
        i.card("k1", "waiting", ask: "One")
        i.card("k2", "nofact", turn: "r2", ask: "Two")
        i.after(6)
        i.card("k1", "partial", ask: "One", say: "First.")
        XCTAssertEqual(i.say, "First.")
    }

    /// He pressed a key and a newer question is answered first: his answer still comes to the island, once.
    func testAnAnswerHeAskedForShowsOverANewerCard() {
        for origin in ["now", "regenerate"] {
            let i = island()
            i.model.regenerateActions = { _ in true }
            i.turn("r1", "remote", "So how did you move the timetable?")
            i.card("k0", "final", ask: "One", say: "Before.")
            if origin == "now" { i.model.cardNowAsked() } else { i.model.regenerate() }
            i.card("k1", "waiting", ask: "One", origin: origin)
            i.card("k2", "final", turn: "r2", ask: "Two", say: "Second.")
            XCTAssertEqual(i.say, "Second.")
            i.card("k1", "partial", ask: "One", say: "First.", origin: origin)
            XCTAssertEqual(i.say, "First.", origin)
            XCTAssertNil(i.note)
            XCTAssertEqual(i.model.history.entries.map(\.card.say), ["Before.", "Second.", "First."], "Back finds the newer one")
            i.card("k1", "final", ask: "One", say: "First.", points: ["A."], origin: origin)
            XCTAssertEqual(i.model.state.card?.bullets, ["A."])

            i.card("k3", "final", turn: "r3", ask: "Three", say: "Third.")
            i.card("k1", "final", ask: "One", say: "First.", points: ["A."], covered: [0], origin: origin)
            XCTAssertEqual(i.say, "Third.", "sent again it stays in the history")
        }
    }

    func testACardSentAgainDoesNotEndANewPress() {
        for origin in ["now", "regenerate"] {
            let i = island()
            i.model.regenerateActions = { _ in true }
            i.turn("r1", "remote", "So how did you move the timetable?")
            i.card("k1", "final", ask: "One", say: "First.", points: ["A."], origin: origin)
            if origin == "now" { i.model.cardNowAsked() } else { i.model.regenerate() }
            i.card("k1", "final", ask: "One", say: "First.", points: ["A."], covered: [0], origin: origin)
            XCTAssertEqual(i.model.state.card?.struck, [0])
            if origin == "now" { XCTAssertEqual(i.note, .answering) } else { XCTAssertFalse(i.model.canRegenerate) }
            i.card("k2", "final", ask: "One", say: "Second.", origin: origin)
            XCTAssertNil(i.note)
            XCTAssertTrue(i.model.canRegenerate)
        }
    }

    func testACardHeClosedStaysClosed() {
        let i = island()
        i.card("k1", "waiting", ask: "One")
        i.model.collapse()
        XCTAssertNil(i.model.state.card)
        i.card("k1", "partial", ask: "One", say: "First.")
        XCTAssertNil(i.model.state.card)
        XCTAssertEqual(i.model.history.entries.map(\.card.say), ["First."], "Back still finds it")
        i.card("k2", "final", turn: "r2", say: "Second.")
        XCTAssertEqual(i.say, "Second.")
    }

    func testNotInYourNotesClosesItselfAndLeavesTheOldAnswerInTheHistory() {
        let i = island()
        i.card("k1", "final", ask: "One", say: "First.")
        i.card("k2", "waiting", turn: "r2", ask: "Two")
        i.card("k2", "nofact", turn: "r2", ask: "Two")
        XCTAssertEqual(i.phase, .nothingInNotes)
        XCTAssertNil(i.model.answerOnScreen)
        i.after(5.9)
        XCTAssertEqual(i.phase, .nothingInNotes)
        i.after(0.1)
        XCTAssertNil(i.model.state.card)
        XCTAssertNil(i.note)
        i.model.showEarlierAnswer()
        XCTAssertEqual(i.model.displayState.card?.say, "First.")
    }

    /// He pressed a key, a newer question was answered first, and his notes have nothing for the press: the newer card stays and the wing says it.
    func testAPressWithoutNotesSpeaksInTheWingBesideANewerCard() {
        for origin in ["now", "regenerate", "auto"] {
            let i = island()
            i.model.regenerateActions = { _ in true }
            i.turn("r1", "remote", "So how did you move the timetable?")
            i.card("k0", "final", ask: "One", say: "Before.")
            i.card("k1", "waiting", ask: "One", origin: origin)
            i.card("k2", "final", turn: "r2", ask: "Two", say: "Second.")
            if origin == "now" { i.model.cardNowAsked() } else if origin == "regenerate" { i.model.regenerate() }
            i.card("k1", "nofact", ask: "One", origin: origin)
            XCTAssertEqual(i.say, "Second.", origin)
            guard origin != "auto" else { XCTAssertNil(i.note, "nobody asked"); continue }
            XCTAssertEqual(i.note, .notInNotes, origin)
            XCTAssertEqual(i.model.state.wing?.text, "Not in your notes", origin)
            XCTAssertTrue(i.model.canRegenerate, origin)
            i.after(KeyNote.notInNotes.duration)
            XCTAssertNil(i.note, origin)
            XCTAssertEqual(i.say, "Second.", origin)
            i.card("k1", "nofact", ask: "One", origin: origin)
            XCTAssertNil(i.note, "said once")
        }
    }

    func testAHintChangesOnlyTheWing() {
        let i = island()
        i.card("k1", "final", ask: "One", say: "First.")
        i.card("k2", "hint", turn: "r2", ask: "Your view on night boats")
        XCTAssertEqual(i.say, "First.")
        XCTAssertEqual(i.model.state.wing?.text, "Your view on night boats · ⌥⌘↩")
        i.after(5)
        XCTAssertNil(i.model.state.wing)
    }

    func testMalformedCardsAreIgnoredAndAnAddNeedsASay() {
        let i = island()
        i.card("k1", "partial", ask: "One", points: ["A."], add: "the month")
        i.card("k2", "waiting")
        i.card("k3", "later", say: "x")
        XCTAssertNil(i.model.state.card)
        i.card("k4", "final", say: "Yes.", points: ["1", "2", "3", "4"], add: "the month", covered: [2, 9])
        XCTAssertEqual(i.model.state.card?.bullets, ["1", "2", "3"])
        XCTAssertEqual(i.model.state.card?.struck, [2])
        XCTAssertEqual(ShortCardView(card: i.model.state.card!, scale: 1).rows.map(\.kind), [.point, .point, .said, .add])
    }

    /// A dash is bound to the word before it, and the words he has said are still the same ones.
    func testNoRowBeginsWithADash() {
        let say = "It never stopped – they fixed it — later."
        let shown = ShortCardView.bindingDashes(say)
        XCTAssertFalse(shown.contains(" –") || shown.contains(" —"))
        XCTAssertEqual(shown.split(whereSeparator: \.isWhitespace).count, say.split(whereSeparator: \.isWhitespace).count)
    }

    /// The buttons of a short card are in the band and stay clear of the camera; a narrow card has room for three.
    func testTheButtonsFitTheWing() {
        let notch = NotchMetrics.macBookPro.notchWidth
        XCTAssertEqual([420, 600, 960].map { min(5, CardControlRow.inWing(cardWidth: $0, notchWidth: notch)) }, [3, 5, 5])
        for width in stride(from: AppSettings.cardWidthRange.lowerBound, through: AppSettings.cardWidthRange.upperBound, by: 20) {
            let n = CGFloat(CardControlRow.inWing(cardWidth: width, notchWidth: notch))
            XCTAssertLessThanOrEqual(n * 26 + (n - 1) * CardControlRow.buttonSpacing + VT.Radius.islandShoulder + IslandBand.wingInset(width: width), (width - notch) / 2)
        }
    }

    /// At his width and text size every card within the limits of its lines stays low.
    func testTheTallestCardIsAtMost330Points() {
        _ = NSApplication.shared
        for lang in [InterfaceLanguage.en, .it, .tr] {
            L10nState.shared.apply(lang)
            defer { L10nState.shared.apply(.en) }
            // Three points and an addition besides is more than the brain writes; it may be a little higher.
            for shot in ScreenRenderer.shortCardShots() where shot.name != "short-17-all-lines-and-add" {
                guard let card = shot.state.card else { continue }
                let host = NSHostingView(rootView: ShortCardView(card: card, scale: 1).frame(width: 600))
                XCTAssertLessThanOrEqual(host.fittingSize.height, 330, "\(lang) \(shot.name)")
                XCTAssertGreaterThan(host.fittingSize.height, 40, shot.name)
            }
        }
    }

    // MARK: keys

    func testAPressWaitsForItsCard() {
        let i = island()
        i.model.cardNowAsked()
        XCTAssertEqual(i.note, .answering)
        i.after(8)
        XCTAssertEqual(i.note, .answering, "the brain says how it ends, a second try included")
        i.card("k1", "waiting", ask: "One", origin: "now")
        XCTAssertEqual(i.note, .answering)
        i.card("k1", "partial", ask: "One", say: "First.", origin: "now")
        XCTAssertNil(i.note)
        i.model.cardNowAsked()
        i.card("k2", "none", turn: "", origin: "now", reason: "nothing_heard")
        XCTAssertEqual(i.note, .nothingHeard)
        i.model.cardNowAsked()
        i.after(12)
        XCTAssertEqual(i.note, .noAnswer, "a brain that says nothing at all")
    }

    func testANewAnswerAsksForTheHeardWordsAndEndsOnce() throws {
        let i = island()
        var asked: [RegenerateRequest] = []
        i.model.regenerateActions = { asked.append($0); return true }
        i.turn("r1", "remote", "So how did you move the timetable?")
        i.card("k1", "final", ask: "The timetable", say: "One route at a time.")
        i.turn("r2", "remote", "We opened a second office near the canal.")
        i.model.regenerate()
        XCTAssertEqual(asked.map(\.turn), ["r1"], "a turn without a card needed none: the card on screen is asked again")
        XCTAssertEqual(asked.first?.question, "So how did you move the timetable?")
        XCTAssertEqual(asked.first?.avoid, "One route at a time.")
        XCTAssertFalse(i.model.canRegenerate)
        i.card("k2", "partial", ask: "The timetable", say: "Slowly, line by line.", origin: "regenerate")
        XCTAssertFalse(i.model.canRegenerate)
        i.card("k2", "final", ask: "The timetable", say: "Slowly, line by line.", origin: "regenerate")
        XCTAssertTrue(i.model.canRegenerate)
        XCTAssertEqual(i.model.history.entries.map(\.card.say), ["One route at a time.", "Slowly, line by line."], "the same turn, two answers")
        i.model.regenerate()
        i.card("k3", "none", origin: "regenerate", reason: "failed")
        XCTAssertTrue(i.model.canRegenerate)
        XCTAssertEqual(i.note, .noAnswer)
        XCTAssertEqual(i.say, "Slowly, line by line.")
    }

    func testThreeFailuresAreALastingStateUntilOneWorks() {
        let i = island()
        for n in 1...3 { i.card("k\(n)", "none", turn: "r\(n)", reason: "failed") }
        i.model.apply(.brain(["type": "status", "state": "error", "message": "x", "reason": "answers_failing"]))
        XCTAssertNil(i.note)
        XCTAssertEqual(i.model.state.status, OverlayReducer.errorStatus(reason: "answers_failing"))
        i.card("k4", "none", turn: "r4", reason: "failed")
        XCTAssertNil(i.note, "said once, not at every turn")
        i.ready("single")
        XCTAssertNil(i.model.state.status)
        XCTAssertEqual(i.model.state.start?.readiness.answers, .on)
        i.card("k5", "none", turn: "r5", reason: "failed")
        XCTAssertEqual(i.note, .noAnswer)
    }

    func testWhatWasSaidAboutFailedAnswersGoesWithTheRouteAndWithReady() {
        let failing: [String: JSONValue] = ["type": "status", "state": "error", "message": "x", "reason": "answers_failing"]
        let i = island()
        i.model.apply(.brain(failing))
        i.model.apply(.brain(["type": "answer_route", "answer_route": "classic"]))
        XCTAssertNil(i.model.state.status)
        i.model.cardNowAsked()
        i.after(60)
        XCTAssertEqual(i.note, .noAnswer, "the classic answers are not failing: a press without an answer says so")

        // A second error took the place of the first one.
        let two = island()
        two.model.apply(.brain(failing))
        two.model.apply(.brain(["type": "status", "state": "error", "message": "x", "reason": "internal"]))
        two.ready("single")
        XCTAssertNil(two.model.state.status)

        let key = island()
        key.model.apply(.brain(["type": "status", "state": "error", "message": "x", "reason": "invalid_api_key"]))
        key.ready("single")
        XCTAssertNotNil(key.model.state.status, "a rejected key is not about one answer")
    }

    func testABrainThatEndsClosesItsHeaderAndLeavesTheAnswer() {
        let i = island()
        i.card("k1", "waiting", ask: "One")
        i.model.apply(.status(state: "restarting", message: ""))
        XCTAssertNil(i.model.state.card)
        i.card("k2", "partial", turn: "r2", say: "Second.")
        i.model.apply(.status(state: "restarting", message: ""))
        XCTAssertEqual(i.say, "Second.")
        i.ready("single")
        XCTAssertEqual(i.say, "Second.")
    }

    // MARK: folding

    private func folded() -> Island {
        let i = island()
        i.card("k1", "final", ask: "One", say: "First.")
        i.turn("m1", "me", "Well, first of all we did it one step at a time.")
        i.clock.t += 31
        i.turn("r2", "remote", "That sounds good, let us look at the plan.")
        i.model.tick()
        XCTAssertEqual(i.say, "First.")
        i.turn("r3", "remote", "The next point is the budget for the spring.")
        i.model.tick()
        return i
    }

    func testAnOldCardFoldsAndOneKeyBringsItBack() {
        let i = folded()
        XCTAssertNil(i.model.state.card)
        XCTAssertEqual(i.note, .folded)
        i.after(4)
        XCTAssertNil(i.note)
        i.model.showNewerAnswer()
        XCTAssertEqual(i.say, "First.")
        XCTAssertFalse(i.model.history.isPinned, "the card itself, not a page of the history")
        i.after(60)
        XCTAssertEqual(i.say, "First.", "the rule starts again")
    }

    func testBackAndAClickReopenItTooAndANewAnswerEndsIt() {
        let back = folded()
        back.model.showEarlierAnswer()
        XCTAssertEqual(back.say, "First.")
        let click = folded()
        click.model.collapse()
        XCTAssertEqual(click.say, "First.")
        click.model.collapse()
        XCTAssertNil(click.model.state.card)
        let newer = folded()
        newer.card("k2", "final", turn: "r4", say: "Second.")
        newer.model.collapse()
        newer.model.showNewerAnswer()
        XCTAssertNil(newer.model.state.card, "the card before the last one is Back's")
    }

    func testItStaysUnderThePointerAndWhenHeSaidNever() {
        for never in [false, true] {
            let i = island()
            if never { i.model.config.cardFolds = false } else { i.model.pointer(over: true) }
            i.card("k1", "final", say: "First.")
            i.clock.t += 95
            i.turn("r2", "remote", "That sounds good, let us look at the plan.")
            i.turn("r3", "remote", "The next point is the budget for the spring.")
            i.after(1)
            XCTAssertEqual(i.say, "First.")
            i.model.config.cardFolds = true
            i.model.pointer(over: false)
            i.after(1)
            XCTAssertNil(i.say)
        }
    }

    func testFoldedAndReopenedAreRecorded() {
        let i = island()
        var records: [ShownCard] = []
        i.model.shownActions = { records.append($0) }
        i.model.bodyHeight = 120
        i.card("k1", "final", ask: "One", say: "First.")
        i.after(1)
        i.clock.t += 95
        i.turn("r2", "remote", "That sounds good, let us look at the plan.")
        i.turn("r3", "remote", "The next point is the budget for the spring.")
        i.after(1)
        i.after(1)
        i.model.showNewerAnswer()
        i.after(1)
        i.model.collapse()
        i.after(1)
        XCTAssertEqual(records.map(\.reason), [.new, .folded, .reopened, .closed])
        XCTAssertEqual(Set(records.map(\.cardID)), ["k1"])
        XCTAssertEqual(records.map(\.bodyHeight), [120, 0, 120, 0])
        XCTAssertEqual(records.map(\.words), [1, 0, 1, 0])
    }

    // MARK: my update

    func testHisUpdateOverACardSaysThatAnotherAnswerWaits() {
        let i = island()
        i.model.setUpdate([UpdatePage(part: .today, say: "Today I write the guide.")])
        i.card("k1", "final", say: "First.")
        i.model.stepUpdate()
        XCTAssertEqual(i.model.displayState.card?.say, "Today I write the guide.")
        XCTAssertNotNil(i.model.displayState.card?.short, "it looks like the cards around it")
        XCTAssertFalse(i.model.answerWaiting)
        i.card("k2", "final", say: "Another answer to the same turn.", origin: "regenerate")
        XCTAssertTrue(i.model.answerWaiting)
        i.model.stepUpdate()
        XCTAssertEqual(i.model.displayState.card?.say, "Another answer to the same turn.")
    }

    // MARK: the switch

    func testTheRouteChangesOnTheReplyAndIgnoresTheOtherOnesMessages() {
        let i = island()
        i.card("k1", "final", say: "First.")
        i.model.apply(.brain(["type": "answer_route", "answer_route": "classic"]))
        XCTAssertNil(i.model.state.card)
        XCTAssertEqual(i.note, .classicAnswers)
        i.card("k2", "final", turn: "r2", say: "Late.")
        XCTAssertNil(i.model.state.card)
        i.model.apply(.outbound(["type": "turn", "turn_id": "r3", "speaker": "remote", "text": "How did you test it?", "addressee": "me", "kind": "question", "t_audio_end": .number(3)]))
        i.model.apply(.brain(["type": "delta", "id": "f1", "turn_id": "r3", "tier": "F", "text": "SAY: With a script.", "line_done": .bool(true)]))
        XCTAssertEqual(i.say, "With a script.")
        XCTAssertNil(i.model.state.card?.short)
        i.model.apply(.brain(["type": "answer_route", "answer_route": "single"]))
        XCTAssertNil(i.model.state.card)
        i.model.apply(.brain(["type": "delta", "id": "f1", "turn_id": "r3", "tier": "F", "text": "- Every night.", "line_done": .bool(true)]))
        XCTAssertNil(i.model.state.card)
        i.card("k3", "final", turn: "r4", say: "Third.")
        XCTAssertEqual(i.say, "Third.")
        XCTAssertEqual(i.model.history.entries.map(\.card.say), ["First.", "With a script.", "Third."])
    }

    /// The brain decides: one that cannot write short cards stays classic, and a turn heard before it said so still gets its answer.
    func testReadyNamesTheRoute() {
        let i = island()
        i.turn("r1", "remote", "Tell me about the ferry project.")
        i.ready("classic", card: false)
        XCTAssertEqual(i.model.state.answerRoute, .classic)
        i.model.apply(.brain(["type": "delta", "id": "f1", "turn_id": "r1", "tier": "F", "text": "SAY: It began in spring.", "line_done": .bool(true)]))
        XCTAssertEqual(i.say, "It began in spring.")
        let c = island(.classic)
        c.card("k1", "final", say: "First.")
        XCTAssertNil(c.model.state.card, "a card is nothing on the classic route")
    }

    func testAProxyThatIsPassedByIsSaidOnce() {
        let i = island()
        let ready: [String: JSONValue] = ["type": "status", "state": "ready", "message": "", "answer_route": "single", "api_route": "direct", "route_reason": "proxy_auth"]
        i.model.apply(.brain(ready))
        XCTAssertEqual(i.note, .proxySignedOut)
        i.after(6)
        i.model.apply(.brain(ready))
        XCTAssertNil(i.note)
        i.ready("single")
        XCTAssertNil(i.note, "his own choice is no news")
    }

    func testChipsAndTopicsStayOffTheIsland() {
        let i = island()
        i.model.apply(.chip(["type": "chip", "turn_id": "r1", "kind": "topic", "text": "Tides", "source_ref": ""]))
        XCTAssertTrue(i.model.state.topics.isEmpty)
        i.card("k1", "final", say: "First.")
        i.model.apply(.chip(["type": "chip", "turn_id": "r1", "kind": "number", "text": "40 boats", "source_ref": "prep:L1"]))
        XCTAssertEqual(i.model.state.card?.chips, [])
    }

    func testTheDefaultIsOneConstantAndTheChoiceIsKept() {
        let suite = TestDefaults.suite()
        let s = AppSettings(defaults: TestDefaults.make(suite: suite))
        XCTAssertEqual(s.answerRoute, AppSettings.defaultAnswerRoute)
        XCTAssertTrue(s.overlayConfig.cardFolds)
        let other: AnswerRoute = AppSettings.defaultAnswerRoute == .classic ? .single : .classic
        s.answerRoute = other
        s.cardFolds = false
        let again = AppSettings(defaults: TestDefaults.make(suite: suite))
        XCTAssertEqual(again.answerRoute, other)
        XCTAssertFalse(again.overlayConfig.cardFolds)
    }
}
