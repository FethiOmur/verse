import Foundation
import VerseMeet
import VerseTurns
@testable import VerseUI
import XCTest

/// A call that the automatic pick started on the room route moves to the meeting route when a meeting app takes the microphone
/// after Start (`QuickStart.MeetingRouteUpgrade`, the coordinator's hook and the controller's start path).
@MainActor
final class MeetingRouteUpgradeTests: XCTestCase {
    // MARK: the decision

    func testAutoPickedRoomMovesToTheMeetingRoute() {
        var u = QuickStart.MeetingRouteUpgrade(autoPicked: true, rehearsal: false)
        XCTAssertTrue(u.meetingDetected(route: .room))
        XCTAssertTrue(u.attempted)
    }

    func testRoomPickedByHandIsNeverChanged() {
        var u = QuickStart.MeetingRouteUpgrade(autoPicked: false, rehearsal: false)
        XCTAssertFalse(u.meetingDetected(route: .room))
        XCTAssertFalse(u.attempted)
    }

    func testRouteChangedByHandDuringTheCallIsHis() {
        var u = QuickStart.MeetingRouteUpgrade(autoPicked: true, rehearsal: false)
        u.routeChosenByHand()
        XCTAssertFalse(u.meetingDetected(route: .room), "a room route he went back to during the call stays")
    }

    func testCallAlreadyOnTheMeetingRouteIsUntouched() {
        var u = QuickStart.MeetingRouteUpgrade(autoPicked: true, rehearsal: false)
        XCTAssertFalse(u.meetingDetected(route: .meeting))
        XCTAssertFalse(u.attempted)
    }

    func testRehearsalIsUntouched() {
        var u = QuickStart.MeetingRouteUpgrade(autoPicked: true, rehearsal: true)
        XCTAssertFalse(u.meetingDetected(route: .room))
        var manual = QuickStart.MeetingRouteUpgrade(autoPicked: false, rehearsal: true)
        XCTAssertFalse(manual.meetingDetected(route: .room))
    }

    func testDetectionFiringTwiceSwitchesOnce() {
        var u = QuickStart.MeetingRouteUpgrade(autoPicked: true, rehearsal: false)
        XCTAssertTrue(u.meetingDetected(route: .room))
        // The switch failed or has not landed yet: the route still reads room, and a second detection still does nothing.
        XCTAssertFalse(u.meetingDetected(route: .room))
        XCTAssertFalse(u.meetingDetected(route: .meeting))
    }

    func testDetectionDuringAnotherSwitchIsSkippedWithoutUsingTheMoveUp() {
        var u = QuickStart.MeetingRouteUpgrade(autoPicked: true, rehearsal: false)
        XCTAssertFalse(u.meetingDetected(route: .room, switching: true))
        XCTAssertFalse(u.attempted)
        XCTAssertTrue(u.meetingDetected(route: .room), "the next detection after the other change still moves the call")
    }

    // MARK: the coordinator tells the host

    private final class RunHost: MeetingHost {
        let settings = AppSettings(defaults: TestDefaults.make())
        let overlay = OverlayModel()
        var running = false
        var stopping = false
        var sessions: [String] = ["sample-call"]
        var detectedDuringRun: [String] = []
        var preparedFor: [String?] = []
        var roomAnswers: [PromptAction] = []
        func prepareToListen(session: String?) { preparedFor.append(session) }
        func answerRoomOffer(_ action: PromptAction) { roomAnswers.append(action) }
        func refreshSessions() {}
        func start() {}
        func startUnprepared() {}
        func showOverlayPanel() {}
        func hideOverlayPanel() {}
        func log(_ line: String) {}
        func meetingDetectedDuringRun(appName: String) { detectedDuringRun.append(appName) }
    }

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func detect(_ host: RunHost) async throws {
        let map = try tempDir().appendingPathComponent("map.json")
        let table = MicTable()
        table.set([AudioProcessInfo(bundleID: "us.zoom.xos", pid: 3, isRunningInput: true, isRunningOutput: true)])
        let c = MeetingCoordinator(host: host, settings: meetingSettings(), calendar: CalendarSource(backend: NoCalendar()),
                                   detector: MeetingDetector(table: table), upcoming: { _ in [] },
                                   eventMap: EventSessionMap(url: map), now: { self.t0 })
        let d = MeetingDetector(table: table, eventLookup: { _ in [] })
        for s in 0...5 { for sig in await d.tick(at: t0.addingTimeInterval(Double(s))) { c.handle(sig) } }
    }

    func testMeetingDetectedWhileACallRunsTellsTheHostAndShowsNoPrompt() async throws {
        let host = RunHost()
        host.running = true
        try await detect(host)
        XCTAssertEqual(host.detectedDuringRun, ["Zoom"])
        XCTAssertEqual(host.preparedFor.count, 0, "the running call has its own")
        XCTAssertNil(host.overlay.state.meetingPrompt)
    }

    func testNoHookWithoutARunningCallOrWhileItStops() async throws {
        let idle = RunHost()
        try await detect(idle)
        XCTAssertEqual(idle.detectedDuringRun, [], "no call: the prompt is the answer")
        XCTAssertNotNil(idle.overlay.state.meetingPrompt)
        XCTAssertEqual(idle.preparedFor.count, 1, "the recognizers load while the question is up")

        let stopping = RunHost()
        stopping.running = true
        stopping.stopping = true
        try await detect(stopping)
        XCTAssertEqual(stopping.detectedDuringRun, [])
    }

    // MARK: the controller's start path

    private func controller(meetingAppHoldsMic: Bool) throws -> (VerseController, () -> [LaunchRequest]) {
        let root = try tempDir()
        let settings = AppSettings(defaults: TestDefaults.make())
        let c = VerseController(settings: settings, launch: LaunchOptions(arguments: []))
        c.sessionsRoot = root
        c.clock = { self.t0 }
        c.eventSessions = EventSessionMap(url: root.appendingPathComponent("event-sessions.json"))
        c.eventsAround = { _ in [] }
        c.routeFacts = { QuickStart.RouteFacts(phoneCallActive: false, meetingAppHoldsMic: meetingAppHoldsMic) }
        c.refreshSessions()
        var launches: [LaunchRequest] = []
        c.launchOverride = { launches.append($0) }
        return (c, { launches })
    }

    func testStartNowMarksTheAutomaticRoomPick() throws {
        let (c, launches) = try controller(meetingAppHoldsMic: false)
        c.startNow()
        let l = try XCTUnwrap(launches().last)
        XCTAssertEqual(l.route, .room)
        XCTAssertTrue(l.autoRoute, "no Audio source override: the room route may move to the meeting route later")
    }

    func testStartNowWithTheAudioSourceOverrideIsNotAutomatic() throws {
        let (c, launches) = try controller(meetingAppHoldsMic: false)
        c.chooseRoute(.room)
        c.startNow()
        let l = try XCTUnwrap(launches().last)
        XCTAssertEqual(l.route, .room)
        XCTAssertFalse(l.autoRoute, "a room route picked by hand is never changed")
    }

    func testTheHookDoesNothingWithoutARunningCall() throws {
        let (c, _) = try controller(meetingAppHoldsMic: false)
        c.meetingDetectedDuringRun(appName: "Zoom")
        XCTAssertFalse(c.routeUpgrade.attempted)
    }

    func testStartUsesTheRoutePickedInTheMenuOnce() throws {
        let (c, launches) = try controller(meetingAppHoldsMic: false)
        let dir = c.sessionsRoot.appendingPathComponent("sample-call")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data().write(to: dir.appendingPathComponent("pack.md"))
        c.settings.sessionName = "sample-call"
        c.chooseRoute(.room)
        c.start()
        c.start()
        XCTAssertEqual(launches().map(\.route), [.room, .meeting])
        XCTAssertEqual(launches().map(\.autoRoute), [false, true])
    }

    // MARK: the recognizers, ahead of the call

    func testModelsAreLoadedAheadOnlyForACallThatStartsInEnglish() throws {
        let (c, _) = try controller(meetingAppHoldsMic: false)
        var loads: [Int] = []
        c.loadRecognizers = { loads.append($0) }
        let dir = c.sessionsRoot.appendingPathComponent("sample-call")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"languages": ["it"]}"#.utf8).write(to: dir.appendingPathComponent("meta.json"))
        c.settings.defaultCallLanguage = "auto"
        c.prepareToListen(session: "sample-call")
        XCTAssertEqual(loads, [], "the Italian recognizer is Apple's")
        c.prepareToListen(session: nil)
        XCTAssertEqual(loads, [2])
        c.settings.defaultCallLanguage = "tr"
        c.prepareToListen(session: nil)
        XCTAssertEqual(loads, [2])
    }

    // MARK: the room offer

    private func waiting() throws -> VerseController {
        let (c, _) = try controller(meetingAppHoldsMic: false)
        c.setRunningForPreview(true)
        c.overlay.sessionStarting(lang: "en", session: "sample-call")
        c.roomOffer = QuickStart.RoomOffer(route: .meeting, mode: .prepared, autoPicked: true, live: true)
        return c
    }

    func testAMinuteWithoutACallOffersTheRoom() throws {
        let c = try waiting()
        c.offerRoomRoute()
        XCTAssertEqual(c.overlay.state.meetingPrompt?.kind, .roomRoute)
        c.answerRoomOffer(.dismiss)
        XCTAssertNil(c.overlay.state.meetingPrompt)
        c.offerRoomRoute()
        XCTAssertNil(c.overlay.state.meetingPrompt, "asked once")
    }

    func testTheOfferGoesWhenTheCallAppears() throws {
        let c = try waiting()
        c.offerRoomRoute()
        c.meetingDetectedDuringRun(appName: "Zoom")
        XCTAssertNil(c.overlay.state.meetingPrompt)
        c.offerRoomRoute()
        XCTAssertNil(c.overlay.state.meetingPrompt)
    }

    func testTheCoordinatorPassesTheAnswerOn() throws {
        let host = RunHost()
        host.running = true
        let c = MeetingCoordinator(host: host, settings: meetingSettings(), calendar: CalendarSource(backend: NoCalendar()),
                                   detector: MeetingDetector(table: MicTable()), upcoming: { _ in [] },
                                   eventMap: EventSessionMap(url: try tempDir().appendingPathComponent("map.json")), now: { self.t0 })
        host.overlay.showPrompt(.roomRoute)
        c.promptAction(.accept)
        c.promptAction(.dismiss)
        XCTAssertEqual(host.roomAnswers, [.accept, .dismiss])
    }

    /// In a running call the question never takes the place of an answer, a cue or the teleprompter.
    func testTheOfferWaitsBehindAnAnswer() {
        var s = OverlayState()
        s.running = true
        s.meetingPrompt = .roomRoute
        func shown(prompter: Bool = false) -> Bool { if case .prompt = IslandKind.resolve(s, prompterOpen: prompter) { return true }; return false }
        XCTAssertTrue(shown())
        XCTAssertFalse(shown(prompter: true))
        s.nudge = OverlayNudge(id: "n", title: "", lines: ["Ask about the rollout"])
        XCTAssertFalse(shown())
        s.nudge = nil
        s.card = OverlayCard(turnID: "r1", question: "What is the plan?")
        XCTAssertFalse(shown())
        s.meetingPrompt = .detected(appName: "Zoom", eventTitle: nil, plan: .unprepared)
        XCTAssertTrue(shown(), "every other prompt comes first, as before")
    }
}
