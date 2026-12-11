import Foundation

/// Word-level diff between the live dictation text shown in the composer and the
/// finalized transcript returned at stop.
///
/// Engine-agnostic: any take whose final text differs from the live text produces
/// a diff classifying:
/// - **word changes** (substitutions, insertions, deletions, merges, splits) that
///   drive the inline animation AND increment the notice's changed-word count, and
/// - **case/punctuation changes** that animate inline with a quieter mark on the changed
///   characters, and do not count toward the notice's changed-word count.
///
/// `marks(caseAndPunctuation:context:unfolded:)` turns the diff into what a surface draws.
struct DictationFinalPassDiff: Equatable, Sendable {
    struct WordChange: Equatable, Sendable {
        let removedText: String
        let insertedText: String
        /// UTF-16 range in `finalText` covering the inserted/changed words, or a
        /// zero-length anchor range for a pure deletion.
        let finalRange: NSRange
        /// UTF-16 offset in `finalText` where `removedText` should be anchored.
        let removalAnchorOffset: Int
        /// Number of changed words this hunk contributes to the notice count
        /// (1 for a merge/split boundary change, otherwise max(removed, inserted)).
        let wordCount: Int
    }

    struct CaseOrPunctuationChange: Equatable, Sendable {
        let liveText: String
        let finalText: String
        /// UTF-16 range in `finalText` to highlight (zero-length when punctuation was removed).
        let finalRange: NSRange
    }

    /// A removed word span, drawn in the text-layout overlay and never inserted into the text.
    struct RemovedOverlayItem: Equatable, Sendable {
        let text: String
        /// UTF-16 offset in the drawn text (`Marks.text`) where this removed span sat.
        let anchorOffset: Int
    }

    /// Changed case and punctuation the final text can mark: punctuation that was only
    /// removed leaves nothing to mark, so neither the toggle nor the count includes it.
    var markedCaseOrPunctuationCount: Int {
        caseOrPunctuationChanges.filter { !$0.changedCharacterRanges.isEmpty }.count
    }

    let liveText: String
    let finalText: String
    let wordChanges: [WordChange]
    let caseOrPunctuationChanges: [CaseOrPunctuationChange]

    /// Count of changed words (case and punctuation changes alone yield 0).
    var changedWordCount: Int {
        wordChanges.reduce(0) { $0 + $1.wordCount }
    }

    /// True when `marks()` has something to draw: a changed or removed word, or a changed
    /// case or punctuation character (punctuation that was only removed draws nothing).
    var hasAnyVisualChange: Bool {
        // Every word change inserts or removes words.
        !wordChanges.isEmpty || markedCaseOrPunctuationCount > 0
    }

    /// True when at least one word changed and the post-settle notice should show.
    var showsNotice: Bool {
        changedWordCount > 0
    }

    var noticeSummary: String {
        changedWordCount == 1
            ? "Final pass changed 1 word"
            : "Final pass changed \(changedWordCount) words"
    }

    // MARK: - Compute

    /// Returns a diff when both `live` and `final` have content and differ, or `nil`
    /// when there was no live preview shown or the text is unchanged.
    static func compute(live: String, final: String) -> Self? {
        let trimmedLive = live.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedFinal = final.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLive.isEmpty, !trimmedFinal.isEmpty, live != final else {
            return nil
        }

        let liveTokens = tokenize(live)
        let finalTokens = tokenize(final)
        guard !liveTokens.isEmpty || !finalTokens.isEmpty else {
            return nil
        }

        let alignedPairs = lcsAlignment(live: liveTokens, final: finalTokens)
        let finalLength = (final as NSString).length

        var wordChanges: [WordChange] = []
        var caseOrPunctChanges: [CaseOrPunctuationChange] = []

        var liveCursor = 0
        var finalCursor = 0

        for pair in alignedPairs {
            collectHunk(
                removed: Array(liveTokens[liveCursor..<pair.liveIndex]),
                inserted: Array(finalTokens[finalCursor..<pair.finalIndex]),
                nextAnchorOffset: finalTokens[pair.finalIndex].range.location,
                wordChanges: &wordChanges,
                caseOrPunctChanges: &caseOrPunctChanges
            )

            let liveToken = liveTokens[pair.liveIndex]
            let finalToken = finalTokens[pair.finalIndex]
            if liveToken.rawText != finalToken.rawText {
                caseOrPunctChanges.append(CaseOrPunctuationChange(
                    liveText: liveToken.rawText,
                    finalText: finalToken.rawText,
                    finalRange: finalToken.range
                ))
            }

            liveCursor = pair.liveIndex + 1
            finalCursor = pair.finalIndex + 1
        }

        collectHunk(
            removed: Array(liveTokens[liveCursor..<liveTokens.count]),
            inserted: Array(finalTokens[finalCursor..<finalTokens.count]),
            nextAnchorOffset: finalLength,
            wordChanges: &wordChanges,
            caseOrPunctChanges: &caseOrPunctChanges
        )

        let diff = Self(
            liveText: live,
            finalText: final,
            wordChanges: wordChanges,
            caseOrPunctuationChanges: caseOrPunctChanges
        )
        return diff.hasAnyVisualChange ? diff : nil
    }

    // MARK: - Hunk classification

    private static func collectHunk(
        removed: [Token],
        inserted: [Token],
        nextAnchorOffset: Int,
        wordChanges: inout [WordChange],
        caseOrPunctChanges: inout [CaseOrPunctuationChange]
    ) {
        guard !removed.isEmpty || !inserted.isEmpty else { return }

        let removedWords = removed.filter { !$0.isPunctuationOnly }
        let insertedWords = inserted.filter { !$0.isPunctuationOnly }
        let removedPunct = removed.filter(\.isPunctuationOnly)
        let insertedPunct = inserted.filter(\.isPunctuationOnly)

        // Punctuation-only tokens that sit outside or alongside word changes are
        // classified separately so punctuation never inflates the word-change count.
        if removedWords.isEmpty && insertedWords.isEmpty {
            for token in insertedPunct {
                caseOrPunctChanges.append(CaseOrPunctuationChange(
                    liveText: "",
                    finalText: token.rawText,
                    finalRange: token.range
                ))
            }
            for token in removedPunct {
                caseOrPunctChanges.append(CaseOrPunctuationChange(
                    liveText: token.rawText,
                    finalText: "",
                    finalRange: NSRange(location: nextAnchorOffset, length: 0)
                ))
            }
            return
        }

        // Split leading/trailing punctuation-only tokens out of mixed word hunks
        // (common in CJK: "很好" -> "不错。").
        var coreInserted = inserted
        var trailingInsertedPunct: [Token] = []
        while let first = coreInserted.first, first.isPunctuationOnly {
            caseOrPunctChanges.append(CaseOrPunctuationChange(
                liveText: "",
                finalText: first.rawText,
                finalRange: first.range
            ))
            coreInserted.removeFirst()
        }
        while let last = coreInserted.last, last.isPunctuationOnly {
            trailingInsertedPunct.insert(last, at: 0)
            coreInserted.removeLast()
        }

        var coreRemoved = removed
        while let first = coreRemoved.first, first.isPunctuationOnly {
            coreRemoved.removeFirst()
        }
        while let last = coreRemoved.last, last.isPunctuationOnly {
            coreRemoved.removeLast()
        }

        let removedText = joinDisplayText(coreRemoved)
        let insertedText = joinDisplayText(coreInserted)
        let finalRange: NSRange
        let anchorOffset: Int
        if let firstInserted = coreInserted.first, let lastInserted = coreInserted.last {
            let start = firstInserted.range.location
            let end = lastInserted.range.location + lastInserted.range.length
            finalRange = NSRange(location: start, length: max(0, end - start))
            anchorOffset = start
        } else {
            finalRange = NSRange(location: nextAnchorOffset, length: 0)
            anchorOffset = nextAnchorOffset
        }

        let wordCount = classifyWordCount(
            removedWords: removedWords,
            insertedWords: insertedWords
        )

        wordChanges.append(WordChange(
            removedText: removedText,
            insertedText: insertedText,
            finalRange: finalRange,
            removalAnchorOffset: anchorOffset,
            wordCount: wordCount
        ))

        for token in trailingInsertedPunct {
            caseOrPunctChanges.append(CaseOrPunctuationChange(
                liveText: "",
                finalText: token.rawText,
                finalRange: token.range
            ))
        }
    }

    private static func classifyWordCount(
        removedWords: [Token],
        insertedWords: [Token]
    ) -> Int {
        if !removedWords.isEmpty, !insertedWords.isEmpty,
           removedWords.count != insertedWords.count,
           isMergeOrSplit(removedWords: removedWords, insertedWords: insertedWords) {
            return 1
        }
        return max(removedWords.count, insertedWords.count)
    }

    /// True when the removed and inserted tokens spell the exact same letters/digits
    /// once word boundaries and internal joiners (spaces, hyphens, apostrophes) are
    /// ignored — e.g. "sim pool" <-> "sim-pool", "check out" <-> "checkout".
    private static func isMergeOrSplit(
        removedWords: [Token],
        insertedWords: [Token]
    ) -> Bool {
        let removedJoined = alnumNormalized(removedWords.map(\.wordKey).joined())
        let insertedJoined = alnumNormalized(insertedWords.map(\.wordKey).joined())
        return !removedJoined.isEmpty && removedJoined == insertedJoined
    }

    private static func alnumNormalized(_ text: String) -> String {
        String(text.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        }).lowercased()
    }

    private static func joinDisplayText(_ tokens: [Token]) -> String {
        guard !tokens.isEmpty else { return "" }
        var output = ""
        for (index, token) in tokens.enumerated() {
            if index > 0 {
                let previous = tokens[index - 1]
                let wereAdjacent = previous.range.location + previous.range.length == token.range.location
                let needsSpace = !(wereAdjacent || token.isPunctuationOnly)
                if needsSpace {
                    output += " "
                }
            }
            output += token.rawText
        }
        return output
    }

    // MARK: - LCS Alignment

    private struct AlignedPair {
        let liveIndex: Int
        let finalIndex: Int
    }

    /// Largest DP cell budget before falling back to prefix/suffix hunking so
    /// pathological transcripts never stall the main thread.
    private static let maxDPMatrixCells = 250_000

    private static func lcsAlignment(live: [Token], final: [Token]) -> [AlignedPair] {
        guard !live.isEmpty, !final.isEmpty else { return [] }

        // Trim exact-text leading and trailing tokens first so DP only runs on
        // the modified middle span.
        var prefix = 0
        while prefix < live.count, prefix < final.count,
              live[prefix].rawText == final[prefix].rawText {
            prefix += 1
        }

        var suffix = 0
        while live.count - suffix - 1 >= prefix,
              final.count - suffix - 1 >= prefix,
              live[live.count - suffix - 1].rawText == final[final.count - suffix - 1].rawText {
            suffix += 1
        }

        var pairs: [AlignedPair] = []
        pairs.reserveCapacity(min(live.count, final.count))
        for i in 0..<prefix {
            pairs.append(AlignedPair(liveIndex: i, finalIndex: i))
        }

        let liveMidStart = prefix
        let liveMidEnd = live.count - suffix
        let finalMidStart = prefix
        let finalMidEnd = final.count - suffix
        let m = liveMidEnd - liveMidStart
        let n = finalMidEnd - finalMidStart

        if m > 0, n > 0, m * n <= maxDPMatrixCells {
            let cols = n + 1
            var dp = Array(repeating: 0, count: (m + 1) * cols)
            for i in stride(from: m - 1, through: 0, by: -1) {
                let liveKey = live[liveMidStart + i].matchKey
                let rowOffset = i * cols
                let nextRowOffset = (i + 1) * cols
                for j in stride(from: n - 1, through: 0, by: -1) {
                    if liveKey == final[finalMidStart + j].matchKey {
                        dp[rowOffset + j] = dp[nextRowOffset + j + 1] + 1
                    } else {
                        dp[rowOffset + j] = max(dp[nextRowOffset + j], dp[rowOffset + j + 1])
                    }
                }
            }

            var i = 0
            var j = 0
            while i < m, j < n {
                if live[liveMidStart + i].matchKey == final[finalMidStart + j].matchKey {
                    pairs.append(AlignedPair(liveIndex: liveMidStart + i, finalIndex: finalMidStart + j))
                    i += 1
                    j += 1
                } else if dp[(i + 1) * cols + j] >= dp[i * cols + (j + 1)] {
                    i += 1
                } else {
                    j += 1
                }
            }
        }

        for k in stride(from: suffix - 1, through: 0, by: -1) {
            pairs.append(AlignedPair(
                liveIndex: live.count - 1 - k,
                finalIndex: final.count - 1 - k
            ))
        }

        return pairs
    }

    // MARK: - Tokenization

    private struct Token {
        let rawText: String
        let range: NSRange
        let wordKey: String
        let isPunctuationOnly: Bool

        /// Key used by LCS: words match by normalized `wordKey` (ignoring case and
        /// outer punctuation) so case/punct changes align in place; standalone
        /// punctuation only matches identical punctuation.
        var matchKey: String {
            isPunctuationOnly ? "\0" + rawText : wordKey
        }
    }

    private static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var index = text.startIndex
        let end = text.endIndex

        while index < end {
            // Skip whitespace.
            while index < end, isWhitespace(text[index]) {
                index = text.index(after: index)
            }
            guard index < end else { break }

            let runStart = index
            while index < end, !isWhitespace(text[index]) {
                index = text.index(after: index)
            }
            let runRange = runStart..<index
            let run = text[runRange]

            if !run.allSatisfy(\.isASCII),
               let segmented = tokenizeNoSpaceRun(runRange, in: text) {
                tokens.append(contentsOf: segmented)
            } else {
                let raw = String(run)
                let key = normalizedWordKey(raw)
                tokens.append(Token(
                    rawText: raw,
                    range: NSRange(runRange, in: text),
                    wordKey: key,
                    isPunctuationOnly: key.isEmpty
                ))
            }
        }

        return tokens
    }

    /// Routes any non-whitespace run that ICU `.byWords` segments into multiple adjacent
    /// words (CJK, Thai, Lao, Khmer, Myanmar, …) through `.byWords`, while keeping single
    /// words and punctuated compounds (e.g. `sim-pool`, `Hello,`) intact.
    private static func tokenizeNoSpaceRun(
        _ runRange: Range<String.Index>,
        in fullText: String
    ) -> [Token]? {
        var wordRanges: [Range<String.Index>] = []
        fullText.enumerateSubstrings(
            in: runRange,
            options: [.byWords, .substringNotRequired]
        ) { _, wordRange, _, _ in
            guard !wordRange.isEmpty else { return }
            wordRanges.append(wordRange)
        }

        // Rejoin embedded hyphen/apostrophe compounds (e.g. "在sim-pool里" -> "在", "sim-pool", "里").
        var mergedRanges: [Range<String.Index>] = []
        mergedRanges.reserveCapacity(wordRanges.count)
        for range in wordRanges {
            if let previous = mergedRanges.last,
               previous.upperBound < range.lowerBound {
                let gap = fullText[previous.upperBound..<range.lowerBound]
                if gap.count == 1, let ch = gap.first, isInternalWordJoiner(ch) {
                    mergedRanges[mergedRanges.count - 1] = previous.lowerBound..<range.upperBound
                    continue
                }
            }
            mergedRanges.append(range)
        }
        // One word ("Hello,", "sim-pool") stays a single token; split only multi-word runs.
        guard mergedRanges.count > 1 else { return nil }

        var tokens: [Token] = []
        var cursor = runRange.lowerBound
        for wordRange in mergedRanges {
            appendGapTokens(in: cursor..<wordRange.lowerBound, of: fullText, into: &tokens)
            let raw = String(fullText[wordRange])
            let key = normalizedWordKey(raw)
            tokens.append(Token(
                rawText: raw,
                range: NSRange(wordRange, in: fullText),
                wordKey: key,
                isPunctuationOnly: key.isEmpty
            ))
            cursor = wordRange.upperBound
        }
        appendGapTokens(in: cursor..<runRange.upperBound, of: fullText, into: &tokens)
        return tokens
    }

    private static func appendGapTokens(
        in gapRange: Range<String.Index>,
        of fullText: String,
        into tokens: inout [Token]
    ) {
        var index = gapRange.lowerBound
        while index < gapRange.upperBound {
            let next = fullText.index(after: index)
            let raw = String(fullText[index..<next])
            let key = normalizedWordKey(raw)
            tokens.append(Token(
                rawText: raw,
                range: NSRange(index..<next, in: fullText),
                wordKey: key,
                isPunctuationOnly: key.isEmpty
            ))
            index = next
        }
    }

    private static func isInternalWordJoiner(_ ch: Character) -> Bool {
        ch == "-" || ch == "'" || ch == "\u{2019}"
    }

    private static func normalizedWordKey(_ raw: String) -> String {
        let scalars = raw.unicodeScalars
        var start = scalars.startIndex
        var end = scalars.endIndex
        while start < end, CharacterSet.punctuationCharacters.contains(scalars[start]) {
            start = scalars.index(after: start)
        }
        while end > start {
            let prev = scalars.index(before: end)
            if CharacterSet.punctuationCharacters.contains(scalars[prev]) {
                end = prev
            } else {
                break
            }
        }
        guard start < end else { return "" }
        return String(scalars[start..<end]).lowercased()
    }

    private static func isWhitespace(_ ch: Character) -> Bool {
        ch.unicodeScalars.allSatisfy { CharacterSet.whitespacesAndNewlines.contains($0) }
    }
}

/// How much of a take's committed live text its final text kept, as numbers only.
struct DictationLiveRetention: Equatable, Sendable {
    /// Committed live words shown at stop; CJK and kana count per character.
    let committedWords: Int
    /// The longest run of contiguous committed words the final text lacks, or nil when the
    /// take is too long to align within the budget.
    let missingRunMax: Int?
}

extension DictationFinalPassDiff {
    /// Largest alignment matrix `liveRetention` builds (2 bytes a cell): about 2,000 × 2,000
    /// differing words.
    static let maxRetentionCells = 4_000_000

    /// Aligns the committed live words with the final words (LCS over normalized words, as
    /// the final-pass diff matches them, with CJK and kana per character so a different word
    /// segmentation is not a loss) and measures the longest run of live words left unmatched.
    static func liveRetention(committed: String, final: String) -> DictationLiveRetention {
        let live = retentionUnits(committed)
        let kept = retentionUnits(final)
        var prefix = 0
        while prefix < live.count, prefix < kept.count, live[prefix] == kept[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < live.count - prefix, suffix < kept.count - prefix,
              live[live.count - 1 - suffix] == kept[kept.count - 1 - suffix] {
            suffix += 1
        }
        let m = live.count - prefix - suffix
        let n = kept.count - prefix - suffix
        guard m > 0, n > 0 else {
            return DictationLiveRetention(committedWords: live.count, missingRunMax: m)
        }
        guard m * n <= maxRetentionCells else {
            return DictationLiveRetention(committedWords: live.count, missingRunMax: nil)
        }

        // dp[i][j]: LCS length of live[prefix+i..<end] and kept[prefix+j..<end]. Values never
        // exceed min(m, n), which the cell budget keeps under UInt16.max.
        let cols = n + 1
        var dp = [UInt16](repeating: 0, count: (m + 1) * cols)
        for i in stride(from: m - 1, through: 0, by: -1) {
            let word = live[prefix + i]
            for j in stride(from: n - 1, through: 0, by: -1) {
                dp[i * cols + j] = word == kept[prefix + j]
                    ? dp[(i + 1) * cols + j + 1] + 1
                    : max(dp[(i + 1) * cols + j], dp[i * cols + j + 1])
            }
        }

        var i = 0
        var j = 0
        var run = 0
        var longest = 0
        while i < m {
            if j < n, live[prefix + i] == kept[prefix + j] {
                run = 0
                i += 1
                j += 1
            } else if j < n, dp[i * cols + j + 1] > dp[(i + 1) * cols + j] {
                j += 1
            } else {
                run += 1
                longest = max(longest, run)
                i += 1
            }
        }
        return DictationLiveRetention(committedWords: live.count, missingRunMax: longest)
    }

    /// The diff's word keys without punctuation, with CJK and kana split per character.
    private static func retentionUnits(_ text: String) -> [String] {
        var units: [String] = []
        for token in tokenize(text) where !token.isPunctuationOnly {
            guard token.wordKey.unicodeScalars.contains(where: isPerCharacterScalar) else {
                units.append(token.wordKey)
                continue
            }
            for character in token.wordKey
            where character.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) {
                units.append(String(character))
            }
        }
        return units
    }

    private static func isPerCharacterScalar(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.isIdeographic { return true }
        switch scalar.value {
        case 0x3040 ... 0x30FF, 0x31F0 ... 0x31FF, 0xFF66 ... 0xFF9F: return true
        default: return false
        }
    }
}

// MARK: - Marks: the diff as a surface draws it

extension DictationFinalPassDiff.CaseOrPunctuationChange {
    /// The characters the final pass changed inside this token ("i" → "I" marks "I";
    /// "twice." → "twice?" marks "?"), in `finalText` UTF-16 offsets. Empty when
    /// punctuation was only removed: there is nothing left to mark.
    var changedCharacterRanges: [NSRange] {
        guard finalRange.length > 0 else { return [] }
        let live = Array(liveText)
        let final = Array(finalText)
        func sameLetter(_ a: Character, _ b: Character) -> Bool { a.lowercased() == b.lowercased() }
        var prefix = 0
        while prefix < live.count, prefix < final.count, sameLetter(live[prefix], final[prefix]) {
            prefix += 1
        }
        var suffix = 0
        while suffix < live.count - prefix, suffix < final.count - prefix,
              sameLetter(live[live.count - 1 - suffix], final[final.count - 1 - suffix]) {
            suffix += 1
        }
        // A letter whose case changed, and everything between the shared prefix and suffix.
        var marked = [Bool](repeating: false, count: final.count)
        for k in 0..<prefix where live[k] != final[k] { marked[k] = true }
        for k in prefix..<(final.count - suffix) { marked[k] = true }
        for k in 0..<suffix where live[live.count - 1 - k] != final[final.count - 1 - k] {
            marked[final.count - 1 - k] = true
        }
        var ranges: [NSRange] = []
        var offset = finalRange.location
        for (index, character) in final.enumerated() {
            let length = character.utf16.count
            if marked[index] {
                if let last = ranges.last, NSMaxRange(last) == offset {
                    ranges[ranges.count - 1].length += length
                } else {
                    ranges.append(NSRange(location: offset, length: length))
                }
            }
            offset += length
        }
        return ranges
    }
}

extension DictationFinalPassDiff {
    /// The diff as one surface draws it. The composer draws the whole final text; Show
    /// draws an excerpt with long unchanged runs folded into "…". Both hand it to the same
    /// renderer: `PastableUITextView.applyStyledText` for the marks and
    /// `DictationFinalPassRemovalOverlayView` for the struck removed words.
    struct Marks: Equatable, Sendable {
        /// The final text, with each folded run replaced by "…".
        let text: String
        /// Changed words in `text`: a green fill and underline.
        let wordRanges: [NSRange]
        /// Changed case and punctuation characters in `text`: a quiet mark, no fill.
        let quietRanges: [NSRange]
        /// Removed words, struck in red at their anchor in `text`.
        let removed: [RemovedOverlayItem]
        /// The "…" standing for unchanged runs.
        let elisions: [Elision]
        /// What VoiceOver reads for `text`: each word change in place ("changed X to Y",
        /// "added Y", "removed X") and each fold as its size ("N unchanged words").
        let spokenText: String
    }

    struct Elision: Equatable, Sendable {
        /// The "…" in `Marks.text`.
        let range: NSRange
        /// The unchanged run it stands for, in `finalText`; `marks(unfolded:)` shows it again.
        let hiddenRange: NSRange
        let hiddenWordCount: Int
    }

    static let elisionMark = "…"

    /// - Parameters:
    ///   - caseAndPunctuation: Marks case and punctuation changes; folded away when false.
    ///   - context: Words kept on each side of a marked change; nil keeps the whole text.
    ///   - unfolded: Ranges of `finalText` that stay shown whatever `context` folds.
    ///   - minimumElidedWords: A shorter unchanged run stays as text.
    func marks(
        caseAndPunctuation: Bool = true,
        context: Int? = nil,
        unfolded: [NSRange] = [],
        minimumElidedWords: Int = 4
    ) -> Marks {
        let quiet = caseAndPunctuation ? caseOrPunctuationChanges.flatMap(\.changedCharacterRanges) : []
        let runs = context.map {
            foldableRuns(around: quiet, context: $0, unfolded: unfolded, minimumWords: minimumElidedWords)
        } ?? []

        let source = finalText as NSString
        let markLength = (Self.elisionMark as NSString).length
        let shown = NSMutableString()
        var cursor = 0
        var shifts: [(from: Int, delta: Int)] = []
        var elisions: [Elision] = []
        for run in runs {
            shown.append(source.substring(with: NSRange(location: cursor, length: run.range.location - cursor)))
            elisions.append(Elision(
                range: NSRange(location: shown.length, length: markLength),
                hiddenRange: run.range,
                hiddenWordCount: run.words
            ))
            shown.append(Self.elisionMark)
            cursor = NSMaxRange(run.range)
            shifts.append((cursor, shown.length - cursor))
        }
        shown.append(source.substring(from: cursor))

        // A change never sits inside a folded run, so each offset moves by the folds before it.
        func shifted(_ range: NSRange) -> NSRange {
            NSRange(location: range.location + (shifts.last { range.location >= $0.from }?.delta ?? 0), length: range.length)
        }
        var readings: [(range: NSRange, words: String)] = wordChanges.map { change in
            let range = change.finalRange.length > 0
                ? change.finalRange
                : NSRange(location: change.removalAnchorOffset, length: 0)
            let words = switch (change.removedText.isEmpty, change.insertedText.isEmpty) {
            case (false, false): "changed \(change.removedText) to \(change.insertedText)"
            case (true, _): "added \(change.insertedText)"
            case (_, true): "removed \(change.removedText)"
            }
            return (shifted(range), words)
        }
        readings += elisions.map { elision in
            let words = elision.hiddenWordCount == 1 ? "1 unchanged word" : "\(elision.hiddenWordCount) unchanged words"
            return (elision.range, words)
        }
        readings.sort { $0.range.location < $1.range.location }

        return Marks(
            text: shown as String,
            wordRanges: wordChanges.map(\.finalRange).filter { $0.length > 0 }.map(shifted),
            quietRanges: quiet.map(shifted),
            removed: wordChanges.compactMap { change in
                guard !change.removedText.isEmpty else { return nil }
                return RemovedOverlayItem(
                    text: change.removedText,
                    anchorOffset: shifted(NSRange(location: change.removalAnchorOffset, length: 0)).location
                )
            },
            elisions: elisions,
            spokenText: Self.spokenText(shown, readings: readings)
        )
    }

    /// The unchanged runs `marks(context:)` folds: at least `minimumWords` words, more than
    /// `context` words from every change, and outside every `unfolded` range.
    private func foldableRuns(
        around quiet: [NSRange],
        context: Int,
        unfolded: [NSRange],
        minimumWords: Int
    ) -> [(range: NSRange, words: Int)] {
        let changes = wordChanges.map {
            $0.finalRange.length > 0 ? $0.finalRange : NSRange(location: $0.removalAnchorOffset, length: 0)
        } + quiet
        // Nothing marked: nothing to fold around, so the whole text shows.
        guard !changes.isEmpty else { return [] }
        let tokens = Self.tokenize(finalText)
        var keep = [Bool](repeating: false, count: tokens.count)
        // The tokens a range touches; a removal's empty anchor touches the word it sits before.
        func touching(_ range: NSRange) -> ClosedRange<Int>? {
            var low = 0
            var high = tokens.count
            while low < high {
                let middle = (low + high) / 2
                if NSMaxRange(tokens[middle].range) < range.location { low = middle + 1 } else { high = middle }
            }
            guard low < tokens.count else { return nil }
            var last = low
            while last + 1 < tokens.count, tokens[last + 1].range.location <= NSMaxRange(range) { last += 1 }
            return low...last
        }
        for change in changes {
            guard let near = touching(change) else { continue }
            for index in max(0, near.lowerBound - context)...min(tokens.count - 1, near.upperBound + context) {
                keep[index] = true
            }
        }
        for range in unfolded {
            guard let near = touching(range) else { continue }
            for index in near { keep[index] = true }
        }

        var runs: [(range: NSRange, words: Int)] = []
        var index = 0
        while index < tokens.count {
            guard !keep[index] else { index += 1; continue }
            var end = index
            while end + 1 < tokens.count, !keep[end + 1] { end += 1 }
            let words = tokens[index...end].filter { !$0.isPunctuationOnly }.count
            if words >= minimumWords {
                let start = tokens[index].range.location
                runs.append((NSRange(location: start, length: NSMaxRange(tokens[end].range) - start), words))
            }
            index = end + 1
        }
        return runs
    }

    /// `text` with each reading spoken in place of its range, the pieces joined by a pause.
    private static func spokenText(_ text: NSString, readings: [(range: NSRange, words: String)]) -> String {
        var pieces: [String] = []
        var cursor = 0
        func appendText(upTo end: Int) {
            let piece = text.substring(with: NSRange(location: cursor, length: end - cursor))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty { pieces.append(piece) }
        }
        for reading in readings {
            appendText(upTo: reading.range.location)
            pieces.append(reading.words)
            cursor = NSMaxRange(reading.range)
        }
        appendText(upTo: text.length)

        var spoken = ""
        for piece in pieces {
            if let last = spoken.last {
                // Text that ends a clause already pauses; anything else takes a comma.
                spoken += last.isPunctuation ? " " : ", "
            }
            spoken += piece
        }
        return spoken
    }
}
