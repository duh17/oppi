import CohereKit
import Foundation

/// On-device Cohere transcription engine contract.
///
/// `CohereEngine` conforms in production; tests inject fakes through
/// `CohereEngineFactory`.
protocol CohereTranscribing: CohereLiveEngine {
    var residentBytes: Int { get }

    /// `transcribe`, plus the mean log-probability of the tokens the model chose (scored on the
    /// unbiased logits, so `bias` cannot sway a language vote).
    func transcribeScored(
        samples: [Float],
        language: String?,
        mode: String,
        bias: CohereBias?
    ) async throws -> CohereScoredTranscript
}

extension CohereEngine: CohereTranscribing {}

/// Errors raised by the Cohere provider lifecycle and runtime memory gates.
enum CohereEngineError: LocalizedError, Sendable {
    case modelNotReady
    case insufficientMemory(availableBytes: Int, requiredBytes: Int)
    /// The batch pass did not finish within the take's limit; the engine is treated as failed.
    case transcriptionTimedOut

    var errorDescription: String? {
        switch self {
        case .modelNotReady:
            "The Cohere dictation model is not ready."
        case .insufficientMemory:
            "Not enough memory is available for on-device Cohere dictation."
        case .transcriptionTimedOut:
            "On-device Cohere dictation did not finish in time."
        }
    }
}

/// Injectable factory wiring the live `CohereEngine`, `CohereConverter`, and
/// `CohereDeviceSupport` in production and fakes in tests.
struct CohereEngineFactory: Sendable {
    var support: @Sendable () -> (metal4: Bool, physicalMemory: UInt64)
    var load: @Sendable (URL) async throws -> any CohereTranscribing
    var convert: @Sendable (URL, URL, @escaping @Sendable (Double) -> Void) throws -> Void
}

extension CohereEngineFactory {
    static let live = Self(
        support: {
            let support = CohereDeviceSupport.current()
            return (metal4: support.metal4, physicalMemory: support.physicalMemory)
        },
        load: { modelDirectory in
            guard let metallibURL = try? CohereKit.metallibURL() else {
                throw CohereError.metalLibraryNotFound
            }
            return try await CohereEngine(modelDirectory: modelDirectory, metallibURL: metallibURL)
        },
        convert: { snapshot, output, progress in
            try CohereConverter.convert(
                snapshot: snapshot,
                to: output,
                format: .nano8,
                progress: progress
            )
        }
    )
}
