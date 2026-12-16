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
//   CohereBench live <model> <manifest.jsonl> [--mode verbatim|clean] [--out-dir <dir>] [--limit <N>] [--metallib <path>] [--speech-rms <threshold>] [--preferred <codes>] [--chunk-ms <n>] [--evidence] [--veto-step-ctc-window <T|off>] [--veto-word-ctc <T>] [--silero-probs <jsonl> --veto-silero <T>] [--silero-pause <on|off>] [--silero-model <path>] [--pause-pre-roll-ms <n>] [--pause-off-frames <n>] [--pause-on-frames <n>] [--variant <name> <setting flags>]...
//   CohereBench --live <manifest.jsonl> [--model <model>] [--mode verbatim|clean] [--out-dir <dir>] [--limit <N>] [--metallib <path>] [--speech-rms <threshold>] [--preferred <codes>] [--chunk-ms <n>] [--evidence] [--veto-step-ctc-window <T|off>] [--veto-word-ctc <T>] [--silero-probs <jsonl> --veto-silero <T>] [--silero-pause <on|off>] [--silero-model <path>] [--pause-pre-roll-ms <n>] [--pause-off-frames <n>] [--pause-on-frames <n>] [--variant <name> <setting flags>]...
//     --chunk-ms: audio fed per step; the session still decodes one 160 ms step (default 160).
//     --evidence: add per-step mean_logprob, min_logprob, blank_fraction, ctc_blank_fraction,
//       ctc_blank_mean, slice_rms, noise_floor_rms and rel_level_db to the step rows (a scored
//       decode; output is unchanged without it).
//     --veto-step-ctc-window <T|off>: the live step rule the app runs by default: a step whose
//       mean CTC blank posterior over every frame of the decode window is >= T (default 0.8)
//       is not shown and not used for agreement. `off` runs the baseline without it.
//     --veto-word-ctc <T>: drop final-pass words whose own CTC-aligned frames have a mean
//       blank posterior >= T, keeping the rest of the final text. The live step rule never
//       changes the final pass. Off by default.
//     --silero-probs <jsonl> --veto-silero <T>: measurement-only veto of a step whose window's
//       maximum Silero speech probability is <= T (the file is `cohere-bench vad-probs`).
//       The final pass is skipped on a take whose every decode was vetoed.
//     --silero-pause <on|off>: run the app's Silero pause rule (default on): mid-take
//       pauses stop live decoding and commit the agreed held tail, and each pause
//       re-transcribes the finished segment with one batch pass shown in its place, as in
//       the app. Off is the A/B baseline.
//     --silero-model <path>: load Silero from this .mlmodelc instead of CohereKit's bundle.
//     --pause-pre-roll-ms, --pause-off-frames, --pause-on-frames: the pause rule's knobs.
//     --dictionary <file>: the app's dictionary correction on the final pass (live text is
//       unchanged; a take split by language keeps its plain pass, as in the app). The file holds
//       one phrase per line (`#` starts a comment). The summary row gains a `dictionary` object
//       (plain text, swaps, candidates). A window whose loudest 100 ms is under the speech gate
//       (--speech-rms) is never corrected. Real words come from the system spell checker.
//       The pass rewrites each run of up to --dict-max-span (3) words that respells a phrase
//       (case, spaces, hyphens; never a real word only recased, never words that already write
//       a phrase) or whose spelling and Metaphone code are at least --dict-sigma (0.80) similar.
//       --dict-check text|known|all: which near matches need the phrase's CTC forced alignment
//         over the words' frames ± --dict-delta (2) frames to beat theirs by more than
//         --dict-theta (1) nats per frame: none (a near match of real words is dropped), those
//         of real words only (default), or all. The defaults are the app's setting.
//       --dict-tau <nats>: only spans with a token below this log-probability (default: all).
//       --dict-prior <alpha>, --dict-ctc-mask <class|off>: CTC scoring with class priors removed,
//         after leaving one class out of the softmax (default 0, off). --dict-report: list every
//         candidate.
//     --final-only: skip the live steps and run only the final pass (fast final-pass sweeps; the
//       live fields of the summary are empty).
//     --final-auto-language: the whole-take final pass (plain or --dictionary) detects the
//       language itself, as the app's does, instead of taking the clip's.
//     --preferred: comma-separated device languages (`en,zh`, the app's `Locale.preferredLanguages`):
//       the languages a mixed take's final pass may try, and whose scripts live steps and
//       pause passes may write (`CohereSuppressedScripts`).
//     --variant <name>: a sweep in one process. The model loads once and the manifest runs once per
//       variant. The setting flags after a --variant (--speech-rms, --preferred, --chunk-ms,
//       --evidence, --veto-*, --silero-*, --pause-*, --dictionary, --dict-*, --final-only,
//       --final-auto-language) belong to that variant, on top of the same flags
//       given before the first --variant; --model, --mode, --out-dir, --metallib and --limit are
//       shared wherever they appear. Needs --out-dir: variant <name> writes <out-dir>/<name>/<id>.jsonl
//       and summary.jsonl, and its stdout summary rows add "variant":"<name>". Without --variant the
//       output is unchanged.
//   CohereBench dump-mel <audio> <out.bin>
//   CohereBench test-q8-kernel [--metallib <path>]

import AppKit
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
    /// Per-step evidence, written only with `--evidence` (nil keys are omitted).
    let mean_logprob: Double?
    let min_logprob: Double?
    let blank_fraction: Double?
    let ctc_blank_fraction: Double?
    let ctc_blank_mean: Double?
    let slice_rms: Double?
    let noise_floor_rms: Double?
    let rel_level_db: Double?
    /// Present and true only when a veto rule suppressed this decode's text.
    let vetoed: Bool?
    /// The pause pass that ran on this step: the segment it decoded and its wall time.
    let pause_pass_start_sample: Int?
    let pause_pass_end_sample: Int?
    let pause_pass_ms: Double?
}

struct LiveSummaryOutputRow: Encodable {
    let type: String
    let id: String
    /// The `--variant` this row belongs to; omitted from the JSON without `--variant`.
    let variant: String?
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
    /// Decode steps a veto rule suppressed (all rules; 0 when none are on).
    let vetoed_steps: Int
    /// Decode steps that were not vetoed. A Silero run skips the final pass when this is 0.
    let non_vetoed_decodes: Int
    /// True when the final pass was skipped because every live decode was vetoed.
    let final_pass_skipped: Bool
    /// `--dictionary`: what the dictionary pass did (omitted without it).
    let dictionary: DictionaryReportRow?
    /// Silero pause stream cost: frames scored and inference time per live step.
    let silero_frames: Int
    let silero_ms: Double
    let silero_ms_per_step: Double
    /// Internal pause pass: attempts, failures, and per-pass wall time.
    let pause_pass_count: Int
    let pause_pass_failures: Int
    let pause_pass_durations_ms: [Double]
    let pause_pass_p50_ms: Double?
    let pause_pass_p95_ms: Double?
}

/// The flags that change what a `live` pass does. Every other flag is shared by all passes.
struct LiveSettings {
    var speechRMS = CohereLiveConfig.defaultSpeechRMSThreshold
    var preferred: [String] = []
    var chunkMilliseconds = 160
    var evidence = false
    var vetoStepCTCWindow: Double?
    var vetoStepCTCWindowSet = false
    var vetoWordCTC: Double?
    var vetoSilero: Double?
    var sileroProbsPath: String?
    var sileroPause = true
    var sileroModelPath: String?
    var pauseDetection = CoherePauseDetection()
    var dictionaryPath: String?
    var dictionary = CohereDictionaryParameters()
    var finalOnly = false
    var finalAutoLanguage = false
}

/// The phrases of a dictionary file: one per line, `#` starts a comment, duplicates dropped.
func loadDictionary(path: String) throws -> [String] {
    let text = try String(contentsOfFile: NSString(string: path).expandingTildeInPath, encoding: .utf8)
    var phrases: [String] = []
    for line in text.split(whereSeparator: \.isNewline) {
        let phrase = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
            .trimmingCharacters(in: .whitespaces)
        if !phrase.isEmpty, !phrases.contains(phrase) { phrases.append(phrase) }
    }
    return phrases
}

/// Real words by the system spell checker of the text's language (the Mac's analogue of
/// UITextChecker on iPhone, chosen as the app chooses it) or of the Mac's preferred languages,
/// cached. Words the user taught the spell checker count as real too; a text language without
/// one counts every word as real.
final class SpellCheckedWords: @unchecked Sendable {
    static let shared = SpellCheckedWords()
    private let lock = NSLock()
    private var cache: [String: Bool] = [:]

    func known(_ words: Set<String>, in text: String) -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return CohereDictionaryMatcher.knownWords(
            words,
            detected: CohereDictionaryMatcher.dominantLanguage(of: text),
            preferred: Locale.preferredLanguages,
            available: NSSpellChecker.shared.availableLanguages
        ) { word, language in
            let key = language + "\t" + word
            if let known = cache[key] { return known }
            let miss = NSSpellChecker.shared.checkSpelling(
                of: word, startingAt: 0, language: language, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil
            )
            let known = miss.location == NSNotFound
            cache[key] = known
            return known
        }
    }
}

struct DictionaryReportRow: Encodable {
    let check: String
    /// The final pass without the dictionary.
    let plain_text: String
    let swaps: [CohereDictionarySwap]
    let candidates: [CohereDictionaryCandidate]
    let triggered_words: Int
    let skipped: [String]
}

/// One pass over the manifest. `name` is nil for a run without `--variant`.
struct LiveVariant {
    let name: String?
    var settings: LiveSettings
}

/// A variant name is a directory name under `--out-dir`: it starts with a letter or digit, so it is never `.` or `..`.
func isLiveVariantName(_ name: String) -> Bool {
    guard let first = name.first, first.isASCII, first.isLetter || first.isNumber else { return false }
    return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) }
}

/// Applies the setting flag at `args[index]` to `settings` and returns the index after it,
/// or nil when that flag is not a setting.
func applyLiveSetting(_ args: [String], at index: Int, to settings: inout LiveSettings) -> Int? {
    switch args[index] {
    case "--evidence":
        settings.evidence = true
        return index + 1
    case "--veto-step-ctc-window":
        guard index + 1 < args.count else { exit(2) }
        if args[index + 1] == "off" {
            settings.vetoStepCTCWindow = nil
        } else if let threshold = Double(args[index + 1]) {
            settings.vetoStepCTCWindow = threshold
        } else {
            exit(2)
        }
        settings.vetoStepCTCWindowSet = true
        return index + 2
    case "--veto-word-ctc":
        guard index + 1 < args.count, let threshold = Double(args[index + 1]) else { exit(2) }
        settings.vetoWordCTC = threshold
        return index + 2
    case "--veto-silero":
        guard index + 1 < args.count, let threshold = Double(args[index + 1]) else { exit(2) }
        settings.vetoSilero = threshold
        return index + 2
    case "--silero-probs":
        guard index + 1 < args.count else { exit(2) }
        settings.sileroProbsPath = args[index + 1]
        return index + 2
    case "--silero-pause":
        guard index + 1 < args.count else { exit(2) }
        switch args[index + 1] {
        case "on": settings.sileroPause = true
        case "off": settings.sileroPause = false
        default: exit(2)
        }
        return index + 2
    case "--silero-model":
        guard index + 1 < args.count else { exit(2) }
        settings.sileroModelPath = args[index + 1]
        return index + 2
    case "--pause-pre-roll-ms":
        guard index + 1 < args.count, let ms = Int(args[index + 1]), ms >= 0 else { exit(2) }
        settings.pauseDetection.preRollSec = Double(ms) / 1_000.0
        return index + 2
    case "--pause-off-frames":
        guard index + 1 < args.count, let frames = Int(args[index + 1]), frames > 0 else { exit(2) }
        settings.pauseDetection.offFrames = frames
        return index + 2
    case "--pause-on-frames":
        guard index + 1 < args.count, let frames = Int(args[index + 1]), frames > 0 else { exit(2) }
        settings.pauseDetection.onFrames = frames
        return index + 2
    case "--chunk-ms":
        guard index + 1 < args.count, let ms = Int(args[index + 1]), ms > 0 else { exit(2) }
        settings.chunkMilliseconds = ms
        return index + 2
    case "--preferred":
        guard index + 1 < args.count else { exit(2) }
        settings.preferred = args[index + 1].split(separator: ",").map(String.init)
        return index + 2
    case "--speech-rms":
        guard index + 1 < args.count, let threshold = Float(args[index + 1]) else { exit(2) }
        settings.speechRMS = threshold
        return index + 2
    case "--dictionary":
        guard index + 1 < args.count else { exit(2) }
        settings.dictionaryPath = args[index + 1]
        return index + 2
    case "--dict-check":
        guard index + 1 < args.count else { exit(2) }
        switch args[index + 1] {
        case "text": settings.dictionary.check = .text
        case "known": settings.dictionary.check = .knownWords
        case "all": settings.dictionary.check = .all
        default: exit(2)
        }
        return index + 2
    case "--dict-sigma":
        guard index + 1 < args.count, let value = Double(args[index + 1]) else { exit(2) }
        settings.dictionary.similarity = value
        return index + 2
    case "--dict-ctc-mask":
        guard index + 1 < args.count else { exit(2) }
        if args[index + 1] == "off" {
            settings.dictionary.maskedClass = nil
        } else if let value = Int(args[index + 1]) {
            settings.dictionary.maskedClass = value
        } else {
            exit(2)
        }
        return index + 2
    case "--dict-tau":
        guard index + 1 < args.count, let value = Float(args[index + 1]) else { exit(2) }
        settings.dictionary.trigger = value
        return index + 2
    case "--dict-theta":
        guard index + 1 < args.count, let value = Double(args[index + 1]) else { exit(2) }
        settings.dictionary.margin = value
        return index + 2
    case "--dict-delta":
        guard index + 1 < args.count, let value = Int(args[index + 1]), value >= 0 else { exit(2) }
        settings.dictionary.paddingFrames = value
        return index + 2
    case "--dict-max-span":
        guard index + 1 < args.count, let value = Int(args[index + 1]), value > 0 else { exit(2) }
        settings.dictionary.maxSpanWords = value
        return index + 2
    case "--dict-prior":
        guard index + 1 < args.count, let value = Float(args[index + 1]) else { exit(2) }
        settings.dictionary.priorWeight = value
        return index + 2
    case "--dict-report":
        settings.dictionary.report = true
        return index + 1
    case "--final-only":
        settings.finalOnly = true
        return index + 1
    case "--final-auto-language":
        settings.finalAutoLanguage = true
        return index + 1
    default:
        return nil
    }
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

func rms(of samples: ArraySlice<Float>) -> Double {
    guard !samples.isEmpty else { return 0 }
    var sum: Double = 0
    for sample in samples { sum += Double(sample) * Double(sample) }
    return (sum / Double(samples.count)).squareRoot()
}

/// Linear-interpolated percentile of an unsorted list, matching Yuwp's evidence report.
func percentile(_ values: [Double], _ fraction: Double) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    guard sorted.count > 1 else { return sorted[0] }
    let position = fraction * Double(sorted.count - 1)
    let low = Int(position)
    let high = min(low + 1, sorted.count - 1)
    let weight = position - Double(low)
    return sorted[low] * (1 - weight) + sorted[high] * weight
}

/// Per-clip Silero speech probability, joined by window for the measurement-only step
/// veto. CohereKit sees only the generic `CohereLiveStepVeto` seam; the file and its
/// frame rule stay here.
struct SileroFrameVeto: CohereLiveStepVeto {
    /// SileroVAD.chunkSize: 36 ms at 16 kHz.
    static let frameSamples = 576
    let probs: [Float]
    let threshold: Double

    func vetoes(windowStartSample: Int, windowEndSample: Int) -> Bool {
        guard !probs.isEmpty else { return false }
        // A frame counts when its centre lies inside the window, as Yuwp joins Silero
        // probabilities onto replay steps.
        let first = max(0, Int(ceil(Double(windowStartSample) / Double(Self.frameSamples) - 0.5)))
        let last = max(0, min(probs.count, Int(ceil(Double(windowEndSample) / Double(Self.frameSamples) - 0.5))))
        guard first < last else { return false }
        var maximum: Float = 0
        for index in first ..< last { maximum = max(maximum, probs[index]) }
        return Double(maximum) <= threshold
    }
}

/// Clip -> Silero speech probability per 36 ms frame, from `cohere-bench vad-probs`.
func loadSileroProbs(path: String) throws -> [String: [Float]] {
    let raw = try String(contentsOfFile: path, encoding: .utf8)
    var probs: [String: [Float]] = [:]
    for line in raw.split(whereSeparator: \.isNewline) {
        let text = line.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { continue }
        guard let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let id = object["id"] as? String,
              let values = object["probs"] as? [NSNumber]
        else { continue }
        let frameSamples = (object["frame_samples"] as? NSNumber)?.intValue ?? SileroFrameVeto.frameSamples
        guard frameSamples == SileroFrameVeto.frameSamples else {
            throw NSError(
                domain: "CohereBench",
                code: 11,
                userInfo: [NSLocalizedDescriptionKey: "\(path): \(id) has \(frameSamples)-sample frames, expected \(SileroFrameVeto.frameSamples)"]
            )
        }
        probs[id] = values.map(\.floatValue)
    }
    return probs
}

/// The app's final pass with the word-level CTC veto applied: decode each chunk like
/// `CohereEngine.transcribe`, drop the words whose own aligned frames are blank-dominated,
/// and join the kept text. Returns the token scores too when `scoring`.
func finalPassTranscription(
    engine: CohereEngine,
    timer: CohereWordTimer,
    samples: [Float],
    language: String?,
    mode: String,
    threshold: Double,
    scoring: Bool
) async throws -> (text: String, logProbs: [Float]) {
    guard samples.count >= CohereAudioFrontEnd.hopLength else { return ("", []) }
    let ranges = CohereAudioFrontEnd.chunkRanges(samples)
    var texts: [String] = []
    var logProbs: [Float] = []
    for range in ranges {
        try Task.checkCancellation()
        let chunk = Array(samples[range])
        let decoded = try await engine.decodeWindow(
            samples: chunk,
            language: language,
            mode: mode,
            maxNewTokens: nil,
            stopOnRepetition: true,
            captureActivations: true,
            scoring: scoring,
            suppressing: []
        )
        let text = timer.droppingBlankWords(
            text: decoded.text,
            language: language,
            window: decoded.activations,
            threshold: threshold
        ) ?? decoded.text
        if !text.isEmpty { texts.append(text) }
        logProbs += decoded.tokenLogProbs
    }
    return (CohereTokenizer.joinChunks(texts, language: CohereTokenizer.promptLanguage(language)), logProbs)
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
    /// `CohereWordTimer.time`, best of 3 per chunk, summed over chunks; then its stages, each best of 3.
    let timing_ms: Double
    let timing_timestamp_ms: Double
    let timing_boundary_ms: Double
    let timing_ctc_ms: Double
    let proc_s: Double
    let audio_s: Double
}

/// Best-of-`runs` milliseconds of `CohereWordTimer`'s stages on one window: the timestamp
/// head, the boundary head, and the CTC alignment with boundary placement.
func wordTimerStageMilliseconds(
    timer: CohereWordTimer,
    text: String,
    language: String?,
    window: CohereWindowActivations,
    runs: Int
) throws -> (timestamp: Double, boundary: Double, ctc: Double) {
    let targets = timer.targets(text, language: language, endingAt: { $0.count }).targets
    let labels = targets.flatMap(\.labels)
    let factor = timer.parameters.subsamplingFactor
    let frames = min(window.encoderFrames, (window.validFrames + factor - 1) / factor)
    guard !labels.isEmpty, frames > 0 else { return (0, 0, 0) }
    let classes = Array(Set(labels)).sorted() + [timer.blank]
    var best = (timestamp: Double.infinity, boundary: Double.infinity, ctc: Double.infinity)
    for _ in 0 ..< runs {
        let t0 = CFAbsoluteTimeGetCurrent()
        let logProbs = try timer.heads.timestampLogProbs(window.timingHidden, frames: frames, classes: classes)
        let t1 = CFAbsoluteTimeGetCurrent()
        let logits = try timer.heads.boundaryLogits(
            window.boundaryHidden,
            encoderFrames: window.encoderFrames,
            features: window.features,
            melFrames: window.melFrames,
            validFrames: window.validFrames
        )
        let t2 = CFAbsoluteTimeGetCurrent()
        let scores = logits.prefix(window.validFrames * 2).map(CohereWordTimer.logSigmoid)
        _ = CohereWordTimer.timing(
            words: targets,
            classes: classes,
            logProbs: logProbs,
            boundaryScores: scores,
            validFrames: window.validFrames,
            parameters: timer.parameters
        )
        let t3 = CFAbsoluteTimeGetCurrent()
        best.timestamp = min(best.timestamp, (t1 - t0) * 1000)
        best.boundary = min(best.boundary, (t2 - t1) * 1000)
        best.ctc = min(best.ctc, (t3 - t2) * 1000)
    }
    return best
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
        var stageMs = (timestamp: 0.0, boundary: 0.0, ctc: 0.0)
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
                var bestSec = Double.infinity
                var timedRuns: [(timing: CohereWordTimingResult, words: [CohereTimedWord])] = []
                for _ in 0 ..< 3 {
                    let t0 = CFAbsoluteTimeGetCurrent()
                    timedRuns.append(timer.time(decoded.text, language: row.language, window: window))
                    bestSec = min(bestSec, CFAbsoluteTimeGetCurrent() - t0)
                }
                let timed = timedRuns[0]
                timingSec += bestSec
                let stages = try wordTimerStageMilliseconds(
                    timer: timer, text: decoded.text, language: row.language, window: window, runs: 3
                )
                stageMs.timestamp += stages.timestamp
                stageMs.boundary += stages.boundary
                stageMs.ctc += stages.ctc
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
            timing_timestamp_ms: stageMs.timestamp,
            timing_boundary_ms: stageMs.boundary,
            timing_ctc_ms: stageMs.ctc,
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
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
        throw CohereError.metalDeviceUnavailable
    }
    let heads = try CohereAlignmentHeads(
        directory: dir,
        config: config,
        device: device,
        library: try device.makeLibrary(URL: try resolveBenchMetallibURL(explicitPath: nil)),
        commandQueue: queue
    )
    let timingHidden = try loadFloat32Bin(timingHiddenPath)
    let boundaryHidden = try loadFloat32Bin(boundaryHiddenPath)
    let features = try loadFloat32Bin(featuresPath)

    let tsFrames = min(encoderFrames, (validFrames + config.encoder.subsamplingFactor - 1) / config.encoder.subsamplingFactor)
    let t0 = CFAbsoluteTimeGetCurrent()
    let tsLogits = try heads.timestampLogits(timingHidden, frames: tsFrames)
    let t1 = CFAbsoluteTimeGetCurrent()
    let bndLogits = try heads.boundaryLogits(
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
    variants: [LiveVariant]
) async throws {
    let support = CohereDeviceSupport.current()
    fputs(
        "[CohereBench] live metal4=\(support.metal4) physicalMemory=\(support.physicalMemory / (1024 * 1024)) MiB mode=\(defaultMode) passes=\(variants.count)\n",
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

    guard let wordTimer = engine.wordTimer else {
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

    for variant in variants {
        try await runLivePass(
            engine: engine,
            wordTimer: wordTimer,
            lines: lines,
            outDirPath: outDirPath,
            defaultMode: defaultMode,
            variant: variant,
            resident: resident
        )
    }
}

/// One pass over the manifest with one setting: a whole `live` run, or one variant of several.
/// The engine, and so the loaded model, is shared between passes.
func runLivePass(
    engine: CohereEngine,
    wordTimer: CohereWordTimer,
    lines: [String],
    outDirPath: String?,
    defaultMode: String,
    variant: LiveVariant,
    resident: Int
) async throws {
    let settings = variant.settings
    let speechRMSThreshold = settings.speechRMS
    let preferredLanguages = settings.preferred
    let chunkMilliseconds = settings.chunkMilliseconds
    let evidence = settings.evidence
    let vetoStepCTCWindow = settings.vetoStepCTCWindow
    let vetoStepCTCWindowSet = settings.vetoStepCTCWindowSet
    let vetoWordCTC = settings.vetoWordCTC
    let vetoSilero = settings.vetoSilero
    let sileroProbsPath = settings.sileroProbsPath
    let sileroPause = settings.sileroPause
    let sileroModelPath = settings.sileroModelPath
    let pauseDetection = settings.pauseDetection
    let tag = variant.name.map { " variant=\($0)" } ?? ""
    func thresholdText(_ value: Double?) -> String {
        value.map { String($0) } ?? "off"
    }
    let stepVetoText = vetoStepCTCWindowSet ? thresholdText(vetoStepCTCWindow) : "default(\(CohereLiveConfig.defaultStepCTCBlankVeto))"
    let vetoText = "veto_step_ctc_window=\(stepVetoText)"
        + " veto_word_ctc=\(thresholdText(vetoWordCTC))"
        + " veto_silero=\(thresholdText(vetoSilero))"
    let pauseText = (sileroPause
        ? "silero_pause=on(pre_roll=\(Int(pauseDetection.preRollSec * 1_000))ms off=\(pauseDetection.offFrames)x<\(pauseDetection.offThreshold) on=\(pauseDetection.onFrames)x>=\(pauseDetection.onThreshold))"
        : "silero_pause=off")
    fputs(
        "[CohereBench] live\(tag) mode=\(defaultMode) speech_rms=\(speechRMSThreshold) chunk_ms=\(chunkMilliseconds) evidence=\(evidence) \(vetoText) \(pauseText)\n",
        stderr
    )

    let sileroProbs = try sileroProbsPath.map(loadSileroProbs)
    let sileroModel: CohereSileroVAD? = if sileroPause {
        if let sileroModelPath {
            try CohereSileroVAD(
                modelURL: URL(fileURLWithPath: NSString(string: sileroModelPath).expandingTildeInPath)
            )
        } else {
            try CohereSileroVAD()
        }
    } else {
        nil
    }

    let decoder = JSONDecoder()
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]

    // A variant writes into its own directory under --out-dir.
    let outDirURL = outDirPath.map { path -> URL in
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        return variant.name.map { directory.appendingPathComponent($0, isDirectory: true) } ?? directory
    }
    if let outDirURL {
        try FileManager.default.createDirectory(at: outDirURL, withIntermediateDirectories: true)
    }

    var config = CohereLiveConfig(
        speechRMSThreshold: speechRMSThreshold,
        collectStepEvidence: evidence,
        pauseDetection: pauseDetection
    )
    if vetoStepCTCWindowSet {
        config.stepCTCBlankVeto = vetoStepCTCWindow
    }
    // The final pass is the word rule's alone: a live step rule never changes the final
    // text. With Silero only, a take whose every decode was vetoed skips the final pass.
    let finalWordVeto = vetoWordCTC
    let dictionaryCorrector = try settings.dictionaryPath.map { path in
        CohereDictionaryCorrector(phrases: try loadDictionary(path: path), timer: wordTimer, parameters: settings.dictionary)
    }
    let chunkSamples = max(1, Int((Double(chunkMilliseconds) / 1_000.0 * Double(CohereAudioFrontEnd.sampleRate)).rounded()))
    let noiseFloorSamples = 3 * CohereAudioFrontEnd.sampleRate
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

        var externalVeto: (any CohereLiveStepVeto)?
        if let threshold = vetoSilero {
            guard let probs = sileroProbs?[row.id] else {
                fputs("[CohereBench] \(sileroProbsPath ?? "--silero-probs") has no Silero probabilities for \(row.id)\n", stderr)
                exit(2)
            }
            externalVeto = SileroFrameVeto(probs: probs, threshold: threshold)
        }
        let clipSamples = samples
        let pauseAudio: CoherePauseAudio = { @Sendable start, end in
            let lower = max(0, start)
            let upper = min(clipSamples.count, end)
            guard upper > lower else { return nil }
            return Array(clipSamples[lower ..< upper])
        }
        let sessionLanguage = CohereTokenizer.promptLanguage(row.language)
        let candidates = CohereStretchPlanner.candidates(session: sessionLanguage, preferred: preferredLanguages)
        let session = CohereLiveSession(
            engine: engine,
            config: config,
            language: row.language,
            mode: mode,
            suppressedScripts: CohereSuppressedScripts(allowing: candidates),
            wordTimer: wordTimer,
            externalStepVeto: externalVeto,
            voiceActivity: sileroModel?.makeStream(),
            pauseAudio: pauseAudio
        )

        var clipStepLines: [String] = []
        var firstCommittedStep: Int?
        var firstCommittedSample: Int?
        var lastSessionStepIndex = 0
        var liveTimedWords: [CohereTimedWord] = []
        var stepCounter = 0
        var vetoedSteps = 0
        var nonVetoedDecodes = 0
        var offset = 0
        /// Newest chunk RMS per sample end over the last ~3 s, for `noise_floor_rms`.
        var recentSliceRMS: [(end: Int, value: Double)] = []
        /// Chunk RMS of the steps that already decoded text in this take, for `rel_level_db`:
        /// the take's own speech level, taken so far.
        var textSliceRMS: [Double] = []

        // --final-only feeds no live steps: the take is only the final pass.
        while !settings.finalOnly, offset < samples.count {
            let chunkEnd = min(offset + chunkSamples, samples.count)
            let chunk = Array(samples[offset ..< chunkEnd])
            let chunkLen = chunkEnd - offset
            let sliceRMS = evidence ? rms(of: samples[offset ..< chunkEnd]) : nil
            let speechLevel = percentile(textSliceRMS, 0.90)
            if let sliceRMS {
                recentSliceRMS.append((end: chunkEnd, value: sliceRMS))
                recentSliceRMS.removeAll { chunkEnd - $0.end > noiseFloorSamples }
            }
            let stepResult = try await session.processChunk(chunk)
            let didRunStep = stepResult.stepIndex != lastSessionStepIndex
            if didRunStep {
                lastSessionStepIndex = stepResult.stepIndex
                liveTimedWords += stepResult.timedWords
            }
            let stepMs = didRunStep ? stepResult.stepWallSeconds * 1_000.0 : 0.0
            let stepDecoded = didRunStep && stepResult.didDecode
            if didRunStep, stepResult.vetoed {
                vetoedSteps += 1
            }
            if stepDecoded, !stepResult.vetoed {
                nonVetoedDecodes += 1
            }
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
                    : stepResult.timedWords.map { LiveTimedWordRow(text: $0.text, start: $0.start, end: $0.end) },
                mean_logprob: evidence && stepDecoded && !stepResult.tokenLogProbs.isEmpty
                    ? stepResult.tokenLogProbs.reduce(0) { $0 + Double($1) } / Double(stepResult.tokenLogProbs.count)
                    : nil,
                min_logprob: evidence && stepDecoded
                    ? stepResult.tokenLogProbs.min().map(Double.init)
                    : nil,
                blank_fraction: evidence && stepDecoded ? stepResult.blankFraction : nil,
                ctc_blank_fraction: evidence && stepDecoded ? stepResult.ctcBlankFraction : nil,
                ctc_blank_mean: evidence && stepDecoded ? stepResult.ctcBlankMean : nil,
                slice_rms: sliceRMS,
                noise_floor_rms: evidence
                    ? percentile(recentSliceRMS.map(\.value), 0.10)
                    : nil,
                // This slice's level relative to the take's own speech level so far (the 90th
                // percentile of the slices that already decoded text); nil until there is one,
                // and nil for a digital-zero slice, which has no level of its own.
                rel_level_db: evidence
                    ? sliceRMS.flatMap { $0 > 0 && speechLevel > 0 ? 20 * log10($0 / speechLevel) : nil }
                    : nil,
                vetoed: stepDecoded && stepResult.vetoed ? true : nil,
                pause_pass_start_sample: stepResult.pausePass?.segmentStartSample,
                pause_pass_end_sample: stepResult.pausePass?.segmentEndSample,
                pause_pass_ms: stepResult.pausePass?.durationMs
            )
            if stepDecoded, !stepResult.hypothesis.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let sliceRMS {
                textSliceRMS.append(sliceRMS)
            }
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
        allDecodeLatenciesMs.append(contentsOf: stopResult.metrics.decodeStepLatenciesMs)
        // With Silero only, a take whose every decode was vetoed has no speech the final
        // pass should turn into text: skip it so it cannot reintroduce noise words.
        let skipFinalPass = vetoSilero != nil && nonVetoedDecodes == 0

        var batchText = ""
        var batchProcSec = 0.0
        var dictionaryReport: DictionaryReportRow?
        if !skipFinalPass {
            let batchStart = CFAbsoluteTimeGetCurrent()
            let batchLanguage = settings.finalAutoLanguage ? nil : row.language
            if let dictionaryCorrector {
                let pass = try await dictionaryCorrector.finalPass(
                    engine: engine,
                    samples: samples,
                    language: batchLanguage,
                    mode: mode,
                    speechRMSThreshold: speechRMSThreshold,
                    knownWords: { SpellCheckedWords.shared.known($0, in: $1) }
                )
                batchText = pass.text.trimmingCharacters(in: .whitespacesAndNewlines)
                dictionaryReport = DictionaryReportRow(
                    check: settings.dictionary.check.rawValue,
                    plain_text: pass.plainText,
                    swaps: pass.swaps,
                    candidates: pass.candidates,
                    triggered_words: pass.triggeredWords,
                    skipped: pass.skipped
                )
            } else if let threshold = finalWordVeto {
                batchText = try await finalPassTranscription(
                    engine: engine,
                    timer: wordTimer,
                    samples: samples,
                    language: batchLanguage,
                    mode: mode,
                    threshold: threshold,
                    scoring: false
                ).text.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                batchText = try await engine.transcribe(samples: samples, language: batchLanguage, mode: mode)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            batchProcSec = CFAbsoluteTimeGetCurrent() - batchStart
        }

        // The app's final pass: split by language when live text changed script.
        let segmentedStart = CFAbsoluteTimeGetCurrent()
        var segmented: CohereSegmentedTranscript?
        if !skipFinalPass, let stretches = CohereStretchPlanner.plan(
            words: liveTimedWords,
            samples: samples,
            sessionLanguage: sessionLanguage,
            candidates: candidates
        ) {
            if let threshold = finalWordVeto {
                segmented = try await CohereSegmentedFinalPass.transcribe(
                    samples: samples,
                    stretches: stretches,
                    transcribe: { audio, language in
                        try await finalPassTranscription(
                            engine: engine,
                            timer: wordTimer,
                            samples: audio,
                            language: language,
                            mode: mode,
                            threshold: threshold,
                            scoring: false
                        ).text
                    },
                    transcribeScored: { audio, language in
                        let scored = try await finalPassTranscription(
                            engine: engine,
                            timer: wordTimer,
                            samples: audio,
                            language: language,
                            mode: mode,
                            threshold: threshold,
                            scoring: true
                        )
                        let score = scored.logProbs.isEmpty
                            ? -Double.infinity
                            : scored.logProbs.reduce(0) { $0 + Double($1) } / Double(scored.logProbs.count)
                        return CohereScoredTranscript(text: scored.text, meanLogProb: score)
                    }
                )
            } else {
                segmented = try await CohereSegmentedFinalPass.transcribe(
                    samples: samples,
                    stretches: stretches,
                    transcribe: { try await engine.transcribe(samples: $0, language: $1, mode: mode) },
                    transcribeScored: { try await engine.transcribeScored(samples: $0, language: $1, mode: mode) }
                )
            }
        }
        let segmentedProcSec = CFAbsoluteTimeGetCurrent() - segmentedStart

        let summaryRow = LiveSummaryOutputRow(
            type: "summary",
            id: row.id,
            variant: variant.name,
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
            final_text: skipFinalPass ? stopResult.text : (segmented?.text ?? batchText),
            final_segment_languages: segmented?.languages,
            final_segments_scored: segmented?.scoredCount,
            step_p50_ms: stopResult.metrics.stepP50Ms,
            step_p99_ms: stopResult.metrics.stepP99Ms,
            batch_proc_s: batchProcSec,
            final_proc_s: skipFinalPass ? 0 : (segmented == nil ? batchProcSec : segmentedProcSec),
            vetoed_steps: vetoedSteps,
            non_vetoed_decodes: nonVetoedDecodes,
            final_pass_skipped: skipFinalPass,
            dictionary: dictionaryReport,
            silero_frames: stopResult.metrics.voiceActivityFrames,
            silero_ms: stopResult.metrics.voiceActivityMs,
            silero_ms_per_step: stopResult.metrics.voiceActivityMs
                / Double(max(1, stopResult.metrics.stepCount)),
            pause_pass_count: stopResult.metrics.pausePassCount,
            pause_pass_failures: stopResult.metrics.pausePassFailures,
            pause_pass_durations_ms: stopResult.metrics.pausePassDurationsMs,
            pause_pass_p50_ms: stopResult.metrics.pausePassP50Ms,
            pause_pass_p95_ms: stopResult.metrics.pausePassP95Ms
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
                format: "[CohereBench] live\(tag) %d/%d %@ (audio=%.2fs decodes=%d first_commit=%@ p50=%@ p99=%@ batch=%.3fs)\n",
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
            format: "[CohereBench] LIVE SUMMARY\(tag) clips=%d audio=%.2fs decode_steps=%d step_p50=%.1fms step_p99=%.1fms resident=%.1f MiB phys_footprint=%.1f MiB peak_footprint=%.1f MiB\n",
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
    fputs("Usage:\n  CohereBench convert <snapshot> <out>\n  CohereBench eval <model> <manifest.jsonl> <out.jsonl> [--mode verbatim|clean] [--metallib <path>] [--limit <N>]\n  CohereBench live <model> <manifest.jsonl> [--mode verbatim|clean] [--out-dir <dir>] [--limit <N>] [--metallib <path>] [--speech-rms <threshold>] [--preferred <codes>] [--chunk-ms <n>] [--evidence] [--veto-step-ctc-window <T|off>] [--veto-word-ctc <T>] [--silero-probs <jsonl> --veto-silero <T>] [--silero-pause <on|off>] [--silero-model <path>] [--pause-pre-roll-ms <n>] [--pause-off-frames <n>] [--pause-on-frames <n>] [--variant <name> <setting flags>]...\n  CohereBench --live <manifest.jsonl> [--model <model>] [--mode verbatim|clean] [--out-dir <dir>] [--limit <N>] [--metallib <path>] [--speech-rms <threshold>] [--preferred <codes>] [--chunk-ms <n>] [--evidence] [--veto-step-ctc-window <T|off>] [--veto-word-ctc <T>] [--silero-probs <jsonl> --veto-silero <T>] [--silero-pause <on|off>] [--silero-model <path>] [--pause-pre-roll-ms <n>] [--pause-off-frames <n>] [--pause-on-frames <n>] [--variant <name> <setting flags>]...\n  CohereBench word-times <model> <manifest.jsonl> [--out <out.jsonl>] [--mode verbatim|clean] [--metallib <path>]\n  CohereBench encode-tokens <model-or-snapshot> <input.jsonl>\n  CohereBench eval-heads <model> <timing_hidden.bin> <boundary_hidden.bin> <features.bin> <enc_frames> <mel_frames> <valid_frames> <out_ts.bin> <out_bnd.bin>\n  CohereBench dump-mel <audio> <out.bin>\n  CohereBench test-q8-kernel [--metallib <path>]\n", stderr)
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
                fputs("Usage: CohereBench --live <manifest.jsonl> [--model <model>] [--mode verbatim|clean] [--out-dir <dir>] [--limit <N>] [--metallib <path>] [--speech-rms <threshold>] [--preferred <codes>] [--chunk-ms <n>] [--evidence] [--veto-step-ctc-window <T|off>] [--veto-word-ctc <T>] [--silero-probs <jsonl> --veto-silero <T>] [--silero-pause <on|off>] [--silero-model <path>] [--pause-pre-roll-ms <n>] [--pause-off-frames <n>] [--pause-on-frames <n>] [--variant <name> <setting flags>]...\n", stderr)
                exit(2)
            }
            manifestPath = args[1]
            argIndex = 2
        } else {
            guard args.count >= 3 else {
                fputs("Usage: CohereBench live <model> <manifest.jsonl> [--mode verbatim|clean] [--out-dir <dir>] [--limit <N>] [--metallib <path>] [--speech-rms <threshold>] [--preferred <codes>] [--chunk-ms <n>] [--evidence] [--veto-step-ctc-window <T|off>] [--veto-word-ctc <T>] [--silero-probs <jsonl> --veto-silero <T>] [--silero-pause <on|off>] [--silero-model <path>] [--pause-pre-roll-ms <n>] [--pause-off-frames <n>] [--pause-on-frames <n>] [--variant <name> <setting flags>]...\n", stderr)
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
        // Setting flags before the first --variant are shared; after one, they belong to it.
        var shared = LiveSettings()
        var variants: [LiveVariant] = []
        while argIndex < args.count {
            switch args[argIndex] {
            case "--variant":
                guard argIndex + 1 < args.count,
                      isLiveVariantName(args[argIndex + 1]),
                      !variants.contains(where: { $0.name == args[argIndex + 1] })
                else {
                    fputs("--variant needs a name, unique in this command, of letters, digits, '.', '_' or '-' that starts with a letter or digit\n", stderr)
                    exit(2)
                }
                variants.append(LiveVariant(name: args[argIndex + 1], settings: shared))
                argIndex += 2
            case "--model":
                guard argIndex + 1 < args.count else { exit(2) }
                modelPath = args[argIndex + 1]
                argIndex += 2
            case "--mode":
                guard argIndex + 1 < args.count else { exit(2) }
                mode = args[argIndex + 1]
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
                let next = variants.isEmpty
                    ? applyLiveSetting(args, at: argIndex, to: &shared)
                    : applyLiveSetting(args, at: argIndex, to: &variants[variants.count - 1].settings)
                guard let next else {
                    fputs("Unknown option: \(args[argIndex])\n", stderr)
                    exit(2)
                }
                argIndex = next
            }
        }
        if !variants.isEmpty, outDirPath == nil {
            fputs("--variant needs --out-dir: each variant writes its own directory there\n", stderr)
            exit(2)
        }
        let passes = variants.isEmpty ? [LiveVariant(name: nil, settings: shared)] : variants
        for pass in passes where pass.settings.vetoSilero != nil && pass.settings.sileroProbsPath == nil {
            fputs("[CohereBench] --veto-silero needs --silero-probs <jsonl>\n", stderr)
            exit(2)
        }
        try await runLive(
            modelPath: modelPath,
            manifestPath: manifestPath,
            outDirPath: outDirPath,
            defaultMode: mode,
            metallibPath: metallibPath,
            limit: limit,
            variants: passes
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
