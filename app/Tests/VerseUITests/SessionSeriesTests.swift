import Foundation
import VerseTurns
@testable import VerseUI
import XCTest

/// The series of a recurring meeting, and the kind of call that a session takes from it. Invented names only.
@MainActor
final class SessionSeriesTests: XCTestCase {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("verse-series-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func session(_ name: String, in r: URL, created: String, type: String? = nil) throws {
        let d = r.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try "pack".write(to: d.appendingPathComponent("pack.md"), atomically: true, encoding: .utf8)
        try #"{"created_at":"\#(created)"}"#.write(to: d.appendingPathComponent("meta.json"), atomically: true, encoding: .utf8)
        if let type { try #"{"call_type":"\#(type)"}"#.write(to: d.appendingPathComponent("call.json"), atomically: true, encoding: .utf8) }
    }

    /// The table of `test_series_name` in brain/tests/test_prep_note.py; both sides keep it.
    func testTheRuleIsTheImportersRule() {
        let table: [(String, String?)] = [
            ("harbor-daily-2026-03-03", "harbor-daily"),
            ("harbor-daily-2026-03-03-clean", "harbor-daily"),
            ("harbor-daily-2026-03-03-cards-2", "harbor-daily"),
            ("Harbor-Daily-20260303", "harbor-daily"),
            ("harbor-review-2026-03", "harbor-review"),
            ("northwind-first-interview-v2", "northwind-first-interview"),
            ("northwind-rita-18nov", "northwind-rita"),
            ("northwind-rita-27nov-terms", "northwind-rita-terms"),
            ("harbor-phase2-sync", "harbor-phase2-sync"),
            ("adhoc-20260303-1100-meeting", nil),
            ("conv-20260303-1100-harbor", nil),
            ("20260303-110000-0a1b2c3d", nil),
            ("2026-03-03", nil),
        ]
        for (name, series) in table { XCTAssertEqual(SessionSeries.name(of: name), series, name) }
    }

    func testTheNewestTypedSessionOfTheSeriesDecides() throws {
        let r = try root()
        try session("harbor-daily-2026-03-01", in: r, created: "2026-03-01T08:00:00Z", type: "interview")
        try session("harbor-daily-2026-03-02", in: r, created: "2026-03-02T08:00:00Z", type: "work")
        try session("harbor-daily-2026-03-03", in: r, created: "2026-03-03T08:00:00Z")
        try session("harbor-review-2026-03-03", in: r, created: "2026-03-04T08:00:00Z", type: "private")
        try session("harbor-daily-2026-03-04", in: r, created: "2026-03-04T08:00:00Z")
        XCTAssertEqual(SessionSeries.callType(for: "harbor-daily-2026-03-04", root: r), .work)
        XCTAssertNil(SessionSeries.callType(for: "northwind-first-interview", root: r))
        XCTAssertNil(SessionSeries.callType(for: "adhoc-20260303-1100-meeting", root: r))
    }

    // MARK: the question

    private func controller(_ r: URL, selected: String) -> VerseController {
        let settings = AppSettings(defaults: TestDefaults.make())
        settings.sessionName = selected
        let c = VerseController(settings: settings)
        c.sessionsRoot = r
        c.refreshSessions()
        return c
    }

    func testASessionAsksOnceAndRemembersTheAnswer() throws {
        let r = try root()
        try session("northwind-first-interview", in: r, created: "2026-03-01T08:00:00Z")
        let c = controller(r, selected: "northwind-first-interview")
        XCTAssertEqual(c.pickerModel().asksCallType, "northwind-first-interview")
        XCTAssertEqual(c.pickerModel().capped(1, selected: "northwind-first-interview").asksCallType, "northwind-first-interview")
        c.setCallType(.interview, of: "northwind-first-interview")
        XCTAssertNil(c.pickerModel().asksCallType)
        XCTAssertNil(controller(r, selected: "northwind-first-interview").pickerModel().asksCallType, "also after a relaunch")
    }

    func testTheNextSessionOfASeriesDoesNotAskAgain() throws {
        let r = try root()
        try session("harbor-daily-2026-03-02", in: r, created: "2026-03-02T08:00:00Z", type: "work")
        try session("harbor-daily-2026-03-03", in: r, created: "2026-03-03T08:00:00Z")
        XCTAssertNil(controller(r, selected: "harbor-daily-2026-03-03").pickerModel().asksCallType)
    }
}
