import Foundation

/// The two buttons of a notch prompt.
public enum PromptAction: Equatable, Sendable {
    /// "Start" / "Save" / "OK": the left, prominent button.
    case accept
    /// "Dismiss" / "Not now": the quiet button.
    case dismiss
}

/// A question under the notch with a prominent button and a quiet one. Pure value: the overlay draws it, the
/// `MeetingCoordinator` makes it and answers the buttons. It is not a runner event and no click is implied: nothing
/// happens until a button is pressed.
public struct MeetingPrompt: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// A call started (the meeting app's microphone is running): "Meeting detected · Start Verse?".
        case detected
        /// A calendar event with a video link starts soon: "Meeting in 4 min · Start Verse?".
        case upcoming
        /// A session ended with a `summary.md`: "Save summary to vault?".
        case saveSummary
        /// In a running prepared session without a sign of a call: "Talking in this room?" (`QuickStart.RoomOffer`).
        case roomRoute
        /// The summary was written (information; the button closes it).
        case saved
    }

    public var kind: Kind
    public var title: String
    public var subtitle: String
    public var acceptLabel: String
    /// nil: only the accept button (information).
    public var dismissLabel: String?
    /// Work in progress after the accept button: the accept button waits; the quiet one stays live and cancels the work. No
    /// start prompt sets it any more (a start never waits for a prep, owner decision 3).
    public var busy: Bool
    /// The island's layout of a start prompt (UI redesign spec 3.2, state 0): a small meta line ("Comet is using the
    /// microphone"), the meeting title, and one line of what Start will use. nil: the island shows `title` and
    /// `subtitle` as they are.
    public var eyebrow: String?
    public var headline: String?
    public var detailLine: String?

    public init(kind: Kind, title: String, subtitle: String, acceptLabel: String, dismissLabel: String? = nil, busy: Bool = false,
                eyebrow: String? = nil, headline: String? = nil, detailLine: String? = nil) {
        self.eyebrow = eyebrow
        self.headline = headline
        self.detailLine = detailLine
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.acceptLabel = acceptLabel
        self.dismissLabel = dismissLabel
        self.busy = busy
    }

    // MARK: start prompts

    /// How a start prompt names the session it will use.
    public enum SessionPlan: Equatable, Sendable {
        /// A session folder already exists for this meeting (a remembered one, or one named like the event).
        case prepared(String)
        /// None exists: Start begins an unprepared call at once (the background prep may make one for the next meeting; a
        /// start never waits for it).
        case unprepared
        /// No calendar event: Start uses the session chosen in the menu (nil: none is prepared yet).
        case selected(String?)

        var sessionName: String? {
            switch self {
            case .prepared(let name): return name
            case .selected(let name): return name
            case .unprepared: return nil
            }
        }
    }

    /// "Meeting detected · Start Verse?" with the calendar event and the session it will use underneath.
    public static func detected(appName: String, eventTitle: String?, plan: SessionPlan, questionCount: Int? = nil) -> MeetingPrompt {
        MeetingPrompt(kind: .detected, title: L10n.tr("Meeting detected · Start Verse?"),
                      subtitle: subtitle(app: appName, eventTitle: eventTitle, plan: plan),
                      acceptLabel: L10n.tr("Start"), dismissLabel: "Dismiss",
                      eyebrow: L10n.tr("\(appName) is using the microphone"), headline: eventTitle ?? L10n.tr("Meeting detected"),
                      detailLine: detailLine(plan: plan, questionCount: questionCount))
    }

    /// The same question ahead of a meeting that has not begun: ready before he joins.
    public static func upcoming(eventTitle: String, minutes: Int, plan: SessionPlan, questionCount: Int? = nil) -> MeetingPrompt {
        let when = minutes <= 0 ? L10n.tr("Meeting now") : L10n.tr("Meeting in \(minutes) min")
        return MeetingPrompt(kind: .upcoming, title: L10n.tr("\(when) · Start Verse?"),
                             subtitle: subtitle(app: nil, eventTitle: eventTitle, plan: plan),
                             acceptLabel: L10n.tr("Start"), dismissLabel: "Dismiss",
                             eyebrow: when, headline: eventTitle, detailLine: detailLine(plan: plan, questionCount: questionCount))
    }

    /// "Prepared · 14 questions" (or the session's name when the count is not known), "Unprepared call".
    private static func detailLine(plan: SessionPlan, questionCount: Int?) -> String {
        func prepared(_ name: String) -> String {
            if let n = questionCount { return L10n.tr("Prepared · \(n) questions") }
            return L10n.tr("Prepared · \(name)")
        }
        switch plan {
        case .prepared(let name): return prepared(name)
        case .unprepared: return L10n.tr("Unprepared call")
        case .selected(let name?): return prepared(name)
        case .selected(nil): return L10n.tr("No session prepared yet")
        }
    }

    private static func subtitle(app: String?, eventTitle: String?, plan: SessionPlan) -> String {
        let head = [eventTitle, app].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        let tail: String
        switch plan {
        case .prepared(let name): tail = L10n.tr("session \(name)")
        case .unprepared: tail = L10n.tr("unprepared call")
        case .selected(let name?): tail = L10n.tr("session \(name)")
        case .selected(nil): tail = L10n.tr("no session prepared yet")
        }
        return head.isEmpty ? tail : head + "\n" + tail
    }

    // MARK: room route

    public static var roomRoute: MeetingPrompt {
        MeetingPrompt(kind: .roomRoute, title: L10n.tr("Talking in this room?"),
                      subtitle: L10n.tr("No call found yet. Verse can listen through the microphone."),
                      acceptLabel: L10n.tr("Listen here"), dismissLabel: L10n.tr("Not now"))
    }

    // MARK: summary prompts

    public static func saveSummary(session: String, folder: String) -> MeetingPrompt {
        MeetingPrompt(kind: .saveSummary, title: L10n.tr("Save summary to vault?"),
                      subtitle: L10n.tr("\(session)\nWrites a new note to \(folder)"),
                      acceptLabel: L10n.tr("Save"), dismissLabel: L10n.tr("Not now"))
    }

    public static func saved(path: String) -> MeetingPrompt {
        MeetingPrompt(kind: .saved, title: L10n.tr("Summary saved"), subtitle: path, acceptLabel: L10n.tr("OK"))
    }

    public static func saveFailed(_ message: String) -> MeetingPrompt {
        MeetingPrompt(kind: .saved, title: L10n.tr("Summary not saved"), subtitle: message, acceptLabel: L10n.tr("OK"))
    }
}
