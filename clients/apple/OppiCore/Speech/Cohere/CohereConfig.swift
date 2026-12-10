// Cohere Transcribe 2 — checkpoint shape, read from `config.json`.
//
// Port of `CohereAsrV2Config` / `CohereAsrV2EncoderConfig` /
// `CohereAsrV2DecoderConfig` (transformers, Apache-2.0) via Yuwp.

import Foundation

public struct CohereConfig: Sendable, Equatable {
    public struct Encoder: Sendable, Equatable {
        public var hiddenSize = 1280
        public var layers = 48
        public var heads = 8
        public var headDim = 160
        public var intermediateSize = 3840
        public var convKernelSize = 9
        public var subsamplingFactor = 8
        public var subsamplingConvChannels = 256
        public var subsamplingConvKernelSize = 3
        public var subsamplingConvStride = 2
        public var melBins = 128
        public var rmsNormEps: Float = 2.44140625e-10
        public var ropeTheta: Float = 10_000
        public var mlpBias = true
        public var convolutionBias = true
        public var attentionOutputBias = true
        public var feedForwardResidualScale: Float = 0.5

        public var subsamplingStages: Int { Int(log2(Double(subsamplingFactor))) }

        /// Output frames after the Conv2d subsampling stages for `frames` input log-mel frames.
        public func subsampledLength(_ frames: Int) -> Int {
            var length = frames
            let addPadding = ((subsamplingConvKernelSize - 1) / 2) * 2 - subsamplingConvKernelSize
            for _ in 0 ..< subsamplingStages {
                length = (length + addPadding) / subsamplingConvStride + 1
            }
            return length
        }
    }

    public struct Decoder: Sendable, Equatable {
        public var vocabSize = 16_384
        public var hiddenSize = 1024
        public var layers = 8
        public var heads = 8
        public var keyValueHeads = 4
        public var headDim = 128
        public var intermediateSize = 3072
        public var rmsNormEps: Float = 2.44140625e-10
        public var ropeTheta: Float = 10_000
        public var maxPositionEmbeddings = 4096
        public var eosTokenID = 3
        public var decoderStartTokenID = 13_764
    }

    public struct AlignmentHead: Sendable, Equatable {
        public var wordTimestampLayer = 8
        public var vocabSize = 14_965
        public var wordBoundaryLayer = 24
        public var hiddenSize = 256
        public var kernelSize = 5
        public var wordBoundaryDilations = [1, 2, 4, 8]
    }

    public var encoder = Encoder()
    public var decoder = Decoder()
    public var alignmentHead: AlignmentHead?

    public init() {}

    public static func load(from directory: URL) throws -> Self {
        let url = directory.appendingPathComponent("config.json")
        guard let data = FileManager.default.contents(atPath: url.path) else {
            throw CohereError.missingConfig(directory.path)
        }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw CohereError.unreadableConfig(url.path)
        }
        return try parse(root: root, sourcePath: directory.path)
    }

    static func parse(root: [String: Any], sourcePath: String = "") throws -> Self {
        var config = Self()
        func declaresQuantization(_ value: Any?) -> Bool { value != nil && !(value is NSNull) }
        if declaresQuantization(root["quantization"]) || declaresQuantization(root["quantization_config"]) {
            throw CohereError.quantizedConfig(sourcePath)
        }
        let encoder = root["encoder_config"] as? [String: Any] ?? [:]
        let decoder = root["decoder_config"] as? [String: Any] ?? [:]

        config.encoder.hiddenSize = int(encoder, "hidden_size", config.encoder.hiddenSize)
        config.encoder.layers = int(encoder, "num_hidden_layers", config.encoder.layers)
        config.encoder.heads = int(encoder, "num_attention_heads", config.encoder.heads)
        config.encoder.intermediateSize = int(encoder, "intermediate_size", config.encoder.intermediateSize)
        config.encoder.convKernelSize = int(encoder, "conv_kernel_size", config.encoder.convKernelSize)
        config.encoder.subsamplingFactor = int(encoder, "subsampling_factor", config.encoder.subsamplingFactor)
        config.encoder.subsamplingConvChannels = int(
            encoder, "subsampling_conv_channels", config.encoder.subsamplingConvChannels)
        config.encoder.subsamplingConvKernelSize = int(
            encoder, "subsampling_conv_kernel_size", config.encoder.subsamplingConvKernelSize)
        config.encoder.subsamplingConvStride = int(
            encoder, "subsampling_conv_stride", config.encoder.subsamplingConvStride)
        config.encoder.melBins = int(encoder, "num_mel_bins", config.encoder.melBins)
        config.encoder.rmsNormEps = float(encoder, "rms_norm_eps", config.encoder.rmsNormEps)
        config.encoder.mlpBias = bool(encoder, "mlp_bias", config.encoder.mlpBias)
        config.encoder.convolutionBias = bool(encoder, "convolution_bias", config.encoder.convolutionBias)
        config.encoder.attentionOutputBias = bool(
            encoder, "attention_output_bias", config.encoder.attentionOutputBias)
        config.encoder.feedForwardResidualScale = float(
            encoder, "feed_forward_residual_scale", config.encoder.feedForwardResidualScale)
        config.encoder.headDim = int(encoder, "head_dim", config.encoder.hiddenSize / max(1, config.encoder.heads))
        config.encoder.ropeTheta = ropeTheta(encoder, config.encoder.ropeTheta)

        config.decoder.vocabSize = int(decoder, "vocab_size", config.decoder.vocabSize)
        config.decoder.vocabSize = int(root, "vocab_size", config.decoder.vocabSize)
        config.decoder.hiddenSize = int(decoder, "hidden_size", config.decoder.hiddenSize)
        config.decoder.layers = int(decoder, "num_hidden_layers", config.decoder.layers)
        config.decoder.heads = int(decoder, "num_attention_heads", config.decoder.heads)
        config.decoder.keyValueHeads = int(decoder, "num_key_value_heads", config.decoder.keyValueHeads)
        config.decoder.headDim = int(decoder, "head_dim", config.decoder.headDim)
        config.decoder.intermediateSize = int(decoder, "intermediate_size", config.decoder.intermediateSize)
        config.decoder.rmsNormEps = float(decoder, "rms_norm_eps", config.decoder.rmsNormEps)
        config.decoder.ropeTheta = ropeTheta(decoder, config.decoder.ropeTheta)
        config.decoder.maxPositionEmbeddings = int(
            decoder, "max_position_embeddings", config.decoder.maxPositionEmbeddings)
        config.decoder.eosTokenID = int(decoder, "eos_token_id", config.decoder.eosTokenID)

        config.decoder.eosTokenID = int(root, "eos_token_id", config.decoder.eosTokenID)
        config.decoder.decoderStartTokenID = int(
            root, "decoder_start_token_id", config.decoder.decoderStartTokenID)

        if let head = root["alignment_head_config"] as? [String: Any] {
            var alignment = AlignmentHead()
            alignment.wordTimestampLayer = int(head, "word_timestamp_layer", alignment.wordTimestampLayer)
            alignment.vocabSize = int(head, "vocab_size", alignment.vocabSize)
            alignment.wordBoundaryLayer = int(head, "word_boundary_layer", alignment.wordBoundaryLayer)
            alignment.hiddenSize = int(head, "hidden_size", alignment.hiddenSize)
            alignment.kernelSize = int(head, "kernel_size", alignment.kernelSize)
            if let dilations = head["word_boundary_dilations"] as? [NSNumber] {
                alignment.wordBoundaryDilations = dilations.map(\.intValue)
            }
            let activation = head["hidden_act"] as? String ?? "gelu"
            guard activation == "gelu" else {
                throw CohereError.unsupportedAlignmentActivation(activation)
            }
            for layer in [alignment.wordTimestampLayer, alignment.wordBoundaryLayer]
            where !(0 ..< config.encoder.layers).contains(layer) {
                throw CohereError.alignmentLayerOutOfRange(layer: layer, encoderLayers: config.encoder.layers)
            }
            config.alignmentHead = alignment
        }
        return config
    }

    private static func ropeTheta(_ dict: [String: Any], _ fallback: Float) -> Float {
        guard let rope = dict["rope_parameters"] as? [String: Any] else { return fallback }
        return float(rope, "rope_theta", fallback)
    }

    private static func int(_ dict: [String: Any], _ key: String, _ fallback: Int) -> Int {
        (dict[key] as? NSNumber)?.intValue ?? fallback
    }

    private static func float(_ dict: [String: Any], _ key: String, _ fallback: Float) -> Float {
        if let number = dict[key] as? NSNumber { return number.floatValue }
        if let text = dict[key] as? String, let value = Float(text) { return value }
        return fallback
    }

    private static func bool(_ dict: [String: Any], _ key: String, _ fallback: Bool) -> Bool {
        (dict[key] as? NSNumber)?.boolValue ?? fallback
    }
}
