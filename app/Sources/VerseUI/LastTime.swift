import Foundation
import VerseTurns

/// What the last session of a recurring meeting left open, read from its summary. It is for him to read before the next one: nothing of
/// it goes to the live model, because an old item may be done by now and only he can tell.
struct LastTime: Equatable, Sendable {
    /// The session it comes from, and when that call was.
    var session: String
    var date: Date
    /// The follow-ups that carry his name, without it.
    var mine: [String] = []
    /// The rest: somebody else's, or nobody's.
    var otherActions: [String] = []
    var open: [String] = []
    var decisions: [String] = []

    var isEmpty: Bool { mine.isEmpty && otherActions.isEmpty && open.isEmpty && decisions.isEmpty }

    /// The last session before `session`: the one he picked ("Continues from"), else the newest earlier one of the same series whose
    /// summary says something. nil when there is none, or when he picked "Nothing".
    static func find(for session: String, root: URL, owner: String) -> LastTime? {
        if let chosen = CallFile.continuesFrom(in: SessionCatalog.url(session, root: root)) {
            if chosen.isEmpty { return nil }
            // A picked session that is in the Trash now leaves the choice to the name again.
            if let last = read(chosen, created: nil, root: root, owner: owner) { return last }
        }
        guard let series = SessionSeries.name(of: session) else { return nil }
        for (name, created) in earlier(than: session, root: root) where SessionSeries.name(of: name) == series {
            if let last = read(name, created: created, root: root, owner: owner) { return last }
        }
        return nil
    }

    /// What "Continues from" offers: the last calls before `session`, and the picked one, which is always among them.
    static func choices(for session: String, picked: String?, root: URL) -> [String] {
        let names = earlier(than: session, root: root).prefix(12).map(\.name)
        guard let picked, !picked.isEmpty, !names.contains(picked) else { return names }
        return names + [picked]
    }

    /// The sessions with a summary that were made before `session`, newest first.
    static func earlier(than session: String, root: URL) -> [(name: String, created: Date)] {
        let names = SessionCatalog.list(root: root).filter { $0 == session || hasSummary($0, root: root) }
        let created = SessionAutoSelect.createdAt(sessions: names, root: root)
        guard let own = created[session] else { return [] }
        return created.filter { $0.key != session && $0.value < own }.map { (name: $0.key, created: $0.value) }
            .sorted { ($0.created, $0.name) > ($1.created, $1.name) }
    }

    /// `action` when it has his name in front, else nil. The summary writes there who does it: "Dana — send the notes" is "Send the notes" for
    /// her; "Dana, Omar — …" keeps both names.
    static func mine(_ action: String, owner: String) -> String? {
        guard let dash = [" — ", " – ", " - ", ": "].compactMap({ action.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }) else { return nil }
        func words(_ s: some StringProtocol) -> Set<String> {
            Set(TextFold.fold(String(s)).split { !$0.isLetter }.map(String.init).filter { $0.count > 1 })
        }
        let names = words(action[..<dash.lowerBound]), his = words(owner)
        guard !names.isDisjoint(with: his) else { return nil }
        let rest = action[dash.upperBound...]
        return names.isSubset(of: his) && !rest.isEmpty ? rest.prefix(1).uppercased() + rest.dropFirst() : action
    }

    private static func hasSummary(_ name: String, root: URL) -> Bool {
        FileManager.default.fileExists(atPath: summary(name, root: root).path)
    }

    private static func summary(_ name: String, root: URL) -> URL {
        SessionCatalog.url(name, root: root).appendingPathComponent("summary.md")
    }

    private static func read(_ name: String, created: Date?, root: URL, owner: String) -> LastTime? {
        guard let text = try? String(contentsOf: summary(name, root: root), encoding: .utf8) else { return nil }
        let sections = HomeSessionDetail.parseSummary(text)
        func items(_ title: String) -> [String] { HomeSessionDetail.items(title, in: sections) }
        let actions = items("Actions"), dir = SessionCatalog.url(name, root: root)
        let when = callStart(dir) ?? created ?? SessionAutoSelect.createdAt(sessions: [name], root: root)[name] ?? .distantPast
        let last = LastTime(session: name, date: when, mine: actions.compactMap { mine($0, owner: owner) },
                            otherActions: actions.filter { mine($0, owner: owner) == nil }, open: items("Open questions"), decisions: items("Decisions"))
        return last.isEmpty ? nil : last
    }

    /// When the call began, from its first transcript line. A session is often prepared the evening before.
    private static func callStart(_ dir: URL) -> Date? {
        guard let file = try? FileHandle(forReadingFrom: dir.appendingPathComponent("transcript.jsonl")) else { return nil }
        defer { try? file.close() }
        guard let head = try? file.read(upToCount: 16_384), let line = head.split(separator: UInt8(ascii: "\n")).first,
              let turn = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
              let start = (turn["run_start"] ?? turn["t_wall"]) as? NSNumber, start.doubleValue > 0 else { return nil }
        return Date(timeIntervalSince1970: start.doubleValue)
    }
}
