import Foundation

/// Tells the app's own process from a test run. A test never reads or writes the owner's files: a default path that a test
/// forgot to replace stops the run and names the file.
enum TestRun {
    static let isActive = NSClassFromString("XCTestCase") != nil
    private static let nowhere = "/dev/null/owner/"

    /// `name` under `~/Library/Application Support/Verse/`. In a test run a path that cannot exist, for `stopIfOwnerFile`: the app's
    /// objects take these defaults when they are made, before a test can give them another path.
    static func ownerFile(_ name: String, isDirectory: Bool, testRun: Bool = isActive) -> URL {
        if testRun { return URL(fileURLWithPath: nowhere + name, isDirectory: isDirectory) }
        return URL.applicationSupportDirectory.appendingPathComponent("Verse/" + name, isDirectory: isDirectory)
    }

    /// Call it where such a file is about to be used. Returns `url`.
    @discardableResult
    static func stopIfOwnerFile(_ url: URL) -> URL {
        if isActive, url.path.hasPrefix(nowhere) {
            fatalError("a test reached the owner's own \(url.path.dropFirst(nowhere.count)): pass a temporary path")
        }
        return url
    }
}

/// Which build is running: the first line of each start in the log, and the last row of the menu.
public struct BuildInfo: Sendable, Equatable {
    public var version: String
    public var build: String
    /// The commit of the installed pair, nil for a development build.
    public var release: String?
    /// The protocol number the release check read from this pair's brain, nil when it reported none.
    public var protocolNumber: Int?

    /// `info`: the app's Info.plist. A release keeps its `RELEASE.json` beside the brain folder that Info.plist names.
    public init(info: [String: Any]) {
        version = info["CFBundleShortVersionString"] as? String ?? "?"
        build = info["CFBundleVersion"] as? String ?? "?"
        release = info["VerseRelease"] as? String
        if release != nil, let brain = info["VerseBrainDir"] as? String,
           let data = try? Data(contentsOf: URL(fileURLWithPath: brain).deletingLastPathComponent().appendingPathComponent("RELEASE.json")),
           let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            protocolNumber = record["protocol"] as? Int
        }
    }

    public static let current = BuildInfo(info: Bundle.main.infoDictionary ?? [:])

    public var menuLine: String { "Verse \(version) (\(build)) · \(release ?? "dev")" }

    public var logLine: String {
        "start: Verse \(version) (\(build)), release \(release ?? "none (development build)"), "
            + "protocol \(protocolNumber.map(String.init) ?? "not reported")"
    }
}

/// A small rotating log file at `~/Library/Logs/Verse/verse.log`: at 1 MB it rolls to `verse.log.1`, and the two before that are
/// kept as `.2` and `.3`. `VERSE_LOG_PATH` names another file; a test run writes to the temporary folder.
///
/// It gets the app's own lines and the runner/brain stderr lines. Never audio, never key material: callers pass only
/// log text, and lines that look like an API key are masked as a last guard.
public final class FileLog: @unchecked Sendable {
    public static let shared = FileLog()

    /// Rolled files kept beside the current one.
    static let keptFiles = 3

    public static var defaultURL: URL { defaultURL(environment: ProcessInfo.processInfo.environment, testRun: TestRun.isActive) }

    static func defaultURL(environment: [String: String], testRun: Bool) -> URL {
        if let path = environment["VERSE_LOG_PATH"], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        let folder = testRun ? FileManager.default.temporaryDirectory.appendingPathComponent("verse-tests", isDirectory: true)
            : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Verse", isDirectory: true)
        return folder.appendingPathComponent("verse.log")
    }

    public let url: URL
    private let maxBytes: UInt64
    private let lock = NSLock()
    private var handle: FileHandle?
    private var failedWrites = 0
    private let stamp: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    public init(url: URL = FileLog.defaultURL, maxBytes: UInt64 = 1_000_000) {
        self.url = url
        self.maxBytes = maxBytes
    }

    /// Masks anything shaped like an Anthropic key.
    static func scrub(_ s: String) -> String {
        s.replacingOccurrences(of: #"sk-ant-[A-Za-z0-9_\-]+"#, with: "sk-ant-***", options: .regularExpression)
    }

    public func write(_ line: String) {
        let text = "\(stamp.string(from: Date())) \(Self.scrub(line))\n"
        lock.lock()
        defer { lock.unlock() }
        if handle == nil { open() }
        guard let h = handle else { return }
        // Review U1: the throwing calls. `seekToEndOfFile()`/`write(_:)`/`offsetInFile` raise an Objective-C exception on an
        // I/O error (a full disk), which no Swift code can catch: every brain stderr line comes through here, so one failed
        // write would end the app. A failed write drops the line and closes the file; the next line opens it again.
        do {
            try h.seekToEnd()
            try h.write(contentsOf: Data(text.utf8))
            if try h.offset() > maxBytes { rotate() }
        } catch {
            try? h.close()
            handle = nil
            failedWrites += 1
        }
    }

    /// Lines dropped because the file could not be written (for tests and diagnostics).
    public var droppedLines: Int {
        lock.lock()
        defer { lock.unlock() }
        return failedWrites
    }

    /// Tests only: the open handle, to break it.
    var handleForTesting: FileHandle? {
        lock.lock()
        defer { lock.unlock() }
        return handle
    }

    private func open() {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: url)
    }

    private func rotate() {
        try? handle?.close()
        handle = nil
        let fm = FileManager.default
        func rolled(_ n: Int) -> URL { n == 0 ? url : url.appendingPathExtension("\(n)") }
        try? fm.removeItem(at: rolled(Self.keptFiles))
        for n in stride(from: Self.keptFiles, to: 0, by: -1) { try? fm.moveItem(at: rolled(n - 1), to: rolled(n)) }
        open()
    }
}
