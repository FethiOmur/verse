import Foundation
import VerseTurns
@testable import VerseUI
import XCTest

/// "Last time" on a prepared session: which earlier session it reads, and what it takes from it. Invented names only.
final class LastTimeTests: XCTestCase {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("verse-lasttime-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    @discardableResult
    private func session(_ name: String, in r: URL, created: String, summary: String? = nil, transcript: String? = nil) throws -> URL {
        let d = r.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        func write(_ file: String, _ text: String) throws { try Data(text.utf8).write(to: d.appendingPathComponent(file)) }
        try write("pack.md", "pack")
        try write("meta.json", #"{"created_at":"\#(created)"}"#)
        if let summary { try write("summary.md", summary) }
        if let transcript { try write("transcript.jsonl", transcript) }
        return d
    }

    private func notes(_ action: String) -> String { "# Meeting summary\n\n## Summary\n\nShort.\n\n## Actions\n\n- \(action)\n" }

    func testTheNewestEarlierSessionOfTheSeriesIsRead() throws {
        let r = try root()
        try session("harbor-daily-2026-03-01", in: r, created: "2026-03-01T08:00:00Z", summary: notes("one"))
        try session("harbor-daily-2026-03-02-v2", in: r, created: "2026-03-02T08:00:00Z", summary: notes("two"))
        try session("harbor-daily-2026-03-03", in: r, created: "2026-03-03T08:00:00Z")
        try session("harbor-daily-2026-03-04", in: r, created: "2026-03-04T08:00:00Z", summary: notes("four"))
        try session("harbor-review-2026-03-02", in: r, created: "2026-03-02T12:00:00Z", summary: notes("another meeting"))
        XCTAssertEqual(LastTime.find(for: "harbor-daily-2026-03-03", root: r, owner: "Dana")?.otherActions, ["two"], "not a later one, not another series")
        XCTAssertNil(LastTime.find(for: "harbor-daily-2026-03-01", root: r, owner: "Dana"), "the first of its series")
        XCTAssertNil(LastTime.find(for: "harbor-review-2026-03-02", root: r, owner: "Dana"))
    }

    func testASummaryThatSaysNothingOrCannotBeReadIsPassedOver() throws {
        let r = try root()
        try session("harbor-daily-2026-03-01", in: r, created: "2026-03-01T08:00:00Z", summary: notes("one"))
        try session("harbor-daily-2026-03-02", in: r, created: "2026-03-02T08:00:00Z", summary: "## Summary\n\n(not available)\n\n## Actions\n\n- (none)\n")
        let broken = try session("harbor-daily-2026-03-03", in: r, created: "2026-03-03T08:00:00Z")
        try Data([0xFF, 0xFE, 0xC3, 0x28]).write(to: broken.appendingPathComponent("summary.md"))
        try session("harbor-daily-2026-03-04", in: r, created: "2026-03-04T08:00:00Z")
        XCTAssertEqual(LastTime.find(for: "harbor-daily-2026-03-04", root: r, owner: "Dana")?.session, "harbor-daily-2026-03-01")
    }

    /// The call was started again for a minute: what the longer start before it left is still open.
    func testWhatAnEarlierRunLeftIsNotForgotten() throws {
        let r = try root()
        try session("harbor-daily-2026-03-01", in: r, created: "2026-03-01T08:00:00Z", summary:
            "## Summary\n\nBye.\n\n## Actions\n\n- (none)\n\n## Earlier run, 2026-03-01 09:00\n\nLong.\n\n### Actions\n\n- Dana — call Omar\n\n### Open questions\n\n- Which depot?\n")
        try session("harbor-daily-2026-03-02", in: r, created: "2026-03-02T08:00:00Z")
        let last = LastTime.find(for: "harbor-daily-2026-03-02", root: r, owner: "Dana")
        XCTAssertEqual(last?.mine, ["Call Omar"])
        XCTAssertEqual(last?.open, ["Which depot?"])
    }

    func testHisOwnActionsAreApartAndCountersStayOut() throws {
        let r = try root()
        try session("harbor-daily-2026-03-01", in: r, created: "2026-03-01T08:00:00Z", summary: """
        ## Summary

        Short.

        ## Decisions

        - Ship on Friday

        ## Actions

        - Omar — ask support
        - Dana — send the notes
        - Dana, Omar — book the room
        - Clean up the board

        ## Open questions

        - Who tests it?

        ## Conflicts with the fact sheet

        - 9 days, not 11

        ## Metrics

        - Follow my answer: 0 divergences
        """)
        try session("harbor-daily-2026-03-02", in: r, created: "2026-03-02T08:00:00Z")
        let last = try XCTUnwrap(LastTime.find(for: "harbor-daily-2026-03-02", root: r, owner: "Dana Reyes"))
        XCTAssertEqual(last.mine, ["Send the notes", "Dana, Omar — book the room"])
        XCTAssertEqual(last.otherActions, ["Omar — ask support", "Clean up the board"])
        XCTAssertEqual(last.open, ["Who tests it?"])
        XCTAssertEqual(last.decisions, ["Ship on Friday"])
    }

    func testAnActionIsHisOnlyWithHisNameInFront() {
        XCTAssertEqual(LastTime.mine("Dana: call Omar", owner: "Dana Reyes"), "Call Omar")
        XCTAssertNil(LastTime.mine("Omar — call Dana", owner: "Dana Reyes"))
        XCTAssertNil(LastTime.mine("Danae — call Omar", owner: "Dana Reyes"))
        XCTAssertNil(LastTime.mine("Call Dana", owner: "Dana Reyes"))
        XCTAssertNil(LastTime.mine("Dana — call Omar", owner: ""))
    }

    /// The prep is often made the evening before; the date is the call's.
    func testTheDateIsWhenTheCallBegan() throws {
        let r = try root()
        try session("harbor-daily-2026-03-02", in: r, created: "2026-03-01T20:00:00Z", summary: notes("one"),
                    transcript: #"{"run_start":1772442000.5,"speaker":"remote","text":"Hi","turn_id":"r1"}"# + "\n")
        try session("harbor-daily-2026-03-03", in: r, created: "2026-03-02T20:00:00Z", summary: notes("two"))
        try session("harbor-daily-2026-03-04", in: r, created: "2026-03-03T20:00:00Z")
        XCTAssertEqual(LastTime.find(for: "harbor-daily-2026-03-03", root: r, owner: "")?.date, Date(timeIntervalSince1970: 1_772_442_000.5))
        XCTAssertEqual(LastTime.find(for: "harbor-daily-2026-03-04", root: r, owner: "")?.date, ISO8601DateFormatter().date(from: "2026-03-02T20:00:00Z"),
                       "without a transcript: when it was made")
    }

    func testContinuesFromWinsOverTheNameAndCanBeCleared() throws {
        let r = try root()
        try session("harbor-daily-2026-03-01", in: r, created: "2026-03-01T08:00:00Z", summary: notes("one"))
        let picked = try session("harbor-planning", in: r, created: "2026-02-20T08:00:00Z", summary: notes("the plan"))
        let d = try session("harbor-daily-2026-03-02", in: r, created: "2026-03-02T08:00:00Z")
        XCTAssertTrue(CallFile.save(.work, in: d))
        func last() -> String? { LastTime.find(for: "harbor-daily-2026-03-02", root: r, owner: "")?.session }
        XCTAssertEqual(last(), "harbor-daily-2026-03-01")
        XCTAssertTrue(CallFile.saveContinuesFrom("harbor-planning", in: d))
        XCTAssertEqual(last(), "harbor-planning")
        XCTAssertEqual(CallFile.type(in: d), .work, "the call type in the same file stays")
        try FileManager.default.removeItem(at: picked)
        XCTAssertEqual(last(), "harbor-daily-2026-03-01", "a picked session that is gone")
        XCTAssertTrue(CallFile.saveContinuesFrom("", in: d))
        XCTAssertNil(last(), "he picked Nothing")
        XCTAssertTrue(CallFile.saveContinuesFrom(nil, in: d))
        XCTAssertEqual(last(), "harbor-daily-2026-03-01")
        XCTAssertEqual(CallFile.type(in: d), .work)
    }

    func testTheChoicesAreTheEarlierCallsAndThePickedOne() throws {
        let r = try root()
        try session("harbor-daily-2026-03-01", in: r, created: "2026-03-01T08:00:00Z", summary: notes("one"))
        try session("harbor-planning", in: r, created: "2026-03-02T08:00:00Z", summary: notes("the plan"))
        try session("harbor-daily-2026-03-03", in: r, created: "2026-03-03T08:00:00Z")
        try session("harbor-review", in: r, created: "2026-03-04T08:00:00Z", summary: notes("later"))
        func choices(_ s: String, _ picked: String?) -> [String] { LastTime.choices(for: s, picked: picked, root: r) }
        let earlier = ["harbor-planning", "harbor-daily-2026-03-01"]
        for picked in [nil, "", "harbor-planning"] { XCTAssertEqual(choices("harbor-daily-2026-03-03", picked), earlier) }
        XCTAssertEqual(choices("harbor-daily-2026-03-03", "harbor-review"), earlier + ["harbor-review"])
        XCTAssertEqual(choices("harbor-daily-2026-03-01", ""), [], "the first call has nothing to continue from")
    }

    func testLastTimeHasAPlaceInThePrepTabOrOnAnEmptyPage() {
        func place(_ summary: Bool, _ transcript: Bool, _ prep: Bool) -> Bool {
            SessionsDetailTab.hasLastTime(hasSummary: summary, hasTranscript: transcript, hasPrep: prep)
        }
        XCTAssertTrue(place(false, false, false))
        XCTAssertTrue(place(true, true, true))
        XCTAssertFalse(place(true, true, false), "a call that was held without a prep shows its debrief and transcript only")
        XCTAssertFalse(place(false, true, false))
    }

    func testAnUnpreparedCallIsInNoSeries() throws {
        let r = try root()
        try session("adhoc-20260301-1100-meeting", in: r, created: "2026-03-01T11:00:00Z", summary: notes("one"))
        try session("adhoc-20260302-1100-meeting", in: r, created: "2026-03-02T11:00:00Z")
        XCTAssertNil(LastTime.find(for: "adhoc-20260302-1100-meeting", root: r, owner: ""))
    }
}
