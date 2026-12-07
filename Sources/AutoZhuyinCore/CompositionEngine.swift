import Foundation

public enum KeyInput: Equatable {
    case character(Character)
    case backspace, enter, escape, tab
    case up, down, left, right
    /// Shift pressed and released on its own.
    case shiftTap
}

public struct KeyResult: Equatable {
    /// false → the key should go to the app untouched.
    public var handled: Bool
    /// Text to insert into the app (finalised), if any.
    public var commit: String?

    public static let passThrough = KeyResult(handled: false, commit: nil)
    public static let consumed = KeyResult(handled: true, commit: nil)
}

/// A piece of the composition as shown to the user.
public struct MarkedPiece: Equatable {
    public var text: String
    public var mode: InputMode
}

/// The whole input-method state machine, independent of InputMethodKit.
///
/// Keystrokes accumulate in a buffer. On every key the classifier splits the buffer
/// into Zhuyin and literal segments (e.g. "ji3hello" → 我 + hello); the composition
/// (marked text) shows the result live. Space / Enter / punctuation commit it. Tab
/// forces the whole buffer into the other mode and the correction is learned.
public final class CompositionEngine {
    public let classifier: Classifier
    public private(set) var converter: Converter
    /// 要打聲調才出字: untoned syllables stay as Bopomofo, and symbols typed over one correct
    /// it (see ZhuyinParser.parse).
    public var requireTones: Bool {
        get { converter.requireTones }
        set { converter.requireTones = newValue }
    }
    /// 候選字顯示符號與 emoji: a candidate that names an emoji is followed by it ("笑" → 🤣🥰😼).
    public var showEmoji = true

    private func parse(_ keys: [Character]) -> ZhuyinParse { ZhuyinParser.parse(keys, strict: requireTones) }

    public private(set) var keys: [Character] = []
    /// Set by Tab / a Shift tap while typing: overrides the classifier for the last segment
    /// (keys from forcedStart on). It is a correction, learned on commit.
    public private(set) var forcedMode: InputMode?
    /// How many keys there were when the user flipped: that word is what gets learned, not
    /// whatever was typed after it.
    private var forcedCount = 0
    /// Where the flipped segment starts, and the segments before it as they were when it was
    /// flipped (they stay as they are).
    private var forcedStart = 0
    private var forcedPrefix: [Segment] = []
    /// Where the flipped word ends when Tab flipped a word in the middle (the cursor's); the
    /// keys after it are segmented as usual. nil: the flip runs to the end.
    private var forcedEnd: Int?
    /// English mode, toggled by a Shift tap when nothing is being typed. Keys go straight
    /// to the app (no composition, no underline) until Shift is tapped again.
    public private(set) var isEnglishMode = false
    /// User-picked phrases: Zhuyin segment start (key index) → syllable range → text.
    private var fixed: [Int: [Range<Int>: String]] = [:]
    public private(set) var candidates: [Candidate] = []
    private var candidateSegmentStart = 0
    /// Composition cursor: a key index into `keys` (nil = at the end). ← → move it between
    /// syllables; ↓ shows candidates for the phrase before it; typing there inserts a
    /// syllable (kept in `inserting` until its tone key, then spliced into `keys`).
    private var cursor: Int?
    private var inserting: [Character] = []
    public var candidateIndex = 0
    public var isShowingCandidates: Bool { !candidates.isEmpty }
    /// The candidates are the symbol table ("`" then space), not readings of the composition.
    public private(set) var isSymbolTable = false
    /// The candidates are the held punctuation's choices (↓ on it).
    public private(set) var isPunctuationTable = false

    /// Index of a held space: the first word of a composition that also reads as Zhuyin is
    /// not committed as English on space; the next word decides ("up jo4" = 因為,
    /// "up the" = up the, "no su3" = no 你). Right after English text only common
    /// one-syllable readings are held (up = 因, url = 教), so English typing isn't delayed.
    /// After Chinese in the same composition the same strict rule applies ("5k4ek7up m,4" =
    /// 這個音樂).
    private var held: Int?
    /// Where the held word starts (0 = the first word of the composition).
    private var heldStart = 0
    /// "`" was typed: if the next key is in `symbols` it gives that full-width symbol
    /// whatever the context; anything else makes it a plain backtick (so ``` still works).
    public private(set) var pendingBacktick = false
    /// A Shift-punctuation after Chinese or with nothing composed, not sent yet: full-width
    /// or not is only a guess, so Tab (or a Shift tap) switches "<" ↔ "，" first and ↓
    /// offers the other symbols the key could mean ("[" → 「『（【…). Any other key sends it.
    public private(set) var pendingPunctuation: Character?
    private var punctuationFullwidth = false
    /// What punctuationFullwidth started as.
    private var punctuationGuess = false
    /// Picked with ↓, shown instead.
    private var punctuationChoice: String?
    /// The last key was a "." sent as English punctuation: more dots follow it ("hello...").
    private var afterEnglishDot = false
    static let holdMinScore = -3.5

    /// "AI 選字" (language-model reranking); nil = lexicon only.
    public var reranker: Reranker?
    /// The last characters committed, used as context for the reranker.
    private var recentText = ""

    /// The last commit by space, until the next key: Tab right after it retypes the same
    /// keys in the other mode (an after-the-fact correction, learned like a Tab flip).
    /// Not after Enter: that confirms the text, and Tab next is completion or indenting
    /// ("cd shell" ⏎ Tab in a terminal).
    private struct LastCommit {
        var keys: [Character]
        var text: String
        var mode: InputMode
        var recentText: String
    }
    private var lastCommit: LastCommit?

    private var previousMode: InputMode?
    private var previousCommitTime = Date.distantPast
    /// How long the previous segment's mode keeps influencing the next one.
    public var contextWindow: TimeInterval = 20
    public var now: () -> Date = Date.init

    public init(classifier: Classifier) {
        self.classifier = classifier
        self.converter = Converter(lexicon: classifier.lexicon, history: classifier.history)
    }

    /// The app's text before the caret, read by the shell as a composition starts (a key
    /// with nothing composed). It replaces what the engine remembers of its own commits,
    /// which misses a click elsewhere, a pause, pasted text: the reranker reads it, and
    /// whether it ends in Chinese or English sets the context (full-width punctuation,
    /// Chinese or English for the first word). Empty (unknown) is ignored.
    public func setTextBeforeCaret(_ text: String) {
        guard keys.isEmpty, held == nil, pendingPunctuation == nil, !isEnglishMode, !text.isEmpty else { return }
        let line = String(text.split(separator: "\n", omittingEmptySubsequences: false).last ?? "")
        recentText = String(line.suffix(20))
        previousMode = CompositionEngine.mode(endingText: line)
        previousCommitTime = now()
    }

    /// Chinese or English, from the last letter or character of `text` (spaces and ASCII
    /// punctuation skipped); nil at the start of a line or after anything else.
    /// CJK ideographs, CJK punctuation, Bopomofo, full-width forms.
    static let chineseRanges: [ClosedRange<UInt32>] = [0x3400...0x9FFF, 0xF900...0xFAFF, 0x20000...0x3FFFF,
                                                       0x3000...0x303F, 0x3100...0x312F, 0xFF00...0xFFEF]

    static func mode(endingText text: String) -> InputMode? {
        for ch in text.reversed() {
            guard let v = ch.unicodeScalars.first?.value else { continue }
            if CompositionEngine.chineseRanges.contains(where: { $0.contains(v) }) { return .zhuyin }
            if ch.isASCII && (ch.isLetter || ch.isNumber) { return .literal }
            if ch.isASCII || ch.isWhitespace { continue }
            return nil
        }
        return nil
    }

    // MARK: - Derived state

    private var context: InputMode? {
        now().timeIntervalSince(previousCommitTime) < contextWindow ? previousMode : nil
    }

    private func segments(of keys: [Character], finishing: Bool = false) -> [Segment] {
        guard !keys.isEmpty else { return [] }
        if let forced = forcedMode {
            guard let end = forcedEnd, end < keys.count else {
                return forcedPrefix + [Segment(range: forcedStart..<keys.count, mode: forced)]
            }
            let tail = classifier.segment(Array(keys[end...]), finishing: finishing, previous: forced).map {
                Segment(range: ($0.range.lowerBound + end)..<($0.range.upperBound + end), mode: $0.mode)
            }
            return forcedPrefix + [Segment(range: forcedStart..<end, mode: forced)] + tail
        }
        if let h = held, h < keys.count, keys[h] == " " {
            return heldSegments(keys, held: h, start: heldStart, finishing: finishing)
        }
        return classifier.segment(keys, finishing: finishing, previous: context)
    }

    /// The held word is Chinese if the words typed after it start with Chinese.
    private func heldSegments(_ keys: [Character], held h: Int, start s: Int, finishing: Bool) -> [Segment] {
        let base = h + 1
        var prefix = s > 0 ? classifier.segment(Array(keys[..<s]), finishing: true, previous: context) : []
        let rest = classifier.segment(Array(keys[base...]), finishing: finishing, previous: nil).map {
            Segment(range: ($0.range.lowerBound + base)..<($0.range.upperBound + base), mode: $0.mode)
        }
        if let first = rest.first, first.mode == .zhuyin,
           heldReadsAsChinese(keys, held: h, start: s, end: first.range.upperBound, finishing: finishing) {
            // One Chinese run with the Chinese before it, so the phrase converts as a whole.
            var from = s
            if let last = prefix.last, last.mode == .zhuyin { from = last.range.lowerBound; prefix.removeLast() }
            return prefix + [Segment(range: from..<first.range.upperBound, mode: .zhuyin)] + rest.dropFirst()
        }
        return prefix + [Segment(range: s..<base, mode: .literal)] + rest
    }

    /// Chinese all the way to `end` vs. the held English word followed by Chinese.
    private func heldReadsAsChinese(_ keys: [Character], held h: Int, start s: Int, end: Int,
                                    finishing: Bool) -> Bool {
        let c = classifier, w = classifier.weights
        let isLast = end == keys.count
        let ctx = s > 0 ? InputMode.zhuyin : context   // after Chinese: Chinese goes on
        guard let zhWhole = c.segmentFeatures(Array(keys[s..<end]), isLast: isLast, afterOther: false,
                                              finishing: finishing, previous: ctx).0 else { return false }
        guard let word = c.segmentFeatures(Array(keys[s..<h]), isLast: false, afterOther: s > 0,
                                           finishing: true, previous: s > 0 ? nil : ctx).1,
              let zhRest = c.segmentFeatures(Array(keys[(h + 1)..<end]), isLast: isLast, afterOther: true,
                                             finishing: finishing, previous: nil).0 else { return true }
        return Features.dot(w, zhWhole) >= Features.dot(w, word) + Features.dot(w, zhRest)
    }

    /// Whether keys + space also read as a common Chinese syllable (see `held`). Any Dachen
    /// keys count, not only letters: "0" is ㄢ (安), "5j;" is ㄓㄨㄤ (裝).
    private func isAmbiguousWord(_ keys: [Character], strict: Bool = false) -> Bool {
        guard keys.allSatisfy(DachenLayout.isZhuyinKey) else { return false }
        let p = parse(keys + [" "])
        guard p.pending == nil, !p.syllables.isEmpty, p.strayTones == 0, p.foreignKeys == 0 else { return false }
        var best: [Double] = []
        for ps in p.syllables {
            guard let e = classifier.lexicon.entries(for: [ps.syllable]).first else { return false }
            best.append(e.score)
        }
        if !strict && context != .literal { return true }   // first word: hold anything that reads as Zhuyin
        return best.count == 1 && best[0] >= CompositionEngine.holdMinScore
    }

    /// Current split of the buffer into Zhuyin / literal runs.
    public var segments: [Segment] { segments(of: keys) }

    /// Mode of the last segment (what the user is typing right now).
    public var mode: InputMode { segments.last?.mode ?? .zhuyin }

    /// What to show underlined in the app while composing.
    public var markedText: String { markedPieces.map(\.text).joined() }

    public var markedPieces: [MarkedPiece] {
        var pieces = segmentPieces
        if !inserting.isEmpty {
            // Show the syllable being inserted at the cursor.
            var at = baseCursorOffset, out: [MarkedPiece] = [], done = false
            for piece in pieces {
                if !done && at <= piece.text.count {
                    let i = piece.text.index(piece.text.startIndex, offsetBy: at)
                    out.append(MarkedPiece(text: String(piece.text[..<i]), mode: piece.mode))
                    out.append(MarkedPiece(text: insertingText, mode: .zhuyin))
                    out.append(MarkedPiece(text: String(piece.text[i...]), mode: piece.mode))
                    done = true
                } else {
                    out.append(piece)
                    at -= piece.text.count
                }
            }
            pieces = out.filter { !$0.text.isEmpty }
        }
        if pendingBacktick { pieces.append(MarkedPiece(text: "`", mode: .literal)) }
        if let p = pendingPunctuationText, let c = pendingPunctuation {
            pieces.append(MarkedPiece(text: p, mode: p == String(c) ? .literal : .zhuyin))
        }
        return pieces
    }

    private var segmentPieces: [MarkedPiece] {
        let segs = segments
        return segs.enumerated().map { i, seg in
            MarkedPiece(text: render(seg, final: i < segs.count - 1), mode: seg.mode)
        }
    }

    /// Text for one segment. A non-final Zhuyin segment shows its unfinished syllable as Bopomofo.
    private func render(_ seg: Segment, final: Bool, committing: Bool = false) -> String {
        guard seg.mode == .zhuyin else { return String(keys[seg.range]) }
        let (converted, pending) = conversion(of: seg, final: final, committing: committing)
        return converted.map(\.text).joined() + pending
    }

    /// Syllables of a Zhuyin segment that are converted to Chinese (all of them when
    /// final, otherwise the finished ones).
    private func convertibleSyllables(_ seg: Segment, final: Bool) -> (syllables: [Syllable], pending: String) {
        let p = parse(Array(keys[seg.range]))
        if final { return (p.syllables.map(\.syllable), "") }
        return (p.completed.map(\.syllable), p.pending?.syllable.reading ?? "")
    }

    /// How long a commit waits for the 高品質 model's result (it runs in the background).
    static let commitWait: TimeInterval = 0.4

    private func conversion(of seg: Segment, final: Bool, committing: Bool = false) -> (segments: [ConvertedSegment], pending: String) {
        let (syl, pending) = convertibleSyllables(seg, final: final)
        let fixedHere = (fixed[seg.range.lowerBound] ?? [:]).filter { $0.key.upperBound <= syl.count }
        if let reranker, let chosen = reranker.choose(converter, syl, fixed: fixedHere, context: rerankContext,
                                                      wait: committing ? Self.commitWait : 0) {
            return (keepLearned(chosen, syl, fixed: fixedHere), pending)
        }
        return (converter.convert(syl, fixed: fixedHere), pending)
    }

    /// The reranked conversion with the phrases the user learned put back: where the plain
    /// conversion (which puts picks first) has a learned phrase and the reranked one has
    /// something else over the same syllables (cut the same way or into smaller pieces:
    /// 遺跡 learned, 一 + 機 reranked).
    private func keepLearned(_ chosen: [ConvertedSegment], _ syl: [Syllable], fixed: [Range<Int>: String]) -> [ConvertedSegment] {
        var learned: [Range<Int>: String] = [:]
        for seg in converter.convert(syl, fixed: fixed)
        where fixed[seg.range] == nil && classifier.history.isLearned(Array(syl[seg.range]), seg.text) {
            learned[seg.range] = seg.text
        }
        guard !learned.isEmpty else { return chosen }
        var out: [ConvertedSegment] = []
        var i = 0
        while i < chosen.count {
            let start = chosen[i].range.lowerBound
            if let (range, text) = learned.first(where: { $0.key.lowerBound == start }),
               let last = chosen[i...].firstIndex(where: { $0.range.upperBound == range.upperBound }) {
                out.append(ConvertedSegment(range: range, text: text))
                i = last + 1
            } else {
                out.append(chosen[i])
                i += 1
            }
        }
        return out
    }

    private var rerankContext: String {
        now().timeIntervalSince(previousCommitTime) < contextWindow ? recentText : ""
    }

    // MARK: - Cursor

    /// Absolute key index after each syllable of a Zhuyin segment.
    private func syllableEnds(_ seg: Segment) -> [Int] {
        parse(Array(keys[seg.range])).syllables.map { seg.range.lowerBound + $0.keyRange.upperBound }
    }

    /// Key indices the cursor can stop at: after every Zhuyin syllable and at every segment
    /// boundary, but never before the first Chinese character (there would be nothing to
    /// pick candidates for).
    private var cursorPositions: [Int] {
        var out: Set<Int> = [keys.count]
        var ends: [Int] = []
        for seg in segments {
            out.insert(seg.range.upperBound)
            if seg.mode == .zhuyin { ends += syllableEnds(seg) }
        }
        out.formUnion(ends)
        let first = ends.min() ?? keys.count
        return out.filter { $0 >= first }.sorted()
    }

    /// A place to open candidates: after the `local`-th syllable of Zhuyin segment `segIndex`.
    private struct CursorStop { let segIndex: Int; let local: Int }

    private func stop(at pos: Int) -> CursorStop? {
        let segs = segments
        for (i, seg) in segs.enumerated() where seg.mode == .zhuyin
            && seg.range.lowerBound < pos && pos <= seg.range.upperBound {
            let n = convertibleSyllables(seg, final: i < segs.count - 1).syllables.count
            let local = syllableEnds(seg).filter { $0 <= pos }.count
            return local > 0 ? CursorStop(segIndex: i, local: min(local, n)) : nil
        }
        return nil
    }

    /// Where ↓ opens candidates: before the cursor, or the last syllable.
    private var candidateStop: CursorStop? {
        if let c = cursor { return stop(at: c) }
        let segs = segments
        for i in segs.indices.reversed() where segs[i].mode == .zhuyin {
            let n = convertibleSyllables(segs[i], final: i < segs.count - 1).syllables.count
            if n > 0 { return CursorStop(segIndex: i, local: n) }
        }
        return nil
    }

    /// Cursor position in the rendered segments (without the syllable being inserted).
    private var baseCursorOffset: Int {
        let pieces = segmentPieces
        guard let c = cursor else { return pieces.reduce(0) { $0 + $1.text.count } }
        let segs = segments
        for (i, seg) in segs.enumerated() where seg.range.lowerBound < c && c <= seg.range.upperBound {
            var offset = pieces[..<i].reduce(0) { $0 + $1.text.count }
            if seg.mode == .literal { return offset + c - seg.range.lowerBound }
            let local = stop(at: c)?.local ?? 0
            for conv in conversion(of: seg, final: i < segs.count - 1).segments {
                if conv.range.upperBound <= local {
                    offset += conv.text.count
                } else if conv.range.lowerBound < local {
                    offset += min(local - conv.range.lowerBound, conv.text.count)
                }
            }
            return offset
        }
        return 0
    }

    /// Cursor position in `markedText`, in Characters.
    public var cursorOffset: Int { baseCursorOffset + insertingText.count + (pendingPunctuationText?.count ?? 0) }

    private var insertingText: String {
        inserting.isEmpty ? "" : ZhuyinParser.parse(inserting).syllables.map(\.syllable.reading).joined()
    }

    private func moveCursor(by delta: Int) {
        inserting = []
        let stops = cursorPositions
        let here = cursor ?? keys.count
        let next = delta < 0 ? (stops.last { $0 < here } ?? here) : (stops.first { $0 > here } ?? here)
        cursor = next >= keys.count ? nil : next
    }

    // MARK: - Editing in the middle

    /// Keeps picked phrases that end at or before key index `pos` (they don't move).
    private func trimFixed(at pos: Int) {
        var kept: [Int: [Range<Int>: String]] = [:]
        for seg in segments where seg.mode == .zhuyin {
            guard let picks = fixed[seg.range.lowerBound] else { continue }
            if seg.range.upperBound <= pos {
                kept[seg.range.lowerBound] = picks
            } else if seg.range.lowerBound < pos {
                let ends = syllableEnds(seg)
                let here = picks.filter { $0.key.upperBound <= ends.count && ends[$0.key.upperBound - 1] <= pos }
                if !here.isEmpty { kept[seg.range.lowerBound] = here }
            }
        }
        fixed = kept
    }

    /// Inserts keys at the cursor and moves the cursor after them.
    private func splice(_ newKeys: [Character]) {
        guard let pos = cursor else { keys += newKeys; return }
        trimFixed(at: pos)
        unforce(before: pos)
        if forcedMode != nil, let end = forcedEnd, pos < end {
            forcedEnd = end + newKeys.count
            forcedCount += newKeys.count
        }
        keys.insert(contentsOf: newKeys, at: pos)
        if let h = held, h >= pos {
            held = h + newKeys.count
            if heldStart >= pos { heldStart += newKeys.count }
        }
        let next = pos + newKeys.count
        cursor = next >= keys.count ? nil : next
    }

    /// Backspace at the end: where the last syllable starts when it is a whole character
    /// (closed by its tone), so it goes at once; nil for Bopomofo still being typed.
    private func wholeCharacterStart() -> Int? {
        guard let seg = segments.last, seg.mode == .zhuyin, seg.range.upperBound == keys.count,
              let last = parse(Array(keys[seg.range])).syllables.last, last.toned,
              seg.range.lowerBound + last.keyRange.upperBound == keys.count else { return nil }
        return seg.range.lowerBound + last.keyRange.lowerBound
    }

    /// Backspace in the middle: removes the syllable (or literal key) before the cursor.
    private func deleteBeforeCursor(_ pos: Int) {
        var start = pos - 1
        for seg in segments where seg.mode == .zhuyin && seg.range.lowerBound < pos && pos <= seg.range.upperBound {
            for ps in parse(Array(keys[seg.range])).syllables
            where seg.range.lowerBound + ps.keyRange.upperBound == pos {
                start = seg.range.lowerBound + ps.keyRange.lowerBound
            }
        }
        trimFixed(at: start)
        unforce(before: start)
        if forcedMode != nil, let end = forcedEnd, start < end {
            let cut = min(pos, end) - start
            forcedEnd = end - cut
            forcedCount = max(forcedStart, forcedCount - cut)
            if end - cut <= forcedStart { forcedMode = nil; forcedPrefix = []; forcedEnd = nil }   // the flipped word is gone
        }
        keys.removeSubrange(start..<pos)
        if let h = held {
            if h >= start && h < pos { held = nil } else if h >= pos { held = h - (pos - start) }
            if held != nil && heldStart >= pos { heldStart -= pos - start }
            else if held != nil && heldStart > start { held = nil }   // the held word was cut
        }
        cursor = start
        if keys.isEmpty { reset() }
    }

    /// Typing with the cursor in the middle: compose one syllable, splice it in on its tone.
    private func insertKey(_ c: Character) -> KeyResult {
        if c == " " {
            if inserting.isEmpty { return KeyResult(handled: true, commit: commitCurrent()) }
            splice(inserting + [" "])
            inserting = []
            return .consumed
        }
        inserting.append(c)
        let p = ZhuyinParser.parse(inserting)
        if p.strayTones > 0 || p.foreignKeys > 0 {
            inserting.removeLast()   // a tone with nothing to attach to
        } else if p.syllables.count == 1, p.syllables[0].toned {
            splice(inserting)
            inserting = []
        } else if p.syllables.count > 1 {
            // A new syllable started without a tone: splice the first one as it is.
            let first = p.syllables[0].keyRange.upperBound
            splice(Array(inserting[..<first]))
            inserting = Array(inserting[first...])
        }
        return .consumed
    }

    // MARK: - Key handling

    public func handle(_ key: KeyInput) -> KeyResult {
        lastCommit = nil
        if key == .character("."), afterEnglishDot, keys.isEmpty { return KeyResult(handled: true, commit: ".") }
        afterEnglishDot = false
        if isShowingCandidates { return handleCandidateKey(key) }
        if pendingBacktick { return afterBacktick(key) }
        if pendingPunctuation != nil { return afterPunctuation(key) }
        if !inserting.isEmpty && (key == .backspace || key == .escape) {
            if key == .backspace { inserting.removeLast() } else { inserting = [] }
            return .consumed
        }

        switch key {
        case .character(let c):
            return handleCharacter(c)
        case .backspace:
            guard !keys.isEmpty else { return .passThrough }
            if let c = cursor {
                if c > 0 { deleteBeforeCursor(c) }
                return .consumed
            }
            keys.removeSubrange((wholeCharacterStart() ?? keys.count - 1)...)
            if let h = held, keys.count <= h { held = nil }
            fixed = fixed.filter { $0.key < keys.count }
            if keys.count <= forcedStart { forcedMode = nil; forcedPrefix = [] }   // the flipped word is gone
            if let end = forcedEnd, keys.count <= end { forcedEnd = nil }
            if keys.isEmpty { fixed = [:] }
            return .consumed
        case .enter:
            guard !keys.isEmpty else { return .passThrough }
            if !inserting.isEmpty { splice(inserting); inserting = [] }
            return KeyResult(handled: true, commit: commitCurrent())
        case .escape:
            guard !keys.isEmpty else { return .passThrough }
            reset()
            return .consumed
        case .tab:
            guard !keys.isEmpty else { return .passThrough }
            if !inserting.isEmpty { splice(inserting); inserting = [] }
            flip()
            return .consumed
        case .shiftTap:
            if keys.isEmpty {
                // Toggle English mode; it stays on until the next Shift tap.
                isEnglishMode.toggle()
                previousMode = isEnglishMode ? .literal : nil
                previousCommitTime = now()
            } else {
                flip()
            }
            return .consumed
        case .down:
            guard !keys.isEmpty else { return .passThrough }
            if inserting.isEmpty { openCandidates() }
            return .consumed
        case .left:
            guard !keys.isEmpty else { return .passThrough }
            moveCursor(by: -1)
            return .consumed
        case .right:
            guard !keys.isEmpty else { return .passThrough }
            moveCursor(by: 1)
            return .consumed
        case .up:
            return keys.isEmpty ? .passThrough : .consumed
        }
    }

    /// Turns English mode on or off directly (e.g. the input mode was switched in the menu
    /// bar). Commit any composition first.
    public func setEnglishMode(_ on: Bool) {
        guard on != isEnglishMode else { return }
        reset()
        lastCommit = nil
        isEnglishMode = on
        previousMode = on ? .literal : nil
        previousCommitTime = now()
    }

    /// Forces the last word into the other mode (a correction that is learned); what is
    /// before it stays as it is ("ji3so" Tab: 我 stays, so → 內; 我要 Tab: 我ul4). With the
    /// cursor in the middle, the word before the cursor instead.
    private func flip() {
        if let pos = cursor, pos < keys.count { flip(at: pos); return }
        let segs = segments
        guard let last = segs.last else { return }
        var prefix = Array(segs.dropLast())
        var start = last.range.lowerBound
        if last.mode == .zhuyin {
            let cut = flipStart(last.range)
            if cut > start {
                prefix.append(Segment(range: start..<cut, mode: .zhuyin))
                start = cut
            }
        }
        forcedPrefix = prefix
        forcedStart = start
        forcedEnd = nil
        forcedMode = (last.mode == .zhuyin) ? .literal : .zhuyin
        forcedCount = keys.count
    }

    /// Tab with the cursor at key index pos: flips the syllable (in Chinese) or the English
    /// word that ends at the cursor; the rest stays as it is.
    private func flip(at pos: Int) {
        let segs = segments
        guard let i = segs.firstIndex(where: { $0.range.lowerBound < pos && pos <= $0.range.upperBound }) else { return }
        let seg = segs[i]
        var prefix = Array(segs[..<i])
        var start = seg.range.lowerBound, end = seg.range.upperBound
        if seg.mode == .zhuyin,
           let syl = parse(Array(keys[seg.range])).syllables.first(where: { seg.range.lowerBound + $0.keyRange.upperBound >= pos }) {
            start = seg.range.lowerBound + syl.keyRange.lowerBound
            end = seg.range.lowerBound + syl.keyRange.upperBound
            if start > seg.range.lowerBound { prefix.append(Segment(range: seg.range.lowerBound..<start, mode: .zhuyin)) }
        }
        forcedPrefix = prefix
        forcedStart = start
        forcedEnd = end < keys.count ? end : nil
        forcedMode = seg.mode == .zhuyin ? .literal : .zhuyin
        forcedCount = end
    }

    /// Where Tab's flip starts in a Chinese segment: the untoned keys at its end (a word still
    /// being typed, like "test" read as ㄔㄍㄋㄔ), or else its last syllable.
    private func flipStart(_ range: Range<Int>) -> Int {
        let syls = parse(Array(keys[range])).syllables
        guard let lastSyl = syls.last else { return range.lowerBound }
        if lastSyl.toned { return range.lowerBound + lastSyl.keyRange.lowerBound }
        return range.lowerBound + (syls.last(where: \.toned)?.keyRange.upperBound ?? 0)
    }

    /// An edit at key index pos: a flip after it no longer lines up, so drop it.
    private func unforce(before pos: Int) {
        if forcedMode != nil && pos < forcedStart {
            forcedMode = nil
            forcedPrefix = []
            forcedEnd = nil
        }
    }

    private func handleCharacter(_ c: Character) -> KeyResult {
        if cursor != nil, !keys.isEmpty, c == " " || DachenLayout.isZhuyinKey(c) {
            return insertKey(c)
        }
        if !inserting.isEmpty { splice(inserting); inserting = [] }
        cursor = nil   // anything else continues at the end
        // English mode: every key goes to the app as typed.
        if isEnglishMode && keys.isEmpty { return .passThrough }
        if c == "`" {
            pendingBacktick = true
            return .consumed
        }
        if c == " " {
            guard !keys.isEmpty else { return .passThrough }
            let segs = segments(of: keys, finishing: true)
            if segs.last?.mode == .literal {
                if held == nil, segs.count == 1, forcedMode == nil, isAmbiguousWord(keys) {
                    held = keys.count
                    heldStart = 0
                    keys.append(" ")
                    return .consumed
                }
                if held == nil, forcedMode == nil, segs.count >= 2, let word = segs.last,
                   segs[segs.count - 2].mode == .zhuyin,
                   isAmbiguousWord(Array(keys[word.range]), strict: true) {
                    held = keys.count
                    heldStart = word.range.lowerBound
                    keys.append(" ")
                    return .consumed
                }
                return KeyResult(handled: true, commit: commitFlippable(segs))
            }
            if parse(ofLast: segs)?.pending != nil {
                keys.append(" ")       // first tone
                return .consumed
            }
            return KeyResult(handled: true, commit: commitFlippable(segs))
        }

        // "...": ㄡㄡㄡ is never meant. An ellipsis (…) in Chinese, three dots in English.
        if c == ".", forcedMode == nil, keys.count >= 2, keys.suffix(2).allSatisfy({ $0 == "." }) {
            keys.removeLast(2)
            let chinese = keys.isEmpty ? context != .literal : segments.last?.mode == .zhuyin
            let text = keys.isEmpty ? "" : commitCurrent()
            reset()
            previousMode = chinese ? .zhuyin : .literal
            previousCommitTime = now()
            afterEnglishDot = !chinese
            return KeyResult(handled: true, commit: text + (chinese ? "…" : "..."))
        }

        let composable = DachenLayout.isZhuyinKey(c) || (c.isASCII && c.isLetter) || (c == "'" && !keys.isEmpty)
        if composable {
            // ", . / ; -" are Zhuyin symbols (ㄝ ㄡ ㄥ ㄤ ㄦ) but act as punctuation after an
            // English word. Decide with the key included: "2;" is ㄉㄤ (檔…), "hello," is English.
            // A second "." waits for a third (an ellipsis).
            if !keys.isEmpty, DachenLayout.symbols[c] != nil, !c.isLetter, !c.isNumber, forcedMode != .zhuyin,
               !(c == "." && keys.last == ".") {
                let withKey = segments(of: keys + [c])
                if withKey.last?.mode == .literal && !keys.allSatisfy(\.isNumber) {
                    afterEnglishDot = c == "."
                    return KeyResult(handled: true, commit: commitCurrent() + String(c))
                }
            }
            keys.append(c)
            return .consumed
        }

        // Any other character (Shift-punctuation, symbols): commit, then emit it.
        let chineseContext = keys.isEmpty ? (context == .zhuyin) : (mode == .zhuyin)
        if CompositionEngine.fullwidth[c] != nil, chineseContext || keys.isEmpty {
            // Hold it after the Chinese (or alone) so Tab can switch it and ↓ pick another.
            pendingPunctuation = c
            punctuationFullwidth = chineseContext
            punctuationGuess = chineseContext
            punctuationChoice = nil
            return .consumed
        }
        let committed = keys.isEmpty ? "" : commitCurrent()
        let punct = chineseContext ? (CompositionEngine.fullwidth[c] ?? String(c)) : String(c)
        if committed.isEmpty && punct == String(c) { return .passThrough }
        return KeyResult(handled: true, commit: committed + punct)
    }

    private func parse(ofLast segs: [Segment]) -> ZhuyinParse? {
        guard let last = segs.last, last.mode == .zhuyin else { return nil }
        return parse(Array(keys[last.range]))
    }

    private func afterBacktick(_ key: KeyInput) -> KeyResult {
        pendingBacktick = false
        if key == .escape || key == .backspace { return .consumed }
        // After English ("`ls` "), space keeps the backtick literal (Markdown code).
        let opensTable = key == .down || (key == .character(" ") && (keys.isEmpty || mode == .zhuyin))
        let committed = keys.isEmpty ? "" : commitCurrent()
        if case .character(let c) = key, let symbol = CompositionEngine.symbols[c] {
            return KeyResult(handled: true, commit: committed + symbol)
        }
        if opensTable {
            openSymbolTable()
            return KeyResult(handled: true, commit: committed.isEmpty ? nil : committed)
        }
        // Not a symbol: the backtick was meant literally; then handle the key as usual.
        var r = handle(key)
        if !r.handled, case .character(let c) = key { r = KeyResult(handled: true, commit: String(c)) }
        return KeyResult(handled: r.handled, commit: committed + "`" + (r.commit ?? ""))
    }

    private var pendingPunctuationText: String? {
        guard let c = pendingPunctuation else { return nil }
        if let choice = punctuationChoice { return choice }
        return punctuationFullwidth ? CompositionEngine.fullwidth[c] ?? String(c) : String(c)
    }

    private var punctuationIsHalfwidth: Bool {
        pendingPunctuation.map { pendingPunctuationText == String($0) } ?? false
    }

    private func afterPunctuation(_ key: KeyInput) -> KeyResult {
        switch key {
        case .tab, .shiftTap:
            // To the other width (after a pick, too).
            punctuationFullwidth = punctuationIsHalfwidth
            punctuationChoice = nil
            return .consumed
        case .down:
            openPunctuationTable()
            return .consumed
        case .escape, .backspace:
            pendingPunctuation = nil
            return .consumed
        default:
            break
        }
        let halfwidth = punctuationIsHalfwidth
        let text = commitHeld()
        // Space sends it like a word: half-width gets the space too.
        if key == .character(" ") { return KeyResult(handled: true, commit: text + (halfwidth ? " " : "")) }
        if key == .enter { return KeyResult(handled: true, commit: text) }
        var r = handle(key)
        if !r.handled, case .character(let c) = key { r = KeyResult(handled: true, commit: String(c)) }
        return KeyResult(handled: r.handled, commit: text + (r.commit ?? ""))
    }

    /// Sends the composition, then the punctuation held after it. A switch of width says
    /// which language is being typed, so the next punctuation is guessed the same way.
    private func commitHeld() -> String {
        let punct = pendingPunctuationText ?? ""
        let switched = !punct.isEmpty && !punctuationIsHalfwidth != punctuationGuess
        pendingPunctuation = nil
        let text = keys.isEmpty ? "" : commitCurrent()
        if switched {
            previousMode = punctuationGuess ? .literal : .zhuyin
            previousCommitTime = now()
        }
        return text + punct
    }

    private func openPunctuationTable() {
        guard let c = pendingPunctuation else { return }
        let choices = CompositionEngine.punctuationChoices(c)
        candidates = choices.map { Candidate(range: 0..<0, text: $0) }
        candidateIndex = pendingPunctuationText.flatMap { choices.firstIndex(of: $0) } ?? 0
        isSymbolTable = false
        isPunctuationTable = true
    }

    /// ↓ on a held punctuation: the other symbols that key could mean.
    private static let opening = ["「", "『", "（", "【", "〔", "《", "〈", "“", "‘", "［", "｛"]
    private static let closing = ["」", "』", "）", "】", "〕", "》", "〉", "”", "’", "］", "｝"]
    static let punctuationVariants: [Character: [String]] = [
        "<": ["、", "；", "：", "《", "〈", "＜"], ">": ["．", "…", "⋯", "・", "》", "〉", "＞"],
        "?": ["！"], "!": ["？"], ":": ["；"], "~": ["〜"], "_": ["—", "－", "＿"], "\\": ["＼", "｜", "／"],
        "\"": opening, "[": opening, "{": opening, "(": opening,
        "]": closing, "}": closing, ")": closing,
    ]

    /// Everything ↓ offers for a held punctuation key, the full-width default first.
    static func punctuationChoices(_ c: Character) -> [String] {
        let full = fullwidth[c] ?? String(c)
        return [full] + (punctuationVariants[c] ?? []).filter { $0 != full } + [String(c)]
    }

    /// "`" + key → full-width symbol.
    static let symbols: [Character: String] = [
        ",": "，", "<": "，", ".": "。", ">": "。", "/": "？", "?": "？", ";": "；", ":": "：",
        "'": "、", "\\": "、", "\"": "「", "[": "「", "]": "」", "{": "『", "}": "』",
        "(": "（", ")": "）", "!": "！", "~": "～", "-": "——", "_": "——", "=": "＝",
    ]

    static let fullwidth: [Character: String] = [
        "<": "，", ">": "。", "?": "？", "!": "！", ":": "：", "\"": "「", "(": "（", ")": "）",
        "{": "『", "}": "』", "[": "「", "]": "」", "~": "～", "_": "——", "\\": "、",
    ]

    /// Ctrl + key → full-width symbol, whatever the context.
    static let controlSymbols: [Character: String] = [
        ";": "；", "'": "、", ",": "，", ".": "。", "/": "？",
    ]

    /// "`" then space (or ↓): every full-width symbol, most used first.
    static let symbolTable: [String] = [
        "，", "。", "、", "；", "：", "？", "！", "「", "」",
        "『", "』", "（", "）", "《", "》", "〈", "〉", "…",
        "——", "～", "・", "【", "】", "〔", "〕", "＂", "＇",
        "＋", "－", "×", "÷", "＝", "≠", "≦", "≧", "％",
        "＃", "＆", "＊", "＠", "／", "＼", "｜", "＿", "※",
        "○", "●", "△", "▲", "□", "■", "☆", "★", "◎",
        "→", "←", "↑", "↓", "℃", "°", "√", "∞", "　",
    ]

    /// Ctrl + ; ' , . / → ；、，。？ (commits any composition first). nil: not one of them,
    /// the key is a shortcut for the app.
    public func handleControl(_ c: Character) -> KeyResult? {
        guard let symbol = CompositionEngine.controlSymbols[c] else { return nil }
        lastCommit = nil
        candidates = []
        pendingBacktick = false
        if !inserting.isEmpty { splice(inserting); inserting = [] }
        return KeyResult(handled: true, commit: commitHeld() + symbol)
    }

    private func openSymbolTable() {
        candidates = CompositionEngine.symbolTable.map { Candidate(range: 0..<0, text: $0) }
        candidateIndex = 0
        isSymbolTable = true
        isPunctuationTable = false
    }

    // MARK: - Candidates (for the last Zhuyin segment)

    /// Opens candidates for the phrase ending at the cursor (default: the last syllable).
    private func openCandidates() {
        guard let stop = candidateStop else { return }
        let segs = segments
        let seg = segs[stop.segIndex]
        let syl = convertibleSyllables(seg, final: stop.segIndex < segs.count - 1).syllables
        candidates = withEmoji(converter.candidates(syl, endingAt: stop.local))
        candidateSegmentStart = seg.range.lowerBound
        candidateIndex = 0
        isSymbolTable = false
        isPunctuationTable = false
    }

    /// At most this many emoji on one page of candidates; the rest move to later pages.
    static let emojiPerPage = 2

    /// The emoji a candidate names go right after it (see `showEmoji`), at most
    /// `emojiPerPage` on a page so the other characters stay in view.
    private func withEmoji(_ list: [Candidate]) -> [Candidate] {
        let table = classifier.lexicon.emoji
        guard showEmoji, !table.isEmpty else { return list }
        var out: [Candidate] = []
        var seen = Set(list.map(\.text))
        var pending: [Candidate] = []
        var emojiOnPage = 0
        func add(_ c: Candidate, emoji: Bool) {
            if out.count % pageSize == 0 { emojiOnPage = 0 }
            out.append(c)
            if emoji { emojiOnPage += 1 }
        }
        func flush() {
            while !pending.isEmpty && (out.count % pageSize == 0 || emojiOnPage < Self.emojiPerPage) {
                add(pending.removeFirst(), emoji: true)
            }
        }
        var i = 0
        while i < list.count {
            let c = list[i]
            add(c, emoji: false)
            i += 1
            // 上's arrow stays right after it; the emoji come next.
            if i < list.count, list[i].text == Converter.arrows[c.text] { add(list[i], emoji: false); i += 1 }
            for e in table[c.text] ?? [] where !seen.contains(e) {
                seen.insert(e)
                pending.append(Candidate(range: c.range, text: e))
            }
            flush()
        }
        return out   // emoji still pending when the characters run out are left out
    }

    /// Picks a candidate. Returns the text to commit when it comes from the symbol table.
    @discardableResult
    public func selectCandidate(_ index: Int) -> String? {
        guard candidates.indices.contains(index) else { return nil }
        lastCommit = nil
        let c = candidates[index]
        if isPunctuationTable {
            punctuationChoice = c.text
            candidates = []
            isPunctuationTable = false
            return nil
        }
        if isSymbolTable {
            candidates = []
            isSymbolTable = false
            return c.text
        }
        var here = (fixed[candidateSegmentStart] ?? [:]).filter { !$0.key.overlaps(c.range) }
        here[c.range] = c.text
        fixed[candidateSegmentStart] = here
        candidates = []
        return nil
    }

    private func handleCandidateKey(_ key: KeyInput) -> KeyResult {
        var commit: String?
        switch key {
        case .character(let c) where c.isNumber && c != "0":
            commit = selectCandidate(Int(String(c))! - 1 + pageStart)
        case .character(" "), .enter:
            commit = selectCandidate(candidateIndex)
        case .down, .right:
            candidateIndex = min(candidates.count - 1, candidateIndex + 1)
        case .up, .left:
            candidateIndex = max(0, candidateIndex - 1)
        case .escape, .backspace:
            candidates = []
            isSymbolTable = false
            isPunctuationTable = false
        default:
            break
        }
        return KeyResult(handled: true, commit: commit)
    }

    public var pageSize = 9
    private var pageStart: Int { (candidateIndex / pageSize) * pageSize }

    // MARK: - Commit

    @discardableResult
    private func commitCurrent(_ given: [Segment]? = nil) -> String {
        let segs = given ?? segments
        let text = segs.map { render($0, final: true, committing: true) }.joined()
        rememberPicks(segs)
        recentText = String((rerankContext + text).suffix(20))
        if let forced = forcedMode {
            classifier.learned.record(String(keys[forcedStart..<max(forcedStart, min(forcedCount, keys.count))]), as: forced)
        }
        previousMode = segs.last?.mode
        previousCommitTime = now()
        reset()
        return text
    }

    /// Commits on space and remembers it for an after-the-fact Tab flip. English gets the
    /// space too.
    private func commitFlippable(_ given: [Segment]? = nil) -> String {
        let segs = given ?? segments
        let typed = keys, context = recentText
        let mode = segs.last?.mode ?? .zhuyin
        let text = commitCurrent(segs) + (mode == .literal ? " " : "")
        // Only Dachen keys can be reread as Zhuyin ("Hello" or "C++" cannot).
        let canFlip = mode == .zhuyin || typed.allSatisfy { $0 == " " || DachenLayout.isZhuyinKey($0) }
        lastCommit = canFlip ? LastCommit(keys: typed, text: text, mode: mode, recentText: context) : nil
        return text
    }

    /// The text Tab would replace: the last commit, if nothing has been typed since. The
    /// shell checks that the app's text before the caret still ends with it, then calls
    /// `flipLastCommit()`; otherwise Tab goes through `handle` as usual.
    public var flippableText: String? { lastCommit?.text }

    /// Retypes the last commit in the other mode and learns the correction. Returns the
    /// text to put in place of `flippableText`. Tab again flips it back.
    public func flipLastCommit() -> String? {
        guard let last = lastCommit, !last.keys.isEmpty else { return nil }
        reset()
        keys = last.keys
        recentText = last.recentText
        if last.mode == .zhuyin {
            while keys.last == " " { keys.removeLast() }   // first-tone spaces aren't English
        }
        forcedMode = last.mode == .zhuyin ? .literal : .zhuyin
        forcedCount = keys.count
        forcedStart = 0
        forcedPrefix = []
        forcedEnd = nil
        return commitFlippable()
    }

    /// A key the engine didn't see (the shell passed it on): no flip after it.
    public func forgetLastCommit() {
        lastCommit = nil
    }

    /// Candidates the user picked are remembered and come first next time.
    private func rememberPicks(_ segs: [Segment]) {
        for seg in segs where seg.mode == .zhuyin {
            guard let picks = fixed[seg.range.lowerBound], !picks.isEmpty else { continue }
            let syl = convertibleSyllables(seg, final: true).syllables
            for (range, text) in picks where range.upperBound <= syl.count {
                classifier.history.record(Array(syl[range]), phrase: text)
            }
        }
    }

    /// Commits whatever is composed (e.g. the app lost focus). Returns "" when empty.
    public func commitAll() -> String {
        lastCommit = nil
        return commitHeld()
    }

    public func reset() {
        keys = []
        inserting = []
        held = nil
        pendingBacktick = false
        pendingPunctuation = nil
        cursor = nil
        forcedMode = nil
        forcedStart = 0
        forcedPrefix = []
        forcedEnd = nil
        fixed = [:]
        candidates = []
        isSymbolTable = false
        isPunctuationTable = false
    }
}
