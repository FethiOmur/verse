import Foundation
@testable import VerseUI
import XCTest

/// Settings stores for tests. Each one is a file in a temporary folder of this process, which is removed when the process ends.
///
/// Not a plain suite name: that is a file in the user's `~/Library/Preferences`, and removing the domain afterwards only empties
/// it (a deleted file is written again by the preferences daemon). A suite whose name is a full path is kept at that path.
enum TestDefaults {
    private static let folder: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("verse-test-defaults-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        atexit { try? FileManager.default.removeItem(at: TestDefaults.folder) }
        return url
    }()

    /// A suite name nobody else uses, for a test that opens the same store twice ("a relaunch").
    static func suite() -> String { folder.appendingPathComponent(UUID().uuidString).path }

    /// The store with that name; without a name a new, empty one.
    static func make(suite: String = suite()) -> UserDefaults { UserDefaults(suiteName: suite)! }
}

final class TestDefaultsTests: XCTestCase {
    func testAStoreKeepsItsValuesOutsideThePreferencesFolder() throws {
        let suite = TestDefaults.suite()
        let store = TestDefaults.make(suite: suite)
        store.set("kept", forKey: "key")
        XCTAssertEqual(TestDefaults.make(suite: suite).string(forKey: "key"), "kept", "a second store with the same name reads it")
        XCTAssertNil(TestDefaults.make().string(forKey: "key"), "a new store is empty")

        store.synchronize()
        XCTAssertTrue(FileManager.default.fileExists(atPath: suite + ".plist"))
        let name = URL(fileURLWithPath: suite).lastPathComponent
        let preferences = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences")
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: preferences.path).contains { $0.contains(name) })
    }
}
