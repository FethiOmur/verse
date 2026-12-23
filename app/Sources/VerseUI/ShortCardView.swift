import SwiftUI

/// The card of the short-answer route, to be read at a glance while he talks: what they want from him, the line to say, at most three
/// points, and the one detail only he can add. A line comes whole and is put under the ones that are there, so nothing he reads moves.
struct ShortCardView: View {
    var card: OverlayCard
    var scale: CGFloat
    /// The width of the island: on a narrow one the SAY line is set smaller, or it would take five rows.
    var width: CGFloat = 600
    /// Room for the body under the band. nil: as tall as the content (previews).
    var maxHeight: CGFloat?
    var spokenWords = 0
    var struck: IndexSet?
    var marker: String? = nil
    /// The card is a page of his own update.
    var isUpdate = false
    var nudge: OverlayNudge? = nil
    var onDismissNudge: () -> Void = {}

    static let narrowWidth: CGFloat = 500
    static let narrowSay: CGFloat = 0.8

    var body: some View {
        if let maxHeight {
            ViewThatFits(in: .vertical) {
                content
                ScrollView(.vertical, showsIndicators: false) { content }.scrollBounceBehavior(.basedOnSize)
            }
            .proposingHeight(maxHeight)
        } else {
            content
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let marker {
                EarlierAnswerMark(text: marker, symbol: isUpdate ? "person.wave.2" : "clock.arrow.circlepath").padding(.bottom, 6)
            }
            if !card.question.isEmpty {
                CardLead(text: card.question, scale: scale).accessibilityIdentifier("verse.ask")
            }
            if let say = card.say {
                SayLine(text: Self.bindingDashes(say), scale: width < Self.narrowWidth ? scale * Self.narrowSay : scale, spokenWords: spokenWords, struck: struck)
                    .padding(.top, card.question.isEmpty ? 0 : 8)
            } else if card.short?.phase == .waiting {
                PulseLine().padding(.top, 12)
            }
            if !rows.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(rows) { ShortCardRow(row: $0, scale: scale, onDismissNudge: onDismissNudge) }
                }
                .padding(.top, 14)
            }
        }
        .islandBody(.card)
        .transaction { $0.animation = nil }
    }

    /// The lines under the SAY line, in order.
    var rows: [ShortCardRow.Row] {
        var out: [ShortCardRow.Row] = []
        if let nudge { out.append(.init(id: -1, kind: .nudge, text: nudge.pointText)) }
        guard card.say != nil else { return out }
        out += card.bullets.enumerated().map { .init(id: $0, kind: card.struck.contains($0) ? .said : .point, text: Self.bindingDashes($1)) }
        if let add = card.short?.add { out.append(.init(id: card.bullets.count, kind: .add, text: add)) }
        return out
    }

    /// A dash belongs to the words before it: no row begins with one. The word count stays the same.
    static func bindingDashes(_ text: String) -> String {
        text.replacingOccurrences(of: " – ", with: "\u{00A0}– ").replacingOccurrences(of: " — ", with: "\u{00A0}— ")
    }
}

/// One line under the SAY line. A said point fades like the said words of the SAY line.
struct ShortCardRow: View {
    struct Row: Identifiable, Equatable {
        enum Kind { case point, said, add, nudge }
        var id: Int
        var kind: Kind
        var text: String
    }

    var row: Row
    var scale: CGFloat
    var onDismissNudge: () -> Void = {}
    @Environment(\.islandContrast) private var contrast

    var body: some View {
        let line = HStack(alignment: .firstTextBaseline, spacing: 10) {
            Circle().fill(dot).frame(width: isCue ? 6 : 4.5, height: isCue ? 6 : 4.5).frame(width: 6)
                .alignmentGuide(.firstTextBaseline) { d in d[VerticalAlignment.center] + 5.5 * scale }
            words.font(VT.Font.shortPoint(scale)).foregroundStyle(ink).lineSpacing(3 * scale).fixedSize(horizontal: false, vertical: true)
        }
        if row.kind == .nudge {
            line.contentShape(Rectangle())
                .onTapGesture(perform: onDismissNudge)
                .accessibilityElement(children: .combine)
                .accessibilityHint(Text("Dismisses the cue", bundle: .module))
                .accessibilityAction { onDismissNudge() }
                .accessibilityIdentifier("verse.nudgePoint")
        } else {
            line.accessibilityElement(children: .combine)
                .accessibilityLabel(row.kind == .said ? Text("\(row.text), said", bundle: .module) : words)
        }
    }

    private var words: Text {
        row.kind == .add ? Text(verbatim: L10n.tr("You add:") + " ").fontWeight(.medium) + Text(verbatim: row.text) : Text(verbatim: row.text)
    }

    private var isCue: Bool { row.kind == .add || row.kind == .nudge }

    private var dot: Color {
        switch row.kind {
        case .add, .nudge: return VT.amber
        case .said: return .white.opacity(0.25)
        case .point: return .white.opacity(0.55)
        }
    }

    private var ink: Color {
        switch row.kind {
        case .nudge: return VT.amber
        case .said: return contrast ? VT.Island.saySpokenContrast : VT.Island.saySpoken
        default: return contrast ? .white : VT.Island.shortPoint
        }
    }
}

/// The answer is on its way: a hairline under the header with a light that runs along it. It takes its room at once and shows after a
/// moment, so an answer that comes quickly never flashes it.
struct PulseLine: View {
    static let delay = 0.3
    static let period = 1.2
    @State private var on = false
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.islandA11yOverride) private var a11yOverride

    var body: some View {
        let still = a11yOverride?.reduceMotion ?? systemReduceMotion
        Capsule().fill(Color.white.opacity(still ? 0.3 : 0.14))
            .overlay {
                if !still {
                    GeometryReader { g in
                        let light = g.size.width * 0.4
                        LinearGradient(colors: [.clear, .white.opacity(0.75), .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: light)
                            .offset(x: on ? g.size.width : -light)
                            .animation(.linear(duration: Self.period).repeatForever(autoreverses: false), value: on)
                    }
                }
            }
            .clipShape(Capsule())
            .frame(height: 2)
            .opacity(on ? 1 : 0)
            .animation(.easeOut(duration: 0.12).delay(Self.delay), value: on)
            .onAppear { on = true }
            .accessibilityLabel(Text("Answering…", bundle: .module))
    }
}
