import AppKit
import SwiftUI
import VerseTurns

// The island's building blocks (UI redesign spec sections 2 and 3). Values come from `VT`; the approved mockups in
// design/mockups/Sources/VerseMockups/Island.swift are the reference for layout.

// MARK: - Accessibility environment

/// The accessibility switches the island follows. The system's own settings are the default; the screenshot renderer
/// forces them through `islandA11yOverride` (SwiftUI's own environment values are read-only).
struct IslandA11y: Equatable {
    var reduceTransparency = false
    var increaseContrast = false
    var reduceMotion = false
}

private struct IslandA11yOverrideKey: EnvironmentKey { static let defaultValue: IslandA11y? = nil }
private struct IslandContrastKey: EnvironmentKey { static let defaultValue = false }
private struct IslandHoverKey: EnvironmentKey { static let defaultValue = false }
private struct IslandHoverOverrideKey: EnvironmentKey { static let defaultValue: Bool? = nil }
private struct IslandLevelsKey: EnvironmentKey { static let defaultValue: IslandLevels? = nil }

extension EnvironmentValues {
    var islandA11yOverride: IslandA11y? {
        get { self[IslandA11yOverrideKey.self] }
        set { self[IslandA11yOverrideKey.self] = newValue }
    }
    /// Renderer only: forces the hover state.
    var islandHoverOverride: Bool? {
        get { self[IslandHoverOverrideKey.self] }
        set { self[IslandHoverOverrideKey.self] = newValue }
    }
    /// The pointer is over the island: the control rows (prompter, practice) and the resize grip show.
    var islandHover: Bool {
        get { self[IslandHoverKey.self] }
        set { self[IslandHoverKey.self] = newValue }
    }
    /// The live level bars (the overlay's `OverlayModel.levels`); nil draws the bars from the state handed in.
    var islandLevels: IslandLevels? {
        get { self[IslandLevelsKey.self] }
        set { self[IslandLevelsKey.self] = newValue }
    }
    /// Increase Contrast: points to 100 % white, wings to 85 %, chips get a border.
    var islandContrast: Bool {
        get { self[IslandContrastKey.self] }
        set { self[IslandContrastKey.self] = newValue }
    }
}

/// A control row that shows only while the pointer is over the island: fades in over 120 ms, takes no clicks while
/// hidden, and sits in an overlay at the bottom of the card, so the island looks the same at rest and does not change
/// size when the pointer arrives.
struct HoverControls<Content: View>: View {
    @Environment(\.islandHover) private var hover
    var horizontalInset: CGFloat
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.black.opacity(0.6)))
            .padding(.horizontal, horizontalInset)
            .padding(.bottom, 8)
            .opacity(hover ? 1 : 0)
            .animation(.easeInOut(duration: 0.12), value: hover)
            .allowsHitTesting(hover)
    }
}

// MARK: - What the island shows

/// Which body sits under the band. One at a time, in this priority (the order the overlay always used).
enum IslandKind {
    case capsule
    case statusPanel(OverlayStatus)
    case prompt(MeetingPrompt)
    case sim(SimOverlay)
    case prompter
    /// A live nudge with no card open (with a card open, the nudge is the card's first point, in amber).
    case nudge(OverlayNudge)
    case startup(StartupPanel)
    case topics
    case card(OverlayCard)

    static func resolve(_ s: OverlayState, prompterOpen: Bool) -> IslandKind {
        // In a running call a status never covers an answer card: the wing says it.
        if let st = s.status, s.statusPanelShowing { return .statusPanel(st) }
        // The question asked during a call waits behind whatever helps him talk.
        if let p = s.meetingPrompt, p.kind != .roomRoute || (s.card == nil && s.nudge == nil && !prompterOpen) { return .prompt(p) }
        if let sim = s.sim { return .sim(sim) }
        if prompterOpen { return .prompter }
        if s.card == nil, let n = s.nudge { return .nudge(n) }
        if s.card == nil, let p = s.startup { return .startup(p) }
        if s.card == nil, !s.topics.isEmpty { return .topics }
        if let c = s.card { return .card(c) }
        return .capsule
    }

    /// Capsules are a bare band, 32 pt tall; everything else is a card.
    var isCapsule: Bool { if case .capsule = self { return true }; return false }
}

/// Widths of the island per state (spec 3.2). The width is the whole silhouette, shoulders included.
enum IslandWidth {
    static let status: CGFloat = 480
    static let prompt: CGFloat = 480
    static let startup: CGFloat = 480
    static let topics: CGFloat = 480
    static let nudge: CGFloat = 480
    static let practice: CGFloat = 520
    /// The teleprompter is 40 pt wider than the card.
    static let prompterExtra: CGFloat = 40

    static func width(kind: IslandKind, state: OverlayState, metrics: NotchMetrics, cardWidth: CGFloat, forcePracticeCapsule: Bool = false) -> CGFloat {
        switch kind {
        case .capsule:
            // Listening (354): someone is talking, a tag names who the question is for, or a short status ("No connection") needs
            // its wing. Otherwise the quiet capsule (266). A wing text longer than the listening wing widens it (V10).
            let listening = state.wing != nil || state.timeCue != nil || state.startWing != nil || (state.running && (state.addresseeTag != nil || state.remoteSpeaking))
            guard listening else { return metrics.capsuleWidth(wide: false) }
            return listeningWidth(wingText: capsuleWingText(state, metrics: metrics), metrics: metrics, limit: state.wing?.reach ?? maxListening)
        case .statusPanel: return status
        case .prompt: return prompt
        case .startup: return startup
        case .topics: return topics
        case .nudge: return nudge
        case .sim:
            if forcePracticeCapsule { return metrics.capsuleWidth(wide: true) }
            return state.card != nil ? max(practice, cardWidth) : practice
        case .prompter: return cardWidth + prompterExtra
        case .card: return cardWidth
        }
    }

    /// The widest a listening capsule gets for its wing text (as wide as a status panel).
    static let maxListening: CGFloat = 480
    /// The same for the words of a question he may want to answer: as wide as his card.
    static let maxHint: CGFloat = 600

    /// The listening capsule for this right-wing text: 354 pt on a 186 pt notch, wider when the text (measured in the
    /// wing font) would not fit there at full size, up to `limit` (beyond that the wing's 0.8 scale and "…" take over).
    static func listeningWidth(wingText: String?, metrics: NotchMetrics, limit: CGFloat = maxListening) -> CGFloat {
        let base = metrics.listeningWidth
        guard let text = wingText, !text.isEmpty else { return base }
        let textWidth = ceil(wingTextWidth(text)) + 2
        func needed(inset: CGFloat) -> CGFloat {
            metrics.notchWidth + 2 * (textWidth + VT.Radius.islandShoulder + inset)
        }
        var w = needed(inset: IslandBand.wingInset(width: base))
        if IslandBand.wingInset(width: w) != IslandBand.wingInset(width: base) { w = needed(inset: IslandBand.wingInset(width: w)) }
        return min(max(base, ceil(w)), max(base, limit))
    }

    /// The width a wing text takes in the wing font (11.5 pt medium, `VT.Font.wing`).
    static func wingTextWidth(_ text: String) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .medium)]).width
    }

    /// How far a wing text may shrink before it counts as too long. The wing itself goes down to 0.8, but cuts a text that needs
    /// nearly all of that.
    static let wingShrink: CGFloat = 0.85

    /// The words of a wing on an island this wide: the short ones where the full text would be cut.
    static func fitting(_ wing: IslandWing, width: CGFloat, metrics: NotchMetrics) -> String {
        guard let short = wing.short else { return wing.text }
        let room = (width - metrics.notchWidth) / 2 - VT.Radius.islandShoulder - IslandBand.wingInset(width: width)
        return wingTextWidth(wing.text) * wingShrink <= room ? wing.text : short
    }

    /// The bare capsule's right-wing text, in the order `IslandBand` picks it (nil: nothing there).
    static func capsuleWingText(_ state: OverlayState, metrics: NotchMetrics = .macBookPro) -> String? {
        if let w = state.wing { return fitting(w, width: w.reach, metrics: metrics) }
        switch state.timeCue {
        case .soon?: return L10n.tr("1 min left")
        case .now?: return L10n.tr("wrap up")
        case nil: break
        }
        if let w = state.startWing { return w.text }
        if let tag = state.addresseeTag { return tag }
        if state.unprepared, state.running { return L10n.tr("Unprepared") }
        return nil
    }
}

// MARK: - Dots and bars

/// The live dot, 7 pt: mint while someone speaks, dimmed when it is quiet, breathing while a call is in flight. A ring means "not
/// listening" and nothing else. Amber: something is limited. Coral, and square: something stopped.
struct IslandDot: View {
    enum Kind { case live, quiet, idle, waiting, amber, coral, cue }
    var kind: Kind

    init(_ kind: Kind) { self.kind = kind }

    var body: some View {
        Group {
            switch kind {
            case .live: Circle().fill(VT.mint)
            case .quiet: Circle().fill(VT.mint.opacity(0.45))
            case .waiting: Breathing()
            case .idle: Circle().strokeBorder(Color.white.opacity(0.5), lineWidth: 1.3)
            case .amber: Circle().fill(VT.amber)
            case .coral: RoundedRectangle(cornerRadius: 1.5, style: .continuous).fill(VT.coral)
            case .cue: Circle().fill(Color.white.opacity(0.9))
            }
        }
        .frame(width: 7, height: 7)
    }

    /// A view of its own, so the breathing starts each time the dot turns to waiting, not only when the island appears.
    private struct Breathing: View {
        @State private var breathe = false
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            Circle().fill(VT.mint).opacity(reduceMotion ? 0.6 : breathe ? 1.0 : 0.35)
                .onAppear { breathe = true }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: breathe)
        }
    }
}

/// Who is talking, as three short bars. Heights are the last 300 ms of level, not an animation loop.
struct LevelBars: View {
    var levels: [Double]

    var body: some View {
        let shown = (levels + [0, 0, 0]).prefix(3)
        HStack(alignment: .center, spacing: 2) {
            ForEach(Array(shown.enumerated()), id: \.offset) { _, level in
                Capsule().fill(Color.white.opacity(0.72)).frame(width: 2, height: 3 + 9 * CGFloat(min(max(level, 0), 1)))
            }
        }
        .frame(height: 12)
    }
}

/// The level bars of one side, read from the overlay's `IslandLevels` when there is one (only this view observes their
/// ten updates a second), else from the state's own bars (a capsule drawn without a model).
struct LiveLevelBars: View {
    enum Side { case remote, me }
    var side: Side
    var fallback: [Double]
    @Environment(\.islandLevels) private var levels

    var body: some View {
        if let levels {
            Observed(levels: levels, side: side)
        } else {
            LevelBars(levels: fallback)
        }
    }

    private struct Observed: View {
        @ObservedObject var levels: IslandLevels
        var side: Side
        var body: some View { LevelBars(levels: side == .remote ? levels.remote : levels.me) }
    }
}

/// The two strips beside the camera. Text never enters the camera band.
struct Wings<L: View, R: View>: View {
    var width: CGFloat
    var notchWidth: CGFloat
    var height: CGFloat
    /// Inset from the straight side: 12 on capsules, 22 on cards (so the dot sits on the SAY bar's axis).
    var inset: CGFloat
    @ViewBuilder var left: L
    @ViewBuilder var right: R
    @Environment(\.islandContrast) private var contrast

    var body: some View {
        let wing = (width - notchWidth) / 2
        let pad = VT.Radius.islandShoulder + inset
        HStack(spacing: 0) {
            HStack(spacing: 7) { left }.frame(width: max(wing - pad, 0), alignment: .leading).padding(.leading, pad)
            Spacer(minLength: notchWidth)
            HStack(spacing: 6) { right }.lineLimit(1).minimumScaleFactor(0.8)
                .frame(width: max(wing - pad, 0), alignment: .trailing).padding(.trailing, pad)
        }
        .font(VT.Font.wing)
        .foregroundStyle(contrast ? Color.white.opacity(0.85) : VT.Island.tertiary)
        .frame(width: width, height: height)
    }
}

// MARK: - Card pieces

/// The line to say, in the teleprompter's "current line" type: 30 semibold, -0.4 tracking, scaled with the text size.
/// Words still to say are 100 % white, words already said 35 %. No bar, no colour.
struct SayLine: View {
    var text: String
    var scale: CGFloat
    /// Whole words of `text` already said.
    var spokenWords = 0
    /// The words said, when they are not simply the first `spokenWords` (the reading jumped): wins over `spokenWords`.
    var struck: IndexSet?
    @Environment(\.islandContrast) private var contrast

    var body: some View {
        let unspoken = contrast ? VT.Island.sayUnspokenContrast : VT.Island.sayUnspoken
        let spoken = contrast ? VT.Island.saySpokenContrast : VT.Island.saySpoken
        let runs = SaySplit.segments(text, struck: struck ?? (spokenWords > 0 ? IndexSet(integersIn: 0..<spokenWords) : IndexSet()))
        runs.reduce(Text(verbatim: "")) { $0 + Text(verbatim: $1.text).foregroundStyle($1.spoken ? spoken : unspoken) }
            .font(VT.Font.prompterCurrent(scale))
            .tracking(VT.Font.promptSayTracking)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(text)
            .accessibilityIdentifier("verse.say")
    }
}

/// The line above the SAY: the heard question, or "Following you" (the card continues what the owner is saying; it does not
/// answer the question). 13 medium, one line, tail-truncated.
struct CardLead: View {
    var text: String
    var scale: CGFloat
    var symbol: String? = nil

    var body: some View {
        HStack(spacing: 6) {
            if let symbol { Image(systemName: symbol) }
            Text(text).lineLimit(1).truncationMode(.tail)
        }
        .font(VT.Font.cardLead(scale))
        .foregroundStyle(VT.Island.question)
    }
}

/// Points under the SAY line. Points already said are struck through and dimmed (no animation, like all card text).
struct PointList: View {
    /// The points' line spacing (also the dictation island's live text, which wears the points' type).
    static let lineSpacing: CGFloat = 2
    var points: [String]
    var scale: CGFloat
    /// The deep points are a step quieter than the fast ones.
    var quiet = false
    var struck: Set<Int> = []
    /// Left inset: 0 under the prompter-style SAY (no bar to clear).
    var leading: CGFloat = 0
    /// A live nudge on the card: the first point, dot and text in amber, same layout and type, wrapping like any point. A tap
    /// on it dismisses only the nudge. `struck` keeps counting the points after it.
    var nudge: String? = nil
    var onDismissNudge: () -> Void = {}
    @Environment(\.islandContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let nudge {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Circle().fill(VT.amber).frame(width: 4.5, height: 4.5)
                        .alignmentGuide(.firstTextBaseline) { d in d[VerticalAlignment.center] + 4.5 }
                    Text(verbatim: nudge)
                        .font(VT.Font.point(scale))
                        .foregroundStyle(VT.amber)
                        .lineSpacing(Self.lineSpacing)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .contentShape(Rectangle())
                .onTapGesture(perform: onDismissNudge)
                .accessibilityElement(children: .combine)
                .accessibilityHint(Text("Dismisses the cue", bundle: .module))
                .accessibilityAction { onDismissNudge() }
                .accessibilityIdentifier("verse.nudgePoint")
            }
            ForEach(Array(points.enumerated()), id: \.offset) { i, p in
                let done = struck.contains(i)
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Circle().fill(Color.white.opacity(done ? 0.25 : 0.55)).frame(width: 4.5, height: 4.5)
                        .alignmentGuide(.firstTextBaseline) { d in d[VerticalAlignment.center] + 4.5 }
                    Text(p)
                        .font(VT.Font.point(scale))
                        .strikethrough(done, color: .white.opacity(0.55))
                        .foregroundStyle(color(done: done))
                        .lineSpacing(Self.lineSpacing)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(done ? Text("\(p), said", bundle: .module) : Text(verbatim: p))
                }
            }
        }
        .padding(.leading, leading)
    }

    private func color(done: Bool) -> Color {
        if done { return contrast ? Color.white.opacity(0.7) : VT.Island.quaternary }
        if contrast { return .white }
        return quiet ? Color.white.opacity(0.72) : VT.Island.secondary
    }
}

struct FactChip: View {
    var chip: OverlayChip
    var scale: CGFloat
    @Environment(\.islandContrast) private var contrast

    var body: some View {
        HStack(spacing: 6) {
            Text(chip.text).foregroundStyle(VT.Island.primary.opacity(0.94)).lineLimit(1).truncationMode(.tail)
            Text(chip.source).foregroundStyle(contrast ? Color.white.opacity(0.8) : VT.Island.tertiary).lineLimit(1).fixedSize()
        }
        .font(VT.Font.chip(scale))
        .padding(.horizontal, 9).frame(height: (24 * scale).rounded())
        .background(VT.Island.fill, in: RoundedRectangle(cornerRadius: VT.Radius.chip, style: .continuous))
        .overlay { if contrast { RoundedRectangle(cornerRadius: VT.Radius.chip, style: .continuous).strokeBorder(Color.white.opacity(0.5)) } }
    }
}

struct ChipRow: View {
    var chips: [OverlayChip]
    var scale: CGFloat
    var leading: CGFloat = 0

    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(chips) { FactChip(chip: $0, scale: scale) }
        }
        .padding(.leading, leading)
    }
}

/// A hairline between the fast points and the deep ones.
struct DeepDivider: View {
    var body: some View {
        Rectangle().fill(.white.opacity(0.16)).frame(height: 0.5)
    }
}

/// Proposes at most `maxHeight` to its one child when nobody proposed a height (an unconstrained parent), and takes the
/// child's own size. `ViewThatFits` needs a proposal to pick the variant that fits; a plain frame would make the card
/// as tall as the proposal.
struct ProposeHeight: Layout {
    var maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        return child.sizeThatFits(ProposedViewSize(width: proposal.width, height: min(proposal.height ?? maxHeight, maxHeight)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

extension View {
    func proposingHeight(_ maxHeight: CGFloat) -> some View { ProposeHeight(maxHeight: maxHeight) { self } }
}

/// The deep points that the version of a card on screen leaves out. Only the version `ViewThatFits` picked reports one.
private struct HiddenPoints: PreferenceKey {
    static let defaultValue = 0
    static func reduce(value: inout Int, nextValue: () -> Int) { value = max(value, nextValue()) }
}

/// The question card: hearing (the heard question), the answer, or what continues his own line.
struct CardView: View {
    var card: OverlayCard
    var scale: CGFloat
    /// Room for the body under the band. nil: as tall as the content (previews).
    var maxHeight: CGFloat?
    /// How many deep points were left out for want of room, each time that changes (`Int.max`: all of them).
    var onHidden: (Int) -> Void = { _ in }
    /// Whole words of the SAY line the owner has already said (`CardReading`).
    var spokenWords = 0
    /// The said words by index, when the reading jumped (`CardReading.struck`).
    var struck: IndexSet?
    /// An earlier answer is on screen (`AnswerHistory.marker`): one quiet line above it says so.
    var marker: String? = nil
    /// The card is a page of his own update: its title stands where a question would, without quotation marks.
    var update: UpdatePage? = nil
    /// A live nudge: the first point, in amber. It is in every height variant, so the deep points give way first.
    var nudge: OverlayNudge? = nil
    var onDismissNudge: () -> Void = {}

    var body: some View {
        if let maxHeight {
            // Deep points drop first, oldest first, until the card fits; the last variant scrolls.
            ViewThatFits(in: .vertical) {
                content(dropping: 0).preference(key: HiddenPoints.self, value: 0)
                content(dropping: 1).preference(key: HiddenPoints.self, value: 1)
                content(dropping: 2).preference(key: HiddenPoints.self, value: 2)
                content(dropping: 3).preference(key: HiddenPoints.self, value: 3)
                content(dropping: 4).preference(key: HiddenPoints.self, value: 4)
                ScrollView(.vertical, showsIndicators: false) { content(dropping: card.deepPoints.count) }
                    .scrollBounceBehavior(.basedOnSize)
                    .preference(key: HiddenPoints.self, value: .max)
            }
            .proposingHeight(maxHeight)
            .onPreferenceChange(HiddenPoints.self) { n in MainActor.assumeIsolated { onHidden(n) } }
        } else {
            content(dropping: 0)
        }
    }

    private func content(dropping n: Int) -> some View {
        let deep = Array(card.deepPoints.dropFirst(n))
        return VStack(alignment: .leading, spacing: 0) {
            if let marker {
                EarlierAnswerMark(text: marker, symbol: update == nil ? "clock.arrow.circlepath" : "person.wave.2").padding(.bottom, 6)
            }
            if let say = card.say {
                // Prompter style: the heard question (or "Following you") on one line, the SAY in teleprompter type under
                // it, then the points and chips.
                if card.following {
                    CardLead(text: L10n.tr("Following you"), scale: scale, symbol: "arrow.turn.down.right")
                        .accessibilityIdentifier("verse.followMark")
                } else if let update {
                    CardLead(text: update.title, scale: scale)
                } else {
                    CardLead(text: card.question.isEmpty ? L10n.tr("Listening to the question…") : "“\(card.question)”", scale: scale)
                }
                SayLine(text: say, scale: scale, spokenWords: spokenWords, struck: struck)
                    .padding(.top, 8)
                if !card.bullets.isEmpty || nudge != nil {
                    PointList(points: card.bullets, scale: scale, struck: card.struck, nudge: nudge?.pointText, onDismissNudge: onDismissNudge)
                        .padding(.top, 14)
                }
                if !card.chips.isEmpty {
                    ChipRow(chips: card.chips, scale: scale).padding(.top, 12)
                }
                if !deep.isEmpty {
                    DeepDivider().padding(.top, 12)
                    PointList(points: deep, scale: scale, quiet: true).padding(.top, 12)
                }
            } else {
                // Hearing: Verse has the question and the answer is on its way.
                CardHearingLine(text: card.question.isEmpty ? L10n.tr("Listening to the question…") : "“\(card.question)”", scale: scale)
                if !card.bullets.isEmpty || nudge != nil {
                    PointList(points: card.bullets, scale: scale, struck: card.struck, nudge: nudge?.pointText, onDismissNudge: onDismissNudge)
                        .padding(.top, 12)
                }
                if !card.chips.isEmpty {
                    ChipRow(chips: card.chips, scale: scale).padding(.top, 12)
                }
                if !deep.isEmpty {
                    DeepDivider().padding(.top, 12)
                    PointList(points: deep, scale: scale, quiet: true).padding(.top, 12)
                }
            }
        }
        .islandBody(.card)
        .transaction { $0.animation = nil }
    }
}

/// The card's hearing line ("Listening to the question…"): 15 medium (scaled), tertiary, at most two lines. The dictation
/// island's "Listening…" wears it too.
struct CardHearingLine: View {
    var text: String
    var scale: CGFloat = 1

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: (15 * scale).rounded(), weight: .medium))
            .foregroundStyle(VT.Island.tertiary)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The insets of a body under the band: the card's (12 pt from the band) and the panels' (status, start-up: 10 pt), both
/// `VT.islandCardInset` at the sides and 20 pt above the lower edge.
enum IslandBodyInsets {
    case card, panel

    var top: CGFloat { self == .card ? 12 : 10 }
    static let bottom: CGFloat = 20
}

extension View {
    /// Lays a body out under the band, full width, with the island's insets.
    func islandBody(_ insets: IslandBodyInsets) -> some View {
        padding(.horizontal, VT.islandCardInset)
            .padding(.top, insets.top)
            .padding(.bottom, IslandBodyInsets.bottom)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A status in the island's panel type: one sentence in 15 semibold, primary, and an optional line of what still works or
/// what to do, in the meta type, tertiary. The status panel's text, the start-up panel's and the dictation island's
/// preparing, finishing and notice lines.
struct IslandStatusLines: View {
    var headline: String
    var line: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: headline)
                .font(VT.Font.title)
                .foregroundStyle(VT.Island.primary)
                .fixedSize(horizontal: false, vertical: true)
            if let line {
                Text(verbatim: line)
                    .font(VT.Font.meta)
                    .foregroundStyle(VT.Island.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The card on the island, short or classic, with the live spoken/unspoken split of its SAY line.
struct LiveCardView: View {
    var card: OverlayCard
    var scale: CGFloat
    var width: CGFloat = 600
    var maxHeight: CGFloat?
    @ObservedObject var reading: CardReading
    var onHidden: (Int) -> Void = { _ in }
    var marker: String? = nil
    var update: UpdatePage? = nil
    var nudge: OverlayNudge? = nil
    var onDismissNudge: () -> Void = {}

    var body: some View {
        if card.short != nil {
            ShortCardView(card: card, scale: scale, width: width, maxHeight: maxHeight, spokenWords: reading.spoken(for: card.say),
                          struck: reading.struckWords(for: card.say), marker: marker, isUpdate: update != nil, nudge: nudge, onDismissNudge: onDismissNudge)
        } else {
            CardView(card: card, scale: scale, maxHeight: maxHeight, onHidden: onHidden, spokenWords: reading.spoken(for: card.say),
                     struck: reading.struckWords(for: card.say), marker: marker, update: update, nudge: nudge, onDismissNudge: onDismissNudge)
        }
    }
}

/// "Earlier answer" over a pinned card, "Your update 1/3" over a page of his update: the meta type in the tertiary ink, a small glyph,
/// nothing that moves.
struct EarlierAnswerMark: View {
    var text: String
    var symbol = "clock.arrow.circlepath"

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold))
            Text(verbatim: text).lineLimit(1).truncationMode(.tail)
        }
        .font(VT.Font.meta)
        .foregroundStyle(VT.Island.tertiary)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("verse.earlierMark")
    }
}

// MARK: - Panels

/// A status that needs more than the wing: permission (with a System Settings button), credit, error. One sentence in
/// 15 semibold and one line of what still works.
struct StatusPanelView: View {
    var status: OverlayStatus
    var onOpenSettings: (String) -> Void
    var onDismiss: () -> Void
    /// Shown for errors when nothing is running.
    var onRetry: (() -> Void)?
    /// "Your profile was not found": opens the Me page.
    var onOpenMe: () -> Void = {}

    /// "Max API credit used up until 1 December. Verse keeps transcribing locally." -> the first sentence and the rest.
    static func split(_ text: String) -> (headline: String, line: String?) {
        guard let r = text.range(of: ". ") else { return (text, nil) }
        let head = String(text[..<r.lowerBound]) + "."
        let rest = text[r.upperBound...].trimmingCharacters(in: .whitespaces)
        return (head, rest.isEmpty ? nil : rest)
    }

    private var parts: (headline: String, line: String?) {
        switch status {
        case .error(let m, _) where !m.isEmpty: return Self.split(m)
        case .creditExhausted(let m) where !m.isEmpty: return Self.split(m)
        default: return (status.title, status.detail)
        }
    }

    var body: some View {
        let p = parts
        VStack(alignment: .leading, spacing: 4) {
            IslandStatusLines(headline: p.headline, line: p.line)
            // "Press ⌥⌘V again to stop" is a two-second question the key answers, and "Microphone reconnected" goes by
            // itself: no buttons.
            if status != .stopConfirm && !status.isTransientNotice {
                HStack(spacing: 8) {
                    if case .permission(let kind) = status {
                        Button { onOpenSettings(kind) } label: { Text("Open System Settings", bundle: .module) }.buttonStyle(OverlayButtonStyle(prominent: true))
                    }
                    if status == .meMissing {
                        Button(action: onOpenMe) { Text("Open Me page", bundle: .module) }.buttonStyle(OverlayButtonStyle(prominent: true))
                    }
                    if let onRetry {
                        Button(action: onRetry) { Text("Retry", bundle: .module) }.buttonStyle(OverlayButtonStyle(prominent: true))
                    }
                    Button(action: onDismiss) { Text("Dismiss", bundle: .module) }.buttonStyle(OverlayButtonStyle(prominent: false))
                }
                .padding(.top, 8)
            }
        }
        .islandBody(.panel)
        .transaction { $0.animation = nil }
    }
}

/// A chip in the start card: 24 pt, radius 7, 12.5 medium (spec 2.2). No accent: that is for the live dot and the primary
/// action.
struct StartChip: View {
    var label: String
    var symbol: String?
    var trailingSymbol: String?
    var action: () -> Void
    @Environment(\.islandContrast) private var contrast

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol).font(.system(size: 11, weight: .medium)) }
                Text(label)
                if let trailingSymbol { Image(systemName: trailingSymbol).font(.system(size: 8, weight: .semibold)).opacity(0.7) }
            }
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(VT.Island.primary)
            .padding(.horizontal, 9).frame(height: 24)
            .background(VT.Island.fillStrong, in: RoundedRectangle(cornerRadius: VT.Radius.chip, style: .continuous))
            .overlay { if contrast { RoundedRectangle(cornerRadius: VT.Radius.chip, style: .continuous).strokeBorder(Color.white.opacity(0.5)) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Names and symbols of the audio routes, and the ones the app can start now.
enum StartRoutes {
    /// The routes a click can pick. Phone joins when the Continuity tap ships (phase B); a phone call is heard through the room
    /// route until then.
    static let available: [AudioRoute] = [.meeting, .room]

    static func label(_ r: AudioRoute) -> String {
        switch r {
        case .meeting: return L10n.tr("Meeting")
        case .phone: return L10n.tr("Phone")
        case .room: return L10n.tr("Room")
        }
    }

    static func symbol(_ r: AudioRoute) -> String {
        switch r {
        case .meeting: return "video"
        case .phone: return "phone"
        case .room: return "mic"
        }
    }

    static func languageName(_ code: String) -> String {
        switch code {
        case "auto": return L10n.tr("Auto")
        case "it": return L10n.tr("Italian")
        case "tr": return L10n.tr("Turkish")
        default: return L10n.tr("English")
        }
    }

    /// The route after `r` when the chip is clicked.
    static func next(after r: AudioRoute) -> AudioRoute {
        guard let i = available.firstIndex(of: r) else { return available[0] }
        return available[(i + 1) % available.count]
    }
}

/// Buttons on the island: 9 pt rounded rectangles, 30 pt tall. The primary one carries the mint fill; the rest are
/// neutral fills. One primary per card.
struct OverlayButtonStyle: ButtonStyle {
    var prominent: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(prominent ? VT.onMint : VT.Island.primary)
            .padding(.horizontal, 14)
            .frame(height: 30)
            .background(prominent ? VT.mint : VT.Island.fillStrong, in: RoundedRectangle(cornerRadius: VT.Radius.control, style: .continuous))
            .opacity(configuration.isPressed ? 0.75 : 1)
            .contentShape(Rectangle())
    }
}

/// Lays chips out in rows.
struct FlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, widest: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(ProposedViewSize(width: maxW, height: nil))
            let w = min(sz.width, maxW)
            if x > 0, x + w > maxW { y += rowH + spacing; x = 0; rowH = 0 }
            x += w + spacing
            rowH = max(rowH, sz.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: min(widest, maxW), height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            let w = min(sz.width, bounds.width)
            if x > bounds.minX, x + w > bounds.maxX { y += rowH + spacing; x = bounds.minX; rowH = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: w, height: sz.height))
            x += w + spacing
            rowH = max(rowH, sz.height)
        }
    }
}

/// The arithmetic of the answer card's control row (the buttons at the bottom right, `OverlayView.stopRow`) against the resize grip
/// at the bottom centre. Each button is 32 pt wide (a 12 pt glyph with 10 pt on both sides), 6 pt apart, in a pill with 6 pt of
/// padding at both ends, 24 pt from the card's right edge (`HoverControls`). Buttons: Back, Forward (only on an earlier answer),
/// Regenerate and Bad (only under an answer), Stop. At the smallest card width (420 pt) the row takes 158 pt (4 buttons) or 196 pt
/// (5), and the grip's 120 pt hit area, centred, starts at 150 pt: the row would sit on it.
enum CardControlRow {
    static let buttonWidth: CGFloat = 32
    static let buttonSpacing: CGFloat = 6
    static let pillPadding: CGFloat = 6
    /// Distance from the card's right edge to the pill (`HoverControls(horizontalInset:)`).
    static let trailingInset: CGFloat = VT.islandCardInset - 12
    /// The grip's hit area (`ResizeGrip`).
    static let gripWidth: CGFloat = 120

    static func buttons(canGoForward: Bool, hasAnswer: Bool) -> Int {
        1 + (canGoForward ? 1 : 0) + (hasAnswer ? 2 : 0) + 1
    }

    static func width(buttons: Int) -> CGFloat {
        CGFloat(buttons) * buttonWidth + CGFloat(max(buttons - 1, 0)) * buttonSpacing + 2 * pillPadding
    }

    /// How many of the small buttons (26 pt) the wing of a short card has room for; there they cover no text.
    static func inWing(cardWidth: CGFloat, notchWidth: CGFloat) -> Int {
        let room = (cardWidth - notchWidth) / 2 - VT.Radius.islandShoulder - IslandBand.wingInset(width: cardWidth)
        return max(1, Int((room + buttonSpacing) / (26 + buttonSpacing)))
    }

    /// How far left of the card's centre the grip moves so that its hit area ends where the row begins: 0 while the card is wide
    /// enough (484 pt with 4 buttons, 560 pt with 5), else the shortfall. The buttons keep their size.
    static func gripShift(cardWidth: CGFloat, buttons: Int) -> CGFloat {
        let rowLeft = cardWidth - trailingInset - width(buttons: buttons)
        return min(0, rowLeft - gripWidth / 2 - cardWidth / 2)
    }
}

/// The resize grip at the bottom of the card. Drawn only while the pointer is over it: the card stays clean.
struct ResizeGrip: View {
    var onDrag: (CGSize) -> Void
    var onEnd: () -> Void
    @State private var hovering = false

    var body: some View {
        Capsule()
            .fill(.white.opacity(hovering ? 0.5 : 0))
            .frame(width: 36, height: 4)
            .frame(width: CardControlRow.gripWidth, height: 14)
            .contentShape(Rectangle())
            .onHover { h in
                hovering = h
                if h { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { onDrag($0.translation) }
                    .onEnded { _ in onEnd() }
            )
            .accessibilityLabel(Text("Resize", bundle: .module))
    }
}
