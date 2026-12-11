// Cohere Transcribe 2 — safetensors header reader, bfloat16 and per-row int8
// quantization math, and packed model manifest types.

import Foundation
import Metal

// MARK: - BFloat16 helpers

enum CohereBFloat16 {
    @inline(__always)
    static func toFloat(_ bits: UInt16) -> Float {
        Float(bitPattern: UInt32(bits) << 16)
    }

    /// IEEE 754 round-to-nearest-even conversion from Float32 to BFloat16.
    @inline(__always)
    static func fromFloat(_ value: Float) -> UInt16 {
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
enum CohereInt8RowQuantizer {
    struct QuantizedResult {
        /// Row-major int8 weights (`rows * cols`).
        let wq: [Int8]
        /// One float32 scale per row.
        let scales: [Float]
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
    static func quantize(bf16Weights: [UInt16], rows: Int, cols: Int) -> QuantizedResult {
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

/// Loads `weights.bin` into one or more shared `MTLBuffer`s (<= 256 MB each) via `pread`,
/// keeping every tensor contiguous inside a single `MTLBuffer`.
final class CohereWeightStore: @unchecked Sendable {
    let buffers: [MTLBuffer]
    let slices: [String: CohereBufferSlice]
    let residentBytes: Int

    private static let maxChunkBytes = 256 * 1024 * 1024

    init(directory: URL, manifest: CoherePackedManifest, device: MTLDevice) throws {
        let weightsURL = directory.appendingPathComponent("weights.bin")
        let fd = open(weightsURL.path, O_RDONLY)
        guard fd >= 0 else {
            throw CohereError.missingFile(weightsURL.path)
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw CohereError.invalidManifest("failed to stat weights.bin")
        }
        let fileSize = UInt64(st.st_size)

        // Sort tensors by file offset and group contiguous runs into <= 256 MB Metal buffers.
        let sorted = manifest.tensors.sorted { $0.offset < $1.offset }
        struct ChunkPlan {
            var fileStart: UInt64
            var fileEnd: UInt64
            var entries: [CoherePackedManifest.TensorEntry]
        }

        var plans: [ChunkPlan] = []
        for entry in sorted {
            guard entry.offset + UInt64(entry.length) <= fileSize else {
                throw CohereError.invalidManifest("tensor \(entry.name) extends past weights.bin EOF")
            }
            let entryEnd = entry.offset + UInt64(entry.length)
            if var last = plans.last {
                let proposedSpan = entryEnd - last.fileStart
                if proposedSpan <= UInt64(Self.maxChunkBytes) {
                    last.fileEnd = max(last.fileEnd, entryEnd)
                    last.entries.append(entry)
                    plans[plans.count - 1] = last
                    continue
                }
            }
            plans.append(ChunkPlan(fileStart: entry.offset, fileEnd: entryEnd, entries: [entry]))
        }

        var buffers: [MTLBuffer] = []
        var slices: [String: CohereBufferSlice] = [:]
        slices.reserveCapacity(sorted.count)
        var totalBytes = 0

        for plan in plans {
            let span = Int(plan.fileEnd - plan.fileStart)
            let allocLength = max(span, 256)
            guard let buffer = device.makeBuffer(length: allocLength, options: .storageModeShared) else {
                throw CohereError.bufferAllocationFailed(allocLength)
            }
            let ok = SafetensorsReader.preadExact(
                fd: fd,
                buffer: buffer.contents(),
                count: span,
                offset: off_t(plan.fileStart)
            )
            guard ok else {
                throw CohereError.invalidManifest("short read loading weights.bin chunk at \(plan.fileStart)")
            }
            buffers.append(buffer)
            totalBytes += buffer.length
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
        self.residentBytes = totalBytes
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
