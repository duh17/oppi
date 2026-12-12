// Silero VAD v6 for the live session's pause decision.
//
// The bundled `Resources/silero_vad.mlmodelc` is FluidInference's Core ML
// conversion (MIT) of `snakers4/silero-vad` v6 (MIT, Silero Team). The wrapper
// is ported from Yuwp's `Sources/NativeASR/SileroVAD.swift`; see
// `THIRD_PARTY_NOTICES.md` in this package and Oppi's
// `CohereTranscribe-NOTICE.txt` for the acknowledgement trail.
//
// The model is loaded once and shared; a stream is one 128-value LSTM state pair
// over 576-sample (36 ms) frames. Each live session owns its own stream and feeds
// it the take's frames in order on its executor: each call is a few hundred
// microseconds on the CPU.

import CoreML
import Foundation

/// Scores one 36 ms frame of 16 kHz mono audio as speech, 0–1.
///
/// The live session takes a scorer to decide mid-take pauses. Tests substitute a
/// deterministic stub so their behavior does not depend on the model.
public protocol CohereLiveVoiceActivity: AnyObject, Sendable {
    /// Starts a new stream: clears the recurrent state.
    func reset()

    /// Scores one `CohereSileroVAD.frameSamples`-sample frame, in stream order.
    func probability(for frame: [Float]) throws -> Float
}

/// The loaded Core ML Silero VAD v6 model. Load it once, off the main thread, and give
/// each live session its own `makeStream()`.
public final class CohereSileroVAD: @unchecked Sendable {
    public static let sampleRate = 16_000
    /// 36 ms at 16 kHz: the model's fixed frame size.
    public static let frameSamples = 576
    static let stateLength = 128

    /// Immutable after load; the recurrent state lives in each stream.
    private let model: MLModel

    /// Loads the model an app or tool has already located, e.g. a bench argument.
    public init(modelURL: URL) throws {
        let configuration = MLModelConfiguration()
        // The model is tiny: the CPU scores a frame well under a millisecond, with no GPU
        // work while the app records in the background.
        configuration.computeUnits = .cpuOnly
        model = try MLModel(contentsOf: modelURL, configuration: configuration)
    }

    /// Loads the model from a bundle that carries `silero_vad.mlmodelc`.
    public convenience init(bundle: Bundle) throws {
        guard let url = bundle.url(forResource: "silero_vad", withExtension: "mlmodelc") else {
            throw CohereSileroVADError.modelNotFound
        }
        try self.init(modelURL: url)
    }

    /// Loads the model bundled with CohereKit.
    public convenience init() throws {
        try self.init(bundle: .module)
    }

    /// A new stream over this model, starting from a fresh state.
    public func makeStream() -> CohereSileroVADStream {
        CohereSileroVADStream(model: model)
    }
}

/// One take's Silero stream: the model's recurrent state over that take's frames.
/// Owned by one live session, which calls it only from its own executor.
public final class CohereSileroVADStream: CohereLiveVoiceActivity, @unchecked Sendable {
    private static let stateLength = CohereSileroVAD.stateLength
    private static let frameSamples = CohereSileroVAD.frameSamples
    private static let stateShape: [NSNumber] = [1, NSNumber(value: stateLength)]

    private let model: MLModel
    private var hidden: [Float]
    private var cell: [Float]

    fileprivate init(model: MLModel) {
        self.model = model
        hidden = Array(repeating: 0, count: Self.stateLength)
        cell = Array(repeating: 0, count: Self.stateLength)
    }

    public func reset() {
        hidden = Array(repeating: 0, count: Self.stateLength)
        cell = Array(repeating: 0, count: Self.stateLength)
    }

    public func probability(for frame: [Float]) throws -> Float {
        guard frame.count == Self.frameSamples else {
            throw CohereSileroVADError.invalidFrameSize(expected: Self.frameSamples, got: frame.count)
        }
        let input = try Self.multiArray(frame, shape: [1, NSNumber(value: Self.frameSamples)])
        let hiddenState = try Self.multiArray(hidden, shape: Self.stateShape)
        let cellState = try Self.multiArray(cell, shape: Self.stateShape)
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "audio_input": MLFeatureValue(multiArray: input),
            "hidden_state": MLFeatureValue(multiArray: hiddenState),
            "cell_state": MLFeatureValue(multiArray: cellState),
        ])
        let result = try model.prediction(from: provider)
        guard let probability = result.featureValue(for: "vad_output")?.multiArrayValue else {
            throw CohereSileroVADError.inferenceFailed
        }
        if let next = result.featureValue(for: "new_hidden_state")?.multiArrayValue {
            hidden = Self.floats(from: next)
        }
        if let next = result.featureValue(for: "new_cell_state")?.multiArrayValue {
            cell = Self.floats(from: next)
        }
        return probability[0].floatValue
    }

    private static func multiArray(_ values: [Float], shape: [NSNumber]) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: shape, dataType: .float32)
        let pointer = array.dataPointer.bindMemory(to: Float.self, capacity: values.count)
        for index in values.indices {
            pointer[index] = values[index]
        }
        return array
    }

    private static func floats(from array: MLMultiArray) -> [Float] {
        guard array.count == stateLength else { return Array(repeating: 0, count: stateLength) }
        return (0 ..< stateLength).map { array[$0].floatValue }
    }
}

public enum CohereSileroVADError: LocalizedError {
    case modelNotFound
    case invalidFrameSize(expected: Int, got: Int)
    case inferenceFailed

    public var errorDescription: String? {
        switch self {
        case .modelNotFound:
            "Silero VAD model not found in the CohereKit resource bundle"
        case let .invalidFrameSize(expected, got):
            "Silero VAD expected \(expected) samples, got \(got)"
        case .inferenceFailed:
            "Silero VAD produced no speech probability"
        }
    }
}
