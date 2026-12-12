// Cohere Transcribe 2 — word timestamps from the checkpoint's timing heads.
//
// Port of `CohereAsrV2Processor.align_word_timestamps` (transformers, Apache-2.0) via Yuwp.
// Conforms to `CohereLiveWordTiming` (seam between engine/timer and live session).

import Foundation

public extension CohereTimedWord {
    /// Shifted by a chunk/window start in seconds and rounded to whole 10 ms.
    func offset(by seconds: Double) -> CohereTimedWord {
        CohereTimedWord(
            text: text,
            start: ((seconds + start) * 100).rounded() / 100,
            end: ((seconds + end) * 100).rounded() / 100
        )
    }
}

public extension CohereWordTimingResult {
    /// Shifts both `words` and `ctcWords` by `seconds` (`CohereTimedWord.offset(by:)`).
    func offset(by seconds: Double) -> CohereWordTimingResult {
        CohereWordTimingResult(
            words: words.map { $0.offset(by: seconds) },
            ctcWords: ctcWords.map { $0.offset(by: seconds) },
            error: error
        )
    }
}

public struct CohereWordTimer: CohereLiveWordTiming, Sendable {
    /// `processor_config.json`'s word timing parameters (defaults match `CohereAsrV2Processor`).
    public struct Parameters: Equatable, Sendable {
        public var subsamplingFactor = 8
        public var windowFrames = 48
        public var penalty = 0.05
        public var minDurationFrames = 6
        public var wordStartToken = "▁"

        public init(
            subsamplingFactor: Int = 8,
            windowFrames: Int = 48,
            penalty: Double = 0.05,
            minDurationFrames: Int = 6,
            wordStartToken: String = "▁"
        ) {
            self.subsamplingFactor = subsamplingFactor
            self.windowFrames = windowFrames
            self.penalty = penalty
            self.minDurationFrames = minDurationFrames
            self.wordStartToken = wordStartToken
        }

        public static func load(from directory: URL) -> Self {
            var parameters = Self()
            let url = directory.appendingPathComponent("processor_config.json")
            guard let data = FileManager.default.contents(atPath: url.path),
                  let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else {
                return parameters
            }
            if let value = root["subsampling_factor"] as? NSNumber {
                parameters.subsamplingFactor = value.intValue
            }
            if let value = root["word_boundary_window_frames"] as? NSNumber {
                parameters.windowFrames = value.intValue
            }
            if let value = root["word_boundary_penalty"] as? NSNumber {
                parameters.penalty = value.doubleValue
            }
            if let value = root["word_boundary_min_duration_frames"] as? NSNumber {
                parameters.minDurationFrames = value.intValue
            }
            if let value = root["word_start_token"] as? String {
                parameters.wordStartToken = value
            }
            return parameters
        }
    }

    public static let alignmentTokenizerDirectory = "alignment_tokenizer"
    public static let hopSeconds = Double(CohereAudioFrontEnd.hopLength) / Double(CohereAudioFrontEnd.sampleRate)

    public let heads: CohereAlignmentHeads
    public let tokenizer: CohereTokenizer
    public let alignmentTokenizer: CohereTokenizer
    public let parameters: Parameters
    public let blank: Int

    public var residentBytes: Int {
        heads.residentBytes
    }

    public init(
        heads: CohereAlignmentHeads,
        tokenizer: CohereTokenizer,
        alignmentTokenizer: CohereTokenizer,
        parameters: Parameters
    ) throws {
        guard alignmentTokenizer.vocabSize <= heads.config.vocabSize else {
            throw CohereError.unusableTokenizer(
                "alignment tokenizer vocab (\(alignmentTokenizer.vocabSize)) exceeds word timestamp head classes (\(heads.config.vocabSize))"
            )
        }
        guard let blank = alignmentTokenizer.tokenID(for: parameters.wordStartToken) else {
            throw CohereError.unusableTokenizer(
                "the alignment tokenizer has no \(parameters.wordStartToken) blank"
            )
        }
        guard blank == heads.config.vocabSize - 1 else {
            throw CohereError.unusableTokenizer(
                "the alignment blank is \(blank), the word timestamp head's last class is \(heads.config.vocabSize - 1)"
            )
        }
        self.heads = heads
        self.tokenizer = tokenizer
        self.alignmentTokenizer = alignmentTokenizer
        self.parameters = parameters
        self.blank = blank
    }

    /// Loads timing heads, alignment tokenizer, and processor parameters from a packed model directory.
    public init(directory: URL, config: CohereConfig, tokenizer: CohereTokenizer) throws {
        let heads = try CohereAlignmentHeads(directory: directory, config: config)
        let alignmentTokenizer = try CohereTokenizer(
            directory: directory.appendingPathComponent(Self.alignmentTokenizerDirectory)
        )
        let parameters = Parameters.load(from: directory)
        try self.init(
            heads: heads,
            tokenizer: tokenizer,
            alignmentTokenizer: alignmentTokenizer,
            parameters: parameters
        )
    }

    // MARK: - Words & CTC labels

    /// Each word of `text` with its CTC labels (empty for punctuation-only words), and where
    /// each word ends as `count` of the text up to it. `language` is the prompt language (`nil` = unhinted).
    public func targets(
        _ text: String,
        language: String?,
        endingAt count: (String) -> Int
    ) -> (targets: CohereWordTargets, ends: [Int]) {
        let ids = tokenizer.encode(text: text)
        let noSpace = noSpaceMode(text, language: language)
        let pieces = splitWords(ids, noSpace: noSpace)
        var end = 0
        let ends = noSpace
            ? ids.indices.map { count(tokenizer.decode(tokens: Array(ids[...$0]), skipSpecialTokens: false)) }
            : pieces.map { end += count($0); return end }
        return (labeled(pieces), ends)
    }

    private func noSpaceMode(_ text: String, language: String?) -> Bool {
        if let resolved = try? tokenizer.normalizedLanguage(language) {
            return CohereTokenizer.noSpaceLanguages.contains(resolved)
        }
        return CohereTokenizer.isMostlyChineseOrJapanese(text)
    }

    /// NFKC + casefold matching Python `unicodedata.normalize("NFKC", s).casefold()`.
    /// Follow compatibility mapping with canonical precomposition so half-width Katakana
    /// voiced marks (e.g. `ﾊﾟ` -> `パ`) compose the same way as standard Unicode NFKC.
    public static func foldForAlignment(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping
            .precomposedStringWithCanonicalMapping
            .folding(options: .caseInsensitive, locale: nil)
    }

    private func labeled(_ words: [String]) -> CohereWordTargets {
        words.map { word in
            let folded = Self.foldForAlignment(word)
            let labels = alignmentTokenizer.encode(text: folded)
                .filter { $0 != blank }
            return (word, labels)
        }
    }

    private func splitWords(_ ids: [Int], noSpace: Bool) -> [String] {
        if noSpace {
            return ids.map { tokenizer.decode(tokens: [$0], skipSpecialTokens: false) }
        }
        return tokenizer.decode(tokens: ids, skipSpecialTokens: false)
            .split(separator: " ", omittingEmptySubsequences: false)
            .map(String.init)
    }

    // MARK: - One chunk / window

    /// Times all words of `text` on one window: returns both `timing` (processor words + CTC words)
    /// and `words` with all of the text preserved via `keepingText`.
    public func time(
        _ text: String,
        language: String?,
        window: CohereWindowActivations
    ) -> (timing: CohereWordTimingResult, words: [CohereTimedWord]) {
        let ids = tokenizer.encode(text: text)
        let noSpace = noSpaceMode(text, language: language)
        let pieces = splitWords(ids, noSpace: noSpace)
        let wordTargets = labeled(pieces)
        let timing = time(wordTargets, window: window)
        let chunkSeconds = Double(window.validFrames) * Self.hopSeconds
        let kept = Self.keepingText(timing.words, of: wordTargets, chunkSeconds: chunkSeconds) { range in
            noSpace
                ? tokenizer.decode(tokens: Array(ids[range]), skipSpecialTokens: false)
                : pieces[range].joined(separator: " ")
        }
        return (timing, kept)
    }

    /// Re-attaches untimed targets (e.g. punctuation) to the adjacent timed words so all transcript
    /// text survives; when alignment failed for non-empty labels, emits one word spanning `chunkSeconds`.
    public static func keepingText(
        _ timed: [CohereTimedWord],
        of targets: CohereWordTargets,
        chunkSeconds: Double,
        text: (Range<Int>) -> String
    ) -> [CohereTimedWord] {
        let indices = targets.indices.filter { !targets[$0].labels.isEmpty }
        guard let last = indices.last else { return timed }
        if timed.isEmpty {
            return [CohereTimedWord(text: text(targets.indices), start: 0, end: chunkSeconds)]
        }
        var start = 0
        return zip(indices, timed).map { index, word in
            let end = index == last ? targets.count : index + 1
            defer { start = end }
            return CohereTimedWord(text: text(start ..< end), start: word.start, end: word.end)
        }
    }

    /// `CohereLiveWordTiming`: times `targets` on one window's encoder activations and log-mel features.
    public func time(
        _ targets: CohereWordTargets,
        window: CohereWindowActivations
    ) -> CohereWordTimingResult {
        let validFrames = window.validFrames
        let labels = targets.flatMap(\.labels)
        guard !labels.isEmpty, validFrames > 0 else {
            return CohereWordTimingResult(words: [], ctcWords: [], error: nil)
        }
        let factor = parameters.subsamplingFactor
        let frames = min(window.encoderFrames, (validFrames + factor - 1) / factor)
        guard frames > 0 else {
            return CohereWordTimingResult(words: [], ctcWords: [], error: nil)
        }

        let classes = Array(Set(labels)).sorted() + [blank]
        let logProbs = heads.timestampLogProbs(window.timingHidden, frames: frames, classes: classes)
        let boundaryLogits = heads.boundaryLogits(
            window.boundaryHidden,
            encoderFrames: window.encoderFrames,
            features: window.features,
            melFrames: window.melFrames,
            validFrames: validFrames
        )
        let scoreCount = min(validFrames * 2, boundaryLogits.count)
        var boundaryScores = [Float](repeating: 0, count: scoreCount)
        for i in 0 ..< scoreCount {
            boundaryScores[i] = Self.logSigmoid(boundaryLogits[i])
        }

        return Self.timing(
            words: targets,
            classes: classes,
            logProbs: logProbs,
            boundaryScores: boundaryScores,
            validFrames: validFrames,
            parameters: parameters
        )
    }

    /// Pure-CPU alignment stage from precomputed CTC `logProbs` (`frames × classes`, blank last)
    /// and interleaved `boundaryScores` (`validFrames × 2`, log-sigmoid of start/end logits).
    public static func timing(
        words: CohereWordTargets,
        classes: [Int],
        logProbs: [Float],
        boundaryScores: [Float],
        validFrames: Int,
        parameters: Parameters
    ) -> CohereWordTimingResult {
        let classIndex = Dictionary(uniqueKeysWithValues: classes.enumerated().map { ($1, $0) })
        let labels = words.flatMap(\.labels).compactMap { classIndex[$0] }
        guard !labels.isEmpty, !classes.isEmpty else {
            return CohereWordTimingResult(words: [], ctcWords: [], error: nil)
        }
        let blankIndex = classes.count - 1
        let frames = logProbs.count / classes.count
        let repeats = zip(labels, labels.dropFirst()).filter { $0 == $1 }.count

        guard let split = [1, 2].first(where: { frames * $0 >= labels.count + repeats }) else {
            return CohereWordTimingResult(
                words: [],
                ctcWords: [],
                error: "\(frames) frames are too few for \(labels.count) CTC labels with \(repeats) adjacent repeats, "
                    + "even with each frame split in two."
            )
        }

        var rows = logProbs
        if split > 1 {
            rows = []
            rows.reserveCapacity(logProbs.count * split)
            for frame in 0 ..< frames {
                let slice = logProbs[(frame * classes.count) ..< ((frame + 1) * classes.count)]
                for _ in 0 ..< split {
                    rows.append(contentsOf: slice)
                }
            }
        }

        guard let path = CohereCTC.forcedAlign(
            logProbs: rows,
            classes: classes.count,
            targets: labels,
            blank: blankIndex
        ) else {
            return CohereWordTimingResult(words: [], ctcWords: [], error: "no CTC alignment")
        }

        let step = parameters.subsamplingFactor / split
        var spans = CohereCTC.mergeTokens(path, blank: blankIndex).makeIterator()
        var anchors: [(word: String, start: Int, end: Int)] = []
        for (word, wordLabels) in words where !wordLabels.isEmpty {
            var first: Range<Int>?
            var last: Range<Int>?
            for _ in wordLabels {
                last = spans.next()
                first = first ?? last
            }
            if let first, let last {
                anchors.append((word, first.lowerBound * step, last.upperBound * step))
            }
        }

        let ctcWords = anchors.map {
            CohereTimedWord(
                text: $0.word,
                start: Double($0.start) * hopSeconds,
                end: Double(min($0.end, validFrames)) * hopSeconds
            )
        }

        var startScores = stride(from: 0, to: boundaryScores.count, by: 2).map { Double(boundaryScores[$0]) }
        var endScores = stride(from: 1, to: boundaryScores.count, by: 2).map { Double(boundaryScores[$0]) }
        startScores.append(startScores.last ?? 0)
        endScores.append(endScores.last ?? 0)

        guard let placed = CohereWordBoundaries.place(
            startScores: startScores,
            endScores: endScores,
            anchors: anchors.map { (Double($0.start), Double($0.end)) },
            window: Double(parameters.windowFrames),
            penalty: parameters.penalty,
            minDuration: parameters.minDurationFrames
        ) else {
            return CohereWordTimingResult(
                words: ctcWords,
                ctcWords: ctcWords,
                error: "Infeasible word boundary placement: \(anchors.count) words in \(validFrames) spectrogram frames; "
                    + "the words keep the word timestamp head's times."
            )
        }

        let placedWords = zip(anchors, placed).map { anchor, boundary in
            CohereTimedWord(
                text: anchor.word,
                start: Double(boundary.start) * hopSeconds,
                end: Double(boundary.end) * hopSeconds
            )
        }
        return CohereWordTimingResult(words: placedWords, ctcWords: ctcWords, error: nil)
    }

    /// Numerically stable `log(sigmoid(x)) = -log(1 + exp(-x))` in float32.
    public static func logSigmoid(_ x: Float) -> Float {
        if x >= 0 {
            return -log1pf(expf(-x))
        }
        return x - log1pf(expf(x))
    }
}
