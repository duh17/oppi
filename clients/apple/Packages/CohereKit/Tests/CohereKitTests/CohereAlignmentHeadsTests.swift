import Foundation
import Testing
@testable import CohereKit

@Suite("Cohere alignment heads")
struct CohereAlignmentHeadsTests {
    @Test func gpuAlignmentHeadsMatchScalarReference() throws {
        let metal = try CohereTestMetal.context()
        // Tiny deterministic head: encHidden=4, melBins=3, hidden=2, kernel=3, subframes=2, vocab=5, 1 block dilation=2.
        let cfg = CohereConfig.AlignmentHead(
            wordTimestampLayer: 0,
            vocabSize: 5,
            wordBoundaryLayer: 0,
            hiddenSize: 2,
            kernelSize: 3,
            wordBoundaryDilations: [2]
        )
        let tsW: [Float] = (0 ..< 20).map { Float($0 - 10) * 0.1 }
        let tsB: [Float] = [0.1, -0.2, 0.3, -0.4, 0.5]
        let encW: [Float] = [0.2, -0.1, 0.3, 0.4, -0.5, 0.2, 0.1, -0.3]
        let encB: [Float] = [0.05, -0.05]
        let sub: [Float] = [0.1, 0.2, -0.1, 0.3]
        // PyTorch [out=2, in=3, K=3]
        let melRaw: [Float] = (0 ..< 18).map { Float($0 - 8) * 0.05 }
        let melTap = CohereAlignmentHeads.transposeConv1dToTapMajor(melRaw, outChannels: 2, inChannels: 3, kernelSize: 3)
        let melB: [Float] = [0.02, -0.03]

        let normW: [Float] = [1.1, 0.9]
        let normB: [Float] = [0.01, -0.02]
        let convRaw: [Float] = (0 ..< 12).map { Float($0 - 5) * 0.08 }
        let convTap = CohereAlignmentHeads.transposeConv1dToTapMajor(convRaw, outChannels: 2, inChannels: 2, kernelSize: 3)
        let convB: [Float] = [0.04, -0.01]
        let pwW: [Float] = [0.3, -0.2, 0.1, 0.4]
        let pwB: [Float] = [-0.02, 0.03]

        let outW: [Float] = [0.5, -0.4, -0.3, 0.6]
        let outB: [Float] = [0.1, -0.1]

        let heads = try CohereAlignmentHeads(
            config: cfg,
            encoderHiddenSize: 4,
            melBins: 3,
            subframes: 2,
            timestampWeight: tsW,
            timestampBias: tsB,
            encProjWeight: encW,
            encProjBias: encB,
            subframeEmbeddings: sub,
            melProjWeight: melTap,
            melProjBias: melB,
            blocks: [
                CohereAlignmentHeads.BlockWeights(
                    normWeight: normW,
                    normBias: normB,
                    convWeight: convTap,
                    convBias: convB,
                    dilation: 2,
                    padding: 2,
                    pointwiseWeight: pwW,
                    pointwiseBias: pwB
                ),
            ],
            classifierWeight: outW,
            classifierBias: outB,
            device: metal.device,
            library: metal.library,
            commandQueue: metal.commandQueue
        )

        let encFrames = 3
        let melFrames = 6
        let validFrames = 5
        let hidden: [Float] = (0 ..< 12).map { Float($0 - 5) * 0.25 }
        let features: [Float] = (0 ..< 18).map { Float($0 - 9) * 0.15 }

        // Timestamp logits against a scalar dot product.
        let tsGot = try heads.timestampLogits(hidden, frames: encFrames)
        #expect(tsGot.count == encFrames * 5)
        for t in 0 ..< encFrames {
            for v in 0 ..< 5 {
                var acc = tsB[v]
                for c in 0 ..< 4 { acc += hidden[t * 4 + c] * tsW[v * 4 + c] }
                #expect(abs(tsGot[t * 5 + v] - acc) < 1e-5)
            }
        }

        // Boundary logits against a scalar reference, zero past validFrames.
        let bndGot = try heads.boundaryLogits(hidden, encoderFrames: encFrames, features: features, melFrames: melFrames, validFrames: validFrames)
        #expect(bndGot.count == melFrames * 2)
        #expect(bndGot[10] == 0 && bndGot[11] == 0)

        var x = [[Float]](repeating: [Float](repeating: 0, count: 2), count: melFrames)
        for f in 0 ..< melFrames {
            let e = f / 2
            let s = f % 2
            for o in 0 ..< 2 {
                var ep = encB[o]
                for c in 0 ..< 4 { ep += hidden[e * 4 + c] * encW[o * 4 + c] }
                var mp = melB[o]
                for k in 0 ..< 3 {
                    let ti = f + k - 1
                    if ti >= 0, ti < melFrames {
                        for c in 0 ..< 3 { mp += features[ti * 3 + c] * melRaw[(o * 3 + c) * 3 + k] }
                    }
                }
                x[f][o] = ep + sub[s * 2 + o] + mp
            }
        }
        var sum: Float = 0
        for f in 0 ..< validFrames { for o in 0 ..< 2 { sum += x[f][o] } }
        let mean = sum / Float(validFrames * 2)
        var varSum: Float = 0
        for f in 0 ..< validFrames { for o in 0 ..< 2 { let d = x[f][o] - mean; varSum += d * d } }
        let invStd = 1.0 / sqrtf(varSum / Float(validFrames * 2) + 1e-5)
        var norm = [[Float]](repeating: [0, 0], count: melFrames)
        for f in 0 ..< validFrames {
            for o in 0 ..< 2 { norm[f][o] = (x[f][o] - mean) * invStd * normW[o] + normB[o] }
        }
        var cOut = [[Float]](repeating: [0, 0], count: melFrames)
        for f in 0 ..< melFrames {
            for o in 0 ..< 2 {
                var acc = convB[o]
                for k in 0 ..< 3 {
                    let ti = f + k * 2 - 2
                    if ti >= 0, ti < melFrames {
                        for c in 0 ..< 2 { acc += norm[ti][c] * convRaw[(o * 2 + c) * 3 + k] }
                    }
                }
                cOut[f][o] = acc * 0.5 * (1.0 + erff(acc / Float(2).squareRoot()))
            }
        }
        for f in 0 ..< melFrames {
            for o in 0 ..< 2 {
                var pw = pwB[o]
                for c in 0 ..< 2 { pw += cOut[f][c] * pwW[o * 2 + c] }
                x[f][o] += pw
            }
        }
        for f in 0 ..< validFrames {
            for o in 0 ..< 2 {
                var ref = outB[o]
                for c in 0 ..< 2 { ref += x[f][c] * outW[o * 2 + c] }
                #expect(abs(bndGot[f * 2 + o] - ref) < 1e-5)
            }
        }

        // Past one 128-frame block, timestampLogProbs is still the log-softmax of the logits.
        let multiFrames = 140
        let multiHidden: [Float] = (0 ..< (multiFrames * 4)).map { Float(($0 % 17) - 8) * 0.2 }
        let classes = [0, 2, 4]
        let logProbs = try heads.timestampLogProbs(multiHidden, frames: multiFrames, classes: classes)
        let logits = try heads.timestampLogits(multiHidden, frames: multiFrames)
        #expect(logProbs.count == multiFrames * classes.count)
        for t in 0 ..< multiFrames {
            let row = logits[(t * 5) ..< ((t + 1) * 5)].map(Double.init)
            let peak = row.max() ?? 0
            let lse = peak + log(row.reduce(0) { $0 + exp($1 - peak) })
            for (i, c) in classes.enumerated() {
                #expect(abs(Double(logProbs[t * classes.count + i]) - (row[c] - lse)) < 1e-5)
            }
        }
    }

    /// Several output tiles in both dimensions, wide dilations and channel counts that are no
    /// multiple of any tile, against a float64 reference of the whole boundary head.
    @Test func gpuBoundaryHeadMatchesReferenceAcrossTiles() throws {
        let metal = try CohereTestMetal.context()
        let encHidden = 40, h = 72, melBins = 12, k = 5, subframes = 8, vocab = 130
        let dilations = [1, 4]
        let cfg = CohereConfig.AlignmentHead(
            wordTimestampLayer: 0,
            vocabSize: vocab,
            wordBoundaryLayer: 0,
            hiddenSize: h,
            kernelSize: k,
            wordBoundaryDilations: dilations
        )
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        func values(_ count: Int, scale: Float) -> [Float] {
            (0 ..< count).map { _ in
                seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return (Float(seed >> 40) / Float(1 << 24) - 0.5) * 2 * scale
            }
        }
        let encW = values(h * encHidden, scale: 0.2), encB = values(h, scale: 0.1)
        let sub = values(subframes * h, scale: 0.1)
        let melW = values(k * h * melBins, scale: 0.2), melB = values(h, scale: 0.1)
        let blocks = dilations.map { dilation in
            CohereAlignmentHeads.BlockWeights(
                normWeight: values(h, scale: 1), normBias: values(h, scale: 0.1),
                convWeight: values(k * h * h, scale: 0.05), convBias: values(h, scale: 0.1),
                dilation: dilation, padding: dilation * (k / 2),
                pointwiseWeight: values(h * h, scale: 0.1), pointwiseBias: values(h, scale: 0.1)
            )
        }
        let outW = values(2 * h, scale: 0.2), outB = values(2, scale: 0.1)
        let heads = try CohereAlignmentHeads(
            config: cfg, encoderHiddenSize: encHidden, melBins: melBins, subframes: subframes,
            timestampWeight: values(vocab * encHidden, scale: 0.2), timestampBias: values(vocab, scale: 0.1),
            encProjWeight: encW, encProjBias: encB, subframeEmbeddings: sub,
            melProjWeight: melW, melProjBias: melB, blocks: blocks,
            classifierWeight: outW, classifierBias: outB,
            device: metal.device, library: metal.library, commandQueue: metal.commandQueue
        )

        let encFrames = 9, melFrames = 75, valid = 70
        let hidden = values(encFrames * encHidden, scale: 1)
        let features = values(melFrames * melBins, scale: 1)
        let got = try heads.boundaryLogits(
            hidden, encoderFrames: encFrames, features: features, melFrames: melFrames, validFrames: valid
        )

        func conv(_ input: [Double], cin: Int, weight: [Float], bias: [Float], dilation: Int, padding: Int) -> [Double] {
            var out = [Double](repeating: 0, count: melFrames * h)
            for f in 0 ..< melFrames {
                for o in 0 ..< h {
                    var acc = Double(bias[o])
                    for tap in 0 ..< k {
                        let src = f + tap * dilation - padding
                        guard src >= 0, src < melFrames else { continue }
                        for c in 0 ..< cin {
                            acc += input[src * cin + c] * Double(weight[(tap * h + o) * cin + c])
                        }
                    }
                    out[f * h + o] = acc
                }
            }
            return out
        }
        var x = conv(features.map(Double.init), cin: melBins, weight: melW, bias: melB, dilation: 1, padding: k / 2)
        for f in 0 ..< min(encFrames * subframes, melFrames) {
            for o in 0 ..< h {
                var projected = Double(encB[o])
                for c in 0 ..< encHidden {
                    projected += Double(hidden[(f / subframes) * encHidden + c]) * Double(encW[o * encHidden + c])
                }
                x[f * h + o] += projected + Double(sub[(f % subframes) * h + o])
            }
        }
        for block in blocks {
            let count = Double(valid * h)
            let mean = x[0 ..< (valid * h)].reduce(0, +) / count
            let variance = x[0 ..< (valid * h)].reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / count
            var normalized = [Double](repeating: 0, count: melFrames * h)
            for i in 0 ..< (valid * h) {
                normalized[i] = (x[i] - mean) / (variance + 1e-5).squareRoot() * Double(block.normWeight[i % h])
                    + Double(block.normBias[i % h])
            }
            let activated = conv(
                normalized, cin: h, weight: block.convWeight, bias: block.convBias,
                dilation: block.dilation, padding: block.padding
            ).map { $0 * 0.5 * (1 + erf($0 / 2.0.squareRoot())) }
            for f in 0 ..< melFrames {
                for o in 0 ..< h {
                    var acc = Double(block.pointwiseBias[o])
                    for c in 0 ..< h { acc += activated[f * h + c] * Double(block.pointwiseWeight[o * h + c]) }
                    x[f * h + o] += acc
                }
            }
        }
        #expect(got.count == melFrames * 2)
        var worst = 0.0
        for f in 0 ..< melFrames {
            for o in 0 ..< 2 {
                var ref = 0.0
                if f < valid {
                    ref = Double(outB[o])
                    for c in 0 ..< h { ref += x[f * h + c] * Double(outW[o * h + c]) }
                }
                worst = max(worst, abs(Double(got[f * 2 + o]) - ref))
            }
        }
        #expect(worst < 1e-3)
    }

    @Test func wordTimerRejectsAlignmentVocabLargerThanHeads() throws {
        let metal = try CohereTestMetal.context()
        let cfg = CohereConfig.AlignmentHead(
            wordTimestampLayer: 0,
            vocabSize: 4,
            wordBoundaryLayer: 0,
            hiddenSize: 2,
            kernelSize: 3,
            wordBoundaryDilations: [1]
        )
        let heads = try CohereAlignmentHeads(
            config: cfg,
            encoderHiddenSize: 2,
            melBins: 2,
            subframes: 2,
            timestampWeight: [Float](repeating: 0, count: 4 * 2),
            timestampBias: [Float](repeating: 0, count: 4),
            encProjWeight: [Float](repeating: 0, count: 2 * 2),
            encProjBias: [Float](repeating: 0, count: 2),
            subframeEmbeddings: [Float](repeating: 0, count: 2 * 2),
            melProjWeight: [Float](repeating: 0, count: 3 * 2 * 2),
            melProjBias: [Float](repeating: 0, count: 2),
            blocks: [],
            classifierWeight: [Float](repeating: 0, count: 2 * 2),
            classifierBias: [Float](repeating: 0, count: 2),
            device: metal.device,
            library: metal.library,
            commandQueue: metal.commandQueue
        )
        // Vocab has max id 5 (vocabSize = 6 > heads.config.vocabSize = 4) even though blank "▁" is at id 3.
        let tokRoot: [String: Any] = [
            "model": [
                "type": "BPE",
                "vocab": ["a": 0, "b": 1, "c": 2, "▁": 3, "d": 4, "e": 5],
                "merges": [] as [[String]],
            ],
        ]
        let tokData = try JSONSerialization.data(withJSONObject: tokRoot)
        let tok = try CohereTokenizer(tokenizerJSON: tokData, processorConfigJSON: nil)
        #expect(throws: CohereError.self) {
            _ = try CohereWordTimer(
                heads: heads,
                tokenizer: tok,
                alignmentTokenizer: tok,
                parameters: CohereWordTimer.Parameters()
            )
        }
    }
}
