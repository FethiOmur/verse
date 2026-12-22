import Darwin
import Foundation
import Testing
@testable import VerseUI
import XCTest

/// Review U1: an I/O error while logging (a full disk) drops the line instead of raising an Objective-C exception that ends
/// the app, and logging resumes with the next line.
final class FileLogTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("verse-filelog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testAWriteErrorDropsTheLineAndTheLogRecovers() throws {
        let url = dir.appendingPathComponent("verse.log")
        let log = FileLog(url: url)
        log.write("first line")
        let h = try XCTUnwrap(log.handleForTesting)
        // Swap the handle's descriptor for a read-only one on the same file: the next write fails (EBADF), the way a full
        // disk fails it (ENOSPC). The descriptor number stays the handle's own, so closing it later is safe.
        let ro = open(url.path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(ro, 0)
        XCTAssertEqual(dup2(ro, h.fileDescriptor), h.fileDescriptor)
        close(ro)

        log.write("lost line")      // before the fix: NSFileHandleOperationException, the whole process ends here
        XCTAssertEqual(log.droppedLines, 1)
        XCTAssertNil(log.handleForTesting, "the broken handle is closed")

        log.write("after the error")
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("first line"), text)
        XCTAssertTrue(text.contains("after the error"), text)
        XCTAssertFalse(text.contains("lost line"), text)
        XCTAssertEqual(log.droppedLines, 1)
    }

    func testThreeRolledFilesAreKept() throws {
        let url = dir.appendingPathComponent("verse.log")
        let log = FileLog(url: url, maxBytes: 1)      // every line fills the file
        for n in 1...5 { log.write("line \(n)") }
        func text(_ suffix: String) throws -> String { try String(contentsOf: dir.appendingPathComponent("verse.log" + suffix), encoding: .utf8) }
        XCTAssertEqual(try text(""), "")
        XCTAssertTrue(try text(".1").contains("line 5"))
        XCTAssertTrue(try text(".2").contains("line 4"))
        XCTAssertTrue(try text(".3").contains("line 3"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, 4, "older ones are gone")
    }

    func testATestRunNeverLogsToTheRealFile() {
        let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs").path
        XCTAssertFalse(FileLog.shared.url.path.hasPrefix(logs), FileLog.shared.url.path)

        XCTAssertEqual(FileLog.defaultURL(environment: [:], testRun: false).path, logs + "/Verse/verse.log")
        XCTAssertFalse(FileLog.defaultURL(environment: ["VERSE_LOG_PATH": ""], testRun: true).path.hasPrefix(logs))
        for testRun in [true, false] {
            XCTAssertEqual(FileLog.defaultURL(environment: ["VERSE_LOG_PATH": "/tmp/other.log"], testRun: testRun).path, "/tmp/other.log")
        }
    }

    // MARK: which build is running

    func testAReleaseNamesItsCommitAndTheProtocolOfItsBrain() throws {
        try Data(#"{"sha": "abc1234", "protocol": 3}"#.utf8).write(to: dir.appendingPathComponent("RELEASE.json"))
        let info = BuildInfo(info: ["CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "212", "VerseRelease": "abc1234",
                                    "VerseBrainDir": dir.appendingPathComponent("brain").path])
        XCTAssertEqual(info.logLine, "start: Verse 0.1.0 (212), release abc1234, protocol 3")
        XCTAssertEqual(info.menuLine, "Verse 0.1.0 (212) · abc1234")
    }

    func testADevelopmentBuildAndASilentBrainAreNamedAsSuch() throws {
        let dev = BuildInfo(info: ["CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "1", "VerseBrainDir": "/repo/brain"])
        XCTAssertEqual(dev.logLine, "start: Verse 0.1.0 (1), release none (development build), protocol not reported")
        XCTAssertEqual(dev.menuLine, "Verse 0.1.0 (1) · dev")

        try Data(#"{"sha": "abc1234", "protocol": null}"#.utf8).write(to: dir.appendingPathComponent("RELEASE.json"))
        XCTAssertNil(BuildInfo(info: ["VerseRelease": "abc1234", "VerseBrainDir": dir.appendingPathComponent("brain").path]).protocolNumber)
    }
}

/// A test that forgot to replace one of the owner's folders stops with a message, in both test frameworks.
@Suite("The owner's files in a test run")
struct OwnerFilesInTestsTests {
    @Test func theMemoryFolderStopsTheRun() async {
        await #expect(processExitsWith: .failure) { _ = MemoryPaths.live }
    }

    @Test func theProfileFolderStopsTheRun() async {
        await #expect(processExitsWith: .failure) { _ = await MeModel.defaultDirectory }
    }

    @Test func theRecentDictationsStopTheRun() async {
        await #expect(processExitsWith: .failure) { _ = await DictationHistory().last }
    }

    @Test func aSessionStopsTheRun() async {
        await #expect(processExitsWith: .failure) { _ = SessionCatalog.url("some-session") }
    }

    @Test func theAppKeepsThemInApplicationSupport() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(TestRun.ownerFile("sessions", isDirectory: true, testRun: false).path == home + "/Library/Application Support/Verse/sessions")
    }

    @Test func theSessionsFolderIsEmptyAndCannotBeWritten() {
        #expect(SessionCatalog.list().isEmpty)
        #expect(throws: (any Error).self) {
            try FileManager.default.createDirectory(at: SessionCatalog.root, withIntermediateDirectories: true)
        }
    }
}
