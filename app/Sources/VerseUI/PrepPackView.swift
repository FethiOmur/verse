import SwiftUI

// What Verse prepared for a session, to read before the call: what to check, the likely questions with their whole answers, the rest of his
// note, and the facts with their sources. Read-only: the files are the prep's (`review.md`, `bank.jsonl`, `pack.md`, `facts.jsonl`).

/// The prepared part of a session folder.
struct PrepPack: Equatable, Sendable {
    /// Where a line comes from: `prep:L12`, `vault:folder/note.md`, `git:…`, with the words it rests on.
    struct Source: Equatable, Sendable {
        var ref: String
        var quote: String
    }

    /// One thing to look at before the call: a figure two sources disagree on (with what each says), or a line of the review.
    struct Check: Equatable, Sendable {
        struct Side: Equatable, Sendable {
            var value: String
            var source: Source
        }

        var text: String
        var sides: [Side] = []
        /// The line of his note it is about.
        var line: Int?
    }

    struct Question: Equatable, Sendable {
        var text: String
        /// What he would say first.
        var firstLine: String
        /// A figure in the answer is one that the sources disagree on.
        var conflict = false
        /// What comes after the first line, and the follow-up questions with their answers.
        var points: [String] = []
        var followUps: [String] = []
        /// The topic of the note it stands under.
        var topic = ""
    }

    /// A part of the note that is neither a question nor a fact.
    struct Part: Equatable, Sendable, Identifiable {
        enum Kind: String, CaseIterable, Sendable {
            case meeting = "## MEETING", mine = "## MY QUESTIONS", update = "## MY UPDATE", positions = "## POSITIONS", never = "## DO NOT SAY",
                 terms = "## GLOSSARY", voice = "## HOW I SPEAK"

            var title: LocalizedStringKey {
                switch self {
                case .meeting: return "The meeting"
                case .mine: return "Your questions"
                case .update: return "Your update"
                case .positions: return "Your positions"
                case .never: return "Do not say"
                case .terms: return "Terms"
                case .voice: return "How you speak"
                }
            }
        }
        var kind: Kind
        var lines: [String]
        var id: String { kind.rawValue }
    }

    struct Fact: Equatable, Sendable {
        var text: String
        var sources: [Source] = []
        /// It comes from his profile's general prep, not from this session's note.
        var general = false
        /// The values of a fact that the sources disagree on.
        var conflict: [String] = []
    }

    var checks: [Check] = []
    var questions: [Question] = []
    var facts: [Fact] = []
    var parts: [Part] = []

    var isEmpty: Bool { checks.isEmpty && questions.isEmpty && facts.isEmpty && parts.isEmpty }

    static func load(_ dir: URL) -> PrepPack {
        func text(_ name: String) -> String {
            (try? Data(contentsOf: dir.appendingPathComponent(name))).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
        let pack = text("pack.md")
        return PrepPack(checks: checks(review: text("review.md")), questions: questions(bank: text("bank.jsonl"), pack: pack),
                        facts: facts(jsonl: text("facts.jsonl")), parts: parts(pack: pack))
    }

    // MARK: reading

    private static func objects(_ jsonl: String) -> [[String: Any]] {
        jsonl.components(separatedBy: "\n").compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
    }

    /// `pack`: the bank keeps three points of an answer, the pack of a note all of it, under the topics of the note.
    static func questions(bank: String, pack: String = "") -> [Question] {
        let whole = answers(pack: pack)
        return objects(bank).compactMap { o in
            guard let q = o["question"] as? String else { return nil }
            var out = Question(text: q, firstLine: o["opener"] as? String ?? "", conflict: o["conflict"] as? Bool ?? false,
                               points: o["points"] as? [String] ?? [])
            if let id = o["id"] as? String, let more = whole[id] {
                out.topic = more.topic
                // An entry of a pack that was cut to a size has less than the bank.
                if more.points.count > out.points.count { out.points = more.points }
                out.followUps = more.followUps
            }
            return out
        }
    }

    /// The answers of a pack by their ids. A follow-up is an indented line.
    private static func answers(pack: String) -> [String: Question] {
        var out: [String: Question] = [:]
        var topic = "", id = "", inBank = false
        for raw in pack.split(whereSeparator: \.isNewline).map(String.init) {
            if raw.hasPrefix("## ") {
                (inBank, topic, id) = (raw.hasPrefix("## ANSWER BANK"), "", "")
            } else if raw.hasPrefix("### ") {
                (topic, id) = (inBank ? String(raw.dropFirst(4)) : "", "")
            } else if let m = raw.prefixMatch(of: #/\[(b\d+)\] /#) {
                id = String(m.1)
                out[id] = Question(text: "", firstLine: "", topic: topic)
            } else if !id.isEmpty, raw.hasPrefix("- ") {
                out[id]?.points.append(String(raw.dropFirst(2)))
            } else if !id.isEmpty, raw.hasPrefix("  ") {
                out[id]?.followUps.append(raw.trimmingCharacters(in: .whitespaces))
            } else if !raw.hasPrefix("A: ") {
                id = ""
            }
        }
        return out
    }

    /// The other parts of the note as `pack.md` has them, each line without its codes.
    static func parts(pack: String) -> [Part] {
        var found: [Part.Kind: [String]] = [:]
        var kind: Part.Kind?
        for raw in pack.split(whereSeparator: \.isNewline).map(String.init) {
            if raw.hasPrefix("## ") {
                kind = Part.Kind.allCases.first { raw.hasPrefix($0.rawValue) }
            } else if let kind {
                var line = raw.trimmingCharacters(in: .whitespaces)
                for mark in ["### ", "- "] where line.hasPrefix(mark) { line = String(line.dropFirst(mark.count)) }
                line = line.replacing(#/^\[[a-z]\d+\] /#, with: "").replacing(#/ \| [a-z]+:\S+$/#, with: "").replacing(#/^[QA]: /#, with: "")
                if !line.isEmpty { found[kind, default: []].append(line) }
            }
        }
        return Part.Kind.allCases.compactMap { k in found[k].map { Part(kind: k, lines: $0) } }
    }

    static func facts(jsonl: String) -> [Fact] {
        objects(jsonl).compactMap { o in
            guard let t = o["text"] as? String else { return nil }
            let sources = (o["sources"] as? [[String: Any]] ?? []).map { Source(ref: $0["ref"] as? String ?? "", quote: $0["quote"] as? String ?? "") }
            var values: [String] = []
            for v in (o["conflict"] as? [[String: Any]] ?? []).compactMap({ $0["value"] as? String }) where !values.contains(v) { values.append(v) }
            return Fact(text: t, sources: sources, general: o["origin"] is String, conflict: values)
        }
    }

    /// The parts of `review.md` that ask for something from him: figures that differ between sources, what went wrong, what did not fit, and
    /// lines that are hard to say. What prep says about its own size limits is left out: he cannot act on it, and what fell out is listed.
    static func checks(review: String) -> [Check] {
        var out: [Check] = []
        var section = ""
        for raw in review.components(separatedBy: "\n") {
            if raw.hasPrefix("## ") { section = String(raw.dropFirst(3)); continue }
            if section.hasSuffix("Conflicts to resolve") {
                if let m = raw.wholeMatch(of: /### c\d+ \([^)]*\) (.+)/) {
                    out.append(Check(text: String(m.1)))
                } else if !out.isEmpty, let m = raw.wholeMatch(of: /- `(.+?)` <- `(.+?)` "(.*)"/) {
                    out[out.count - 1].sides.append(.init(value: String(m.1), source: Source(ref: String(m.2), quote: String(m.3))))
                }
            } else if ["Warnings", "Not in the live pack, or shortened there", "Can he say it?"].contains(section), raw.hasPrefix("- ") {
                let text = String(raw.dropFirst(2))
                if section == "Warnings", text.hasPrefix("pack cap:") || text.hasPrefix("the pack ") { continue }
                if let m = text.wholeMatch(of: /L(\d+): (.+)/) {
                    out.append(Check(text: String(m.2), line: Int(m.1)))
                } else {
                    out.append(Check(text: text))
                }
            }
        }
        return out
    }
}

extension PrepPack.Source {
    /// "Note, line 12", "Vault: Harbor plan": the source in his words.
    var label: String {
        if let m = ref.wholeMatch(of: /prep:L(\d+)(?:-L?\d+)?/) { return L10n.tr("Note, line \(String(m.1))") }
        let parts = ref.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return ref }
        switch parts[0] {
        case "prep": return L10n.tr("Your note")
        case "me": return L10n.tr("Your profile")
        case "vault":
            let file = (parts[1].components(separatedBy: "#")[0] as NSString).lastPathComponent
            return L10n.tr("Vault: \((file as NSString).deletingPathExtension)")
        default: return parts[1]
        }
    }
}

// MARK: - Views

/// The prepared session on its reading plates.
struct PrepPackView: View {
    var pack: PrepPack
    @Environment(\.homeInk) private var ink

    var body: some View {
        if !pack.checks.isEmpty {
            EntityPlate(title: "Check these first", caption: "\(pack.checks.count)") {
                HomeCappedList(pack.checks, cap: 5) { check($0) }.frame(maxWidth: HomeReading.width, alignment: .leading)
            }
            .accessibilityIdentifier("verse.home.sessions.prepChecks")
        }
        if !pack.questions.isEmpty {
            EntityPlate(title: "Likely questions", caption: "\(pack.questions.count)") {
                HomeCappedList(Array(pack.questions.enumerated()), cap: 8) { i, q in
                    VStack(alignment: .leading, spacing: VT.Space.s) {
                        if !q.topic.isEmpty, i == 0 || pack.questions[i - 1].topic != q.topic {
                            Text(verbatim: q.topic).font(VT.Font.sectionLabel).foregroundStyle(ink.secondary).padding(.top, i == 0 ? 0 : VT.Space.s)
                                .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                        }
                        PrepQuestionRow(question: q)
                    }
                }
                .frame(maxWidth: HomeReading.width, alignment: .leading)
            }
            .accessibilityIdentifier("verse.home.sessions.prepQuestions")
        }
        if !pack.parts.isEmpty {
            EntityPlate(title: "From your note", caption: nil) {
                VStack(alignment: .leading, spacing: VT.Space.l) {
                    ForEach(pack.parts) { part in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(part.kind.title, bundle: .module).font(VT.Font.sectionLabel).foregroundStyle(ink.secondary).accessibilityAddTraits(.isHeader)
                            HomeCappedList(part.lines, cap: 5, spacing: 6) { PrepBullet(text: $0) }
                        }
                    }
                }
                .frame(maxWidth: HomeReading.width, alignment: .leading)
            }
            .accessibilityIdentifier("verse.home.sessions.prepNote")
        }
        if !pack.facts.isEmpty {
            EntityPlate(title: "Facts", caption: "\(pack.facts.count)") {
                HomeCappedList(pack.facts, cap: 8, spacing: VT.Space.m) { fact($0) }.frame(maxWidth: HomeReading.width, alignment: .leading)
            }
            .accessibilityIdentifier("verse.home.sessions.prepFacts")
        }
    }

    private func warningSign(_ help: String) -> some View { PrepWarning(help: help) }

    private func check(_ c: PrepPack.Check) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: VT.Space.s) {
            warningSign(c.sides.isEmpty ? L10n.tr("Check this") : L10n.tr("Your sources disagree"))
            VStack(alignment: .leading, spacing: VT.Space.xs) {
                Text(verbatim: c.text.prefix(1).uppercased() + c.text.dropFirst()).font(c.sides.isEmpty ? VT.Font.body : VT.Font.bodyEmph).foregroundStyle(ink.primary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(Array(c.sides.enumerated()), id: \.offset) { _, side in
                    HStack(alignment: .firstTextBaseline, spacing: VT.Space.s) {
                        Text(verbatim: side.value).font(VT.Font.body).foregroundStyle(ink.primary)
                        Text(verbatim: side.source.label).font(VT.Font.callout).foregroundStyle(ink.tertiary)
                    }
                    .help(Text(verbatim: side.source.quote))
                }
                if let line = c.line {
                    Text("Note, line \(String(line))", bundle: .module).font(VT.Font.callout).foregroundStyle(ink.tertiary)
                }
            }
        }
    }

    private func fact(_ f: PrepPack.Fact) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: VT.Space.l) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: f.text).font(VT.Font.body).foregroundStyle(ink.primary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                if !f.conflict.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        warningSign(L10n.tr("Your sources disagree"))
                        Text(verbatim: f.conflict.joined(separator: " / ")).font(VT.Font.callout).foregroundStyle(ink.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: Self.sourceLabel(f)).font(VT.Font.callout).foregroundStyle(ink.tertiary)
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: 150, alignment: .trailing).fixedSize(horizontal: true, vertical: false)
                .help(Text(verbatim: f.sources.map(\.quote).filter { !$0.isEmpty }.joined(separator: "\n")))
        }
    }

    /// The first source, and how many more there are.
    static func sourceLabel(_ f: PrepPack.Fact) -> String {
        if f.general { return L10n.tr("General prep") }
        var labels: [String] = []
        for l in f.sources.map(\.label) where !labels.contains(l) { labels.append(l) }
        guard let first = labels.first else { return "" }
        return labels.count > 1 ? "\(first) +\(labels.count - 1)" : first
    }
}

private struct PrepWarning: View {
    var help: String
    @Environment(\.homeInk) private var ink

    var body: some View {
        Image(systemName: "exclamationmark.triangle.fill").font(VT.Font.icon).foregroundStyle(ink.warning)
            .help(Text(verbatim: help)).accessibilityLabel(Text(verbatim: help))
    }
}

private struct PrepBullet: View {
    var text: String
    @Environment(\.homeInk) private var ink

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: VT.Space.s) {
            Text(verbatim: "•").font(VT.Font.body).foregroundStyle(ink.tertiary).accessibilityHidden(true)
            Text(verbatim: text).font(VT.Font.body).foregroundStyle(ink.primary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A likely question with the line he says first. A click opens the rest of the answer: the points and the follow-up questions.
private struct PrepQuestionRow: View {
    var question: PrepPack.Question
    @State private var open = false
    @Environment(\.homeInk) private var ink

    private var hasMore: Bool { !question.points.isEmpty || !question.followUps.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: VT.Space.s) {
            if hasMore {
                Button { open.toggle() } label: { head }.buttonStyle(.plain)
                    .accessibilityValue(open ? Text("Expanded", bundle: .module) : Text("Collapsed", bundle: .module))
            } else {
                head
            }
            if open {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array((question.points + question.followUps).enumerated()), id: \.offset) { PrepBullet(text: $1) }
                }
                .padding(.leading, VT.Space.l)
            }
        }
    }

    private var head: some View {
        HStack(alignment: .firstTextBaseline, spacing: VT.Space.xs) {
            Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(ink.tertiary)
                .rotationEffect(.degrees(open ? 90 : 0)).opacity(hasMore ? 1 : 0).frame(width: VT.Space.m).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if question.conflict { PrepWarning(help: L10n.tr("A figure in this answer differs between your sources")) }
                    Text(verbatim: question.text).font(VT.Font.bodyEmph).foregroundStyle(ink.primary).fixedSize(horizontal: false, vertical: true)
                }
                if !question.firstLine.isEmpty {
                    Text(verbatim: question.firstLine).font(VT.Font.body).foregroundStyle(ink.secondary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// "Last time (Mon 22 Dec)": what the previous call of this meeting left open, above everything else on a prepared session.
struct LastTimeView: View {
    var last: LastTime
    var onOpen: (() -> Void)?
    @Environment(\.homeInk) private var ink

    var body: some View {
        EntityPlate(title: "Last time (\(HomeFormat.day(last.date)))", caption: nil) {
            VStack(alignment: .leading, spacing: VT.Space.l) {
                if last.mine.isEmpty {
                    group("Follow up", last.otherActions)
                } else {
                    group("For you", last.mine, strong: true)
                }
                group("Still open", last.open)
                group("Decisions", last.decisions)
                if !last.mine.isEmpty { group("Other follow-ups", last.otherActions) }
                HStack(alignment: .firstTextBaseline, spacing: VT.Space.m) {
                    Text("From Verse’s summary; may have changed since.", bundle: .module).font(VT.Font.callout).foregroundStyle(ink.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if let onOpen { HomeButton("Open that call", role: .quiet, action: onOpen) }
                }
            }
            .frame(maxWidth: HomeReading.width, alignment: .leading)
        }
        .accessibilityIdentifier("verse.home.sessions.lastTime")
    }

    @ViewBuilder private func group(_ title: LocalizedStringKey, _ items: [String], strong: Bool = false) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(title, bundle: .module).font(VT.Font.sectionLabel).foregroundStyle(ink.secondary).accessibilityAddTraits(.isHeader)
                HomeCappedList(items, cap: 3, spacing: 6) { item in
                    HStack(alignment: .firstTextBaseline, spacing: VT.Space.s) {
                        Text(verbatim: "•").font(VT.Font.body).foregroundStyle(ink.tertiary).accessibilityHidden(true)
                        Text(verbatim: item).font(strong ? VT.Font.bodyEmph : VT.Font.body).foregroundStyle(ink.primary).lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}
