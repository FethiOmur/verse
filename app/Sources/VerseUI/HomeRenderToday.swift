import Foundation
import VerseAudio
import VerseMeet
import VerseTurns

extension HomeRender {
    /// Today in each of its states, over the everyday fixtures: invented meetings, a clock that stands at 13:20, and nothing of this Mac.
    @MainActor
    final class TodayFixtures {
        enum Kind: String, CaseIterable { case prepared, attention, notPrepared, preparing, running, nothing, first }

        let base: Fixtures
        let sessions: HomeSessionsModel

        init(_ kind: Kind, language: InterfaceLanguage? = nil) throws {
            base = try Fixtures(language: language, filled: false)
            let c = base.controller
            let defaults = UserDefaults(suiteName: base.root.appendingPathComponent("today").path) ?? .standard
            let meetingSettings = MeetingSettings(defaults: defaults)
            c.meeting = MeetingCoordinator(host: c, settings: meetingSettings)
            let now = HomeRenderSamples.date(daysAgo: 0, 13, 20)
            c.clock = { now }
            c.eventsAround = { _ in [] }
            c.routeFacts = { QuickStart.RouteFacts() }
            c.eventPrepare = { _, _ in
                try await Task.sleep(for: .seconds(3_600))       // the picture is taken while it works
                throw CancellationError()
            }
            base.settings.sessionPickManual = nil
            if kind == .first {
                let empty = base.root.appendingPathComponent("empty", isDirectory: true)
                try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
                c.sessionsRoot = empty
                c.refreshSessions()
                sessions = HomeSessionsModel(root: empty, defaults: defaults)
            } else {
                sessions = base.sessions
            }
            guard kind != .nothing, kind != .first else { return }

            func meeting(_ id: String, _ title: String, day: Int = 0, _ hour: Int, _ minute: Int, _ provider: MeetingProvider) -> MeetingEvent {
                let start = HomeRenderSamples.date(daysAgo: -day, hour, minute)
                return MeetingEvent(id: id, title: title, start: start, end: start.addingTimeInterval(45 * 60),
                                    attendees: [Attendee(name: "Dana Reyes", email: "dana@reyes.example"), Attendee(name: "Harriet Olm", email: "harriet@quillmere.example")],
                                    provider: provider)
            }
            let early = kind == .attention || kind == .notPrepared || kind == .preparing
            let next = meeting("next", early && kind != .attention ? "Pilot review with Fernhill Energy" : "Quillmere Health, offer talk", early ? 16 : 14, 0, .zoom)
            let events = [next, meeting("l1", "Harbor daily", 17, 30, .meet), meeting("l2", "Pricing with Corvo Studio", day: 1, 9, 0, .teams),
                          meeting("l3", "Ledger migration, second round with support and finance", day: 1, 11, 30, .zoom)]
            meetingSettings.useCalendar = true
            c.selectionEvents = { _ in kind == .running ? [] : kind == .preparing ? [next] : events }
            c.eventsAround = { _ in kind == .prepared ? [next] : [] }
            if kind == .prepared || kind == .attention {
                c.eventSessions.link(next, session: base.selectedSession)
                c.setCallType(.interview, of: base.selectedSession)
            }
            c.eventSessions.link(events[2], session: "corvo-studio-pricing")
            c.selector.reevaluate()
            switch kind {
            case .attention:
                c.health.update {
                    $0.hasKey = true
                    $0.answers = AnswersReport(route: .direct, answers: .off(.credit))
                    $0.systemAudio = .denied
                    $0.takenKeys = ["⌥⌘V"]
                }
            case .preparing:
                c.prepareNextMeeting()
            case .running:
                c.setRunningForPreview(true, session: base.sessions.root.appendingPathComponent(base.selectedSession), type: .interview)
                c.overlay.sessionStarting(lang: "en", session: base.selectedSession, app: nil, callType: .interview)
                c.overlay.apply(.metric(["type": "metric", "stage": "session_t0", "t": .number(1)]))
                c.overlay.apply(.brain(["type": "status", "state": "ready", "message": "", "api_route": "direct",
                                        "notes": .object(["title": "Quillmere Health", "answers": .number(18)])]))
            default: break
            }
        }

        func context() -> HomeContext {
            let router = HomeRouter()
            return base.context(router: router, sessions: sessions)
        }

        func cleanUp() { base.cleanUp() }
    }
}
