import AppKit
import Foundation
import SwiftUI
import VerseMeet
import VerseTurns
@testable import VerseUI
import XCTest

/// Today: which card is on top in each state, what its sentence and its buttons rest on, the last call, the later meetings, and that the
/// sidebar still leads to every page. Invented sessions in a temp folder, an injected clock and calendar.
@MainActor
final class TodayPageTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_792_000_000)

    override func tearDown() async throws { L10nState.shared.apply(.en) }

    private func event(_ id: String, inMinutes m: Double, title: String = "Harbor review") -> MeetingEvent {
        MeetingEvent(id: id, title: title, start: now.addingTimeInterval(m * 60), end: now.addingTimeInterval((m + 30) * 60),
                     attendees: [Attendee(name: "Test Owner", email: "owner@example.invalid"), Attendee(name: "Ingrid S", email: "ingrid@example.invalid")],
                     provider: .zoom)
    }

    private func controller(sessions: [String] = [], events: [MeetingEvent] = [], links: [String: String] = [:]) throws -> VerseController {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("verse-today-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for name in sessions {
            let d = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            try Data().write(to: d.appendingPathComponent("pack.md"))
            try Data("{\"id\":1}\n{\"id\":2}\n\n{\"id\":3}\n".utf8).write(to: d.appendingPathComponent("bank.jsonl"))
        }
        let c = VerseController(settings: AppSettings(defaults: TestDefaults.make()), launch: LaunchOptions(arguments: []))
        let meeting = MeetingSettings(defaults: TestDefaults.make())
        meeting.useCalendar = true
        c.meeting = MeetingCoordinator(host: c, settings: meeting)
        c.sessionsRoot = root
        c.clock = { [now] in now }
        c.eventSessions = EventSessionMap(url: root.appendingPathComponent("event-sessions.json"))
        for e in events { if let session = links[e.id] { c.eventSessions.link(e, session: session) } }
        c.eventsAround = { _ in events }
        c.selectionEvents = { _ in events }
        c.routeFacts = { QuickStart.RouteFacts() }
        c.refreshSessions()
        c.selector.reevaluate()
        return c
    }

    private func card(_ c: VerseController, hasSessions: Bool = true) -> TodayCall { TodayCall.of(c, hasSessions: hasSessions, now: now) }

    // MARK: the card in each state

    func testAPreparedMeetingIsOnTopWithItsAnswersAndStartUsesIt() throws {
        let c = try controller(sessions: ["harbor-review"], events: [event("e1", inMinutes: 40)], links: ["e1": "harbor-review"])
        let call = card(c)
        XCTAssertEqual(call.kind, .prepared)
        XCTAssertEqual(call.title, "Harbor review")
        XCTAssertEqual(call.session, "harbor-review")
        XCTAssertTrue(try XCTUnwrap(call.when).contains("Zoom"))
        XCTAssertNil(call.startNote, "Start does what the card promises")
        XCTAssertEqual(c.startPreview(now: now).session, call.session, "the card and the footer's Start are one choice")
        XCTAssertEqual(TodayCall.answers(in: c.sessionsRoot.appendingPathComponent("harbor-review")), 3)
        XCTAssertEqual(call.sentence(answers: 3), "Prepared, with 3 answers.")
        XCTAssertEqual(call.sentence(answers: 1), "Prepared, with one answer.")
        XCTAssertEqual(call.sentence(answers: nil), "Prepared.")
    }

    /// Start takes a meeting's preparation from an hour before it. The card says so while that is not yet the case.
    func testAPreparedMeetingFarAheadSaysThatStartIsNotForItYet() throws {
        let c = try controller(sessions: ["harbor-review"], events: [event("e1", inMinutes: 150)], links: ["e1": "harbor-review"])
        let call = card(c)
        XCTAssertEqual(call.kind, .prepared)
        XCTAssertNil(c.startPreview(now: now).session)
        XCTAssertTrue(try XCTUnwrap(call.startNote).contains("unprepared call"))
    }

    func testAnUnpreparedMeetingLeadsWithPrepareUntilItIsNear() throws {
        let far = card(try controller(sessions: ["other-talk"], events: [event("e1", inMinutes: 150)]))
        XCTAssertEqual(far.kind, .notPrepared)
        XCTAssertNil(far.session)
        XCTAssertTrue(far.leadsWithPrepare)
        XCTAssertFalse(far.canChangeType, "there is no session to keep the kind of call in")
        XCTAssertEqual(far.sentence(answers: nil), "Not prepared yet. You can start without it.")
        let near = card(try controller(sessions: ["other-talk"], events: [event("e1", inMinutes: 20)]))
        XCTAssertEqual(near.kind, .notPrepared)
        XCTAssertFalse(near.leadsWithPrepare, "Start is the lime action now")
    }

    /// Start takes the first prepared meeting around now, also when the card is about another one: the card must name it.
    func testTheCardNamesTheOtherMeetingThatStartWouldUse() throws {
        let later = try controller(sessions: ["harbor-review"], events: [event("b", inMinutes: 10, title: "Ledger talk"), event("a", inMinutes: 45)],
                                   links: ["a": "harbor-review"])
        let justOver = try controller(sessions: ["harbor-review"], events: [event("a", inMinutes: -35), event("b", inMinutes: 20, title: "Ledger talk")],
                                      links: ["a": "harbor-review"])
        for c in [later, justOver] {
            let call = card(c)
            XCTAssertEqual(c.startPreview(now: now).session, "harbor-review")
            XCTAssertEqual(call.title, "Ledger talk")
            XCTAssertEqual(call.kind, .notPrepared)
            XCTAssertTrue(try XCTUnwrap(call.startNote).contains("Start now uses"))
            XCTAssertFalse(call.sentence(answers: nil).contains("start without"))
        }
        let nothing = try controller(sessions: ["harbor-review"], events: [event("a", inMinutes: -35)], links: ["a": "harbor-review"])
        let call = card(nothing)
        XCTAssertEqual(nothing.startPreview(now: now).session, "harbor-review")
        XCTAssertEqual(call.kind, .nothing)
        XCTAssertTrue(call.sentence(answers: nil).contains("Start now uses"))
    }

    func testAMeetingThatIsBeingPreparedSaysSo() async throws {
        let c = try controller(events: [event("e1", inMinutes: 150)])
        c.eventPrepare = { _, _ in
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }
        c.prepareNextMeeting()
        XCTAssertEqual(card(c).kind, .preparing)
    }

    func testWithoutAMeetingTheCardOffersStartAndTheFirstTimeAPreparation() throws {
        let c = try controller(sessions: ["harbor-review"])
        XCTAssertEqual(card(c).kind, .nothing)
        XCTAssertEqual(card(try controller(), hasSessions: false).kind, .firstStart)
        XCTAssertEqual(card(try controller(), hasSessions: true).kind, .nothing, "he held a call before, without a preparation")
        c.selector.choose("harbor-review")
        let chosen = card(c)
        XCTAssertEqual(chosen.kind, .prepared)
        XCTAssertEqual(chosen.session, "harbor-review")
        XCTAssertNil(chosen.when, "a session he chose has no time")
    }

    func testARunningCallIsOnTopWhateverComesNext() throws {
        let c = try controller(sessions: ["harbor-review", "corvo-pricing"], events: [event("e1", inMinutes: 40)], links: ["e1": "corvo-pricing"])
        c.setRunningForPreview(true, session: c.sessionsRoot.appendingPathComponent("harbor-review"), type: .work)
        let call = card(c)
        XCTAssertEqual(call.kind, .running)
        XCTAssertEqual(call.session, "harbor-review")
        XCTAssertEqual(call.type, .work)
        XCTAssertEqual(TodayLater.list(c, now: now).map(\.id), [event("e1", inMinutes: 40).occurrenceKey], "the next meeting moves down to Later")
    }

    /// The label shows and changes the session's own kind of call: there is no second place for it.
    func testTheKindOfCallIsTheSessionsOwn() throws {
        let c = try controller(sessions: ["harbor-review"], events: [event("e1", inMinutes: 40)], links: ["e1": "harbor-review"])
        XCTAssertTrue(card(c).canChangeType)
        for type in CallType.allCases {
            c.setCallType(type, of: "harbor-review")
            XCTAssertEqual(card(c).type, type)
            XCTAssertEqual(CallFile.type(in: c.sessionsRoot.appendingPathComponent("harbor-review")), type)
        }
    }

    // MARK: later

    func testLaterHasAtMostFourMeetingsWithoutTheNextOne() throws {
        let events = (0..<7).map { event("e\($0)", inMinutes: 40 + Double($0) * 60, title: "Meeting \($0)") }
        let c = try controller(sessions: ["corvo-pricing"], events: events, links: ["e2": "corvo-pricing"])
        let later = TodayLater.list(c, now: now)
        XCTAssertEqual(later.map(\.event.title), ["Meeting 1", "Meeting 2", "Meeting 3", "Meeting 4"])
        XCTAssertEqual(later.map(\.session), [nil, "corvo-pricing", nil, nil])
        XCTAssertTrue(TodayLater.list(try controller(), now: now).isEmpty, "no meetings, no section")
        XCTAssertTrue(TodayLater.list(try controller(events: [events[0]]), now: now).isEmpty, "only the next one, no section")
    }

    // MARK: the last call

    func testTheLastCallIsTheNewestOneHeldAndShowsWhatIsStillOpen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("verse-last-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        func session(_ name: String, daysAgo: Double, held: Bool) throws {
            let d = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            let created = ISO8601DateFormatter().string(from: now.addingTimeInterval(-daysAgo * 86_400))
            try Data(#"{"created_at":"\#(created)"}"#.utf8).write(to: d.appendingPathComponent("meta.json"))
            try Data().write(to: d.appendingPathComponent("pack.md"))
            if held {
                try Data("## Summary\n\nFine.\n\n## Actions\n\n- Send the scope\n- Ask Marta\n- Book the room\n".utf8).write(to: d.appendingPathComponent("summary.md"))
            }
        }
        try session("only-prepared", daysAgo: 0, held: false)
        try session("harbor-review", daysAgo: 1, held: true)
        try session("older-call", daysAgo: 3, held: true)
        let list = ["only-prepared", "harbor-review", "older-call"].map { HomeSession.load(name: $0, root: root) }
        let newest = try XCTUnwrap(TodayLastCall.newest(list, recording: nil))
        XCTAssertEqual(newest.name, "harbor-review")
        XCTAssertEqual(TodayLastCall.newest(list, recording: "harbor-review")?.name, "older-call", "the running call is not the last one")
        XCTAssertNil(TodayLastCall.newest([list[0]], recording: nil))
        XCTAssertEqual(TodayLastCall.load(newest, done: ["Ask Marta"]).open, ["Send the scope", "Book the room"])
    }

    // MARK: every page can be reached

    /// Four rows, More, and Prepare from Today and Sessions: nothing that had a page lost its way in.
    func testEveryPageCanStillBeReached() {
        XCTAssertEqual(HomeNavigation.main, [.today, .sessions, .me, .settings])
        var reached = Set(HomeNavigation.main)
        for item in HomeNavigation.more(people: true, folders: true) { if case .page(let p) = item { reached.insert(p) } }
        XCTAssertEqual(Set(HomePage.allCases).subtracting(reached), [.prepare], "Prepare opens from Today and Sessions, not from a row")
        XCTAssertEqual(HomeNavigation.lit(for: .prepare), .today)
        XCTAssertEqual(HomeRouter().page, .today, "the window opens on Today")
        XCTAssertFalse(HomeRouter().moreOpen)
    }

    func testPeopleAndFoldersJoinMoreOnlyWithContent() {
        XCTAssertEqual(HomeNavigation.more(people: false, folders: false), [.page(.practice), .page(.scripts)])
        XCTAssertEqual(HomeNavigation.more(people: true, folders: true), [.page(.practice), .page(.scripts), .page(.people), .folders])
    }

    func testAPersonCountsOnceThereWasAMeetingWithThem() {
        let dir = URL(fileURLWithPath: "/tmp/none")
        var session = HomeSession.load(name: "harbor-review", root: dir)
        var file = PeopleFile()
        file.entities = [MemoryEntity(id: "e-1", kind: .person, name: "Marta Lindqvist", createdAt: now)]
        file.links = ["harbor-review": ["e-1"]]
        XCTAssertFalse(HomeNavigation.hasPeople(file, folders: FoldersFile(), sessions: [session]), "only prepared")
        session.summaryURL = dir
        XCTAssertTrue(HomeNavigation.hasPeople(file, folders: FoldersFile(), sessions: [session]))
        file.entities[0].hidden = true
        XCTAssertFalse(HomeNavigation.hasPeople(file, folders: FoldersFile(), sessions: [session]))
        file.entities = [MemoryEntity(id: "e-1", kind: .company, name: "Harbor Works", createdAt: now)]
        XCTAssertFalse(HomeNavigation.hasPeople(file, folders: FoldersFile(), sessions: [session]), "a company alone is no person")
    }

    // MARK: layout

    func testTodayLaysOutInEveryState() throws {
        _ = NSApplication.shared
        for kind in HomeRender.TodayFixtures.Kind.allCases {
            let fixtures = try HomeRender.TodayFixtures(kind)
            defer { fixtures.cleanUp() }
            let expected: TodayCall.Kind = switch kind {
            case .prepared, .attention: .prepared
            case .notPrepared: .notPrepared
            case .preparing: .preparing
            case .running: .running
            case .nothing: .nothing
            case .first: .firstStart
            }
            let context = fixtures.context()
            XCTAssertEqual(TodayCall.of(context.controller, hasSessions: !context.sessions.sessions.isEmpty, now: context.controller.clock()).kind, expected, kind.rawValue)
            let host = NSHostingView(rootView: HomeRoot(context: context, a11yOverride: HomeA11yOverride(), inWindowGlass: true).frame(width: 900, height: 600))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: true)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, 900, accuracy: 1, kind.rawValue)
            window.contentView = nil
        }
    }
}
