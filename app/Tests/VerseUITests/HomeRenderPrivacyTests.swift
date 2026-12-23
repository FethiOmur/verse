import AppKit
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
        // Its settings are a file in the fixture's folder; a plain suite name would leave one in his Preferences folder.
        fixtures.sessions.setMode(.recent)
        let settings = UserDefaults(suiteName: fixtures.root.appendingPathComponent("settings").path)
        XCTAssertEqual(settings?.string(forKey: HomeSessionsModel.modeKey), "recent", "the settings are kept somewhere else")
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
        XCTAssertTrue(fixtures.sessions.sessions.contains { $0.name == fixtures.selectedSession }, "the Sessions page has the fixtures")
        XCTAssertTrue(fixtures.controller.sessions.contains(fixtures.selectedSession), "the controller has the fixtures")
        XCTAssertTrue(fixtures.sim.meetings.contains { $0.name == fixtures.selectedSession }, "Practice has the fixtures")
    }

    // MARK: the process

    /// Every build of the app has its bundle id, so the id alone let a render index his memory and start the brain.
    func testARenderIsNotTheLiveApp() {
        let id = AppSettings.suiteName
        XCTAssertTrue(HomeRenderProcess.isLiveApp(bundleID: id, environment: [:]))
        XCTAssertFalse(HomeRenderProcess.isLiveApp(bundleID: id, environment: [HomeRenderProcess.homeVariable: "/tmp/x"]))
        XCTAssertFalse(HomeRenderProcess.isLiveApp(bundleID: "com.apple.xctest", environment: [:]))
    }

    /// The profile is given to the system as it is in a render, with a scratch folder in the place of his home.
    func testTheSandboxKeepsARenderOutOfTheOwnersFilesAndKeys() throws {
        let fm = FileManager.default
        let temp = try XCTUnwrap(HomeRenderProcess.realPath(fm.temporaryDirectory.path))
        let owner = URL(fileURLWithPath: temp).appendingPathComponent("verse-owner-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: owner) }
        let closed = ["Library/Application Support/Verse", "Library/Logs/Verse", "Library/Preferences", "Library/Caches", "Library/Keychains"]
        for folder in closed { try fm.createDirectory(at: owner.appendingPathComponent(folder), withIntermediateDirectories: true) }
        let session = owner.appendingPathComponent("Library/Application Support/Verse/note.md")
        let settings = owner.appendingPathComponent("Library/Preferences/\(AppSettings.suiteName).plist")
        for file in [session, settings, owner.appendingPathComponent("open.txt")] { try Data("x".utf8).write(to: file) }

        func status(_ command: String...) throws -> Int32 {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            p.arguments = ["-D", "OWNER=\(owner.path)", "-p", HomeRenderProcess.sandboxProfile] + command
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus
        }
        // The profile is valid and leaves the rest alone.
        XCTAssertEqual(try status("/bin/cat", owner.appendingPathComponent("open.txt").path), 0)
        XCTAssertEqual(try status("/usr/bin/touch", owner.appendingPathComponent("picture.png").path), 0)
        for file in [session, settings] { XCTAssertNotEqual(try status("/bin/cat", file.path), 0, "\(file.lastPathComponent) can be read") }
        for folder in closed {
            let file = owner.appendingPathComponent(folder + "/new")
            XCTAssertNotEqual(try status("/usr/bin/touch", file.path), 0, "\(folder) can be written")
            XCTAssertFalse(fm.fileExists(atPath: file.path))
        }
        XCTAssertNotEqual(try status("/usr/bin/security", "help"), 0, "a render can ask for a key")
    }

    /// `VERSE_RENDER_HOME` can be set by hand. A render deleted whatever folder it named.
    func testARenderDeletesOnlyAScratchHomeOfItsOwn() throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory
        let owner = temp.appendingPathComponent("verse-owner-\(UUID().uuidString)", isDirectory: true)
        let scratch = temp.appendingPathComponent("verse-render-\(UUID().uuidString)", isDirectory: true)
        let named = temp.appendingPathComponent("verse-render-notes-\(UUID().uuidString)", isDirectory: true)
        let link = temp.appendingPathComponent("verse-render-\(UUID().uuidString)")
        let elsewhere = owner.appendingPathComponent("verse-render-\(UUID().uuidString)", isDirectory: true)
        defer { for url in [link, owner, scratch, named] { try? fm.removeItem(at: url) } }
        for folder in [owner, scratch, named, elsewhere] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("keep".utf8).write(to: folder.appendingPathComponent("file.txt"))
        }
        try fm.createSymbolicLink(at: link, withDestinationURL: owner)

        for (folder, what) in [(owner, "a folder of the owner"), (elsewhere, "a folder outside the temporary one"),
                               (named, "a folder with another name"), (link, "the target of a link"),
                               (scratch.appendingPathComponent("../\(owner.lastPathComponent)"), "a path through the scratch home")] {
            HomeRenderProcess.removeScratchHome(folder)
            XCTAssertTrue(fm.fileExists(atPath: folder.appendingPathComponent("file.txt").path), "\(what) was deleted")
        }
        HomeRenderProcess.removeScratchHome(scratch)
        XCTAssertFalse(fm.fileExists(atPath: scratch.path), "the scratch home stays behind")
    }

    func testARenderNeverTakesTheKeyboard() {
        let w = HomeRender.RenderWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.borderless], backing: .buffered, defer: true)
        w.isReleasedWhenClosed = false
        XCTAssertFalse(w.canBecomeKey)
        XCTAssertFalse(w.canBecomeMain)
        XCTAssertTrue(w.isKeyWindow, "native controls draw as in the window in front")
    }

    func testARequestThatCannotBeReadIsAnErrorAndNeverStartsTheApp() throws {
        func read(_ arguments: String..., environment: [String: String] = [:]) -> Result<HomeRenderProcess.Request, HomeRenderProcess.UsageError>? {
            HomeRenderProcess.request(arguments: ["Verse"] + arguments, environment: environment)
        }
        XCTAssertNil(read())
        XCTAssertNil(read("--open-home", "settings"))
        let all = try XCTUnwrap(read("--render-home", "/tmp/out")).get()
        XCTAssertEqual(all, .init(directory: URL(fileURLWithPath: "/tmp/out", isDirectory: true), names: [], languages: [.en, .it, .tr]))
        let some = try XCTUnwrap(read("--render-home", "/tmp/out", "sessions-ask", "--no-hotkeys", environment: ["VERSE_RENDER_LANG": "tr"])).get()
        XCTAssertEqual(some.names, ["sessions-ask"])
        XCTAssertEqual(some.languages, [.tr])
        for bad in [read("--render-home"), read("--render-home", "--fake-brain"), read("--render-home", "/tmp/out", "nopage"),
                    read("--render-home", "/tmp/out", environment: ["VERSE_RENDER_LANG": "xx"])] {
            XCTAssertThrowsError(try XCTUnwrap(bad).get())
        }
    }

    // MARK: what is rendered

    func testEveryPageComesInBothSizesThreeLanguagesAndBothAppearances() {
        let shots = HomeRender.shots(of: HomeRender.states())
        XCTAssertEqual(Set(shots.map(\.fileName)).count, shots.count, "two pictures share a file name")
        for page in HomePage.allCases {
            let full = shots.filter { $0.state.name == page.rawValue }
            XCTAssertEqual(full.count, 12, page.rawValue)
            XCTAssertEqual(Set(full.map(\.size.window.width)), [900, 1440])
            XCTAssertEqual(Set(full.map(\.size.window.height)), [600, 900])
            let (columns, rows) = ContactSheet.grid(full, row: { $0.language.rawValue }, column: { "\($0.size.name) \($0.mode)" })
            XCTAssertEqual(rows.map(\.label), ["en", "it", "tr"])
            XCTAssertEqual(columns.count, 4)
            XCTAssertTrue(rows.allSatisfy { $0.cells.allSatisfy { $0 != nil } })
        }
        XCTAssertEqual(HomeRender.states(named: ["people"]).map(\.name), ["people", "people-stale", "people-nobrief", "people-empty"])
    }

    /// The everyday window: as many sessions, as long a title and as many lines as a real one has, and nothing filled in.
    func testTheEverydayFixtureIsAsFullAsARealWindow() throws {
        let f = try HomeRender.Fixtures(language: .en, filled: false)
        defer { f.cleanUp() }
        XCTAssertEqual(f.sessions.sessions.count, 60)
        let long = try XCTUnwrap(f.sessions.session(named: f.longSession))
        XCTAssertEqual(long.title.count, 70)
        let detail = HomeSessionDetail.load(long)
        XCTAssertEqual(detail.sections.first { $0.title == "Actions" }?.items.count, 14)
        let answers = SessionAnswers.load(sessionDir: long.dir, ownerName: "Dana")
        XCTAssertEqual([answers.questions.count, answers.remarks.count], [40, 2])
        XCTAssertTrue(f.sessions.session(named: f.unpreparedSession)?.unprepared == true)
        XCTAssertFalse(f.upNext.calendarOn)
        XCTAssertEqual(f.controller.startPreview().session, f.selectedSession)
        XCTAssertTrue(f.conversation.thread.isEmpty)
    }
}
