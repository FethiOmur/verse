import Foundation
import XCTest
@testable import VerseSpeech

/// The token -> result logic of the Nemotron engine, without the model.
final class NemotronTrackerTests: XCTestCase {
    private func tok(_ s: String, _ t: Double) -> NemotronToken { NemotronToken(text: s, start: t, end: t + 0.08) }

    /// "What is the main risk?" as SentencePiece pieces.
    private var question: [NemotronToken] {
        [tok("\u{2581}What", 0.1), tok("\u{2581}is", 0.4), tok("\u{2581}the", 0.6), tok("\u{2581}main", 0.8),
         tok("\u{2581}ri", 1.1), tok("sk", 1.2)]
    }

    func testVolatileGrowsWordByWord() {
        var t = NemotronUtteranceTracker()
        let q = question
        XCTAssertEqual(t.ingest(Array(q[0..<2])).map(\.text), ["What is"])
        let more = t.ingest(Array(q[0..<5]))
        XCTAssertEqual(more.map(\.text), ["What is the main ri"], "partial last word is shown, as in a live display")
        XCTAssertTrue(more.allSatisfy { !$0.isFinal })
        XCTAssertEqual(t.ingest(q).map(\.text), ["What is the main risk"])
    }

    func testFinalWaitsForSilenceAndDecodedAudio_notForPunctuation() {
        var t = NemotronUtteranceTracker()
        _ = t.ingest(question)
        // Silence too short.
        XCTAssertNil(t.finalIfDue(silenceRun: 0.3, lastVoicedEnd: 1.3, decodedEnd: 2.0))
        // Silence long enough but the decoder has not yet passed the end of speech + margin.
        XCTAssertNil(t.finalIfDue(silenceRun: 0.6, lastVoicedEnd: 1.3, decodedEnd: 1.4))
        let f = t.finalIfDue(silenceRun: 0.6, lastVoicedEnd: 1.3, decodedEnd: 1.68)
        XCTAssertEqual(f?.text, "What is the main risk")
        XCTAssertEqual(f?.isFinal, true)
        XCTAssertNil(t.finalIfDue(silenceRun: 5, lastVoicedEnd: 1.3, decodedEnd: 9), "one final per utterance")
    }

    /// Every result as text, a final marked with "." in front and a completion with "+added" behind.
    private func shown(_ rs: [EngineResult]) -> [String] { rs.map { ($0.isFinal ? "." : "") + $0.text + ($0.added.map { "+" + $0 } ?? "") } }

    /// The model writes the "?" only when the next speech starts: it completes the final, over the same audio.
    func testALateQuestionMarkCompletesTheFinalAndTheNextUtteranceStartsClean() throws {
        for mark in ["?", ".", "!", "\u{2581}?"] {
            var t = NemotronUtteranceTracker()
            var all = question
            _ = t.ingest(all)
            let final = try XCTUnwrap(t.finalIfDue(silenceRun: 1, lastVoicedEnd: 1.3, decodedEnd: 2))
            all.append(tok(mark, 5.0))
            let late = t.ingest(all)
            let sign = String(mark.last!)
            XCTAssertEqual(shown(late), [".What is the main risk\(sign)+\(sign)"])
            XCTAssertEqual(late.first?.start, final.start)
            XCTAssertEqual(late.first?.end, final.end, "the mark is no sound")
            XCTAssertFalse(t.isOpen)
            all.append(tok("\u{2581}Thanks", 5.2))
            XCTAssertEqual(shown(t.ingest(all)), ["Thanks"], "the mark is told once")
        }
    }

    func testOtherSignsAfterAFinalChangeNothing() {
        var t = NemotronUtteranceTracker()
        _ = t.ingest(question)
        _ = t.finalizeOpen()
        XCTAssertEqual(shown(t.ingest(question + [tok(",", 5), tok("\u{2581}yes", 5.2)])), ["yes"])
        var first = NemotronUtteranceTracker()
        XCTAssertEqual(shown(first.ingest([tok("?", 0.1)])), [])
        XCTAssertEqual(shown(first.ingest([tok("?", 0.1), tok("\u{2581}Hello", 0.4)])), ["Hello"], "nothing was said before it")
    }

    func testALoneWordStartMarkerStartsTheNextWord() {
        var t = NemotronUtteranceTracker()
        XCTAssertEqual(shown(t.ingest(question + [tok("\u{2581}", 1.4), tok("now", 1.5)])), ["What is the main risk now"])
        // Also when the utterance ends right after the marker.
        var cut = NemotronUtteranceTracker()
        let all = question + [tok("\u{2581}", 1.4)]
        _ = cut.ingest(all)
        XCTAssertEqual(cut.finalizeOpen()?.text, "What is the main risk")
        XCTAssertEqual(shown(cut.ingest(all + [tok("now", 3)])), ["now"])
    }

    /// The speaker paused inside a word, and the utterance ended there.
    func testTheRestOfAWordAfterAFinalJoinsThatWord() {
        var t = NemotronUtteranceTracker()
        var all = [tok("\u{2581}the", 0.1), tok("\u{2581}migra", 0.4)]
        _ = t.ingest(all)
        let final = t.finalizeOpen()
        all += [tok("tion", 1.2)]
        let rest = t.ingest(all)
        XCTAssertEqual(shown(rest), [".the migration+tion"])
        XCTAssertEqual(rest.first?.end, final?.end)
        all += [tok("?", 1.9), tok("\u{2581}So", 2)]
        XCTAssertEqual(shown(t.ingest(all)), [".the migration?+?", "So"])
        var s = NemotronUtteranceTracker()
        all = [tok("\u{2581}what", 0.1)]
        _ = s.ingest(all)
        _ = s.finalizeOpen()
        all += [tok("'", 1)]
        XCTAssertEqual(shown(s.ingest(all)), [])
        all += [tok("s", 1.1)]
        XCTAssertEqual(shown(s.ingest(all)), [".what's+'s"])
    }

    func testPunctuationInsideAnOpenUtteranceAttachesToTheWord() {
        var t = NemotronUtteranceTracker()
        let r = t.ingest(question + [tok("?", 1.5)])
        XCTAssertEqual(r.last?.text, "What is the main risk?")
    }

    func testResumeBeforeFinalSettlesTheOldUtteranceOnly() {
        var t = NemotronUtteranceTracker()
        _ = t.ingest(question)
        let f = t.finalizeOpen()
        XCTAssertEqual(f?.text, "What is the main risk")
        let next = t.ingest(question + [tok("\u{2581}Yes", 3.0)])
        XCTAssertEqual(next.map(\.text), ["Yes"])
    }

    func testLongUtteranceIsSplitKeepingTheLastWord() {
        var t = NemotronUtteranceTracker()
        t.maxUtteranceSeconds = 2
        var toks: [NemotronToken] = []
        var outs: [EngineResult] = []
        for i in 0..<10 {
            toks.append(tok("\u{2581}w\(i)", Double(i) * 0.5))
            outs += t.ingest(toks)
        }
        let finals = outs.filter(\.isFinal)
        XCTAssertFalse(finals.isEmpty)
        let tail = t.finalizeOpen()?.text ?? ""
        let joined = (finals.map(\.text) + [tail]).joined(separator: " ")
        XCTAssertEqual(joined, (0..<10).map { "w\($0)" }.joined(separator: " "), "no word lost or repeated across splits")
    }

    func testSilenceTrackerAndUtteranceCounters() {
        var s = SilenceTracker()
        XCTAssertTrue(s.add(rms: 0.1, duration: 0.01))
        XCTAssertFalse(s.add(rms: 0.0, duration: 0.5))
        XCTAssertEqual(s.run, 0.5, accuracy: 1e-9)
        XCTAssertEqual(s.lastVoicedEnd, 0.01, accuracy: 1e-9)
        s.add(rms: 0.1, duration: 0.01)
        XCTAssertEqual(s.run, 0)
    }

    func testSessionDefaultKind() {
        XCTAssertEqual(EngineFactory.sessionDefaultKind(for: "en"), .auto)
        XCTAssertEqual(EngineFactory.sessionDefaultKind(for: "it"), .speechTranscriber)
        XCTAssertEqual(EngineFactory.sessionDefaultKind(for: "tr"), .dictationTranscriber)
        XCTAssertNil(ListenConfig(lang: "en").engineKind, "nil means: use the session default (.auto for en)")
        XCTAssertThrowsError(try EngineFactory.make(lang: "it", kind: .nemotron), "Nemotron is English only")
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("no-such-model-\(UUID().uuidString)")
        XCTAssertThrowsError(try EngineFactory.make(lang: "en", kind: .nemotron, nemotronModelDir: missing))
    }
}
