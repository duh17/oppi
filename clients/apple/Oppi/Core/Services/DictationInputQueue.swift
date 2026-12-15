import Accelerate
@preconcurrency import AVFoundation
// `UnsafeMutableAudioBufferListPointer`: AVFoundation re-exports it on iOS but not to Mac Catalyst.
import CoreAudio
import Foundation
import Synchronization

/// Carries the microphone's audio from each I/O cycle to the take's feed.
///
/// An input tap gathers at least 100 ms before it delivers (`installTap`'s supported
/// range is 100-400 ms), so a take could keep its first audio no sooner than that after
/// the hardware started. An `AVAudioSinkNode` sees every I/O cycle: `receive` copies the
/// cycle into a ring on the real-time thread (no locks, no allocation), and a consumer
/// thread hands the feed 100 ms chunks, as the tap did, except that the first audio with
/// sound goes at once. `finish(drain:)` stops the consumer after the engine stopped:
/// draining hands over what the ring still holds. Audio that does not fit the ring is
/// never dropped quietly: the take is told through `lost`.
final class DictationInputQueue: @unchecked Sendable {
    /// What the consumer hands the feed: a chunk of its own and when its first frame was
    /// captured, on the input's timeline as the tap reported it.
    typealias Deliver = (_ chunk: AVAudioPCMBuffer, _ time: AVAudioTime) -> Void

    /// How far the consumer may fall behind before the take fails.
    nonisolated static let ringSeconds = 4.0
    /// Most samples the ring holds across all channels: an interface with many channels
    /// (a Mac's) gets a shorter ring, never shorter than `minimumRingChunks` chunks.
    nonisolated static let ringSampleLimit = 1 << 20
    nonisolated static let minimumRingChunks = 4
    /// The tap's own chunk, so the feed, levels and consumers see the same cadence.
    nonisolated static let chunkSeconds = 0.1

    private enum Mode: Int {
        case running, drain, discard
    }

    /// Frames each channel of the ring holds.
    let capacity: Int
    private let format: AVAudioFormat
    private let chunkFrames: Int
    private let ring: [UnsafeMutablePointer<Float>]
    /// Frames written and read since start; only the real-time thread writes `written`,
    /// only the consumer writes `read`.
    private let written = Atomic<Int>(0)
    private let read = Atomic<Int>(0)
    /// Audio was lost: the ring overflowed or a chunk could not be made.
    private let failed = Atomic<Bool>(false)
    private let mode = Atomic<Int>(Mode.running.rawValue)
    /// The first cycle's timestamp; set before `written` first moves.
    private let firstHostTime = Atomic<UInt64>(0)
    private let firstSampleTime = Atomic<Int64>(0)
    private let wake = DispatchSemaphore(value: 0)
    private let done = DispatchSemaphore(value: 0)
    private let deliver: Deliver
    private let lost: (Error) -> Void
    private var finished = false

    /// `format` must be deinterleaved Float32, as an input node's output is.
    init(format: AVAudioFormat, deliver: @escaping Deliver, lost: @escaping (Error) -> Void) throws {
        guard format.commonFormat == .pcmFormatFloat32, !format.isInterleaved, format.channelCount > 0,
              format.sampleRate > 0 else {
            throw VoiceInputError.invalidAudioFormat("Microphone input is not deinterleaved Float32")
        }
        let channels = Int(format.channelCount)
        let chunkFrames = max(1, Int(format.sampleRate * Self.chunkSeconds))
        self.chunkFrames = chunkFrames
        let capacity = min(
            Int(format.sampleRate * Self.ringSeconds),
            max(Self.ringSampleLimit / channels, Self.minimumRingChunks * chunkFrames)
        )
        self.capacity = capacity
        self.format = format
        // Every frame is written before it is read, so the ring needs no initial value.
        ring = (0..<channels).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: capacity) }
        self.deliver = deliver
        self.lost = lost
        let thread = Thread { [self] in consume() }
        thread.name = "Dictation microphone"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    deinit {
        for channel in ring { channel.deallocate() }
    }

    /// Host time the first frame was captured, or nil before any arrived.
    var firstCaptureHostTime: UInt64? {
        let time = firstHostTime.load(ordering: .acquiring)
        return time == 0 ? nil : time
    }

    /// One I/O cycle and its timestamp, on the real-time thread.
    func receive(_ bufferList: UnsafePointer<AudioBufferList>, frames: Int, sampleTime: Double, hostTime: UInt64) {
        guard frames > 0, !failed.load(ordering: .relaxed) else { return }
        let start = written.load(ordering: .relaxed)
        guard start + frames - read.load(ordering: .acquiring) <= capacity else {
            failed.store(true, ordering: .releasing)
            wake.signal()
            return
        }
        if start == 0 {
            firstSampleTime.store(Int64(sampleTime), ordering: .relaxed)
            firstHostTime.store(max(hostTime, 1), ordering: .releasing)
        }
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferList))
        let bytes = frames * MemoryLayout<Float>.size
        for (index, channel) in ring.enumerated() {
            // A missing or short channel is never expected; it stays silent.
            let source = index < buffers.count && Int(buffers[index].mDataByteSize) >= bytes
                ? buffers[index].mData?.assumingMemoryBound(to: Float.self) : nil
            Self.copy(frames, from: source, into: channel, at: start % capacity, capacity: capacity)
        }
        written.store(start + frames, ordering: .releasing)
        wake.signal()
    }

    /// Stops the consumer and waits for it; call once the engine no longer calls `receive`.
    /// `drain` hands the feed everything the ring holds first.
    func finish(drain: Bool) {
        guard !finished else { return }
        finished = true
        mode.store((drain ? Mode.drain : Mode.discard).rawValue, ordering: .releasing)
        wake.signal()
        done.wait()
    }

    private func consume() {
        var heardSound = false
        var scanned = 0
        var reportedLoss = false
        loop: while true {
            wake.wait()
            let mode = Mode(rawValue: mode.load(ordering: .acquiring)) ?? .discard
            if mode == .discard { break }
            if failed.load(ordering: .acquiring) {
                if !reportedLoss {
                    reportedLoss = true
                    lost(VoiceInputError.captureBufferOverflow)
                }
                if mode == .drain { break }
                continue
            }
            let end = written.load(ordering: .acquiring)
            var position = read.load(ordering: .relaxed)
            // An input's first cycles can be digital silence while it warms up (HFP, engine
            // start), so until sound arrives the take keeps whole chunks, as the tap did.
            // The audio with the first sound goes at once: from then on the take keeps
            // what the mic hears.
            let firstSound = !heardSound && hasSound(from: max(position, scanned), to: end)
            heardSound = heardSound || firstSound
            scanned = end
            while end > position, firstSound || end - position >= chunkFrames || mode == .drain {
                let count = min(end - position, chunkFrames)
                guard let chunk = makeChunk(count, from: position) else {
                    reportedLoss = true
                    failed.store(true, ordering: .releasing)
                    lost(VoiceInputError.audioConverterFailed("Cannot allocate microphone input chunk"))
                    if mode == .drain { break loop }
                    continue loop
                }
                deliver(chunk, time(at: position))
                position += count
                read.store(position, ordering: .releasing)
            }
            if mode == .drain { break }
        }
        done.signal()
    }

    /// Whether any channel holds a non-zero sample in `[from, to)`.
    private func hasSound(from: Int, to: Int) -> Bool {
        guard to > from else { return false }
        let offset = from % capacity
        let first = min(to - from, capacity - offset)
        for channel in ring {
            var peak: Float = 0
            vDSP_maxmgv(channel + offset, 1, &peak, vDSP_Length(first))
            if peak > 0 { return true }
            if first < to - from {
                vDSP_maxmgv(channel, 1, &peak, vDSP_Length(to - from - first))
                if peak > 0 { return true }
            }
        }
        return false
    }

    /// A buffer of its own for each chunk: a converter may keep reading its input buffer
    /// until its next call (`AudioConverter.h`), so a delivered chunk is never reused.
    private func makeChunk(_ count: Int, from position: Int) -> AVAudioPCMBuffer? {
        guard let chunk = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let channels = chunk.floatChannelData else { return nil }
        let offset = position % capacity
        let first = min(count, capacity - offset)
        for (index, source) in ring.enumerated() {
            channels[index].update(from: source + offset, count: first)
            if first < count { (channels[index] + first).update(from: source, count: count - first) }
        }
        chunk.frameLength = AVAudioFrameCount(count)
        return chunk
    }

    /// The capture time of frame `position`, counted on from the first cycle's timestamp.
    private func time(at position: Int) -> AVAudioTime {
        let elapsed = AVAudioTime.hostTime(forSeconds: Double(position) / format.sampleRate)
        return AVAudioTime(
            hostTime: firstHostTime.load(ordering: .relaxed) + elapsed,
            sampleTime: firstSampleTime.load(ordering: .relaxed) + AVAudioFramePosition(position),
            atRate: format.sampleRate
        )
    }

    private static func copy(
        _ frames: Int,
        from source: UnsafePointer<Float>?,
        into ring: UnsafeMutablePointer<Float>,
        at offset: Int,
        capacity: Int
    ) {
        let first = min(frames, capacity - offset)
        guard let source else {
            (ring + offset).update(repeating: 0, count: first)
            if first < frames { ring.update(repeating: 0, count: frames - first) }
            return
        }
        (ring + offset).update(from: source, count: first)
        if first < frames { ring.update(from: source + first, count: frames - first) }
    }
}
