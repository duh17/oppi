// Dev-only macOS CLI benchmark and converter for Oppi's Cohere Transcribe engine.
// Not shipped and not part of any app scheme.
//
// Usage:
//   CohereBench convert <snapshot> <out>
//   CohereBench eval <model> <manifest.jsonl> <out.jsonl> [--mode verbatim|clean] [--metallib <path>]
//   CohereBench dump-mel <audio> <out.bin>

import AVFoundation
import Darwin
import Foundation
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
    let audio_s: Double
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
    fputs(
        String(
            format: "[CohereBench] convert done in %.2fs (phys_footprint=%.1f MiB, peak=%.1f MiB)\n",
            elapsed,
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
    metallibPath: String?
) async throws {
    let support = CohereDeviceSupport.current()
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

    // Tiny warmup so shader/cache state is settled before timing clips.
    let warmupNoise = [Float](repeating: 0, count: CohereAudioFrontEnd.sampleRate)
    _ = try await engine.transcribe(samples: warmupNoise, language: "en", mode: defaultMode)

    let manifestText = try String(contentsOfFile: manifestPath, encoding: .utf8)
    let lines = manifestText.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }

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
    let rtf = totalProc > 0 ? totalAudio / totalProc : 0
    fputs(
        String(
            format: "[CohereBench] SUMMARY clips=%d audio=%.2fs proc=%.3fs (fe=%.3fs enc=%.3fs cross=%.3fs dec=%.3fs) RTF=%.1fx resident=%.1f MiB phys_footprint=%.1f MiB peak_footprint=%.1f MiB\n",
            lines.count, totalAudio, totalProc, totalFE, totalEnc, totalCross, totalDec, rtf,
            Double(resident) / (1024 * 1024),
            Double(endMem.current) / (1024 * 1024),
            Double(endMem.peak) / (1024 * 1024)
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

// MARK: - CLI entry point

let args = Array(CommandLine.arguments.dropFirst())
if args.isEmpty {
    fputs("Usage:\n  CohereBench convert <snapshot> <out>\n  CohereBench eval <model> <manifest.jsonl> <out.jsonl> [--mode verbatim|clean]\n  CohereBench dump-mel <audio> <out.bin>\n", stderr)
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
            fputs("Usage: CohereBench eval <model> <manifest.jsonl> <out.jsonl> [--mode verbatim|clean] [--metallib <path>]\n", stderr)
            exit(2)
        }
        var mode = "verbatim"
        var metallibPath: String?
        var argIndex = 4
        while argIndex + 1 < args.count {
            switch args[argIndex] {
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
        try await runEval(
            modelPath: args[1],
            manifestPath: args[2],
            outPath: args[3],
            defaultMode: mode,
            metallibPath: metallibPath
        )
    case "dump-mel":
        guard args.count == 3 else {
            fputs("Usage: CohereBench dump-mel <audio> <out.bin>\n", stderr)
            exit(2)
        }
        try runDumpMel(audioPath: args[1], outPath: args[2])
    default:
        fputs("Unknown subcommand: \(args[0])\n", stderr)
        exit(2)
    }
} catch {
    fputs("error: \(error.localizedDescription)\n", stderr)
    exit(1)
}
