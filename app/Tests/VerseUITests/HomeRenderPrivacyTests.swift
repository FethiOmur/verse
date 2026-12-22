import Foundation
@testable import VerseUI
import XCTest

/// Renders show fixtures, never the user's own data. `HomeRender.Fixtures` builds every model over a temporary folder; this pins
/// that nothing it exposes comes from `~/Library/Application Support/Verse/sessions`, the spend ledger, the event map, the
/// reports folder or the real profile.
@MainActor
final class HomeRenderPrivacyTests: XCTestCase {
    func testEveryFixtureModelReadsOnlyTheTemporaryFolder() throws {
        let fixtures = try HomeRender.Fixtures()
        defer { fixtures.cleanUp() }
        let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        func inTemp(_ url: URL?, _ what: String) {
            let path = url?.resolvingSymlinksInPath().path ?? ""
            XCTAssertTrue(path.hasPrefix(temp), "\(what) must be under the temporary folder, got \(path)")
            XCTAssertFalse(path.contains("Application Support/Verse"), "\(what) reads the user's own folder")
        }
        inTemp(fixtures.controller.sessionsRoot, "the controller's sessions root")
        inTemp(fixtures.sim.sessionsRoot, "Practice's sessions root")
        inTemp(fixtures.sessions.root, "the Sessions page's root")
        inTemp(fixtures.controller.eventSessions.url, "the event map")
        inTemp(fixtures.sessions.eventMap.url, "the Sessions page's event map")
        inTemp(fixtures.sim.lastReport, "the last practice report")
        inTemp(fixtures.profileDir, "the Me profile")
        XCTAssertEqual(fixtures.controller.monthSpend, 12.30, "Settings → Spend shows a fixture figure, not the ledger")
        XCTAssertEqual(fixtures.controller.sessionSpend, 0.84)
    }

    /// In a test run the default sessions folder is always empty, so comparing with its names would prove nothing. What the pages
    /// show must be folders of the fixture instead, and every list must read the fixture's folder.
    func testEveryPageShowsOnlyTheFixtureSessions() throws {
        let fixtures = try HomeRender.Fixtures()
        defer { fixtures.cleanUp() }
        let root = fixtures.root.appendingPathComponent("sessions", isDirectory: true)
        let written = Set(try FileManager.default.contentsOfDirectory(atPath: root.path))
        for (page, folder, names) in [
            ("the Sessions page", fixtures.sessions.root, fixtures.sessions.sessions.map(\.name)),
            ("the controller", fixtures.controller.sessionsRoot, fixtures.controller.sessions),
            ("Practice", fixtures.sim.sessionsRoot, fixtures.sim.meetings.map(\.name)),
        ] {
            XCTAssertEqual(folder.standardizedFileURL.path, root.standardizedFileURL.path, "\(page) reads another folder")
            XCTAssertEqual(Set(names).subtracting(written), [], "\(page) shows a session that is not a fixture")
        }
        // Practice's list is empty here: the fixture packs are.
        XCTAssertTrue(fixtures.sessions.sessions.contains { $0.name == fixtures.selectedSession }, "the Sessions page has the fixtures")
        XCTAssertTrue(fixtures.controller.sessions.contains(fixtures.selectedSession), "the controller has the fixtures")
    }
}
