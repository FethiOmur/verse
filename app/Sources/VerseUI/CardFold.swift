import Foundation

/// When an old answer folds away into the capsule. Once Verse stays silent for what nobody asked, nothing replaces a card any more, and it
/// would hang over a talk that has moved on. Pure value with the time passed in.
///
/// The clock starts with the card's last line. Turns of the other side count from his own first longer turn on, because then he has used
/// the card or left it; when he never spoke, they count once the card is old. So a card stays while he talks, and while they are still
/// asking.
struct CardFold: Equatable, Sendable {
    /// Seconds a card stays in any case.
    static let minAge: TimeInterval = 30
    /// From this age on the turns of the other side count also when he has not spoken.
    static let unusedAge: TimeInterval = 90
    /// Finished turns of the other side, each of this many words, after which it goes.
    static let turns = 2
    static let turnWords = 6
    /// A turn of his of this many words sets the count back.
    static let ownWords = 8
    /// Seconds without a step of his reading.
    static let stillness: TimeInterval = 10

    private var since: TimeInterval
    private var spoke = false
    private var theirTurns = 0

    /// The card came, or he brought it back.
    init(now: TimeInterval) { since = now }

    /// Another line of the same card came.
    mutating func lineArrived(now: TimeInterval) { since = now }

    mutating func theirTurn(words: Int, now: TimeInterval) {
        if words >= Self.turnWords, spoke || now - since >= Self.unusedAge { theirTurns += 1 }
    }

    mutating func ownTurn(words: Int) {
        guard words >= Self.ownWords else { return }
        spoke = true
        theirTurns = 0
    }

    /// What holds a card that is old enough.
    struct Hold: Equatable, Sendable {
        /// Seconds since his reading last moved on the card; nil: it never did.
        var sinceRead: TimeInterval?
        /// The pointer is over the island.
        var pointer = false
        /// Something else covers the card, so he may not have seen it.
        var covered = false
    }

    /// `answerComing`: the card still grows, or another answer is on its way.
    func shouldFold(now: TimeInterval, hold: Hold, answerComing: Bool) -> Bool {
        now - since >= Self.minAge && theirTurns >= Self.turns && (hold.sinceRead ?? .infinity) >= Self.stillness
            && !hold.pointer && !hold.covered && !answerComing
    }
}
