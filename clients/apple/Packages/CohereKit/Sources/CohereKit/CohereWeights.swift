// Cohere Transcribe 2 — safetensors header reader, bfloat16 and per-row int8
// quantization math, packed model manifest types, and memory-mapped weight store.
//
// `CohereInt8RowQuantizer` computes what Yuwp's `cohere_quantize_q8` kernel does,
// after cohere-metal's `quantize_rows` (commit 03ee5b8, credited below).
//
// The memory-mapped `makeBuffer(bytesNoCopy:...)` weight-loading approach in
// `CohereWeightStore` is adapted from cohere-metal
// (https://github.com/BradleyFarquharson/cohere-metal, commit 03ee5b8):
//
//   MIT License
//
//   Copyright (c) 2026 Bradley Farquharson
//
//   Permission is hereby granted, free of charge, to any person obtaining a copy
//   of this software and associated documentation files (the "Software"), to deal
//   in the Software without restriction, including without limitation the rights
//   to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//   copies of the Software, and to permit persons to whom the Software is
//   furnished to do so, subject to the following conditions:
//
//   The above copyright notice and this permission notice shall be included in all
//   copies or substantial portions of the Software.
//
//   THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//   IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//   FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//   AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//   LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//   OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//   SOFTWARE.

import Darwin
import Foundation
import Metal

// MARK: - BFloat16 helpers

public enum CohereBFloat16 {
    @inline(__always)
    public static func toFloat(_ bits: UInt16) -> Float {
        Float(bitPattern: UInt32(bits) << 16)
    }

    /// IEEE 754 round-to-nearest-even conversion from Float32 to BFloat16.
    @inline(__always)
    public static func fromFloat(_ value: Float) -> UInt16 {
        let bits = value.bitPattern
        if (bits & 0x7FFF_FFFF) > 0x7F80_0000 {
            return UInt16((bits >> 16) | 0x0040)
        }
        let lsb = (bits >> 16) & 1
        let bias: UInt32 = 0x7FFF + lsb
        return UInt16((bits &+ bias) >> 16)
    }
}

enum CohereFloat16 {
    static func toFloat(_ bits: UInt16) -> Float {
        let sign = UInt32(bits & 0x8000) << 16
        let exp = Int((bits >> 10) & 0x1F)
        let frac = UInt32(bits & 0x03FF)
        if exp == 0 {
            if frac == 0 { return Float(bitPattern: sign) }
            var f = frac
            var e = -14
            while (f & 0x0400) == 0 {
                f <<= 1
                e -= 1
            }
            f &= 0x03FF
            let outExp = UInt32(e + 127) << 23
            return Float(bitPattern: sign | outExp | (f << 13))
        }
        if exp == 31 {
            return Float(bitPattern: sign | 0x7F80_0000 | (frac << 13))
        }
        let outExp = UInt32(exp - 15 + 127) << 23
        return Float(bitPattern: sign | outExp | (frac << 13))
    }
}

// MARK: - Safetensors reader (streaming)

public struct SafetensorsTensorInfo: Sendable, Equatable {
    public let name: String
    public let dtype: String
    public let shape: [Int]
    public let fileIndex: Int
    public let fileOffset: UInt64
    public let byteLength: Int

    public var elementCount: Int {
        shape.reduce(1, *)
    }
}

public struct SafetensorsHeader: Sendable {
    public let tensors: [String: SafetensorsTensorInfo]
    public let dataBaseOffset: UInt64

    /// Parse a single `.safetensors` file header from its opening bytes.
    public static func parse(headerData: Data, fileSize: UInt64, fileIndex: Int = 0) throws -> Self {
        guard headerData.count >= 8 else {
            throw CohereError.invalidSafetensors("file smaller than 8-byte header length")
        }
        let headerLen: UInt64 = headerData.withUnsafeBytes { raw in
            var val: UInt64 = 0
            memcpy(&val, raw.baseAddress, 8)
            return UInt64(littleEndian: val)
        }
        guard headerLen > 0, headerLen <= 128 * 1024 * 1024 else {
            throw CohereError.invalidSafetensors("unreasonable header length \(headerLen)")
        }
        let dataBase = 8 + headerLen
        guard dataBase <= fileSize else {
            throw CohereError.invalidSafetensors("header extends past EOF (\(dataBase) > \(fileSize))")
        }
        guard UInt64(headerData.count) >= dataBase else {
            throw CohereError.invalidSafetensors("header data truncated")
        }
        let jsonSlice = headerData.subdata(in: 8 ..< Int(dataBase))
        guard let root = (try? JSONSerialization.jsonObject(with: jsonSlice)) as? [String: Any] else {
            throw CohereError.invalidSafetensors("header JSON is not an object")
        }

        var tensors: [String: SafetensorsTensorInfo] = [:]
        tensors.reserveCapacity(root.count)
        for (key, value) in root {
            if key == "__metadata__" { continue }
            guard let entry = value as? [String: Any],
                  let dtype = entry["dtype"] as? String,
                  let rawShape = entry["shape"] as? [NSNumber],
                  let rawOffsets = entry["data_offsets"] as? [NSNumber],
                  rawOffsets.count == 2
            else {
                throw CohereError.invalidSafetensors("malformed tensor entry for \(key)")
            }
            let shape = rawShape.map(\.intValue)
            let start = rawOffsets[0].uint64Value
            let end = rawOffsets[1].uint64Value
            guard end >= start, dataBase + end <= fileSize else {
                throw CohereError.invalidSafetensors("out-of-bounds offsets for \(key)")
            }
            let byteLength = Int(end - start)
            if let elemSize = dtypeByteSize(dtype) {
                let expected = shape.reduce(1, *) * elemSize
                guard expected == byteLength else {
                    throw CohereError.invalidSafetensors(
                        "byte length mismatch for \(key): expected \(expected), got \(byteLength)"
                    )
                }
            }
            tensors[key] = SafetensorsTensorInfo(
                name: key,
                dtype: dtype,
                shape: shape,
                fileIndex: fileIndex,
                fileOffset: dataBase + start,
                byteLength: byteLength
            )
        }
        return Self(tensors: tensors, dataBaseOffset: dataBase)
    }

    static func dtypeByteSize(_ dtype: String) -> Int? {
        switch dtype {
        case "BF16", "F16", "I16", "U16": return 2
        case "F32", "I32", "U32": return 4
        case "F64", "I64", "U64": return 8
        case "I8", "U8", "BOOL": return 1
        default: return nil
        }
    }
}

/// Streaming reader across one or more `.safetensors` shards in a snapshot directory.
final class SafetensorsReader {
    private let fileDescriptors: [Int32]
    let tensors: [String: SafetensorsTensorInfo]
    private var usedKeys: Set<String> = []

    init(directory: URL) throws {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        )) ?? []
        let all = contents.filter { $0.pathExtension == "safetensors" }
        let modelFiles = all.filter { $0.lastPathComponent.hasPrefix("model") }
        let selected = (modelFiles.isEmpty ? all : modelFiles).sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !selected.isEmpty else {
            throw CohereError.missingFile(directory.appendingPathComponent("model.safetensors").path)
        }

        var fds: [Int32] = []
        var merged: [String: SafetensorsTensorInfo] = [:]

        do {
            for (index, url) in selected.enumerated() {
                let fd = open(url.path, O_RDONLY)
                guard fd >= 0 else {
                    throw CohereError.missingFile(url.path)
                }
                fds.append(fd)

                var st = stat()
                guard fstat(fd, &st) == 0 else {
                    throw CohereError.invalidSafetensors("fstat failed for \(url.lastPathComponent)")
                }
                let fileSize = UInt64(st.st_size)
                guard fileSize >= 8 else {
                    throw CohereError.invalidSafetensors("\(url.lastPathComponent) smaller than 8 bytes")
                }

                var lenBytes = [UInt8](repeating: 0, count: 8)
                guard Self.preadExact(fd: fd, buffer: &lenBytes, count: 8, offset: 0) else {
                    throw CohereError.invalidSafetensors("failed to read header length from \(url.lastPathComponent)")
                }
                let headerLen = lenBytes.withUnsafeBytes { raw -> UInt64 in
                    var val: UInt64 = 0
                    memcpy(&val, raw.baseAddress, 8)
                    return UInt64(littleEndian: val)
                }
                guard headerLen > 0, headerLen <= 128 * 1024 * 1024, 8 + headerLen <= fileSize else {
                    throw CohereError.invalidSafetensors("invalid header length \(headerLen) in \(url.lastPathComponent)")
                }

                let totalHeaderBytes = Int(8 + headerLen)
                var fullHeader = Data(count: totalHeaderBytes)
                let headerOK = fullHeader.withUnsafeMutableBytes { buf -> Bool in
                    guard let base = buf.baseAddress else { return false }
                    return Self.preadExact(fd: fd, buffer: base, count: totalHeaderBytes, offset: 0)
                }
                guard headerOK else {
                    throw CohereError.invalidSafetensors("short read on header of \(url.lastPathComponent)")
                }
                let parsed = try SafetensorsHeader.parse(headerData: fullHeader, fileSize: fileSize, fileIndex: index)
                for (k, v) in parsed.tensors {
                    merged[k] = v
                }
            }
        } catch {
            for fd in fds { close(fd) }
            throw error
        }

        self.fileDescriptors = fds
        self.tensors = merged
    }

    deinit {
        for fd in fileDescriptors {
            close(fd)
        }
    }

    func info(_ key: String) throws -> SafetensorsTensorInfo {
        guard let tensor = tensors[key] else {
            throw CohereError.missingWeight(key)
        }
        usedKeys.insert(key)
        return tensor
    }

    func optionalInfo(_ key: String) -> SafetensorsTensorInfo? {
        guard let tensor = tensors[key] else { return nil }
        usedKeys.insert(key)
        return tensor
    }

    func readRawBytes(_ info: SafetensorsTensorInfo) throws -> Data {
        let fd = fileDescriptors[info.fileIndex]
        var data = Data(count: info.byteLength)
        let ok = data.withUnsafeMutableBytes { buf -> Bool in
            guard let base = buf.baseAddress else { return info.byteLength == 0 }
            return Self.preadExact(fd: fd, buffer: base, count: info.byteLength, offset: off_t(info.fileOffset))
        }
        guard ok else {
            throw CohereError.invalidSafetensors("short read on tensor \(info.name)")
        }
        return data
    }

    /// Read a tensor and return its values as `[UInt16]` BFloat16 bits (converting from F16/F32 if needed).
    func readBF16(_ key: String) throws -> (bits: [UInt16], shape: [Int]) {
        let tensor = try info(key)
        return (try readBF16(tensor), tensor.shape)
    }

    func readBF16(_ tensor: SafetensorsTensorInfo) throws -> [UInt16] {
        let raw = try readRawBytes(tensor)
        let count = tensor.elementCount
        switch tensor.dtype {
        case "BF16":
            var out = [UInt16](repeating: 0, count: count)
            raw.withUnsafeBytes { src in
                out.withUnsafeMutableBytes { dst in
                    if let s = src.baseAddress, let d = dst.baseAddress {
                        memcpy(d, s, count * 2)
                    }
                }
            }
            return out
        case "F32":
            var out = [UInt16](repeating: 0, count: count)
            raw.withUnsafeBytes { src in
                let floats = src.bindMemory(to: Float.self)
                for i in 0 ..< count {
                    out[i] = CohereBFloat16.fromFloat(floats[i])
                }
            }
            return out
        case "F16":
            var out = [UInt16](repeating: 0, count: count)
            raw.withUnsafeBytes { src in
                let halves = src.bindMemory(to: UInt16.self)
                for i in 0 ..< count {
                    out[i] = CohereBFloat16.fromFloat(CohereFloat16.toFloat(halves[i]))
                }
            }
            return out
        default:
            throw CohereError.unsupportedWeightType(key: tensor.name, type: tensor.dtype)
        }
    }

    func readFloat32(_ key: String) throws -> (values: [Float], shape: [Int]) {
        let tensor = try info(key)
        let raw = try readRawBytes(tensor)
        let count = tensor.elementCount
        switch tensor.dtype {
        case "BF16":
            var out = [Float](repeating: 0, count: count)
            raw.withUnsafeBytes { src in
                let bf = src.bindMemory(to: UInt16.self)
                for i in 0 ..< count {
                    out[i] = CohereBFloat16.toFloat(bf[i])
                }
            }
            return (out, tensor.shape)
        case "F32":
            var out = [Float](repeating: 0, count: count)
            raw.withUnsafeBytes { src in
                out.withUnsafeMutableBytes { dst in
                    if let s = src.baseAddress, let d = dst.baseAddress {
                        memcpy(d, s, count * 4)
                    }
                }
            }
            return (out, tensor.shape)
        case "F16":
            var out = [Float](repeating: 0, count: count)
            raw.withUnsafeBytes { src in
                let halves = src.bindMemory(to: UInt16.self)
                for i in 0 ..< count {
                    out[i] = CohereFloat16.toFloat(halves[i])
                }
            }
            return (out, tensor.shape)
        default:
            throw CohereError.unsupportedWeightType(key: tensor.name, type: tensor.dtype)
        }
    }

    /// Validate that every tensor except `aux_ctc.*`, `preprocessor.featurizer.*`,
    /// and `*.num_batches_tracked` was consumed.
    func validateUnused() throws {
        let leftovers = tensors.keys.filter { key in
            if usedKeys.contains(key) { return false }
            if key.hasPrefix("aux_ctc.") { return false }
            if key.hasPrefix("preprocessor.featurizer.") { return false }
            if key.hasSuffix(".num_batches_tracked") { return false }
            return true
        }
        guard leftovers.isEmpty else {
            throw CohereError.unusedWeights(leftovers)
        }
    }

    static func preadExact(fd: Int32, buffer: UnsafeMutableRawPointer, count: Int, offset: off_t) -> Bool {
        var total = 0
        while total < count {
            let n = pread(fd, buffer.advanced(by: total), count - total, offset + off_t(total))
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                return false
            }
            total += n
        }
        return true
    }
}

// MARK: - Per-row symmetric int8 quantization

/// The decoder's 8-bit weights: per-row symmetric int8 with one float32 scale per
/// row, as Yuwp's `cohere_quantize_q8` (cohere-metal's `quantize_rows`) computes them
/// on the GPU: `scale = max|w| / 127`, `q = clamp(rint(w * (127 / max|w|)), -127, 127)`.
public enum CohereInt8RowQuantizer {
    public struct QuantizedResult {
        /// Row-major int8 weights (`rows * cols`).
        public let wq: [Int8]
        /// One float32 scale per row.
        public let scales: [Float]
    }

    /// Quantizes one row of float32 weights into `q`, returning the row's scale.
    @inline(__always)
    static func quantizeRow(_ row: UnsafeBufferPointer<Float>, into q: UnsafeMutableBufferPointer<Int8>) -> Float {
        var maxAbs: Float = 0
        for v in row {
            maxAbs = max(maxAbs, abs(v))
        }
        let inv: Float = maxAbs > 0 ? 127 / maxAbs : 0
        for i in 0 ..< row.count {
            let r = (row[i] * inv).rounded(.toNearestOrEven)
            q[i] = Int8(min(127, max(-127, r)))
        }
        return maxAbs / 127
    }

    /// Quantizes a row-major `(rows, cols)` bfloat16 matrix.
    public static func quantize(bf16Weights: [UInt16], rows: Int, cols: Int) -> QuantizedResult {
        precondition(bf16Weights.count == rows * cols)
        var wq = [Int8](repeating: 0, count: rows * cols)
        var scales = [Float](repeating: 0, count: rows)
        var rowValues = [Float](repeating: 0, count: cols)
        bf16Weights.withUnsafeBufferPointer { src in
            wq.withUnsafeMutableBufferPointer { dst in
                rowValues.withUnsafeMutableBufferPointer { values in
                    for r in 0 ..< rows {
                        let base = r * cols
                        for c in 0 ..< cols {
                            values[c] = CohereBFloat16.toFloat(src[base + c])
                        }
                        scales[r] = quantizeRow(
                            UnsafeBufferPointer(values),
                            into: UnsafeMutableBufferPointer(rebasing: dst[base ..< base + cols])
                        )
                    }
                }
            }
        }
        return QuantizedResult(wq: wq, scales: scales)
    }
}

// MARK: - Packed model manifest

struct CoherePackedManifest: Codable, Sendable {
    /// 3: per-row symmetric int8 encoder block and decoder matrices (`.wq` i8 + `.scales` f32)
    /// and the stacked cross-attention key norm `dec.cross_k_norm`.
    static let currentVersion = 3

    struct TensorEntry: Codable, Sendable {
        let name: String
        let dtype: String // "bf16", "f32", "i8"
        let shape: [Int]
        let offset: UInt64
        let length: Int
    }

    let version: Int
    let format: CohereModelFormat
    let totalWeightBytes: UInt64
    let tensors: [TensorEntry]
    let timingTensors: [TensorEntry]?
}

// MARK: - Loaded GPU tensor view & multi-buffer weight store

struct CohereBufferSlice: @unchecked Sendable {
    let buffer: MTLBuffer
    let offset: Int
    let length: Int
    let shape: [Int]
}

/// A per-row symmetric int8 matrix: `wq` `(rows, cols)` int8 and `scales` `(rows)` float32.
struct CohereQuantizedMatrix: @unchecked Sendable {
    let rows: Int
    let cols: Int
    let wq: CohereBufferSlice
    let scales: CohereBufferSlice
}

/// Owns a read-only `mmap` of `weights.bin` and its open file descriptor, calling
/// `munmap` and then `close` only once every `MTLBuffer` wrapping a subrange of the
/// mapping has been released by CPU and GPU. Keeping the descriptor open preserves
/// paging access under iOS Class B data protection (`NSFileProtectionCompleteUnlessOpen`).
private final class CohereMappedWeightsRegion: @unchecked Sendable {
    let fileDescriptor: Int32
    let baseAddress: UnsafeMutableRawPointer
    let mappedLength: Int

    init(fileDescriptor: Int32, baseAddress: UnsafeMutableRawPointer, mappedLength: Int) {
        self.fileDescriptor = fileDescriptor
        self.baseAddress = baseAddress
        self.mappedLength = mappedLength
    }

    deinit {
        munmap(baseAddress, mappedLength)
        close(fileDescriptor)
    }
}

/// Memory-maps `weights.bin` read-only and wraps the mapping in one or more page-aligned
/// shared `MTLBuffer`s (`bytesNoCopy`) up to `device.maxBufferLength` each, keeping every
/// tensor contiguous inside a single `MTLBuffer` with its file alignment preserved.
final class CohereWeightStore: @unchecked Sendable {
    struct BufferPlan: Sendable {
        var fileStart: UInt64
        var fileEnd: UInt64
        var entries: [CoherePackedManifest.TensorEntry]

        var byteLength: Int {
            Int(fileEnd - fileStart)
        }
    }

    let buffers: [MTLBuffer]
    let slices: [String: CohereBufferSlice]
    /// Total mapped weight size (`weights.bin` rounded up to system page size),
    /// not anonymous dirty memory billed to the app's `phys_footprint`.
    let residentBytes: Int

    convenience init(
        directory: URL,
        manifest: CoherePackedManifest,
        device: MTLDevice,
        maxBufferLength: Int? = nil
    ) throws {
        try self.init(
            file: directory.appendingPathComponent("weights.bin"),
            tensors: manifest.tensors,
            device: device,
            maxBufferLength: maxBufferLength
        )
    }

    /// Maps `tensors` of `file` (`weights.bin`, or the timing heads' `timing-heads.bin`).
    init(
        file weightsURL: URL,
        tensors: [CoherePackedManifest.TensorEntry],
        device: MTLDevice,
        maxBufferLength: Int? = nil
    ) throws {
        let fd = open(weightsURL.path, O_RDONLY)
        guard fd >= 0 else {
            throw CohereError.missingFile(weightsURL.path)
        }
        var ownsFD = true
        defer {
            if ownsFD {
                close(fd)
            }
        }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw CohereError.invalidManifest("failed to stat \(weightsURL.lastPathComponent)")
        }
        let fileSize = UInt64(st.st_size)
        let pageSize = Int(getpagesize())
        let effectiveMaxBuffer = maxBufferLength ?? device.maxBufferLength

        let (mappedLength, plans) = try Self.planBuffers(
            tensors: tensors,
            fileSize: fileSize,
            pageSize: pageSize,
            maxBufferLength: effectiveMaxBuffer
        )

        let rawPtr = mmap(nil, mappedLength, PROT_READ, MAP_PRIVATE, fd, 0)
        guard let baseAddress = rawPtr, baseAddress != MAP_FAILED else {
            let reason = String(cString: strerror(errno))
            throw CohereError.invalidManifest("mmap failed for \(weightsURL.lastPathComponent) (\(mappedLength) bytes): \(reason)")
        }

        // Transfer fd ownership to the mapped region so munmap and close run only after
        // all CPU references and in-flight GPU command buffers release every buffer.
        ownsFD = false
        let region = CohereMappedWeightsRegion(
            fileDescriptor: fd,
            baseAddress: baseAddress,
            mappedLength: mappedLength
        )

        // Prefetch clean file-backed pages into the unified buffer cache during load
        // without populating CPU PTEs or dirtying memory, avoiding cold page-fault
        // stalls on the first GPU transcription.
        let maxAdviseChunk = Int64(Int32.max & ~Int32(pageSize - 1))
        var adviseOffset: off_t = 0
        var remaining = Int64(fileSize)
        while remaining > 0 {
            let chunk = Int32(min(remaining, maxAdviseChunk))
            var ra = radvisory(ra_offset: adviseOffset, ra_count: chunk)
            _ = fcntl(fd, F_RDADVISE, &ra)
            adviseOffset += off_t(chunk)
            remaining -= Int64(chunk)
        }

        var buffers: [MTLBuffer] = []
        buffers.reserveCapacity(plans.count)
        var slices: [String: CohereBufferSlice] = [:]
        slices.reserveCapacity(tensors.count)

        for plan in plans {
            let chunkOffset = Int(plan.fileStart)
            let chunkLength = plan.byteLength
            let chunkPointer = region.baseAddress.advanced(by: chunkOffset)
            guard let buffer = device.makeBuffer(
                bytesNoCopy: chunkPointer,
                length: chunkLength,
                options: .storageModeShared,
                deallocator: { _, _ in
                    withExtendedLifetime(region) {}
                }
            ) else {
                throw CohereError.bufferAllocationFailed(chunkLength)
            }
            buffers.append(buffer)
            for entry in plan.entries {
                slices[entry.name] = CohereBufferSlice(
                    buffer: buffer,
                    offset: Int(entry.offset - plan.fileStart),
                    length: entry.length,
                    shape: entry.shape
                )
            }
        }

        self.buffers = buffers
        self.slices = slices
        self.residentBytes = mappedLength
    }

    /// Computes page-aligned `MTLBuffer` ranges within a single `mmap` of `weights.bin`.
    ///
    /// - Every buffer starts and ends on a `pageSize` boundary and has length `<= maxBufferLength`.
    /// - Because `fileStart` is a multiple of `pageSize`, every tensor's relative offset
    ///   `entry.offset - plan.fileStart` preserves `entry.offset % K` for every `K` dividing `pageSize`
    ///   (including the converter's 256-byte tensor alignment).
    /// - `mappedLength` rounds `fileSize` up to `pageSize` so the tail page is valid inside the
    ///   single VM region when `fileSize` is not a page multiple.
    static func planBuffers(
        tensors: [CoherePackedManifest.TensorEntry],
        fileSize: UInt64,
        pageSize: Int,
        maxBufferLength: Int
    ) throws -> (mappedLength: Int, plans: [BufferPlan]) {
        let pageSizeU64 = UInt64(pageSize)
        let alignedMaxBuffer = (maxBufferLength / pageSize) * pageSize
        guard alignedMaxBuffer >= pageSize else {
            throw CohereError.bufferAllocationFailed(maxBufferLength)
        }
        let maxBufferU64 = UInt64(alignedMaxBuffer)

        guard fileSize > 0 else {
            throw CohereError.invalidManifest("weights.bin is empty")
        }

        let mappedLengthU64 = alignUp(fileSize, to: pageSizeU64)
        guard let mappedLength = Int(exactly: mappedLengthU64) else {
            throw CohereError.bufferAllocationFailed(Int.max)
        }

        let sorted = tensors.sorted {
            if $0.offset != $1.offset { return $0.offset < $1.offset }
            return $0.name < $1.name
        }

        var plans: [BufferPlan] = []
        for entry in sorted {
            guard entry.length > 0 else {
                throw CohereError.invalidManifest("non-positive length \(entry.length) for tensor \(entry.name)")
            }
            let lengthU64 = UInt64(entry.length)
            guard lengthU64 <= fileSize, entry.offset <= fileSize - lengthU64 else {
                throw CohereError.invalidManifest("tensor \(entry.name) extends past weights.bin EOF")
            }
            let entryEnd = entry.offset + lengthU64
            let entryPageStart = (entry.offset / pageSizeU64) * pageSizeU64
            let entryPageEnd = alignUp(entryEnd, to: pageSizeU64)

            let minSpan = entryPageEnd - entryPageStart
            guard minSpan <= maxBufferU64 else {
                let needed = Int(exactly: minSpan) ?? Int.max
                throw CohereError.bufferAllocationFailed(needed)
            }

            if var last = plans.last {
                let proposedEnd = max(last.fileEnd, entryPageEnd)
                if proposedEnd - last.fileStart <= maxBufferU64 {
                    last.fileEnd = proposedEnd
                    last.entries.append(entry)
                    plans[plans.count - 1] = last
                    continue
                }
            }

            plans.append(BufferPlan(
                fileStart: entryPageStart,
                fileEnd: entryPageEnd,
                entries: [entry]
            ))
        }

        return (mappedLength: mappedLength, plans: plans)
    }

    private static func alignUp(_ value: UInt64, to alignment: UInt64) -> UInt64 {
        let rem = value % alignment
        return rem == 0 ? value : value + (alignment - rem)
    }

    func slice(_ name: String) throws -> CohereBufferSlice {
        guard let found = slices[name] else {
            throw CohereError.missingWeight(name)
        }
        return found
    }

    func optionalSlice(_ name: String) -> CohereBufferSlice? {
        slices[name]
    }

    func quantizedMatrix(_ prefix: String) throws -> CohereQuantizedMatrix {
        let wq = try slice(prefix + ".wq")
        let scales = try slice(prefix + ".scales")
        guard wq.shape.count == 2, scales.shape == [wq.shape[0]] else {
            throw CohereError.invalidManifest("expected (rows, cols) int8 and (rows) scales for \(prefix)")
        }
        let rows = wq.shape[0]
        let cols = wq.shape[1]
        guard wq.length == rows * cols else {
            throw CohereError.invalidManifest("int8 byte length mismatch for \(prefix).wq: \(wq.length) != \(rows * cols)")
        }
        guard scales.length == rows * MemoryLayout<Float>.size else {
            throw CohereError.invalidManifest("scales byte length mismatch for \(prefix).scales: \(scales.length) != \(rows * 4)")
        }
        return CohereQuantizedMatrix(rows: rows, cols: cols, wq: wq, scales: scales)
    }
}
