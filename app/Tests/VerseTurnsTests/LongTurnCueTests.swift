import XCTest
@testable import VerseTurns

/// Kind of long turns that end mid-clause, filler "you know", wh-words opening a subordinate clause, and backchannel-only
/// turns. Sentences are invented; each pins one rule of `Cues.kind` / `Cues.cueMatch`.
final class LongTurnCueTests: XCTestCase {
    private func kind(_ text: String, lang: String = "en") -> TurnKind { Cues.kind(of: text, lang: lang) }

    // MARK: long turns are not fragments

    /// A long request that ends on a preposition used to be a fragment by its last word and was dropped unanswered.
    func testLongTurnEndingOnAPrepositionWithACueIsAQuestion() {
        let t = "Okay great and could you tell me a bit more about the size of the teams that you have been working with"
        XCTAssertEqual(kind(t), .question)
        XCTAssertTrue(Cues.isFragment(t), "the endpoint hold still sees a cut-off clause")
    }

    func testLongTurnEndingOnAPrepositionWithoutACueIsAStatement() {
        XCTAssertEqual(kind("and about the tools that you've been building with"), .statement)
        XCTAssertEqual(kind("and then we all moved to the"), .statement, "seven words")
    }

    func testShortTurnEndingMidClauseStaysAFragment() {
        XCTAssertEqual(kind("Okay so we"), .fragment)
        XCTAssertEqual(kind("the team that I"), .fragment)
        XCTAssertEqual(kind("and then we moved to the"), .fragment, "six words")
    }

    func testLongTurnRuleAppliesInOtherLanguages() {
        XCTAssertEqual(kind("e poi abbiamo spostato tutto il team a", lang: "it"), .statement)
        XCTAssertEqual(kind("e poi abbiamo spostato il", lang: "it"), .fragment)
    }

    // MARK: "<aux> you know" as a filler

    func testAuxYouKnowInMidSentenceIsAFiller() {
        XCTAssertEqual(kind("everyone on the team is you know very much involved in it"), .statement)
        XCTAssertEqual(kind("the people here are you know quite senior already"), .statement)
        XCTAssertEqual(kind("and the client can you know change the plan at any time"), .statement)
    }

    func testAuxYouKnowOpeningAClauseStaysAQuestion() {
        XCTAssertEqual(kind("So do you know Kubernetes"), .question)
        XCTAssertEqual(kind("Do you know Kubernetes"), .question)
        XCTAssertEqual(kind("What do you know about our product"), .question)
        XCTAssertEqual(kind("and I was thinking what do you know about our platform"), .question, "behind a wh-word")
        XCTAssertEqual(kind("We ship weekly. Do you know the release train model"), .question)
        XCTAssertEqual(kind("and I wanted to check would you be open to relocating"), .question, "aux + you without know")
    }

    // MARK: wh-word plus subject at a clause start

    func testWhWordOpeningASubordinateClauseIsNotACue() {
        XCTAssertEqual(kind("What we did was rebuild the whole pipeline"), .statement)
        XCTAssertEqual(kind("We grew a lot last year, and how we hire changed too"), .statement)
        XCTAssertEqual(kind("When I joined the team was very small"), .statement)
        XCTAssertNil(Cues.cueMatch("Where they sit is up to them", lang: "en"))
        XCTAssertEqual(kind("Why we picked that vendor is a long story"), .statement)
    }

    func testWhQuestionsStayQuestions() {
        XCTAssertEqual(kind("What's the plan for the next quarter"), .question, "a contracted wh-word carries its verb")
        XCTAssertEqual(kind("How's the new team settling in so far"),.question)
        XCTAssertEqual(kind("How does the team split the work"), .question)
        XCTAssertEqual(kind("Why the switch to a new vendor"), .question, "why + noun phrase asks")
        XCTAssertEqual(kind("When you joined, what did you work on first"), .question)
        XCTAssertEqual(kind("When you were there did you lead the migration"), .question)
    }

    // MARK: backchannel-only turns

    func testBackchannelOnlyTurnIsAFragment() {
        XCTAssertEqual(kind("yep yep yep"), .fragment)
        XCTAssertEqual(kind("yes yes yes"), .fragment)
        XCTAssertEqual(kind("Yeah, yeah, okay, right."), .fragment)
        XCTAssertEqual(kind("Mm-hm, yes, yes"), .fragment)
        XCTAssertEqual(kind("okay okay okay okay okay okay okay okay"), .fragment, "at any length")
    }

    func testBackchannelFollowedByContentIsNotAFragment() {
        XCTAssertEqual(kind("yeah we did that last year"), .statement)
        XCTAssertEqual(kind("Okay, right, so what does the role involve"), .question)
    }

    func testAcknowledgementsOfTheOtherLanguagesAreFragmentsToo() {
        XCTAssertEqual(kind("sì sì sì", lang: "it"), .fragment)
        XCTAssertEqual(kind("evet evet tamam", lang: "tr"), .fragment)
        XCTAssertEqual(kind("sì abbiamo finito ieri", lang: "it"), .statement)
    }
}
