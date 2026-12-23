import AppKit
import Combine
import SwiftUI
import VerseMeet

// MARK: - Briefs (memory spec 2.4)

/// Which entity a brief is about and what it is made from. Pure: it reads the people file, the folders and the session list.
enum BriefPlanning {
    /// The company a session's people share, else its one person, else the person with the most past meetings (spec 2.4 "Primary
    /// entity", applied to the entities a session already has).
    static func primaryEntity(of session: String, file: PeopleFile, folders: FoldersFile, sessions: [HomeSession]) -> MemoryEntity? {
        let es = EntityResolver.entities(of: session, file: file, folders: folders)
        guard !es.isEmpty else { return nil }
        func companyID(_ e: MemoryEntity) -> String? { e.kind == .company ? e.id : e.company }
        let companies = Set(es.map(companyID))
        if companies.count == 1, let cid = companies.first ?? nil, let company = file.entities.first(where: { $0.id == cid && $0.kind == .company && !$0.hidden }) {
            return company
        }
        let people = es.filter { $0.kind == .person }
        if people.count == 1 { return people[0] }
        func score(_ e: MemoryEntity) -> (Int, Date) {
            let past = EntityResolver.pastSessions(of: e.id, excluding: session, file: file, folders: folders, sessions: sessions)
            return (past.count, past.first?.date ?? .distantPast)
        }
        return (people.isEmpty ? es : people).max { score($0) < score($1) }
    }

    private static func request(entity: MemoryEntity, past: [HomeSession], upcoming: BriefRequest.Upcoming?, file: PeopleFile, sessionDir: URL?) -> BriefRequest {
        let company = entity.company.flatMap { c in file.entities.first { $0.id == c }?.name }
        let lang = BriefLanguage.pick(upcoming: sessionDir.map(BriefLanguage.language(of:)), past: past.map { BriefLanguage.language(of: $0.dir) })
        return BriefRequest(entity: .init(id: entity.id, kind: entity.kind.rawValue, name: entity.name, company: company),
                            sessions: past.map(\.name), upcoming: upcoming, lang: lang, sessionOut: sessionDir)
    }

    /// The brief for `event` (spec 2.4): its primary entity's past meetings, newest first, at most 8, without `session`. `session` is
    /// the prepared session when there is one: the brain also writes `brief.json` and `brief.md` into it. Nil when the event has no
    /// primary entity or that entity has no past meeting. Attendees go in as names only.
    static func request(for event: MeetingEvent, session: String?, file: PeopleFile, folders: FoldersFile, sessions: [HomeSession],
                        sessionsRoot: URL) -> BriefRequest? {
        guard let entity = EntityResolver.primaryEntity(for: event, file: file, folders: folders, sessions: sessions) else { return nil }
        let past = Array(EntityResolver.pastSessions(of: entity.id, excluding: session, file: file, folders: folders, sessions: sessions).prefix(8))
        guard !past.isEmpty else { return nil }
        let upcoming = BriefRequest.Upcoming(title: event.title, start: event.start, attendees: EntityResolver.guestNames(of: event, file: file))
        return request(entity: entity, past: past, upcoming: upcoming, file: file, sessionDir: session.map { sessionsRoot.appendingPathComponent($0, isDirectory: true) })
    }

    /// The brief for a session that exists (its detail's Make brief and Update): the same, from the session's own people.
    static func request(forSession name: String, file: PeopleFile, folders: FoldersFile, sessions: [HomeSession], sessionsRoot: URL) -> BriefRequest? {
        guard let entity = primaryEntity(of: name, file: file, folders: folders, sessions: sessions) else { return nil }
        let past = Array(EntityResolver.pastSessions(of: entity.id, excluding: name, file: file, folders: folders, sessions: sessions).prefix(8))
        guard !past.isEmpty, let me = sessions.first(where: { $0.name == name }) else { return nil }
        let names = (file.attendees[name] ?? []).compactMap { $0.name?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let upcoming = BriefRequest.Upcoming(title: me.title, start: me.date, attendees: names)
        return request(entity: entity, past: past, upcoming: upcoming, file: file, sessionDir: sessionsRoot.appendingPathComponent(name, isDirectory: true))
    }
}

/// Makes the briefs the user did not click for, and remembers what happened to them: the automatic brief after a session is prepared
/// (spec 2.4 "Trigger"), whose failure shows on that session with Retry, and the briefs made from a session's detail. One per app.
@MainActor
final class AutoBriefCenter: ObservableObject {
    /// Session name -> why its brief could not be made.
    @Published private(set) var failures: [String: ChatFailure] = [:]
    /// Sessions whose brief is being made now.
    @Published private(set) var making: Set<String> = []

    let memory: MemoryService
    let people: EntityStore
    let sessions: HomeSessionsModel
    /// The task of the last automatic brief (tests wait for it).
    private(set) var lastTask: Task<Void, Never>?
    private var requests: [String: BriefRequest] = [:]
    /// Called when a brief finishes ("Brief ready" for VoiceOver).
    var announce: (String) -> Void = { AccessibilityNotification.Announcement($0).post() }

    init(memory: MemoryService, people: EntityStore, sessions: HomeSessionsModel) {
        self.memory = memory
        self.people = people
        self.sessions = sessions
    }

    /// The hook after `prepareSession`: one brief for the event's primary entity when it has a past meeting, otherwise nothing.
    func afterPrepare(_ event: MeetingEvent, session: String) {
        guard memory.enabled,
              let request = BriefPlanning.request(for: event, session: session, file: people.file, folders: sessions.folders.file,
                                                  sessions: sessions.sessions, sessionsRoot: sessions.root) else { return }
        making.insert(session)
        lastTask = Task { @MainActor [weak self] in await self?.run(request, session: session) }
    }

    /// Makes `request`; a failure is kept for `session` (the row says "The brief could not be made" with Retry). `session` nil: a brief
    /// of the entity alone, whose failure the caller shows.
    @discardableResult
    func run(_ request: BriefRequest, session: String?) async -> Result<BriefFile, ChatFailure> {
        if let session {
            requests[session] = request
            making.insert(session)
            failures[session] = nil
        }
        let result = await memory.makeBrief(request)
        if let session { making.remove(session) }
        switch result {
        case .success:
            announce(L10n.tr("Brief ready"))
        case .failure(let f):
            if let session, f.kind != "cancelled" { failures[session] = f }
        }
        return result
    }

    func retry(session: String) {
        guard let request = requests[session], !making.contains(session) else { return }
        failures[session] = nil
        making.insert(session)
        lastTask = Task { @MainActor [weak self] in await self?.run(request, session: session) }
    }

    func clearFailure(session: String) { failures[session] = nil }
}

/// The objects the home window's pages work with. The app builds one at launch; renders and tests build their own.
@MainActor
public struct HomeContext {
    public let settings: AppSettings
    public let controller: VerseController
    public let simSettings: SimSettings
    public let sim: SimController
    public let conversation: ConversationController
    public let sessions: HomeSessionsModel
    public let upNext: HomeUpNextModel
    /// The Me page's profile (anytime calls).
    public let me: MeModel
    public let router: HomeRouter
    /// Verse's memory: the index of past sessions and the brief runner. It starts nothing in tests and renders (see `init`).
    let memory: MemoryService
    /// The people and companies of the owner's meetings (`memory/people.json`). A test or render process gets an empty store in a
    /// scratch folder; it never reads the owner's own file.
    let people: EntityStore
    /// The automatic brief after a session is prepared, and the briefs made from a session's detail.
    let briefs: AutoBriefCenter
    /// Learning from his calls into the master persona. It starts nothing in tests and renders.
    let persona: PersonaService
    private var peopleSubscriptions: [AnyCancellable] = []

    public init(settings: AppSettings, controller: VerseController, simSettings: SimSettings, sim: SimController,
                conversation: ConversationController, sessions: HomeSessionsModel? = nil, upNext: HomeUpNextModel? = nil,
                me: MeModel? = nil, router: HomeRouter = .shared) {
        self.init(settings: settings, controller: controller, simSettings: simSettings, sim: sim, conversation: conversation,
                  sessions: sessions, upNext: upNext, me: me, router: router, memory: nil)
    }

    /// `memory` nil builds the app's own service (live paths, the real brain), enabled only inside the app.
    init(settings: AppSettings, controller: VerseController, simSettings: SimSettings, sim: SimController,
         conversation: ConversationController, sessions: HomeSessionsModel?, upNext: HomeUpNextModel?,
         me: MeModel?, router: HomeRouter, memory: MemoryService?, people: EntityStore? = nil) {
        self.settings = settings
        self.controller = controller
        self.simSettings = simSettings
        self.sim = sim
        self.conversation = conversation
        let sessionsModel = sessions ?? HomeSessionsModel()
        self.sessions = sessionsModel
        // Only the app itself indexes: a test or render process builds a context too and must not start the brain.
        let isApp = HomeRenderProcess.isLiveApp()
        // A test or render process never touches the owner's memory folder: its paths are a scratch one.
        let scratchMemory = MemoryPaths(base: FileManager.default.temporaryDirectory.appendingPathComponent("verse-memory-\(UUID().uuidString)", isDirectory: true))
        let memoryService = memory ?? MemoryService(
            paths: isApp ? .live : scratchMemory,
            ownerName: { settings.ownerName },
            makeBrain: { [weak controller] in try MemoryService.makeBrainProcess(fake: controller?.fakeBrain ?? false) },
            makeIndexBrain: { [weak controller] in try MemoryService.makeBrainProcess(fake: controller?.fakeBrain ?? false, indexOnly: true) },
            enabled: isApp)
        self.memory = memoryService
        let peopleStore = people ?? EntityStore(
            paths: isApp ? memoryService.paths : scratchMemory,
            sessionsRoot: sessionsModel.root)
        self.people = peopleStore
        let briefCenter = AutoBriefCenter(memory: memoryService, people: peopleStore, sessions: sessionsModel)
        self.briefs = briefCenter
        peopleStore.context = { [weak sessionsModel] in (sessionsModel?.folders.file ?? FoldersFile(), sessionsModel?.sessions ?? []) }
        // The memory index shows each session's people and companies; a change of an entity relabels it.
        memoryService.labels = { [weak peopleStore, weak sessionsModel] name in
            guard let peopleStore, let folders = sessionsModel?.folders.file else { return [] }
            return peopleStore.entities(of: name, folders: folders).map(\.name)
        }
        peopleStore.onChange = { [weak memoryService] in memoryService?.requestSync(.labelsChanged) }
        memoryService.recordingSession = { [weak controller] in controller?.recordingSessionName }
        memoryService.attach(controller: controller)
        // A test or render process never touches the owner's profile folder or starts the brain for the persona.
        let personaService = PersonaService(
            paths: isApp ? .live : PersonaPaths(profile: scratchMemory.base.appendingPathComponent("profile", isDirectory: true),
                                                sessionsRoot: sessionsModel.root),
            enabled: isApp,
            makeBrain: { [weak controller] local in try PersonaService.makeBrainProcess(fake: controller?.fakeBrain ?? false, local: local) })
        personaService.toggleOn = { settings.learnFromCalls }
        personaService.ownerName = { settings.ownerName }
        personaService.attach(controller: controller, memory: memoryService)
        self.persona = personaService
        // Move to Trash asks the window what is running, which session Start uses and which row is shown.
        sessionsModel.hooks = .window(controller: controller, sim: sim, settings: settings, router: router, memory: memoryService,
                                      people: peopleStore)
        self.upNext = upNext ?? HomeUpNextModel(
            settings: settings, meeting: controller.meeting.settings, sessions: { controller.sessions },
            onPrepared: { [weak controller] name in
                controller?.refreshSessions()
                sessionsModel.reload()
                // Selected only when it is for the next meeting, or no meeting is ahead (G6); never during a call.
                controller?.selector.didPrepare(name, byHand: true)
            },
            // Who is in the meeting, for People, then the one automatic brief (Up next and Practice's Upcoming both come through here).
            afterPrepare: { [weak peopleStore, weak briefCenter] event, session in
                peopleStore?.recordAttendees(event.attendees, owner: event.currentUser, session: session)
                briefCenter?.afterPrepare(event, session: session)
            },
            sidecars: { [weak controller] in controller?.sessionSidecars() ?? [:] },
            // A prep started here is one the background prep must not start again.
            onPrepStart: { [weak controller] event in controller?.autoPrep.noteAttempt(event, now: Date()) })
        self.me = me ?? MeModel(fake: { [weak controller] in controller?.fakeBrain ?? false })
        self.router = router
        // The background prep (owner decision 3) records the same things a Prepare click does: people, the brief, the lists.
        let upNextForPrep = self.upNext
        controller.onEventPrepared = { [weak peopleStore, weak briefCenter, weak sessionsModel, weak upNextForPrep] event, session in
            sessionsModel?.reload()
            peopleStore?.recordAttendees(event.attendees, owner: event.currentUser, session: session)
            briefCenter?.afterPrepare(event, session: session)
            Task { @MainActor in await upNextForPrep?.refresh() }
        }
        if isApp {
            startPeople(controller: controller, sessions: sessionsModel)
            // Up next follows calendar changes, wake, a new day and the minute tick, not only its page appearing (G11).
            let upNextModel = self.upNext
            peopleSubscriptions.append(controller.calendarWatcher.changes.sink { [weak upNextModel, weak controller] _ in
                guard controller?.running == false else { return }
                Task { @MainActor in await upNextModel?.refresh() }
            })
        }
    }

    /// The app only: People follows the folders and sessions, the Start-from-invite path records attendees, and once per launch the
    /// events the app mapped to sessions are asked of the calendar (it never asks for access: it reads only what is granted).
    private mutating func startPeople(controller: VerseController, sessions: HomeSessionsModel) {
        let store = people
        controller.meeting.onPreparedFromEvent = { [weak store] event, session in
            store?.recordAttendees(event.attendees, owner: event.currentUser, session: session)
        }
        store.refresh()
        peopleSubscriptions.append(sessions.$sessions.combineLatest(sessions.folders.$file)
            .receive(on: DispatchQueue.main)
            .sink { [weak store] _, _ in store?.refresh() })
        let calendar = CalendarSource()
        let eventMap = controller.eventSessions
        let useCalendar = { controller.meeting.settings.useCalendar }
        Task { @MainActor [weak store] in
            try? await Task.sleep(for: .seconds(8))
            guard useCalendar(), calendar.authorization() == .fullAccess else { return }
            await store?.backfill(eventSessions: eventMap.load(), lookup: { key in try? await calendar.event(id: MeetingEvent.eventID(fromLinkKey: key)) })
        }
    }
}

/// The home window: one glass sheet with a sidebar (`HomeNavigation`) and the page.
public struct HomeRoot: View {
    let context: HomeContext
    var a11yOverride: HomeA11yOverride?
    /// Render only: draws SwiftUI glass behind the veil, standing in for the behind-window sheet.
    var inWindowGlass = false
    @ObservedObject private var router: HomeRouter
    @ObservedObject private var settings: AppSettings
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init(context: HomeContext) {
        self.init(context: context, a11yOverride: nil, inWindowGlass: false)
    }

    init(context: HomeContext, a11yOverride: HomeA11yOverride?, inWindowGlass: Bool) {
        self.context = context
        self.a11yOverride = a11yOverride
        self.inWindowGlass = inWindowGlass
        router = context.router
        settings = context.settings
    }

    private var ink: VT.Window {
        VT.Window(dark: scheme == .dark,
                  increaseContrast: a11yOverride?.increaseContrast ?? (contrast == .increased),
                  reduceTransparency: a11yOverride?.reduceTransparency ?? reduceTransparency)
    }

    public var body: some View {
        let ink = ink
        let shape = RoundedRectangle(cornerRadius: VT.Radius.window, style: .continuous)
        ZStack(alignment: .topLeading) {
            HomeWindowVeil(ink: ink, opacity: settings.windowOpacity, inWindowGlass: inWindowGlass)
            HStack(spacing: 0) {
                HomeSidebar(context: context).frame(width: 220)
                if ink.increaseContrast {
                    Rectangle().fill(ink.separator).frame(width: 1).padding(.vertical, 16)
                }
                page
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            if inWindowGlass {
                // Render only: the offscreen window has no real traffic lights.
                HStack(spacing: 8) {
                    Circle().fill(Color(red: 1, green: 0.373, blue: 0.341))
                    Circle().fill(Color(red: 0.996, green: 0.737, blue: 0.18))
                    Circle().fill(Color(red: 0.157, green: 0.784, blue: 0.251))
                }
                .frame(width: 52, height: 12).padding(.leading, 20).padding(.top, 20)
            }
            shape.strokeBorder(ink.windowEdge, lineWidth: 1).allowsHitTesting(false)
        }
        .clipShape(shape)
        .ignoresSafeArea()
        .frame(minWidth: 900, minHeight: 600)
        .background { if !inWindowGlass { HomeWindowConfigurator(reduceTransparency: ink.reduceTransparency) } }
        .environment(\.homeInk, ink)
        .tint(VT.mint)
        .interfaceLocale()
    }

    @ViewBuilder private var page: some View {
        switch router.page {
        case .today:
            TodayPage(context: context)
        case .prepare:
            ConversationSetupView(model: context.conversation, upNext: context.upNext, meeting: context.controller, settings: settings,
                                  memory: SessionMemoryEnvironment(memory: context.memory, people: context.people, sessions: context.sessions,
                                                                   router: router, briefs: context.briefs))
        case .me:
            MePage(model: context.me, controller: context.controller, settings: settings, persona: context.persona)
        case .sessions:
            HomeSessionsPage(model: context.sessions, router: router, controller: context.controller, settings: settings,
                             memory: context.memory, people: context.people, briefs: context.briefs, persona: context.persona)
        case .people:
            PeoplePage(store: context.people, sessions: context.sessions, upNext: context.upNext, memory: context.memory,
                       router: router, settings: settings)
        case .practice:
            SimSetupView(sim: context.sim, meeting: context.controller, upNext: context.upNext, router: context.router)
        case .scripts:
            ScriptEditorView(controller: context.controller)
        case .settings:
            SettingsView(settings: settings, controller: context.controller, simSettings: context.simSettings)
        }
    }
}

// MARK: - Sidebar

/// No background of its own: it sits on the window glass.
private struct HomeSidebar: View {
    let context: HomeContext
    @ObservedObject private var router: HomeRouter
    @ObservedObject private var sessions: HomeSessionsModel
    @ObservedObject private var people: EntityStore
    @Environment(\.homeInk) private var ink
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(context: HomeContext) {
        self.context = context
        router = context.router
        sessions = context.sessions
        people = context.people
    }

    private var more: [HomeNavigation.Item] {
        // A page he is on has a row, however he came there.
        HomeNavigation.more(people: router.page == .people || HomeNavigation.hasPeople(people.file, folders: sessions.folders.file, sessions: sessions.sessions),
                            folders: !sessions.folders.folders.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            // The traffic lights sit in the top-left corner (the window moves them there).
            Color.clear.frame(height: 60)
            Group {
                ForEach(Array(HomeNavigation.main.enumerated()), id: \.element) { i, p in row(.page(p), key: i + 1) }
                moreRow.padding(.top, 10)
                if router.moreOpen {
                    ForEach(Array(more.enumerated()), id: \.element) { i, item in row(item, key: HomeNavigation.main.count + i + 1) }
                }
            }
            .padding(.horizontal, 10)
            // A page under More that opens from somewhere else shows where it is.
            .onChange(of: router.page, initial: true) { _, p in if more.contains(.page(p)) { router.moreOpen = true } }

            Spacer()
            SidebarCallControl(controller: context.controller, sim: context.sim, router: router)
                .padding(.horizontal, 20).padding(.bottom, 20)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var moreRow: some View {
        Button { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) { router.moreOpen.toggle() } } label: {
            HStack(spacing: 10) {
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).rotationEffect(.degrees(router.moreOpen ? 90 : 0)).frame(width: 20)
                Text("More", bundle: .module).font(VT.Font.callout)
                Spacer()
            }
            .foregroundStyle(ink.secondary)
            .padding(.horizontal, 10).frame(height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(router.moreOpen ? Text("Expanded", bundle: .module) : Text("Collapsed", bundle: .module))
        .accessibilityIdentifier("verse.home.more")
    }

    private func row(_ item: HomeNavigation.Item, key: Int) -> some View {
        let on = item == .page(HomeNavigation.lit(for: router.page))
        return Button {
            switch item {
            case .page(let p): router.page = p
            case .folders:
                sessions.setMode(.folders)
                router.page = .sessions
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: item.symbol).font(.system(size: 14, weight: .medium)).frame(width: 20)
                    .foregroundStyle(on ? ink.primary : ink.secondary)
                Text(verbatim: item.title).font(VT.Font.sidebar).foregroundStyle(ink.primary)
                Spacer()
                if item == .page(.sessions), !sessions.sessions.isEmpty {
                    Text(verbatim: "\(sessions.sessions.count)").font(VT.Font.caption).foregroundStyle(ink.tertiary).monospacedDigit()
                }
            }
            .padding(.horizontal, 10).frame(height: 32)
            .background(on ? ink.selection : .clear, in: RoundedRectangle(cornerRadius: VT.Radius.row, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(KeyEquivalent(Character("\(key)")), modifiers: .command)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// What the bottom of the sidebar says and offers. Idle it names what Start would start, from the same preview as the menu's Start
/// row and ⌥⌘V; it never says "Ready", because nothing before a call can prove that.
struct HomeCallStatus: Equatable {
    var label: String
    var detail: String
    /// The live dot; nil when nothing runs.
    var dot: Color?
    /// A call runs or is ending: Stop takes the place of Start.
    var inCall = false
    /// What Start would start; nil when it cannot start anything (a call or a practice interview runs).
    var start: StartRowPreview?

    @MainActor
    static func of(_ controller: VerseController, practising: Bool) -> HomeCallStatus {
        // While a call runs: the folder it records into, "Unprepared call" for an adhoc one (G12).
        if controller.running || controller.stopping {
            let run = HomeSession.title(forFolder: controller.runLabel)
            if controller.stopping { return HomeCallStatus(label: L10n.tr("Stopping"), detail: run, dot: VT.amber, inCall: true) }
            return HomeCallStatus(label: L10n.tr("Listening · \(run)"), detail: L10n.tr("Also stops with ⌥⌘V twice"), dot: VT.mint, inCall: true)
        }
        if practising { return HomeCallStatus(label: L10n.tr("Practice running"), detail: L10n.tr("Answer under the notch"), dot: VT.mint) }
        let preview = controller.startPreview()
        guard let session = preview.session else {
            return HomeCallStatus(label: L10n.tr("Unprepared call"), detail: L10n.tr("Without a prepared session"), start: preview)
        }
        // A session with no meeting to name it is listed by its folder: shown as the title it has in Sessions.
        let label = controller.pickerModel().label(of: session) ?? session
        return HomeCallStatus(label: label == session ? HomeSession.title(forFolder: session) : label, detail: L10n.tr("Prepared session"), start: preview)
    }
}

/// The bottom of the sidebar: the one place on every page that starts and stops a call.
private struct SidebarCallControl: View {
    @ObservedObject var controller: VerseController
    @ObservedObject var sim: SimController
    /// Publishes when a meeting enters or leaves the start window (its minute tick) and when he picks a session, so the line and the
    /// menu's Start row change together.
    @ObservedObject var selector: SessionSelector
    @ObservedObject var router: HomeRouter
    @ObservedObject var health: ReadinessModel
    /// The texts are built here, not looked up by the view, so a language change has to redraw them.
    @ObservedObject private var language = L10nState.shared

    init(controller: VerseController, sim: SimController, router: HomeRouter) {
        self.controller = controller
        self.sim = sim
        self.router = router
        health = controller.health
        selector = controller.selector
    }

    var body: some View {
        // Today has the problems with their buttons, and the lime Start: neither is there twice.
        let today = router.page == .today
        SidebarCallStatusView(status: .of(controller, practising: sim.running), stopping: controller.stopping,
                              problem: today ? nil : health.problems.first?.sentence, quietStart: today, showProblem: { router.page = .today },
                              startKey: controller.startHotKeyAvailable ? "⌥⌘V" : nil,
                              unpreparedKey: controller.startUnpreparedHotKeyAvailable ? "⌥⇧⌘V" : nil,
                              start: controller.startNow, startUnprepared: controller.startUnprepared) {
            Task { await controller.stop() }
        }
    }
}

struct SidebarCallStatusView: View {
    var status: HomeCallStatus
    var stopping = false
    /// What is in the way of the call; a click shows it on Today.
    var problem: String?
    /// The page has a lime action of its own.
    var quietStart = false
    var showProblem: () -> Void = {}
    /// The global keys, nil when another app holds them.
    var startKey: String?
    var unpreparedKey: String?
    var start: () -> Void = {}
    var startUnprepared: () -> Void = {}
    var stop: () -> Void = {}
    @Environment(\.homeInk) private var ink

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    if let dot = status.dot { Circle().fill(dot).frame(width: 7, height: 7).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1 } }
                    Text(verbatim: status.label).font(VT.Font.bodyEmph).foregroundStyle(ink.primary).lineLimit(2)
                }
                Text(verbatim: status.detail).font(VT.Font.caption).foregroundStyle(ink.tertiary).lineLimit(2)
            }
            .help(Text(verbatim: status.label))
            .accessibilityElement(children: .combine)
            if let problem { problemRow(problem) }
            if status.inCall {
                SidebarStopButton(stopping: stopping, action: stop)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Group {
                        if quietStart {
                            HomeButton("Start", symbol: "play.fill", action: start).help(Text(verbatim: startKey ?? ""))
                        } else {
                            HomePrimaryButton("Start", symbol: "play.fill", hint: startKey, action: start)
                        }
                    }
                    .disabled(status.start == nil)
                    .accessibilityIdentifier("verse.home.start")
                    if status.start?.showsUnpreparedRow == true { unpreparedRow }
                }
            }
        }
    }

    private func problemRow(_ sentence: String) -> some View {
        Button(action: showProblem) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10)).foregroundStyle(ink.warning).accessibilityHidden(true)
                Text(verbatim: sentence).font(VT.Font.caption).foregroundStyle(ink.secondary).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(HomePressStyle())
        .accessibilityHint(Text("Shows it on Today", bundle: .module))
        .accessibilityIdentifier("verse.home.problem")
    }

    /// A sudden call while Start names a session: the selection and the manual pick stay.
    private var unpreparedRow: some View {
        Button(action: startUnprepared) {
            Text("Start unprepared", bundle: .module).font(VT.Font.callout).foregroundStyle(ink.secondary).lineLimit(1)
                .frame(minHeight: 22).contentShape(Rectangle())
        }
        .buttonStyle(HomePressStyle())
        .help(Text(verbatim: unpreparedKey ?? ""))
        .accessibilityIdentifier("verse.home.startUnprepared")
    }
}

/// Stop, in the sidebar and on Today: a small neutral button while a session runs.
struct SidebarStopButton: View {
    var stopping: Bool
    var action: () -> Void
    @Environment(\.homeInk) private var ink

    var body: some View {
        Button {
            // Stop appears where Start was: the second click of a double click on Start must not end the call it began.
            if let e = NSApp.currentEvent, e.type == .leftMouseUp, e.clickCount > 1 { return }
            action()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "stop.fill").font(.system(size: 9, weight: .bold))
                Text(SessionStop.title(stopping: stopping)).font(VT.Font.bodyEmph)
            }
            .foregroundStyle(ink.primary)
            .padding(.horizontal, 12).frame(height: 28)
            .background(ink.selection, in: RoundedRectangle(cornerRadius: VT.Radius.control, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!SessionStop.canStop(running: true, stopping: stopping))
        .opacity(stopping ? 0.6 : 1)
        .accessibilityLabel(SessionStop.accessibilityLabel(stopping: stopping))
        .accessibilityIdentifier("verse.home.stop")
    }
}
