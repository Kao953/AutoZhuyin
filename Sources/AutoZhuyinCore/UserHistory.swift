import Foundation

/// Remembers the candidates the user picked, so they come first next time.
///
/// Keys are toneless readings ("ㄊㄧㄢ", "ㄐㄧㄣ-ㄊㄧㄢ"); a picked phrase is boosted only
/// where the lexicon has it for the reading being converted, so a toneless key is safe.
/// Stored as JSON: {reading: {phrase: [count, last use]}} (same format on every platform).
/// "Last use" is a clock that counts picks, not time.
///
/// Picks fade: a pick's count halves for every `halfLife` picks of anything else, and a
/// pick whose count fell under `minCount` no longer counts (a name picked once is
/// forgotten after 500 other picks; one picked 10 times after about 2,200). Counting picks,
/// not days, means a holiday forgets nothing.
public final class UserHistory {
    public typealias Data = [String: [String: [Int]]]

    /// A learned phrase as the user sees it ("學到的詞").
    public struct Learned: Equatable {
        public let reading: String, phrase: String
        public let count: Double
    }

    static let halfLife = 500.0
    static let minCount = 0.5

    /// (reading, phrase) pairs kept; the least recently used go first.
    public var maxEntries = 2000
    static let maxCount = 10

    public private(set) var data: Data = [:]
    private var clock = 0
    private let onChange: (Data) -> Void

    public init(data: Data = [:], onChange: @escaping (Data) -> Void = { _ in }) {
        self.onChange = onChange
        replace(data)
    }

    /// Takes data read again from the file (changed by "學到的詞"); doesn't save it.
    public func replace(_ data: Data) {
        self.data = [:]
        clock = 0
        for (reading, phrases) in data {
            for (phrase, value) in phrases where value.count >= 2 {
                self.data[reading, default: [:]][phrase] = [value[0], value[1]]
                clock = max(clock, value[1])
            }
        }
    }

    /// A pick's count after fading.
    private func count(_ value: [Int]) -> Double {
        Double(value[0]) * pow(0.5, Double(clock - value[1]) / UserHistory.halfLife)
    }

    /// The picks for these syllables that still count, with their faded counts.
    private func picks(_ syllables: [Syllable]) -> [String: Double]? {
        guard let picked = data[UserHistory.key(syllables)] else { return nil }
        let out = picked.mapValues(count).filter { $0.value >= UserHistory.minCount }
        return out.isEmpty ? nil : out
    }

    /// Everything still learned, most recently picked first.
    public var learned: [Learned] {
        var rows: [(learned: Learned, used: Int)] = []
        for (reading, phrases) in data {
            for (phrase, v) in phrases {
                let c = count(v)
                if c >= UserHistory.minCount {
                    rows.append((Learned(reading: reading, phrase: phrase, count: c), v[1]))
                }
            }
        }
        rows.sort { a, b in a.used != b.used ? a.used > b.used : a.learned.phrase < b.learned.phrase }
        return rows.map { $0.learned }
    }

    /// Forgets one learned phrase.
    public func remove(reading: String, phrase: String) {
        guard data[reading]?[phrase] != nil else { return }
        data[reading]?[phrase] = nil
        if data[reading]?.isEmpty == true { data[reading] = nil }
        onChange(data)
    }

    /// Loads the JSON file written through `onChange`; empty if missing or unreadable.
    public static func load(from url: URL) -> Data {
        guard let raw = try? Foundation.Data(contentsOf: url),
              let data = try? JSONDecoder().decode(Data.self, from: raw) else { return [:] }
        return data
    }

    static func key(_ syllables: [Syllable]) -> String {
        syllables.map(\.toneless).joined(separator: "-")
    }

    public func record(_ syllables: [Syllable], phrase: String) {
        guard !syllables.isEmpty, !phrase.isEmpty else { return }
        let key = UserHistory.key(syllables)
        let old = data[key]?[phrase].map { Int(count($0).rounded()) } ?? 0   // faded
        clock += 1
        data[key, default: [:]][phrase] = [min(UserHistory.maxCount, old + 1), clock]
        evict()
        onChange(data)
    }

    private func evict() {
        var pairs: [(used: Int, reading: String, phrase: String)] = []
        for (r, phrases) in data {
            for (p, v) in phrases {
                if count(v) < UserHistory.minCount {     // faded away
                    data[r]?[p] = nil
                    if data[r]?.isEmpty == true { data[r] = nil }
                } else {
                    pairs.append((v[1], r, p))
                }
            }
        }
        guard pairs.count > maxEntries else { return }
        pairs.sort { $0.used < $1.used }
        for pair in pairs.prefix(pairs.count - maxEntries) {
            data[pair.reading]?[pair.phrase] = nil
            if data[pair.reading]?.isEmpty == true { data[pair.reading] = nil }
        }
    }

    public func clear() {
        data = [:]
        onChange(data)
    }

    /// A phrase picked often enough (3 times; a phrase of two or more syllables, a deliberate
    /// pick, twice), and much more than anything else for the same reading,
    /// that "AI 選字" may not replace it (the language model reads a sentence that may go on,
    /// so it likes 對巴 for 對吧: 對巴西).
    public func isLearned(_ syllables: [Syllable], _ phrase: String) -> Bool {
        guard let picked = picks(syllables), let count = picked[phrase],
              count >= Double(syllables.count > 1 ? 2 : UserHistory.learnedCount) else { return false }
        return picked.allSatisfy { $0.key == phrase || $0.value * 2 <= count }
    }
    static let learnedCount = 3

    func hasPicks(_ syllables: [Syllable]) -> Bool { picks(syllables) != nil }

    /// Lexicon entries with picked phrases moved to the top: just above the best entry,
    /// more so the more often they were picked. `floor`: the score of the same syllables
    /// one by one; a picked phrase also beats that (越獄 picked, 諭 picked for a name: still
    /// 越獄, not 越 + 諭).
    func adjust(_ syllables: [Syllable], _ entries: [LexiconEntry], floor: Double? = nil) -> [LexiconEntry] {
        guard let picked = picks(syllables), let first = entries.first?.score else { return entries }
        let top = max(first, floor ?? first)
        var out = entries.map { e -> LexiconEntry in
            guard let count = picked[e.phrase] else { return e }
            return LexiconEntry(phrase: e.phrase, score: max(e.score, top + 0.01 + 0.1 * count))
        }
        // Stable sort (keep lexicon order among equal scores), like Python's sort.
        out = out.enumerated().sorted { $0.element.score != $1.element.score
            ? $0.element.score > $1.element.score : $0.offset < $1.offset }.map(\.element)
        return out
    }
}
