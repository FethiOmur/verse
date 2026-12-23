import AppKit
import SwiftUI
import VerseAudio
import VerseTurns
@testable import VerseUI
import XCTest

/// A JSON object as the runner hands it over.
func obj(_ d: [String: Any]) -> [String: JSONValue] {
    let data = try! JSONSerialization.data(withJSONObject: d, options: [.sortedKeys])
    return JSONValue.decodeObject(String(decoding: data, as: UTF8.self))!
}

func turn(_ id: String, _ text: String, addressee: String = "me", kind: String = "question", speaker: String = "remote") -> RunnerEvent {
    .outbound(obj(["type": "turn", "turn_id": id, "speaker": speaker, "text": text, "addressee": addressee, "kind": kind,
                   "t_audio_end": 1.0, "dir": "to_brain"]))
}

func delta(_ id: String, _ tid: String, _ tier: String, _ text: String, done: Bool = false) -> RunnerEvent {
    .brain(obj(["type": "delta", "id": id, "turn_id": tid, "tier": tier, "text": text, "line_done": done]))
}

/// Streams `line` word by word like the brain does, the last chunk with line_done.
func stream(_ id: String, _ tid: String, _ tier: String, _ line: String) -> [RunnerEvent] {
    let words = line.split(separator: " ").map(String.init)
    return words.enumerated().map { i, w in delta(id, tid, tier, (i == 0 ? "" : " ") + w, done: i == words.count - 1) }
}

func status(_ st: String, _ msg: String = "") -> RunnerEvent {
    .brain(obj(["type": "status", "state": st, "message": msg]))
}

final class Clock: @unchecked Sendable {
    var t: TimeInterval = 1000
}

@MainActor
final class OverlayModelTests: XCTestCase {
    private let bank = ["b001": BankOpener(opener: "Sure, I'll give you the short version.", points: ["I led Lantern.", "Entry fell to 2 minutes.", "Route optimiser pilot."])]

    private func model(_ clock: Clock, timeout: TimeInterval = 45, others: [String] = []) -> OverlayModel {
        let m = OverlayModel(config: OverlayConfig(cardTimeout: timeout, otherNames: others), bank: bank, clock: { clock.t })
        m.sessionStarting(lang: "en")
        m.apply(status("ready"))
        m.apply(.metric(obj(["type": "metric", "stage": "session_t0", "turn_id": ""])))
        return m
    }

    // MARK: the log of what was on screen

    private func shownModel(_ c: Clock) -> (OverlayModel, () -> [ShownCard]) {
        let m = OverlayModel(bank: bank, clock: { c.t })
        final class Box { var cards: [ShownCard] = [] }
        let box = Box()
        m.shownActions = { box.cards.append($0) }
        m.sessionStarting(lang: "en")
        m.apply(status("ready"))
        m.apply(.metric(obj(["type": "metric", "stage": "session_t0", "turn_id": "", "t": 990.0])))   // turns end at 990 + 1
        return (m, { defer { box.cards = [] }; return box.cards })
    }

    private func settle(_ m: OverlayModel, _ c: Clock) { c.t += 1; m.tick() }

    func testEveryVisibleChangeGetsOneRecord() {
        let c = Clock()
        let (m, take) = shownModel(c)
        m.bodyHeight = 60
        m.apply(turn("r1", "What about the queue?"))
        settle(m, c)
        var got = take()
        XCTAssertEqual(got.map(\.reason), [.new], "the question alone")
        XCTAssertEqual([got[0].words, got[0].points, got[0].msSinceTurnEnd], [0, 0, 9000])

        for e in stream("F1", "r1", "F", "SAY: One person clears it") { m.apply(e) }
        m.apply(delta("F1", "r1", "F", "- twice a day", done: true))
        m.bodyHeight = 200
        settle(m, c)
        got = take()
        XCTAssertEqual(got.map(\.reason), [.new, .new], "its first words, and the card as it stands in the end: not one for every word")
        XCTAssertEqual(got.map(\.words), [1, 7])
        XCTAssertEqual([got[1].cardID, got[1].turnID], ["F1", "r1"])
        XCTAssertEqual(got[1].points, 1)
        XCTAssertEqual(got[1].bodyHeight, 200)
        settle(m, c)
        XCTAssertEqual(take(), [], "nothing changed")

        m.collapse()
        settle(m, c)
        got = take()
        XCTAssertEqual(got.map(\.reason), [.closed])
        XCTAssertEqual([got[0].cardID, got[0].turnID], ["F1", "r1"])
        XCTAssertEqual([got[0].words, Int(got[0].bodyHeight)], [0, 0])

        m.showError("The transcript stopped.")
        settle(m, c)
        XCTAssertEqual(take().map(\.reason), [.status])
    }

    func testAReplacementSaysWhatHeWasReading() {
        let c = Clock()
        let (m, take) = shownModel(c)
        m.apply(turn("r1", "One?"))
        for e in stream("F1", "r1", "F", "SAY: One person clears it") { m.apply(e) }
        settle(m, c)
        _ = take()
        m.readingNow = { ReadingProgress(say: "One person clears it", sayWordsSaid: 3, msSinceRead: 400, line: "say", meActive: true) }
        m.apply(turn("r2", "Two?"))
        settle(m, c)
        let got = take()
        XCTAssertEqual(got.map(\.turnID), ["r2"])
        XCTAssertEqual([got[0].sayWordsSaid, got[0].msSinceRead], [3, 400])
        XCTAssertEqual(got[0].readingLine, "say")
        XCTAssertTrue(got[0].meActive)
        for e in stream("F2", "r2", "F", "SAY: Another line") { m.apply(e) }
        settle(m, c)
        XCTAssertEqual(take().map(\.msSinceRead), [nil, nil], "the reading of another text is not his reading of this card")
    }

    func testAnAnswerThatWaitedBehindHisUpdateIsReleased() {
        let c = Clock()
        let (m, take) = shownModel(c)
        m.setUpdate([UpdatePage(part: .today, say: "Today I write the guide.")])
        m.stepUpdate()
        settle(m, c)
        XCTAssertEqual(take().map(\.cardID), ["update-1"])
        m.apply(turn("r1", "One?"))
        for e in stream("F1", "r1", "F", "SAY: One person clears it") { m.apply(e) }
        settle(m, c)
        XCTAssertEqual(take(), [], "nothing he sees has changed")
        m.stepUpdate()
        settle(m, c)
        let got = take()
        XCTAssertEqual(got.map(\.reason), [.released])
        XCTAssertEqual(got.map(\.cardID), ["F1"])
    }

    func testACardThatHeOnlyLeftIsNotReleased() {
        let c = Clock()
        let (m, take) = shownModel(c)
        m.setUpdate([UpdatePage(part: .today, say: "Today I write the guide.")])
        for (tid, line) in [("r1", "One person clears it"), ("r2", "Twice a day")] {
            m.apply(turn(tid, "And \(tid)?"))
            for e in stream("F-" + tid, tid, "F", "SAY: " + line) { m.apply(e) }
            settle(m, c)
        }
        _ = take()
        m.stepUpdate()
        settle(m, c)
        m.stepUpdate()
        settle(m, c)
        var got = take()
        XCTAssertEqual(got.map(\.cardID), ["update-1", "F-r2"])
        XCTAssertEqual(got.map(\.reason), [.new, .new], "nothing waited behind the page")
        m.showEarlierAnswer()
        settle(m, c)
        m.showNewerAnswer()
        settle(m, c)
        got = take()
        XCTAssertEqual(got.map(\.cardID), ["F-r1", "F-r2"])
        XCTAssertEqual(got.map(\.reason), [.new, .new])
    }

    func testWhatHadNoRoomIsNotCounted() {
        let c = Clock()
        let (m, take) = shownModel(c)
        m.apply(turn("r1", "What about the queue?"))
        for e in stream("F1", "r1", "F", "SAY: One person clears it") { m.apply(e) }
        m.apply(delta("F1", "r1", "F", "- twice a day", done: true))
        for line in ["- one two three four", "- five six"] { for e in stream("D1", "r1", "D", line) { m.apply(e) } }
        XCTAssertEqual(m.state.card?.deepPoints.count, 2)
        m.hiddenDeepPoints = 1
        settle(m, c)
        XCTAssertEqual(take().last.map { [$0.words, $0.points] }, [4 + 3 + 2, 2], "the oldest deep point goes first")
        m.hiddenDeepPoints = .max
        for e in stream("D1", "r1", "D", "- seven") { m.apply(e) }
        settle(m, c)
        XCTAssertEqual(take().last.map { [$0.words, $0.points] }, [4 + 3, 1])
    }

    /// The card itself says what it left out, also when only its room or its text changes.
    func testTheCardReportsTheDeepPointsItHasNoRoomFor() {
        _ = NSApplication.shared
        var card = OverlayCard(turnID: "r1", question: "What about the queue?")
        card.say = "One person clears it."
        card.deepPoints = ["First deep point.", "Second deep point.", "Third deep point."]
        var hidden: [Int] = []
        func view(_ height: CGFloat) -> some View {
            CardView(card: card, scale: 1, maxHeight: height, onHidden: { hidden.append($0) }).frame(width: 600)
        }
        let whole = NSHostingController(rootView: view(600)).sizeThatFits(in: CGSize(width: 600, height: 700)).height
        hidden = []
        let host = NSHostingView(rootView: view(600))
        host.sizingOptions = []        // the window keeps its size, as the island's does
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        func settle() { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        settle()
        XCTAssertEqual(hidden, [0], "only the version on screen speaks")
        host.rootView = view(whole - 10)
        settle()
        XCTAssertEqual(hidden, [0, 1])
        host.rootView = view(40)
        settle()
        XCTAssertEqual(hidden, [0, 1, .max])
        card.deepPoints = []
        host.rootView = view(600)
        settle()
        XCTAssertEqual(hidden.last, 0)
    }

    func testOverlayQuestionCard() {
        let c = Clock()
        let m = model(c)
        XCTAssertEqual(m.state.activity, .listening)
        // bank hit during the partials, then the turn
        m.apply(.outbound(obj(["type": "bank_hit", "turn_id": "r1", "bank_id": "b001", "score": 0.81, "dir": "to_brain"])))
        XCTAssertNil(m.state.card, "no card before the turn")
        m.apply(turn("r1", "Can you tell me about yourself?"))
        XCTAssertEqual(m.state.card?.say, "Sure, I'll give you the short version.", "P opener first")
        XCTAssertEqual(m.state.card?.sayTier, "P")
        XCTAssertEqual(m.state.capsuleTag, "en · for you")

        // an unselected S never shows
        for e in stream("s0001", "r1", "S", "SAY: Wrong speculative answer") { m.apply(e) }
        XCTAssertEqual(m.state.card?.sayTier, "P")

        m.apply(.brain(obj(["type": "select", "turn_id": "r1", "id": "s0003"])))
        m.apply(delta("s0003", "r1", "S", "SAY:"))
        XCTAssertEqual(m.state.card?.sayTier, "P", "a bare SAY: prefix does not replace the opener yet")
        m.apply(delta("s0003", "r1", "S", " In my last role"))
        XCTAssertEqual(m.state.card?.say, "In my last role")
        m.apply(delta("s0003", "r1", "S", " I built that pipeline.", done: true))
        for e in stream("s0003", "r1", "S", "- schema-validated extraction") { m.apply(e) }
        for e in stream("s0003", "r1", "S", "- low-confidence fields go to an operator") { m.apply(e) }
        // F does not replace a selected S
        for e in stream("f0004", "r1", "F", "SAY: F answer") { m.apply(e) }

        let card = try! XCTUnwrap(m.state.card)
        XCTAssertEqual(card.say, "In my last role I built that pipeline.")
        XCTAssertEqual(card.sayTier, "S")
        XCTAssertEqual(card.bullets, ["schema-validated extraction", "low-confidence fields go to an operator"])
        XCTAssertFalse(card.sayCorrected)

        // chips dedupe by text
        let chip = RunnerEvent.chip(obj(["type": "chip", "turn_id": "r1", "kind": "number", "text": "€42K budget", "source_ref": "prep:L7", "fact_id": "f002"]))
        m.apply(chip)
        m.apply(chip)
        XCTAssertEqual(m.state.card?.chips, [OverlayChip(text: "€42K budget", source: "prep note", kind: "number")])
        XCTAssertEqual(m.state.activity, .listening)
    }

    func testOverlayFOnlyWithoutSelect() {
        let c = Clock()
        let m = model(c)
        m.apply(turn("r1", "What results did Lantern deliver?"))
        XCTAssertEqual(m.state.activity, .thinking)
        for e in stream("f0002", "r1", "F", "SAY: Entry went from 11 to 2 minutes.") { m.apply(e) }
        XCTAssertEqual(m.state.card?.say, "Entry went from 11 to 2 minutes.")
        XCTAssertEqual(m.state.card?.sayTier, "F")
    }

    func testOverlayOpenerWrong() {
        let c = Clock()
        let m = model(c)
        m.apply(turn("r1", "How do you handle bad invoices?"))
        m.apply(.brain(obj(["type": "select", "turn_id": "r1", "id": "s0001"])))
        for e in stream("s0001", "r1", "S", "SAY: We rejected bad invoices.") { m.apply(e) }
        for e in stream("s0001", "r1", "S", "- point one") { m.apply(e) }
        m.apply(.brain(obj(["type": "opener_status", "turn_id": "r1", "ok": false])))
        for e in stream("d0002", "r1", "D", "- Lantern flagged invoices instead of rejecting them.") { m.apply(e) }
        for e in stream("d0002", "r1", "D", "- Flagged fields carried a confidence score (prep:L14)") { m.apply(e) }
        let card = try! XCTUnwrap(m.state.card)
        XCTAssertEqual(card.say, "Lantern flagged invoices instead of rejecting them.")
        XCTAssertTrue(card.sayCorrected)
        XCTAssertEqual(card.sayTier, "D")
        XCTAssertEqual(card.deepPoints, ["Flagged fields carried a confidence score (prep:L14)"])
        XCTAssertEqual(card.bullets, ["point one"])

        // OPENER_OK: D only appends under the divider
        m.apply(turn("r2", "And what about the route optimiser?"))
        m.apply(.brain(obj(["type": "select", "turn_id": "r2", "id": "s0003"])))
        for e in stream("s0003", "r2", "S", "SAY: It cut empty runs by 14 percent.") { m.apply(e) }
        m.apply(.brain(obj(["type": "opener_status", "turn_id": "r2", "ok": true])))
        for e in stream("d0004", "r2", "D", "- 23 vans over 10 weeks in Milan (prep:L16)") { m.apply(e) }
        XCTAssertEqual(m.state.card?.turnID, "r2", "a new question replaces the previous card")
        XCTAssertEqual(m.state.card?.say, "It cut empty runs by 14 percent.")
        XCTAssertFalse(m.state.card?.sayCorrected ?? true)
        XCTAssertEqual(m.state.card?.deepPoints, ["23 vans over 10 weeks in Milan (prep:L16)"])
    }

    func testOverlayAddresseeOther() {
        let c = Clock()
        let m = model(c, others: ["Marco"])
        m.apply(turn("r1", "Marco, can you share the budget numbers?", addressee: "other"))
        XCTAssertNil(m.state.card)
        XCTAssertEqual(m.state.addresseeTag, "for Marco")
        XCTAssertTrue(m.state.tagDimmed)
        XCTAssertEqual(m.state.capsuleTag, "en · for Marco")
        // and its brain output (none expected) or a stray S line never makes a SAY line
        for e in stream("s0001", "r1", "S", "SAY: should not show") { m.apply(e) }
        XCTAssertNil(m.state.card)

        // fragments and statements open no card either
        m.apply(turn("r2", "So the thing is", kind: "fragment"))
        m.apply(turn("r3", "We use Postgres for that.", kind: "statement"))
        XCTAssertNil(m.state.card)
    }

    /// The brain reclassified a `statement` turn as a question: its S/F stream carries a SAY line, so the card opens
    /// on the first delta that has one.
    func testOverlayStatementReclassifiedByBrain() throws {
        let c = Clock()
        let m = model(c)
        m.apply(turn("r1", "So you have run Postgres at that scale.", kind: "statement"))
        XCTAssertNil(m.state.card, "a statement opens no card on its own")

        // a non-SAY line from the brain does not open it
        for e in stream("s0001", "r1", "S", "- just a note") { m.apply(e) }
        XCTAssertNil(m.state.card)

        // the first delta that completes a SAY prefix opens the card
        m.apply(delta("s0002", "r1", "S", "SA"))
        XCTAssertNil(m.state.card, "a partial prefix is not a SAY line yet")
        m.apply(delta("s0002", "r1", "S", "Y:"))
        let opened = try XCTUnwrap(m.state.card, "card opens on the first delta with a SAY line")
        XCTAssertEqual(opened.turnID, "r1")
        XCTAssertEqual(opened.question, "So you have run Postgres at that scale.")
        XCTAssertEqual(m.state.addresseeTag, "for you")
        XCTAssertEqual(m.state.activity, .thinking)

        m.apply(.brain(obj(["type": "select", "turn_id": "r1", "id": "s0002"])))
        m.apply(delta("s0002", "r1", "S", " Yes, about 2 TB on one primary.", done: true))
        XCTAssertEqual(m.state.card?.say, "Yes, about 2 TB on one primary.")
        XCTAssertEqual(m.state.card?.sayTier, "S")
        XCTAssertEqual(m.state.activity, .listening)

        // F works the same way; D (deep) alone never opens a card
        m.apply(turn("r2", "And that was the hard part.", kind: "statement"))
        for e in stream("d0003", "r2", "D", "SAY: deep only") { m.apply(e) }
        XCTAssertEqual(m.state.card?.turnID, "r1", "a D stream does not open a card for a statement")
        for e in stream("f0004", "r2", "F", "SAY: It was the migration window.") { m.apply(e) }
        XCTAssertEqual(m.state.card?.turnID, "r2")
        XCTAssertEqual(m.state.card?.say, "It was the migration window.")

        // a late SAY for an older statement does not take over the card of a newer turn
        m.apply(turn("r3", "We also use Redis.", kind: "statement"))
        m.apply(turn("r4", "What did you cache in Redis?"))
        for e in stream("f0005", "r3", "F", "SAY: stale answer") { m.apply(e) }
        XCTAssertEqual(m.state.card?.turnID, "r4")

        // a statement for someone else stays closed whatever the brain streams
        let m2 = model(Clock(), others: ["Marco"])
        m2.apply(turn("r9", "Marco handled the Postgres side.", addressee: "other", kind: "statement"))
        for e in stream("f0009", "r9", "F", "SAY: should not show") { m2.apply(e) }
        XCTAssertNil(m2.state.card)
    }

    func testOverlayStatusChips() {
        let c = Clock()
        let m = model(c)
        m.apply(status("offline", "network unreachable"))
        XCTAssertEqual(m.state.status, .offline)
        XCTAssertEqual(m.state.status?.shortTitle, "No connection")
        XCTAssertEqual(m.state.activity, .offline)
        m.apply(status("ready"))
        XCTAssertNil(m.state.status, "back online clears the chip")
        XCTAssertEqual(m.state.activity, .listening)

        m.apply(status("credit_exhausted", "Credit used up until 1 December"))
        XCTAssertEqual(m.state.status, .creditExhausted("Your Anthropic credit is used up. Add credit, then start again."), "not the brain's words")
        XCTAssertEqual(m.state.status?.title, "Max API credit used up")
        XCTAssertTrue(m.state.status?.needsPanel ?? false)

        // Online-only: a missing or rejected key is named (the brain sends a `reason`), never the Keychain's raw text.
        m.apply(.brain(obj(["type": "status", "state": "error", "message": "No API key: Keychain item service=x missing (exit 44)", "reason": "no_api_key"])))
        XCTAssertEqual(m.state.status, .error("No Anthropic API key. Add it in Settings, then start again.", wing: "No API key"))
        m.apply(.brain(obj(["type": "status", "state": "error", "message": "API key rejected (401 )", "reason": "invalid_api_key"])))
        XCTAssertEqual(m.state.status, .error("The Anthropic API key was not accepted. Check it in Settings, then start again.", wing: "Key rejected"))
        m.apply(.brain(obj(["type": "status", "state": "error", "message": "request rejected: 400"])))
        XCTAssertEqual(m.state.status, .error("Something went wrong. The details are in the log."), "no reason: a plain sentence, never the brain's words")
        m.apply(.brain(obj(["type": "status", "state": "error", "message": "timeout: read timed out", "turn_id": "r1", "id": "d0002"])))
        XCTAssertEqual(m.state.status, .error("That answer failed. Verse keeps listening.", wing: "Answer failed"), "it names a call")
        m.apply(.brain(obj(["type": "status", "state": "offline", "message": "no connection (network error)", "reason": "no_connection"])))
        XCTAssertEqual(m.state.status, .offline)

        m.apply(.status(state: "restarting", message: "brain process ended unexpectedly; restarting"))
        XCTAssertEqual(m.state.status, .restarting)
        XCTAssertEqual(m.state.status?.shortTitle, "Restarting")

        m.apply(status("refusal"))
        XCTAssertEqual(m.state.status, .restarting, "a refusal shows nothing")

        m.apply(.status(state: "permission_denied", message: "microphone"))
        XCTAssertEqual(m.state.status, .permission("microphone"))
        XCTAssertEqual(m.state.status?.title, "Microphone access needed")
        XCTAssertEqual(SystemSettingsLink.url(permission: "microphone").absoluteString,
                       "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")

        m.apply(.status(state: "error", message: "brain process ended unexpectedly again"))
        XCTAssertEqual(m.state.status, .error("Answers are off for the rest of this call. The transcript goes on.", wing: "Answers are off"))
        m.apply(.ended(exitCode: 1))
        XCTAssertFalse(m.state.running)
        XCTAssertEqual(m.state.status, .error("Answers are off for the rest of this call. The transcript goes on.", wing: "Answers are off"), "the error stays readable after the end")
    }

    // MARK: a status never covers an answer, and never shows the text of a failure

    private static let everyStatus: [OverlayStatus] = [
        .offline, .rateLimited, .creditExhausted("x"), .restarting, .error("x"), .permission("microphone"), .permission("audioCapture"),
        .stopConfirm, .meMissing, .reconnected([.microphone]),
    ]

    /// With an answer on screen in a running call every status is in the wing; its panel opens when the card closes.
    func testNoStatusTakesThePlaceOfAnAnswer() {
        for st in Self.everyStatus {
            var s = OverlayState()
            s.running = true
            s.status = st
            s.card = OverlayCard(turnID: "r1", question: "Q?")
            guard case .card = IslandKind.resolve(s, prompterOpen: false) else { XCTFail("\(st) covers the card"); continue }
            XCTAssertEqual(s.wing?.text, st == .stopConfirm ? "⌥⌘V again to stop" : st.shortTitle)
            s.card = nil
            if case .statusPanel = IslandKind.resolve(s, prompterOpen: false) { XCTAssertTrue(st.needsPanel) } else { XCTAssertFalse(st.needsPanel, "\(st): the panel is back") }
        }
    }

    /// What reaches the owner's eyes from the runner's, the brain's and the listen session's failures, in three languages.
    func testNoStatusShowsEngineText() {
        defer { L10nState.shared.apply(.en) }
        let raw = "brain process timeout: Errno 60 at pipe.py"
        var events: [RunnerEvent] = [.ended(exitCode: 1), .ended(exitCode: 2)]
        for st in ["offline", "rate_limited", "credit_exhausted", "error"] { events.append(status(st, raw)) }
        for reason in ["no_api_key", "invalid_api_key", "bad_session", "protocol_mismatch", "internal"] {
            events.append(.brain(obj(["type": "status", "state": "error", "message": raw, "reason": reason])))
        }
        for st in ["error", "restarting", "listen_failed"] { events.append(.status(state: st, message: raw)) }
        for code in ["tap_failed", "mic_failed", "speech_unavailable", "source_failed"] {
            events.append(.status(state: "listen_failed", message: code))
        }
        for code in ["capture_failed", "speech_failed"] {
            for channel in [Channel.me, Channel.remote, nil] { events.append(.issue(code: code, message: raw, channel: channel)) }
        }
        for lang in [InterfaceLanguage.en, .it, .tr] {
            L10nState.shared.apply(lang)
            let start = OverlayModel()
            start.sessionStarting(lang: "en")
            var said = [start.state.startup?.subtitle ?? ""]
            start.apply(status("ready"))
            said.append(start.state.startup?.subtitle ?? "")
            for e in events {
                let m = OverlayModel()
                m.sessionStarting(lang: "en")
                m.apply(e)
                guard let st = m.state.status else { XCTFail("no status for \(e)"); continue }
                said += [st.title, st.shortTitle, st.detail ?? ""]
            }
            for s in said {
                for word in ["brain", "cervello", "beyin", "timeout", "errno", "pipe.py", "_failed", "sonnet", "haiku"] {
                    XCTAssertFalse(s.lowercased().contains(word), "[\(lang)] \(s)")
                }
            }
        }
    }

    func testAnswersGivenUpStayInTheWingWhateverCardComesLater() {
        let m = model(Clock())
        m.apply(turn("r1", "What did you build?"))
        m.apply(.status(state: "error", message: "x"))
        for e in stream("f0001", "r1", "F", "SAY: A reconciliation service.") { m.apply(e) }
        XCTAssertEqual(m.state.wing, IslandWing("Answers are off", tone: .failed), "a late line does not say that answers work again")
    }

    func testOverlayTimeout() {
        let c = Clock()
        let m = model(c, timeout: 45)
        m.apply(turn("r1", "Can you tell me about yourself?"))
        m.apply(.brain(obj(["type": "select", "turn_id": "r1", "id": "s0001"])))
        for e in stream("s0001", "r1", "S", "SAY: Short version first.") { m.apply(e) }
        c.t += 30
        for e in stream("d0002", "r1", "D", "- a detail point") { m.apply(e) }   // new content resets the clock
        c.t += 40
        m.tick()
        XCTAssertNotNil(m.state.card, "40 s after the last content: still shown")
        c.t += 6
        m.tick()
        XCTAssertNil(m.state.card, "45 s without new content: collapsed to the capsule")
        XCTAssertTrue(m.state.running)
    }

    func testOverlayTopicChipWithoutCard() {
        let c = Clock()
        let m = model(c, timeout: 45)
        func topic(_ tid: String, _ text: String) -> RunnerEvent {
            .chip(obj(["type": "chip", "turn_id": tid, "kind": "topic", "text": text, "source_ref": "glossary:g001", "fact_id": "g001"]))
        }
        m.apply(topic("r1", "ETA drift"))
        m.apply(topic("r1", "ETA drift"))
        c.t += 10
        m.apply(topic("r2", "Compass"))
        XCTAssertNil(m.state.card, "a topic opens no question card")
        XCTAssertEqual(m.state.topics.map(\.text), ["ETA drift", "Compass"], "deduped by text, in order")
        c.t += 6
        m.tick()
        XCTAssertEqual(m.state.topics.map(\.text), ["Compass"], "ETA drift is 16 s old: dropped (topics fade after 15 s)")
        c.t += 20
        m.tick()
        XCTAssertTrue(m.state.topics.isEmpty)

        // with a card open for the same turn, a topic chip joins the card's chips instead
        m.apply(turn("r3", "How does Compass re-plan routes?"))
        m.apply(topic("r3", "Compass"))
        XCTAssertEqual(m.state.card?.chips.map(\.text), ["Compass"])
        XCTAssertTrue(m.state.topics.isEmpty)
    }

    func testChipSourceLabels() {
        let c = Clock()
        let m = model(c)
        m.apply(turn("r1", "What's ARGO?"))
        m.apply(.chip(obj(["type": "chip", "turn_id": "r1", "kind": "term", "text": "ARGO", "source_ref": "prep:L9", "fact_id": "g1"])))
        m.apply(.chip(obj(["type": "chip", "turn_id": "r1", "kind": "date", "text": "22 October", "source_ref": "vault:notes/x.md", "fact_id": "f1"])))
        XCTAssertEqual(m.state.card?.chips.map(\.source), ["glossary", "vault"])
    }

    // MARK: F3 paraphrase hits from the brain (`bank_hit` with `via:"embed"`, a brain line, not an outbound one)

    private func embedHit(_ tid: String, _ bid: String, score: Double = 0.88) -> RunnerEvent {
        .brain(obj(["type": "bank_hit", "turn_id": tid, "bank_id": bid, "score": score, "via": "embed"]))
    }

    private func verdict(_ tid: String, _ bid: String, agree: Bool) -> RunnerEvent {
        .brain(obj(["type": "bank_verdict", "turn_id": tid, "bank_id": bid, "agree": agree]))
    }

    func testEmbedBankHitShowsOpener() {
        let c = Clock()
        let m = model(c)
        // before the turn (while the question is spoken): shown once the card opens
        m.apply(embedHit("r1", "b001"))
        XCTAssertNil(m.state.card)
        m.apply(turn("r1", "How did you end up where you are today?"))
        XCTAssertEqual(m.state.card?.say, "Sure, I'll give you the short version.")
        XCTAssertEqual(m.state.card?.sayTier, "P")
        XCTAssertEqual(m.state.card?.bullets, ["I led Lantern.", "Entry fell to 2 minutes.", "Route optimiser pilot."])
        // after the turn (card already open): shown at once
        m.apply(turn("r2", "Tell us who you are and what you have done so far?"))
        XCTAssertNil(m.state.card?.say)
        m.apply(embedHit("r2", "b001"))
        XCTAssertEqual(m.state.card?.say, "Sure, I'll give you the short version.")
        XCTAssertEqual(m.state.card?.sayTier, "P")
        // Haiku agreeing changes nothing
        m.apply(verdict("r2", "b001", agree: true))
        XCTAssertEqual(m.state.card?.sayTier, "P")
    }

    func testEmbedBankVerdictDisagreeRemovesOpener() {
        let c = Clock()
        let m = model(c)
        m.bank["b002"] = BankOpener(opener: "What stands out to me is the product direction.", points: ["Halden point."])
        m.apply(embedHit("r1", "b001"))
        m.apply(turn("r1", "What would a former manager say you need to work on?"))
        XCTAssertEqual(m.state.card?.sayTier, "P")
        m.apply(verdict("r1", "b001", agree: false))
        XCTAssertNil(m.state.card?.say, "the retracted opener is gone")
        XCTAssertNil(m.state.card?.sayTier)
        XCTAssertEqual(m.state.card?.bullets, [], "its points go with it")
        // the same id again does not come back; another entry for the turn (e.g. Swift's n-gram) still shows
        m.apply(embedHit("r1", "b001"))
        XCTAssertNil(m.state.card?.say)
        m.apply(.outbound(obj(["type": "bank_hit", "turn_id": "r1", "bank_id": "b002", "score": 0.7, "dir": "to_brain"])))
        XCTAssertEqual(m.state.card?.say, "What stands out to me is the product direction.")
        // the fast tier's own SAY line replaces the opener as before
        m.apply(.brain(obj(["type": "select", "turn_id": "r1", "id": "s0001"])))
        for e in stream("s0001", "r1", "S", "SAY: Probably that I polish prototypes too long.") { m.apply(e) }
        XCTAssertEqual(m.state.card?.sayTier, "S")
    }

    func testSwiftBankVerdictDisagreeStillRemovesOpener() {
        let c = Clock()
        let m = model(c)
        m.apply(.outbound(obj(["type": "bank_hit", "turn_id": "r1", "bank_id": "b001", "score": 0.7, "dir": "to_brain"])))
        m.apply(turn("r1", "Can you tell me about yourself?"))
        XCTAssertEqual(m.state.card?.sayTier, "P")
        m.apply(verdict("r1", "b001", agree: false))
        XCTAssertNil(m.state.card?.say)
    }
}

final class TopicChipExpiryTests: XCTestCase {
    final class Clock: @unchecked Sendable { var t: TimeInterval = 0 }
    private func topic(_ tid: String, _ text: String) -> RunnerEvent {
        .chip(obj(["type": "chip", "turn_id": tid, "kind": "topic", "text": text, "source_ref": "prep", "fact_id": "b003"]))
    }

    /// the owner, 14 Oct: a topic hint stayed under the notch for good (cards never expire) and a click did not clear it.
    @MainActor func testTopicChipsFadeEvenWhenCardsNeverExpire() {
        let c = Clock()
        let m = OverlayModel(config: OverlayConfig(cardTimeout: .infinity), clock: { c.t })
        m.apply(topic("r1", "Why this role?"))
        c.t = 10; m.tick()
        XCTAssertEqual(m.state.topics.count, 1)
        c.t = 16; m.tick()
        XCTAssertTrue(m.state.topics.isEmpty)
    }

    @MainActor func testClickClearsTopicRow() {
        let c = Clock()
        let m = OverlayModel(config: OverlayConfig(cardTimeout: .infinity), clock: { c.t })
        m.apply(topic("r1", "Why this role?"))
        m.collapse()
        XCTAssertTrue(m.state.topics.isEmpty)
    }
}
