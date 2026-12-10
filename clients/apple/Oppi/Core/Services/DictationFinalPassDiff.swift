import Foundation

/// Word-level diff between the live dictation text shown in the composer and the
/// finalized transcript returned at stop.
///
/// Engine-agnostic: any take whose final text differs from the live text produces
/// a diff classifying:
/// - **word changes** (substitutions, insertions, deletions, merges, splits) that
///   drive the inline animation AND increment the notice's changed-word count, and
/// - **case/punctuation changes** that animate inline (green tint + underline) but
///   do not count toward the notice's changed-word count.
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

    struct RemovedOverlayItem: Equatable, Sendable {
        let text: String
        /// UTF-16 offset in `finalText` where this removed span sat.
        let anchorOffset: Int
    }

    let liveText: String
    let finalText: String
    let wordChanges: [WordChange]
    let caseOrPunctuationChanges: [CaseOrPunctuationChange]

    /// Count of changed words (case and punctuation changes alone yield 0).
    var changedWordCount: Int {
        wordChanges.reduce(0) { $0 + $1.wordCount }
    }

    /// True when the final pass should animate in the composer (word or case/punct diffs).
    var hasAnyVisualChange: Bool {
        !insertedHighlightRanges.isEmpty || !removedOverlays.isEmpty
    }

    /// True when at least one word changed and the post-settle notice should show.
    var showsNotice: Bool {
        changedWordCount > 0
    }

    /// All UTF-16 ranges in `finalText` that receive green tint + underline.
    var insertedHighlightRanges: [NSRange] {
        var ranges: [NSRange] = []
        ranges.reserveCapacity(wordChanges.count + caseOrPunctuationChanges.count)
        for change in wordChanges where change.finalRange.length > 0 {
            ranges.append(change.finalRange)
        }
        for change in caseOrPunctuationChanges where change.finalRange.length > 0 {
            ranges.append(change.finalRange)
        }
        return ranges.sorted { lhs, rhs in
            if lhs.location != rhs.location { return lhs.location < rhs.location }
            return lhs.length < rhs.length
        }
    }

    /// Removed word spans drawn in the text-layout overlay (never inserted into UITextView text).
    var removedOverlays: [RemovedOverlayItem] {
        wordChanges.compactMap { change in
            guard !change.removedText.isEmpty else { return nil }
            return RemovedOverlayItem(text: change.removedText, anchorOffset: change.removalAnchorOffset)
        }
    }

    var noticeSummary: String {
        changedWordCount == 1
            ? "Final pass changed 1 word"
            : "Final pass changed \(changedWordCount) words"
    }

    /// Compact list of case/punctuation changes as `old → new` pairs separated by `" · "`.
    var caseOrPunctuationSummary: String? {
        let pairs = caseOrPunctuationChanges.compactMap { change -> String? in
            if !change.liveText.isEmpty, !change.finalText.isEmpty {
                return "\(change.liveText)\u{00A0}→\u{00A0}\(change.finalText)"
            } else if !change.finalText.isEmpty {
                return "Added \(change.finalText)"
            } else if !change.liveText.isEmpty {
                return "Removed \(change.liveText)"
            } else {
                return nil
            }
        }
        guard !pairs.isEmpty else { return nil }
        return pairs.joined(separator: " · ")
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
