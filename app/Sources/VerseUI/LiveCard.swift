import Foundation
import VerseTurns

/// What a card of the short-answer route has beyond an `OverlayCard`; `ShortCardView` draws it. The header (what they want from him, in
/// the model's words) is the card's `question`.
public struct ShortCard: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// Only the header: the answer is on its way.
        case waiting
        case answer
        /// Only the header: his notes have nothing about it.
        case nothingInNotes
    }
    public var phase: Phase
    /// The detail only he can add.
    public var add: String?
    /// The words the card answers, as they were heard.
    public var heard = ""
}

/// One `card` message of the brain (`protocol/messages.json`): always the whole card. nil for one that says nothing the island could show.
struct CardMessage: Equatable, Sendable {
    enum State: String { case waiting, partial, final, nofact, hint, none }
    enum Origin: String { case auto, now, regenerate }
    enum Reason: String { case nothingHeard = "nothing_heard", failed, withdrawn }

    var id: String
    var turnID: String
    var rev: Int
    var origin: Origin
    var state: State
    var reason: Reason?
    var ask: String?
    var say: String?
    var points: [String] = []
    var add: String?
    var covered: Set<Int> = []

    init?(_ o: [String: JSONValue]) {
        func text(_ key: String) -> String? {
            o[string: key].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        guard o.type == "card", let id = text("card_id"), let rev = o[double: "rev"], rev.magnitude < 1e6,
              let state = o[string: "state"].flatMap(State.init(rawValue:)) else { return nil }
        self.id = id
        self.rev = Int(rev)
        self.state = state
        turnID = o[string: "turn_id"] ?? ""
        origin = o[string: "origin"].flatMap(Origin.init(rawValue:)) ?? .auto
        reason = o[string: "reason"].flatMap(Reason.init(rawValue:))
        ask = text("ask")
        switch state {
        case .waiting, .nofact, .hint:
            if ask == nil { return nil }
        case .partial, .final:
            guard let say = text("say") else { return nil }
            self.say = say
            points = Array((o["points"]?.array ?? []).compactMap(\.string).prefix(3))
            add = text("add")
            covered = Set((o["covered"]?.array ?? []).compactMap(\.double).filter { $0 >= 0 && $0 < 3 }.map { Int($0) })
        case .none:
            break
        }
    }
}

/// The cards of the short-answer route: which one the island shows, and what else a message does. The brain decides what is a card; here is
/// only what stays on screen. Pure value with the time passed in; `OverlayReducer` owns it while the route is `single`.
///
/// An answer leaves the island only for a newer answer, for one he asked for with a key, for "not in your notes", by folding (`CardFold`), or by his click. A header without
/// an answer never takes its place. An answer that has left stays away until he asks for it: what comes for it later is for the history.
struct LiveCards: Sendable {
    /// How long "not in your notes" keeps its header.
    static let nothingDuration: TimeInterval = 6

    /// What the island has to say beside the card.
    enum Effect: Equatable {
        case none
        /// A line of an answer is new on the island.
        case answered
        case nothingInNotes
        case hint(String)
        case nothingHeard
        case failed
    }

    /// The card on screen: an answer, or the header of a question his notes do not answer.
    private(set) var front: CardMessage?
    /// A header whose answer is on its way. It shows only while no card is up.
    private(set) var header: CardMessage?
    /// The card that folded away.
    private(set) var folded: CardMessage?
    private var fold = CardFold(now: 0)
    private var nothingUntil: TimeInterval = 0
    /// Every card of the call: its place in the order they came, its newest `rev`, whether it has a SAY line, whether it has ended, and whether he closed it.
    private struct Known { var order: Int; var rev: Int; var answered = false; var ended = false; var closed = false }
    private var known: [String: Known] = [:]
    /// Cards that changed while they were not on the island, for the history.
    private var offScreen: [CardMessage] = []
    /// The words of each turn of the other side.
    private var heard: [String: String] = [:]

    /// An answer is on its way.
    var answerComing: Bool { header != nil || front?.state == .partial }

    // MARK: the brain

    /// The card has ended. It can still come again, with a point he has said by now.
    func hasEnded(_ id: String) -> Bool { known[id]?.ended == true }

    mutating func apply(_ m: CardMessage, now: TimeInterval) -> Effect {
        var k = known[m.id] ?? Known(order: known.count, rev: m.rev)
        // A late message; and after the SAY line only more of the same answer follows.
        guard m.rev >= k.rev, !k.answered || m.say != nil else { return .none }
        let firstLine = !k.answered && m.say != nil
        let endedBefore = k.ended
        k.rev = m.rev
        k.answered = m.say != nil
        k.ended = ![.waiting, .partial].contains(m.state)
        known[m.id] = k
        if header?.id == m.id { header = nil }
        switch m.state {
        case .waiting:
            if !k.closed, k.order >= order(of: header) { header = m }
            return .none
        case .partial, .final:
            return place(m, k, firstLine: firstLine, now: now)
        case .nofact:
            guard !k.closed, k.order >= order(of: front) else {
                // The newer card stays; a press still gets its answer, in the wing. Nobody asked for an automatic one.
                return m.origin == .auto || endedBefore ? .none : .nothingInNotes
            }
            front = m
            nothingUntil = now + Self.nothingDuration
            return .nothingInNotes
        case .hint:
            return m.ask.map(Effect.hint) ?? .none
        case .none:
            switch m.reason {
            case .nothingHeard?: return .nothingHeard
            case .failed?: return .failed
            default: return .none
            }
        }
    }

    private func order(of card: CardMessage?) -> Int { card.flatMap { known[$0.id]?.order } ?? -1 }

    private mutating func place(_ m: CardMessage, _ k: Known, firstLine: Bool, now: TimeInterval) -> Effect {
        if let old = front, old.id == m.id {
            front = m
            guard old.say != m.say || old.points != m.points || old.add != m.add else { return .none }
            fold.lineArrived(now: now)
            return .answered
        }
        if folded?.id == m.id { folded = m }
        // The answer he pressed a key for shows even when a newer question was answered while he waited.
        guard firstLine, !k.closed, m.origin != .auto || k.order > order(of: front) else {
            offScreen.append(m)
            return .none
        }
        front = m
        folded = nil
        fold = CardFold(now: now)
        return .answered
    }

    /// The brain is gone: no header will get its answer, and a half answer is all there will be.
    mutating func brainEnded() {
        header = nil
        if front?.state == .partial { front?.state = .final }
    }

    /// The other route is in force. The cards are known by their ids if this one comes back.
    mutating func leave() {
        front = nil
        header = nil
        folded = nil
    }

    // MARK: the call

    /// A finished turn of the call.
    mutating func turn(_ id: String, text: String, own: Bool, now: TimeInterval) {
        let words = text.split(whereSeparator: \.isWhitespace).count
        if own { fold.ownTurn(words: words); return }
        heard[id] = text
        fold.theirTurn(words: words, now: now)
    }

    /// True: the card folded away just now.
    mutating func tick(now: TimeInterval, folds: Bool, hold: CardFold.Hold, answerComing asked: Bool) -> Bool {
        if front?.state == .nofact {
            if now >= nothingUntil { front = nil }
            return false
        }
        guard folds, let card = front, fold.shouldFold(now: now, hold: hold, answerComing: asked || answerComing) else { return false }
        folded = card
        front = nil
        return true
    }

    // MARK: his hand

    /// He closed what the island shows; more of that card does not bring it back.
    mutating func close() {
        guard let card = front ?? header else { return }
        known[card.id]?.closed = true
        if front != nil { front = nil } else { header = nil }
    }

    /// False: no card has folded away, or another one is up.
    mutating func reopen(now: TimeInterval) -> Bool {
        guard front == nil, let card = folded else { return false }
        front = card
        folded = nil
        fold = CardFold(now: now)
        return true
    }

    // MARK: for the island

    /// The card the island shows. `lang`: the language of a turn's answer, where the brain named it.
    func onScreen(lang: [String: String]) -> OverlayCard? { (front ?? header).map { card($0, lang: lang) } }

    /// The cards that changed off screen since the last call.
    mutating func takeOffScreen(lang: [String: String]) -> [OverlayCard] {
        defer { offScreen = [] }
        return offScreen.map { card($0, lang: lang) }
    }

    private func card(_ m: CardMessage, lang: [String: String]) -> OverlayCard {
        var c = OverlayCard(turnID: m.turnID, question: m.ask ?? "")
        c.cardID = m.id
        c.say = m.say
        c.bullets = m.points
        c.struck = m.covered.filter { $0 < m.points.count }
        c.answerLang = lang[m.turnID]
        c.short = ShortCard(phase: m.say != nil ? .answer : m.state == .nofact ? .nothingInNotes : .waiting, add: m.add, heard: heard[m.turnID] ?? "")
        return c
    }
}
