import Combine
import Foundation
import VerseMeet

// Read-only models for the home window's Sessions list and Prepare's "Up next". They read what the app already writes
// (session folders, the calendar); nothing here changes how sessions are made.

// MARK: - Sessions

public struct HomeSession: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable {
        case meeting = "Meeting", practice = "Practice", prepared = "Prepared", call = "Call"

        /// The name in the interface language (the raw value is the English identifier).
        public var label: String {
            switch self {
            case .meeting: L10n.tr("Meeting")
            case .practice: L10n.tr("Practice")
            case .prepared: L10n.tr("Prepared")
            case .call: L10n.tr("Call")
            }
        }
    }

    public var id: String { name }
    public var name: String
    public var dir: URL
    public var kind: Kind
    public var title: String
    public var date: Date
    public var summaryURL: URL?
    public var reportURL: URL?
    public var transcriptURL: URL?
    public var spend: Double
    /// An adhoc session (started with ⌥⌘V and no prepared session): no pack, the Unprepared tag.
    public var unprepared = false
    /// "Phone", "Room" or "Meeting" for an adhoc session; nil for the others.
    public var routeLabel: String?
    /// What the folder suggester reads (F3): company names, the source session of a practice run, FACTS names.
    var folderSignals = FolderSignals()

    /// The second line of a Sessions row after the day: the route of an adhoc session, else the kind.
    public var kindText: String { routeLabel ?? kind.label }

    /// `sim-20261015-0930-brightwave` -> "Practice · Brightwave"; `conv-20261015-1857-northwind-labs` -> "Northwind Labs".
    static func title(forFolder name: String) -> String {
        // A folder named like a title already reads as one.
        if name.contains(" "), !name.hasPrefix("sim-") { return name }
        // `adhoc-20261016-1432-room` -> "Call at 14:32".
        if SessionCatalog.isAdhoc(name) {
            let parts = name.split(separator: "-").map(String.init)
            if parts.count >= 3, parts[2].count == 4, parts[2].allSatisfy(\.isNumber) {
                return L10n.tr("Call at \(String(parts[2].prefix(2))):\(String(parts[2].suffix(2)))")
            }
            return L10n.tr("Call")
        }
        var s = name
        var practice = false
        if s.hasPrefix("sim-") { practice = true; s.removeFirst(4) }
        if s.hasPrefix("conv-") { s.removeFirst(5) }
        // A leading yyyyMMdd-HHmm- stamp.
        let parts = s.split(separator: "-", omittingEmptySubsequences: true).map(String.init)
        var rest = parts[...]
        if rest.count >= 2, rest[rest.startIndex].count == 8, rest[rest.startIndex].allSatisfy(\.isNumber),
           rest[rest.startIndex + 1].count == 4, rest[rest.startIndex + 1].allSatisfy(\.isNumber) {
            rest = rest.dropFirst(2)
        }
        let words = rest.joined(separator: " ").split(separator: " ").map { String($0.prefix(1)).uppercased() + $0.dropFirst() }.joined(separator: " ")
        let base = words.isEmpty ? name : words
        return practice ? L10n.tr("Practice · \(base)") : base
    }

    static func load(name: String, root: URL) -> HomeSession {
        let fm = FileManager.default
        let dir = root.appendingPathComponent(name, isDirectory: true)
        func file(_ f: String) -> URL? {
            let u = dir.appendingPathComponent(f)
            return fm.fileExists(atPath: u.path) ? u : nil
        }
        func mtime(_ u: URL) -> Date? { (try? fm.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date }
        let summary = file("summary.md"), report = file("report.html"), transcript = file("transcript.jsonl")
        let adhoc = SessionCatalog.isAdhoc(name) ? AdhocMeta.read(sessionDir: dir) : nil
        let kind: Kind = name.hasPrefix("sim-") ? .practice : (SessionCatalog.isAdhoc(name) ? .call : (summary != nil ? .meeting : .prepared))
        let date = (report ?? summary).flatMap(mtime) ?? file("meta.json").flatMap(mtime) ?? mtime(dir) ?? .distantPast
        let spend = SpendLedger.runs(sessionDir: dir).reduce(0) { $0 + $1.costUSD }
        var session = HomeSession(name: name, dir: dir, kind: kind, title: title(forFolder: name), date: date, summaryURL: summary,
                                  reportURL: report, transcriptURL: transcript, spend: spend)
        session.folderSignals = FolderSuggester.signals(folderName: name, title: session.title, dir: dir)
        if kind == .call {
            session.unprepared = true
            // The route is in meta.json; a folder without one still carries it in its name (`adhoc-<stamp>-<route>`).
            let fromName = name.split(separator: "-").dropFirst(3).first.map(String.init)
            session.routeLabel = Self.routeLabel(adhoc?.route ?? fromName)
        }
        return session
    }

    /// `room` -> "Room".
    static func routeLabel(_ route: String?) -> String? {
        switch route {
        case "phone": return L10n.tr("Phone")
        case "room": return L10n.tr("Room")
        case "meeting": return L10n.tr("Meeting")
        default: return nil
        }
    }
}

/// How the list column groups its rows: by folder, or one flat list newest first.
enum SessionsListMode: String, Equatable {
    case folders, recent
}

/// One group of the list column: a folder, or the sessions that are in none.
struct HomeSessionSection: Identifiable, Equatable {
    /// The folder id, or `HomeSessionSection.noFolderID`.
    var id: String
    /// nil for "No folder".
    var folder: SessionFolder?
    /// Newest first.
    var sessions: [HomeSession]

    static let noFolderID = "_none"
}

@MainActor
public final class HomeSessionsModel: ObservableObject {
    @Published public private(set) var sessions: [HomeSession] = []
    @Published private(set) var storedMode: SessionsListMode?
    @Published private(set) var collapsed: Set<String> = []
    public let root: URL
    /// Which folder each session is in (`folders.json`); sessions themselves never move.
    let folders: SessionFolderStore
    private let defaults: UserDefaults
    private var storeChange: AnyCancellable?
    /// Move to Trash and its undo (`SessionTrash.swift`). The operations are injected so tests never touch the real Trash.
    let trashOps: SessionTrashOps
    /// event id -> session, so a trashed session's mapping can go and come back.
    let eventMap: EventSessionMap
    /// What the window knows that the model does not: what is running, the Start choice, the selection.
    var hooks = SessionTrashHooks()
    /// Rows picked with ⌘-click, in addition to the shown one. Empty means "just the shown session".
    @Published var marked: Set<String> = []
    /// The "Moved to Trash · Undo" bar (or a short error); gone after `toastDuration`.
    @Published var toast: SessionToast?
    var toastDuration: Duration = .seconds(5)
    var toastTask: Task<Void, Never>?
    /// The batch the toast's Undo restores, and the window's undo manager that holds the same action.
    var toastBatch: TrashBatch?
    weak var toastUndoManager: UndoManager?

    static let modeKey = "sessionsListMode"
    static let collapsedKey = "sessionsCollapsedFolders"

    /// `defaults` holds the list mode and the collapsed sections; nil is the app's own suite.
    /// `eventMap`: nil is the app's own map for the app's sessions folder and a file inside `root` for any other folder, so a
    /// scratch folder never reads or writes the real event map.
    public convenience init(root: URL = SessionCatalog.root, defaults: UserDefaults? = nil) {
        self.init(root: root, defaults: defaults, trashOps: .live, eventMap: nil)
    }

    init(root: URL, defaults: UserDefaults?, trashOps: SessionTrashOps, eventMap: EventSessionMap?) {
        self.root = root
        self.trashOps = trashOps
        self.eventMap = eventMap ?? (root.standardizedFileURL == SessionCatalog.root.standardizedFileURL
            ? EventSessionMap() : EventSessionMap(url: root.appendingPathComponent("event-sessions.json")))
        self.defaults = defaults ?? (Bundle.main.bundleIdentifier == AppSettings.suiteName ? UserDefaults.standard
            : UserDefaults(suiteName: AppSettings.suiteName) ?? .standard)
        folders = SessionFolderStore(root: root)
        storedMode = self.defaults.string(forKey: Self.modeKey).flatMap(SessionsListMode.init(rawValue:))
        collapsed = Set(self.defaults.stringArray(forKey: Self.collapsedKey) ?? [])
        // The views watch the model; a folder change must repaint them.
        storeChange = folders.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        reload()
    }

    /// Newest first.
    public func reload() {
        // The standing general prep is shown on the Me page, not as a session row.
        sessions = SessionCatalog.list(root: root).filter { !GeneralPrep.isGeneral($0) }.map { HomeSession.load(name: $0, root: root) }.sorted { $0.date > $1.date }
        let names = Set(sessions.map(\.name))
        if !marked.isSubset(of: names) { marked.formIntersection(names) }
        autoAssignDerived()
    }

    public func session(named name: String?) -> HomeSession? {
        guard let name else { return nil }
        return sessions.first { $0.name == name }
    }

    // MARK: grouping

    /// Folders when at least one folder exists and he did not pick Recent; Recent otherwise. The picker shows only once a
    /// folder exists.
    var mode: SessionsListMode {
        folders.folders.isEmpty ? .recent : (storedMode ?? .folders)
    }

    func setMode(_ m: SessionsListMode) {
        storedMode = m
        defaults.set(m.rawValue, forKey: Self.modeKey)
    }

    func folder(of session: HomeSession) -> SessionFolder? { folders.folder(of: session.name) }

    /// One section per folder (ordered by its newest session; empty folders after them, alphabetically), then "No folder"
    /// when it has sessions. Rows are newest first.
    var sections: [HomeSessionSection] {
        var byFolder: [String: [HomeSession]] = [:]
        var loose: [HomeSession] = []
        for s in sessions {
            if let f = folders.folder(of: s.name) { byFolder[f.id, default: []].append(s) } else { loose.append(s) }
        }
        let filled = folders.folders.filter { !(byFolder[$0.id] ?? []).isEmpty }
            .sorted { (byFolder[$0.id]?.first?.date ?? .distantPast) > (byFolder[$1.id]?.first?.date ?? .distantPast) }
        let empty = folders.folders.filter { (byFolder[$0.id] ?? []).isEmpty }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        var out = (filled + empty).map { HomeSessionSection(id: $0.id, folder: $0, sessions: byFolder[$0.id] ?? []) }
        if !loose.isEmpty { out.append(HomeSessionSection(id: HomeSessionSection.noFolderID, folder: nil, sessions: loose)) }
        return out
    }

    func isCollapsed(_ id: String) -> Bool { collapsed.contains(id) }

    func toggleCollapsed(_ id: String) {
        if collapsed.contains(id) { collapsed.remove(id) } else { collapsed.insert(id) }
        persistCollapsed()
    }

    private func persistCollapsed() { defaults.set(collapsed.sorted(), forKey: Self.collapsedKey) }

    // MARK: folder changes (each returns the reason it was refused, or nil)

    /// Creates a folder; when `session` is given it goes in. Switches the list to Folders so the new folder shows.
    @discardableResult
    func createFolder(named name: String, filing session: String? = nil) -> FolderError? {
        do {
            let f = try folders.create(name: name)
            if let session { try folders.move(session, to: f.id) }
            setMode(.folders)
            return nil
        } catch { return error as? FolderError ?? .writeFailed }
    }

    func renameFolder(_ id: String, to name: String) -> FolderError? {
        do { try folders.rename(id, to: name); return nil } catch { return error as? FolderError ?? .writeFailed }
    }

    /// Removes the folder only. Every session stays, under No folder.
    func deleteFolder(_ id: String) {
        guard attempt({ try folders.delete(id) }) else { return }
        if collapsed.remove(id) != nil { persistCollapsed() }
    }

    func move(_ session: String, to folder: String?) {
        guard self.session(named: session) != nil else { return }
        attempt { try folders.move(session, to: folder) }
    }

    /// Runs a folder write; a failure shows in the sessions page's notice instead of being dropped. False when it failed.
    @discardableResult
    private func attempt(_ write: () throws -> Void) -> Bool {
        do {
            try write()
            return true
        } catch {
            folders.report(error as? FolderError ?? .writeFailed)
            return false
        }
    }

    func sessionCount(in folder: String) -> Int { sessions.filter { folders.folder(of: $0.name)?.id == folder }.count }

    // MARK: suggestions

    /// The chip for a session that is in no folder (2.3).
    func suggestion(for session: HomeSession) -> FolderSuggestion? {
        guard folders.folder(of: session.name) == nil else { return nil }
        return FolderSuggester.suggestion(for: session.folderSignals, folders: folders.folders,
                                          dismissed: folders.file.dismissed[session.name] ?? [])
    }

    /// A click on the chip: files the session, creating the folder first when the suggestion is new.
    func accept(_ suggestion: FolderSuggestion, for session: String) {
        switch suggestion {
        case .existing(let f): move(session, to: f.id)
        case .new(let name): createFolder(named: name, filing: session)
        }
    }

    func dismiss(_ suggestion: FolderSuggestion, for session: String) {
        attempt { try folders.dismissSuggestion(suggestion.name, for: session) }
    }

    /// A practice run built from a session goes into that session's folder the first time it is listed without one.
    private func autoAssignDerived() {
        var pairs: [String: String] = [:]
        for s in sessions where s.kind == .practice && folders.folder(of: s.name) == nil {
            guard let id = FolderSuggester.autoAssignment(for: s.folderSignals, assigned: { folders.folder(of: $0)?.id }),
                  let folder = folders.folders.first(where: { $0.id == id }), !folders.isDismissed(folder.name, for: s.name) else { continue }
            pairs[s.name] = id
        }
        if !pairs.isEmpty { try? folders.autoAssign(pairs) }
    }
}

/// What the Sessions detail shows, parsed from the session folder.
struct HomeSessionDetail: Equatable, Sendable {
    struct Section: Equatable, Identifiable, Sendable {
        var title: String
        var items: [String]
        var isParagraph: Bool
        /// What an earlier run of the session left: its own sections. Empty for every other section, which has items instead.
        var parts: [Section] = []
        var id: String { title }

        /// When the earlier run was: "2026-12-23 14:30" of its title.
        var earlierRunDate: Date? {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy-MM-dd HH:mm"
            return parts.isEmpty ? nil : f.date(from: String(title.dropFirst(HomeSessionDetail.earlierRun.count).prefix(16)))
        }
    }

    var sections: [Section] = []
    /// The questions the others asked in the transcript (`kind: question`, not his own), once each.
    var questions: [String] = []

    /// `summary.md` has `## Heading` sections of paragraphs and `- ` bullets, after a `_generated …_` line and a
    /// `> DRAFT` note that are not content. The runs before the newest one follow as `## Earlier run, <date time>`, their own headings one
    /// level down (`brain/verse_brain/runtime/summary.py`).
    static func parseSummary(_ text: String) -> [Section] {
        cut(text.split(separator: "\n", omittingEmptySubsequences: true).map { $0.trimmingCharacters(in: .whitespaces) }, at: "## ").compactMap { title, lines in
            guard let title else { return nil }
            guard title.hasPrefix(earlierRun) else { return section(title, lines) }
            let parts = cut(lines, at: "### ").compactMap { section($0.title ?? "Summary", $0.lines) }
            return parts.isEmpty ? nil : Section(title: title, items: [], isParagraph: false, parts: parts)
        }
    }

    /// The items of the section `title` in every run of the session, the newest run first, each once.
    static func items(_ title: String, in sections: [Section]) -> [String] {
        var seen = Set<String>()
        return (sections + sections.flatMap(\.parts)).filter { $0.title == title }.flatMap(\.items).filter { seen.insert($0).inserted }
    }

    fileprivate static let earlierRun = "Earlier run, "

    /// The lines under each heading that begins with `mark`; the first entry has what comes before them, without a title.
    private static func cut(_ lines: [String], at mark: String) -> [(title: String?, lines: [String])] {
        var out: [(title: String?, lines: [String])] = [(nil, [])]
        for line in lines {
            if line.hasPrefix(mark) { out.append((String(line.dropFirst(mark.count)), [])) } else { out[out.count - 1].lines.append(line) }
        }
        return out
    }

    private static func section(_ title: String, _ lines: [String]) -> Section? {
        var out = Section(title: title, items: [], isParagraph: false)
        for line in lines where !line.hasPrefix(">") && !line.hasPrefix("_generated") {
            if line.hasPrefix("- ") {
                let item = String(line.dropFirst(2))
                if item != "(none)", !out.items.contains(item) { out.items.append(item) }
            } else {
                out.isParagraph = true
                out.items.append(line)
            }
        }
        return out.items.isEmpty ? nil : out
    }

    static func questions(transcript url: URL) -> [String] {
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else { return [] }
        // Turn ids start again with every run. Lines without `run_start` (older files) have no run marker: there a repeated id is the
        // same turn only when its text goes on from the earlier one.
        var byTurn: [(run: Double?, id: String, text: String)] = []
        for line in text.split(separator: "\n") {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  obj["kind"] as? String == "question", obj["speaker"] as? String != "me",
                  let t = obj["text"] as? String, let id = obj["turn_id"] as? String else { continue }
            let clean = t.trimmingCharacters(in: .whitespacesAndNewlines)
            let run = (obj["run_start"] as? NSNumber).map { ($0.doubleValue * 1000).rounded() }
            if let i = byTurn.lastIndex(where: { $0.run == run && $0.id == id }), run != nil || clean.hasPrefix(byTurn[i].text) {
                byTurn[i].text = clean
            } else {
                byTurn.append((run, id, clean))
            }
        }
        var seen = Set<String>()
        return byTurn.map(\.text).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    static func load(_ s: HomeSession) -> HomeSessionDetail {
        var d = HomeSessionDetail()
        if let u = s.summaryURL, let t = try? String(contentsOf: u, encoding: .utf8) { d.sections = parseSummary(t) }
        if let u = s.transcriptURL { d.questions = questions(transcript: u) }
        return d
    }
}

/// Follow-up items he ticked, per session. Small, local, in the app's defaults suite.
@MainActor
struct HomeChecklistStore {
    var defaults = Bundle.main.bundleIdentifier == AppSettings.suiteName ? UserDefaults.standard
        : UserDefaults(suiteName: AppSettings.suiteName) ?? .standard

    func done(session: String) -> Set<String> {
        Set(defaults.stringArray(forKey: "followUpDone.\(session)") ?? [])
    }

    func set(_ item: String, done on: Bool, session: String) {
        var s = done(session: session)
        if on { s.insert(item) } else { s.remove(item) }
        defaults.set(Array(s).sorted(), forKey: "followUpDone.\(session)")
    }
}

// MARK: - Up next

public struct HomeUpNextItem: Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var meta: String
    /// The prepared session's folder name; nil when the event has none.
    public var session: String?
    public var event: MeetingEvent?

    public init(id: String, title: String, meta: String, session: String?, event: MeetingEvent? = nil) {
        self.id = id
        self.title = title
        self.meta = meta
        self.session = session
        self.event = event
    }
}

/// Calendar meetings in the next 36 hours, with whether each has a prepared session (the same match the "meeting
/// detected" prompt uses), and Prepare from an invite (the same call the prompt's Start makes).
@MainActor
public final class HomeUpNextModel: ObservableObject {
    @Published public private(set) var items: [HomeUpNextItem] = []
    @Published public private(set) var preparing: Set<String> = []
    @Published public private(set) var message: String?
    private var fixed = false

    private let settings: AppSettings
    private let meeting: MeetingSettings
    private let sessions: () -> [String]
    private let calendar: CalendarSource
    private let eventMap: EventSessionMap
    private let prepare: @Sendable (MeetingEvent, String) async throws -> URL
    private let onPrepared: @MainActor (String) -> Void
    private let afterPrepare: @MainActor (MeetingEvent, String) -> Void
    private let sidecars: () -> [String: EventSidecar]
    private let onPrepStart: @MainActor (MeetingEvent) -> Void
    static let window: TimeInterval = 36 * 3600

    public init(settings: AppSettings, meeting: MeetingSettings, sessions: @escaping () -> [String],
                calendar: CalendarSource = CalendarSource(), eventMap: EventSessionMap = EventSessionMap(),
                prepare: (@Sendable (MeetingEvent, String) async throws -> URL)? = nil,
                onPrepared: @escaping @MainActor (String) -> Void = { _ in },
                afterPrepare: @escaping @MainActor (MeetingEvent, String) -> Void = { _, _ in },
                sidecars: @escaping () -> [String: EventSidecar] = { [:] },
                onPrepStart: @escaping @MainActor (MeetingEvent) -> Void = { _ in }) {
        self.settings = settings
        self.meeting = meeting
        self.sessions = sessions
        self.calendar = calendar
        self.eventMap = eventMap
        self.onPrepared = onPrepared
        self.afterPrepare = afterPrepare
        self.sidecars = sidecars
        self.onPrepStart = onPrepStart
        let brainDir = VerseController.brainDir()
        self.prepare = prepare ?? EventPrep.prepare(brainDir: brainDir)
    }

    /// Fixed items for renders and tests.
    public func setItems(_ items: [HomeUpNextItem]) { self.items = items; fixed = true }

    public var calendarOn: Bool { meeting.useCalendar || fixed }

    public func refresh() async {
        guard !fixed else { return }
        guard meeting.useCalendar, calendar.authorization() == .fullAccess else {
            items = []
            return
        }
        let events = (try? await calendar.upcoming(within: Self.window, realMeetingsOnly: true)) ?? []
        let remembered = eventMap.load()
        let names = sessions()
        let carried = sidecars()
        items = events.prefix(6).map { e in
            var prepared: String?
            if case .prepared(let n) = MeetingSessionResolver.plan(for: e, sessions: names, remembered: remembered, selected: nil,
                                                                   sidecars: carried) { prepared = n }
            return HomeUpNextItem(id: e.id, title: e.title, meta: Self.meta(e), session: prepared, event: e)
        }
    }

    public func prepare(_ item: HomeUpNextItem) {
        guard let event = item.event, !preparing.contains(item.id) else { return }
        preparing.insert(item.id)
        message = nil
        Task { @MainActor in
            defer { preparing.remove(item.id) }
            do {
                _ = try await prepareSession(for: event)
                await refresh()
            } catch {
                message = L10n.tr("Could not prepare \"\(item.title)\": \(String(describing: error))")
            }
        }
    }

    /// Prepares `event` from its invite (the call the Prepare button makes), remembers which session belongs to the event, writes
    /// the folder's `event.json` (G14) and tells `onPrepared`. Returns the new session folder. The Practice page's "Upcoming"
    /// meetings use it too, so there is one event-prep path; the background prep is told, so it leaves the meeting alone.
    public func prepareSession(for event: MeetingEvent) async throws -> URL {
        let lang = settings.language
        let prepare = self.prepare
        onPrepStart(event)
        let dir = try await prepare(event, lang)
        eventMap.recordPrep(event, sessionDir: dir)
        onPrepared(dir.lastPathComponent)
        afterPrepare(event, dir.lastPathComponent)
        return dir
    }

    /// Calendar events that end after now and start within `within`, soonest first, for pickers. Empty when "Use my calendar"
    /// is off, full calendar access is not granted (this never asks) or the read fails. A fixed model (renders, tests that
    /// call `setItems`) returns the events of its items.
    public func upcomingEvents(within: TimeInterval, now: Date = Date()) async -> [MeetingEvent] {
        if fixed { return items.compactMap(\.event) }
        guard meeting.useCalendar, calendar.authorization() == .fullAccess else { return [] }
        return (try? await calendar.upcoming(within: within, now: now, realMeetingsOnly: true)) ?? []
    }

    /// Link key (occurrence key, or a bare event id from before) -> session folder name, for the sessions the app prepared from an event.
    public var rememberedSessions: [String: String] { eventMap.load() }

    /// "Today 14:30 · Zoom · in 4 minutes".
    static func meta(_ e: MeetingEvent, now: Date = Date()) -> String {
        let cal = Calendar.current
        let day: String
        if cal.isDateInToday(e.start) { day = L10n.tr("Today") } else if cal.isDateInTomorrow(e.start) { day = L10n.tr("Tomorrow") } else {
            day = e.start.formatted(HomeFormat.dayMonth)
        }
        var parts = ["\(day) \(e.start.formatted(HomeFormat.time))"]
        if e.provider != .other { parts.append(e.provider.displayName) }
        let minutes = Int(e.start.timeIntervalSince(now) / 60)
        if minutes > 0 && minutes < 90 { parts.append(L10n.tr("in \(minutes) minutes")) }
        return parts.joined(separator: " · ")
    }
}
