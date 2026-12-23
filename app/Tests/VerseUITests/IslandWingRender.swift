import AppKit
import SwiftUI
import VerseTurns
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

    /// The renderer's own sample states; `VERSE_RENDER_FILTER=update,card-short` picks some.
    func testRenderTheSampleShots() async throws {
        guard let raw = ProcessInfo.processInfo.environment["VERSE_RENDER_SHOTS_DIR"] else { throw XCTSkip("set VERSE_RENDER_SHOTS_DIR to render the samples") }
        defer { L10nState.shared.apply(.en) }
        _ = NSApplication.shared
        let paths = try await ScreenRenderer.renderAll(to: URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true))
        XCTAssertFalse(paths.isEmpty)
    }

    /// Every state of the short card. `VERSE_RENDER_CARD_WIDTH=420` sets the width, `VERSE_RENDER_LANG=it|tr` the language.
    func testRenderTheShortCard() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let raw = env["VERSE_RENDER_CARD_DIR"] else { throw XCTSkip("set VERSE_RENDER_CARD_DIR to render the short card") }
        defer { L10nState.shared.apply(.en) }
        L10nState.shared.apply(env["VERSE_RENDER_LANG"].flatMap(InterfaceLanguage.init(rawValue:)) ?? .en)
        _ = NSApplication.shared
        let shots = ScreenRenderer.shortCardShots(width: env["VERSE_RENDER_CARD_WIDTH"].flatMap(Double.init) ?? 600)
        let paths = try await ScreenRenderer.renderAll(to: URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true), shots: shots)
        XCTAssertFalse(paths.isEmpty)
    }

    /// The start panel in each of its states, and what the capsule keeps saying after it closed.
    func testRenderTheStartLine() async throws {
        guard let raw = ProcessInfo.processInfo.environment["VERSE_RENDER_WING_DIR"] else { throw XCTSkip("set VERSE_RENDER_WING_DIR to render the wing") }
        defer { L10nState.shared.apply(.en) }
        if let lang = ProcessInfo.processInfo.environment["VERSE_RENDER_LANG"].flatMap(InterfaceLanguage.init(rawValue:)) { L10nState.shared.apply(lang) }
        _ = NSApplication.shared
        let notes = Readiness.Notes.loaded(CallNotes(prepared: .init(title: "Northwind first interview", answers: 34)))
        let long = Readiness.Notes.loaded(CallNotes(prepared: .init(title: "Harbor review with the whole planning team", answers: 134)))
        let work = Readiness.Notes.loaded(CallNotes(work: true))
        func start(_ r: Readiness, type: CallType? = nil, asks: Bool = false, route: AudioRoute? = .meeting, open: Bool = true,
                   phase: StartupPanel.Phase = .ready) -> OverlayState {
            var s = OverlayState()
            s.running = true
            s.activity = r.answers == .warming ? .warming : .listening
            s.startup = StartupPanel(phase: phase, session: "northwind-first-interview", app: nil, route: route, callType: type, asksCallType: asks, readiness: r)
            s.startOpen = open
            return s
        }
        var nudge = start(Readiness(), type: .interview, open: false)
        nudge.activity = .listening
        nudge.nudge = OverlayNudge(id: "n1", title: "They ask for a start date", lines: ["Say the first of March, after the notice period."])
        var topics = nudge
        topics.nudge = nil
        topics.topics = [OverlayChip(text: "Tide tables", source: L10n.tr("glossary"), kind: "topic")]
        var script = start(Readiness(notes: notes, answers: .on, transcript: .on), type: .work, open: false)
        script.keyNote = .scriptOpen
        let states: [(String, OverlayState)] = [
            ("start-starting", start(Readiness(), type: .interview, phase: .starting(step: L10n.tr("Loading speech recognition and answers")))),
            ("start-warming", start(Readiness(notes: .unknown), type: .interview)),
            ("start-healthy", start(Readiness(notes: notes, answers: .on, transcript: .on), type: .interview)),
            ("start-work", start(Readiness(notes: work, answers: .on), type: .work, route: .room)),
            ("start-asks", start(Readiness(notes: notes, answers: .on), asks: true)),
            ("start-degraded", start(Readiness(notes: long, answers: .notConfirmed), type: .work)),
            ("start-offline-behind", start(Readiness(notes: long, answers: .off(.connection), transcript: .behind), type: .personal)),
            ("start-no-profile", start(Readiness(notes: .profileMissing, answers: .off(.key)), type: .interview, route: nil)),
            ("start-no-key", start(Readiness(notes: notes, answers: .off(.noKey)), type: .interview)),
            ("prompter-script-open", script),
            ("start-no-profile-on", start(Readiness(notes: .profileMissing, answers: .on, transcript: .on), type: .work)),
            ("capsule-no-profile", start(Readiness(notes: .profileMissing, answers: .on, transcript: .on), type: .work, open: false)),
            ("capsule-quiet", start(Readiness(notes: notes, answers: .on, transcript: .on), type: .interview, open: false)),
            ("capsule-asks", start(Readiness(notes: notes, answers: .on), asks: true, open: false)),
            ("capsule-not-confirmed", start(Readiness(notes: notes, answers: .notConfirmed), type: .work, open: false)),
            ("nudge", nudge), ("topics", topics),
        ]
        // One sheet, without the screen: the band and the body on plain black instead of the glass, so it also works while the display sleeps.
        let sheet = VStack(alignment: .leading, spacing: 18) {
            ForEach(states, id: \.0) { name, state in
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: name).font(.system(size: 10)).foregroundStyle(.black.opacity(0.6))
                    let kind = IslandKind.resolve(state, prompterOpen: name.hasPrefix("prompter"))
                    let width = IslandWidth.width(kind: kind, state: state, metrics: .macBookPro, cardWidth: 600)
                    VStack(spacing: 0) {
                        IslandBand(state: state, kind: kind, metrics: .macBookPro, width: width, prompter: nil)
                        switch kind {
                        case .startup(let p): StartupPanelView(panel: p)
                        case .nudge(let n): NudgeBodyView(nudge: n, scale: 1, onDismiss: {})
                        case .topics:
                            ChipRow(chips: state.topics, scale: 1).padding(.horizontal, VT.islandCardInset).padding(.top, 8).padding(.bottom, 20)
                                .frame(width: width, alignment: .leading)
                        default: EmptyView()
                        }
                    }
                    .frame(width: width)
                    .background(.black, in: UnevenRoundedRectangle(bottomLeadingRadius: 22, bottomTrailingRadius: 22))
                }
            }
        }
        .padding(24)
        .background(Color(white: 0.85))
        .environment(\.colorScheme, .dark)
        .interfaceLocale()
        let renderer = ImageRenderer(content: sheet)
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.cgImage)
        let out = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try png.write(to: out.appendingPathComponent("start-line.png"))
    }
}
