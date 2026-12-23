import AppKit
import SwiftUI
import VerseTurns

/// Which tab of a session's detail is open. The last choice is remembered app-wide (`sessionsDetailTab`, spec 3.7).
enum SessionsDetailTab: String, Sendable {
    /// `summary` is the Debrief tab; the raw value is what is stored.
    case summary, answers, transcript, prep
}

extension SessionsDetailTab {
    /// Which tabs a session's detail offers, and the one that shows. The switch appears with two or more: the debrief, the answers, the transcript, and
    /// what was prepared. A practice run shows its report and no tabs. `stored` is the remembered choice.
    static func layout(hasSummary: Bool, hasAnswers: Bool = false, hasTranscript: Bool, hasPrep: Bool = false, hasReport: Bool,
                       stored: SessionsDetailTab) -> (tabs: [SessionsDetailTab], shown: SessionsDetailTab) {
        if hasReport { return ([], .summary) }
        let tabs = [(hasSummary, SessionsDetailTab.summary), (hasAnswers, .answers), (hasTranscript, .transcript), (hasPrep, .prep)].filter(\.0).map(\.1)
        return (tabs.count > 1 ? tabs : [], tabs.contains(stored) ? stored : tabs.first ?? .summary)
    }

    /// "Last time" has a place on the page: in the Prep tab, or on the page of a session that has nothing else yet.
    static func hasLastTime(hasSummary: Bool, hasTranscript: Bool, hasPrep: Bool) -> Bool {
        hasPrep || !hasSummary && !hasTranscript
    }

    var label: LocalizedStringKey {
        switch self {
        case .summary: "Debrief"
        case .answers: "Answers"
        case .transcript: "Transcript"
        case .prep: "Prep"
        }
    }
}

@MainActor
struct SessionsDetailTabStore {
    var defaults = Bundle.main.bundleIdentifier == AppSettings.suiteName ? UserDefaults.standard
        : UserDefaults(suiteName: AppSettings.suiteName) ?? .standard

    var tab: SessionsDetailTab {
        get { SessionsDetailTab(rawValue: defaults.string(forKey: "sessionsDetailTab") ?? "") ?? .summary }
        // The prep is a look back at one session: the next one opens on what was said.
        nonmutating set { if newValue != .prep { defaults.set(newValue.rawValue, forKey: "sessionsDetailTab") } }
    }
}

/// What the detail shows from the session's folder, read off the main thread.
private struct SessionDetailFiles: Sendable {
    var detail = HomeSessionDetail()
    var pack = PrepPack()
    var last: LastTime?
    /// "Continues from": what he picked (`CallFile.continuesFrom`), and the calls to pick from.
    var continuesFrom: String?
    var earlier: [String] = []

    static func load(_ session: HomeSession, owner: String) -> SessionDetailFiles {
        var f = SessionDetailFiles(detail: HomeSessionDetail.load(session))
        // An unprepared call holds a copy of the general prep: nothing in it was prepared for that call.
        guard session.kind != .practice, !session.unprepared else { return f }
        f.pack = PrepPack.load(session.dir)
        let root = session.dir.deletingLastPathComponent()
        f.last = LastTime.find(for: session.name, root: root, owner: owner)
        f.continuesFrom = CallFile.continuesFrom(in: session.dir)
        f.earlier = LastTime.choices(for: session.name, picked: f.continuesFrom, root: root)
        return f
    }
}

/// The Sessions page's detail: the title, one lime action, Ask and More; tabs when there is more than one thing to read; then the reading
/// plates (the debrief, the transcript, what was prepared, or a practice report).
struct HomeSessionDetailView: View {
    var session: HomeSession
    @ObservedObject var controller: VerseController
    @ObservedObject var settings: AppSettings
    /// Where Ask's citation chips ask the transcript to reveal a row (F2b passes the page's). Without one the view keeps its own.
    var jump: TranscriptJump?
    /// The Ask button (spec 2.2): `.hidden` for practice runs and prepared sessions, disabled with a hint while the call is recorded or
    /// when there is no transcript. `onAsk` opens the panel; the column is then 340 pt wide.
    var askAvailability: AskAvailability = .hidden
    var onAsk: () -> Void = {}
    /// Opens another session: the call that "Last time" was read from.
    var onOpen: ((String) -> Void)?
    /// The More menu's Move to Trash act on the selection (`HomeSessionsPage.performTrash`).
    var trash = SessionTrashControl()
    /// Verse's memory (memory spec 5.3): the people row, the brief before a prepared meeting and the brief a past meeting had. nil in
    /// tests and renders that do not need it.
    var memory: SessionMemoryEnvironment?
    /// The master persona: "Learn from this call" and the state of its last update. nil in tests and renders.
    var persona: PersonaService?
    /// Where the page asks this detail to be (a citation to the Summary, or to a transcript line that is gone), and the note then.
    var place: SessionDetailPlace?
    var note: String?
    @StateObject private var ownJump = TranscriptJump()
    @Environment(\.sessionsDetailRender) private var render
    /// nil until the files are read, so the plates do not flash their empty states.
    @State private var files: SessionDetailFiles?
    @State private var transcript: TranscriptDocument?
    @State private var answers: SessionAnswers?
    @State private var tab = SessionsDetailTabStore().tab
    @State private var done: Set<String> = []
    @State private var message: String?
    @State private var messageIsError = false
    @State private var contentHeight: CGFloat = .infinity
    @Environment(\.homeInk) private var ink
    private let checklist = HomeChecklistStore()

    private var activeJump: TranscriptJump { jump ?? ownJump }
    private var hasSummary: Bool { session.kind != .practice && session.summaryURL != nil }
    private var hasTranscript: Bool { session.kind != .practice && session.transcriptURL != nil }
    /// Known before the files are read, so the tabs do not come in late.
    private var hasPrep: Bool {
        session.kind != .practice && !session.unprepared
            && ["bank.jsonl", "facts.jsonl", "review.md"].contains { FileManager.default.fileExists(atPath: session.dir.appendingPathComponent($0).path) }
    }
    private var tabLayout: (tabs: [SessionsDetailTab], shown: SessionsDetailTab) {
        SessionsDetailTab.layout(hasSummary: hasSummary, hasAnswers: hasTranscript, hasTranscript: hasTranscript, hasPrep: hasPrep, hasReport: session.reportURL != nil,
                                 stored: render?.tab ?? tab)
    }

    private var meta: String {
        var parts = [session.unprepared ? L10n.tr("Unprepared · \(session.kindText)") : session.kind.label,
                     "\(HomeFormat.day(session.date)) \(session.date.formatted(HomeFormat.time))"]
        if session.spend > 0 { parts.append(L10n.tr("\(L10n.usd(session.spend)) spent")) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let (tabs, shown) = tabLayout
        VStack(alignment: .leading, spacing: 0) {
            header
            if let message { HomeNote(verbatim: message, isError: messageIsError).padding(.top, 8) }
            if let note { HomeNote(verbatim: note).padding(.top, 8).accessibilityIdentifier("verse.home.sessions.revealNote") }
            if let persona, session.kind != .practice { PersonaSessionNote(persona: persona, session: session) }
            if !tabs.isEmpty {
                HomeSegmented(tabs.map { (label: $0.label, value: $0) },
                              selection: Binding(get: { render?.tab ?? tab }, set: { tab = $0; SessionsDetailTabStore().tab = $0 }))
                    .padding(.top, 16)
            }
            plate(shown).padding(.top, tabs.isEmpty ? VT.Space.xl : VT.Space.m)
        }
        .padding(.leading, 20).padding(.trailing, 28).padding(.top, 26).padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: session.name) {
            done = checklist.done(session: session.name)
            let changes = FolderChanges.stream(session.dir)    // before the first read, so nothing falls between the two
            await loadFiles()
            if hasTranscript {
                let dir = session.dir, owner = settings.ownerName
                let read = await Task.detached {
                    let document = TranscriptDocument.load(sessionDir: dir, ownerName: owner)
                    return (document, SessionAnswers(document))
                }.value
                (transcript, answers) = read
            }
            // A prep that finishes, or a note that is imported again, while the page is open.
            for await _ in changes {
                try? await Task.sleep(for: .milliseconds(300))     // the files come one after another
                if Task.isCancelled { return }
                await loadFiles()
            }
        }
        // A citation chip in Ask asks for a row: the transcript is where it lives.
        .onReceive(activeJump.$serial.dropFirst()) { _ in
            guard hasTranscript else { return }
            tab = .transcript
        }
        // A citation of a summary, or of a line that is no longer in the transcript.
        .onChange(of: place) { _, p in
            guard let p else { return }
            if p.tab == .transcript ? hasTranscript : hasSummary { tab = p.tab }
        }
    }

    private func loadFiles() async {
        let session = session, owner = settings.ownerName
        files = await Task.detached { SessionDetailFiles.load(session, owner: owner) }.value
    }

    // MARK: header

    private var header: some View {
        HomeDetailHeader(title: session.title, meta: meta) {
            if let memory, session.kind != .practice {
                SessionPeopleRow(session: session, env: memory).padding(.top, 1)
            }
        } actions: {
            primaryAction
            if askAvailability != .hidden {
                HomeButton("Ask", symbol: "bubble.left.and.text.bubble.right", action: onAsk)
                    .disabled(!askAvailability.isAvailable)
                    .help(askHelp)
                    .accessibilityIdentifier("verse.home.sessions.ask")
            }
            moreMenu
        }
    }

    private var canStart: Bool { session.kind != .practice && !session.unprepared && controller.sessions.contains(session.name) }
    private var isNext: Bool { settings.sessionName == session.name }

    /// The one lime action: a held call is saved, a prepared one is chosen for Start.
    @ViewBuilder private var primaryAction: some View {
        if hasSummary {
            HomeButton("Save to vault", role: .primary, action: saveToVault).accessibilityIdentifier("verse.home.sessions.save")
        } else if canStart, isNext {
            Label { Text("Chosen for the next call", bundle: .module) } icon: { Image(systemName: "checkmark") }
                .font(VT.Font.control).foregroundStyle(ink.secondary).frame(height: 28).padding(.trailing, VT.Space.xs)
        } else if canStart {
            HomeButton("Use for the next call", role: .primary) { controller.selector.choose(session.name) }.disabled(controller.running)
                .accessibilityIdentifier("verse.home.sessions.useNext")
        }
    }

    private var moreMenu: some View {
        Menu {
            if hasSummary, canStart {
                Button { controller.selector.choose(session.name) } label: { Text("Use for the next call", bundle: .module) }
                    .disabled(controller.running || isNext)
            }
            if let files, showsContinues(files) { continuesMenu(files) }
            if let persona, session.kind != .practice {
                Button { learn(persona) } label: { Text("Learn from this call", bundle: .module) }
                    .disabled(!persona.canLearn(session: session.name))
            }
            Button { NSWorkspace.shared.activateFileViewerSelecting([session.dir]) } label: { Text("Show in Finder", bundle: .module) }
            Divider()
            Button(role: .destructive) { trash.action() } label: { Text("Move to Trash", bundle: .module) }
                .disabled(!trash.enabled).help(Text(verbatim: trash.help))
        } label: {
            Image(systemName: "ellipsis").accessibilityLabel(Text("More", bundle: .module))
        }
        .menuStyle(.button).buttonStyle(HomeButtonStyle()).menuIndicator(.hidden).focusEffectDisabled().fixedSize()
        .help(Text("More", bundle: .module))
        .accessibilityIdentifier("verse.home.sessions.more")
    }

    /// Only where a choice changes the page: there are earlier calls, and "Last time" has a place on it.
    private func showsContinues(_ files: SessionDetailFiles) -> Bool {
        session.kind != .practice && !session.unprepared && controller.recordingSessionName != session.name && !files.earlier.isEmpty
            && SessionsDetailTab.hasLastTime(hasSummary: hasSummary, hasTranscript: hasTranscript, hasPrep: hasPrep)
    }

    /// Which earlier call "Last time" shows. The name decides unless he picks one.
    private func continuesMenu(_ files: SessionDetailFiles) -> some View {
        Menu {
            Picker(selection: Binding(get: { files.continuesFrom }, set: { choose(previous: $0) })) {
                Text("Same name", bundle: .module).tag(String?.none)
                Text("Nothing", bundle: .module).tag(String?.some(""))
                ForEach(files.earlier, id: \.self) { name in
                    Text(verbatim: HomeSession.title(forFolder: name)).tag(String?.some(name))
                }
            } label: { EmptyView() }
            .pickerStyle(.inline).labelsHidden()
        } label: { Text("Continues from", bundle: .module) }
    }

    private func choose(previous name: String?) {
        guard CallFile.saveContinuesFrom(name, in: session.dir) else {
            message = L10n.tr("Could not save this choice.")
            messageIsError = true
            return
        }
        Task { await loadFiles() }
    }

    /// "Learn from this call": the result shows under the title (PersonaSessionNote); a refusal says why here.
    private func learn(_ persona: PersonaService) {
        guard let why = persona.learn(session: session.name) else { message = nil; return }
        messageIsError = false
        switch why {
        case .noOwnerSpeech, .noTranscript: message = L10n.tr("Nothing you said was recorded in this session.")
        case .notConfigured: message = L10n.tr("Learning from calls needs a persona folder in the owner profile.")
        default: message = L10n.tr("Verse does not learn from this session.")
        }
    }

    private var askHelp: Text {
        switch askAvailability {
        case .recording: Text("Available when the call ends", bundle: .module)
        case .noTranscript: Text("This session has no transcript to ask about", bundle: .module)
        default: Text("Ask this meeting", bundle: .module)
        }
    }

    @ViewBuilder private func plate(_ shown: SessionsDetailTab) -> some View {
        if let report = session.reportURL {
            HomeGroup(plate: true) {
                HomeReportView(url: report, ink: ink)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .clipShape(RoundedRectangle(cornerRadius: VT.Radius.group, style: .continuous))
        } else if shown == .answers {
            if let answers {
                SessionAnswersView(answers: answers)
            } else {
                HomeGroup(plate: true) { Color.clear }.frame(maxHeight: .infinity)
            }
        } else if shown == .transcript {
            if let transcript {
                TranscriptView(document: transcript, title: session.title,
                               meta: TranscriptDocument.metaLine(date: session.date, kind: session.kindText, turns: transcript.rows.count),
                               jump: activeJump)
            } else {
                HomeGroup(plate: true) { Color.clear }.frame(maxHeight: .infinity)
            }
        } else if let files {
            if shown == .prep || !hasSummary { prepared(files) } else { debrief(files.detail) }
        } else {
            HomeGroup(plate: true) { Color.clear }.frame(maxHeight: .infinity)
        }
    }

    /// Before the call, and in the Prep tab after it: last time, the brief, then what was prepared.
    private func prepared(_ files: SessionDetailFiles) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let last = files.last {
                    LastTimeView(last: last, onOpen: onOpen.map { open in { open(last.session) } })
                }
                if SessionBriefPlacement.showsPlate(session), let memory {
                    SessionBriefPlate(session: session, ownerName: settings.ownerName, env: memory)
                }
                PrepPackView(pack: files.pack)
                if files.pack.isEmpty {
                    HomeGroup(plate: true) {
                        if session.unprepared || session.kind == .practice {
                            HomeEmptyState(symbol: "text.page", title: "Nothing here", text: "Nothing was written for this session.")
                        } else {
                            HomeEmptyState(symbol: "text.page", title: "Nothing prepared", text: "This session has no questions and no facts yet.")
                        }
                    }
                }
            }
        }
        // The plates have their own round corners; the last one ends inside the window.
        .clipShape(RoundedRectangle(cornerRadius: VT.Radius.group, style: .continuous))
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func debrief(_ detail: HomeSessionDetail) -> some View {
        HomeGroup(plate: true) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) { content(detail) }
                    .frame(maxWidth: HomeReading.width, alignment: .leading).padding(20).frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            .frame(maxHeight: contentHeight)
        }
    }

    @ViewBuilder private func content(_ detail: HomeSessionDetail) -> some View {
        // Metrics are counters of the live engine, not something that was said.
        let sections = detail.sections.filter { $0.title != "Metrics" }
        if sections.isEmpty {
            HomeEmptyState(symbol: "text.page", title: "Nothing here", text: "Nothing was written for this session.")
        }
        ForEach(sections.filter(\.parts.isEmpty)) { section in
            Text(Self.heading(section.title)).font(VT.Font.title).foregroundStyle(ink.primary).padding(.top, section.id == sections.first?.id ? 0 : 4)
                .accessibilityAddTraits(.isHeader)
            items(of: section)
        }
        ForEach(sections.filter { !$0.parts.isEmpty }) { earlierRun($0) }
        // The brief this meeting had, collapsed (memory spec 5.3).
        if let memory, SessionBriefPlacement.showsDisclosure(session) {
            SessionBriefDisclosure(session: session, ownerName: settings.ownerName, env: memory)
        }
    }

    @ViewBuilder private func items(of section: HomeSessionDetail.Section) -> some View {
        if section.title == "Actions", !section.isParagraph {
            HomeCappedList(section.items, cap: 8) { followRow($0) }
        } else {
            HomeCappedList(section.items, cap: section.isParagraph ? .max - 1 : 8) { line($0) }
        }
    }

    /// The call was started more than once: what the start before the newest one left.
    @ViewBuilder private func earlierRun(_ run: HomeSessionDetail.Section) -> some View {
        HomeRowDivider(inset: 0).padding(.top, 6)
        Text(run.earlierRunDate.map { L10n.tr("Earlier in this session · \(HomeFormat.day($0)) \($0.formatted(HomeFormat.time))") } ?? run.title)
            .font(VT.Font.title).foregroundStyle(ink.primary).accessibilityAddTraits(.isHeader)
        ForEach(run.parts) { part in
            if part.title != "Summary" {
                Text(Self.heading(part.title)).font(VT.Font.sectionLabel).foregroundStyle(ink.secondary).accessibilityAddTraits(.isHeader)
            }
            items(of: part)
        }
    }

    private func line(_ text: String) -> some View {
        Text(verbatim: text).font(VT.Font.body).foregroundStyle(ink.primary).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
    }

    private static func heading(_ s: String) -> String {
        switch s {
        case "Summary": L10n.tr("Summary")
        case "Decisions": L10n.tr("Decisions")
        case "Actions": L10n.tr("Follow up")
        case "Open questions": L10n.tr("Still open")
        case "Conflicts with the fact sheet": L10n.tr("Different from your notes")
        default: s
        }
    }

    private func followRow(_ item: String) -> some View {
        let on = done.contains(item)
        return Button {
            if on { done.remove(item) } else { done.insert(item) }
            checklist.set(item, done: !on, session: session.name)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                ZStack {
                    Circle().strokeBorder(on ? ink.primary : ink.tertiary, lineWidth: 1.3)
                    if on { Image(systemName: "checkmark").font(.system(size: 8, weight: .bold)).foregroundStyle(ink.primary) }
                }
                .frame(width: 15, height: 15).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 2 }
                Text(item).font(VT.Font.body).foregroundStyle(on ? ink.secondary : ink.primary)
                    .strikethrough(on, color: ink.secondary).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func saveToVault() {
        guard let summary = session.summaryURL else { return }
        let writer = VaultSummaryWriter(vaultRoot: controller.meeting.settings.vaultURL)
        do {
            let url = try writer.write(summaryAt: summary, title: session.title, date: session.date)
            message = L10n.tr("Saved to \((url.path as NSString).abbreviatingWithTildeInPath)")
            messageIsError = false
        } catch {
            message = "\(error)"
            messageIsError = true
        }
    }
}

// MARK: - Memory in the detail (memory spec 5.3)

/// What a session's detail and Up next need to show people and briefs. References, so a change anywhere redraws the views that watch.
struct SessionMemoryEnvironment {
    let memory: MemoryService
    let people: EntityStore
    let sessions: HomeSessionsModel
    let router: HomeRouter
    let briefs: AutoBriefCenter
}

/// "Making the brief…": one quiet line that breathes like Ask's Thinking line (1.1 s per half cycle); still under Reduce Motion.
struct BriefMakingLine: View {
    var animated: Bool
    @Environment(\.homeInk) private var ink
    @State private var dim = false

    var body: some View {
        Text("Making the brief…", bundle: .module).font(VT.Font.body).foregroundStyle(ink.secondary)
            .opacity(animated && dim ? 0.45 : 1)
            .onAppear {
                guard animated else { return }
                withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { dim = true }
            }
            .accessibilityElement(children: .combine)
    }
}

/// The session's people under its meta line: plain text links to their pages, and "Add person…" to link one by hand or take one out.
struct SessionPeopleRow: View {
    var session: HomeSession
    var env: SessionMemoryEnvironment
    @ObservedObject private var people: EntityStore
    @ObservedObject private var sessions: HomeSessionsModel
    @Environment(\.homeInk) private var ink
    @State private var adding = false

    init(session: HomeSession, env: SessionMemoryEnvironment) {
        self.session = session
        self.env = env
        _people = ObservedObject(wrappedValue: env.people)
        _sessions = ObservedObject(wrappedValue: env.sessions)
    }

    private var entities: [MemoryEntity] { people.entities(of: session.name, folders: sessions.folders.file) }

    var body: some View {
        AskFlow(space: 6, lineSpacing: 2, uniformSpace: true) {
            ForEach(Array(entities.enumerated()), id: \.element.id) { i, e in
                HStack(spacing: 6) {
                    PersonLink(name: e.name) { env.router.showEntity(e.id) }
                    if i < entities.count - 1 { Text(verbatim: "·").font(VT.Font.callout).foregroundStyle(ink.tertiary) }
                }
            }
            Button { adding = true } label: {
                Text("Add person…", bundle: .module).font(VT.Font.caption).foregroundStyle(ink.tertiary).frame(height: 18)
            }
            .buttonStyle(.plain)
            .popover(isPresented: $adding, arrowEdge: .bottom) {
                SessionPeoplePicker(session: session.name, env: env)
            }
            .accessibilityIdentifier("verse.home.sessions.addPerson")
        }
        .accessibilityElement(children: .contain)
    }
}

/// A name that is a link: secondary text, underlined while the pointer is on it.
private struct PersonLink: View {
    var name: String
    var action: () -> Void
    @Environment(\.homeInk) private var ink
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(verbatim: name).font(VT.Font.callout).foregroundStyle(hover ? ink.primary : ink.secondary).underline(hover)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(AskMotion.tint, value: hover)
    }
}

/// The popover of "Add person…": every person and company, the ones in this meeting ticked. A click links or unlinks.
private struct SessionPeoplePicker: View {
    var session: String
    var env: SessionMemoryEnvironment
    @ObservedObject private var people: EntityStore
    @ObservedObject private var sessions: HomeSessionsModel
    @Environment(\.homeInk) private var ink
    @State private var query = ""
    /// What the last link or unlink said when it failed; cleared by the next one that works, or by the close button.
    @State private var actionError: EntityError?

    init(session: String, env: SessionMemoryEnvironment) {
        self.session = session
        self.env = env
        _people = ObservedObject(wrappedValue: env.people)
        _sessions = ObservedObject(wrappedValue: env.sessions)
    }

    private var members: Set<String> { Set(people.entities(of: session, folders: sessions.folders.file).map(\.id)) }

    private var candidates: [MemoryEntity] {
        let q = TextFold.fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
        let inside = members
        return people.file.entities.filter { !$0.hidden && (q.isEmpty || $0.foldedNames.contains { $0.contains(q) }) }
            .sorted { a, b in
                let ia = inside.contains(a.id), ib = inside.contains(b.id)
                if ia != ib { return ia }
                if a.kind != b.kind { return a.kind == .person }
                return TextFold.fold(a.name) < TextFold.fold(b.name)
            }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 11, weight: .medium)).foregroundStyle(ink.tertiary)
                TextField("", text: $query, prompt: Text("Search people and companies", bundle: .module).foregroundStyle(ink.tertiary))
                    .textFieldStyle(.plain).font(VT.Font.body)
            }
            .padding(.horizontal, 9).frame(height: 28)
            .background(ink.fill, in: RoundedRectangle(cornerRadius: VT.Radius.control, style: .continuous))
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(candidates) { e in row(e) }
                    if candidates.isEmpty {
                        Text("Nobody matches.", bundle: .module).font(VT.Font.caption).foregroundStyle(ink.tertiary).padding(10)
                    }
                }
            }
            .frame(maxHeight: 240)
            if let actionError {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    HomeNote(verbatim: actionError.message, isError: true)
                    Spacer(minLength: 0)
                    Button { self.actionError = nil } label: {
                        Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(ink.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Dismiss", bundle: .module))
                }
            }
        }
        .padding(12).frame(width: 320)
    }

    private func row(_ e: MemoryEntity) -> some View {
        let inside = members.contains(e.id)
        return Button {
            actionError = inside ? people.unlink(session, from: e.id) : people.link(session, to: e.id)
        } label: {
            HStack(spacing: 8) {
                Text(verbatim: e.name).font(.system(size: 13, weight: .medium)).foregroundStyle(ink.primary).lineLimit(1)
                Text(e.kind == .person ? "Person" : "Company", bundle: .module).font(VT.Font.caption).foregroundStyle(ink.tertiary)
                Spacer(minLength: 6)
                Image(systemName: inside ? "checkmark" : "plus").font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(inside ? ink.primary : ink.tertiary)
            }
            .padding(.horizontal, 8).frame(height: 32).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(inside ? .isSelected : [])
    }
}

/// What a session's detail shows about its brief (memory spec 5.3), apart from the views.
enum SessionBriefPlacement {
    /// The plate above the prepared card is for a session that was not held; a held one keeps its brief in the Summary tab's disclosure.
    static func showsPlate(_ s: HomeSession) -> Bool { s.kind == .prepared && !EntityResolver.wasHeld(s) }

    static func showsDisclosure(_ s: HomeSession) -> Bool { s.kind != .practice && EntityResolver.wasHeld(s) }

    /// The session's own `brief.json`, else the latest brief of its primary entity.
    static func brief(for session: HomeSession, entity: MemoryEntity?, paths: MemoryPaths) -> BriefFile? {
        BriefStore.load(sessionDir: session.dir) ?? entity.flatMap { BriefStore.load(entity: $0.id, paths: paths) }
    }

    /// The primary entity of the session and its past meetings (held, newest first, without the session itself).
    static func about(_ session: HomeSession, file: PeopleFile, folders: FoldersFile, sessions: [HomeSession]) -> (entity: MemoryEntity, past: [HomeSession])? {
        guard let e = BriefPlanning.primaryEntity(of: session.name, file: file, folders: folders, sessions: sessions) else { return nil }
        return (e, EntityResolver.pastSessions(of: e.id, excluding: session.name, file: file, folders: folders, sessions: sessions))
    }

    /// `hidden` (no plate) without a past meeting; "You've met Marta 3 times. Make a brief?" without a brief; Update when stale.
    static func state(past: [HomeSession], brief: BriefFile?, making: Bool, failure: ChatFailure?) -> PeopleModel.BriefState {
        PeopleModel.briefState(past: past, brief: brief, making: making, failure: failure)
    }
}

/// "Before this meeting": the brief of a prepared session, above its prepared card (memory spec 5.3).
struct SessionBriefPlate: View {
    var session: HomeSession
    var ownerName: String
    var env: SessionMemoryEnvironment
    @ObservedObject private var people: EntityStore
    @ObservedObject private var sessions: HomeSessionsModel
    @ObservedObject private var memory: MemoryService
    @ObservedObject private var briefs: AutoBriefCenter
    @Environment(\.homeInk) private var ink
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var brief: BriefFile?
    @State private var animated = false

    init(session: HomeSession, ownerName: String, env: SessionMemoryEnvironment) {
        self.session = session
        self.ownerName = ownerName
        self.env = env
        _people = ObservedObject(wrappedValue: env.people)
        _sessions = ObservedObject(wrappedValue: env.sessions)
        _memory = ObservedObject(wrappedValue: env.memory)
        _briefs = ObservedObject(wrappedValue: env.briefs)
    }

    private var about: (entity: MemoryEntity, past: [HomeSession])? {
        SessionBriefPlacement.about(session, file: people.file, folders: sessions.folders.file, sessions: sessions.sessions)
    }

    private var entity: MemoryEntity? { about?.entity }
    private var past: [HomeSession] { about?.past ?? [] }

    private var making: Bool {
        briefs.making.contains(session.name) || (entity.map { memory.briefsInFlight.contains($0.id) } ?? false)
    }

    private var state: PeopleModel.BriefState {
        SessionBriefPlacement.state(past: past, brief: brief, making: making, failure: briefs.failures[session.name])
    }

    var body: some View {
        let state = state
        Group {
            if state != .hidden, let entity {
                EntityPlate(title: "Before this meeting", caption: caption(state)) {
                    stateBody(state, entity: entity)
                }
                .accessibilityIdentifier("verse.home.sessions.briefPlate")
            }
        }
        .task(id: session.name) { reload() }
        .onChange(of: memory.briefsInFlight) { old, new in
            reload()
            if !old.isEmpty, new.isEmpty, brief != nil { animated = true }
        }
        .onChange(of: briefs.making) { _, _ in reload() }
    }

    private func reload() {
        brief = SessionBriefPlacement.brief(for: session, entity: entity, paths: memory.paths)
    }

    private func caption(_ state: PeopleModel.BriefState) -> String? {
        switch state {
        case .ready(let b), .stale(let b, _):
            var parts = [L10n.tr("Made \(PeopleModel.date(b.madeAt))"), AskModel.displayName(forModelID: b.model)]
            if b.costUSD > 0 { parts.append(L10n.usd(b.costUSD)) }
            return parts.joined(separator: " · ")
        default:
            return nil
        }
    }

    @ViewBuilder private func stateBody(_ state: PeopleModel.BriefState, entity: MemoryEntity) -> some View {
        switch state {
        case .hidden:
            EmptyView()
        case .none(let n):
            HStack(spacing: 12) {
                Text(verbatim: metText(n, entity: entity)).font(VT.Font.body).foregroundStyle(ink.secondary)
                Spacer(minLength: 8)
                HomeSecondaryButton("Make brief") { make() }.accessibilityIdentifier("verse.home.sessions.makeBrief")
            }
        case .making:
            HStack(spacing: 14) {
                BriefMakingLine(animated: !reduceMotion)
                Spacer(minLength: 8)
                HomeSecondaryButton("Cancel") { memory.cancelBrief(entity: entity.id) }
            }
        case .failed(let f):
            VStack(alignment: .leading, spacing: 10) {
                HomeNote(verbatim: L10n.tr("The brief could not be made: \(PeopleModel.failureText(f))"), isError: true)
                HomeSecondaryButton("Retry") { retry() }.accessibilityIdentifier("verse.home.sessions.retryBrief")
            }
        case .ready(let b):
            briefView(b)
        case .stale(let b, let newest):
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Text("Made before your \(PeopleModel.date(newest.date)) meeting.", bundle: .module).font(VT.Font.callout).foregroundStyle(ink.secondary)
                    Spacer(minLength: 8)
                    HomeSecondaryButton("Update") { make() }.accessibilityIdentifier("verse.home.sessions.updateBrief")
                }
                briefView(b)
            }
        }
    }

    /// "You've met Marta 3 times. Make a brief?"
    private func metText(_ n: Int, entity: MemoryEntity) -> String {
        let who = PeopleModel.shortName(entity)
        return n == 1 ? L10n.tr("You've met \(who) once. Make a brief?") : L10n.tr("You've met \(who) \(n) times. Make a brief?")
    }

    private func briefView(_ b: BriefFile) -> some View {
        var view = BriefView(brief: b, ownerName: ownerName, availableSessions: Set(sessions.sessions.map(\.name))) { cite in
            env.router.showSession(cite.session, reveal: EntityPageView.reveal(for: cite))
        }
        view.animated = animated
        return view
    }

    private func make() {
        guard let request = BriefPlanning.request(forSession: session.name, file: people.file, folders: sessions.folders.file,
                                                  sessions: sessions.sessions, sessionsRoot: sessions.root) else { return }
        briefs.clearFailure(session: session.name)
        Task { @MainActor in
            if case .success = await briefs.run(request, session: session.name) { animated = true }
            reload()
        }
    }

    private func retry() {
        briefs.clearFailure(session: session.name)
        briefs.retry(session: session.name)
    }
}

/// "Your brief before this meeting": collapsed at the end of a past meeting's Summary tab (memory spec 5.3). Open or closed is kept in
/// view state only.
struct SessionBriefDisclosure: View {
    var session: HomeSession
    var ownerName: String
    var env: SessionMemoryEnvironment
    @Environment(\.homeInk) private var ink
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var brief: BriefFile?
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let brief {
                Button {
                    withAnimation(reduceMotion ? AskMotion.crossfade : AskMotion.tint) { open.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).foregroundStyle(ink.tertiary)
                            .rotationEffect(.degrees(open && !reduceMotion ? 90 : 0))
                        Text("Your brief before this meeting", bundle: .module).font(.system(size: 12, weight: .semibold)).foregroundStyle(ink.secondary)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isButton)
                .accessibilityValue(Text(open ? "Expanded" : "Collapsed", bundle: .module))
                .accessibilityIdentifier("verse.home.sessions.pastBrief")
                if open {
                    BriefView(brief: brief, ownerName: ownerName, availableSessions: Set(env.sessions.sessions.map(\.name))) { cite in
                        env.router.showSession(cite.session, reveal: EntityPageView.reveal(for: cite))
                    }
                    .transition(.opacity)
                }
            }
        }
        .padding(.top, brief == nil ? 0 : 6)
        .task(id: session.name) { brief = BriefStore.load(sessionDir: session.dir) }
    }
}

// MARK: - Persona

/// Under a session's title: the persona is learning from it, will after the call, or what its last update did.
struct PersonaSessionNote: View {
    @ObservedObject var persona: PersonaService
    var session: HomeSession

    var body: some View {
        if let text {
            HomeNote(verbatim: text, isError: persona.last?.session == session.name && persona.last?.state == .failed && persona.active != session.name)
                .padding(.top, 8)
                .accessibilityIdentifier("verse.home.sessions.persona")
        }
    }

    private var text: String? {
        if persona.active == session.name { return L10n.tr("Learning from this call…") }
        if persona.pending.contains(where: { $0.session == session.name }) { return L10n.tr("Verse learns from this call when nothing else runs.") }
        if let last = persona.last, last.session == session.name { return last.text(title: session.title) }
        return nil
    }
}
