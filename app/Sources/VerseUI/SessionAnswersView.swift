import SwiftUI

// The Sessions detail's Answers tab: what the others asked in a call and the answer Verse showed for each, to read once it is over. Built
// from the transcript's rows and the cards found for them (`TranscriptDocument`); nothing here is written.

// MARK: - Model

/// The utterances of the others in one call that were questions, or that got an answer. An utterance often comes in several turns, each
/// naming the one before it: it is one entry here, with every card any of its turns got.
struct SessionAnswers: Equatable, Sendable {
    struct Entry: Identifiable, Equatable, Sendable {
        /// The id of its first row in the transcript.
        var id: String
        var stamp: String
        /// Heard over the one microphone: it cannot be said who it was.
        var isRoom: Bool
        /// Its words, all turns together.
        var heard: String
        var isQuestion: Bool
        /// In the order they came. The last one is his answer; the ones before it were replaced.
        var cards: [TranscriptCard] = []
        /// Verse looked and had nothing to say from.
        var noFact: TranscriptNoFact?

        var answer: TranscriptCard? { cards.last }
        var earlier: [TranscriptCard] { cards.dropLast() }
        /// What was asked in a few words where Verse wrote that down, otherwise what was said.
        var title: String { header ?? heard }
        var header: String? { answer == nil ? noFact?.ask : answer?.ask }
    }

    var questions: [Entry] = []
    /// Remarks that were no questions and got an answer all the same.
    var remarks: [Entry] = []
    /// Which cards were shown is known. An older session has no record of them, and then a question without one says nothing.
    var isRecorded = true

    var isEmpty: Bool { questions.isEmpty && remarks.isEmpty }

    static func load(sessionDir: URL, ownerName: String) -> SessionAnswers {
        SessionAnswers(TranscriptDocument.load(sessionDir: sessionDir, ownerName: ownerName))
    }

    init(_ document: TranscriptDocument) {
        struct Turn: Hashable { var run: Int; var id: String }
        var entries: [Entry] = []
        var entryOf: [Turn: Int] = [:]
        var newest: Int?
        for row in document.rows {
            if row.speaker == .me {
                // A card he asked for with a key names no turn of its own and hangs on the row before it, which can be his. It answers what
                // he heard last. A card that names this very row was for words that turned out to be his.
                if let i = newest { entries[i].cards += row.cards.filter { $0.turn != row.turnID } }
                continue
            }
            let i: Int
            if let before = row.continues, let known = entryOf[Turn(run: row.run, id: before)] {
                i = known
                entries[i].heard += " " + row.text
            } else {
                i = entries.count
                entries.append(Entry(id: row.id, stamp: row.stamp, isRoom: false, heard: row.text, isQuestion: false))
            }
            entryOf[Turn(run: row.run, id: row.turnID)] = i
            newest = i
            if row.speaker == .room { entries[i].isRoom = true }
            if row.isQuestion { entries[i].isQuestion = true }
            entries[i].cards += row.cards
            entries[i].noFact = row.noFact ?? entries[i].noFact
        }
        for i in entries.indices { entries[i].cards.sort { $0.t < $1.t } }
        questions = entries.filter(\.isQuestion)
        remarks = entries.filter { !$0.isQuestion && $0.answer != nil }
        isRecorded = document.knowsCards
    }
}

// MARK: - View

struct SessionAnswersView: View {
    var answers: SessionAnswers
    @State private var showsRemarks = false
    @Environment(\.homeInk) private var ink
    @Environment(\.sessionsDetailRender) private var render

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if answers.isEmpty {
                    HomeGroup(plate: true) {
                        HomeEmptyState(symbol: "text.bubble", title: "No questions", text: "Nobody asked you anything in this call.")
                    }
                }
                if !answers.questions.isEmpty { questions }
                if !answers.remarks.isEmpty { remarks }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: VT.Radius.group, style: .continuous))
        .frame(maxHeight: .infinity, alignment: .top)
        .accessibilityIdentifier("verse.home.sessions.answers")
    }

    private var questions: some View {
        EntityPlate(title: "Questions you got", caption: "\(answers.questions.count)") {
            VStack(alignment: .leading, spacing: VT.Space.l) {
                if !answers.isRecorded {
                    Text("Verse has no record of the answers it showed in this call.", bundle: .module)
                        .font(VT.Font.callout).foregroundStyle(ink.secondary).fixedSize(horizontal: false, vertical: true)
                }
                rows(answers.questions)
            }
            .frame(maxWidth: HomeReading.width, alignment: .leading)
        }
    }

    private var remarks: some View {
        let open = showsRemarks || render?.open == true
        return HomeGroup(plate: true) {
            VStack(alignment: .leading, spacing: VT.Space.l) {
                Button { showsRemarks.toggle() } label: {
                    HStack(alignment: .firstTextBaseline, spacing: VT.Space.xs) {
                        AnswerChevron(open: open)
                        Text("Also answered: \(answers.remarks.count) remarks", bundle: .module).font(VT.Font.sectionLabel).foregroundStyle(ink.secondary)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isHeader)
                .accessibilityValue(open ? Text("Expanded", bundle: .module) : Text("Collapsed", bundle: .module))
                .accessibilityIdentifier("verse.home.sessions.answers.remarks")
                if open { rows(answers.remarks) }
            }
            .frame(maxWidth: HomeReading.width, alignment: .leading)
            .padding(.horizontal, 20).padding(.vertical, 14).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func rows(_ entries: [SessionAnswers.Entry]) -> some View {
        ForEach(entries) { AnswerRow(entry: $0, isRecorded: answers.isRecorded) }
    }
}

private struct AnswerChevron: View {
    var open: Bool
    @Environment(\.homeInk) private var ink

    var body: some View {
        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(ink.tertiary)
            .rotationEffect(.degrees(open ? 90 : 0)).frame(width: VT.Space.m).accessibilityHidden(true)
    }
}

/// What was asked and the first line of the answer. A click opens the rest: the points, the words as they were said, and the answers that
/// this one replaced.
private struct AnswerRow: View {
    var entry: SessionAnswers.Entry
    var isRecorded: Bool
    @State private var opened = false
    @Environment(\.homeInk) private var ink
    @Environment(\.sessionsDetailRender) private var render

    /// Longer than the lines a closed row gives to what was said.
    private var isLong: Bool { entry.title.count > 200 }
    private var hasMore: Bool { entry.header != nil || !entry.earlier.isEmpty || !(entry.answer?.rest.isEmpty ?? true) || isLong }
    private var open: Bool { hasMore && (opened || render?.open == true) }

    var body: some View {
        VStack(alignment: .leading, spacing: VT.Space.s) {
            if hasMore {
                Button { opened.toggle() } label: { head }.buttonStyle(.plain)
                    .accessibilityValue(open ? Text("Expanded", bundle: .module) : Text("Collapsed", bundle: .module))
            } else {
                head
            }
            if open { more.padding(.leading, VT.Space.l) }
        }
    }

    private var head: some View {
        HStack(alignment: .firstTextBaseline, spacing: VT.Space.xs) {
            AnswerChevron(open: open).opacity(hasMore ? 1 : 0)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: entry.title).font(VT.Font.bodyEmph).foregroundStyle(ink.primary).lineSpacing(2)
                    .lineLimit(open || !isLong ? nil : 4).fixedSize(horizontal: false, vertical: true)
                if let answer = entry.answer {
                    line(answer.firstLine, ink.secondary)
                    if let add = answer.add { line(L10n.tr("You add:") + " " + add, ink.primary) }
                } else if entry.noFact != nil {
                    line(L10n.tr("Verse had no fact for this"), ink.tertiary)
                } else if isRecorded {
                    line(L10n.tr("No answer shown"), ink.tertiary)
                }
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: VT.Space.m)
            HStack(spacing: 6) {
                if entry.isRoom { Text("Room", bundle: .module).font(VT.Font.caption) }
                Text(verbatim: entry.stamp).font(VT.Font.caption).monospacedDigit()
            }
            .foregroundStyle(ink.tertiary).lineLimit(1).fixedSize()
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func line(_ text: String, _ color: Color) -> some View {
        Text(verbatim: text).font(VT.Font.body).foregroundStyle(color).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
    }

    private var more: some View {
        VStack(alignment: .leading, spacing: VT.Space.m) {
            if let rest = entry.answer?.rest, !rest.isEmpty { points(rest) }
            if entry.header != nil { part("What was said") { said(entry.heard) } }
            ForEach(Array(entry.earlier.enumerated()), id: \.offset) { _, card in
                part("Earlier answer") {
                    said(card.firstLine)
                    if let add = card.add { said(L10n.tr("You add:") + " " + add) }
                    points(card.rest)
                }
            }
        }
        .textSelection(.enabled)
        .padding(.bottom, VT.Space.xs)
    }

    private func points(_ texts: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(texts.enumerated()), id: \.offset) { PrepBullet(text: $1) }
        }
    }

    private func said(_ text: String) -> some View { line(text, ink.secondary) }

    private func part(_ title: LocalizedStringKey, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title, bundle: .module).font(VT.Font.caption).foregroundStyle(ink.tertiary)
            content()
        }
    }
}
