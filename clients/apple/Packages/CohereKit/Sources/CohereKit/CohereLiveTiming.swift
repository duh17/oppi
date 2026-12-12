// The seam between the live session and the word timer (Yuwp's `CohereWordTimer` API shape,
// with MLX arrays replaced by host fp32 buffers). The engine fills a window's activations;
// the timer splits and times a hypothesis on them; the live session places commits with them.

import Foundation

/// What one live window's encoder pass exposes to the word timer: the outputs of the timing
/// heads' encoder blocks (`word_timestamp_layer`, `word_boundary_layer`), and the model's input.
public struct CohereWindowActivations: Sendable {
    /// Encoder block `word_timestamp_layer` output, row-major `encoderFrames × hiddenSize`, fp32.
    public var timingHidden: [Float]
    /// Encoder block `word_boundary_layer` output, row-major `encoderFrames × hiddenSize`, fp32.
    public var boundaryHidden: [Float]
    public var encoderFrames: Int
    public var hiddenSize: Int
    /// Log-mel features fed to the encoder, row-major `melFrames × melBins`, fp32.
    public var features: [Float]
    public var melFrames: Int
    public var melBins: Int
    /// Real (unpadded) mel frames.
    public var validFrames: Int

    public init(
        timingHidden: [Float], boundaryHidden: [Float], encoderFrames: Int, hiddenSize: Int,
        features: [Float], melFrames: Int, melBins: Int, validFrames: Int
    ) {
        self.timingHidden = timingHidden
        self.boundaryHidden = boundaryHidden
        self.encoderFrames = encoderFrames
        self.hiddenSize = hiddenSize
        self.features = features
        self.melFrames = melFrames
        self.melBins = melBins
        self.validFrames = validFrames
    }
}

/// One word with its start and end in seconds from the start of its window.
public struct CohereTimedWord: Sendable, Equatable {
    public let text: String
    public let start: Double
    public let end: Double

    public init(text: String, start: Double, end: Double) {
        self.text = text
        self.start = start
        self.end = end
    }
}

/// A hypothesis's words with their CTC labels, in Yuwp's `targets` shape.
public typealias CohereWordTargets = [(word: String, labels: [Int])]

/// The 10 ms words and the word timestamp head's own (80 ms) times of the same words.
public struct CohereWordTimingResult: Sendable {
    public var words: [CohereTimedWord]
    public var ctcWords: [CohereTimedWord]
    /// Why the words kept the CTC times or could not be timed; nil when nothing went wrong.
    public var error: String?

    public init(words: [CohereTimedWord], ctcWords: [CohereTimedWord], error: String?) {
        self.words = words
        self.ctcWords = ctcWords
        self.error = error
    }
}

/// How much of a window's tail the word timestamp head calls blank over one hypothesis's
/// own CTC labels: the share of frames where blank beats every one of them, and the mean
/// blank posterior over those labels plus blank (renormalized over that set).
public struct CohereCTCBlankShare: Sendable, Equatable {
    public var fraction: Double
    public var meanPosterior: Double

    public init(fraction: Double, meanPosterior: Double) {
        self.fraction = fraction
        self.meanPosterior = meanPosterior
    }
}

/// A rule that can suppress a live step's text from outside the session (the dev bench's
/// measurement-only Silero rule), judged on the window that step decoded.
public protocol CohereLiveStepVeto: Sendable {
    /// True when the step that decoded `windowStartSample ..< windowEndSample` must not show
    /// its text or use it for agreement.
    func vetoes(windowStartSample: Int, windowEndSample: Int) -> Bool
}

/// Yuwp's `CohereWordTimer.targets` and `time(_:window:)`, which the live session calls.
public protocol CohereLiveWordTiming: Sendable {
    /// Each word of `text` with its CTC labels, and where each word ends as `count` of the text
    /// up to it. `language` is the prompt language (nil: unhinted).
    func targets(
        _ text: String, language: String?, endingAt count: (String) -> Int
    ) -> (targets: CohereWordTargets, ends: [Int])

    /// `targets` timed on one window; the words with labels come back in order.
    func time(_ targets: CohereWordTargets, window: CohereWindowActivations) -> CohereWordTimingResult

    /// Share of the encoder frames in `window`'s last `lastSeconds` whose timestamp-head
    /// argmax is the alignment blank. Nil when the timer cannot say.
    func blankFraction(window: CohereWindowActivations?, lastSeconds: Double) -> Double?

    /// The mean blank posterior over every encoder frame of the decode window, judged over
    /// `text`'s own CTC label set plus blank, the classes `time(_:window:)` aligns over,
    /// instead of over the head's full vocabulary. Nil when `text` has no labels or the
    /// timer cannot say.
    func ctcBlankShare(
        text: String,
        language: String?,
        window: CohereWindowActivations?
    ) -> CohereCTCBlankShare?
}

public extension CohereLiveWordTiming {
    func blankFraction(window: CohereWindowActivations?, lastSeconds: Double) -> Double? { nil }

    func ctcBlankShare(
        text: String,
        language: String?,
        window: CohereWindowActivations?
    ) -> CohereCTCBlankShare? { nil }
}
