// Cohere Transcribe 2 — device support, packed model format, errors, and stage timings.
//
// The checkpoint, tokenizer, and alignment-head errors follow Yuwp's
// `CohereTranscribeError`; the rest are Oppi's.

import Foundation
import Metal

/// Hardware capability snapshot used to decide whether the on-device Cohere engine can run.
public struct CohereDeviceSupport: Sendable, Equatable {
    public let metal4: Bool
    public let physicalMemory: UInt64

    public init(metal4: Bool, physicalMemory: UInt64) {
        self.metal4 = metal4
        self.physicalMemory = physicalMemory
    }

    @available(iOS 26, macOS 26, *)
    public static func current() -> Self {
        let supportsMetal4: Bool
        #if targetEnvironment(simulator)
        supportsMetal4 = false
        #else
        if let device = MTLCreateSystemDefaultDevice() {
            supportsMetal4 = device.supportsFamily(.metal4)
        } else {
            supportsMetal4 = false
        }
        #endif
        return Self(
            metal4: supportsMetal4,
            physicalMemory: ProcessInfo.processInfo.physicalMemory
        )
    }
}

/// Packed weight format written by `CohereConverter` and loaded by `CohereEngine`.
public enum CohereModelFormat: String, Sendable, Codable {
    /// Encoder block linears and decoder matrices per-row symmetric int8 (f32 row scale).
    case nano8
}

/// Errors thrown by `CohereConverter` and `CohereEngine`.
public enum CohereError: LocalizedError, Equatable, Sendable {
    case metal4Unsupported
    case metalDeviceUnavailable
    case metalLibraryNotFound
    case metalPipelineCreationFailed(String)
    case metalCommandFailed(String)
    case bufferAllocationFailed(Int)
    case missingFile(String)
    case invalidManifest(String)
    case invalidSafetensors(String)
    case missingConfig(String)
    case unreadableConfig(String)
    case quantizedConfig(String)
    case missingWeight(String)
    case unsupportedWeightType(key: String, type: String)
    case unusedWeights([String])
    case unusableTokenizer(String)
    case unsupportedEncoderShape
    case unsupportedDecoderShape
    case unsupportedLanguage(String)
    case unsupportedMode(String)
    case alignmentLayerOutOfRange(layer: Int, encoderLayers: Int)
    case unsupportedAlignmentActivation(String)

    public var errorDescription: String? {
        switch self {
        case .metal4Unsupported:
            return "Cohere on-device engine requires a Metal 4 GPU"
        case .metalDeviceUnavailable:
            return "No system Metal device is available"
        case .metalLibraryNotFound:
            return "Cohere.metallib could not be located"
        case .metalPipelineCreationFailed(let detail):
            return "Failed to build Metal pipeline: \(detail)"
        case .metalCommandFailed(let detail):
            return "Metal command buffer failed: \(detail)"
        case .bufferAllocationFailed(let bytes):
            return "Failed to allocate Metal buffer of \(bytes) bytes"
        case .missingFile(let path):
            return "Missing required file: \(path)"
        case .invalidManifest(let detail):
            return "Invalid packed model manifest: \(detail)"
        case .invalidSafetensors(let detail):
            return "Invalid safetensors file: \(detail)"
        case .missingConfig(let path):
            return "No config.json in \(path)"
        case .unreadableConfig(let path):
            return "config.json in \(path) is not a valid JSON object"
        case .quantizedConfig(let path):
            return "Cohere checkpoint \(path) declares quantization; converter expects unquantized bf16/f16/f32 weights"
        case .missingWeight(let key):
            return "Cohere checkpoint is missing tensor \(key)"
        case .unsupportedWeightType(let key, let type):
            return "Cohere tensor \(key) has unsupported dtype \(type)"
        case .unusedWeights(let keys):
            return "Cohere checkpoint has unexpected tensors: \(keys.sorted().joined(separator: ", "))"
        case .unusableTokenizer(let detail):
            return "Cohere tokenizer error: \(detail)"
        case .unsupportedEncoderShape:
            return "Cohere encoder_config has a shape unsupported by the Metal encoder kernels"
        case .unsupportedDecoderShape:
            return "Cohere decoder_config has a shape unsupported by the Metal decoder kernels"
        case .unsupportedLanguage(let language):
            return "Unsupported Cohere language: \(language)"
        case .unsupportedMode(let mode):
            return "Unsupported Cohere transcript mode: \(mode)"
        case .alignmentLayerOutOfRange(let layer, let encoderLayers):
            return "Cohere alignment_head_config reads encoder block \(layer); encoder has \(encoderLayers)"
        case .unsupportedAlignmentActivation(let activation):
            return "Cohere alignment_head_config.hidden_act is \(activation); expected gelu"
        }
    }
}

/// Per-stage wall times from a single `transcribe` call (for diagnostics and benchmarking).
public struct CohereStageTimings: Sendable, Equatable {
    public var frontEndSeconds: Double
    public var encoderSeconds: Double
    public var crossKVSeconds: Double
    public var decoderSeconds: Double
    public var totalSeconds: Double
    public var generatedTokens: Int
    public var chunks: Int

    public init(
        frontEndSeconds: Double = 0,
        encoderSeconds: Double = 0,
        crossKVSeconds: Double = 0,
        decoderSeconds: Double = 0,
        totalSeconds: Double = 0,
        generatedTokens: Int = 0,
        chunks: Int = 0
    ) {
        self.frontEndSeconds = frontEndSeconds
        self.encoderSeconds = encoderSeconds
        self.crossKVSeconds = crossKVSeconds
        self.decoderSeconds = decoderSeconds
        self.totalSeconds = totalSeconds
        self.generatedTokens = generatedTokens
        self.chunks = chunks
    }
}
