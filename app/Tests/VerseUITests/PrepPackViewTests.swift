import AppKit
import SwiftUI
@testable import VerseUI
import XCTest

/// What Verse prepared, as the session page shows it: every record of the files, in their order. Invented data only.
@MainActor
final class PrepPackViewTests: XCTestCase {
    private func folder(_ files: [String: String]) throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("verse-preppack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        for (name, text) in files { try Data(text.utf8).write(to: d.appendingPathComponent(name)) }
        return d
    }

    func testQuestionsAndFactsAreAllOfTheFilesRecords() throws {
        // A line separator inside a text is not the end of a record.
        let bank = (1...30).map { "{\"id\":\"b\($0)\",\"question\":\"Question \($0)?\",\"opener\":\"First\u{2028}line \($0).\",\"conflict\":\($0 == 3)}" }
        let d = try folder([
            "bank.jsonl": bank.joined(separator: "\n") + "\n\nnot json\n",
            "facts.jsonl": """
            {"id":"f1","kind":"number","text":"The import reads 12 file types.","value":"12","sources":[{"kind":"prep","ref":"prep:L4","quote":"12 file types"}]}
            {"id":"f2","kind":"name","text":"Omar leads support.","value":"Omar","origin":"general-core facts f002","sources":[]}
            {"id":"f3","kind":"number","text":"Sources disagree on close","value":"9 vs 11","status":"conflict","conflict":[{"value":"9 days"},{"value":"11 days"},{"value":"9 days"}],"sources":[]}
            """,
        ])
        let pack = PrepPack.load(d)
        XCTAssertEqual(pack.questions.map(\.text), (1...30).map { "Question \($0)?" })
        XCTAssertEqual(pack.questions.dropFirst().first?.firstLine, "First\u{2028}line 2.")
        XCTAssertEqual(pack.questions.indices.filter { pack.questions[$0].conflict }, [2])
        XCTAssertEqual(pack.facts.count, 3)
        XCTAssertEqual(pack.facts.first?.sources, [.init(ref: "prep:L4", quote: "12 file types")])
        XCTAssertEqual(pack.facts.map(\.general), [false, true, false])
        XCTAssertEqual(pack.facts.last?.conflict, ["9 days", "11 days"])
        XCTAssertTrue(pack.checks.isEmpty)
    }

    func testTheReviewGivesConflictsWithBothSidesAndWhatHeCanActOn() throws {
        let checks = PrepPack.checks(review: """
        # Verse prep review: x

        ## ⚠ Conflicts to resolve

        2 figure(s) differ between sources.

        ### c1 (number) close
        - `9 days` <- `prep:L34` "It took "about" 9 days."
        - `11 days` <- `vault:projects/ledger.md` "11 days"
        - Used by: fact f004

        ### c2 (date) start
        - `1 March` <- `prep:L41` "1 March"

        ## Warnings
        - pack cap: 12 entries are not in the cached pack
        - the pack limit of 9000 tokens: 2 answers are not in the pack
        - budget stop: 1 of 9 sections skipped

        ## Not in the live pack, or shortened there

        - L52: Why this date? (answer only)

        ## Can he say it?

        - L60: the answer has 24 words (at most 18): We will ...

        ## Answer bank

        ### b001 (en) What is the date?
        - **SAY:** Friday.
        """)
        XCTAssertEqual(checks.map(\.text), ["close", "start", "budget stop: 1 of 9 sections skipped", "Why this date? (answer only)",
                                           "the answer has 24 words (at most 18): We will ..."])
        let first = try XCTUnwrap(checks.first)
        XCTAssertEqual(first.sides.map(\.value), ["9 days", "11 days"])
        XCTAssertEqual(first.sides.first?.source, .init(ref: "prep:L34", quote: #"It took "about" 9 days."#))
        XCTAssertEqual(checks.map(\.line), [nil, nil, nil, 52, 60])
        XCTAssertEqual(PrepPack.checks(review: "## Answer bank\n- a line\n"), [])
    }

    /// The bank keeps three points; the pack of a note has every point, the follow-up questions, the topics and the parts that are neither.
    func testTheWholeNoteIsThere() throws {
        let pack = """
        # Northwind weekly

        ## MEETING
        - Goal: agree on the date.

        ## DO NOT SAY (from the prep note. Never state any of these.)
        - the name of the pilot customer (instead: one of our customers) | prep:L9

        ## FACTS
        [f001] The import tool reads 12 file types.

        ## POSITIONS (from the prep note)
        - One release a week.

        ## MY QUESTIONS (what the owner wants to ask them)
        - Who decides about the date?
        [b009] Q: Do you have questions for us?
        A: Yes, two.

        ## MY UPDATE (the owner's own status for this meeting)
        ### Today
        - I write the error messages.

        ## ANSWER BANK (prepared answers by topic)
        ### The import tool
        [b001] Q: Is it ready?
        A: Yes, for the pilot.
        - One.
        - Two.
        - Three.
        - Four.
          Q: When can we launch? A: After the pilot.
        ### The team
        - Plain text of the topic.
        [b002] Q: Who tests it?
        A: Dana and I.

        ## GLOSSARY
        [g001] dry run: an import that writes nothing
        """
        let d = try folder(["pack.md": pack, "bank.jsonl": """
        {"id":"b001","question":"Is it ready?","opener":"Yes, for the pilot.","points":["One.","Two.","Three."]}
        {"id":"b002","question":"Who tests it?","opener":"Dana and I.","points":[]}
        {"id":"b007","question":"Cut from the pack?","opener":"Yes.","points":["Still here."]}
        """])
        let p = PrepPack.load(d)
        XCTAssertEqual(p.questions.map(\.topic), ["The import tool", "The team", ""])
        XCTAssertEqual(p.questions[0].points, ["One.", "Two.", "Three.", "Four."])
        XCTAssertEqual(p.questions[0].followUps, ["Q: When can we launch? A: After the pilot."])
        XCTAssertEqual(p.questions[1].points, [], "the text of the topic belongs to no answer")
        XCTAssertEqual(p.questions[2].points, ["Still here."])
        XCTAssertEqual(p.parts.map(\.kind), [.meeting, .mine, .update, .positions, .never, .terms])
        XCTAssertEqual(p.parts.first { $0.kind == .never }?.lines, ["the name of the pilot customer (instead: one of our customers)"])
        XCTAssertEqual(p.parts.first { $0.kind == .mine }?.lines, ["Who decides about the date?", "Do you have questions for us?", "Yes, two."])
        XCTAssertEqual(p.parts.first { $0.kind == .terms }?.lines, ["dry run: an import that writes nothing"])
        XCTAssertEqual(p.parts.first { $0.kind == .update }?.lines, ["Today", "I write the error messages."])
    }

    func testAFolderWithoutPrepIsEmpty() throws {
        XCTAssertTrue(PrepPack.load(try folder([:])).isEmpty)
    }

    func testSourcesAreNamedInHisWords() {
        func label(_ ref: String) -> String { PrepPack.Source(ref: ref, quote: "").label }
        XCTAssertEqual(label("prep:L12"), L10n.tr("Note, line \("12")"))
        XCTAssertEqual(label("vault:projects/a/harbor-plan.md"), L10n.tr("Vault: \("harbor-plan")"))
        XCTAssertEqual(label("me:m9"), L10n.tr("Your profile"))
        XCTAssertEqual(label("odd"), "odd")
        let two = PrepPack.Fact(text: "x", sources: [.init(ref: "prep:L1", quote: ""), .init(ref: "prep:L1", quote: "again"), .init(ref: "me:m1", quote: "")])
        XCTAssertEqual(PrepPackView.sourceLabel(two), label("prep:L1") + " +1")
    }

    func testAListHidesNothingWithoutAButtonThatShowsIt() {
        typealias L = HomeCappedList<String, Text>
        XCTAssertEqual(L.shown(0, cap: 8), 0)
        XCTAssertEqual(L.shown(8, cap: 8), 8)
        XCTAssertEqual(L.shown(9, cap: 8), 9, "a button would take the place of the one line it hides")
        XCTAssertEqual(L.shown(10, cap: 8), 8)
        // A paragraph section has no cap.
        XCTAssertEqual(L.shown(40, cap: .max - 1), 40)
    }

    /// "Show all" makes the list grow to every row.
    func testShowAllShowsEveryRow() throws {
        _ = NSApplication.shared
        var drawn = Set<Int>()
        let host = NSHostingView(rootView: HomeCappedList(Array(0..<20), cap: 5) { i in Text(verbatim: "\(i)").onAppear { drawn.insert(i) } }.frame(width: 300, alignment: .leading))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 900), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        settle()
        XCTAssertEqual(drawn, Set(0..<5))
        // The button is the only control: a click on each line under the rows finds it.
        for y in stride(from: 0, to: host.bounds.height, by: 10) where drawn.count == 5 {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: host.convert(NSPoint(x: 20, y: y), to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
                window.sendEvent(try XCTUnwrap(event))
                settle()
            }
        }
        XCTAssertEqual(drawn, Set(0..<20))
    }

    /// Every state of the shared parts on one picture, light, dark and with Increase Contrast. Runs only with `VERSE_RENDER_PARTS=<dir>`.
    func testRenderTheSharedParts() async throws {
        guard let out = ProcessInfo.processInfo.environment["VERSE_RENDER_PARTS"], !out.isEmpty else { throw XCTSkip("VERSE_RENDER_PARTS not set") }
        _ = NSApplication.shared
        let dir = URL(fileURLWithPath: out, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, dark, contrast) in [("light", false, false), ("dark", true, false), ("light-contrast", false, true), ("dark-contrast", true, true)] {
            let ink = VT.Window(dark: dark, increaseContrast: contrast)
            let size = CGSize(width: 760, height: 470)
            let view = Parts().padding(28).frame(width: size.width, height: size.height, alignment: .topLeading).background(ink.background)
                .environment(\.homeInk, ink).environment(\.colorScheme, dark ? .dark : .light)
            try await HomeRender.capture(view, size: size, dark: dark, to: dir.appendingPathComponent("parts-\(name).png"))
        }
    }

    private struct Parts: View {
        @Environment(\.homeInk) private var ink

        var body: some View {
            VStack(alignment: .leading, spacing: 18) {
                Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 14) {
                    GridRow { ForEach(["Rest", "Hover", "Pressed", "Focus", "Off"], id: \.self) { Text(verbatim: $0).font(VT.Font.caption).foregroundStyle(ink.tertiary) } }
                    ForEach([HomeButtonRole.primary, .secondary, .quiet], id: \.self) { role in
                        GridRow {
                            label.modifier(HomeControlChrome(role: role))
                            label.modifier(HomeControlChrome(role: role, hover: true))
                            label.modifier(HomeControlChrome(role: role, hover: true, pressed: true))
                            label.modifier(HomeControlChrome(role: role, focused: true))
                            label.modifier(HomeControlChrome(role: role, enabled: false))
                        }
                    }
                }
                HomeDetailHeader(title: "Harbor weekly", meta: "Prepared · Today 08:10") { EmptyView() } actions: {
                    HomeButton("Use for the next call", role: .primary) {}
                    HomeButton("Ask", symbol: "bubble.left.and.text.bubble.right") {}
                }
                HomeEmptyState(symbol: "text.page", title: "Nothing prepared", text: "This session has no questions and no facts yet.")
            }
        }

        private var label: some View { Text(verbatim: "Save to vault").fixedSize() }
    }
}
