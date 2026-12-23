import Foundation
import VerseTurns

/// One page of the owner's own prepared update: the line he says first, then every point of it.
public struct UpdatePage: Equatable, Sendable {
    public enum Part: Equatable, Sendable {
        case sinceLast, today, need
        /// A part of the note with another name (empty: the lines before the first part).
        case other(String)
    }

    public var part: Part
    public var say: String
    public var points: [String]

    public init(part: Part, say: String, points: [String] = []) {
        self.part = part
        self.say = say
        self.points = points
    }

    var title: String {
        switch part {
        case .sinceLast: return L10n.tr("Since last time")
        case .today: return L10n.tr("Today")
        case .need: return L10n.tr("What I need")
        case .other(let name): return name.isEmpty ? L10n.tr("My update") : name
        }
    }

    /// The page as the island draws it: a card like any other, which belongs to no turn of the call.
    func card(number: Int) -> OverlayCard {
        var c = OverlayCard(turnID: "", question: title)
        c.cardID = "update-\(number)"
        c.say = say
        c.bullets = points
        return c
    }
}

/// "My update" (⌥⌘↑): what he prepared to say in a daily, one page per part. Read once when a session starts; no model and no brain.
///
/// It comes from the `My update` section of the note, as the import wrote it into `pack.md`: there the sources and everything he has not
/// confirmed are already gone, and it is the text the answers are written from. A session without that section takes the bank entries whose
/// question asks for one of the three parts and nothing else. When two entries ask for the same part, neither is taken.
enum MyUpdate {
    static func load(sessionDir: URL) -> [UpdatePage] {
        func text(_ name: String) -> String { (try? String(contentsOf: sessionDir.appendingPathComponent(name), encoding: .utf8)) ?? "" }
        let own = pages(pack: text("pack.md"))
        return own.isEmpty ? pages(bank: text("bank.jsonl")) : own
    }

    static func pages(pack: String) -> [UpdatePage] {
        var inside = false
        var part = UpdatePage.Part.other("")
        var found: [(part: UpdatePage.Part, lines: [String])] = []
        for raw in pack.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("## ") {
                inside = line.hasPrefix("## MY UPDATE")
            } else if inside, line.hasPrefix("### ") {
                part = named(String(line.dropFirst(4)).trimmingCharacters(in: .whitespaces))
            } else if inside, line.hasPrefix("- ") {
                let item = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                if item.isEmpty { continue }
                if let i = found.firstIndex(where: { $0.part == part }) { found[i].lines.append(item) } else { found.append((part, [item])) }
            }
        }
        let known: [UpdatePage.Part] = [.other(""), .sinceLast, .today, .need]
        let ordered = known.compactMap { p in found.first { $0.part == p } } + found.filter { !known.contains($0.part) }
        return ordered.map { UpdatePage(part: $0.part, say: $0.lines[0], points: Array($0.lines.dropFirst())) }
    }

    private static func named(_ heading: String) -> UpdatePage.Part {
        switch heading.lowercased() {
        case "since last time": return .sinceLast
        case "today": return .today
        case "what i need": return .need
        default: return .other(heading)
        }
    }

    // MARK: the bank

    static func pages(bank: String) -> [UpdatePage] {
        let entries: [(question: String, page: BankOpener)] = bank.split(whereSeparator: \.isNewline).compactMap { line in
            guard let o = JSONValue.decodeObject(String(line)), let q = o[string: "question"],
                  let opener = o[string: "opener"]?.trimmingCharacters(in: .whitespacesAndNewlines), !opener.isEmpty else { return nil }
            return (plain(q), BankOpener(opener: opener, points: o["points"]?.array?.compactMap(\.string) ?? []))
        }
        return questions.compactMap { part, forms in
            for form in forms {
                let hits = entries.filter { $0.question.range(of: "^(?:\(form))$", options: .regularExpression) != nil }
                if hits.count == 1 { return UpdatePage(part: part, say: hits[0].page.opener, points: hits[0].page.points) }
                if hits.count > 1 { return nil }
            }
            return nil
        }
    }

    /// The questions that ask for a part, whole, the surest form first ("What do you need from us for the release?" is another question).
    private static let questions: [(UpdatePage.Part, [String])] = {
        let since = "since (?:the |our )?(?:last|previous|yesterday|monday|tuesday|wednesday|thursday|friday|saturday|sunday)(?:'s)?"
            + "(?: (?:daily|stand-?up|meeting|sync|call|time|week))?"
        let done = "what (?:did you (?:do|get done|work on|finish)|have you (?:done|worked on|been working on|finished))"
        return [
            (.sinceLast, ["\(done) \(since)", "\(done) yesterday", "what is your (?:daily |status |short )?update(?: today| for today)?"]),
            (.today, ["what (?:is your plan|are your plans) for today",
                      "what (?:will you do|will you work on|are you doing|are you working on|do you plan to do) today"]),
            (.need, ["what do you need from (?:us|me|the team|anyone)(?: today)?", "what do you need from \\w+(?: today)?",
                     "do you need (?:anything|help)(?: from (?:us|me|the team|anyone))?(?: today)?",
                     "(?:do you have )?any blockers|is anything blocking you"]),
        ]
    }()

    /// Lower case, without the question mark and without a name in front ("Dana, what is your update?").
    private static func plain(_ question: String) -> String {
        question.lowercased().replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "what's", with: "what is")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ?.!"))
            .replacingOccurrences(of: "^\\w+, ", with: "", options: .regularExpression)
    }
}
