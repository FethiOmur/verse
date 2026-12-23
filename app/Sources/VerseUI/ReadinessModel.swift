import AppKit
import Combine
import SwiftUI
import VerseAudio
import VerseTurns

/// What the brain said last about where answers come from, and whether they do. There is none until a brain has named its route.
public struct AnswersReport: Equatable, Sendable {
    public enum Route: String, Sendable { case direct, proxy }
    public enum RouteReason: String, Sendable { case byChoice = "by_choice", proxyAuth = "proxy_auth", proxyFailed = "proxy_failed" }

    public var route: Route
    public var reason: RouteReason?
    /// The same value the start panel's line is made from.
    public var answers: Readiness.Answers

    public init(route: Route, reason: RouteReason? = nil, answers: Readiness.Answers = .on) {
        self.route = route
        self.reason = reason
        self.answers = answers
    }

    /// The report after one more message of the brain. `answers` is what the start panel says after the same message.
    static func next(_ last: AnswersReport?, after o: [String: JSONValue], answers: Readiness.Answers?) -> AnswersReport? {
        var report = last
        if let route = o[string: "api_route"].flatMap(Route.init(rawValue:)), o.type == "status" {
            report = AnswersReport(route: route, reason: o[string: "route_reason"].flatMap(RouteReason.init(rawValue:)), answers: last?.answers ?? .on)
        }
        if let answers { report?.answers = answers }
        return report
    }

    /// What is left of it when the call is over: a lost connection was about that moment, and a warm-up that never ended proved nothing.
    var afterCall: AnswersReport? { answers == .off(.connection) || answers == .warming ? nil : self }
}

/// What the checks are made from. nil or `unknown`: nobody has looked yet.
struct HealthFacts: Equatable, Sendable {
    var hasKey: Bool?
    var answers: AnswersReport?
    var microphone = PermissionStatus.unknown
    var systemAudio = PermissionStatus.unknown
    /// The start keys another app holds; nil before Verse has asked for them.
    var takenKeys: [String]?
    var dictationOn = false
    /// Accessibility is allowed.
    var accessibility: Bool?
}

/// The one thing he can do about a problem.
enum HealthAction: Equatable, Sendable {
    case openSettings, permission(String), accessibility, network, addCredit, retryKeys, dismissAnswers

    var title: String {
        switch self {
        case .openSettings: L10n.tr("Open Settings")
        case .permission, .accessibility: L10n.tr("Open System Settings")
        case .network: L10n.tr("Open Network Settings")
        case .addCredit: L10n.tr("Add credit")
        case .retryKeys: L10n.tr("Try again")
        case .dismissAnswers: L10n.tr("OK")
        }
    }
}

struct HealthCheck: Equatable, Identifiable, Sendable {
    enum Kind: String, CaseIterable, Sendable { case key, answers, microphone, systemAudio, hotKeys, accessibility }

    enum State: Equatable, Sendable {
        case fine
        /// Nobody knows yet, or it does not matter now: it is not shown.
        case unknown
        /// macOS asks for it when it is first needed.
        case later
        case problem
    }

    var kind: Kind
    var state: State
    /// One plain sentence; empty while there is nothing to say.
    var sentence = ""
    var action: HealthAction?
    var id: Kind { kind }
}

/// Is something in the way of the next call? The footer of the window, Today and the menu show its problems and nothing else: that all is
/// well cannot be proven before a call, so nothing here says it.
@MainActor
public final class ReadinessModel: ObservableObject {
    /// What has to be looked up: the key, the permissions. Never on the main thread, the key's look-up starts a process.
    struct Probe: Equatable, Sendable {
        var hasKey: Bool?
        var microphone = PermissionStatus.unknown
        var systemAudio = PermissionStatus.unknown
        var accessibility: Bool?

        static let live: @Sendable () -> Probe = {
            let permissions = SystemPermissions()
            return Probe(hasKey: KeychainStore.hasKey, microphone: permissions.status(.microphone), systemAudio: permissions.status(.audioCapture),
                         accessibility: AXIsProcessTrusted())
        }
    }

    @Published private(set) var facts = HealthFacts()
    private let probe: (@Sendable () -> Probe)?
    private let dictationOn: () -> Bool
    private var becameActive: AnyCancellable?
    private var looking: Task<Void, Never>?

    /// `probe` nil (tests, renders): nothing of this Mac is looked at.
    init(probe: (@Sendable () -> Probe)? = nil, dictationOn: @escaping () -> Bool = { false }) {
        self.probe = probe
        self.dictationOn = dictationOn
        guard probe != nil else { return }
        // He comes back from System Settings.
        becameActive = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { _ = self?.refresh() } }
    }

    var checks: [HealthCheck] { Self.checks(facts) }
    var problems: [HealthCheck] { checks.filter { $0.state == .problem } }

    /// Looks again. One look at a time.
    @discardableResult
    func refresh() -> Task<Void, Never>? {
        guard let probe else { return nil }
        if let looking { return looking }
        let task = Task { @MainActor [weak self] in
            let found = await Task.detached(priority: .utility) { probe() }.value
            guard let self else { return }
            looking = nil
            update {
                $0.hasKey = found.hasKey
                $0.microphone = found.microphone
                $0.systemAudio = found.systemAudio
                $0.accessibility = found.accessibility
                $0.dictationOn = self.dictationOn()
            }
        }
        looking = task
        return task
    }

    func update(_ change: (inout HealthFacts) -> Void) {
        var next = facts
        change(&next)
        if next != facts { facts = next }
    }

    /// The brain of a call said something; `answers` is what the start panel says now.
    func brainSaid(_ o: [String: JSONValue], answers: Readiness.Answers?) {
        update { $0.answers = AnswersReport.next($0.answers, after: o, answers: answers) }
    }

    func callEnded() { update { $0.answers = $0.answers?.afterCall } }

    /// The key was changed: what the old one ran into says nothing about it.
    func keyChanged() {
        update { $0.answers = nil }
        refresh()
    }

    // MARK: the checks

    /// All six, in the order they matter. Pure.
    static func checks(_ f: HealthFacts) -> [HealthCheck] {
        [key(f), answers(f), microphone(f), systemAudio(f), hotKeys(f), accessibility(f)]
    }

    private static func key(_ f: HealthFacts) -> HealthCheck {
        switch f.hasKey {
        case nil: HealthCheck(kind: .key, state: .unknown)
        case true?: HealthCheck(kind: .key, state: .fine)
        case false?: HealthCheck(kind: .key, state: .problem, sentence: L10n.tr("Verse needs your Claude key to answer."), action: .openSettings)
        }
    }

    private static func answers(_ f: HealthFacts) -> HealthCheck {
        // Without a key the check above says it all; with one, "no key" is an old story.
        guard let report = f.answers, f.hasKey != false, !(f.hasKey == true && report.answers == .off(.noKey)) else {
            return HealthCheck(kind: .answers, state: .unknown)
        }
        let part = Readiness.part(of: report.answers)
        if part.tone == .problem {
            let action: HealthAction = switch report.answers {
            case .off(.credit): .addCredit
            case .off(.connection): .network
            default: .openSettings
            }
            return HealthCheck(kind: .answers, state: .problem, sentence: part.text, action: action)
        }
        // Answers come, but not the way he set up: the words of the island's wing.
        let note: KeyNote? = switch report.reason {
        case .proxyAuth?: .proxySignedOut
        case .proxyFailed?: .proxyFailed
        case .byChoice?, nil: nil
        }
        if let note { return HealthCheck(kind: .answers, state: .problem, sentence: note.wing.text, action: .dismissAnswers) }
        return HealthCheck(kind: .answers, state: part.tone == .good ? .fine : .unknown, sentence: part.text)
    }

    private static func permission(_ kind: HealthCheck.Kind, _ status: PermissionStatus, denied: String, name: String) -> HealthCheck {
        switch status {
        case .granted: HealthCheck(kind: kind, state: .fine)
        case .unknown: HealthCheck(kind: kind, state: .unknown)
        case .notDetermined: HealthCheck(kind: kind, state: .later, sentence: L10n.tr("Asked at the first call"))
        case .denied: HealthCheck(kind: kind, state: .problem, sentence: denied, action: .permission(name))
        }
    }

    private static func microphone(_ f: HealthFacts) -> HealthCheck {
        permission(.microphone, f.microphone, denied: L10n.tr("Verse may not use the microphone, so it cannot hear you."), name: "microphone")
    }

    private static func systemAudio(_ f: HealthFacts) -> HealthCheck {
        permission(.systemAudio, f.systemAudio, denied: L10n.tr("Verse may not record system audio, so it cannot hear the others."), name: "audioCapture")
    }

    private static func hotKeys(_ f: HealthFacts) -> HealthCheck {
        guard let taken = f.takenKeys else { return HealthCheck(kind: .hotKeys, state: .unknown) }
        guard !taken.isEmpty else { return HealthCheck(kind: .hotKeys, state: .fine) }
        return HealthCheck(kind: .hotKeys, state: .problem, sentence: L10n.tr("Another app uses \(taken.joined(separator: ", ")). Start works from here and from the menu."),
                           action: .retryKeys)
    }

    private static func accessibility(_ f: HealthFacts) -> HealthCheck {
        guard f.dictationOn, let allowed = f.accessibility else { return HealthCheck(kind: .accessibility, state: .unknown) }
        return allowed ? HealthCheck(kind: .accessibility, state: .fine)
            : HealthCheck(kind: .accessibility, state: .problem, sentence: L10n.tr("Dictation cannot type: Verse needs the Accessibility permission."), action: .accessibility)
    }
}

extension VerseController {
    /// Does what a problem's button says. `openSettings`: how the caller shows the Settings page.
    public func perform(_ problem: HealthProblemRow, openSettings: () -> Void) { perform(problem.check.action, openSettings: openSettings) }

    func perform(_ action: HealthAction?, openSettings: () -> Void) {
        switch action {
        case .openSettings?: openSettings()
        case .permission(let name)?: SystemSettingsLink.open(permission: name)
        case .accessibility?: NSWorkspace.shared.open(SettingsDictationSection.accessibilityPane)
        case .network?: URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension").map { _ = NSWorkspace.shared.open($0) }
        case .addCredit?: URL(string: "https://console.anthropic.com/settings/billing").map { _ = NSWorkspace.shared.open($0) }
        case .retryKeys?: retryHotKeys()
        case .dismissAnswers?: health.update { $0.answers?.reason = nil }
        case nil: break
        }
    }

    /// The problems, for the menu (it lives in the app's own module).
    public var healthRows: [HealthProblemRow] { health.problems.map(HealthProblemRow.init) }
}

/// One problem as the menu shows it: the sentence; a click does its action.
public struct HealthProblemRow: Identifiable {
    let check: HealthCheck
    public var id: String { check.kind.rawValue }
    public var sentence: String { check.sentence }
    public var actionTitle: String { check.action?.title ?? "" }
}
