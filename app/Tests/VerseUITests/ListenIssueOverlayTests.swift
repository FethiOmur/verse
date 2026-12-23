import Foundation
import VerseAudio
import VerseTurns
@testable import VerseUI
import XCTest

/// Review H5/H8: a channel whose capture or recognizer died mid-call shows on the overlay; a recovery that works shows a brief
/// "reconnected" notice (there was a gap in the transcript) that goes by itself and gives way to a card.
final class ListenIssueOverlayTests: XCTestCase {
    private func running() -> OverlayReducer {
        var r = OverlayReducer()
        r.apply(.metric(["type": .string("metric"), "stage": .string("session_t0"), "turn_id": .string("")]), now: 0)
        return r
    }

    func testCaptureFailureShowsAndItsRecoveryClearsIt() {
        var r = running()
        r.apply(.issue(code: "capture_failed", message: "audio capture on your microphone channel stopped"), now: 1)
        XCTAssertEqual(shown(r), "Verse cannot hear your microphone. \(advice)")
        XCTAssertEqual(r.state.status?.shortTitle, "Mic stopped")
        r.apply(.issue(code: "capture_recovered", message: "restarted"), now: 2)
        XCTAssertEqual(r.state.status, .reconnected([.audio]), "the failure panel goes; the notice says it came back")
        r.tick(now: 2 + r.config.noticeDuration)
        XCTAssertNil(r.state.status)
    }

    func testSpeechFailureStaysAndRecoveredIssuesOnlyNotify() {
        var r = running()
        r.apply(.issue(code: "speech_recovered", message: "Nemotron failed; Apple took over"), now: 1)
        r.apply(.issue(code: "capture_recovered", message: "restarted"), now: 1)
        XCTAssertEqual(r.state.status, .reconnected([.transcription, .audio]), "two recoveries at once: one notice")
        r.tick(now: 1 + r.config.noticeDuration)
        XCTAssertNil(r.state.status, "a channel that works again needs nothing on screen once the notice went")
        r.apply(.issue(code: "speech_failed", message: "speech recognition on the meeting audio channel failed"), now: 2)
        XCTAssertEqual(shown(r), "The other side is no longer transcribed. \(advice)")
        r.apply(.issue(code: "capture_recovered", message: "restarted"), now: 3)
        XCTAssertEqual(shown(r), "The other side is no longer transcribed. \(advice)",
                       "a capture recovery does not hide a recognizer that is still dead")
    }

    // MARK: per channel (the issue text names the channel: `ListenError.description`)

    private func issue(_ e: ListenError) -> RunnerEvent { .issue(code: e.code, message: e.description) }

    /// The issue's own `channel` field decides the channel; the text is read only when the field is absent. Here the second
    /// failure's text names no channel and the recovery's text names none either: only the field tells them apart.
    func testTheIssuesChannelFieldIsUsedBeforeTheText() {
        var r = running()
        r.apply(.issue(code: "capture_failed", message: "meeting audio stopped", channel: .remote), now: 1)
        r.apply(.issue(code: "capture_failed", message: "input device gone", channel: .me), now: 2)
        r.apply(.issue(code: "capture_recovered", message: "default input device changed", channel: .me), now: 3)
        XCTAssertEqual(shown(r), "Verse cannot hear the meeting. \(advice)", "the microphone came back; the meeting audio is still down")
        r.apply(.issue(code: "capture_recovered", message: "restarted", channel: .remote), now: 4)
        XCTAssertEqual(r.state.status, .reconnected([.meetingAudio]))
    }

    /// A field that disagrees with the text wins (the text may quote a reason that names the other channel).
    func testTheFieldWinsOverAChannelNamedInTheText() {
        var r = running()
        r.apply(.issue(code: "capture_failed", message: "stopped after the meeting audio channel changed device", channel: .me), now: 1)
        r.apply(.issue(code: "capture_failed", message: ListenError.captureFailed(.remote, "x").description), now: 2)
        r.apply(.issue(code: "capture_recovered", message: "back", channel: .me), now: 3)
        XCTAssertEqual(shown(r), "Verse cannot hear the meeting. \(advice)", "no field: the text's channel (remote) is used")
    }

    private let advice = "If it does not come back, stop and start again."
    private let noMic = "Verse cannot hear your microphone."
    private let noMeeting = "Verse cannot hear the meeting."

    private func shown(_ r: OverlayReducer) -> String? {
        if case .error(let m, _)? = r.state.status { return m }
        return nil
    }

    /// Both captures down: the meeting channel coming back leaves the microphone's panel up, and the panel names only the
    /// microphone from then on.
    func testOneChannelRecoveringKeepsTheOtherChannelsFailure() {
        var r = running()
        r.apply(issue(.captureFailed(.remote, "output device gone")), now: 1)
        r.apply(issue(.captureFailed(.me, "no input device")), now: 2)
        r.apply(issue(.captureRecovered(.remote, "default output device changed")), now: 3)
        let m = shown(r)
        XCTAssertNotNil(m, "the microphone is still down")
        XCTAssertTrue(m?.contains(noMic) == true, m ?? "")
        XCTAssertFalse(m?.contains(noMeeting) == true, m ?? "")
        r.apply(issue(.captureRecovered(.me, "default input device changed")), now: 4)
        XCTAssertEqual(r.state.status, .reconnected([.microphone]), "every failed channel recovered: only the notice is left")
        r.tick(now: 4 + r.config.noticeDuration)
        XCTAssertNil(r.state.status)
    }

    /// A second failure does not overwrite the first: the panel names both channels.
    func testSecondFailureKeepsTheFirst() {
        var r = running()
        r.apply(issue(.captureFailed(.me, "no input device")), now: 1)
        r.apply(issue(.captureFailed(.remote, "output device gone")), now: 2)
        let m = shown(r) ?? ""
        XCTAssertTrue(m.contains(noMic), m)
        XCTAssertTrue(m.contains(noMeeting), m)
        r.apply(issue(.captureRecovered(.me, "default input device changed")), now: 3)
        let after = shown(r) ?? ""
        XCTAssertTrue(after.contains(noMeeting), after)
        XCTAssertFalse(after.contains(noMic), after)
    }

    /// A dead recognizer on one channel survives the other channel's capture recovering, and the same channel's capture
    /// recovering too (capture and recognition are tracked apart).
    func testSpeechFailureIsTrackedPerChannelAndApartFromCapture() {
        var r = running()
        r.apply(issue(.speechFailed(.remote, "Nemotron and Apple failed")), now: 1)
        r.apply(issue(.captureFailed(.me, "no input device")), now: 2)
        r.apply(issue(.captureRecovered(.me, "default input device changed")), now: 3)
        XCTAssertEqual(shown(r), "The other side is no longer transcribed. \(advice)")
        r.apply(issue(.captureFailed(.remote, "output device gone")), now: 4)
        r.apply(issue(.captureRecovered(.remote, "default output device changed")), now: 5)
        XCTAssertEqual(shown(r), "The other side is no longer transcribed. \(advice)",
                       "the meeting channel's capture is back; its recognizer is still dead")
    }

    /// A recovery that names no channel is applied only when it is unambiguous (one capture down).
    func testRecoveryWithoutAChannelDoesNotGuessBetweenTwo() {
        var r = running()
        r.apply(issue(.captureFailed(.me, "no input device")), now: 1)
        r.apply(issue(.captureFailed(.remote, "output device gone")), now: 2)
        r.apply(.issue(code: "capture_recovered", message: "restarted"), now: 3)
        let m = shown(r) ?? ""
        XCTAssertTrue(m.contains(noMic) && m.contains(noMeeting), m)
    }

    /// The channel is read from the text `ListenError` writes (VerseRunner forwards only code and message).
    func testChannelIsReadFromTheIssueText() {
        XCTAssertEqual(ListenError.channel(inIssueMessage: ListenError.captureFailed(.me, "x").description), .me)
        XCTAssertEqual(ListenError.channel(inIssueMessage: ListenError.speechRecovered(.remote, "x").description), .remote)
        XCTAssertEqual(ListenError.channel(inIssueMessage:
            ListenError.captureFailed(.remote, "mentions your microphone channel later").description), .remote,
            "the first channel named wins")
        XCTAssertNil(ListenError.channel(inIssueMessage: "restarted"))
        XCTAssertEqual(ListenError.captureFailed(.me, "x").channel, .me)
        XCTAssertNil(ListenError.tapFailed("x").channel)
    }

    // MARK: the "reconnected" notice

    /// A recovered microphone or meeting audio says so by name, for `noticeDuration`, then goes by itself.
    func testRecoveredCaptureShowsANoticeThatGoesByItself() {
        var r = running()
        r.apply(issue(.captureRecovered(.me, "default input device changed")), now: 10)
        XCTAssertEqual(r.state.status, .reconnected([.microphone]))
        XCTAssertEqual(r.state.status?.title, "Microphone reconnected")
        XCTAssertEqual(r.state.status?.detail, "A few seconds may be missing from the transcript.")
        XCTAssertEqual(r.state.status?.needsPanel, true)
        r.tick(now: 10 + r.config.noticeDuration - 0.5)
        XCTAssertEqual(r.state.status, .reconnected([.microphone]), "still within its time")
        r.tick(now: 10 + r.config.noticeDuration)
        XCTAssertNil(r.state.status)

        r.apply(issue(.captureRecovered(.remote, "default output device changed")), now: 20)
        XCTAssertEqual(r.state.status?.title, "Meeting audio reconnected")
        r.apply(issue(.captureRecovered(.me, "default input device changed")), now: 21)
        XCTAssertEqual(r.state.status?.title, "Audio reconnected", "AirPods: both channels came back")
        r.tick(now: 20 + r.config.noticeDuration)
        XCTAssertNotNil(r.state.status, "the second recovery started the time again")
        r.tick(now: 21 + r.config.noticeDuration)
        XCTAssertNil(r.state.status)

        r.apply(issue(.speechRecovered(.remote, "Nemotron decode failed")), now: 30)
        XCTAssertEqual(r.state.status?.title, "Transcription restarted")
    }

    /// The notice never hides a real status, and gives way to an answer card like every status.
    func testNoticeYieldsToCardsAndNeverReplacesARealStatus() {
        var r = running()
        r.apply(.status(state: "offline", message: ""), now: 1)
        r.apply(issue(.captureRecovered(.me, "x")), now: 2)
        XCTAssertEqual(r.state.status, .offline, "No connection stays")

        var c = running()
        c.apply(issue(.captureRecovered(.me, "x")), now: 1)
        c.apply(.outbound(["type": .string("turn"), "turn_id": .string("t1"), "speaker": .string("remote"),
                           "addressee": .string("me"), "kind": .string("question"), "text": .string("What is the budget?")]), now: 2)
        XCTAssertNotNil(c.state.card)
        guard case .card = IslandKind.resolve(c.state, prompterOpen: false) else {
            return XCTFail("the card shows over the notice: \(IslandKind.resolve(c.state, prompterOpen: false))")
        }
        var idle = c.state
        idle.card = nil
        guard case .statusPanel(.reconnected) = IslandKind.resolve(idle, prompterOpen: false) else { return XCTFail("no card: the notice shows") }
    }

    /// Nothing to say outside a call; a session that ends takes the notice with it.
    func testNoticeOnlyInARunningCall() {
        var r = OverlayReducer()
        r.apply(issue(.captureRecovered(.me, "x")), now: 1)
        XCTAssertNil(r.state.status)
        var s = running()
        s.apply(issue(.captureRecovered(.me, "x")), now: 1)
        s.apply(.ended(exitCode: 0), now: 2)
        XCTAssertNil(s.state.status)
    }

    /// The localized strings exist in Italian and Turkish.
    func testNoticeStringsAreLocalized() {
        for key in ["Microphone reconnected", "Meeting audio reconnected", "Audio reconnected", "Transcription restarted",
                    "Reconnected", "Restarted", "A few seconds may be missing from the transcript."] {
            for lang in ["it", "tr"] {
                XCTAssertNotEqual(L10n.tr(String.LocalizationValue(key), locale: Locale(identifier: lang)), key, "\(key) [\(lang)]")
            }
        }
    }

    // MARK: the transcript is behind

    func testATranscriptBehindIsSaidInTheWingUntilItHasCaughtUp() {
        var r = OverlayReducer(config: OverlayConfig())
        r.sessionStarting(lang: "en")
        r.apply(.status(state: "transcription_behind", message: ""), now: 0)
        XCTAssertEqual(r.state.status, .transcriptBehind)
        XCTAssertEqual(r.state.wing?.text, "Transcript is behind")
        XCTAssertFalse(r.state.statusPanelShowing, "one line in the wing, never over what he reads")

        r.apply(.brain(["type": .string("status"), "state": .string("offline")]), now: 1)
        XCTAssertEqual(r.state.status, .offline)
        r.apply(.brain(["type": .string("status"), "state": .string("ready")]), now: 2)
        r.tick(now: 3)
        XCTAssertEqual(r.state.status, .transcriptBehind, "still true once the other message is gone")

        r.apply(.status(state: "transcription_current", message: ""), now: 4)
        XCTAssertNil(r.state.status)
        r.tick(now: 5)
        XCTAssertNil(r.state.status)
    }

    /// The recognizer started again at the live position: that is the news, and it goes like any such notice.
    func testARestartTakesThePlaceOfTheMessage() {
        var r = OverlayReducer(config: OverlayConfig())
        r.sessionStarting(lang: "en")
        r.apply(.status(state: "transcription_behind", message: ""), now: 0)
        r.apply(.issue(code: "speech_recovered", message: "", channel: .remote), now: 1)
        XCTAssertEqual(r.state.status, .reconnected([.transcription]))
        r.apply(.status(state: "transcription_current", message: ""), now: 2)
        r.tick(now: 60)
        XCTAssertNil(r.state.status)
        r.apply(.status(state: "transcription_behind", message: ""), now: 61)
        r.apply(.ended(exitCode: 0), now: 62)
        XCTAssertNil(r.state.status)
    }
}
