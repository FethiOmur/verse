import Foundation
import VerseTurns

/// The sessions of a recurring meeting, by name. The note import has the same rule (`series_name` in brain/verse_brain/prep/note.py), with
/// the same table of names in its test: two rules would give one meeting two histories.
public enum SessionSeries {
    /// The folder name without its date and without endings such as `-v2`, `-2`, `-clean` and `-cards`. nil when the name says nothing (a
    /// quick call, a time stamp).
    public static func name(of session: String) -> String? {
        var s = session.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard s.firstMatch(of: /^(?:adhoc|conv|sim)-|^\d{8}-\d{6}-[0-9a-f]{8}(?:-\d+)?$/) == nil else { return nil }
        s.replace(/(?:^|-)(?:\d{4}-\d{2}(?:-\d{2})?|\d{8}|\d{1,2}(?:jan|feb|mar|apr|may|jun|jul|aug|sept?|oct|nov|dec))(?=-|$)/, with: "")
        while let end = s.firstMatch(of: /-(?:v\d+|\d{1,2}|clean|cards)$/) { s.removeSubrange(end.range) }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return s.isEmpty ? nil : s
    }

    /// The call type of the newest other session of the same series that has one.
    public static func callType(for session: String, root: URL) -> CallType? {
        guard let series = name(of: session) else { return nil }
        var typed: [String: CallType] = [:]
        for other in SessionCatalog.list(root: root) where other != session && name(of: other) == series {
            typed[other] = CallFile.type(in: SessionCatalog.url(other, root: root))
        }
        let created = SessionAutoSelect.createdAt(sessions: Array(typed.keys), root: root)
        return typed.max { (created[$0.key] ?? .distantPast, $0.key) < (created[$1.key] ?? .distantPast, $1.key) }?.value
    }
}
