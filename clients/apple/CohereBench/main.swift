// Dev-only macOS CLI benchmark and converter for Oppi's Cohere Transcribe engine.
// Not shipped and not part of any app scheme.
//
// Usage:
//   CohereBench convert <snapshot> <out>
//   CohereBench eval <model> <manifest.jsonl> <out.jsonl> [--mode verbatim|clean] [--metallib <path>] [--limit <N>]
//   CohereBench word-times <model> <manifest.jsonl> [--out <out.jsonl>] [--mode verbatim|clean] [--metallib <path>]
//   CohereBench --word-times <manifest.jsonl> --model <model> [--out <out.jsonl>] [--mode verbatim|clean] [--metallib <path>]
//   CohereBench encode-tokens <model-or-snapshot> <input.jsonl>
//   CohereBench eval-heads <model> <timing_hidden.bin> <boundary_hidden.bin> <features.bin> <enc_frames> <mel_frames> <valid_frames> <out_ts.bin> <out_bnd.bin>
//   CohereBench live <model> <manifest.jsonl> [--mode verbatim|clean] [--out-dir <dir>] [--limit <N>] [--metallib <path>] [--speech-rms <threshold>] [--preferred <codes>]
//   CohereBench --live <manifest.jsonl> [--model <model>] [--mode verbatim|clean] [--out-dir <dir>] [--limit <N>] [--metallib <path>] [--speech-rms <threshold>] [--preferred <codes>]
//     --preferred: comma-separated device languages (`ja,zh`) a mixed take's final pass may try.
//   CohereBench dump-mel <audio> <out.bin>
//   CohereBench test-q8-kernel [--metallib <path>]

import AVFoundation
import CohereKit
import Darwin
import Foundation
import Metal
import os

struct ManifestRow: Decodable {
    let id: String
    let audio: String
    let language: String?
    let mode: String?
}

struct EvalOutputRow: Encodable {
    let id: String
    let hyp: String
    let proc_s: Double
    let front_end_s: Double
    let encoder_s: Double
    let cross_kv_s: Double
    let decoder_s: Double
    let tokens: Int
    /// Greedy token ids per 35 s chunk.
    let token_ids: [[Int]]
    let audio_s: Double
}

struct LiveTimedWordRow: Encodable {
    let text: String
    let start: Double
    let end: Double
}

struct LiveStepOutputRow: Encodable {
    let type: String
    let id: String
    let step: Int
    let chunk_samples: Int
    let audio_end_sample: Int
    let window_start_sample: Int
    let window_end_sample: Int
    let boundary_sample: Int
    let decoded: Bool
    let hypothesis: String?
    let committed_text: String
    let active_text: String
    let is_stop_step: Bool
    let step_ms: Double
    let tokens: Int
    let coalesced_steps: Int
    let window_words: [LiveTimedWordRow]?
}

struct LiveSummaryOutputRow: Encodable {
    let type: String
    let id: String
    let language: String?
    let mode: String
    let audio_samples: Int
    let duration_s: Double
    let steps_count: Int
    let decode_count: Int
    let steps_coalesced: Int
    let first_committed_step: Int?
    let first_committed_audio_sample: Int?
    let first_committed_audio_sec: Double?
    let live_committed_text: String
    let live_active_text: String
    let live_text: String
    /// Live text after stop decodes the audio no step has seen, without the batch pass
    /// (Yuwp's `finalize_text`).
    let finalize_text: String
    /// Committed words on the session clock (Yuwp's `committed_words`).
    let committed_words: [LiveTimedWordRow]
    /// One batch pass over the whole clip with the manifest language.
    let final_batch_text: String
    /// What the app's final pass delivers: per language stretch when live text changed
    /// script (`CohereStretchPlanner`, `CohereSegmentedFinalPass`), otherwise `final_batch_text`.
    let final_text: String
    let final_segment_languages: [String]?
    let final_segments_scored: Int?
    let step_p50_ms: Double?
    let step_p99_ms: Double?
    let batch_proc_s: Double
    /// Wall time of the final pass that made `final_text`.
    let final_proc_s: Double
}

func currentMemoryFootprint() -> (current: UInt64, peak: UInt64) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return (0, 0) }
    return (info.phys_footprint, UInt64(max(0, info.ledger_phys_footprint_peak)))
}

func loadAudio16kMono(url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    let sourceFormat = file.processingFormat
    let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: Double(CohereAudioFrontEnd.sampleRate),
        channels: 1,
        interleaved: false
    )
    guard let targetFormat else {
        throw NSError(domain: "CohereBench", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid target audio format"])
    }

    let sourceFrames = AVAudioFrameCount(file.length)
    guard let srcBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: sourceFrames) else {
        throw NSError(domain: "CohereBench", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate source buffer"])
    }
    try file.read(into: srcBuffer)

    if sourceFormat.sampleRate == targetFormat.sampleRate && sourceFormat.channelCount == 1,
       let ch = srcBuffer.floatChannelData?[0] {
        return Array(UnsafeBufferPointer(start: ch, count: Int(srcBuffer.frameLength)))
    }

    // Mix down to mono first if multichannel, then resample if needed.
    let monoSourceFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: sourceFormat.sampleRate,
        channels: 1,
        interleaved: false
    )
    guard let monoSourceFormat,
          let monoBuffer = AVAudioPCMBuffer(pcmFormat: monoSourceFormat, frameCapacity: srcBuffer.frameLength)
    else {
        throw NSError(domain: "CohereBench", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate mono buffer"])
    }
    monoBuffer.frameLength = srcBuffer.frameLength
    if let dst = monoBuffer.floatChannelData?[0], let srcChannels = srcBuffer.floatChannelData {
        let chCount = Int(sourceFormat.channelCount)
        let n = Int(srcBuffer.frameLength)
        let inv = 1.0 / Float(max(1, chCount))
        for i in 0 ..< n {
            var sum: Float = 0
            for c in 0 ..< chCount { sum += srcChannels[c][i] }
            dst[i] = sum * inv
        }
    }

    if sourceFormat.sampleRate == targetFormat.sampleRate,
       let ch = monoBuffer.floatChannelData?[0] {
        return Array(UnsafeBufferPointer(start: ch, count: Int(monoBuffer.frameLength)))
    }

    guard let converter = AVAudioConverter(from: monoSourceFormat, to: targetFormat) else {
        throw NSError(domain: "CohereBench", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to create AVAudioConverter"])
    }
    let ratio = targetFormat.sampleRate / monoSourceFormat.sampleRate
    let outCap = AVAudioFrameCount(ceil(Double(monoBuffer.frameLength) * ratio)) + 64
    guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else {
        throw NSError(domain: "CohereBench", code: 5, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate output buffer"])
    }

    var provided = false
    var convError: NSError?
    converter.convert(to: outBuffer, error: &convError) { _, outStatus in
        if provided {
            outStatus.pointee = .endOfStream
            return nil
        }
        provided = true
        outStatus.pointee = .haveData
        return monoBuffer
    }
    if let convError { throw convError }
    guard let ch = outBuffer.floatChannelData?[0] else { return [] }
    return Array(UnsafeBufferPointer(start: ch, count: Int(outBuffer.frameLength)))
}

func directoryDiskBytes(at url: URL) -> UInt64 {
    let fm = FileManager.default
    guard let enumerator = fm.enumerator(
        at: url,
        includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
        options: [.skipsHiddenFiles]
    ) else {
        return 0
    }
    var total: UInt64 = 0
    for case let fileURL as URL in enumerator {
        if let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
           vals.isRegularFile == true,
           let size = vals.fileSize {
            total += UInt64(max(0, size))
        }
    }
    return total
}

func runConvert(snapshotPath: String, outputPath: String) throws {
    let start = CFAbsoluteTimeGetCurrent()
    let snapshotURL = URL(fileURLWithPath: snapshotPath)
    let outputURL = URL(fileURLWithPath: outputPath)
    let lastBucket = OSAllocatedUnfairLock(initialState: -1)
    try CohereConverter.convert(snapshot: snapshotURL, to: outputURL, format: .nano8) { fraction in
        let pct = Int((fraction * 100).rounded())
        let bucket = pct / 10
        let shouldPrint = lastBucket.withLock { prev -> Bool in
            if bucket != prev {
                prev = bucket
                return true
            }
            return false
        }
        if shouldPrint {
            fputs("[CohereBench] convert \(pct)%\n", stderr)
        }
    }
    let elapsed = CFAbsoluteTimeGetCurrent() - start
    let mem = currentMemoryFootprint()
    let weightsBytes = (try? FileManager.default.attributesOfItem(
        atPath: outputURL.appendingPathComponent("weights.bin").path
    )[.size] as? NSNumber)?.uint64Value ?? 0
    let totalBytes = directoryDiskBytes(at: outputURL)
    fputs(
        String(
            format: "[CohereBench] convert done in %.2fs (weights=%.1f MiB, dir=%.1f MiB, phys_footprint=%.1f MiB, peak=%.1f MiB)\n",
            elapsed,
            Double(weightsBytes) / (1024 * 1024),
            Double(totalBytes) / (1024 * 1024),
            Double(mem.current) / (1024 * 1024),
            Double(mem.peak) / (1024 * 1024)
        ),
        stderr
    )
}

func resolveBenchMetallibURL(explicitPath: String?) throws -> URL {
    if let explicitPath {
        return URL(fileURLWithPath: explicitPath)
    }
    let execURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let sibling = execURL.deletingLastPathComponent().appendingPathComponent("Cohere.metallib")
    if FileManager.default.fileExists(atPath: sibling.path) {
        return sibling
    }
    let cwdURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("Cohere.metallib")
    if FileManager.default.fileExists(atPath: cwdURL.path) {
        return cwdURL
    }
    throw CohereError.metalLibraryNotFound
}

func runEval(
    modelPath: String,
    manifestPath: String,
    outPath: String,
    defaultMode: String,
    metallibPath: String?,
    limit: Int?
) async throws {
    let support = CohereDeviceSupport.current()
    let metalDevice = MTLCreateSystemDefaultDevice()
    fputs(
        "[CohereBench] device metal4=\(support.metal4) physicalMemory=\(support.physicalMemory / (1024 * 1024)) MiB\n",
        stderr
    )

    let loadStart = CFAbsoluteTimeGetCurrent()
    let resolvedMetallibURL = try resolveBenchMetallibURL(explicitPath: metallibPath)
    let engine = try await CohereEngine(
        modelDirectory: URL(fileURLWithPath: modelPath),
        metallibURL: resolvedMetallibURL
    )
    let loadSec = CFAbsoluteTimeGetCurrent() - loadStart
    let resident = await engine.residentBytes
    let afterLoadMem = currentMemoryFootprint()
    var peakGPUAlloc = metalDevice?.currentAllocatedSize ?? 0
    fputs(
        String(
            format: "[CohereBench] loaded in %.3fs, residentBytes=%.1f MiB, gpu_alloc=%.1f MiB, phys_footprint=%.1f MiB, peak=%.1f MiB\n",
            loadSec,
            Double(resident) / (1024 * 1024),
            Double(peakGPUAlloc) / (1024 * 1024),
            Double(afterLoadMem.current) / (1024 * 1024),
            Double(afterLoadMem.peak) / (1024 * 1024)
        ),
        stderr
    )

    // Tiny warmup so shader/cache state is settled before timing clips.
    let warmupNoise = [Float](repeating: 0, count: CohereAudioFrontEnd.sampleRate)
    _ = try await engine.transcribe(samples: warmupNoise, language: "en", mode: defaultMode)
    peakGPUAlloc = max(peakGPUAlloc, metalDevice?.currentAllocatedSize ?? 0)

    let manifestText = try String(contentsOfFile: manifestPath, encoding: .utf8)
    var lines = manifestText.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    if let limit, limit > 0, lines.count > limit {
        lines = Array(lines.prefix(limit))
    }

    let decoder = JSONDecoder()
    let encoder = JSONEncoder()
    var outLines: [String] = []
    outLines.reserveCapacity(lines.count)

    var totalAudio = 0.0
    var totalProc = 0.0
    var totalFE = 0.0
    var totalEnc = 0.0
    var totalCross = 0.0
    var totalDec = 0.0

    for (index, line) in lines.enumerated() {
        let row = try decoder.decode(ManifestRow.self, from: Data(line.utf8))
        let samples = try autoreleasepool {
            try loadAudio16kMono(url: URL(fileURLWithPath: row.audio))
        }
        let audioSec = Double(samples.count) / Double(CohereAudioFrontEnd.sampleRate)
        let mode = row.mode ?? defaultMode

        let hyp = try await engine.transcribe(samples: samples, language: row.language, mode: mode)
        let timings = await engine.lastTimings
        let tokenIDs = await engine.lastTokenIDs
        peakGPUAlloc = max(peakGPUAlloc, metalDevice?.currentAllocatedSize ?? 0)

        totalAudio += audioSec
        totalProc += timings.totalSeconds
        totalFE += timings.frontEndSeconds
        totalEnc += timings.encoderSeconds
        totalCross += timings.crossKVSeconds
        totalDec += timings.decoderSeconds

        let outRow = EvalOutputRow(
            id: row.id,
            hyp: hyp,
            proc_s: timings.totalSeconds,
            front_end_s: timings.frontEndSeconds,
            encoder_s: timings.encoderSeconds,
            cross_kv_s: timings.crossKVSeconds,
            decoder_s: timings.decoderSeconds,
            tokens: timings.generatedTokens,
            token_ids: tokenIDs,
            audio_s: audioSec
        )
        let jsonLine = String(decoding: try encoder.encode(outRow), as: UTF8.self)
        outLines.append(jsonLine)

        fputs(
            String(
                format: "[CohereBench] %d/%d %@ (lang=%@ audio=%.2fs proc=%.3fs fe=%.3fs enc=%.3fs cross=%.3fs dec=%.3fs tok=%d)\n",
                index + 1, lines.count, row.id, row.language ?? "auto",
                audioSec, timings.totalSeconds, timings.frontEndSeconds,
                timings.encoderSeconds, timings.crossKVSeconds, timings.decoderSeconds,
                timings.generatedTokens
            ),
            stderr
        )
    }

    let outURL = URL(fileURLWithPath: outPath)
    try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try (outLines.joined(separator: "\n") + "\n").write(to: outURL, atomically: true, encoding: .utf8)

    let endMem = currentMemoryFootprint()
    let endGPUAlloc = metalDevice?.currentAllocatedSize ?? 0
    peakGPUAlloc = max(peakGPUAlloc, endGPUAlloc)
    let rtf = totalProc > 0 ? totalAudio / totalProc : 0
    fputs(
        String(
            format: "[CohereBench] SUMMARY clips=%d audio=%.2fs proc=%.3fs (fe=%.3fs enc=%.3fs cross=%.3fs dec=%.3fs) RTF=%.1fx resident=%.1f MiB gpu_alloc=%.1f MiB peak_gpu_alloc=%.1f MiB phys_footprint=%.1f MiB peak_footprint=%.1f MiB\n",
            lines.count, totalAudio, totalProc, totalFE, totalEnc, totalCross, totalDec, rtf,
            Double(resident) / (1024 * 1024),
            Double(endGPUAlloc) / (1024 * 1024),
            Double(peakGPUAlloc) / (1024 * 1024),
            Double(endMem.current) / (1024 * 1024),
            Double(endMem.peak) / (1024 * 1024)
        ),
        stderr
    )
}

struct TimedWordRow: Encodable {
    let text: String
    let start: Double
    let end: Double

    init(_ word: CohereTimedWord) {
        self.text = word.text
        self.start = word.start
        self.end = word.end
    }
}

struct WordTimesOutputRow: Encodable {
    let id: String
    let hyp: String
    let words: [TimedWordRow]
    let timing_words: [TimedWordRow]
    let ctc_words: [TimedWordRow]
    let error: String?
    let timing_ms: Double
    let proc_s: Double
    let audio_s: Double
}

struct TokenEncodeInputRow: Decodable {
    let text: String
    let folded: String?
}

struct TokenEncodeOutputRow: Encodable {
    let text: String
    let main_ids: [Int]
    let align_ids: [Int]
}

func runWordTimes(
    modelPath: String,
    manifestPath: String,
    outPath: String?,
    defaultMode: String,
    metallibPath: String?
) async throws {
    let loadStart = CFAbsoluteTimeGetCurrent()
    let metallibURL = try resolveBenchMetallibURL(explicitPath: metallibPath)
    let engine = try await CohereEngine(
        modelDirectory: URL(fileURLWithPath: modelPath),
        metallibURL: metallibURL
    )
    guard let timer = engine.wordTimer else {
        throw CohereError.missingWeight("timing-heads or alignment_tokenizer missing in \(modelPath)")
    }
    let loadSec = CFAbsoluteTimeGetCurrent() - loadStart
    let resident = await engine.residentBytes
    fputs(
        String(
            format: "[CohereBench] word-times loaded in %.3fs, residentBytes=%.1f MiB (heads=%.1f MiB)\n",
            loadSec,
            Double(resident) / (1024 * 1024),
            Double(timer.residentBytes) / (1024 * 1024)
        ),
        stderr
    )

    // Warmup GPU & CPU BLAS paths.
    let warmupNoise = [Float](repeating: 0, count: CohereAudioFrontEnd.sampleRate)
    _ = try await engine.decodeWindow(samples: warmupNoise, language: "en", mode: defaultMode, captureActivations: true)

    let manifestText = try String(contentsOfFile: manifestPath, encoding: .utf8)
    let lines = manifestText.split(whereSeparator: \.isNewline)
        .map(String.init)
        .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }

    let decoder = JSONDecoder()
    let encoder = JSONEncoder()
    var outLines: [String] = []
    outLines.reserveCapacity(lines.count)

    for (index, line) in lines.enumerated() {
        let row = try decoder.decode(ManifestRow.self, from: Data(line.utf8))
        let samples = try autoreleasepool {
            try loadAudio16kMono(url: URL(fileURLWithPath: row.audio))
        }
        let audioSec = Double(samples.count) / Double(CohereAudioFrontEnd.sampleRate)
        let mode = row.mode ?? defaultMode

        let startAll = CFAbsoluteTimeGetCurrent()
        let ranges = CohereAudioFrontEnd.chunkRanges(samples)
        var texts: [String] = []
        var keptWords: [CohereTimedWord] = []
        var timingWords: [CohereTimedWord] = []
        var ctcWords: [CohereTimedWord] = []
        var firstError: String?
        var timingSec = 0.0
        var offsetSeconds = 0.0

        for range in ranges {
            let chunk = Array(samples[range])
            let decoded = try await engine.decodeWindow(
                samples: chunk,
                language: row.language,
                mode: mode,
                captureActivations: true
            )
            texts.append(decoded.text)
            if let window = decoded.activations {
                let t0 = CFAbsoluteTimeGetCurrent()
                let timed = timer.time(decoded.text, language: row.language, window: window)
                timingSec += CFAbsoluteTimeGetCurrent() - t0
                let shiftedTiming = timed.timing.offset(by: offsetSeconds)
                timingWords.append(contentsOf: shiftedTiming.words)
                ctcWords.append(contentsOf: shiftedTiming.ctcWords)
                if firstError == nil, let err = shiftedTiming.error { firstError = err }
                keptWords.append(contentsOf: timed.words.map { $0.offset(by: offsetSeconds) })
                offsetSeconds += Double(window.validFrames) * CohereWordTimer.hopSeconds
            }
        }

        let procSec = CFAbsoluteTimeGetCurrent() - startAll
        let hyp = CohereTokenizer.joinChunks(texts, language: row.language)
        let outRow = WordTimesOutputRow(
            id: row.id,
            hyp: hyp,
            words: keptWords.map(TimedWordRow.init),
            timing_words: timingWords.map(TimedWordRow.init),
            ctc_words: ctcWords.map(TimedWordRow.init),
            error: firstError,
            timing_ms: timingSec * 1000.0,
            proc_s: procSec,
            audio_s: audioSec
        )
        let jsonLine = String(decoding: try encoder.encode(outRow), as: UTF8.self)
        if outPath != nil {
            outLines.append(jsonLine)
        } else {
            print(jsonLine)
        }

        fputs(
            String(
                format: "[CohereBench] word-times %d/%d %@ (lang=%@ audio=%.2fs words=%d timing=%.1fms proc=%.3fs)\n",
                index + 1, lines.count, row.id, row.language ?? "auto",
                audioSec, keptWords.count, timingSec * 1000.0, procSec
            ),
            stderr
        )
    }

    if let outPath {
        let outURL = URL(fileURLWithPath: outPath)
        try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (outLines.joined(separator: "\n") + "\n").write(to: outURL, atomically: true, encoding: .utf8)
    }
}

func runEncodeTokens(modelPath: String, inputPath: String) throws {
    let dir = URL(fileURLWithPath: modelPath)
    let mainTok = try CohereTokenizer(directory: dir)
    let alignTok = try CohereTokenizer(directory: dir.appendingPathComponent(CohereWordTimer.alignmentTokenizerDirectory))
    let raw = try String(contentsOfFile: inputPath, encoding: .utf8)
    let lines = raw.split(whereSeparator: \.isNewline).map(String.init)
    let decoder = JSONDecoder()
    let encoder = JSONEncoder()
    for line in lines where !line.isEmpty {
        let text: String
        let folded: String
        if let row = try? decoder.decode(TokenEncodeInputRow.self, from: Data(line.utf8)) {
            text = row.text
            folded = row.folded ?? CohereWordTimer.foldForAlignment(row.text)
        } else {
            text = line
            folded = CohereWordTimer.foldForAlignment(line)
        }
        let out = TokenEncodeOutputRow(
            text: text,
            main_ids: mainTok.encode(text: text),
            align_ids: alignTok.encode(text: folded)
        )
        print(String(decoding: try encoder.encode(out), as: UTF8.self))
    }
}

func loadFloat32Bin(_ path: String) throws -> [Float] {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    guard data.count % 4 == 0 else {
        throw NSError(domain: "CohereBench", code: 10, userInfo: [NSLocalizedDescriptionKey: "Invalid fp32 byte length in \(path)"])
    }
    var values = [Float](repeating: 0, count: data.count / 4)
    _ = values.withUnsafeMutableBytes { dst in data.copyBytes(to: dst) }
    return values
}

func runEvalHeads(
    modelPath: String,
    timingHiddenPath: String,
    boundaryHiddenPath: String,
    featuresPath: String,
    encoderFrames: Int,
    melFrames: Int,
    validFrames: Int,
    outTimestampPath: String,
    outBoundaryPath: String
) throws {
    let dir = URL(fileURLWithPath: modelPath)
    let config = try CohereConfig.load(from: dir)
    let heads = try CohereAlignmentHeads(directory: dir, config: config)
    let timingHidden = try loadFloat32Bin(timingHiddenPath)
    let boundaryHidden = try loadFloat32Bin(boundaryHiddenPath)
    let features = try loadFloat32Bin(featuresPath)

    let tsFrames = min(encoderFrames, (validFrames + config.encoder.subsamplingFactor - 1) / config.encoder.subsamplingFactor)
    let t0 = CFAbsoluteTimeGetCurrent()
    let tsLogits = heads.timestampLogits(timingHidden, frames: tsFrames)
    let t1 = CFAbsoluteTimeGetCurrent()
    let bndLogits = heads.boundaryLogits(
        boundaryHidden,
        encoderFrames: encoderFrames,
        features: features,
        melFrames: melFrames,
        validFrames: validFrames
    )
    let t2 = CFAbsoluteTimeGetCurrent()

    try tsLogits.withUnsafeBytes { Data($0) }.write(to: URL(fileURLWithPath: outTimestampPath))
    try bndLogits.withUnsafeBytes { Data($0) }.write(to: URL(fileURLWithPath: outBoundaryPath))
    fputs(
        String(
            format: "[CohereBench] eval-heads tsFrames=%d melFrames=%d validFrames=%d ts=%.2fms bnd=%.2fms\n",
            tsFrames, melFrames, validFrames, (t1 - t0) * 1000, (t2 - t1) * 1000
        ),
        stderr
    )
}

func runDumpMel(audioPath: String, outPath: String) throws {
    let samples = try loadAudio16kMono(url: URL(fileURLWithPath: audioPath))
    let fe = CohereAudioFrontEnd()
    let (features, frames, validFrames) = fe.features(samples)
    let (rawMel, _, _) = fe.logMel(samples)
    var payload = Data()
    let header: [Int32] = [Int32(frames), Int32(validFrames), Int32(CohereAudioFrontEnd.melBins)]
    payload.append(header.withUnsafeBytes { Data($0) })
    payload.append(rawMel.withUnsafeBytes { Data($0) })
    payload.append(features.withUnsafeBytes { Data($0) })
    try payload.write(to: URL(fileURLWithPath: outPath))
    fputs("[CohereBench] dump-mel frames=\(frames) validFrames=\(validFrames) -> \(outPath)\n", stderr)
}

func runLive(
    modelPath: String,
    manifestPath: String,
    outDirPath: String?,
    defaultMode: String,
    metallibPath: String?,
    limit: Int?,
    speechRMSThreshold: Float,
    preferredLanguages: [String]
) async throws {
    let support = CohereDeviceSupport.current()
    fputs(
        "[CohereBench] live metal4=\(support.metal4) physicalMemory=\(support.physicalMemory / (1024 * 1024)) MiB mode=\(defaultMode) speech_rms=\(speechRMSThreshold)\n",
        stderr
    )

    let modelURL = URL(fileURLWithPath: modelPath)
    let loadStart = CFAbsoluteTimeGetCurrent()
    let metallibURL = try resolveBenchMetallibURL(explicitPath: metallibPath)
    let engine = try await CohereEngine(
        modelDirectory: modelURL,
        metallibURL: metallibURL
    )
    let loadSec = CFAbsoluteTimeGetCurrent() - loadStart
    let resident = await engine.residentBytes
    let afterLoadMem = currentMemoryFootprint()
    fputs(
        String(
            format: "[CohereBench] loaded in %.3fs, residentBytes=%.1f MiB, phys_footprint=%.1f MiB, peak=%.1f MiB\n",
            loadSec,
            Double(resident) / (1024 * 1024),
            Double(afterLoadMem.current) / (1024 * 1024),
            Double(afterLoadMem.peak) / (1024 * 1024)
        ),
        stderr
    )

    guard engine.wordTimer != nil else {
        fputs("[CohereBench] \(modelPath) has no word timer (timing heads + alignment tokenizer): convert it again\n", stderr)
        exit(1)
    }

    // Warmup one short window so Metal caches are warm before timing step latencies.
    let warmupNoise = [Float](repeating: 0, count: CohereAudioFrontEnd.sampleRate)
    _ = try await engine.decodeWindow(
        samples: warmupNoise,
        language: "en",
        mode: defaultMode,
        maxNewTokens: 4,
        stopOnRepetition: true,
        captureActivations: true
    )

    let manifestText = try String(contentsOfFile: manifestPath, encoding: .utf8)
    var lines = manifestText.split(whereSeparator: \.isNewline)
        .map(String.init)
        .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    if let limit, limit > 0, lines.count > limit {
        lines = Array(lines.prefix(limit))
    }

    let decoder = JSONDecoder()
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]

    let outDirURL = outDirPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
    if let outDirURL {
        try FileManager.default.createDirectory(at: outDirURL, withIntermediateDirectories: true)
    }

    let config = CohereLiveConfig(speechRMSThreshold: speechRMSThreshold)
    let stepSamples = Int((config.stepSec * Double(CohereAudioFrontEnd.sampleRate)).rounded())
    var allDecodeLatenciesMs: [Double] = []
    var summaryLines: [String] = []
    var totalAudioSec = 0.0

    for (clipIndex, line) in lines.enumerated() {
        let row = try decoder.decode(ManifestRow.self, from: Data(line.utf8))
        let samples = try autoreleasepool {
            try loadAudio16kMono(url: URL(fileURLWithPath: row.audio))
        }
        let durationSec = Double(samples.count) / Double(CohereAudioFrontEnd.sampleRate)
        totalAudioSec += durationSec
        let mode = row.mode ?? defaultMode

        let session = engine.makeLiveSession(
            config: config,
            language: row.language,
            mode: mode
        )

        var clipStepLines: [String] = []
        var firstCommittedStep: Int?
        var firstCommittedSample: Int?
        var lastSessionStepIndex = 0
        var liveTimedWords: [CohereTimedWord] = []
        var stepCounter = 0
        var offset = 0

        while offset < samples.count {
            let chunkEnd = min(offset + stepSamples, samples.count)
            let chunk = Array(samples[offset ..< chunkEnd])
            let chunkLen = chunkEnd - offset
            let stepResult = try await session.processChunk(chunk)
            let didRunStep = stepResult.stepIndex != lastSessionStepIndex
            if didRunStep {
                lastSessionStepIndex = stepResult.stepIndex
                liveTimedWords += stepResult.timedWords
            }
            let stepMs = didRunStep ? stepResult.stepWallSeconds * 1_000.0 : 0.0
            let stepDecoded = didRunStep && stepResult.didDecode
            let currentStep = stepCounter
            stepCounter += 1

            if firstCommittedStep == nil, !stepResult.committedText.isEmpty {
                firstCommittedStep = currentStep
                firstCommittedSample = stepResult.audioEndSample
            }

            let stepRow = LiveStepOutputRow(
                type: "step",
                id: row.id,
                step: currentStep,
                chunk_samples: chunkLen,
                audio_end_sample: chunkEnd,
                window_start_sample: stepResult.windowStartSample,
                window_end_sample: stepResult.windowEndSample,
                boundary_sample: stepResult.boundarySample,
                decoded: stepDecoded,
                hypothesis: stepDecoded ? stepResult.hypothesis : nil,
                committed_text: stepResult.committedText,
                active_text: stepResult.activeText,
                is_stop_step: false,
                step_ms: stepMs,
                tokens: stepDecoded ? stepResult.decodedTokenCount : 0,
                coalesced_steps: didRunStep ? stepResult.coalescedSteps : 0,
                window_words: stepResult.timedWords.isEmpty
                    ? nil
                    : stepResult.timedWords.map { LiveTimedWordRow(text: $0.text, start: $0.start, end: $0.end) }
            )
            let stepJSON = String(decoding: try encoder.encode(stepRow), as: UTF8.self)
            clipStepLines.append(stepJSON)
            if outDirURL == nil {
                print(stepJSON)
            }
            offset = chunkEnd
        }

        // Pre-stop text first, then Yuwp's live finalize (no batch pass), then the batch pass.
        let preStopCommitted = await session.committedSegmentText()
        let preStopActive = await session.activeSegmentText()
        let preStopText = await session.finalText()
        let stopResult = try await session.finishOnStop()
        let batchStart = CFAbsoluteTimeGetCurrent()
        let batchText = try await engine.transcribe(samples: samples, language: row.language, mode: mode)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let batchProcSec = CFAbsoluteTimeGetCurrent() - batchStart
        allDecodeLatenciesMs.append(contentsOf: stopResult.metrics.decodeStepLatenciesMs)

        // The app's final pass: split by language when live text changed script.
        let segmentedStart = CFAbsoluteTimeGetCurrent()
        var segmented: CohereSegmentedTranscript?
        let sessionLanguage = CohereTokenizer.promptLanguage(row.language)
        if let stretches = CohereStretchPlanner.plan(
            words: liveTimedWords,
            samples: samples,
            sessionLanguage: sessionLanguage,
            candidates: CohereStretchPlanner.candidates(session: sessionLanguage, preferred: preferredLanguages)
        ) {
            segmented = try await CohereSegmentedFinalPass.transcribe(
                samples: samples,
                stretches: stretches,
                transcribe: { try await engine.transcribe(samples: $0, language: $1, mode: mode) },
                transcribeScored: { try await engine.transcribeScored(samples: $0, language: $1, mode: mode) }
            )
        }
        let segmentedProcSec = CFAbsoluteTimeGetCurrent() - segmentedStart

        let summaryRow = LiveSummaryOutputRow(
            type: "summary",
            id: row.id,
            language: row.language,
            mode: mode,
            audio_samples: samples.count,
            duration_s: durationSec,
            steps_count: stepCounter,
            decode_count: stopResult.metrics.decodeCount,
            steps_coalesced: stopResult.metrics.stepsCoalesced,
            first_committed_step: firstCommittedStep,
            first_committed_audio_sample: firstCommittedSample,
            first_committed_audio_sec: stopResult.metrics.firstCommittedAudioSeconds,
            live_committed_text: preStopCommitted,
            live_active_text: preStopActive,
            live_text: preStopText,
            finalize_text: stopResult.text,
            committed_words: await session.committedWords.map {
                LiveTimedWordRow(text: $0.text, start: $0.start, end: $0.end)
            },
            final_batch_text: batchText,
            final_text: segmented?.text ?? batchText,
            final_segment_languages: segmented?.languages,
            final_segments_scored: segmented?.scoredCount,
            step_p50_ms: stopResult.metrics.stepP50Ms,
            step_p99_ms: stopResult.metrics.stepP99Ms,
            batch_proc_s: batchProcSec,
            final_proc_s: segmented == nil ? batchProcSec : segmentedProcSec
        )
        let summaryJSON = String(decoding: try encoder.encode(summaryRow), as: UTF8.self)
        summaryLines.append(summaryJSON)
        print(summaryJSON)

        if let outDirURL {
            let clipOutURL = outDirURL.appendingPathComponent("\(row.id).jsonl")
            try (clipStepLines.joined(separator: "\n") + "\n")
                .write(to: clipOutURL, atomically: true, encoding: .utf8)
        }

        let firstSecText = stopResult.metrics.firstCommittedAudioSeconds.map { String(format: "%.2fs", $0) } ?? "none"
        let p50Text = stopResult.metrics.stepP50Ms.map { String(format: "%.1fms", $0) } ?? "n/a"
        let p99Text = stopResult.metrics.stepP99Ms.map { String(format: "%.1fms", $0) } ?? "n/a"
        fputs(
            String(
                format: "[CohereBench] live %d/%d %@ (audio=%.2fs decodes=%d first_commit=%@ p50=%@ p99=%@ batch=%.3fs)\n",
                clipIndex + 1, lines.count, row.id, durationSec,
                stopResult.metrics.decodeCount, firstSecText, p50Text, p99Text, batchProcSec
            ),
            stderr
        )
    }

    if let outDirURL {
        let summaryURL = outDirURL.appendingPathComponent("summary.jsonl")
        try (summaryLines.joined(separator: "\n") + "\n")
            .write(to: summaryURL, atomically: true, encoding: .utf8)
    }

    let overallP50 = CohereLiveMetrics.percentile(allDecodeLatenciesMs, 0.50) ?? 0
    let overallP99 = CohereLiveMetrics.percentile(allDecodeLatenciesMs, 0.99) ?? 0
    let endMem = currentMemoryFootprint()
    fputs(
        String(
            format: "[CohereBench] LIVE SUMMARY clips=%d audio=%.2fs decode_steps=%d step_p50=%.1fms step_p99=%.1fms resident=%.1f MiB phys_footprint=%.1f MiB peak_footprint=%.1f MiB\n",
            lines.count, totalAudioSec, allDecodeLatenciesMs.count, overallP50, overallP99,
            Double(resident) / (1024 * 1024),
            Double(endMem.current) / (1024 * 1024),
            Double(endMem.peak) / (1024 * 1024)
        ),
        stderr
    )
}

// MARK: - Int8 encoder GEMM kernel test

func runTestQ8Kernel(metallibPath: String?) throws {
    guard CohereDeviceSupport.current().metal4 else {
        throw CohereError.metal4Unsupported
    }
    guard let device = MTLCreateSystemDefaultDevice(),
          let queue = device.makeCommandQueue()
    else {
        throw CohereError.metalDeviceUnavailable
    }
    let resolvedMetallib = try resolveBenchMetallibURL(explicitPath: metallibPath)
    let library = try device.makeLibrary(URL: resolvedMetallib)

    struct CaseSpec {
        let name: String
        let mTile: Int
        let m: Int
        let k: Int
        let n: Int
        let bias: Bool
        let res: Bool
    }

    let cases: [CaseSpec] = [
        CaseSpec(name: "m8_gate_up_nb_nr", mTile: 8, m: 13, k: 768, n: 1536, bias: false, res: false),
        CaseSpec(name: "m8_down_bias_res", mTile: 8, m: 13, k: 2304, n: 768, bias: true, res: true),
        CaseSpec(name: "m16_qkv_nb_nr", mTile: 16, m: 37, k: 768, n: 2304, bias: false, res: false),
        CaseSpec(name: "m16_out_bias_nr", mTile: 16, m: 37, k: 768, n: 768, bias: true, res: false),
        CaseSpec(name: "m16_out_nb_res", mTile: 16, m: 37, k: 768, n: 768, bias: false, res: true),
        CaseSpec(name: "m16_down_bias_res", mTile: 16, m: 37, k: 2304, n: 768, bias: true, res: true),
    ]

    // Tolerances against exact Float32 dequantized reference:
    // Output is bfloat16 (7-bit mantissa, 1 ULP ≈ 0.0078 * |val|); allow 1.5% relative + 1e-2 abs floor,
    // and cosine similarity >= 0.99995 across all M*N elements.
    let maxAllowedRelErr: Float = 0.015
    let absFloor: Float = 1e-2
    let minAllowedCosine: Double = 0.99995

    var allPassed = true

    for spec in cases {
        let cv = MTLFunctionConstantValues()
        var kv = Int32(spec.k)
        var nv = Int32(spec.n)
        var bv = spec.bias
        var rv = spec.res
        cv.setConstantValue(&kv, type: .int, index: 0)
        cv.setConstantValue(&nv, type: .int, index: 1)
        cv.setConstantValue(&bv, type: .bool, index: 2)
        cv.setConstantValue(&rv, type: .bool, index: 3)
        let fnName = spec.mTile == 8 ? "cohere_enc_gemm_q8_m8" : "cohere_enc_gemm_q8_m16"
        let fn = try library.makeFunction(name: fnName, constantValues: cv)
        let pso = try device.makeComputePipelineState(function: fn)

        // Deterministic synthetic activations and weights spanning realistic encoder ranges (including a zero row).
        var xBF16 = [UInt16](repeating: 0, count: spec.m * spec.k)
        for i in 0 ..< xBF16.count {
            let v = sin(Float(i) * 0.0173 + 0.3) * 0.8 + cos(Float(i % 97) * 0.11) * 0.2
            xBF16[i] = CohereBFloat16.fromFloat(v)
        }
        var wBF16 = [UInt16](repeating: 0, count: spec.n * spec.k)
        for r in 0 ..< spec.n {
            if r == 5 { continue } // zero row edge case
            let rowAmp: Float = 0.02 + 0.12 * Float((r * 7) % 13) / 12.0
            for c in 0 ..< spec.k {
                let v = sin(Float(r * 31 + c * 17) * 0.023) * rowAmp
                wBF16[r * spec.k + c] = CohereBFloat16.fromFloat(v)
            }
        }
        let q = CohereInt8RowQuantizer.quantize(bf16Weights: wBF16, rows: spec.n, cols: spec.k)

        var biasBF16 = [UInt16](repeating: 0, count: spec.n)
        for r in 0 ..< spec.n {
            biasBF16[r] = CohereBFloat16.fromFloat(cos(Float(r) * 0.07) * 0.25)
        }
        var resBF16 = [UInt16](repeating: 0, count: spec.m * spec.n)
        for i in 0 ..< resBF16.count {
            resBF16[i] = CohereBFloat16.fromFloat(sin(Float(i) * 0.011) * 0.5)
        }

        func makeBuf<T>(_ arr: [T]) -> MTLBuffer {
            let len = max(arr.count * MemoryLayout<T>.stride, 256)
            let buf = device.makeBuffer(length: len, options: .storageModeShared)!
            arr.withUnsafeBytes { raw in
                if let base = raw.baseAddress { memcpy(buf.contents(), base, raw.count) }
            }
            return buf
        }

        let xBuf = makeBuf(xBF16)
        let wBuf = makeBuf(q.wq)
        let sBuf = makeBuf(q.scales)
        let bBuf = makeBuf(biasBF16)
        let rBuf = makeBuf(resBF16)
        let yBuf = device.makeBuffer(length: max(spec.m * spec.n * 2, 256), options: .storageModeShared)!

        var m32 = Int32(spec.m)
        guard let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder()
        else {
            throw CohereError.metalCommandFailed("failed to create q8 kernel test command buffer")
        }
        enc.setComputePipelineState(pso)
        enc.setBuffer(xBuf, offset: 0, index: 0)
        enc.setBuffer(wBuf, offset: 0, index: 1)
        enc.setBuffer(sBuf, offset: 0, index: 2)
        enc.setBuffer(bBuf, offset: 0, index: 3)
        enc.setBuffer(rBuf, offset: 0, index: 4)
        enc.setBuffer(yBuf, offset: 0, index: 5)
        enc.setBytes(&m32, length: 4, index: 6)
        enc.dispatchThreadgroups(
            MTLSize(width: (spec.n + 31) / 32, height: (spec.m + spec.mTile - 1) / spec.mTile, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1)
        )
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        if let err = cmd.error {
            throw CohereError.metalCommandFailed("q8 kernel test \(spec.name): \(err.localizedDescription)")
        }

        // Exact Float32 CPU reference using dequantized weights `float(wq) * rowScale`.
        let xF32 = xBF16.map(CohereBFloat16.toFloat)
        let biasF32 = biasBF16.map(CohereBFloat16.toFloat)
        let resF32 = resBF16.map(CohereBFloat16.toFloat)
        let yPtr = yBuf.contents().assumingMemoryBound(to: UInt16.self)

        var maxAbsErr: Float = 0
        var maxRelErr: Float = 0
        var dot: Double = 0
        var normRef: Double = 0
        var normGot: Double = 0

        for m in 0 ..< spec.m {
            let xOff = m * spec.k
            for n in 0 ..< spec.n {
                let wOff = n * spec.k
                let scale = q.scales[n]
                var acc: Float = 0
                for k in 0 ..< spec.k {
                    acc += xF32[xOff + k] * (Float(q.wq[wOff + k]) * scale)
                }
                if spec.bias { acc += biasF32[n] }
                if spec.res { acc += resF32[m * spec.n + n] }
                let got = CohereBFloat16.toFloat(yPtr[m * spec.n + n])
                let err = abs(got - acc)
                maxAbsErr = max(maxAbsErr, err)
                let denom = max(abs(acc), absFloor)
                maxRelErr = max(maxRelErr, err / denom)
                dot += Double(acc) * Double(got)
                normRef += Double(acc) * Double(acc)
                normGot += Double(got) * Double(got)
            }
        }
        let cosine = dot / (sqrt(normRef) * sqrt(normGot))
        let pass = maxRelErr <= maxAllowedRelErr && cosine >= minAllowedCosine
        if !pass { allPassed = false }
        print(String(
            format: "[test-q8-kernel] %-20@ (M=%2d K=%4d N=%4d bias=%@ res=%@): maxAbs=%.6f maxRel=%.6f cos=%.7f -> %@",
            spec.name, spec.m, spec.k, spec.n,
            spec.bias ? "T" : "F", spec.res ? "T" : "F",
            maxAbsErr, maxRelErr, cosine,
            pass ? "PASS" : "FAIL"
        ))
    }

    guard allPassed else {
        fputs("[test-q8-kernel] FAILED\n", stderr)
        exit(1)
    }
    print("[test-q8-kernel] ALL \(cases.count) CASES PASSED")
}

// MARK: - CLI entry point

let args = Array(CommandLine.arguments.dropFirst())
if args.isEmpty {
    fputs("Usage:\n  CohereBench convert <snapshot> <out>\n  CohereBench eval <model> <manifest.jsonl> <out.jsonl> [--mode verbatim|clean] [--metallib <path>] [--limit <N>]\n  CohereBench live <model> <manifest.jsonl> [--mode verbatim|clean] [--out-dir <dir>] [--limit <N>] [--metallib <path>] [--speech-rms <threshold>] [--preferred <codes>]\n  CohereBench --live <manifest.jsonl> [--model <model>] [--mode verbatim|clean] [--out-dir <dir>] [--limit <N>] [--metallib <path>] [--speech-rms <threshold>] [--preferred <codes>]\n  CohereBench word-times <model> <manifest.jsonl> [--out <out.jsonl>] [--mode verbatim|clean] [--metallib <path>]\n  CohereBench encode-tokens <model-or-snapshot> <input.jsonl>\n  CohereBench eval-heads <model> <timing_hidden.bin> <boundary_hidden.bin> <features.bin> <enc_frames> <mel_frames> <valid_frames> <out_ts.bin> <out_bnd.bin>\n  CohereBench dump-mel <audio> <out.bin>\n  CohereBench test-q8-kernel [--metallib <path>]\n", stderr)
    exit(2)
}

do {
    switch args[0] {
    case "convert":
        guard args.count == 3 else {
            fputs("Usage: CohereBench convert <snapshot> <out>\n", stderr)
            exit(2)
        }
        try runConvert(snapshotPath: args[1], outputPath: args[2])
    case "eval":
        guard args.count >= 4 else {
            fputs("Usage: CohereBench eval <model> <manifest.jsonl> <out.jsonl> [--mode verbatim|clean] [--metallib <path>] [--limit <N>]\n", stderr)
            exit(2)
        }
        var mode = "verbatim"
        var metallibPath: String?
        var limit: Int?
        var argIndex = 4
        while argIndex + 1 < args.count {
            switch args[argIndex] {
            case "--mode":
                mode = args[argIndex + 1]
            case "--metallib":
                metallibPath = args[argIndex + 1]
            case "--limit":
                guard let n = Int(args[argIndex + 1]) else {
                    fputs("Invalid --limit value\n", stderr)
                    exit(2)
                }
                limit = n
            default:
                fputs("Unknown option: \(args[argIndex])\n", stderr)
                exit(2)
            }
            argIndex += 2
        }
        try await runEval(
            modelPath: args[1],
            manifestPath: args[2],
            outPath: args[3],
            defaultMode: mode,
            metallibPath: metallibPath,
            limit: limit
        )
    case "word-times", "--word-times":
        var modelPath: String?
        var manifestPath: String?
        var outPath: String?
        var mode = "verbatim"
        var metallibPath: String?
        var argIndex = 1
        if args[0] == "--word-times" {
            guard args.count >= 2 else {
                fputs("Usage: CohereBench --word-times <manifest.jsonl> --model <model> [--out <out.jsonl>] [--mode verbatim|clean] [--metallib <path>]\n", stderr)
                exit(2)
            }
            manifestPath = args[1]
            argIndex = 2
        } else {
            guard args.count >= 3 else {
                fputs("Usage: CohereBench word-times <model> <manifest.jsonl> [--out <out.jsonl>] [--mode verbatim|clean] [--metallib <path>]\n", stderr)
                exit(2)
            }
            modelPath = args[1]
            manifestPath = args[2]
            argIndex = 3
        }
        while argIndex + 1 < args.count {
            switch args[argIndex] {
            case "--model":
                modelPath = args[argIndex + 1]
            case "--out":
                outPath = args[argIndex + 1]
            case "--mode":
                mode = args[argIndex + 1]
            case "--metallib":
                metallibPath = args[argIndex + 1]
            default:
                fputs("Unknown option: \(args[argIndex])\n", stderr)
                exit(2)
            }
            argIndex += 2
        }
        guard let resolvedModel = modelPath, let resolvedManifest = manifestPath else {
            fputs("Missing --model or manifest path\n", stderr)
            exit(2)
        }
        try await runWordTimes(
            modelPath: resolvedModel,
            manifestPath: resolvedManifest,
            outPath: outPath,
            defaultMode: mode,
            metallibPath: metallibPath
        )
    case "encode-tokens":
        guard args.count == 3 else {
            fputs("Usage: CohereBench encode-tokens <model-or-snapshot> <input.jsonl>\n", stderr)
            exit(2)
        }
        try runEncodeTokens(modelPath: args[1], inputPath: args[2])
    case "eval-heads":
        guard args.count == 10,
              let encFrames = Int(args[5]),
              let melFrames = Int(args[6]),
              let validFrames = Int(args[7])
        else {
            fputs("Usage: CohereBench eval-heads <model> <timing_hidden.bin> <boundary_hidden.bin> <features.bin> <enc_frames> <mel_frames> <valid_frames> <out_ts.bin> <out_bnd.bin>\n", stderr)
            exit(2)
        }
        try runEvalHeads(
            modelPath: args[1],
            timingHiddenPath: args[2],
            boundaryHiddenPath: args[3],
            featuresPath: args[4],
            encoderFrames: encFrames,
            melFrames: melFrames,
            validFrames: validFrames,
            outTimestampPath: args[8],
            outBoundaryPath: args[9]
        )
    case "live", "--live":
        var modelPath = NSString(string: "~/.cache/oppi-cohere/nano8-packed-v2").expandingTildeInPath
        let manifestPath: String
        var argIndex: Int
        if args[0] == "--live" {
            guard args.count >= 2 else {
                fputs("Usage: CohereBench --live <manifest.jsonl> [--model <model>] [--mode verbatim|clean] [--out-dir <dir>] [--limit <N>] [--metallib <path>] [--speech-rms <threshold>] [--preferred <codes>]\n", stderr)
                exit(2)
            }
            manifestPath = args[1]
            argIndex = 2
        } else {
            guard args.count >= 3 else {
                fputs("Usage: CohereBench live <model> <manifest.jsonl> [--mode verbatim|clean] [--out-dir <dir>] [--limit <N>] [--metallib <path>] [--speech-rms <threshold>] [--preferred <codes>]\n", stderr)
                exit(2)
            }
            modelPath = args[1]
            manifestPath = args[2]
            argIndex = 3
        }
        var mode = "verbatim"
        var outDirPath: String?
        var metallibPath: String?
        var limit: Int?
        var speechRMS = CohereLiveConfig.defaultSpeechRMSThreshold
        var preferred: [String] = []
        while argIndex < args.count {
            switch args[argIndex] {
            case "--preferred":
                guard argIndex + 1 < args.count else { exit(2) }
                preferred = args[argIndex + 1].split(separator: ",").map(String.init)
                argIndex += 2
            case "--model":
                guard argIndex + 1 < args.count else { exit(2) }
                modelPath = args[argIndex + 1]
                argIndex += 2
            case "--mode":
                guard argIndex + 1 < args.count else { exit(2) }
                mode = args[argIndex + 1]
                argIndex += 2
            case "--speech-rms":
                guard argIndex + 1 < args.count, let threshold = Float(args[argIndex + 1]) else { exit(2) }
                speechRMS = threshold
                argIndex += 2
            case "--out-dir":
                guard argIndex + 1 < args.count else { exit(2) }
                outDirPath = args[argIndex + 1]
                argIndex += 2
            case "--metallib":
                guard argIndex + 1 < args.count else { exit(2) }
                metallibPath = args[argIndex + 1]
                argIndex += 2
            case "--limit":
                guard argIndex + 1 < args.count, let n = Int(args[argIndex + 1]) else { exit(2) }
                limit = n
                argIndex += 2
            default:
                fputs("Unknown option: \(args[argIndex])\n", stderr)
                exit(2)
            }
        }
        try await runLive(
            modelPath: modelPath,
            manifestPath: manifestPath,
            outDirPath: outDirPath,
            defaultMode: mode,
            metallibPath: metallibPath,
            limit: limit,
            speechRMSThreshold: speechRMS,
            preferredLanguages: preferred
        )
    case "dump-mel":
        guard args.count == 3 else {
            fputs("Usage: CohereBench dump-mel <audio> <out.bin>\n", stderr)
            exit(2)
        }
        try runDumpMel(audioPath: args[1], outPath: args[2])
    case "test-q8-kernel":
        var metallibPath: String?
        var argIndex = 1
        while argIndex + 1 < args.count {
            switch args[argIndex] {
            case "--metallib":
                metallibPath = args[argIndex + 1]
            default:
                fputs("Unknown option: \(args[argIndex])\n", stderr)
                exit(2)
            }
            argIndex += 2
        }
        try runTestQ8Kernel(metallibPath: metallibPath)
    default:
        fputs("Unknown subcommand: \(args[0])\n", stderr)
        exit(2)
    }
} catch {
    fputs("error: \(error.localizedDescription)\n", stderr)
    exit(1)
}
