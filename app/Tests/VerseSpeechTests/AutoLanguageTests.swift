import Foundation
@testable import VerseSpeech
import XCTest

/// Interim AUTO language (spec 2.5): text language identification and the detector's hysteresis. Fictional sentences; no audio.
final class AutoLanguageTests: XCTestCase {

    // MARK: sentences

    static let en1 = "We shipped the new routing service last week and it works well"
    static let en2 = "The migration finished on Tuesday and nobody noticed any downtime"
    static let en3 = "So the routing service has a queue and a worker and a small cache"
    static let it1 = "Abbiamo spostato il servizio di instradamento la settimana scorsa e funziona bene"
    static let it2 = "La migrazione è finita martedì e nessuno ha notato interruzioni"
    static let it3 = "Ciao come stai oggi vorrei sapere di più sul tuo ultimo progetto"
    static let tr1 = "Bana en gurur duyduğun projeyi anlatır mısın"
    /// Italian with English loanwords: still an Italian sentence.
    static let itLoan = "Poi usiamo React e machine learning per TrailHead"
    /// Fictional example of the half-Italian text an Italian recognizer makes of English speech.
    static let garbledIt = "la sera very easy in English, Englishable"
    static let cleanEn = "so tell me a little bit about how you spend the weekend"

    func fin(_ text: String, _ start: Double, _ end: Double, lang: String = "it", channel: Channel = .remote,
             confidence: Double? = nil, shadow: Bool = false) -> LangFinal {
        LangFinal(channel: channel, lang: lang, text: text, start: start, end: end, confidence: confidence, shadow: shadow)
    }

    /// Feeds finals (each at its own end time) and returns the first decision.
    func feed(_ d: inout AutoLanguageDetector, _ finals: [LangFinal]) -> AutoLangDecision? {
        for f in finals {
            d.note(f)
            if let x = d.advance(to: f.end + 0.1) { return x }
        }
        return nil
    }

    // MARK: text identification

    func testTheThreeLanguagesAreIdentifiedConfidently() {
        for (text, lang) in [(Self.en1, "en"), (Self.it1, "it"), (Self.tr1, "tr"), (Self.itLoan, "it")] {
            let g = LanguageID.guess(text)
            XCTAssertEqual(g?.lang, lang, text)
            XCTAssertGreaterThanOrEqual(g?.confidence ?? 0, 0.8, text)
        }
    }

    func testShortTextIsNotJudgedAndTheEngineLanguageStands() {
        XCTAssertNil(LanguageID.guess("Okay thanks"))
        XCTAssertNil(LanguageID.guess("Perché no"))
        XCTAssertEqual(LanguageID.turnLang("Okay thanks", engineLang: "it"), "it", "two words: the engine's language")
        XCTAssertEqual(LanguageID.turnLang(Self.en1, engineLang: "it"), "en", "an English question in an Italian session")
        XCTAssertEqual(LanguageID.turnLang(Self.it1, engineLang: "en"), "it")
        XCTAssertEqual(LanguageID.turnLang(Self.tr1, engineLang: "en"), "tr")
    }

    func testTurnLangNeedsEightyPercent() {
        // The recognizer gives the garbled text 0.64 for Italian: not enough to name the turn's language.
        let g = LanguageID.guess(Self.garbledIt)
        XCTAssertEqual(g?.lang, "it")
        XCTAssertLessThan(g?.confidence ?? 1, 0.8)
        XCTAssertEqual(LanguageID.turnLang(Self.garbledIt, engineLang: "en"), "en", "unsure: the engine's language")
    }

    // MARK: hysteresis (no shadow: finals are judged at once)

    func testAnItalianSentenceWithLoanwordsIsNotAVoteForEnglish() {
        var d = AutoLanguageDetector(current: "it", auto: true)
        XCTAssertNil(feed(&d, [fin(Self.it1, 0, 4), fin(Self.itLoan, 5, 8), fin(Self.it2, 9, 12)]))
        XCTAssertNil(d.openRun)
    }

    func testOneEnglishFinalInAnItalianCallDoesNotSwitch() {
        var d = AutoLanguageDetector(current: "it", auto: true)
        XCTAssertNil(feed(&d, [fin(Self.it1, 0, 4), fin(Self.en1, 5, 8)]))
        XCTAssertEqual(d.openRun?.lang, "en")
        XCTAssertEqual(d.openRun?.finals, 1)
        // Italian again: the run of English is over.
        XCTAssertNil(feed(&d, [fin(Self.it2, 9, 12)]))
        XCTAssertNil(d.openRun)
        // A second English final alone starts a new run: still no switch.
        XCTAssertNil(feed(&d, [fin(Self.en2, 13, 16)]))
        XCTAssertEqual(d.current, "it")
    }

    func testTwoEnglishFinalsInARowSwitch() {
        var d = AutoLanguageDetector(current: "it", auto: true)
        let x = feed(&d, [fin(Self.it1, 0, 4), fin(Self.en1, 5, 8), fin(Self.en2, 9, 12)])
        XCTAssertEqual(x?.from, "it")
        XCTAssertEqual(x?.to, "en")
        XCTAssertEqual(x?.finals, 2)
        XCTAssertEqual(d.current, "en")
    }

    func testOneLongFinalNeverSwitches() {
        var d = AutoLanguageDetector(current: "en", auto: true)
        XCTAssertNil(feed(&d, [fin(Self.en1, 0, 4, lang: "en"), fin(Self.it1, 5, 17, lang: "en")]), "12 s in one final")
        XCTAssertEqual(d.current, "en")
        XCTAssertEqual(d.openRun?.finals, 1)
    }

    func testTwoShortFinalsWaitForEnoughSpeech() {
        var d = AutoLanguageDetector(current: "it", auto: true)
        XCTAssertNil(feed(&d, [fin(Self.en1, 0, 1.8), fin(Self.en2, 2, 3.8)]), "3.6 s")
        XCTAssertEqual(feed(&d, [fin(Self.en3, 5, 7)])?.to, "en")
    }

    // MARK: an accent is not another language

    /// English with an accent: the engine is unsure of itself (0.45) but writes clean English, and the Italian shadow writes something
    /// Italian-looking that it is sure of.
    func testAccentedEnglishWithAConfidentItalianShadowDoesNotSwitch() {
        var d = AutoLanguageDetector(current: "en", auto: true)
        d.shadowActive = true
        for (i, text) in [Self.en1, Self.en2, Self.en3].enumerated() {
            let s = Double(i) * 6
            d.note(fin(text, s, s + 4, lang: "en", confidence: 0.45))
            d.note(fin(Self.it1, s, s + 4, lang: "it", confidence: 0.9, shadow: true))
            XCTAssertNil(d.advance(to: s + 5.6), "final \(i + 1)")
        }
        XCTAssertEqual(d.current, "en")
        XCTAssertNil(d.openRun)
    }

    func testALateShadowDoesNotOutvoteClearTextOfLowConfidence() {
        var d = AutoLanguageDetector(current: "en", auto: true)
        d.shadowActive = true
        d.note(fin(Self.en1, 0, 5, lang: "en", confidence: 0.45))
        XCTAssertNil(d.advance(to: 6.6))
        d.note(fin(Self.it1, 0, 5, lang: "it", confidence: 0.9, shadow: true))
        XCTAssertNil(d.advance(to: 7))
        XCTAssertNil(d.openRun)
    }

    /// What an English recognizer can make of Turkish: English filler words, stuttered. No proof of English.
    func testAStutterIsNotClearText() {
        var d = AutoLanguageDetector(current: "en", auto: true)
        d.shadowActive = true
        d.note(fin("busy and good do do do do do I make his plan", 0, 4, lang: "en", confidence: 0.2))
        d.note(fin(Self.tr1, 0, 4, lang: "tr", confidence: 0.9, shadow: true))
        XCTAssertNil(d.advance(to: 5.6))
        XCTAssertEqual(d.openRun?.lang, "tr")
    }

    // MARK: a real change is followed

    /// The main recognizer writes what a real one made of the other language (garbled, unsure); the shadow writes it well. Two
    /// sentences, there and back.
    func testARealChangeIsFollowedInTwoSentencesAndBack() {
        let garbledForIt = "buon giorno tutti poi la contarmi comme avete costroito y servicio"
        let garbledForTr = "mag huba bizay and guru duidum projeayan maturmustum mutlan"
        for (other, garbled, clean) in [("it", garbledForIt, [Self.it1, Self.it2]), ("tr", garbledForTr, [Self.tr1, Self.tr1])] {
            var d = AutoLanguageDetector(current: "en", auto: true)
            d.shadowActive = true
            func hear(_ main: String, _ mainLang: String, _ shadow: String, _ shadowLang: String, _ s: Double) -> AutoLangDecision? {
                d.note(fin(main, s, s + 3, lang: mainLang, confidence: 0.35))
                d.note(fin(shadow, s, s + 3, lang: shadowLang, confidence: 0.9, shadow: true))
                return d.advance(to: s + 4.6)
            }
            XCTAssertNil(hear(Self.en1, "en", Self.garbledIt, "it", 0))
            XCTAssertNil(hear(garbled, "en", clean[0], other, 20))
            XCTAssertEqual(hear(garbled, "en", clean[1], other, 24)?.to, other, "en to \(other)")
            XCTAssertNil(hear(Self.garbledIt, other, Self.en1, "en", 60))
            XCTAssertEqual(hear(Self.garbledIt, other, Self.en2, "en", 64)?.to, "en", "\(other) to en")
        }
    }

    /// An unprepared call starts in English and everybody speaks Turkish: the English recognizer writes real English words. The shadow takes
    /// turns, so the other candidate hears a sentence in between.
    func testACallThatStartedInALanguageNobodySpeaksGetsOut() {
        for confidence in [0.35, nil] {
            var d = AutoLanguageDetector(current: "en", auto: true)
            d.shadowActive = true
            var switched: Int?
            for (i, shadow) in ["tr", "tr", "it", "tr", "tr"].enumerated() {
                let s = Double(i) * 6
                let hint = d.note(fin([Self.en1, Self.en2, Self.en3][i % 3], s, s + 4, lang: "en", confidence: confidence))
                if i > 0 { XCTAssertEqual(hint, "tr", "the shadow stays with the language in doubt") }
                d.note(fin(shadow == "tr" ? Self.tr1 : Self.garbledIt, s, s + 4, lang: shadow, confidence: shadow == "tr" ? 0.9 : 0.3, shadow: true))
                if let x = d.advance(to: s + 5.6) { switched = i; XCTAssertEqual(x.to, "tr"); break }
            }
            XCTAssertEqual(switched, 4, "the fourth sure sentence")
        }
    }

    /// An accent now and then: the Italian shadow is sure of one sentence in two, for a long time.
    func testDoubtsThatAreNotInARowNeverSwitch() {
        var d = AutoLanguageDetector(current: "en", auto: true)
        d.shadowActive = true
        for i in 0..<30 {
            let s = Double(i) * 6
            d.note(fin([Self.en1, Self.en2, Self.en3][i % 3], s, s + 5, lang: "en", confidence: 0.45))
            d.note(fin(i % 4 == 3 ? Self.garbledIt : Self.it1, s, s + 5, lang: "it", confidence: i % 4 == 3 ? 0.4 : 0.9, shadow: true))
            XCTAssertNil(d.advance(to: s + 6.6), "final \(i + 1)")
        }
    }

    func testTurkishIsRecognizedAsAThirdLanguage() {
        var d = AutoLanguageDetector(current: "en", auto: true)
        let x = feed(&d, [fin(Self.tr1, 0, 3), fin(Self.tr1, 4, 7)])
        XCTAssertEqual(x?.to, "tr")
    }

    func testNoSecondSwitchWithinTenSecondsOfTheLast() {
        var d = AutoLanguageDetector(current: "it", auto: true)
        XCTAssertEqual(feed(&d, [fin(Self.en1, 0, 3), fin(Self.en2, 3.5, 6)])?.to, "en")   // switched at 6.1
        // Two Italian finals right after: the run is complete at 12 s but the dwell runs to 16.1 s.
        d.note(fin(Self.it1, 7, 9, lang: "en"))
        d.note(fin(Self.it2, 9.5, 12, lang: "en"))
        XCTAssertNil(d.advance(to: 12.1))
        XCTAssertNil(d.advance(to: 16.0))
        XCTAssertEqual(d.current, "en")
        XCTAssertEqual(d.advance(to: 16.2)?.to, "it", "as soon as the dwell is over, the evidence still stands")
    }

    func testAPinnedLanguageNeverSwitches() {
        var d = AutoLanguageDetector(current: "it", auto: false)
        XCTAssertNil(feed(&d, [fin(Self.en1, 0, 8), fin(Self.en2, 9, 12), fin(Self.en3, 13, 20), fin(Self.en1, 21, 30)]))
        XCTAssertEqual(d.current, "it")
        // Turning AUTO on later does not use what was said while pinned.
        d.setAuto(true)
        XCTAssertNil(feed(&d, [fin(Self.en2, 31, 34)]))
        XCTAssertEqual(d.current, "it")
    }

    func testAChipPinChangesTheCurrentLanguageAndStartsADwell() {
        var d = AutoLanguageDetector(current: "en", auto: true)
        d.setCurrent("tr", at: 100)
        XCTAssertEqual(d.current, "tr")
        d.note(fin(Self.en1, 101, 104, lang: "tr"))
        d.note(fin(Self.en2, 104, 107, lang: "tr"))
        XCTAssertNil(d.advance(to: 107.1), "inside the dwell of the pin")
        XCTAssertEqual(d.advance(to: 110.1)?.to, "en")
    }

    func testARevertedSwitchGoesBackWithoutADwell() {
        var d = AutoLanguageDetector(current: "it", auto: true)
        XCTAssertNotNil(feed(&d, [fin(Self.en1, 0, 3), fin(Self.en2, 3.5, 6)]))
        d.revert(to: "it", lastSwitchAt: nil)
        XCTAssertEqual(d.current, "it")
        XCTAssertNil(d.lastSwitchAt)
    }

    // MARK: channels

    func testTheMicrophoneNeverVotes() {
        // Owner decision 8: his own speech never changes the call's language. Before the remote has said anything ...
        var d = AutoLanguageDetector(current: "en", auto: true)
        XCTAssertNil(feed(&d, [fin(Self.it1, 0, 4, channel: .me), fin(Self.it2, 5, 8, channel: .me), fin(Self.it3, 9, 16, channel: .me)]))
        XCTAssertEqual(d.current, "en")
        XCTAssertNil(d.openRun)
        // ... and long after the remote's last word (his own long answer).
        var q = AutoLanguageDetector(current: "it", auto: true)
        XCTAssertNil(feed(&q, [fin(Self.it1, 0, 4), fin(Self.en1, 30, 33, channel: .me), fin(Self.en2, 34, 37, channel: .me)]))
        XCTAssertEqual(q.current, "it")
        // The remote still switches it.
        XCTAssertEqual(feed(&q, [fin(Self.en1, 40, 43), fin(Self.en2, 44, 47)])?.to, "en")
    }

    func testGreetingsAndShortPhrasesNeverVote() {
        // Two short Italian greetings from the other side in an English call: the recognizers stay English.
        var d = AutoLanguageDetector(current: "en", auto: true)
        XCTAssertNil(feed(&d, [fin("ciao come sta", 0, 1.5), fin("piacere di conoscerla", 2, 3.5), fin("molto bene grazie", 4, 5)]))
        XCTAssertNil(d.openRun, "under \(AutoLangConfig().minVoteWords) words a final abstains")
        XCTAssertEqual(d.current, "en")
        // Nor does a short shadow text outvote anything.
        var s = AutoLanguageDetector(current: "en", auto: true)
        s.shadowActive = true
        s.note(fin("ciao come sta", 10, 12, lang: "it", shadow: true))
        s.note(fin("piacere di conoscerla", 13, 15, lang: "it", shadow: true))
        XCTAssertNil(s.advance(to: 20))
        XCTAssertNil(s.openRun)
        XCTAssertEqual(AutoLangConfig().minVoteWords, 6, "the brain's SUBSTANTIVE_WORDS")
    }

    // MARK: shadow

    func testACleanShadowTextOutvotesGarbledMainText() {
        var d = AutoLanguageDetector(current: "it", auto: true)
        d.shadowActive = true
        // The Italian recognizer's garbled text judges 0.74 Italian; the English shadow's text of the same speech is 1.0 English.
        d.note(fin(Self.garbledIt, 10, 13))
        d.note(fin(Self.cleanEn, 10, 13, lang: "en", shadow: true))
        XCTAssertNil(d.advance(to: 13.5), "main finals wait for their shadow")
        XCTAssertNil(d.advance(to: 15.6))
        XCTAssertEqual(d.openRun?.lang, "en")
        d.note(fin(Self.garbledIt, 17, 20))
        d.note(fin(Self.cleanEn, 17, 20, lang: "en", shadow: true))
        XCTAssertEqual(d.advance(to: 22.6)?.to, "en")
    }

    func testAShadowTextThatDoesNotBeatAConfidentMainTextCountsForNothing() {
        var d = AutoLanguageDetector(current: "it", auto: true)
        d.shadowActive = true
        for i in 0..<3 {
            let s = Double(i) * 5
            d.note(fin(Self.it1, s, s + 3))
            d.note(fin(Self.en1, s, s + 3, lang: "en", shadow: true))     // English-looking shadow text: a coincidence
            XCTAssertNil(d.advance(to: s + 6))
        }
        XCTAssertNil(d.openRun)
        XCTAssertEqual(d.current, "it")
    }

    func testALowEngineConfidenceWeakensTheShadow() {
        var d = AutoLanguageDetector(current: "it", auto: true)
        d.shadowActive = true
        d.note(fin(Self.garbledIt, 0, 3))
        d.note(fin(Self.cleanEn, 0, 3, lang: "en", confidence: 0.3, shadow: true))   // 1.0 x 0.3 < 0.6
        XCTAssertNil(d.advance(to: 6))
        XCTAssertNil(d.openRun, "an unsure shadow and an unsure main text: nobody votes")
    }

    func testAShadowFinalWithNoMainFinalIsJudgedAlone() {
        // The Italian recognizer heard nothing in English speech; the English shadow did.
        var d = AutoLanguageDetector(current: "it", auto: true)
        d.shadowActive = true
        d.note(fin(Self.en1, 0, 3, lang: "en", shadow: true))
        XCTAssertNil(d.advance(to: 2))
        XCTAssertNil(d.advance(to: 5.6))
        d.note(fin(Self.en2, 6, 9, lang: "en", shadow: true))
        XCTAssertEqual(d.advance(to: 11.6)?.to, "en")
    }

    /// One long sentence of the main recognizer, during which the shadow settles two finals: they wait for the main text.
    func testShadowFinalsWaitForTheSentenceTheMainRecognizerIsStillWriting() {
        var d = AutoLanguageDetector(current: "en", auto: true)
        d.shadowActive = true
        d.hear(start: 0, end: 4)
        d.note(fin(Self.it1, 0, 4, lang: "it", shadow: true))
        d.hear(start: 0, end: 9)
        d.note(fin(Self.it2, 4.5, 9, lang: "it", shadow: true))
        XCTAssertNil(d.advance(to: 11))
        XCTAssertNil(d.openRun, "the main recognizer is not done with this speech")
        d.note(fin(Self.en1 + " and " + Self.en2, 0, 12, lang: "en", confidence: 0.4))
        XCTAssertNil(d.advance(to: 13.6))
        XCTAssertNil(d.openRun)
    }

    func testTheSameSpeechIsNotCountedTwice() {
        var d = AutoLanguageDetector(current: "it", auto: true)
        d.shadowActive = true
        d.note(fin(Self.garbledIt, 0, 5, confidence: 0.4))
        XCTAssertNil(d.advance(to: 6.6))
        d.note(fin(Self.en1, 0, 2.4, lang: "en", shadow: true))
        d.note(fin(Self.en2, 2.0, 5, lang: "en", shadow: true))
        XCTAssertNil(d.advance(to: 7))
        XCTAssertEqual(d.openRun?.finals, 1)
        XCTAssertEqual(d.openRun?.seconds ?? 0, 5, accuracy: 0.01)
    }

    func testVotesForAnotherLanguageAreReportedWithTheirScores() throws {
        var d = AutoLanguageDetector(current: "en", auto: true)
        XCTAssertNil(feed(&d, [fin(Self.en1, 0, 3, lang: "en")]))
        XCTAssertTrue(d.takeVotes().isEmpty, "a vote for the language of the call is no news")
        XCTAssertNil(feed(&d, [fin(Self.it1, 4, 7, lang: "en", confidence: 0.8)]))
        let v = try XCTUnwrap(d.takeVotes().first)
        XCTAssertEqual([v.current, v.lang, v.main?.lang], ["en", "it", "it"])
        XCTAssertEqual(v.main?.confidence, 0.8)
        XCTAssertEqual(v.main?.words, 12)
        XCTAssertEqual(v.finals, 1)
        XCTAssertNil(feed(&d, [fin(Self.en2, 8, 11, lang: "en")]))
        XCTAssertEqual(d.takeVotes().map(\.lang), ["en"], "the vote that ended the run")
    }

    func testTheMainTextHintsWhichCandidateTheShadowShouldTry() {
        var d = AutoLanguageDetector(current: "it", auto: true)
        XCTAssertEqual(d.note(fin(Self.en1, 0, 3)), "en")
        XCTAssertNil(d.note(fin(Self.it1, 4, 7)), "the current language is not a hint")
        XCTAssertEqual(d.shadowOrder().first, "en", "the open run's language first")
        XCTAssertEqual(AutoLanguageDetector(current: "it", auto: true).shadowOrder(), ["en", "tr"])
        XCTAssertEqual(AutoLanguageDetector(current: "en", auto: true).shadowOrder(), ["it", "tr"])
    }
}
