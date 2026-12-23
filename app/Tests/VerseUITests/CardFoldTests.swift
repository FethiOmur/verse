import Foundation
@testable import VerseUI
import XCTest

/// When an old card folds away by itself, with a moved clock.
final class CardFoldTests: XCTestCase {
    private func folds(_ f: CardFold, at t: TimeInterval, _ hold: CardFold.Hold = .init(), coming: Bool = false) -> Bool {
        f.shouldFold(now: t, hold: hold, answerComing: coming)
    }

    /// He used the card, and they went on with two turns.
    private func used() -> CardFold {
        var f = CardFold(now: 0)
        f.ownTurn(words: 12)
        f.theirTurn(words: 9, now: 20)
        f.theirTurn(words: 6, now: 25)
        return f
    }

    func testFoldsAfterTwoTurnsOfTheOtherSideButNotBeforeThirtySeconds() {
        XCTAssertFalse(folds(used(), at: 29.9))
        XCTAssertTrue(folds(used(), at: 30))
        var one = CardFold(now: 0)
        one.ownTurn(words: 12)
        one.theirTurn(words: 9, now: 20)
        one.theirTurn(words: 5, now: 25)
        XCTAssertFalse(folds(one, at: 500), "a short turn does not count")
    }

    func testAnotherLineStartsTheClockAgain() {
        var f = used()
        f.lineArrived(now: 28)
        XCTAssertFalse(folds(f, at: 40))
        XCTAssertTrue(folds(f, at: 58))
    }

    func testStaysWhileHeTalksAlone() {
        var f = CardFold(now: 0)
        for t in stride(from: 5.0, through: 180, by: 15) {
            f.ownTurn(words: 20)
            XCTAssertFalse(folds(f, at: t))
        }
        f.theirTurn(words: 10, now: 181)
        f.ownTurn(words: 8)
        f.theirTurn(words: 10, now: 190)
        XCTAssertFalse(folds(f, at: 191), "his turn set the count back")
        f.theirTurn(words: 10, now: 195)
        XCTAssertTrue(folds(f, at: 196))
    }

    func testAnUnusedCardFoldsTwoTurnsAfterNinetySeconds() {
        var f = CardFold(now: 0)
        f.theirTurn(words: 30, now: 10)
        f.theirTurn(words: 30, now: 60)
        XCTAssertFalse(folds(f, at: 89), "they are still asking, he has not answered yet")
        f.theirTurn(words: 30, now: 90)
        XCTAssertFalse(folds(f, at: 91))
        f.theirTurn(words: 30, now: 100)
        XCTAssertTrue(folds(f, at: 100))
    }

    func testReadingThePointerACoverAndAComingAnswerHoldIt() {
        XCTAssertFalse(folds(used(), at: 60, .init(sinceRead: 9.9)))
        XCTAssertTrue(folds(used(), at: 60, .init(sinceRead: 10)))
        XCTAssertFalse(folds(used(), at: 60, .init(pointer: true)))
        XCTAssertFalse(folds(used(), at: 60, .init(covered: true)))
        XCTAssertFalse(folds(used(), at: 60, coming: true))
    }
}
