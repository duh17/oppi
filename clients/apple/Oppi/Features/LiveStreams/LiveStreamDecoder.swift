import CoreMedia
import Foundation

/// Turns the lane's frames into `CMSampleBuffer`s an `AVSampleBufferDisplayLayer` decodes in
/// hardware (`protocol/live-streams.json`).
///
/// A configuration frame carries the publisher's decoder configuration record (`avcC` for H.264,
/// `hvcC` for HEVC); its parameter sets make the format description. An access unit is NAL units
/// with the record's length prefix. A keyframe that carries parameter sets of its own (a producer
/// that changed size mid-stream without a new record, such as a rotated simulator) replaces the
/// format with them. Only picture NAL units go into a sample, each with a 4-byte length; the
/// copy into the block buffer is the one copy a frame takes.
///
/// Frames wait for a keyframe after a reset, a new format, or a frame that could not be built,
/// because a P-frame without its chain does not decode.
@MainActor
final class LiveStreamDecoder {
    private(set) var format: CMVideoFormatDescription?
    private var codec: LiveStreamCodec?
    private var lengthSize = 4
    /// The parameter sets `format` was made from, to tell an in-band change.
    private var parameterSets: [Data] = []
    private var waitingForKeyframe = true

    /// The picture's size as the stream describes it; nil before a format.
    var dimensions: CGSize? {
        guard let format else { return nil }
        let size = CMVideoFormatDescriptionGetPresentationDimensions(format, usePixelAspectRatio: true, useCleanAperture: true)
        return size.width > 0 && size.height > 0 ? size : nil
    }

    /// Forget the chain: the next frame shown is a keyframe.
    func reset() {
        waitingForKeyframe = true
    }

    /// A configuration frame. False when the record cannot make a format.
    @discardableResult
    func configure(codec: LiveStreamCodec, record: Data) -> Bool {
        guard let parsed = Self.parseRecord(record, codec: codec),
              let format = Self.makeFormat(codec: codec, parameterSets: parsed.parameterSets) else { return false }
        self.codec = codec
        self.format = format
        lengthSize = parsed.lengthSize
        parameterSets = parsed.parameterSets
        waitingForKeyframe = true
        return true
    }

    /// A sample for one access unit, or nil while waiting for a keyframe or for a frame that
    /// cannot be shown (which waits for the next keyframe). `timed`: it shows at its time on the
    /// stream's clock, beside its sound (`LiveStreamPlayout`); otherwise as soon as it decodes.
    func sampleBuffer(header: LiveStreamFrameHeader, payload: Data, timed: Bool = false) -> CMSampleBuffer? {
        guard case .video(let frameCodec) = header.track, frameCodec == codec, var format else { return nil }
        if waitingForKeyframe, !header.keyframe { return nil }
        guard let units = Self.units(in: payload, lengthSize: lengthSize) else {
            waitingForKeyframe = true
            return nil
        }
        if header.keyframe {
            let inBand = units.filter { Self.isParameterSet($0.type, codec: frameCodec) }.map { Data(payload[$0.range]) }
            if !inBand.isEmpty, inBand != parameterSets,
               let replaced = Self.makeFormat(codec: frameCodec, parameterSets: inBand) {
                format = replaced
                self.format = replaced
                parameterSets = inBand
            }
        }
        let pictures = units.filter { Self.isPicture($0.type, codec: frameCodec) }
        guard !pictures.isEmpty,
              let sample = Self.makeSample(payload: payload, units: pictures, format: format, header: header, timed: timed) else {
            waitingForKeyframe = true
            return nil
        }
        waitingForKeyframe = false
        return sample
    }

    // MARK: Records

    struct Record: Equatable {
        var lengthSize: Int
        /// H.264: every SPS, then every PPS. HEVC: VPS, SPS, PPS, in the order the
        /// format description wants them.
        var parameterSets: [Data]
    }

    /// The parameter sets and NAL length size of an `avcC` or `hvcC` record.
    static func parseRecord(_ record: Data, codec: LiveStreamCodec) -> Record? {
        let bytes = [UInt8](record)
        var offset = 0
        func u8() -> UInt8? {
            guard offset < bytes.count else { return nil }
            defer { offset += 1 }
            return bytes[offset]
        }
        func u16() -> Int? {
            guard offset + 2 <= bytes.count else { return nil }
            defer { offset += 2 }
            return Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
        }
        func unit() -> Data? {
            guard let length = u16(), length > 0, offset + length <= bytes.count else { return nil }
            defer { offset += length }
            return Data(bytes[offset ..< offset + length])
        }
        guard bytes.first == 1 else { return nil }
        switch codec {
        case .h264:
            guard bytes.count >= 7 else { return nil }
            let lengthSize = Int(bytes[4] & 0x03) + 1
            offset = 5
            var sets: [Data] = []
            guard let spsCount = u8() else { return nil }
            for _ in 0 ..< Int(spsCount & 0x1f) {
                guard let sps = unit() else { return nil }
                sets.append(sps)
            }
            guard let ppsCount = u8() else { return nil }
            for _ in 0 ..< Int(ppsCount) {
                guard let pps = unit() else { return nil }
                sets.append(pps)
            }
            return sets.count >= 2 ? Record(lengthSize: lengthSize, parameterSets: sets) : nil
        case .hevc:
            guard bytes.count >= 23 else { return nil }
            let lengthSize = Int(bytes[21] & 0x03) + 1
            offset = 22
            guard let arrays = u8() else { return nil }
            var byType: [UInt8: [Data]] = [:]
            for _ in 0 ..< Int(arrays) {
                guard let kind = u8(), let count = u16() else { return nil }
                for _ in 0 ..< count {
                    guard let nal = unit() else { return nil }
                    byType[kind & 0x3f, default: []].append(nal)
                }
            }
            let sets = (byType[32] ?? []) + (byType[33] ?? []) + (byType[34] ?? [])
            return byType[32] != nil && byType[33] != nil && byType[34] != nil
                ? Record(lengthSize: lengthSize, parameterSets: sets) : nil
        }
    }

    private static func makeFormat(codec: LiveStreamCodec, parameterSets: [Data]) -> CMVideoFormatDescription? {
        var format: CMFormatDescription?
        let joined = parameterSets.reduce(into: Data()) { $0.append($1) }
        let status = joined.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return kCMFormatDescriptionError_InvalidParameter }
            var pointers: [UnsafePointer<UInt8>] = []
            var cursor = 0
            for set in parameterSets {
                pointers.append(base + cursor)
                cursor += set.count
            }
            let sizes = parameterSets.map(\.count)
            return pointers.withUnsafeBufferPointer { pointerBuffer in
                sizes.withUnsafeBufferPointer { sizeBuffer in
                    guard let pointerBase = pointerBuffer.baseAddress, let sizeBase = sizeBuffer.baseAddress else {
                        return kCMFormatDescriptionError_InvalidParameter
                    }
                    switch codec {
                    case .h264:
                        return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: parameterSets.count,
                            parameterSetPointers: pointerBase,
                            parameterSetSizes: sizeBase,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &format
                        )
                    case .hevc:
                        return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: parameterSets.count,
                            parameterSetPointers: pointerBase,
                            parameterSetSizes: sizeBase,
                            nalUnitHeaderLength: 4,
                            extensions: nil,
                            formatDescriptionOut: &format
                        )
                    }
                }
            }
        }
        return status == noErr ? format : nil
    }

    // MARK: Access units

    struct Unit: Equatable {
        var type: UInt8
        /// The NAL unit without its length prefix, as indices into the payload.
        var range: Range<Data.Index>
    }

    /// The NAL units of an access unit, or nil when a length runs past the payload.
    static func units(in payload: Data, lengthSize: Int) -> [Unit]? {
        var units: [Unit] = []
        var index = payload.startIndex
        while index < payload.endIndex {
            guard payload.endIndex - index >= lengthSize else { return nil }
            var length = 0
            for byte in payload[index ..< index + lengthSize] { length = length << 8 | Int(byte) }
            let start = index + lengthSize
            guard length > 0, payload.endIndex - start >= length else { return nil }
            units.append(Unit(type: payload[start], range: start ..< start + length))
            index = start + length
        }
        return units
    }

    private static func nalType(_ header: UInt8, codec: LiveStreamCodec) -> UInt8 {
        codec == .h264 ? header & 0x1f : (header >> 1) & 0x3f
    }

    static func isPicture(_ header: UInt8, codec: LiveStreamCodec) -> Bool {
        let type = nalType(header, codec: codec)
        return codec == .h264 ? (1...5).contains(type) : type <= 31
    }

    private static func isParameterSet(_ header: UInt8, codec: LiveStreamCodec) -> Bool {
        let type = nalType(header, codec: codec)
        return codec == .h264 ? type == 7 || type == 8 : (32...34).contains(type)
    }

    private static func makeSample(
        payload: Data,
        units: [Unit],
        format: CMVideoFormatDescription,
        header: LiveStreamFrameHeader,
        timed: Bool
    ) -> CMSampleBuffer? {
        let length = units.reduce(0) { $0 + 4 + $1.range.count }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: length,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: length,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        ) == noErr, let block else { return nil }
        var destination = 0
        for unit in units {
            var prefix = UInt32(unit.range.count).bigEndian
            let copied = withUnsafeBytes(of: &prefix) { raw -> OSStatus in
                guard let base = raw.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
                return CMBlockBufferReplaceDataBytes(
                    with: base, blockBuffer: block, offsetIntoDestination: destination, dataLength: 4
                )
            }
            guard copied == noErr else { return nil }
            let status = payload[unit.range].withUnsafeBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
                return CMBlockBufferReplaceDataBytes(
                    with: base, blockBuffer: block, offsetIntoDestination: destination + 4, dataLength: raw.count
                )
            }
            guard status == noErr else { return nil }
            destination += 4 + unit.range.count
        }

        let presentation = Int64(header.dts) + Int64(header.cts)
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: presentation, timescale: 1000),
            decodeTimeStamp: CMTime(value: Int64(header.dts), timescale: 1000)
        )
        var size = length
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sample
        ) == noErr, let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            func set(_ key: CFString, _ value: CFBoolean) {
                CFDictionarySetValue(dictionary, Unmanaged.passUnretained(key).toOpaque(), Unmanaged.passUnretained(value).toOpaque())
            }
            // Live without sound: show each frame as it decodes, not at its timestamp. With sound,
            // the stream's clock shows it at its time, beside the audio it goes with.
            if !timed { set(kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue) }
            // Without these the decoder takes a P-frame for a sync sample and fails it.
            set(kCMSampleAttachmentKey_DependsOnOthers, header.keyframe ? kCFBooleanFalse : kCFBooleanTrue)
            if !header.keyframe { set(kCMSampleAttachmentKey_NotSync, kCFBooleanTrue) }
        }
        return sample
    }
}
