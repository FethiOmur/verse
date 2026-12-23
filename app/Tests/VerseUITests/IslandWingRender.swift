import AppKit
@testable import VerseUI
import XCTest

/// Renders what the wing says while an answer is on screen: the stop question, the answers to the other keys and the statuses.
/// Off unless `VERSE_RENDER_WING_DIR` names a folder (`VERSE_RENDER_LANG=it|tr` picks the language). Fictional data only.
@MainActor
final class IslandWingRender: XCTestCase {
    func testRenderTheWing() async throws {
        guard let raw = ProcessInfo.processInfo.environment["VERSE_RENDER_WING_DIR"] else { throw XCTSkip("set VERSE_RENDER_WING_DIR to render the wing") }
        defer { L10nState.shared.apply(.en) }
        if let lang = ProcessInfo.processInfo.environment["VERSE_RENDER_LANG"].flatMap(InterfaceLanguage.init(rawValue:)) { L10nState.shared.apply(lang) }
        _ = NSApplication.shared

        var idle = OverlayState()
        idle.running = true
        idle.activity = .listening
        var card = idle
        card.card = OverlayCard(turnID: "r1", question: "How did Lantern handle bad invoices?")
        card.card?.say = "Bad invoices never blocked the batch; they went to a review queue."
        card.card?.bullets = ["One retry on a failed field", "Manual entry fell from 11 minutes to 2 per invoice"]
        card.card?.deepPoints = ["Every retry is logged with the field and the reason"]

        func with(_ s: OverlayState, _ change: (inout OverlayState) -> Void) -> OverlayState {
            var s = s
            change(&s)
            return s
        }
        let states: [(String, OverlayState)] = [
            ("card-stop", with(card) { $0.stopArmed = true }),
            ("card-answering", with(card) { $0.keyNote = .answering }),
            ("card-no-answer", with(card) { $0.keyNote = .noAnswer }),
            ("card-marked-bad", with(card) { $0.keyNote = .markedBad }),
            ("card-offline", with(card) { $0.status = .offline }),
            ("card-answers-off", with(card) { $0.status = OverlayReducer.errorStatus(reason: OverlayReducer.answersOffReason) }),
            ("capsule-answering", with(idle) { $0.keyNote = .answering }),
            ("capsule-no-answer", with(idle) { $0.keyNote = .noAnswer }),
            ("card-behind", with(card) { $0.status = .transcriptBehind }),
            ("capsule-behind", with(idle) { $0.status = .transcriptBehind }),
            ("startup-behind", with(idle) {
                $0.status = .transcriptBehind
                $0.startup = StartupPanel(phase: .listening, session: "sample-call", app: "Comet", transcribing: true)
            }),
            ("prompt-room", with(idle) { $0.meetingPrompt = .roomRoute }),
            ("panel-answers-off", with(idle) { $0.status = OverlayReducer.errorStatus(reason: OverlayReducer.answersOffReason) }),
        ]
        var shots = states.map { ScreenRenderer.Shot(name: $0.0, state: $0.1) }
        shots += states.prefix(3).map { ScreenRenderer.Shot(name: $0.0 + "-narrow", state: $0.1, width: AppSettings.cardWidthRange.lowerBound) }
        // The renderer's own sample: the stop question over the full card.
        shots += ScreenRenderer.sampleShots().filter { $0.name == "island-stop-confirm-over-card" }
        let out = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
        let paths = try await ScreenRenderer.renderAll(to: out, shots: shots)
        XCTAssertFalse(paths.isEmpty)
    }
}
