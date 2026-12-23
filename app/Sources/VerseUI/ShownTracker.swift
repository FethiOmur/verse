import Foundation
import VerseTurns

/// Turns what the island draws into `shown` records for the session's event log: which card was visible, how long and how high it was, and
/// how far he had read when it changed. Pure value with the time passed in; `OverlayModel` feeds it after every change.
///
/// A card, its first answer line, another card in its place and an empty island are recorded at once. The lines of a card stream word by
/// word, so its growth is recorded when it has stood still for `settle`. A record waits `layout` for the new height.
///
/// The reading in a record is that of the moment before the change, so on `new` it tells what he was reading when the card changed under
/// him: the card of the record before.
struct ShownTracker {
    static let settle: TimeInterval = 0.4
    static let layout: TimeInterval = 0.1

    /// The card on the island.
    struct Face: Equatable {
        /// One card, however its text streams (`AnswerHistory.key`); its question alone and its answer count as two.
        var key: String
        var cardID: String
        var turnID: String
        var say: String?
        var points: [String]

        init(_ card: OverlayCard, nudge: OverlayNudge?) {
            key = card.turnID.isEmpty ? CardMarks.cardID(for: card) : AnswerHistory.key(for: card) + (AnswerHistory.isAnswer(card) ? "|A" : "")
            cardID = CardMarks.cardID(for: card)
            turnID = card.turnID
            say = card.say
            points = [nudge?.pointText].compactMap { $0 } + card.bullets + card.deepPoints
        }

        var words: Int { ([say].compactMap { $0 } + points).reduce(0) { $0 + $1.split(whereSeparator: \.isWhitespace).count } }
    }

    /// What the island shows now. `message`: a status panel has its body. `behind`: the live card while something else covers it.
    struct View: Equatable {
        var face: Face?
        var message = false
        var behind: String?
    }

    private var view = View()
    private var waiting: (record: ShownCard, due: TimeInterval)?
    private var grown: TimeInterval?
    private var turnEnds: [String: TimeInterval] = [:]
    private var runStart: TimeInterval?

    /// When the next record is due if nothing else changes.
    var deadline: TimeInterval? { [waiting?.due, grown].compactMap { $0 }.min() }

    /// Notes when the other side's turns ended.
    mutating func note(_ e: RunnerEvent) {
        switch e {
        case .metric(let o) where o[string: "stage"] == "session_t0": runStart = o[double: "t"]
        case .outbound(let o) where o.type == "turn":
            if let id = o[string: "turn_id"], let end = o[double: "t_audio_end"] { turnEnds[id] = end }
        default: break
        }
    }

    /// The island shows `new` now. `released`: the reducer had held this card back. `height`: of the body as it was laid out last.
    mutating func observe(_ new: View, released: Bool, reading: ReadingProgress, height: Double, now: TimeInterval) -> [ShownCard] {
        var out: [ShownCard] = []
        let old = view
        view = new
        guard old.face?.key != new.face?.key || (new.message && !old.message) else {
            if old.face?.say != new.face?.say || old.face?.points != new.face?.points { grown = now + Self.settle }
            return flush(reading: reading, height: height, now: now)
        }
        out += finish(old.face, reading: reading, height: height, now: now)
        let reason: ShownCard.Reason
        if let face = new.face {
            reason = released || old.behind == face.key ? .released : .new
        } else {
            reason = new.message ? .status : .closed
        }
        waiting = (record(new.face, left: old.face, reason: reason, reading: reading, now: now), now + Self.layout)
        return out
    }

    /// The records that are due.
    mutating func flush(reading: ReadingProgress, height: Double, now: TimeInterval) -> [ShownCard] {
        var out: [ShownCard] = []
        if let w = waiting, now >= w.due { out += send(height: height) }
        if let due = grown, now >= due { out += finish(view.face, reading: reading, height: height, now: now) }
        return out
    }

    /// Everything that is still open, now: another card takes the place of `face`.
    private mutating func finish(_ face: Face?, reading: ReadingProgress, height: Double, now: TimeInterval) -> [ShownCard] {
        var out = send(height: height)
        if grown != nil, let face {
            var r = record(face, left: face, reason: .new, reading: reading, now: now)
            r.bodyHeight = height
            out.append(r)
        }
        grown = nil
        return out
    }

    private mutating func send(height: Double) -> [ShownCard] {
        guard var r = waiting?.record else { return [] }
        waiting = nil
        r.bodyHeight = r.reason == .closed ? 0 : height
        return [r]
    }

    /// `left`: the card that was on the island until now; the reading is his reading of that one.
    private func record(_ face: Face?, left: Face?, reason: ShownCard.Reason, reading: ReadingProgress, now: TimeInterval) -> ShownCard {
        let subject = face ?? left
        let read = left?.say != nil && reading.say == left?.say
        var sinceTurnEnd: Int?
        if let runStart, let end = subject.flatMap({ turnEnds[$0.turnID] }) { sinceTurnEnd = Int(((now - runStart - end) * 1000).rounded()) }
        return ShownCard(cardID: subject?.cardID ?? "", turnID: subject?.turnID ?? "", reason: reason, words: face?.words ?? 0,
                         points: face?.points.count ?? 0, bodyHeight: 0, msSinceTurnEnd: sinceTurnEnd, meActive: reading.meActive,
                         sayWordsSaid: read ? reading.sayWordsSaid : 0, msSinceRead: read ? reading.msSinceRead : nil,
                         readingLine: read ? reading.line : nil)
    }
}
