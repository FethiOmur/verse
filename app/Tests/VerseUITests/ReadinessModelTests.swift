import Foundation
import VerseAudio
import VerseTurns
@testable import VerseUI
import XCTest

/// The six checks, each with injected states, and what the footer, Today and the menu get to see. Nothing of this Mac is looked at.
@MainActor
final class ReadinessModelTests: XCTestCase {
    private func check(_ kind: HealthCheck.Kind, _ change: (inout HealthFacts) -> Void) -> HealthCheck {
        var facts = HealthFacts()
        change(&facts)
        return ReadinessModel.checks(facts).first { $0.kind == kind }!
    }

    private func said(_ o: [String: Any]) -> [String: JSONValue] {
        try! JSONDecoder().decode([String: JSONValue].self, from: JSONSerialization.data(withJSONObject: o))
    }

    // MARK: one check each

    func testTheKey() {
        XCTAssertEqual(check(.key) { _ in }.state, .unknown)
        XCTAssertEqual(check(.key) { $0.hasKey = true }.state, .fine)
        let missing = check(.key) { $0.hasKey = false }
        XCTAssertEqual(missing.state, .problem)
        XCTAssertEqual(missing.sentence, "Verse needs your Claude key to answer.")
        XCTAssertEqual(missing.action, .openSettings)
    }

    func testAnswersReachableIsUnknownUntilABrainReportedAndThenUsesTheStartPanelsWords() {
        XCTAssertEqual(check(.answers) { $0.hasKey = true }.state, .unknown)
        XCTAssertEqual(check(.answers) { $0.answers = AnswersReport(route: .direct) }.state, .fine)
        XCTAssertEqual(check(.answers) { $0.answers = AnswersReport(route: .proxy, reason: .byChoice) }.state, .fine, "his own choice is no problem")
        XCTAssertEqual(check(.answers) { $0.answers = AnswersReport(route: .direct, answers: .warming) }.state, .unknown)
        let ways: [(Readiness.Answers, HealthAction)] = [(.off(.credit), .addCredit), (.off(.connection), .network), (.off(.key), .openSettings), (.off(.other), .openSettings)]
        for (off, action) in ways {
            let c = check(.answers) { $0.answers = AnswersReport(route: .direct, answers: off) }
            XCTAssertEqual(c.state, .problem)
            XCTAssertEqual(c.sentence, Readiness(answers: off).parts.first?.text)
            XCTAssertEqual(c.action, action)
        }
        for (reason, note) in [(AnswersReport.RouteReason.proxyAuth, KeyNote.proxySignedOut), (.proxyFailed, .proxyFailed)] {
            let c = check(.answers) { $0.answers = AnswersReport(route: .direct, reason: reason) }
            XCTAssertEqual(c.state, .problem)
            XCTAssertEqual(c.sentence, note.wing.text)
        }
        let noKey = ReadinessModel.checks(HealthFacts(hasKey: false, answers: AnswersReport(route: .direct, answers: .off(.noKey))))
        XCTAssertEqual(noKey.filter { $0.state == .problem }.map(\.kind), [.key], "one missing key is one problem")
    }

    func testTheMicrophone() {
        XCTAssertEqual(check(.microphone) { _ in }.state, .unknown)
        XCTAssertEqual(check(.microphone) { $0.microphone = .granted }.state, .fine)
        XCTAssertEqual(check(.microphone) { $0.microphone = .notDetermined }.state, .later)
        let denied = check(.microphone) { $0.microphone = .denied }
        XCTAssertEqual(denied.state, .problem)
        XCTAssertEqual(denied.action, .permission("microphone"))
    }

    func testSystemAudioThatWasNeverAskedForIsNoFailure() {
        let open = check(.systemAudio) { $0.systemAudio = .notDetermined }
        XCTAssertEqual(open.state, .later)
        XCTAssertEqual(open.sentence, "Asked at the first call")
        XCTAssertEqual(check(.systemAudio) { $0.systemAudio = .granted }.state, .fine)
        let denied = check(.systemAudio) { $0.systemAudio = .denied }
        XCTAssertEqual(denied.state, .problem)
        XCTAssertEqual(denied.action, .permission("audioCapture"))
    }

    func testTheHotKeys() {
        XCTAssertEqual(check(.hotKeys) { _ in }.state, .unknown)
        XCTAssertEqual(check(.hotKeys) { $0.takenKeys = [] }.state, .fine)
        let taken = check(.hotKeys) { $0.takenKeys = ["⌥⌘V", "⌥⇧⌘V"] }
        XCTAssertEqual(taken.state, .problem)
        XCTAssertTrue(taken.sentence.contains("⌥⌘V, ⌥⇧⌘V"))
        XCTAssertEqual(taken.action, .retryKeys)
    }

    func testAccessibilityMattersOnlyWithDictationOn() {
        XCTAssertEqual(check(.accessibility) { $0.accessibility = false }.state, .unknown)
        XCTAssertEqual(check(.accessibility) { $0.dictationOn = true }.state, .unknown)
        XCTAssertEqual(check(.accessibility) { $0.dictationOn = true; $0.accessibility = true }.state, .fine)
        let closed = check(.accessibility) { $0.dictationOn = true; $0.accessibility = false }
        XCTAssertEqual(closed.state, .problem)
        XCTAssertEqual(closed.action, .accessibility)
    }

    // MARK: the model

    /// A Mac nobody has asked anything yet shows no problem, and no sentence claims that all is well.
    func testOnlyProblemsAreShown() {
        let model = ReadinessModel()
        XCTAssertTrue(model.problems.isEmpty)
        model.update {
            $0 = HealthFacts(hasKey: true, answers: AnswersReport(route: .direct), microphone: .notDetermined, systemAudio: .notDetermined, takenKeys: [])
        }
        XCTAssertEqual(model.checks.count, HealthCheck.Kind.allCases.count)
        XCTAssertTrue(model.problems.isEmpty)
        model.update { $0.microphone = .denied; $0.takenKeys = ["⌥⌘V"] }
        XCTAssertEqual(model.problems.map(\.kind), [.microphone, .hotKeys])
        XCTAssertTrue(model.problems.allSatisfy { !$0.sentence.isEmpty && $0.action != nil })
    }

    func testTheRouteComesFromTheBrainAndALostConnectionEndsWithTheCall() {
        let model = ReadinessModel()
        model.brainSaid(said(["type": "status", "state": "degraded"]), answers: .off(.credit))
        XCTAssertNil(model.facts.answers, "no route reported yet")
        model.brainSaid(said(["type": "status", "state": "ready", "api_route": "direct", "route_reason": "proxy_auth"]), answers: .on)
        XCTAssertEqual(model.facts.answers, AnswersReport(route: .direct, reason: .proxyAuth, answers: .on))
        model.brainSaid(said(["type": "status", "state": "degraded"]), answers: .off(.credit))
        model.callEnded()
        XCTAssertEqual(model.problems.map(\.kind), [.answers], "no credit is still true after the call")
        model.brainSaid(said(["type": "status", "state": "degraded"]), answers: .off(.connection))
        XCTAssertEqual(model.problems.first?.action, .network)
        model.callEnded()
        XCTAssertNil(model.facts.answers)
        model.brainSaid(said(["type": "status", "state": "ready", "api_route": "direct"]), answers: .off(.key))
        model.keyChanged()
        XCTAssertTrue(model.problems.isEmpty, "what the old key ran into says nothing about the new one")
    }

    func testALookFillsInWhatTheMacSays() async {
        let model = ReadinessModel(probe: { .init(hasKey: true, microphone: .denied, systemAudio: .granted, accessibility: false) }, dictationOn: { true })
        await model.refresh()?.value
        XCTAssertEqual(model.problems.map(\.kind), [.microphone, .accessibility])
    }

    /// The menu gets the same problems as the window, and the buttons do what they say.
    func testTheMenuListsTheSameProblemsAndAKeyProblemOpensSettings() throws {
        let c = VerseController(settings: AppSettings(defaults: TestDefaults.make()), launch: LaunchOptions(arguments: []))
        XCTAssertTrue(c.healthRows.isEmpty)
        c.health.update { $0.hasKey = false; $0.answers = nil }
        XCTAssertEqual(c.healthRows.map(\.sentence), c.health.problems.map(\.sentence))
        var opened = 0
        c.perform(try XCTUnwrap(c.healthRows.first)) { opened += 1 }
        XCTAssertEqual(opened, 1)
        c.health.update { $0.hasKey = true; $0.answers = AnswersReport(route: .direct, reason: .proxyFailed) }
        c.perform(try XCTUnwrap(c.healthRows.first)) {}
        XCTAssertTrue(c.healthRows.isEmpty, "read and put away")
    }
}
