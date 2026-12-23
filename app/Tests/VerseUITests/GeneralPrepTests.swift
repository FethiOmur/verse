import Foundation
import VerseTurns
@testable import VerseUI
import XCTest

/// The standing general prep: seeding unprepared folders, and keeping `general-core` out of the pickers.
@MainActor
final class GeneralPrepTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!
    private var now: Date { ISO8601DateFormatter().date(from: "2026-10-16T14:32:10Z")! }

    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("verse-general-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// A fictional general prep: pack, bank (2 answers), glossary; no facts or snippets.
    private func makeGeneral(_ r: URL, pack: String = "# Fixture pack\nAcme Widgets\n") throws {
        let d = r.appendingPathComponent("general-core", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try pack.write(to: d.appendingPathComponent("pack.md"), atomically: true, encoding: .utf8)
        try "{\"q\":\"Why Acme?\"}\n{\"q\":\"Describe a widget.\"}\n".write(to: d.appendingPathComponent("bank.jsonl"), atomically: true, encoding: .utf8)
        try "{\"term\":\"widget\"}\n".write(to: d.appendingPathComponent("glossary.jsonl"), atomically: true, encoding: .utf8)
    }

    private func read(_ r: URL, _ name: String, _ f: String) -> String? {
        try? String(contentsOf: r.appendingPathComponent(name).appendingPathComponent(f), encoding: .utf8)
    }

    /// A new unprepared session folder, then what he calls it.
    private func adhoc(_ r: URL, _ types: CallType..., use: Bool = true) throws -> String {
        let n = try SessionCatalog.createAdhoc(now: now, route: .room, lang: "en", root: r, timeZone: utc)
        for t in types { GeneralPrep.callTypeChanged(to: t, in: SessionCatalog.url(n, root: r), root: r, use: use, personaOn: false) }
        return n
    }

    func testAnUnpreparedCallIsWorkAndHoldsNoPrep() throws {
        let r = try root()
        try makeGeneral(r)
        let plan = try QuickStart.plan(now: now, facts: .init(), events: [], remembered: [:], sessions: [], lang: "en", root: r, timeZone: utc)
        XCTAssertEqual(plan.mode, SessionMode.unprepared)
        XCTAssertEqual(read(r, plan.session, "pack.md"), "")
        XCTAssertNil(read(r, plan.session, "bank.jsonl"))
        XCTAssertEqual(CallFile.type(in: SessionCatalog.url(plan.session, root: r)), .work)
    }

    func testAnInterviewGetsTheGeneralPrepAndGivesItBack() throws {
        let r = try root()
        try makeGeneral(r)
        let n = try adhoc(r, .interview)
        XCTAssertEqual(read(r, n, "pack.md"), "# Fixture pack\nAcme Widgets\n")
        XCTAssertEqual(read(r, n, "bank.jsonl")?.split(separator: "\n").count, 2)
        XCTAssertNotNil(read(r, n, "glossary.jsonl"))
        XCTAssertNil(read(r, n, "facts.jsonl"), "files that do not exist in general-core are not invented")
        let dir = SessionCatalog.url(n, root: r)
        XCTAssertEqual(AdhocMeta.read(sessionDir: dir)?.base, "general-core")
        XCTAssertEqual(AdhocMeta.read(sessionDir: dir)?.mode, "unprepared")
        // A copy: a later rebuild of general-core leaves the past session alone.
        try "changed".write(to: r.appendingPathComponent("general-core/pack.md"), atomically: true, encoding: .utf8)
        XCTAssertEqual(read(r, n, "pack.md"), "# Fixture pack\nAcme Widgets\n")
        XCTAssertTrue(HomeSession.load(name: n, root: r).unprepared)

        for type in [CallType.work, .personal] {
            GeneralPrep.callTypeChanged(to: .interview, in: dir, root: r, use: true, personaOn: false)
            GeneralPrep.callTypeChanged(to: type, in: dir, root: r, use: true, personaOn: false)
            XCTAssertEqual(read(r, n, "pack.md"), "", "the brain needs the file, empty")
            XCTAssertNil(read(r, n, "bank.jsonl"))
            XCTAssertNil(AdhocMeta.read(sessionDir: dir)?.base)
        }
    }

    /// Classic answers read a short pack of their own beside the whole note.
    func testTheShortPackComesAndGoesWithTheGeneralPrep() throws {
        for standing in [true, false] {
            let r = try root()
            try makeGeneral(r)
            let short = r.appendingPathComponent("general-core/pack-classic.md")
            try "short".write(to: short, atomically: true, encoding: .utf8)
            let n = try adhoc(r, .interview)
            XCTAssertEqual(read(r, n, "pack-classic.md"), "short")
            // The standing prep was compiled again without one while the call ran.
            if !standing { try FileManager.default.removeItem(at: short) }
            GeneralPrep.callTypeChanged(to: .work, in: SessionCatalog.url(n, root: r), root: r, use: true, personaOn: false)
            XCTAssertNil(read(r, n, "pack-classic.md"), "standing: \(standing)")
            XCTAssertEqual(read(r, n, "pack.md"), "")
        }
    }

    func testWhatHePreparedHimselfStaysWhateverTheType() throws {
        let r = try root()
        try makeGeneral(r)
        let own = r.appendingPathComponent("harbor-review", isDirectory: true)
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        try "own pack".write(to: own.appendingPathComponent("pack.md"), atomically: true, encoding: .utf8)
        for t in CallType.allCases { GeneralPrep.callTypeChanged(to: t, in: own, root: r, use: true, personaOn: false) }
        XCTAssertEqual(read(r, "harbor-review", "pack.md"), "own pack")
        XCTAssertNil(read(r, "harbor-review", "bank.jsonl"))
    }

    func testToggleOffOrMissingOrEmptyGivesAnEmptyPack() throws {
        let r = try root()
        try makeGeneral(r)
        let off = try adhoc(r, .interview, use: false)
        XCTAssertEqual(read(r, off, "pack.md"), "")
        XCTAssertNil(AdhocMeta.read(sessionDir: SessionCatalog.url(off, root: r))?.base)

        let empty = try root()
        let none = try adhoc(empty, .interview)
        XCTAssertEqual(read(empty, none, "pack.md"), "")
        XCTAssertNil(AdhocMeta.read(sessionDir: SessionCatalog.url(none, root: empty))?.base)

        let blank = try root()
        try makeGeneral(blank, pack: "")
        let b = try adhoc(blank, .interview)
        XCTAssertEqual(read(blank, b, "pack.md"), "")
        XCTAssertNil(read(blank, b, "bank.jsonl"))
    }

    func testGeneralCoreIsHiddenFromPickerAndSessionsPage() throws {
        let r = try root()
        try makeGeneral(r)
        let other = r.appendingPathComponent("acme-interview", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try "pack".write(to: other.appendingPathComponent("pack.md"), atomically: true, encoding: .utf8)
        let c = VerseController(settings: AppSettings(defaults: TestDefaults.make()))
        c.sessionsRoot = r
        c.refreshSessions()
        // The picker, the calendar mapping and Start prepared all read this list.
        XCTAssertEqual(c.sessions, ["acme-interview"])
        XCTAssertEqual(HomeSessionsModel(root: r).sessions.map(\.name), ["acme-interview"])
    }

    func testStatusText() throws {
        let r = try root()
        XCTAssertNil(GeneralPrep.status(root: r))
        try makeGeneral(r)
        let s = try XCTUnwrap(GeneralPrep.status(root: r))
        XCTAssertEqual(s.answers, 2)
        XCTAssertTrue(s.text().hasPrefix("2 answers · built "))
    }

    func testSettingDefaultsOn() {
        let d = TestDefaults.make()
        XCTAssertTrue(AppSettings(defaults: d).useGeneralPrep)
    }
}
