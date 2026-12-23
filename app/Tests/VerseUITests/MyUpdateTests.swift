import Foundation
import VersePrompter
import VerseTurns
@testable import VerseUI
import XCTest

/// "My update" (⌥⌘↑): where its pages come from, and that a page never touches the live card behind it. Invented data only.
@MainActor
final class MyUpdateTests: XCTestCase {
    // MARK: the pages

    private let pack = """
    # Northwind weekly

    ## FACTS
    - [f001] The import tool reads 12 file types.

    ## MY UPDATE (the owner's own status for this meeting)
    ### What I need
    - A review from Dana.
    ### Since last time
    - The import tool reads all file types.
    - One odd date format came up.
    - The old page is off.
    - The guide is started.
    ### Risks
    - The pilot starts on a holiday.

    ## ANSWER BANK
    ### Topic
    - Not part of the update.
    """

    func testTheNoteGivesThePagesInOrderWithEveryLine() {
        let pages = MyUpdate.pages(pack: pack)
        XCTAssertEqual(pages.map(\.part), [.sinceLast, .need, .other("Risks")], "the fixed order, a part without lines left out, his own part last")
        XCTAssertEqual(pages[0].say, "The import tool reads all file types.")
        XCTAssertEqual(pages[0].points, ["One odd date format came up.", "The old page is off.", "The guide is started."], "nothing is cut")
        XCTAssertEqual(pages[1].points, [])
        XCTAssertEqual(MyUpdate.pages(pack: "## MY UPDATE (x)\n- All is well.").map(\.part), [.other("")], "lines without a part are a page too")
        XCTAssertEqual(MyUpdate.pages(pack: "## FACTS\n- One."), [])
    }

    private func bank(_ entries: [(String, String, [String])]) -> String {
        entries.map { q, a, points in
            String(decoding: try! JSONSerialization.data(withJSONObject: ["id": "b1", "question": q, "opener": a, "points": points]), as: UTF8.self)
        }.joined(separator: "\n")
    }

    func testTheBankGivesOnlyEntriesThatAskForAPart() {
        let long = Array(repeating: "word", count: 25).joined(separator: " ")
        let pages = MyUpdate.pages(bank: bank([
            ("What do you need from the team for the search page?", "A decision.", []),
            ("What do you need from us?", "One review.", []),
            ("What do you need from Dana?", "The logo.", []),
            ("What is your plan for the pilot?", "Two shops first.", []),
            ("Dana, what is your plan for today?", "The guide.", ["Then the comments."]),
            ("What have you worked on since Friday’s daily?", long, [long, long]),
        ]))
        XCTAssertEqual(pages.map(\.part), [.sinceLast, .today, .need])
        XCTAssertEqual(([pages[0].say] + pages[0].points).joined(separator: " ").split(separator: " ").count, 75, "a long entry is whole")
        XCTAssertEqual(pages[1], UpdatePage(part: .today, say: "The guide.", points: ["Then the comments."]))
        XCTAssertEqual(pages[2].say, "One review.", "the question to everybody before the one to a single person")
    }

    func testAnUnclearBankGivesNoPage() {
        XCTAssertEqual(MyUpdate.pages(bank: bank([("What did you do since Monday?", "A.", []), ("What have you done since the last daily?", "B.", [])])), [],
                       "two entries for one part: neither")
        XCTAssertEqual(MyUpdate.pages(bank: bank([("What did you do since the release?", "A.", []), ("Any blockers? Do you need help?", "B.", []),
                                                  ("Tell me about yourself.", "C.", [])])), [])
        XCTAssertEqual(MyUpdate.pages(bank: "not json"), [])
    }

    func testTheNoteComesBeforeTheBankAndASessionWithoutEitherHasNone() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("verse-update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertEqual(MyUpdate.load(sessionDir: dir), [])
        try bank([("What is your plan for today?", "From the bank.", [])]).write(to: dir.appendingPathComponent("bank.jsonl"), atomically: true, encoding: .utf8)
        XCTAssertEqual(MyUpdate.load(sessionDir: dir).map(\.say), ["From the bank."])
        try pack.write(to: dir.appendingPathComponent("pack.md"), atomically: true, encoding: .utf8)
        XCTAssertEqual(MyUpdate.load(sessionDir: dir).map(\.part), [.sinceLast, .need, .other("Risks")])
    }

    // MARK: the island

    private let pages = [UpdatePage(part: .sinceLast, say: "The import tool reads all file types.", points: ["The old page is off."]),
                         UpdatePage(part: .today, say: "Today I write the guide.")]

    private func model(_ clock: Clock = Clock(), pages: [UpdatePage]? = nil) -> OverlayModel {
        let m = OverlayModel(clock: { clock.t })
        m.sessionStarting(lang: "en")
        m.apply(status("ready"))
        m.apply(.metric(obj(["type": "metric", "stage": "session_t0", "turn_id": ""])))
        m.setUpdate(pages ?? self.pages)
        return m
    }

    private func answer(_ m: OverlayModel, _ tid: String, _ line: String) {
        m.apply(turn(tid, "What about \(tid)?"))
        for e in stream("F-" + tid, tid, "F", "SAY: " + line) { m.apply(e) }
    }

    func testTheKeyStepsThroughThePagesAndClosesAfterTheLast() {
        let m = model()
        var log: [String] = []
        m.historyLog = { log.append($0) }
        answer(m, "r1", "The live answer.")
        let live = m.state
        m.stepUpdate()
        XCTAssertEqual(m.displayState.card?.say, "The import tool reads all file types.")
        XCTAssertEqual(m.displayState.card?.bullets, ["The old page is off."])
        XCTAssertEqual(m.updateMarker, "Your update 1/2")
        m.stepUpdate()
        XCTAssertEqual(m.displayState.card?.say, "Today I write the guide.")
        m.stepUpdate()
        XCTAssertNil(m.updateOnScreen)
        XCTAssertEqual(m.displayState, live, "the live island as it was")
        XCTAssertEqual(log, ["update open page=1", "update turn page=2", "update close by=key waiting=no"])
        XCTAssertEqual(m.history.entries.count, 1, "a page is no answer")
    }

    func testAnAnswerWaitsBehindThePage() {
        let m = model()
        answer(m, "r1", "The first answer.")
        m.stepUpdate()
        m.apply(delta("F-r1", "r1", "F", "- one more point", done: true))
        XCTAssertEqual(m.updateMarker, "Your update 1/2", "the answer he left goes on: nothing new waits")
        m.apply(turn("r2", "And the budget?"))
        XCTAssertEqual(m.updateMarker, "Your update 1/2", "a question alone is no answer")
        answer(m, "r3", "The second answer.")
        XCTAssertEqual(m.displayState.card?.say, "The import tool reads all file types.")
        XCTAssertEqual(m.updateMarker, "Your update 1/2 · new answer waiting")
        m.showNewerAnswer()
        XCTAssertEqual(m.displayState.card?.say, "The second answer.")
    }

    func testBadRegenerateANudgeAndAClickLeaveTheLiveCardAlone() {
        let m = model()
        var asked = 0, marked = 0
        m.regenerateActions = { _ in asked += 1; return true }
        m.markActions = { _ in marked += 1 }
        answer(m, "r1", "The live answer.")
        let card = m.state.card
        m.stepUpdate()
        XCTAssertNil(m.answerOnScreen)
        XCTAssertNil(m.regenerate())
        XCTAssertNil(m.mark(.bad))
        XCTAssertEqual([asked, marked], [0, 0])
        XCTAssertFalse(m.state.regenerating)
        m.apply(.brain(obj(["type": "nudge", "id": "n1", "title": "Start date", "lines": ["The first of March."], "turn_id": "r1", "ttl_s": 25])))
        XCTAssertNotNil(m.state.nudge)
        XCTAssertNil(m.displayState.nudge, "it would read as a point of his update")
        m.collapse()
        XCTAssertNil(m.updateOnScreen)
        XCTAssertEqual(m.displayState.card, card)
        XCTAssertNotNil(m.displayState.nudge)
        m.collapse()
        XCTAssertNil(m.state.card, "the next click closes the card")
    }

    func testAnAskForAnAnswerAndTheEndOfTheCallCloseThePage() {
        let m = model()
        m.stepUpdate()
        m.cardNowAsked()
        XCTAssertNil(m.updateOnScreen)
        XCTAssertEqual(m.state.keyNote, .answering)
        m.stepUpdate()
        m.apply(.ended(exitCode: 0))
        XCTAssertNil(m.updateOnScreen)
        XCTAssertNil(m.displayState.card)
        m.sessionStarting(lang: "en")
        m.stepUpdate()
        XCTAssertNil(m.updateOnScreen, "the pages belong to one session")
    }

    func testWithoutAnUpdateTheWingSaysSo() {
        let m = model(pages: [])
        m.stepUpdate()
        XCTAssertNil(m.displayState.card)
        XCTAssertEqual(m.state.wing?.text, "No update prepared")
    }

    func testAnOpenScriptStaysAndTheWingSaysWhy() {
        let m = model()
        m.stepUpdate(scriptOpen: true)
        XCTAssertNil(m.updateOnScreen)
        XCTAssertEqual(m.state.wing?.text, "Close the script first")
        m.stepUpdate()
        XCTAssertNotNil(m.updateOnScreen)
        let none = model(pages: [])
        none.stepUpdate(scriptOpen: true)
        XCTAssertEqual(none.state.wing?.text, "No update prepared", "closing the script would not help")
    }

    func testAnEarlierAnswerIsStillThereBehindThePage() {
        let m = model()
        answer(m, "r1", "The first answer.")
        answer(m, "r2", "The second answer.")
        m.showEarlierAnswer()
        m.stepUpdate()
        m.showNewerAnswer()
        XCTAssertEqual(m.displayState.card?.say, "The first answer.")
        m.stepUpdate()
        m.showEarlierAnswer()
        XCTAssertNil(m.updateOnScreen, "Back shows an answer, not a page")
    }

    // MARK: the key

    func testTheKeyIsOptionCommandUpAndOnlyWhileASessionRuns() {
        let reg = QuickStartTests.FakeRegistrar()
        var presses = 0
        let keys = GlobalHotKeys(registrar: reg, onStartStop: {}, onCardNow: {}, onMyUpdate: { presses += 1 }, lessThanKeyCodes: { [50] })
        keys.registerStartStop()
        XCTAssertFalse(reg.tried.contains(.myUpdate))
        keys.setSessionRunning(true)
        XCTAssertTrue(keys.myUpdateRegistered)
        XCTAssertEqual([HotKeySpec.myUpdate.keyCode, HotKeySpec.myUpdate.modifiers], [126, HotKeySpec.cardNow.modifiers])
        XCTAssertEqual(VerseController.keyLabel(.myUpdate), "⌥⌘↑")
        reg.press(GlobalHotKeys.myUpdateID)
        XCTAssertEqual(presses, 1)
        keys.setSessionRunning(false)
        XCTAssertFalse(keys.myUpdateRegistered)
    }
}
