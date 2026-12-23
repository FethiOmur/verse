import SwiftUI
import VerseMeet
import VerseTurns

// The page the window opens on: what is in the way, the next call, the last one, and what comes later. It owns nothing: Start is the
// footer's Start, the meeting and its session are the menu's, the kind of call is the session's own.

// MARK: - What the page says (pure)

/// The card on top: a running call, the next one, or what to do without one.
struct TodayCall: Equatable {
    enum Kind: Equatable {
        case running, stopping
        case prepared, preparing, notPrepared
        /// No meeting within reach and no session chosen for Start.
        case nothing
        /// The same, and nothing has ever been prepared or held.
        case firstStart
    }

    var kind: Kind
    var title = ""
    /// "Today 14:30 · Zoom · in 40 minutes"; nil for a session he chose without a meeting.
    var when: String?
    /// The session behind the card.
    var session: String?
    var event: MeetingEvent?
    var type: CallType?
    /// Where Start would do something else than this card promises.
    var startNote: String?

    var canChangeType: Bool { session != nil && kind != .stopping && kind != .preparing }
    /// Prepare is the lime action while the meeting is not prepared and there is time to do it.
    var leadsWithPrepare = false

    @MainActor
    static func of(_ c: VerseController, hasSessions: Bool, now: Date) -> TodayCall {
        if c.running || c.stopping {
            // An unprepared call keeps its type in the controller only as long as it runs, like every running one.
            return TodayCall(kind: c.stopping ? .stopping : .running, title: HomeSession.title(forFolder: c.runLabel), session: c.runLabel, type: c.callType)
        }
        let picker = c.pickerModel(), start = c.startPreview(now: now).session
        let chosen = c.selector.manualSession(now: now)
        guard let event = c.selector.target else {
            guard let chosen else {
                // A meeting that ended a few minutes ago still owns Start.
                let other = start.map { L10n.tr("Start now uses \(label(of: $0, picker)).") }
                return TodayCall(kind: hasSessions || !c.sessions.isEmpty ? .nothing : .firstStart, startNote: other)
            }
            return TodayCall(kind: .prepared, title: label(of: chosen, picker), session: chosen, type: c.knownCallType(of: chosen))
        }
        var call = TodayCall(kind: .notPrepared, title: event.title, when: when(event, now: now), event: event)
        let imminent = event.start.timeIntervalSince(now) <= QuickStart.leadTime
        if let session = c.selector.matches[event.occurrenceKey]?.session ?? chosen, c.sessions.contains(session) {
            call.kind = .prepared
            call.session = session
            call.type = c.knownCallType(of: session)
            if let start, start != session {
                call.startNote = L10n.tr("Start now uses \(label(of: start, picker)).")
            } else if start == nil {
                let from = event.start.addingTimeInterval(-QuickStart.leadTime)
                call.startNote = L10n.tr("Start uses this preparation from \(from.formatted(HomeFormat.time)). Before that it begins an unprepared call.")
            }
        } else if c.autoPrep.inFlight.contains(event.occurrenceKey) {
            call.kind = .preparing
        } else {
            call.leadsWithPrepare = !imminent
        }
        // Another meeting near now is prepared, and Start takes that one.
        if call.kind != .prepared, let start { call.startNote = L10n.tr("Start now uses \(label(of: start, picker)).") }
        return call
    }

    /// A session without a meeting to name it is listed by its folder: shown as the title it has in Sessions.
    static func label(of session: String, _ picker: SessionPickerModel) -> String {
        let label = picker.label(of: session) ?? session
        return label == session ? HomeSession.title(forFolder: session) : label
    }

    @MainActor static func when(_ e: MeetingEvent, now: Date) -> String {
        HomeUpNextModel.meta(e, now: now) + (e.start <= now && e.end > now ? " · " + L10n.tr("on now") : "")
    }

    /// How ready it is, in one sentence. `answers`: how many are prepared, nil until they are counted.
    func sentence(answers: Int?) -> String {
        switch kind {
        case .prepared:
            guard let answers, answers > 0 else { return L10n.tr("Prepared.") }
            return answers == 1 ? L10n.tr("Prepared, with one answer.") : L10n.tr("Prepared, with \(answers) answers.")
        case .preparing: return L10n.tr("Verse is preparing it now. You can go on with something else.")
        case .notPrepared where startNote != nil: return L10n.tr("Not prepared yet.")
        case .notPrepared: return L10n.tr("Not prepared yet. You can start without it.")
        case .nothing where startNote != nil: return startNote ?? ""
        case .nothing: return L10n.tr("Start works at any time, also without a preparation.")
        case .firstStart: return L10n.tr("Paste an invitation or a conversation, and Verse prepares your answers. In a call they show at the top of the screen.")
        case .running, .stopping: return ""
        }
    }

    /// The prepared answers of a session.
    nonisolated static func answers(in dir: URL) -> Int {
        let text = (try? String(contentsOf: dir.appendingPathComponent("bank.jsonl"), encoding: .utf8)) ?? ""
        return text.split(whereSeparator: \.isNewline).filter { !$0.allSatisfy(\.isWhitespace) }.count
    }
}

/// The newest call that was held, and what is still to do from it.
struct TodayLastCall: Equatable, Sendable {
    /// More than these are a number.
    static let cap = 3

    var session: HomeSession
    var open: [String] = []

    static func newest(_ sessions: [HomeSession], recording: String?) -> HomeSession? {
        sessions.first { EntityResolver.wasHeld($0) && $0.name != recording }
    }

    static func load(_ session: HomeSession, done: Set<String>) -> TodayLastCall {
        let items = HomeSessionDetail.items("Actions", in: HomeSessionDetail.load(session).sections)
        return TodayLastCall(session: session, open: items.filter { !done.contains($0) })
    }
}

/// One of the meetings after the next.
struct TodayLater: Equatable, Identifiable {
    static let cap = 4

    var event: MeetingEvent
    var when: String
    var session: String?
    var id: String { event.occurrenceKey }

    @MainActor
    static func list(_ c: VerseController, now: Date) -> [TodayLater] {
        let next = c.running || c.stopping ? nil : c.selector.target?.occurrenceKey
        return c.selector.upcoming.filter { $0.occurrenceKey != next && $0.end > now && !(c.running && $0.start <= now) }.prefix(cap).map { e in
            TodayLater(event: e, when: TodayCall.when(e, now: now),
                       session: c.selector.matches[e.occurrenceKey].map(\.session).flatMap { c.sessions.contains($0) ? $0 : nil })
        }
    }
}

// MARK: - The page

struct TodayPage: View {
    let context: HomeContext
    @ObservedObject private var controller: VerseController
    @ObservedObject private var settings: AppSettings
    @ObservedObject private var sim: SimController
    @ObservedObject private var sessions: HomeSessionsModel
    @ObservedObject private var upNext: HomeUpNextModel
    @ObservedObject private var selector: SessionSelector
    @ObservedObject private var autoPrep: MeetingAutoPrep
    @ObservedObject private var health: ReadinessModel
    @ObservedObject private var meetingSettings: MeetingSettings
    @ObservedObject private var watcher: CalendarWatcher
    @Environment(\.homeInk) private var ink
    @State private var answers: (session: String, count: Int)?
    @State private var last: TodayLastCall?
    /// The meeting he pressed Prepare for here: only its failure is told.
    @State private var asked: String?

    init(context: HomeContext) {
        self.context = context
        controller = context.controller
        settings = context.settings
        sim = context.sim
        sessions = context.sessions
        upNext = context.upNext
        selector = context.controller.selector
        autoPrep = context.controller.autoPrep
        health = context.controller.health
        meetingSettings = context.controller.meeting.settings
        watcher = context.controller.calendarWatcher
    }

    private var router: HomeRouter { context.router }

    var body: some View {
        // "in 12 minutes" has to follow the clock.
        TimelineView(.everyMinute) { _ in
            let now = controller.clock()
            page(TodayCall.of(controller, hasSessions: !sessions.sessions.isEmpty, now: now), later: TodayLater.list(controller, now: now), now: now)
        }
        .accessibilityIdentifier("verse.home.today")
        .task(id: lastKey) { await loadLast() }
        .onAppear { health.refresh() }
        .onChange(of: controller.running) { _, on in if !on { sessions.reload() } }
    }

    private func page(_ call: TodayCall, later: [TodayLater], now: Date) -> some View {
        HomeColumnPage {
            header(call, now: now)
            if !health.problems.isEmpty {
                HomeSectionHeader("Needs attention")
                HomeGroup {
                    ForEach(Array(health.problems.enumerated()), id: \.element.id) { i, p in
                        if i > 0 { HomeRowDivider(inset: VT.Space.l + 28) }
                        problemRow(p)
                    }
                }
            }
            switch call.kind {
            case .running, .stopping: HomeSectionHeader("Now")
            case .nothing, .firstStart: Color.clear.frame(height: VT.Space.xl)
            default: HomeSectionHeader("Next call")
            }
            HomeGroup(plate: true) { card(call).padding(VT.Space.l) }
                .task(id: call.session) { await countAnswers(call.session) }
            if let last {
                HomeSectionHeader("Last call")
                HomeGroup { lastCall(last).padding(VT.Space.l) }
            }
            if !later.isEmpty {
                HomeSectionHeader("Later")
                HomeGroup {
                    ForEach(Array(later.enumerated()), id: \.element.id) { i, m in
                        if i > 0 { HomeRowDivider(inset: VT.Space.l) }
                        laterRow(m)
                    }
                }
            }
            if let m = upNext.message { HomeNote(verbatim: m, isError: true).padding(.top, VT.Space.s) }
        }
    }

    private func header(_ call: TodayCall, now: Date) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Today", bundle: .module).font(VT.Font.largeTitle).tracking(VT.Font.largeTitleTracking).foregroundStyle(ink.primary)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: Self.date(now)).font(VT.Font.body).foregroundStyle(ink.secondary)
            }
            Spacer(minLength: VT.Space.l)
            // On the first start the card itself has it, in lime.
            if call.kind != .firstStart {
                HomeButton("New preparation", symbol: "plus") { router.page = .prepare }
                    .keyboardShortcut("n", modifiers: .command).help(Text(verbatim: "⌘N"))
                    .accessibilityIdentifier("verse.home.today.new")
            }
        }
    }

    /// "Wednesday 23 December", as the language writes it.
    static func date(_ d: Date) -> String {
        let s = d.formatted(Date.FormatStyle().locale(HomeFormat.locale).weekday(.wide).day().month(.wide))
        return s.prefix(1).uppercased(with: HomeFormat.locale) + s.dropFirst()
    }

    // MARK: needs attention

    private func problemRow(_ p: HealthCheck) -> some View {
        HStack(spacing: VT.Space.m) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 13)).foregroundStyle(ink.warning).frame(width: 16).accessibilityHidden(true)
            Text(verbatim: p.sentence).font(VT.Font.body).foregroundStyle(ink.primary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: VT.Space.m)
            if let action = p.action {
                HomeButton(verbatim: action.title) { controller.perform(action) { router.page = .settings } }
                    .accessibilityHint(Text(verbatim: p.sentence))
            }
        }
        .padding(.leading, VT.Space.l).padding(.trailing, VT.Space.s).padding(.vertical, VT.Space.s)
        .frame(minHeight: 44)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("verse.home.today.problem.\(p.kind.rawValue)")
    }

    // MARK: the call

    @ViewBuilder private func card(_ call: TodayCall) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: VT.Space.m) {
                eyebrow(call)
                Spacer(minLength: 0)
                if call.canChangeType { typePopup(call) }
            }
            .frame(minHeight: call.kind == .nothing || call.kind == .firstStart ? 0 : 20)
            Text(verbatim: headline(call)).font(VT.Font.detailTitle).tracking(-0.3).foregroundStyle(ink.primary)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true).help(Text(verbatim: headline(call)))
                .accessibilityAddTraits(.isHeader)
                .padding(.top, call.kind == .nothing || call.kind == .firstStart ? 0 : 6)
            sentence(call).padding(.top, 6)
            AskFlow(space: VT.Space.s, lineSpacing: VT.Space.s, uniformSpace: true) { actions(call) }.padding(.top, VT.Space.l)
            if let note = call.startNote, call.kind != .nothing {
                Text(verbatim: note).font(VT.Font.callout).foregroundStyle(ink.tertiary).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, VT.Space.m)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("verse.home.today.call")
    }

    private func headline(_ call: TodayCall) -> String {
        switch call.kind {
        case .nothing: L10n.tr("No meeting ahead")
        case .firstStart: L10n.tr("Prepare your first call")
        default: call.title
        }
    }

    @ViewBuilder private func eyebrow(_ call: TodayCall) -> some View {
        switch call.kind {
        case .running, .stopping:
            HStack(spacing: 7) {
                Circle().fill(call.kind == .running ? VT.mint : VT.amber).overlay { Circle().strokeBorder(ink.accentEdge) }.frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(verbatim: call.kind == .running ? L10n.tr("Listening") : L10n.tr("Stopping")).font(VT.Font.bodyEmph).foregroundStyle(ink.secondary)
            }
        case .nothing, .firstStart: EmptyView()
        default:
            Text(verbatim: call.when ?? L10n.tr("Chosen by you")).font(VT.Font.bodyEmph).foregroundStyle(ink.secondary).monospacedDigit()
        }
    }

    @ViewBuilder private func sentence(_ call: TodayCall) -> some View {
        if call.kind == .running {
            TodayRunningLine(overlay: controller.overlay)
        } else if call.kind != .stopping {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                switch call.kind {
                case .prepared: Image(systemName: "checkmark").font(VT.Font.icon).foregroundStyle(ink.mintText).accessibilityHidden(true)
                case .preparing: ProgressView().controlSize(.small).scaleEffect(0.8).frame(width: 12, height: 12)
                default: EmptyView()
                }
                Text(verbatim: call.sentence(answers: answers.flatMap { $0.session == call.session ? $0.count : nil })).font(VT.Font.body).lineSpacing(3)
                    .foregroundStyle(ink.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
        }
        if call.kind == .notPrepared, let key = call.event?.occurrenceKey, key == asked, autoPrep.lastError != nil {
            HomeNote(text: "It could not be prepared. Try again, or start without it.", isError: true).padding(.top, VT.Space.xs)
        }
    }

    @ViewBuilder private func actions(_ call: TodayCall) -> some View {
        switch call.kind {
        case .running, .stopping:
            SidebarStopButton(stopping: controller.stopping) { Task { await controller.stop() } }
            if let session = controller.recordingSessionName, controller.sessions.contains(session) { openPrep(session) }
        case .prepared:
            startButton(.primary)
            if let session = call.session { openPrep(session) }
            changeMenu("Change", call)
        case .preparing:
            startButton(.primary)
        case .notPrepared:
            if call.leadsWithPrepare {
                prepareButton(call, .primary)
                startButton(.secondary)
            } else {
                startButton(.primary)
                prepareButton(call, .secondary)
            }
            if !controller.sessions.isEmpty { changeMenu("Choose a preparation…", call) }
        case .nothing:
            startButton(.primary)
            calendarButton
        case .firstStart:
            HomeButton("Prepare a call", symbol: "plus", role: .primary) { router.page = .prepare }
                .keyboardShortcut("n", modifiers: .command).help(Text(verbatim: "⌘N"))
            startButton(.secondary)
            calendarButton
        }
    }

    /// The footer's Start: what it does and whether it can are decided there.
    private func startButton(_ role: HomeButtonRole) -> some View {
        HomeButton("Start", symbol: "play.fill", role: role, action: controller.startNow)
            .disabled(HomeCallStatus.of(controller, practising: sim.running).start == nil)
            .help(Text(verbatim: controller.startHotKeyAvailable ? "⌥⌘V" : ""))
            .accessibilityIdentifier("verse.home.today.start")
    }

    private func prepareButton(_ call: TodayCall, _ role: HomeButtonRole) -> some View {
        HomeButton("Prepare", role: role) {
            asked = call.event?.occurrenceKey
            controller.prepareNextMeeting()
        }
        .disabled(sim.running)
        .accessibilityIdentifier("verse.home.today.prepare")
    }

    private func openPrep(_ session: String) -> some View {
        HomeButton("Open prep") { router.showSession(session, reveal: .none) }.accessibilityIdentifier("verse.home.today.openPrep")
    }

    /// Another session for this meeting, or for Start when there is none.
    private func changeMenu(_ title: LocalizedStringKey, _ call: TodayCall) -> some View {
        Menu {
            ForEach(controller.pickerModel().capped(selected: settings.sessionName).rows) { row in
                Button {
                    if call.event != nil { controller.useForNextMeeting(row.session) } else { selector.choose(row.session) }
                } label: {
                    if row.session == call.session { Label { Text(verbatim: row.label) } icon: { Image(systemName: "checkmark") } } else { Text(verbatim: row.label) }
                }
            }
            Divider()
            Button { router.page = .sessions } label: { Text("All sessions…", bundle: .module) }
        } label: { Text(title, bundle: .module) }
            .menuStyle(.button).buttonStyle(HomeButtonStyle()).menuIndicator(.hidden).focusEffectDisabled().fixedSize()
            .accessibilityHint(Text("Chooses another preparation", bundle: .module))
            .accessibilityIdentifier("verse.home.today.change")
    }

    /// The calendar is off, or macOS keeps it closed.
    @ViewBuilder private var calendarButton: some View {
        if !meetingSettings.useCalendar {
            HomeButton("Connect calendar…") { controller.turnOnCalendar() }
        } else if watcher.authorization != .fullAccess {
            HomeButton("Allow the calendar…") { SystemSettingsLink.open(permission: "calendar") }
        }
    }

    /// The kind of call: kept with the session, or changed in the running call. nil asks.
    private func typePopup(_ call: TodayCall) -> some View {
        Menu {
            Picker("", selection: Binding<CallType?>(get: { call.type }, set: { if let t = $0 { setType(t, call) } })) {
                ForEach(CallType.allCases, id: \.self) { Text(verbatim: $0.label).tag(CallType?.some($0)) }
            }
            .pickerStyle(.inline).labelsHidden()
        } label: {
            HStack(spacing: 5) {
                if let type = call.type { Image(systemName: type.symbol).font(.system(size: 10.5, weight: .medium)) }
                Text(verbatim: call.type?.label ?? CallType.question).font(VT.Font.caption)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(call.type == nil ? ink.warning : ink.secondary)
            .padding(.horizontal, 8).frame(height: 22)
            .background(ink.fill, in: RoundedRectangle(cornerRadius: VT.Radius.chip, style: .continuous))
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(call.type.map { Text("Kind of call: \($0.label)", bundle: .module) } ?? Text(verbatim: CallType.question))
        .accessibilityHint(Text("Changes what Verse reads for this call", bundle: .module))
        .accessibilityIdentifier("verse.home.today.type")
    }

    private func setType(_ type: CallType, _ call: TodayCall) {
        if call.kind == .running { controller.chooseCallType(type) } else if let session = call.session { controller.setCallType(type, of: session) }
    }

    // MARK: last call and later

    private func lastCall(_ last: TodayLastCall) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: VT.Space.m) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: last.session.title).font(VT.Font.title).foregroundStyle(ink.primary).lineLimit(2).help(Text(verbatim: last.session.title))
                    Text(verbatim: "\(HomeFormat.day(last.session.date)) \(last.session.date.formatted(HomeFormat.time))").font(VT.Font.callout).foregroundStyle(ink.secondary)
                }
                Spacer(minLength: VT.Space.m)
                HomeButton("Review") { router.showSession(last.session.name, reveal: last.session.summaryURL == nil ? .none : .summary) }
                    .accessibilityIdentifier("verse.home.today.review")
            }
            if !last.open.isEmpty {
                Text("Follow up", bundle: .module).font(VT.Font.sectionLabel).foregroundStyle(ink.secondary).padding(.top, VT.Space.m).accessibilityAddTraits(.isHeader)
                let shown = HomeCappedList<String, EmptyView>.shown(last.open.count, cap: TodayLastCall.cap)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(last.open.prefix(shown), id: \.self) { item in
                        HStack(alignment: .firstTextBaseline, spacing: VT.Space.s) {
                            Text(verbatim: "–").foregroundStyle(ink.tertiary).accessibilityHidden(true)
                            Text(verbatim: item).foregroundStyle(ink.primary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        }
                        .font(VT.Font.body)
                    }
                    if last.open.count > shown {
                        Text("and \(last.open.count - shown) more", bundle: .module).font(VT.Font.callout).foregroundStyle(ink.tertiary).padding(.leading, 15)
                    }
                }
                .padding(.top, 6)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("verse.home.today.last")
    }

    private func laterRow(_ m: TodayLater) -> some View {
        HStack(spacing: VT.Space.m) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: m.event.title).font(VT.Font.bodyEmph).foregroundStyle(ink.primary).lineLimit(1)
                Text(verbatim: m.when).font(VT.Font.callout).foregroundStyle(ink.secondary).lineLimit(1).monospacedDigit()
            }
            Spacer(minLength: VT.Space.m)
            if let session = m.session {
                Text("Prepared", bundle: .module).font(VT.Font.callout).foregroundStyle(ink.secondary)
                HomeButton("Open prep", role: .quiet) { router.showSession(session, reveal: .none) }
            } else if upNext.preparing.contains(m.event.id) || autoPrep.inFlight.contains(m.event.occurrenceKey) {
                ProgressView().controlSize(.small)
                Text("Preparing…", bundle: .module).font(VT.Font.callout).foregroundStyle(ink.secondary)
            } else {
                Text("Not prepared", bundle: .module).font(VT.Font.callout).foregroundStyle(ink.tertiary)
                HomeButton("Prepare", role: .quiet) {
                    upNext.prepare(HomeUpNextItem(id: m.event.id, title: m.event.title, meta: m.when, session: nil, event: m.event))
                }
                .disabled(controller.running || sim.running)
            }
        }
        .padding(.leading, VT.Space.l).padding(.trailing, VT.Space.s).padding(.vertical, VT.Space.s)
        .accessibilityElement(children: .contain)
    }

    // MARK: files

    private var lastKey: String {
        TodayLastCall.newest(sessions.sessions, recording: controller.recordingSessionName).map { "\($0.name)|\($0.date.timeIntervalSince1970)" } ?? ""
    }

    private func loadLast() async {
        guard let session = TodayLastCall.newest(sessions.sessions, recording: controller.recordingSessionName) else { last = nil; return }
        let done = HomeChecklistStore().done(session: session.name)
        last = await Task.detached { TodayLastCall.load(session, done: done) }.value
    }

    private func countAnswers(_ session: String?) async {
        guard let session, controller.sessions.contains(session) else { answers = nil; return }
        let dir = SessionCatalog.url(session, root: controller.sessionsRoot)
        answers = (session, await Task.detached { TodayCall.answers(in: dir) }.value)
    }
}

/// The start panel's line in the window, so both say the same. A view of its own: the island changes many times a second.
private struct TodayRunningLine: View {
    @ObservedObject var overlay: OverlayModel
    @Environment(\.homeInk) private var ink

    var body: some View {
        if let start = overlay.state.start {
            Text(verbatim: start.subtitle).font(VT.Font.body).lineSpacing(3)
                .foregroundStyle(!start.isStarting && start.readiness.tone == .problem ? ink.warning : ink.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
