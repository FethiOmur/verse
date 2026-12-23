import Foundation

/// Session folders under `~/Library/Application Support/Verse/sessions/` that have a `pack.md`.
public enum SessionCatalog {
    public static var root: URL { TestRun.ownerFile("sessions", isDirectory: true) }

    /// Empty for the default root in a test run: `VerseController` lists it before a test can give it another one.
    public static func list(root: URL = root) -> [String] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return [] }
        return names.filter { !$0.hasPrefix(".") && fm.fileExists(atPath: root.appendingPathComponent($0).appendingPathComponent("pack.md").path) }.sorted()
    }

    public static func url(_ name: String, root: URL = root) -> URL {
        TestRun.stopIfOwnerFile(root.appendingPathComponent(name, isDirectory: true))
    }

    /// Makes the session folders and their files readable by the owner only (0700, 0600). New ones are made that way; this is for those that
    /// are there already, once at the start of the app. Links are left alone.
    public static func makePrivate(root: URL = root) {
        let fm = FileManager.default
        func set(_ mode: Int, _ path: String) {
            guard let a = try? fm.attributesOfItem(atPath: path), a[.type] as? FileAttributeType != .typeSymbolicLink,
                  let now = a[.posixPermissions] as? Int, now & 0o077 != 0 else { return }
            try? fm.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
        }
        guard let all = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        set(0o700, root.path)
        for case let url as URL in all {
            set((try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true ? 0o700 : 0o600, url.path)
        }
    }
}

/// What Verse spent, from the brain's `metric.cost_usd`. Each run of a session is one record in `<session>/spend.json`;
/// "this month" sums the records of every session folder.
public struct SpendLedger: Sendable {
    public struct Run: Codable, Sendable, Equatable {
        public var startedAt: Date
        public var costUSD: Double
        /// `"ask"` for the cost of a panel opening of Ask this meeting (spec 3.1), `"brief"` for a pre-meeting brief (memory spec 2.4);
        /// nil is a call run.
        public var kind: String?
        /// The recording this is the cost of (`RunKey`), as in calls.jsonl; nil in older records and for what is no call.
        public var run: String?
        enum CodingKeys: String, CodingKey { case startedAt = "started_at", costUSD = "cost_usd", kind, run }

        public init(startedAt: Date, costUSD: Double, kind: String? = nil, run: String? = nil) {
            self.startedAt = startedAt
            self.costUSD = costUSD
            self.kind = kind
            self.run = run
        }
    }

    struct File: Codable { var runs: [Run] }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    public static func runs(sessionDir: URL) -> [Run] {
        guard let d = try? Data(contentsOf: sessionDir.appendingPathComponent("spend.json")),
              let f = try? decoder.decode(File.self, from: d) else { return [] }
        return f.runs
    }

    /// Writes (or updates) the record for the run that started at `startedAt`. `kind` is nil for a call and `"ask"` for a panel opening
    /// of Ask this meeting; a call and an Ask opening that start in the same second stay two records.
    public static func record(sessionDir: URL, startedAt: Date, costUSD: Double, kind: String? = nil, run: String? = nil) {
        var runs = runs(sessionDir: sessionDir)
        // The file keeps whole seconds (ISO 8601), so both sides compare rounded down: a start at :12.7 must find its own record again.
        let key = startedAt.timeIntervalSince1970.rounded(.down)
        if let i = runs.firstIndex(where: { $0.startedAt.timeIntervalSince1970.rounded(.down) == key && $0.kind == kind }) {
            runs[i].costUSD = costUSD
            runs[i].run = run ?? runs[i].run
        } else {
            runs.append(Run(startedAt: startedAt, costUSD: costUSD, kind: kind, run: run))
        }
        guard let d = try? encoder.encode(File(runs: runs)) else { return }
        try? d.write(to: sessionDir.appendingPathComponent("spend.json"), options: .atomic)
    }

    /// The total of every session's runs in the calendar month of `now`. For the app's own sessions folder it also counts the briefs
    /// that belong to no session (`memory/spend.json`); a scratch `root` never reads the real memory folder.
    public static func thisMonth(root: URL = SessionCatalog.root, now: Date = Date(), calendar: Calendar = .current) -> Double {
        // `VerseController` asks for this while it is made, also in a test.
        let live = !TestRun.isActive && root.standardizedFileURL == SessionCatalog.root.standardizedFileURL
        return thisMonth(root: root, now: now, calendar: calendar, extraDirs: live ? [MemoryPaths.live.spendDir] : [])
    }

    /// As above, plus the runs in `extraDirs`: folders with a `spend.json` of their own (the memory folder).
    static func thisMonth(root: URL, now: Date, calendar: Calendar, extraDirs: [URL]) -> Double {
        let fm = FileManager.default
        var dirs = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).map { root.appendingPathComponent($0) }
        dirs.append(contentsOf: extraDirs)
        var total = 0.0
        for d in dirs {
            for r in runs(sessionDir: d) where calendar.isDate(r.startedAt, equalTo: now, toGranularity: .month) {
                total += r.costUSD
            }
        }
        return total
    }
}
