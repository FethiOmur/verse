import VerseTurns
import XCTest
@testable import VerseUI

/// The in-app Stop controls (island and home sidebar): the same rule as the menu item.
@MainActor
final class SessionStopTests: XCTestCase {
    private func runningModel() -> OverlayModel {
        let m = OverlayModel()
        var s = OverlayState()
        s.running = true
        m.show(s)
        return m
    }

    func testStopCallsTheControllerStopExactlyOnceAndIsDisabledWhileStopping() {
        let m = runningModel()
        var calls = 0
        m.stopActions = { calls += 1 }
        XCTAssertTrue(m.canStop)
        m.stopSession()
        XCTAssertEqual(calls, 1)
        // The controller flips `stopping` as soon as stop() starts; a second click does nothing.
        m.setStopping(true)
        XCTAssertFalse(m.canStop)
        m.stopSession()
        m.stopSession()
        XCTAssertEqual(calls, 1)
        // The run ended: no session, no Stop.
        m.setStopping(false)
        m.show(OverlayState())
        XCTAssertFalse(m.canStop)
        m.stopSession()
        XCTAssertEqual(calls, 1)
    }

    func testControllerMirrorsStoppingIntoTheOverlayAndWiresStop() {
        let defaults = TestDefaults.make()
        let c = VerseController(settings: AppSettings(defaults: defaults))
        XCTAssertNotNil(c.overlay.stopActions, "the island's Stop is wired to the controller")
        XCTAssertFalse(c.overlay.stopping)
        // Not running: the wired action is a no-op, and the island offers no Stop.
        XCTAssertFalse(c.overlay.canStop)
    }

    /// One press of ⌥⌘V over an answer: the question is in the wing in the same call, on every island that has a wing.
    func testTheFirstStopPressIsAskedInTheWing() {
        let m = OverlayModel()
        m.sessionStarting(lang: "en")
        m.apply(turn("r1", "What did you build?"))
        let c = VerseController(settings: AppSettings(defaults: TestDefaults.make()))
        XCTAssertEqual(c.startStopKeyAction(running: true), .arm)
        XCTAssertEqual(c.overlay.state.pressWing?.text, "⌥⌘V again to stop")
        XCTAssertEqual(c.startStopKeyAction(running: true), .stop)
        XCTAssertNil(c.overlay.state.pressWing)

        m.apply(status("offline"))                                         // the status slot is taken
        m.setStopConfirm(true)
        XCTAssertEqual(m.state.wing?.text, "⌥⌘V again to stop")
        guard case .card = IslandKind.resolve(m.state, prompterOpen: false) else { return XCTFail("the card stays") }
        m.setStopConfirm(false)
        XCTAssertEqual(m.state.wing, IslandWing("No connection", tone: .limited))
        m.setStopConfirm(true)
        m.apply(.ended(exitCode: 0))
        XCTAssertNil(m.state.wing, "nothing left to stop")
    }

    func testTheNoteAfterACallWhoseAnswersStopped() {
        let at = Date(timeIntervalSince1970: 1_800_000_000)   // 08:00 UTC
        let utc = TimeZone(identifier: "UTC")!
        let n = VerseController.answersOffNote(since: at, summaryWritten: false, timeZone: utc)
        XCTAssertEqual(n.title, "Call ended · answers were off for part of it")
        XCTAssertEqual(n.detail, "No answers after 08:00. The transcript of the whole call is complete. No summary could be written.")
        XCTAssertTrue(VerseController.answersOffNote(since: at, summaryWritten: true, timeZone: utc).detail.hasSuffix("The summary was written."))
    }

    func testRulesAndLabels() {
        XCTAssertTrue(SessionStop.canStop(running: true, stopping: false))
        XCTAssertFalse(SessionStop.canStop(running: true, stopping: true))
        XCTAssertFalse(SessionStop.canStop(running: false, stopping: false))
        XCTAssertEqual(SessionStop.title(stopping: false), "Stop")
        XCTAssertEqual(SessionStop.title(stopping: true), "Stopping…")
        XCTAssertEqual(SessionStop.accessibilityLabel(stopping: false), "Stop session")
    }
}
