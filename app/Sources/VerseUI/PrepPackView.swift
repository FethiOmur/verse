import SwiftUI

// What Verse prepared for a session, to read before the call: what to check, the likely questions with their first lines, and the facts
// with their sources. Read-only: the files are the prep's (`review.md`, `bank.jsonl`, `facts.jsonl`).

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

    var isEmpty: Bool { checks.isEmpty && questions.isEmpty && facts.isEmpty }

    static func load(_ dir: URL) -> PrepPack {
        func text(_ name: String) -> String {
            (try? Data(contentsOf: dir.appendingPathComponent(name))).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
        return PrepPack(checks: checks(review: text("review.md")), questions: questions(bank: text("bank.jsonl")), facts: facts(jsonl: text("facts.jsonl")))
    }

    // MARK: reading

    private static func objects(_ jsonl: String) -> [[String: Any]] {
        jsonl.components(separatedBy: "\n").compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
    }

    static func questions(bank: String) -> [Question] {
        objects(bank).compactMap { o in
            guard let q = o["question"] as? String else { return nil }
            return Question(text: q, firstLine: o["opener"] as? String ?? "", conflict: o["conflict"] as? Bool ?? false)
        }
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
                HomeCappedList(pack.questions, cap: 8) { question($0) }.frame(maxWidth: HomeReading.width, alignment: .leading)
            }
            .accessibilityIdentifier("verse.home.sessions.prepQuestions")
        }
        if !pack.facts.isEmpty {
            EntityPlate(title: "Facts", caption: "\(pack.facts.count)") {
                HomeCappedList(pack.facts, cap: 8, spacing: VT.Space.m) { fact($0) }.frame(maxWidth: HomeReading.width, alignment: .leading)
            }
            .accessibilityIdentifier("verse.home.sessions.prepFacts")
        }
    }

    private func warningSign(_ help: String) -> some View {
        Image(systemName: "exclamationmark.triangle.fill").font(VT.Font.icon).foregroundStyle(ink.warning)
            .help(Text(verbatim: help)).accessibilityLabel(Text(verbatim: help))
    }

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

    private func question(_ q: PrepPack.Question) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if q.conflict { warningSign(L10n.tr("A figure in this answer differs between your sources")) }
                Text(verbatim: q.text).font(VT.Font.bodyEmph).foregroundStyle(ink.primary).fixedSize(horizontal: false, vertical: true)
            }
            if !q.firstLine.isEmpty {
                Text(verbatim: q.firstLine).font(VT.Font.body).foregroundStyle(ink.secondary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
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
