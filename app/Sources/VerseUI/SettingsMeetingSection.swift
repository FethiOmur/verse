import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VerseAudio

/// Settings for meeting detection and the summary-to-vault question: the Meetings group of the Settings page.
struct SettingsMeetingSection: View {
    @ObservedObject var meeting: MeetingCoordinator
    @ObservedObject private var settings: MeetingSettings
    /// Anytime calls: the profile toggle, the default call language and the room cards.
    @ObservedObject var app: AppSettings
    @Environment(\.homeInk) private var ink

    init(meeting: MeetingCoordinator, settings app: AppSettings) {
        self.meeting = meeting
        self.app = app
        _settings = ObservedObject(wrappedValue: meeting.settings)
    }

    var body: some View {
        HomeGroup {
            HomeToggleRow("Use my profile in every session",
                          detail: "Your identity card goes into every call. Your experience, projects and numbers go into interviews, never into a work call. Edit them on the Me page. Takes effect at the next Start.",
                          isOn: $app.useMeProfile)
            HomeRowDivider()
            HomeToggleRow("Use my general prep in unprepared interviews",
                          detail: "An unprepared call is a work call until you pick Interview. Your standing answers are loaded then.",
                          isOn: $app.useGeneralPrep)
            HomeRowDivider()
            HomeToggleRow("Learn from my calls", verbatimDetail: learnDetail, isOn: $app.learnFromCalls)
                .disabled(!personaConfigured)
            HomeRowDivider()
            HomeRow("Default call language",
                    detail: "Every Start listens and answers in it. Auto follows the language the call is in; pick one only when Auto gets it wrong.") {
                HomePopup(selection: $app.defaultCallLanguage,
                          options: AppSettings.callLanguages.map { HomeOption(verbatim: StartRoutes.languageName($0), $0) })
            }
            HomeRowDivider()
            HomeToggleRow("Automatic cards in room mode",
                          detail: "On: a card appears for a question the microphone hears. Off: only ⌥⌘↩ asks for one. Room mode is a call on speaker next to the Mac.",
                          isOn: $app.roomAutoCards)
            HomeRowDivider()
            HomeToggleRow("Follow my answer when I change the subject",
                          detail: "When you leave the card and talk about something else, Verse updates it to continue your line and strikes through the points you make. Takes effect at the next Start.",
                          isOn: $settings.followMyAnswer)
            HomeRowDivider()
            HomeToggleRow("Offer to start when a meeting is detected", isOn: $settings.detectMeetings)
            HomeRowDivider()
            HomeToggleRow("Use my calendar", verbatimDetail: meeting.calendarStatus, isOn: Binding(
                get: { settings.useCalendar },
                set: { on in
                    if on { Task { await meeting.requestCalendarAccess() } } else { settings.useCalendar = false }
                }))
            .disabled(!settings.detectMeetings)
            HomeRowDivider()
            HomeToggleRow("Prepare upcoming meetings automatically",
                          detail: "For each upcoming meeting without a session, Verse prepares one from the invite in the background, once, never during a call. Uses your Anthropic key.",
                          isOn: $settings.autoPrepare)
            .disabled(!settings.useCalendar)
            HomeRowDivider()
            HomeToggleRow("After a meeting, offer to save the summary to the vault", isOn: $settings.offerSummaryToVault)
            HomeRowDivider()
            HomeRow("Vault") {
                HomeValueField(verbatim: MeetingSettings.defaultVaultPath, text: $settings.vaultPath)
                HomeSecondaryButton("Choose…", action: chooseVault)
            }
            .disabled(!settings.offerSummaryToVault)
        }
        HomeFootnote("Detection only reads which meeting app (Comet, Brave, Chrome, Safari, Arc, Zoom, Teams) has its microphone on; no audio. Nothing starts without your click. A summary is written only after you press Save, as a new note in 000-Inbox/Verse of the vault.")
    }

    /// The persona needs `persona_dir` in the owner profile; without it the toggle stays as it is and nothing runs.
    private var personaConfigured: Bool { OwnerProfile.current.personaURL != nil }

    private var learnDetail: String {
        let base = L10n.tr("After each call, Verse adds what you said in your own words to your persona, and unprepared interviews answer from it. One request per call with your Anthropic key, usually $0.05–0.20. Never during a call.")
        return personaConfigured ? base : base + " " + L10n.tr("Off until a persona folder is set in the owner profile.")
    }

    private func chooseVault() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.allowsMultipleSelection = false
        p.prompt = L10n.tr("Choose")
        if p.runModal() == .OK, let u = p.url { settings.vaultPath = u.path }
    }
}

/// Settings > Testing's "Play as remote…" file picker.
public enum RemoteFilePicker {
    @MainActor
    public static func choose() -> URL? {
        NSApp.activate()
        let p = NSOpenPanel()
        p.title = L10n.tr("Play test file as remote")
        p.message = L10n.tr("The file plays as the other side of the call. Your microphone stays you.")
        p.allowedContentTypes = [.audio]
        p.allowsMultipleSelection = false
        return p.runModal() == .OK ? p.url : nil
    }
}

/// Settings for the answer keys of a call (earlier / newer answer, regenerate, bad): the keys, and any of them another app
/// holds in the running call.
struct SettingsEarlierAnswersSection: View {
    @ObservedObject var controller: VerseController

    var body: some View {
        HomeGroup {
            HomeRow("Answer keys", verbatimDetail: keysDetail) { EmptyView() }
        }
    }

    private var keysDetail: String {
        let base = L10n.tr("During a call: ⌥⌘→ newer answer, ⌥⌘R new answer to the same question, ⌥⌘↓ bad answer (again: clears the mark), ⌥⌘↑ your own prepared update, or the buttons beside Stop on the island. While a call runs, these keys go to Verse instead of other apps.")
        guard !controller.unavailableAnswerKeys.isEmpty else { return base }
        let taken = controller.unavailableAnswerKeys.joined(separator: ", ")
        return base + " " + L10n.tr("Taken by another app in this call: \(taken).")
    }
}
