import AudioToolbox
import AVFoundation
import CoreMedia
import OSLog

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "LiveStream")

/// Turns the lane's AAC (`protocol/live-streams.json`) into compressed `CMSampleBuffer`s an
/// `AVSampleBufferAudioRenderer` decodes: the AudioSpecificConfig makes the format, wrapped as
/// the ES descriptor Core Audio takes for AAC's magic cookie, and each raw frame is one packet.
///
/// The publisher's clock is in milliseconds, so a frame's time is off by up to half of one from
/// where the last frame ended. A frame that lands within half a frame of that end is placed
/// exactly there, in samples, so the renderer plays the frames back to back; one further off is
/// a gap or an overlap the publisher made (a dropped frame, a new publish), and starts again at
/// its own time.
@MainActor
final class LiveStreamAudioDecoder {
    /// What an AudioSpecificConfig says (ISO 14496-3 1.6.2.1).
    struct Config: Equatable {
        var objectType: Int
        var sampleRate: Int
        var channels: Int
        /// PCM frames each AAC frame holds at `sampleRate`: 1024, or 960.
        var framesPerPacket: Int
    }

    private(set) var format: CMAudioFormatDescription?
    private(set) var config: Config?
    /// Where the last frame ended, in samples at the stream's rate.
    private var next: CMTime?

    /// A configuration frame. False when the record makes no format.
    @discardableResult
    func configure(record: Data) -> Bool {
        guard let parsed = Self.parse(record), let format = Self.makeFormat(parsed, record: record) else {
            format = nil
            config = nil
            return false
        }
        self.format = format
        config = parsed
        next = nil
        return true
    }

    /// Forget where the last frame ended: a new publish or socket starts its own times.
    func reset() {
        next = nil
    }

    /// One AAC frame as a sample at its place on the publisher's clock; nil before a format.
    func sampleBuffer(header: LiveStreamFrameHeader, payload: Data) -> CMSampleBuffer? {
        guard let format, let config, !payload.isEmpty else { return nil }
        let rate = Int32(config.sampleRate)
        let stated = CMTime(value: Int64(header.dts) * Int64(rate) / 1000, timescale: rate)
        let halfFrame = CMTime(value: Int64(config.framesPerPacket / 2), timescale: rate)
        var time = stated
        if let next, CMTimeAbsoluteValue(stated - next) <= halfFrame { time = next }
        next = time + CMTime(value: Int64(config.framesPerPacket), timescale: rate)

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: payload.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: payload.count,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        ) == noErr, let block else { return nil }
        let copied = payload.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: raw.count)
        }
        guard copied == noErr else { return nil }
        var packet = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(payload.count))
        var sample: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: 1,
            presentationTimeStamp: time,
            packetDescriptions: &packet,
            sampleBufferOut: &sample
        ) == noErr else { return nil }
        return sample
    }

    // MARK: Configuration

    private static let sampleRates = [96_000, 88_200, 64_000, 48_000, 44_100, 32_000, 24_000, 22_050, 16_000, 12_000, 11_025, 8_000, 7_350]
    /// Channels by channel configuration 1–7; 0 (a program config element) is not read.
    private static let channelCounts = [0, 1, 2, 3, 4, 5, 6, 8]

    static func parse(_ record: Data) -> Config? {
        var reader = BitReader(bytes: [UInt8](record))
        func objectType() -> Int? {
            guard let type = reader.read(5) else { return nil }
            guard type == 31 else { return type }
            return reader.read(6).map { 32 + $0 }
        }
        func sampleRate() -> Int? {
            guard let index = reader.read(4) else { return nil }
            if index == 15 { return reader.read(24) }
            return index < sampleRates.count ? sampleRates[index] : nil
        }
        guard var type = objectType(), let rate = sampleRate(), let channelConfig = reader.read(4),
              (1 ..< channelCounts.count).contains(channelConfig) else { return nil }
        // HE-AAC signalled ahead of its core (SBR, and PS with it): the SBR rate, then the core's
        // object type. `rate` is the core's, which the publisher's frames count in.
        if type == 5 || type == 29 {
            guard sampleRate() != nil, let core = objectType() else { return nil }
            type = core
        }
        // The core's GASpecificConfig opens with the frame length flag.
        let shortFrames = reader.read(1) == 1
        return Config(objectType: type, sampleRate: rate, channels: channelCounts[channelConfig], framesPerPacket: shortFrames ? 960 : 1024)
    }

    /// The AAC format at the core's rate; the decoder finds SBR from the record in the cookie.
    private static func makeFormat(_ config: Config, record: Data) -> CMAudioFormatDescription? {
        var description = AudioStreamBasicDescription(
            mSampleRate: Float64(config.sampleRate),
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(config.framesPerPacket),
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(config.channels),
            mBitsPerChannel: 0,
            mReserved: 0
        )
        let cookie = elementaryStreamDescriptor(record)
        var format: CMAudioFormatDescription?
        let status = cookie.withUnsafeBytes { raw in
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &description,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: raw.count,
                magicCookie: raw.baseAddress,
                extensions: nil,
                formatDescriptionOut: &format
            )
        }
        return status == noErr ? format : nil
    }

    /// The ES descriptor (ISO 14496-1 7.2.6.5) an MP4 `esds` box holds, which Core Audio takes as
    /// AAC's magic cookie: an audio stream (object type 0x40) whose decoder-specific info is the
    /// AudioSpecificConfig.
    static func elementaryStreamDescriptor(_ record: Data) -> Data {
        func descriptor(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
            // A size in four 7-bit groups, as encoders write it, fits up to 2^28 bytes.
            let size = body.count
            return [tag, UInt8(0x80 | (size >> 21) & 0x7f), UInt8(0x80 | (size >> 14) & 0x7f), UInt8(0x80 | (size >> 7) & 0x7f), UInt8(size & 0x7f)] + body
        }
        let specific = descriptor(0x05, [UInt8](record))
        // MPEG-4 audio, an audio stream, then buffer size and max and average bitrate unknown.
        let decoderConfig = descriptor(0x04, [0x40, 0x15] + [UInt8](repeating: 0, count: 11) + specific)
        let slConfig = descriptor(0x06, [0x02])
        return Data(descriptor(0x03, [0x00, 0x00, 0x00] + decoderConfig + slConfig))
    }

    private struct BitReader {
        let bytes: [UInt8]
        var position = 0

        mutating func read(_ count: Int) -> Int? {
            guard position + count <= bytes.count * 8 else { return nil }
            var value = 0
            for _ in 0 ..< count {
                let bit = Int(bytes[position / 8] >> (7 - UInt8(position % 8))) & 1
                value = value << 1 | bit
                position += 1
            }
            return value
        }
    }
}

/// Where the shared clock of a stream with audio stands against what arrives: the picture and the
/// sound play each frame at its own time on it, so they stay together, and the clock runs just
/// far enough behind the frames to absorb the network's unevenness: an adaptive jitter buffer.
///
/// The buffer is the lead: how far ahead of the clock a frame arrives. What matters is the least
/// lead over the last second, the frame that came latest, and the clock steers that to `margin`,
/// so the median delay settles at the network's (and the publisher's) unevenness plus the margin.
/// Sound counts when it arrives (it is what must not be late); without it, the picture does, by
/// decode time, so a publisher's reordered frames do not move the clock.
///
/// - The first frame of a socket or publish starts the clock `startLead` before its time.
/// - A second whose least lead is off the margin by more than `band` speeds the clock to
///   `catchUpRate` or slows it to `slowDownRate`, until a second ends within `settleBand`: no
///   jump, so the sound plays on, time-stretched.
/// - A frame far ahead of the margin moves the clock up to it at once: `startJumpAhead` past it
///   until the first second is measured (a joiner's cached group, which arrives at once),
///   `jumpAhead` after with no sound playing, `jumpAheadWithSound` with sound, which loses what
///   was queued (frames that piled up behind a stalled network).
/// - Sound that arrives too late to play (less than `minimumLead` ahead) moves the clock back
///   behind it, with `lateStep` more margin, up to `maximumMargin`: the network is less even
///   than the margin allowed for. A late picture shows when it decodes.
/// - Every `marginDecayAfter` of stream time with no late sound gives `marginDecayStep` of the
///   margin back, down to `baseMargin`, so one stall (a network hiccup, a publisher that fell
///   behind for a moment) does not cost delay for the rest of the stream.
struct LiveStreamPlayoutClock: Equatable {
    enum Move: Equatable {
        /// Set the clock to this time.
        case jump(CMTime)
        /// Keep the time, run at this rate.
        case rate(Float)
    }

    static let startLead = CMTime(value: 100, timescale: 1000)
    static let baseMargin = CMTime(value: 60, timescale: 1000)
    static let maximumMargin = CMTime(value: 400, timescale: 1000)
    static let lateStep = CMTime(value: 40, timescale: 1000)
    static let minimumLead = CMTime(value: 20, timescale: 1000)
    static let band = CMTime(value: 40, timescale: 1000)
    static let settleBand = CMTime(value: 10, timescale: 1000)
    static let window = CMTime(value: 1000, timescale: 1000)
    static let startJumpAhead = CMTime(value: 120, timescale: 1000)
    static let jumpAhead = CMTime(value: 300, timescale: 1000)
    static let jumpAheadWithSound = CMTime(value: 500, timescale: 1000)
    static let marginDecayAfter = CMTime(value: 20, timescale: 1)
    static let marginDecayStep = CMTime(value: 20, timescale: 1000)
    static let catchUpRate: Float = 1.06
    static let slowDownRate: Float = 0.95

    /// The least lead the clock steers to.
    private(set) var margin = baseMargin
    private(set) var running = false
    /// A first second has been measured since the start or the last jump.
    private var settled = false
    /// When sound last came late, or the margin last shrank, in stream time.
    private var marginSince: CMTime?
    private(set) var rate: Float = 1
    /// Jumps after the start and rate changes, for the playout log.
    private(set) var jumps = 0
    private(set) var rateChanges = 0
    /// The window being measured: where it started, in stream time, and its least lead for sound
    /// and for picture.
    private var windowStart: CMTime?
    private var leastSoundLead: CMTime?
    private var leastPictureLead: CMTime?

    /// A frame of `time` arrived while the clock reads `now`; `soundPlays`: the audio renderer is
    /// on the clock. What to do with the clock, if anything.
    mutating func arrival(_ time: CMTime, now: CMTime, audio: Bool, soundPlays: Bool) -> Move? {
        guard running else {
            running = true
            windowStart = time
            return .jump(time - Self.startLead)
        }
        let lead = time - now
        if audio, lead < Self.minimumLead {
            margin = CMTimeMinimum(margin + Self.lateStep, Self.maximumMargin)
            marginSince = time
            return jump(to: time - margin)
        }
        if margin > Self.baseMargin, let since = marginSince, time - since >= Self.marginDecayAfter {
            margin = CMTimeMaximum(margin - Self.marginDecayStep, Self.baseMargin)
            marginSince = time
        }
        let ahead = soundPlays ? Self.jumpAheadWithSound : settled ? Self.jumpAhead : Self.startJumpAhead
        if lead > margin + ahead {
            return jump(to: time - margin)
        }
        if audio {
            leastSoundLead = CMTimeMinimum(leastSoundLead ?? lead, lead)
        } else {
            leastPictureLead = CMTimeMinimum(leastPictureLead ?? lead, lead)
        }
        let start = windowStart ?? time
        windowStart = start
        guard time - start >= Self.window, let least = leastSoundLead ?? leastPictureLead else { return nil }
        windowStart = time
        leastSoundLead = nil
        leastPictureLead = nil
        settled = true
        let error = least - margin
        var wanted = rate
        if error > Self.band {
            wanted = Self.catchUpRate
        } else if error < CMTime.zero - Self.band {
            wanted = Self.slowDownRate
        } else if CMTimeAbsoluteValue(error) <= Self.settleBand || (rate > 1 && error < .zero) || (rate < 1 && error > .zero) {
            wanted = 1
        }
        guard wanted != rate else { return nil }
        rate = wanted
        rateChanges += 1
        return .rate(wanted)
    }

    private mutating func jump(to time: CMTime) -> Move {
        jumps += 1
        rate = 1
        settled = false
        windowStart = nil
        leastSoundLead = nil
        leastPictureLead = nil
        return .jump(time)
    }

    /// A new socket or publish: its times start over, with the base margin.
    mutating func reset() {
        self = Self()
    }
}

/// A stream's playout while its publish carries audio: one `AVSampleBufferRenderSynchronizer`
/// drives the picture's renderer and, while the viewer's sound is on, an
/// `AVSampleBufferAudioRenderer`, so each frame shows or sounds at its own time
/// (`LiveStreamPlayoutClock`). A publish without audio leaves the picture off the clock: its
/// pictures show as they decode, as they always have.
///
/// The audio renderer joins the synchronizer only while the sound plays, so a muted viewer
/// holds no audio output and leaves other apps' audio alone. Off, the clock runs on the host's.
///
/// With sound on the clock, a jump stalls it until the renderer has re-primed unless the
/// renderer is flushed first (about 100 ms on the iOS simulator; jumps every few frames kept
/// it from ever running), so a jump with sound flushes, and small corrections change the rate
/// instead, time-stretching the sound.
@MainActor
final class LiveStreamPlayout {
    private let audio = LiveStreamAudioDecoder()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let audioRenderer = AVSampleBufferAudioRenderer()
    /// The picture's renderer while it runs on the clock.
    private(set) weak var video: AVSampleBufferVideoRenderer?
    private(set) var clock = LiveStreamPlayoutClock()
    private(set) var soundOn = false
    /// Counts sound changes, so a removal that completes late does not flush newer sound.
    private var soundGeneration = 0
    private var log = PlayoutLog()

    init() {
        // Live: start at once; the clock already sits the delay behind what arrived.
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        // A rate off 1 keeps the pitch.
        audioRenderer.audioTimePitchAlgorithm = .timeDomain
        #if DEBUG
        if TestLaunchContract.silencesAudioOutput { audioRenderer.volume = 0 }
        #endif
    }

    /// The audio renderer failed this publish's audio (a format this device does not decode):
    /// the sound stays off until the next configuration.
    private(set) var audioFailed = false

    /// The publish's AudioSpecificConfig. False when it makes no format.
    func configureAudio(record: Data) -> Bool {
        audioFailed = false
        return audio.configure(record: record)
    }

    /// One AAC frame as a sample on the publisher's clock.
    func audioSample(header: LiveStreamFrameHeader, payload: Data) -> CMSampleBuffer? {
        audio.sampleBuffer(header: header, payload: payload)
    }

    /// The picture's renderer runs on this clock from now on (a publish with audio), or leaves
    /// it (nil: a publish without, or the picture went). The picture it shows stays.
    func timePicture(_ renderer: AVSampleBufferVideoRenderer?) {
        guard video !== renderer else { return }
        if let video { synchronizer.removeRenderer(video, at: synchronizer.currentTime(), completionHandler: nil) }
        video = renderer
        if let renderer { synchronizer.addRenderer(renderer) }
    }

    /// A frame arrived: `time` counts for the clock (a picture's decode time), and it plays at
    /// `presentation`. The clock starts or moves as `LiveStreamPlayoutClock` says.
    func arrived(_ time: CMTime, presentation: CMTime, audio: Bool, serverTimeMs: UInt64) {
        let now = synchronizer.currentTime()
        switch clock.arrival(time, now: now, audio: audio, soundPlays: soundOn) {
        case .jump(let set):
            if soundOn { audioRenderer.flush() }
            synchronizer.setRate(1, time: set)
        case .rate(let rate):
            synchronizer.rate = rate
        case nil:
            break
        }
        log.note(
            presentation: presentation, clock: synchronizer.currentTime(), serverTimeMs: serverTimeMs, audio: audio,
            state: {
                """
                margin \(Int(self.clock.margin.seconds * 1000)) ms, rate \(self.clock.rate), \(self.clock.jumps) jumps and \
                \(self.clock.rateChanges) rate changes, sound \(self.soundOn ? "on" : "off"), audio renderer \(self.audioRenderer.status.rawValue)
                """
            }
        )
    }

    /// Sound on: the audio renderer joins the clock and takes frames. Off: it leaves now and lets
    /// go of what it held.
    func setSound(_ on: Bool) {
        guard on != soundOn else { return }
        soundOn = on
        soundGeneration += 1
        if on {
            audioRenderer.flush()
            synchronizer.addRenderer(audioRenderer)
        } else {
            let generation = soundGeneration
            synchronizer.removeRenderer(audioRenderer, at: synchronizer.currentTime()) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.soundGeneration == generation else { return }
                    self.audioRenderer.flush()
                }
            }
        }
    }

    /// One AAC frame, while the sound is on. False once the renderer failed it.
    func enqueueAudio(_ sample: CMSampleBuffer) -> Bool {
        guard soundOn, !audioFailed else { return !audioFailed }
        audioRenderer.enqueue(sample)
        audioFailed = audioRenderer.status == .failed
        return !audioFailed
    }

    /// A new socket or publish: the clock stops and starts again at the next frame; the sound
    /// queued for the old times goes.
    func reset() {
        clock.reset()
        audio.reset()
        log = PlayoutLog()
        synchronizer.setRate(0, time: .zero)
        if soundOn { audioRenderer.flush() }
    }

    /// How far behind live the playout runs, logged every few seconds at debug level (`log
    /// stream --level debug --predicate 'category == "LiveStream"'`), for each track: when each
    /// frame will play, against when the server's relay got it, and against the publisher's own
    /// clock, placed on the wall clock by the earliest any frame reached the relay. On a
    /// simulator, which shares the server's clock, the first is the delay from the relay to the
    /// screen and speaker; the second adds the way from the publisher, less its fastest trip.
    /// Sound and picture in step have the same delay behind the publisher.
    private struct PlayoutLog {
        private var relay = (audio: [Double](), video: [Double]())
        private var publisher = (audio: [Double](), video: [Double]())
        /// The least (relay time - publisher time) seen: the publish's start on the wall clock.
        private var start: Double?
        private var since = ContinuousClock.now

        mutating func note(presentation: CMTime, clock: CMTime, serverTimeMs: UInt64, audio: Bool, state: () -> String) {
            let plays = Date().timeIntervalSince1970 * 1000 + (presentation - clock).seconds * 1000
            let published = presentation.seconds * 1000
            let start = min(self.start ?? .infinity, Double(serverTimeMs) - published)
            self.start = start
            if audio {
                relay.audio.append(plays - Double(serverTimeMs))
                publisher.audio.append(plays - (published + start))
            } else {
                relay.video.append(plays - Double(serverTimeMs))
                publisher.video.append(plays - (published + start))
            }
            guard ContinuousClock.now - since >= .seconds(5) else { return }
            since = .now
            let line = """
            Playout behind the relay: audio \(Self.summary(relay.audio)), video \(Self.summary(relay.video)); \
            behind the publisher: audio \(Self.summary(publisher.audio)), video \(Self.summary(publisher.video)); \(state())
            """
            logger.debug("\(line, privacy: .public)")
            relay = ([], [])
            publisher = ([], [])
        }

        private static func summary(_ values: [Double]) -> String {
            guard !values.isEmpty else { return "none" }
            let sorted = values.sorted()
            return "median \(Int(sorted[sorted.count / 2])) ms (\(Int(sorted[0]))–\(Int(sorted[sorted.count - 1])), \(sorted.count) frames)"
        }
    }

}
