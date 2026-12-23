import Foundation
import SwiftUI
import VerseTurns
@testable import VerseUI
import XCTest

/// The start panel's line (notes, answers, transcript), how long the panel stays, and what the capsule keeps saying. Invented names only.
@MainActor
final class StartLineTests: XCTestCase {
    override func tearDown() async throws { L10nState.shared.apply(.en) }

    private let clock = Clock()

    private func started(type: CallType? = .work, asks: Bool = false, profileMissing: Bool = false) -> OverlayModel {
        let m = OverlayModel(config: OverlayConfig(), clock: { [clock] in clock.t })
        m.sessionStarting(lang: "en", session: "harbor-review", app: nil, callType: type, asksCallType: asks, profileMissing: profileMissing)
        m.apply(.metric(obj(["type": "metric", "stage": "session_t0", "turn_id": ""])))
        return m
    }

    private func ready(degraded: Bool = false, notes: Any = NSNull(), work: Bool = false, me: Any = NSNull()) -> RunnerEvent {
        var o: [String: Any] = ["type": "status", "state": "ready", "message": "", "notes": notes, "work_notes": work, "me": me]
        if degraded { o["degraded"] = true; o["reason"] = "overloaded" }
        return .brain(obj(o))
    }

    private var remoteText: RunnerEvent {
        .outbound(obj(["type": "partial", "turn_id": "r1", "speaker": "remote", "text": "hello", "cue": false, "t_audio_end": 1.0]))
    }

    private func wait(_ m: OverlayModel, _ seconds: Double) {
        for _ in 0..<Int(seconds) { clock.t += 1; m.tick() }
    }

    private func line(_ m: OverlayModel) -> [String] { m.state.start?.readiness.parts.map(\.text) ?? [] }

    // MARK: the three parts

    func testEveryStateHasItsWordsAndOnlyAWorkingRequestSaysAnswersOn() {
        typealias R = Readiness
        let answers: [(R.Answers, String, R.Tone)] = [
            (.warming, "Answers warming up", .waiting), (.on, "Answers on", .good), (.notConfirmed, "Answers not confirmed", .problem),
            (.off(.connection), "Answers off: no connection", .problem), (.off(.credit), "Answers off: no credit", .problem),
            (.off(.key), "Answers off: key rejected", .problem), (.off(.noKey), "Answers off: no API key", .problem), (.off(.other), "Answers off", .problem)]
        for (a, text, tone) in answers {
            XCTAssertEqual(R(answers: a).parts.first, .init(text: text, tone: tone))
        }
        let notes: [(R.Notes, String?, R.Tone)] = [
            (.unknown, nil, .good), (.profileMissing, "Profile missing", .problem), (.loaded(CallNotes()), "No notes loaded", .good),
            (.loaded(CallNotes(work: true)), "Work notes loaded", .good),
            (.loaded(CallNotes(prepared: .init(title: "Harbor review", answers: 34))), "Notes: Harbor review, 34 answers", .good),
            (.loaded(CallNotes(prepared: .init(title: "Harbor review", answers: 0), work: true)), "Notes: Harbor review", .good),
            (.loaded(CallNotes(prepared: .init(title: "", answers: 12))), "Notes: general prep, 12 answers", .good)]
        for (n, text, tone) in notes {
            let parts = R(notes: n, answers: .on, transcript: .on).parts
            XCTAssertEqual(parts.count == 3 ? parts[0] : nil, text.map { .init(text: $0, tone: tone) })
        }
        let transcript: [(R.Transcript, String, R.Tone)] = [(.waiting, "Waiting for sound", .waiting), (.on, "Transcript on", .good),
                                                            (.behind, "Transcript is behind", .problem), (.stopped, "Transcript stopped", .problem)]
        for (t, text, tone) in transcript { XCTAssertEqual(R(transcript: t).parts.last, .init(text: text, tone: tone)) }
    }

    func testAHealthyStart() {
        let m = started()
        XCTAssertEqual(line(m), ["Answers warming up", "Waiting for sound"])
        m.apply(ready(notes: ["title": "Harbor review", "answers": 34]))
        XCTAssertEqual(line(m), ["Notes: Harbor review, 34 answers", "Answers on", "Waiting for sound"])
        m.apply(remoteText)
        XCTAssertEqual(line(m), ["Notes: Harbor review, 34 answers", "Answers on", "Transcript on"])
        XCTAssertEqual(m.state.startup?.title, "Listening · Work")
    }

    func testADegradedStartIsNotConfirmedUntilARequestWorks() {
        let m = started()
        m.apply(ready(degraded: true))
        XCTAssertEqual(m.state.start?.readiness.answers, .notConfirmed)
        m.apply(ready())        // the connection is back: it proves nothing about a request
        XCTAssertEqual(m.state.start?.readiness.answers, .notConfirmed)
        m.apply(delta("F1", "r1", "F", "SAY: Sure"))
        XCTAssertEqual(m.state.start?.readiness.answers, .on)
        let kept = started()
        kept.apply(ready(degraded: true))
        kept.apply(.brain(obj(["type": "metric", "stage": "keepalive", "turn_id": ""])))
        XCTAssertEqual(kept.state.start?.readiness.answers, .on)
    }

    func testWhatStopsTheAnswersIsNamed() {
        func after(_ e: RunnerEvent) -> Readiness.Answers? {
            let m = started()
            m.apply(e)
            return m.state.start?.readiness.answers
        }
        XCTAssertEqual(after(status("offline")), .off(.connection))
        XCTAssertEqual(after(status("credit_exhausted")), .off(.credit))
        XCTAssertEqual(after(.brain(obj(["type": "status", "state": "error", "reason": "no_api_key", "message": ""]))), .off(.noKey))
        XCTAssertEqual(after(.brain(obj(["type": "status", "state": "error", "reason": "invalid_api_key", "message": ""]))), .off(.key))
        XCTAssertEqual(after(.status(state: "error", message: "")), .off(.other))
        let m = started()
        m.apply(status("offline"))
        m.apply(ready())
        XCTAssertEqual(m.state.start?.readiness.answers, .notConfirmed, "back online: the ping worked, no request has")
        m.apply(.brain(obj(["type": "metric", "stage": "keepalive", "turn_id": ""])))
        XCTAssertEqual(m.state.start?.readiness.answers, .on)
        m.apply(status("credit_exhausted"))
        m.apply(ready())
        XCTAssertEqual(m.state.start?.readiness.answers, .off(.credit))
    }

    func testADropAfterADegradedStartDoesNotConfirmTheAnswers() {
        let m = started()
        m.apply(ready(degraded: true))
        m.apply(status("offline"))
        m.apply(ready())
        XCTAssertEqual(m.state.start?.readiness.answers, .notConfirmed)
    }

    /// The brain sends the notice while it starts and `ready` after it, which always says what notes are loaded.
    func testAMissingProfileStaysOnTheLineAfterReadyAndInTheCapsule() {
        let noticed = started()
        noticed.apply(.brain(obj(["type": "notice", "kind": "me_missing"])))
        // Without a profile file the app names none, so the brain has nothing to miss: the app says it.
        let neverSent = started(profileMissing: true)
        for m in [noticed, neverSent] {
            m.apply(ready(notes: ["title": "Harbor review", "answers": 34]))
            m.apply(remoteText)
            XCTAssertEqual(line(m), ["Profile missing", "Answers on", "Transcript on"])
            m.dismissStatus()
            wait(m, 12)
            XCTAssertNotNil(m.state.startup)
            wait(m, 1)
            XCTAssertNil(m.state.startup)
            XCTAssertEqual(IslandWidth.capsuleWingText(m.state), "No profile")
            XCTAssertEqual(IslandSignal.dot(m.state), .amber)
        }
        // Another kind of call reads the files again, and this time they are there.
        noticed.apply(.brain(obj(["type": "metric", "stage": "call_type", "turn_id": "", "notes": NSNull(), "work_notes": true,
                                  "me": ["tokens": 900, "built_at": ""]])))
        XCTAssertEqual(line(noticed).first, "Work notes loaded")
    }

    func testTheTranscriptPartFollowsTheRecognizer() {
        let m = started()
        m.apply(remoteText)
        m.apply(.status(state: "transcription_behind", message: ""))
        XCTAssertEqual(m.state.start?.readiness.transcript, .behind)
        m.apply(.status(state: "transcription_current", message: ""))
        XCTAssertEqual(m.state.start?.readiness.transcript, .on)
        m.apply(.issue(code: "speech_failed", message: "", channel: .remote))
        XCTAssertEqual(m.state.start?.readiness.transcript, .stopped)
        m.apply(.issue(code: "speech_recovered", message: "", channel: .remote))
        XCTAssertEqual(m.state.start?.readiness.transcript, .on)
    }

    // MARK: how long it stays

    func testThePanelClosesSixSecondsAfterAllIsWell() {
        let m = started()
        m.apply(ready())
        wait(m, 60)
        XCTAssertNotNil(m.state.startup, "still waiting for the first sound")
        m.apply(remoteText)
        wait(m, 6)
        XCTAssertNotNil(m.state.startup)
        wait(m, 1)
        XCTAssertNil(m.state.startup)
        XCTAssertNil(m.state.startWing, "nothing left to say")
        XCTAssertEqual(IslandSignal.dot(m.state), .quiet)
    }

    func testAProblemStaysTwelveSecondsThenTheCapsuleKeepsIt() {
        let m = started()
        m.apply(ready(degraded: true))
        wait(m, 12)
        XCTAssertNotNil(m.state.startup)
        wait(m, 1)
        XCTAssertNil(m.state.startup)
        XCTAssertEqual(IslandWidth.capsuleWingText(m.state), "Not confirmed")
        XCTAssertEqual(IslandSignal.dot(m.state), .amber)
        m.apply(delta("F1", "r1", "F", "SAY: Sure"))
        XCTAssertNil(m.state.startWing)
    }

    func testThePointerBringsThePanelBackInTheFirstMinuteAndWhileSomethingIsWrong() {
        var r = OverlayReducer()
        r.sessionStarting(lang: "en", session: "harbor-review", callType: .work, now: 100)
        r.apply(.metric(obj(["type": "metric", "stage": "session_t0", "turn_id": ""])), now: 100)
        r.apply(ready(), now: 101)
        r.collapse()
        r.pointerOver(true, now: 120)
        XCTAssertNotNil(r.state.startup)
        r.tick(now: 150)
        XCTAssertNotNil(r.state.startup, "it stays under the pointer")
        r.pointerOver(false, now: 151)
        XCTAssertNil(r.state.startup)
        r.pointerOver(true, now: 161)
        XCTAssertNil(r.state.startup, "after a minute the capsule is only a capsule")
        r.apply(status("offline"), now: 170)
        r.pointerOver(true, now: 171)
        XCTAssertNotNil(r.state.startup)
        // A click opens it at any time, and closes it.
        r.collapse()
        XCTAssertNil(r.state.startup)
        r.collapse()
        XCTAssertNotNil(r.state.startup)
    }

    func testACardTakesThePanelAndThePointerDoesNotBringItBackOverTheCard() {
        let m = started()
        m.apply(turn("r1", "What is the plan?"))
        XCTAssertNil(m.state.startup)
        var r = OverlayReducer()
        r.sessionStarting(lang: "en", now: 0)
        r.apply(turn("r1", "What is the plan?"), now: 1)
        r.pointerOver(true, now: 2)
        XCTAssertNil(r.state.startup)
    }

    // MARK: kind of call

    func testAnOpenQuestionStaysInTheCapsuleUntilHeAnswers() {
        let m = started(type: nil, asks: true)
        m.apply(ready())
        m.apply(remoteText)
        XCTAssertEqual(m.state.startup?.title, "Listening · harbor-review")
        wait(m, 13)
        XCTAssertNil(m.state.startup)
        XCTAssertEqual(IslandWidth.capsuleWingText(m.state), "Interview or work?")
        XCTAssertEqual(IslandSignal.dot(m.state), .amber)
        m.callTypeChosen(.interview)
        XCTAssertNil(m.state.startWing)
        m.collapse()
        XCTAssertEqual(m.state.startup?.title, "Listening · Interview")
        XCTAssertEqual(m.state.startup?.asksCallType, false)
    }

    /// Work to Private must not pass through Interview, which loads the whole career profile: every kind is one click away.
    func testEveryKindOfCallIsOneClickAway() throws {
        XCTAssertEqual(CallTypeChoice.kinds, [.interview, .work, .personal])
        for (type, asks) in [(CallType.work, false), (.interview, false), (.personal, false), (nil, true)] as [(CallType?, Bool)] {
            var seen: [StartChipAction] = []
            let panel = StartupPanel(phase: .ready, session: "x", app: nil, route: .meeting, callType: type, asksCallType: asks)
            let choice = try XCTUnwrap(StartCardChips(panel: panel, onAction: { seen.append($0) }).choice)
            XCTAssertEqual(choice.selected, type)
            for kind in CallTypeChoice.kinds { choice.onPick(kind) }
            XCTAssertEqual(seen, [.callType(.interview), .callType(.work), .callType(.personal)])
        }
    }

    func testAChangeToPrivateClosesACardThatNobodyWillFill() {
        for (line, open) in [(nil, false), ("SAY: We start in March.", true)] as [(String?, Bool)] {
            let m = started(type: .interview)
            m.apply(ready())
            m.apply(turn("r1", "What is the plan for the harbor?"))
            if let line { m.apply(delta("F1", "r1", "F", line, done: true)) }
            m.callTypeChosen(.personal)
            XCTAssertEqual(m.state.card != nil, open)
            XCTAssertEqual(m.state.activity, .listening)
        }
        let asked = started(type: .interview)
        asked.apply(turn("r1", "What is the plan for the harbor?"))
        asked.cardNowAsked()
        asked.apply(delta("F1", "now-1", "F", "SAY:"))
        asked.callTypeChosen(.personal)
        XCTAssertNotNil(asked.state.card, "he asked for this one")
    }

    func testAChoiceThatCouldNotBeSavedIsSaid() {
        let m = started(type: .work)
        m.apply(ready())
        m.callTypeChosen(.interview)
        m.callTypeNotSaved()
        XCTAssertEqual(m.state.status?.shortTitle, "Not saved")
        XCTAssertEqual(m.state.start?.callType, .interview)
        m.apply(ready())
        XCTAssertEqual(m.state.status?.shortTitle, "Not saved", "it is not about an answer")
        m.callTypeChosen(.work)
        XCTAssertNil(m.state.status, "this one was saved")

        m.callTypeChosen(.interview)
        m.callTypeNotSaved()
        m.apply(turn("r1", "What is the plan for the harbor?"))
        m.apply(delta("F1", "r1", "F", "SAY: We start in March.", done: true))
        XCTAssertNotNil(m.state.card?.say)
        XCTAssertNil(m.state.status, "the next card takes it down")
    }

    func testAPrivateCallAndOldWordsOpenNoCardButTheKeyDoes() {
        let m = started(type: .personal)
        m.apply(turn("r1", "What is the plan for the harbor?"))
        XCTAssertNil(m.state.card)
        m.cardNowAsked()
        m.apply(delta("F1", "now-1", "F", "SAY: We start in March.", done: true))
        XCTAssertEqual(m.state.card?.question, "What is the plan for the harbor?")

        for (lag, opens) in [(4.9, true), (5.1, false)] {
            let w = started()
            w.apply(.outbound(obj(["type": "turn", "turn_id": "r1", "speaker": "remote", "text": "What is the plan?", "addressee": "me",
                                   "kind": "question", "t_audio_end": 1.0, "lag_s": lag])))
            XCTAssertEqual(w.state.card != nil, opens, "\(lag)")
        }
    }

    // MARK: signals

    func testQuietLimitedAndStoppedHaveDifferentDotsAndWords() {
        var quiet = OverlayState()
        quiet.running = true
        quiet.activity = .listening
        var limited = quiet
        limited.status = .offline
        limited.activity = .offline
        var stopped = quiet
        stopped.status = OverlayReducer.errorStatus(reason: OverlayReducer.answersOffReason)
        var ended = OverlayState()
        ended.activity = .idle
        XCTAssertEqual([quiet, limited, stopped, ended].map(IslandSignal.dot), [.quiet, .amber, .coral, .idle])
        XCTAssertEqual([quiet, limited, stopped].map { IslandWidth.capsuleWingText($0) }, [nil, "No connection", "Answers are off"])
    }

    // MARK: fit

    /// Notes on one row, answers and transcript on the next, whole in every language; the open question fits with its two buttons and
    /// the route chip.
    func testTheLineAndTheChipsFitThePanelInEveryLanguage() {
        let room = IslandWidth.startup - 2 * VT.islandCardInset
        func width(_ s: String) -> CGFloat { (s as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12.5, weight: .medium)]).width }
        let title = String(repeating: "Harbor review ", count: 5)
        for lang in [InterfaceLanguage.en, .it, .tr] {
            L10nState.shared.apply(lang)
            for answers in [Readiness.Answers.on, .notConfirmed, .off(.connection), .off(.credit), .off(.key), .off(.noKey)] {
                for transcript in [Readiness.Transcript.waiting, .behind, .stopped] {
                    let p = Readiness(notes: .loaded(CallNotes(prepared: .init(title: title, answers: 134))), answers: answers, transcript: transcript).parts
                    XCTAssertLessThanOrEqual(width(p[0].text), room, "[\(lang)] \(p[0].text)")
                    XCTAssertLessThanOrEqual(width(p[1].text + " · " + p[2].text), room, "[\(lang)] \(p[1].text) \(p[2].text)")
                }
            }
            let ask = StartupPanel(phase: .ready, session: "x", app: nil, route: .meeting, asksCallType: true)
            let chips = NSHostingView(rootView: StartCardChips(panel: ask, onAction: { _ in }).fixedSize())
            XCTAssertLessThanOrEqual(chips.fittingSize.width, room, "\(lang)")
        }
    }
}
