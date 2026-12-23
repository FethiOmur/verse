import SwiftUI
import VerseTurns

/// Is help really there? What the start panel says about a call: the notes, the answers, the transcript, always in this order. "Answers on"
/// only means that the last request worked, so the line never says "Ready".
public struct Readiness: Equatable, Sendable {
    public enum Notes: Equatable, Sendable {
        /// The brain has not said yet.
        case unknown
        case loaded(CallNotes)
        /// He wants his profile in the call, and its files are not there.
        case profileMissing
    }

    public enum Answers: Equatable, Sendable {
        case warming, on
        /// The first request failed, or the connection was lost, and no request has worked since.
        case notConfirmed
        case off(Reason)
        public enum Reason: Equatable, Sendable { case connection, credit, key, noKey, other }
    }

    public enum Transcript: Equatable, Sendable {
        case waiting, on, behind, stopped
    }

    public var notes = Notes.unknown
    public var answers = Answers.warming
    public var transcript = Transcript.waiting

    public init(notes: Notes = .unknown, answers: Answers = .warming, transcript: Transcript = .waiting) {
        self.notes = notes
        self.answers = answers
        self.transcript = transcript
    }

    public enum Tone: Equatable, Sendable { case good, waiting, problem }

    public struct Part: Equatable, Sendable {
        public var text: String
        public var tone: Tone
    }

    public var parts: [Part] {
        [notesPart, answersPart, transcriptPart].compactMap { $0 }
    }

    /// The worst of the three.
    public var tone: Tone {
        let tones = parts.map(\.tone)
        if tones.contains(.problem) { return .problem }
        return tones.contains(.waiting) ? .waiting : .good
    }

    /// A long title gives way: the notes have one row.
    static let titleLimit = 36

    private var notesPart: Part? {
        switch notes {
        case .unknown: return nil
        case .profileMissing: return Part(text: L10n.tr("Profile missing"), tone: .problem)
        case .loaded(let n):
            guard let p = n.prepared else { return Part(text: n.work ? L10n.tr("Work notes loaded") : L10n.tr("No notes loaded"), tone: .good) }
            let title = p.title.isEmpty ? L10n.tr("general prep")
                : p.title.count > Self.titleLimit ? p.title.prefix(Self.titleLimit).trimmingCharacters(in: .whitespaces) + "…" : p.title
            let text = p.answers == 0 ? L10n.tr("Notes: \(title)") : L10n.tr("Notes: \(title)") + ", " + L10n.tr("\(p.answers) answers")
            return Part(text: text, tone: .good)
        }
    }

    private var answersPart: Part { Self.part(of: answers) }

    /// The words for the state of the answers: the start panel's line and the window's checks say the same.
    static func part(of answers: Answers) -> Part {
        switch answers {
        case .warming: return Part(text: L10n.tr("Answers warming up"), tone: .waiting)
        case .on: return Part(text: L10n.tr("Answers on"), tone: .good)
        case .notConfirmed: return Part(text: L10n.tr("Answers not confirmed"), tone: .problem)
        case .off(.connection): return Part(text: L10n.tr("Answers off: no connection"), tone: .problem)
        case .off(.credit): return Part(text: L10n.tr("Answers off: no credit"), tone: .problem)
        case .off(.key): return Part(text: L10n.tr("Answers off: key rejected"), tone: .problem)
        case .off(.noKey): return Part(text: L10n.tr("Answers off: no API key"), tone: .problem)
        case .off(.other): return Part(text: L10n.tr("Answers off"), tone: .problem)
        }
    }

    private var transcriptPart: Part {
        switch transcript {
        case .waiting: return Part(text: L10n.tr("Waiting for sound"), tone: .waiting)
        case .on: return Part(text: L10n.tr("Transcript on"), tone: .good)
        case .behind: return Part(text: L10n.tr("Transcript is behind"), tone: .problem)
        case .stopped: return Part(text: L10n.tr("Transcript stopped"), tone: .problem)
        }
    }
}

extension CallType {
    public var label: String {
        switch self {
        case .interview: return L10n.tr("Interview")
        case .work: return L10n.tr("Work")
        case .personal: return L10n.tr("Private")
        }
    }

    var symbol: String {
        switch self {
        case .interview: return "person.2"
        case .work: return "briefcase"
        case .personal: return "lock"
        }
    }

    static var question: String { L10n.tr("Interview or work?") }
}

/// What the island's dot says, in one place: which of several things is worth a dot is decided here only. Every dot of a problem has its
/// words in the wing beside it.
struct IslandSignal {
    static func dot(_ s: OverlayState) -> IslandDot.Kind {
        if s.keyNote?.isWaiting == true { return .waiting }
        switch s.status?.wingTone {
        case .limited?: return .amber
        case .failed?: return .coral
        default: break
        }
        if s.card == nil, s.startWing != nil || s.startup?.tone == .problem { return .amber }
        switch s.activity {
        case .idle: return .idle
        case .offline: return .amber
        case .warming, .thinking: return .waiting
        case .listening: return s.card != nil || s.remoteSpeaking || s.addresseeTag != nil || s.keyNote?.isAboutQuestion == true ? .live : .quiet
        }
    }
}

/// The start panel: the kind of call, whether the notes, the answers and the transcript are there, and what can be changed with a click.
struct StartupPanelView: View {
    var panel: StartupPanel
    var onAction: (StartChipAction) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 4) {
                Text(panel.title).font(VT.Font.title).foregroundStyle(VT.Island.primary).lineLimit(1)
                line.font(VT.Font.meta)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("verse.startup")
            if panel.asksCallType || panel.callType != nil || panel.route != nil {
                StartCardChips(panel: panel, onAction: onAction).padding(.top, 8)
            }
        }
        .islandBody(.panel)
    }

    /// The notes on a row of their own, then the answers and the transcript.
    @ViewBuilder private var line: some View {
        if case .starting(let step) = panel.phase {
            Text(verbatim: step).foregroundStyle(VT.Island.tertiary)
        } else {
            let parts = panel.readiness.parts
            if parts.count > 2 { Self.row(parts.prefix(1)) }
            Self.row(parts.suffix(2))
        }
    }

    private static func row(_ parts: ArraySlice<Readiness.Part>) -> some View {
        parts.reduce(Text(verbatim: "")) { row, part in
            row + Text(verbatim: part == parts.first ? "" : " · ").foregroundStyle(VT.Island.tertiary)
                + Text(verbatim: part.text).foregroundStyle(part.tone == .problem ? VT.amber : VT.Island.secondary)
        }
        .lineLimit(1).truncationMode(.tail)
    }
}

/// The three kinds of call side by side, the running one lit. One click picks any of them: a click that only stepped to the next kind would
/// load what that one reads on the way (the whole career profile between Work and Private). `selected` nil: an open question, in amber.
struct CallTypeChoice: View {
    static let kinds = CallType.allCases
    var selected: CallType?
    var onPick: (CallType) -> Void
    @Environment(\.islandContrast) private var contrast

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Self.kinds, id: \.self) { type in
                let on = type == selected
                Button { onPick(type) } label: {
                    HStack(spacing: 5) {
                        if on { Image(systemName: type.symbol).font(.system(size: 11, weight: .medium)) }
                        Text(verbatim: type.label).fixedSize()
                    }
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(selected == nil ? VT.amber : on ? VT.Island.primary : VT.Island.secondary)
                    .padding(.horizontal, 8).frame(height: 20)
                    .background(on ? VT.Island.fillStrong : .clear, in: RoundedRectangle(cornerRadius: VT.Radius.chip - 2, style: .continuous))
                    .overlay { if contrast, on { RoundedRectangle(cornerRadius: VT.Radius.chip - 2, style: .continuous).strokeBorder(Color.white.opacity(0.5)) } }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Kind of call: \(type.label)", bundle: .module))
                .accessibilityHint(Text("Changes what Verse reads for this call", bundle: .module))
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2)
        .background(selected == nil ? VT.amber.opacity(0.18) : VT.Island.fill, in: RoundedRectangle(cornerRadius: VT.Radius.chip, style: .continuous))
    }
}

/// The kind of call and the route. While nobody has said what kind of call it is, the first is a question, in amber: the call runs without
/// waiting for the answer.
struct StartCardChips: View {
    var panel: StartupPanel
    var onAction: (StartChipAction) -> Void

    var choice: CallTypeChoice? {
        guard panel.asksCallType || panel.callType != nil else { return nil }
        return CallTypeChoice(selected: panel.asksCallType ? nil : panel.callType) { onAction(.callType($0)) }
    }

    var body: some View {
        HStack(spacing: 6) {
            choice
            if let route = panel.route {
                // Language has no chip (owner, 24 Nov 2026): it is always automatic, and a manual override lives only in Settings.
                StartChip(label: StartRoutes.label(route), symbol: StartRoutes.symbol(route), trailingSymbol: "chevron.up.chevron.down") {
                    onAction(.cycleRoute)
                }
                .accessibilityLabel(Text("Route: \(StartRoutes.label(route))", bundle: .module))
                .accessibilityHint(Text("Changes where Verse listens", bundle: .module))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("verse.startcard.chips")
    }
}
