import Foundation

/// Whisper sometimes leaves a whole passage out of a long take while the rest of its answer is fine (log of 2026-12-16: a
/// 66 s take came back with 614 characters where the on-device engine, on the same audio, wrote 695; the ten other long
/// takes in the log were within 6 % of each other). `GroqShortAnswer` does not see that: the answer is not short for the
/// voiced time, it only has a hole in it.
///
/// The on-device text is a second transcript of the same audio, so the hole shows when the two are lined up word by word:
/// a run of on-device words with nothing (or next to nothing) opposite it in the cloud text, between words that do match.
/// `fill` finds those runs and puts the on-device words into the cloud text at that place. Everything else stays the cloud
/// text, word for word.
///
/// The two engines often word the same speech a little differently, so a run only counts as a dropped passage when
/// - it is at least `minimumPassageWords` on-device words long and the cloud text has at most a third as many words there
///   (a reworded stretch has about as many words on both sides), and
/// - the texts are clearly the same speech: at least `minimumMatchedWords` cloud words match, and at least
///   `minimumMatchedShare` of all cloud words. Two unrelated texts are never mixed.
public enum DictationGapFill {
    public static let minimumPassageWords = 6
    public static let minimumMatchedWords = 8
    public static let minimumMatchedShare = 0.6
    /// The alignment table is words x words; past this size (about 2,000 words each) the check is skipped.
    static let maximumCells = 4_000_000

    public struct Filled: Equatable, Sendable {
        /// The cloud text with the dropped passages put back.
        public var text: String
        public var passages: Int
        /// On-device words that were put in.
        public var words: Int
    }

    /// The cloud text with every dropped passage filled from the on-device text; nil when nothing was dropped (the cloud
    /// text is then used untouched).
    public static func fill(cloud: String, from device: String) -> Filled? {
        let c = Words(cloud), d = Words(device)
        let n = d.keys.count, m = c.keys.count
        guard n >= minimumPassageWords, m >= minimumMatchedWords, n * m <= maximumCells else { return nil }
        let pairs = align(d.keys, c.keys)
        guard pairs.count >= minimumMatchedWords, Double(pairs.count) >= minimumMatchedShare * Double(m) else { return nil }

        // Between two neighbouring matches (the start and the end count as matches): how many words each side has.
        let anchors = [(-1, -1)] + pairs + [(n, m)]
        var raws = c.raws
        var passages = 0, words = 0
        for k in stride(from: anchors.count - 2, through: 0, by: -1) {       // back to front: earlier indices stay valid
            let (i1, j1) = anchors[k], (i2, j2) = anchors[k + 1]
            let deviceGap = i2 - i1 - 1, cloudGap = j2 - j1 - 1
            guard deviceGap >= minimumPassageWords, cloudGap * 3 <= deviceGap else { continue }
            let cloudFrom = j1 < 0 ? 0 : c.rawIndex[j1] + 1
            let cloudTo = j2 >= m ? c.raws.count : c.rawIndex[j2]
            let deviceFrom = i1 < 0 ? 0 : d.rawIndex[i1] + 1
            let deviceTo = i2 >= n ? d.raws.count : d.rawIndex[i2]
            raws.replaceSubrange(cloudFrom..<cloudTo, with: d.raws[deviceFrom..<deviceTo])
            passages += 1
            words += deviceGap
        }
        guard passages > 0 else { return nil }
        return Filled(text: raws.joined(separator: " "), passages: passages, words: words)
    }

    /// On-device words the cloud text dropped (0 when none): what `fill` would put in.
    public static func droppedWords(cloud: String, device: String) -> Int {
        fill(cloud: cloud, from: device)?.words ?? 0
    }

    // MARK: words

    /// A text as its whitespace-separated pieces (`raws`, as written) and the comparable form of each piece that has
    /// letters or digits (`keys`; `rawIndex[k]` is the piece `keys[k]` came from).
    struct Words {
        var raws: [String] = []
        var keys: [[Character]] = []
        var rawIndex: [Int] = []

        init(_ text: String) {
            for piece in text.split(whereSeparator: \.isWhitespace) {
                raws.append(String(piece))
                let key = DictationGapFill.key(String(piece))
                if !key.isEmpty {
                    keys.append(key)
                    rawIndex.append(raws.count - 1)
                }
            }
        }
    }

    /// Lower case, no diacritics, letters and digits only, dotless i as i: "Toplantıdan," and "toplantidan" compare equal.
    static func key(_ word: String) -> [Character] {
        let folded = word.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .replacingOccurrences(of: "ı", with: "i")
        return folded.filter { $0.isLetter || $0.isNumber }.map { $0 }
    }

    /// The same word as the two engines write it: equal, or (for words of four letters and more) one edit apart or
    /// sharing their first five letters (a different suffix).
    static func same(_ a: [Character], _ b: [Character]) -> Bool {
        if a == b { return true }
        guard min(a.count, b.count) >= 4 else { return false }
        if a.count >= 5, b.count >= 5, a[0..<5] == b[0..<5] { return true }
        return oneEditApart(a, b)
    }

    static func oneEditApart(_ a: [Character], _ b: [Character]) -> Bool {
        let (short, long) = a.count <= b.count ? (a, b) : (b, a)
        guard long.count - short.count <= 1 else { return false }
        var i = 0, j = 0, edits = 0
        while i < short.count, j < long.count {
            if short[i] == long[j] { i += 1; j += 1; continue }
            edits += 1
            if edits > 1 { return false }
            if short.count == long.count { i += 1 }
            j += 1
        }
        return edits + (long.count - j) + (short.count - i) <= 1
    }

    /// Longest common subsequence of the two word lists under `same`: the matched index pairs, in order.
    static func align(_ a: [[Character]], _ b: [[Character]]) -> [(Int, Int)] {
        let n = a.count, m = b.count
        guard n > 0, m > 0 else { return [] }
        let width = m + 1
        var table = [Int32](repeating: 0, count: (n + 1) * width)
        var equal = [Bool](repeating: false, count: n * m)
        for i in 0..<n {
            for j in 0..<m {
                let e = same(a[i], b[j])
                equal[i * m + j] = e
                table[(i + 1) * width + j + 1] = e ? table[i * width + j] + 1
                    : max(table[i * width + j + 1], table[(i + 1) * width + j])
            }
        }
        var pairs: [(Int, Int)] = []
        var i = n, j = m
        while i > 0, j > 0 {
            if equal[(i - 1) * m + j - 1], table[i * width + j] == table[(i - 1) * width + j - 1] + 1 {
                pairs.append((i - 1, j - 1))
                i -= 1
                j -= 1
            } else if table[(i - 1) * width + j] >= table[i * width + j - 1] {
                i -= 1
            } else {
                j -= 1
            }
        }
        return pairs.reversed()
    }
}
