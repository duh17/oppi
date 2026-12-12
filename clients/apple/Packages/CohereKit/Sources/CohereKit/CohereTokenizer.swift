// Cohere Transcribe 2 — BPE tokenizer (encode + decode) & prompt builder.
//
// Yuwp tokenizes with swift-transformers' `Tokenizers` 1.4.0 (Apache-2.0,
// https://github.com/huggingface/swift-transformers); this file adapts its BPE merge
// loop and merge table (`BPETokenizer.swift`: "Copyright © 2019 Hugging Face. All
// rights reserved."), its precompiled-charsmap normalizer (`Normalizer.swift`), and
// its byte-fallback decoding (`Decoder.swift`). Chunk joining is Yuwp's
// (`CohereTranscriber.join`).
//
// Reads `tokenizer.json` and optional `processor_config.json`:
// - Encoding follows tokenizer.json's added_tokens splitting, normalizer pipeline
//   (Sequence, Precompiled SentencePiece charsmap, Replace string/regex, Strip, Prepend),
//   and BPE model (lowest-rank leftmost-first merges via min-heap, ByteFallback `<0xNN>`,
//   and `fuse_unk`).
// - Decoding follows tokenizer.json's decoder pipeline:
//   Replace("▁" -> " "), ByteFallback (<0xNN>), Fuse, Strip(content: " ", start: 1, stop: 0).
// - Special tokens are skipped when `skipSpecialTokens` is true.
// - Prompt tokens are built by direct vocab lookup from `processor_config.json`'s
//   `prompt_template` and `prompt_slots`.

import Foundation

/// String key compared and hashed by raw UTF-8 code units (no Unicode canonical equivalence),
/// matching Hugging Face `tokenizers` vocabulary and merge lookups.
private struct CohereUTF8Key: Hashable, Sendable {
    let string: String

    init(_ string: String) {
        var contiguous = string
        contiguous.makeContiguousUTF8()
        self.string = contiguous
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.string.utf8.elementsEqual(rhs.string.utf8)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(string.utf8.count)
        if string.utf8.withContiguousStorageIfAvailable({ hasher.combine(bytes: UnsafeRawBufferPointer($0)) }) == nil {
            var copy = string
            copy.makeContiguousUTF8()
            copy.utf8.withContiguousStorageIfAvailable { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
        }
    }
}

/// Pair of BPE symbols compared by raw UTF-8 code units.
private struct CohereBytePair: Hashable, Sendable {
    let left: CohereUTF8Key
    let right: CohereUTF8Key

    init(_ left: String, _ right: String) {
        self.left = CohereUTF8Key(left)
        self.right = CohereUTF8Key(right)
    }
}

/// Binary min-heap for O(N log N) BPE merge selection.
private struct CohereMinHeap<Element: Comparable> {
    private var storage: [Element] = []

    mutating func reserveCapacity(_ capacity: Int) {
        storage.reserveCapacity(capacity)
    }

    mutating func push(_ element: Element) {
        storage.append(element)
        var i = storage.count - 1
        while i > 0 {
            let parent = (i - 1) / 2
            if storage[parent] <= storage[i] { break }
            storage.swapAt(parent, i)
            i = parent
        }
    }

    mutating func pop() -> Element? {
        guard !storage.isEmpty else { return nil }
        let top = storage[0]
        let last = storage.removeLast()
        if storage.isEmpty { return top }
        storage[0] = last
        var i = 0
        let count = storage.count
        while true {
            let l = 2 * i + 1
            let r = 2 * i + 2
            var smallest = i
            if l < count, storage[l] < storage[smallest] { smallest = l }
            if r < count, storage[r] < storage[smallest] { smallest = r }
            if smallest == i { break }
            storage.swapAt(i, smallest)
            i = smallest
        }
        return top
    }
}

private struct CohereMergeCandidate: Comparable {
    let rank: Int
    let left: Int

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
        return lhs.left < rhs.left
    }
}

/// SentencePiece `precompiled_charsmap` (Darts double-array trie + NUL-terminated UTF-8 pool).
private struct CoherePrecompiledCharsmap: Sendable {
    private let trie: [UInt32]
    private let pool: [UInt8]

    init(data: Data) throws {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else {
            throw CohereError.unusableTokenizer("precompiled_charsmap missing trie size")
        }
        func readU32(_ offset: Int) -> UInt32 {
            UInt32(bytes[offset])
                | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16)
                | (UInt32(bytes[offset + 3]) << 24)
        }
        let trieBytes = Int(readU32(0))
        let unitCount = trieBytes / 4
        let poolStart = 4 + unitCount * 4
        guard unitCount > 0, poolStart <= bytes.count else {
            throw CohereError.unusableTokenizer("malformed precompiled_charsmap trie bounds")
        }
        var units: [UInt32] = []
        units.reserveCapacity(unitCount)
        for i in 0 ..< unitCount {
            units.append(readU32(4 + i * 4))
        }
        self.trie = units
        self.pool = Array(bytes[poolStart...])
    }

    /// Returns the replacement for the shortest prefix of `bytes` found in the trie,
    /// matching Hugging Face `spm_precompiled` / `tokenizers` `Precompiled::transform`.
    func transform<S: Sequence>(_ bytes: S) -> String? where S.Element == UInt8 {
        @inline(__always) func hasLeaf(_ unit: UInt32) -> Bool { ((unit >> 8) & 1) == 1 }
        @inline(__always) func leafValue(_ unit: UInt32) -> Int { Int(unit & 0x7FFF_FFFF) }
        @inline(__always) func label(_ unit: UInt32) -> UInt32 { unit & 0x8000_00FF }
        @inline(__always) func offset(_ unit: UInt32) -> Int { Int((unit >> 10) << ((unit & (1 << 9)) >> 6)) }

        var pos = offset(trie[0])
        for byte in bytes {
            if byte == 0 { break }
            pos ^= Int(byte)
            guard pos < trie.count, label(trie[pos]) == UInt32(byte) else { return nil }
            let unit = trie[pos]
            pos ^= offset(unit)
            if hasLeaf(unit) {
                guard pos < trie.count else { return nil }
                let start = leafValue(trie[pos])
                guard start <= pool.count else { return nil }
                let end = pool[start...].firstIndex(of: 0) ?? pool.count
                return String(decoding: pool[start ..< end], as: UTF8.self)
            }
        }
        return nil
    }

    func normalize(_ text: String) -> String {
        var output = ""
        output.reserveCapacity(text.utf8.count)
        for grapheme in text {
            if grapheme.utf8.count < 6, let replacement = transform(grapheme.utf8) {
                output.append(replacement)
                continue
            }
            for scalar in grapheme.unicodeScalars {
                if let replacement = transform(scalar.utf8) {
                    output.append(replacement)
                } else {
                    output.unicodeScalars.append(scalar)
                }
            }
        }
        return output
    }
}

/// Regex wrapper keeping `CohereNormalizer` cleanly `Sendable` (NSRegularExpression is immutable and thread-safe).
private struct CohereCompiledRegex: @unchecked Sendable {
    let regex: NSRegularExpression
}

/// Composable text normalizer parsed from `tokenizer.json`.
private indirect enum CohereNormalizer: Sendable {
    case sequence([Self])
    case precompiled(CoherePrecompiledCharsmap)
    case prepend(String)
    case replaceString(pattern: String, replacement: String)
    case replaceRegex(regex: CohereCompiledRegex, replacement: String)
    case strip(left: Bool, right: Bool)
    case lowercase
    case nfc
    case nfd
    case nfkc
    case nfkd

    static func parse(_ dict: [String: Any]) throws -> Self? {
        guard let type = dict["type"] as? String else { return nil }
        switch type {
        case "Sequence":
            let rawList = dict["normalizers"] as? [[String: Any]] ?? []
            let items = try rawList.compactMap { try parse($0) }
            return .sequence(items)
        case "Precompiled":
            guard let b64 = dict["precompiled_charsmap"] as? String,
                  let data = Data(base64Encoded: b64)
            else {
                throw CohereError.unusableTokenizer("invalid base64 in Precompiled normalizer")
            }
            return .precompiled(try CoherePrecompiledCharsmap(data: data))
        case "Prepend":
            return .prepend(dict["prepend"] as? String ?? "")
        case "Replace":
            let replacement = dict["content"] as? String ?? ""
            guard let pattern = dict["pattern"] as? [String: Any] else { return nil }
            if let literal = pattern["String"] as? String {
                return .replaceString(pattern: literal, replacement: replacement)
            }
            if let regexPattern = pattern["Regex"] as? String {
                // Note: ICU's `\s` matches `[\t\n\f\r\p{Z}]`, whereas Oniguruma (used by HF tokenizers)
                // also matches U+000B and U+0085. In the alignment normalizer those control characters
                // are stripped by the subsequent `\p{C}` rule instead of becoming spaces; ASR text does not emit them.
                do {
                    let regex = try NSRegularExpression(pattern: regexPattern, options: [])
                    return .replaceRegex(regex: CohereCompiledRegex(regex: regex), replacement: replacement)
                } catch {
                    throw CohereError.unusableTokenizer("invalid normalizer regex \(regexPattern): \(error.localizedDescription)")
                }
            }
            return nil
        case "Strip":
            let left = (dict["strip_left"] as? NSNumber)?.boolValue ?? true
            let right = (dict["strip_right"] as? NSNumber)?.boolValue ?? true
            return .strip(left: left, right: right)
        case "Lowercase":
            return .lowercase
        case "NFC":
            return .nfc
        case "NFD":
            return .nfd
        case "NFKC":
            return .nfkc
        case "NFKD":
            return .nfkd
        default:
            throw CohereError.unusableTokenizer("unsupported normalizer type \(type)")
        }
    }

    func normalize(_ text: String) -> String {
        switch self {
        case .sequence(let steps):
            return steps.reduce(text) { current, step in step.normalize(current) }
        case .precompiled(let map):
            return map.normalize(text)
        case .prepend(let prefix):
            return text.isEmpty ? "" : prefix + text
        case .replaceString(let pattern, let replacement):
            return text.replacingOccurrences(of: pattern, with: replacement, options: .literal)
        case .replaceRegex(let compiled, let replacement):
            let range = NSRange(text.startIndex..., in: text)
            let escapedTemplate = NSRegularExpression.escapedTemplate(for: replacement)
            return compiled.regex.stringByReplacingMatches(
                in: text, options: [], range: range, withTemplate: escapedTemplate
            )
        case .strip(let left, let right):
            var slice = text[...]
            if left {
                while let first = slice.first, first.isWhitespace {
                    slice = slice.dropFirst()
                }
            }
            if right {
                while let last = slice.last, last.isWhitespace {
                    slice = slice.dropLast()
                }
            }
            return String(slice)
        case .lowercase:
            return text.lowercased()
        case .nfc:
            return text.precomposedStringWithCanonicalMapping
        case .nfd:
            return text.decomposedStringWithCanonicalMapping
        case .nfkc:
            return text.precomposedStringWithCompatibilityMapping
        case .nfkd:
            return text.decomposedStringWithCompatibilityMapping
        }
    }
}

public struct CohereTokenizer: Sendable {
    public static let supportedLanguages: Set<String> = [
        "ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh",
    ]
    public static let noSpaceLanguages: Set<String> = ["ja", "zh"]

    private static let byteFallbackTokens: [String] = (0 ..< 256).map { String(format: "<0x%02X>", $0) }

    private static let languageNamesToCodes: [String: String] = [
        "arabic": "ar",
        "german": "de",
        "greek": "el",
        "english": "en",
        "spanish": "es",
        "french": "fr",
        "italian": "it",
        "japanese": "ja",
        "korean": "ko",
        "dutch": "nl",
        "polish": "pl",
        "portuguese": "pt",
        "vietnamese": "vi",
        "chinese": "zh",
        "mandarin": "zh",
    ]

    /// Maps a language code, BCP-47 tag (e.g. `"ja-JP"`, `"en-US"`, `"zh-CN"`), or English
    /// language name (e.g. `"Chinese"`, `"English"`) to one of the 14 supported Cohere prompt
    /// codes, or `nil` when unhinted or unsupported (including Traditional Chinese / Cantonese).
    public static func promptLanguage(_ language: String?) -> String? {
        guard let raw = language?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lower = raw.lowercased().replacingOccurrences(of: "_", with: "-")
        if let mapped = languageNamesToCodes[lower] {
            return mapped
        }
        let parts = lower.split(separator: "-").map(String.init)
        guard let code = parts.first, supportedLanguages.contains(code) else {
            return nil
        }
        if code == "zh" {
            let subtags = Set(parts.dropFirst())
            if subtags.contains("hant") || subtags.contains("yue") {
                return nil
            }
            if !subtags.contains("hans") && !subtags.isDisjoint(with: ["tw", "hk", "mo"]) {
                return nil
            }
        }
        return code
    }

    public let vocabSize: Int
    private let idToToken: [String]
    private let tokenToID: [CohereUTF8Key: Int]
    private let specialTokenIDs: Set<Int>
    private let addedTokenIDs: [CohereUTF8Key: Int]
    private let addedTokensRegex: CohereCompiledRegex?
    private let normalizer: CohereNormalizer?
    private let bpeRanks: [CohereBytePair: Int]
    private let byteFallback: Bool
    private let byteFallbackIDs: [Int]?
    private let fuseUnk: Bool
    private let ignoreMerges: Bool
    private let unkTokenID: Int?
    private let promptTemplate: [String]
    private let allowedLanguages: Set<String>
    private let autoLanguageValue: String
    private let allowedModes: Set<String>
    private let defaultMode: String

    public init(directory: URL) throws {
        let tokenizerURL = directory.appendingPathComponent("tokenizer.json")
        guard let tokenizerData = FileManager.default.contents(atPath: tokenizerURL.path) else {
            throw CohereError.missingFile(tokenizerURL.path)
        }
        let processorURL = directory.appendingPathComponent("processor_config.json")
        let processorData = FileManager.default.contents(atPath: processorURL.path)
        let tokenizerConfigURL = directory.appendingPathComponent("tokenizer_config.json")
        let tokenizerConfigData = FileManager.default.contents(atPath: tokenizerConfigURL.path)
        try self.init(
            tokenizerJSON: tokenizerData,
            processorConfigJSON: processorData,
            tokenizerConfigJSON: tokenizerConfigData
        )
    }

    public init(
        tokenizerJSON: Data,
        processorConfigJSON: Data?,
        tokenizerConfigJSON: Data? = nil
    ) throws {
        guard let root = (try? JSONSerialization.jsonObject(with: tokenizerJSON)) as? [String: Any],
              let model = root["model"] as? [String: Any],
              let vocab = model["vocab"] as? [String: Any]
        else {
            throw CohereError.unusableTokenizer("tokenizer.json missing model.vocab")
        }

        var tokenToID: [CohereUTF8Key: Int] = [:]
        tokenToID.reserveCapacity(vocab.count + 256)
        var maxID = -1

        for (token, rawID) in vocab {
            guard let id = (rawID as? NSNumber)?.intValue, id >= 0 else { continue }
            tokenToID[CohereUTF8Key(token)] = id
            if id > maxID { maxID = id }
        }

        var splitSpecialTokens = false
        if let tokenizerConfigJSON,
           let tokConfig = (try? JSONSerialization.jsonObject(with: tokenizerConfigJSON)) as? [String: Any],
           let flag = (tokConfig["split_special_tokens"] as? NSNumber)?.boolValue {
            splitSpecialTokens = flag
        }

        var specialIDs = Set<Int>()
        var addedMap: [CohereUTF8Key: Int] = [:]
        var addedEntries: [(content: String, lstrip: Bool, rstrip: Bool)] = []
        if let addedTokens = root["added_tokens"] as? [[String: Any]] {
            for entry in addedTokens {
                guard let id = (entry["id"] as? NSNumber)?.intValue,
                      id >= 0,
                      let content = entry["content"] as? String
                else { continue }
                let key = CohereUTF8Key(content)
                tokenToID[key] = id
                if id > maxID { maxID = id }
                if (entry["special"] as? NSNumber)?.boolValue == true {
                    specialIDs.insert(id)
                }
                if !splitSpecialTokens {
                    addedMap[key] = id
                    let lstrip = (entry["lstrip"] as? NSNumber)?.boolValue ?? false
                    let rstrip = (entry["rstrip"] as? NSNumber)?.boolValue ?? false
                    addedEntries.append((content: content, lstrip: lstrip, rstrip: rstrip))
                }
            }
        }

        guard maxID >= 0 else {
            throw CohereError.unusableTokenizer("tokenizer.json vocab is empty")
        }

        var idToToken = [String](repeating: "", count: maxID + 1)
        for (token, id) in tokenToID where id >= 0 && id < idToToken.count {
            idToToken[id] = token.string
        }

        let compiledAddedRegex: CohereCompiledRegex?
        if addedEntries.isEmpty {
            compiledAddedRegex = nil
        } else {
            let sortedAdded = addedEntries.sorted { $0.content.utf8.count > $1.content.utf8.count }
            let pattern = sortedAdded.map { entry -> String in
                let escaped = NSRegularExpression.escapedPattern(for: entry.content)
                let prefix = entry.lstrip ? #"\s*"# : ""
                let suffix = entry.rstrip ? #"\s*"# : ""
                guard entry.lstrip || entry.rstrip else { return "(?:\(escaped))" }
                return "\(prefix)(\(escaped))\(suffix)"
            }.joined(separator: "|")
            let regex = try NSRegularExpression(pattern: pattern, options: [])
            compiledAddedRegex = CohereCompiledRegex(regex: regex)
        }

        let normalizer: CohereNormalizer?
        if let normDict = root["normalizer"] as? [String: Any] {
            normalizer = try CohereNormalizer.parse(normDict)
        } else {
            normalizer = nil
        }

        var ranks: [CohereBytePair: Int] = [:]
        if let rawMerges = model["merges"] as? [Any] {
            ranks.reserveCapacity(rawMerges.count)
            var rank = 0
            for item in rawMerges {
                if let pair = item as? [String], pair.count == 2 {
                    ranks[CohereBytePair(pair[0], pair[1])] = rank
                    rank += 1
                } else if let line = item as? String {
                    let parts = line.unicodeScalars.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
                    if parts.count == 2 {
                        ranks[CohereBytePair(parts[0], parts[1])] = rank
                        rank += 1
                    }
                }
            }
        }

        let byteFallback = (model["byte_fallback"] as? NSNumber)?.boolValue ?? false
        let fuseUnk = (model["fuse_unk"] as? NSNumber)?.boolValue ?? false
        let ignoreMerges = (model["ignore_merges"] as? NSNumber)?.boolValue ?? false
        let unkTokenID: Int?
        if let unkStr = model["unk_token"] as? String {
            unkTokenID = tokenToID[CohereUTF8Key(unkStr)]
        } else {
            unkTokenID = nil
        }

        let byteIDs: [Int]?
        if byteFallback {
            var table: [Int] = []
            table.reserveCapacity(256)
            var allPresent = true
            for token in Self.byteFallbackTokens {
                if let id = tokenToID[CohereUTF8Key(token)] {
                    table.append(id)
                } else {
                    allPresent = false
                    break
                }
            }
            byteIDs = allPresent ? table : nil
        } else {
            byteIDs = nil
        }

        // Parse prompt_template and prompt_slots from processor_config.json when present.
        var template = [
            "▁",
            "<|startofcontext|>",
            "<|startoftranscript|>",
            "<|pnc|>",
            "<|{transcript_mode}|>",
            "<|{language}|>",
        ]
        var languages = Self.supportedLanguages
        var autoLang = "unklang"
        var modes: Set<String> = ["verbatim", "clean"]
        var defaultMode = "verbatim"

        if let processorConfigJSON,
           let proc = (try? JSONSerialization.jsonObject(with: processorConfigJSON)) as? [String: Any] {
            if let parsedTemplate = proc["prompt_template"] as? [String], !parsedTemplate.isEmpty {
                template = parsedTemplate
            }
            if let slots = proc["prompt_slots"] as? [String: Any] {
                if let langSlot = slots["language"] as? [String: Any] {
                    if let vals = langSlot["values"] as? [String], !vals.isEmpty {
                        languages = Set(vals)
                    }
                    if let auto = langSlot["auto"] as? String, !auto.isEmpty {
                        autoLang = auto
                    }
                }
                if let modeSlot = slots["transcript_mode"] as? [String: Any] {
                    if let vals = modeSlot["values"] as? [String], !vals.isEmpty {
                        modes = Set(vals)
                    }
                    if let def = modeSlot["default"] as? String, !def.isEmpty {
                        defaultMode = def
                    }
                }
            }
        }

        self.vocabSize = maxID + 1
        self.idToToken = idToToken
        self.tokenToID = tokenToID
        self.specialTokenIDs = specialIDs
        self.addedTokenIDs = addedMap
        self.addedTokensRegex = compiledAddedRegex
        self.normalizer = normalizer
        self.bpeRanks = ranks
        self.byteFallback = byteFallback
        self.byteFallbackIDs = byteIDs
        self.fuseUnk = fuseUnk
        self.ignoreMerges = ignoreMerges
        self.unkTokenID = unkTokenID
        self.promptTemplate = template
        self.allowedLanguages = languages
        self.autoLanguageValue = autoLang
        self.allowedModes = modes
        self.defaultMode = defaultMode
    }

    public func tokenID(for token: String) -> Int? {
        tokenToID[CohereUTF8Key(token)]
    }

    public func token(for id: Int) -> String? {
        guard id >= 0, id < idToToken.count else { return nil }
        return idToToken[id]
    }

    public func isSpecialToken(_ id: Int) -> Bool {
        specialTokenIDs.contains(id)
    }

    /// Encode text into BPE token IDs following `tokenizer.json`'s added-token splitting,
    /// normalizer pipeline, BPE merges, byte fallback (`<0xNN>`), and `fuse_unk`.
    public func encode(text: String) -> [Int] {
        guard !text.isEmpty else { return [] }
        let sections = splitAddedTokens(text)
        var result: [Int] = []
        result.reserveCapacity(max(8, text.utf8.count / 2))
        for section in sections {
            if let addedID = addedTokenIDs[CohereUTF8Key(section)] {
                result.append(addedID)
                continue
            }
            let normalized = normalizer?.normalize(section) ?? section
            guard !normalized.isEmpty else { continue }
            encodeNormalized(normalized, into: &result)
        }
        return result
    }

    private func splitAddedTokens(_ text: String) -> [String] {
        guard let compiled = addedTokensRegex else { return [text] }
        let nsRange = NSRange(text.startIndex..., in: text)
        let matches = compiled.regex.matches(in: text, options: [], range: nsRange)
        guard !matches.isEmpty else { return [text] }

        var sections: [String] = []
        var cursor = text.startIndex
        for match in matches {
            guard let fullRange = Range(match.range, in: text) else { continue }
            if cursor < fullRange.lowerBound {
                sections.append(String(text[cursor ..< fullRange.lowerBound]))
            }
            cursor = fullRange.upperBound
            var matchedToken: String?
            for r in stride(from: match.numberOfRanges - 1, through: 0, by: -1) {
                let capture = match.range(at: r)
                if capture.location != NSNotFound, let range = Range(capture, in: text) {
                    matchedToken = String(text[range])
                    break
                }
            }
            if let matchedToken {
                sections.append(matchedToken)
            }
        }
        if cursor < text.endIndex {
            sections.append(String(text[cursor...]))
        }
        return sections
    }

    private func encodeNormalized(_ text: String, into output: inout [Int]) {
        if ignoreMerges, let wholeID = tokenToID[CohereUTF8Key(text)] {
            output.append(wholeID)
            return
        }

        let pieces = bpe(text)
        var previousWasUnk = false
        for piece in pieces {
            if let id = tokenToID[CohereUTF8Key(piece)] {
                let isUnk = (unkTokenID != nil && id == unkTokenID)
                if !fuseUnk || !isUnk || !previousWasUnk {
                    output.append(id)
                }
                previousWasUnk = isUnk
            } else if byteFallback, let byteIDs = byteFallbackIDs {
                for byte in piece.utf8 {
                    output.append(byteIDs[Int(byte)])
                }
                previousWasUnk = false
            } else if let unkID = unkTokenID {
                if !fuseUnk || !previousWasUnk {
                    output.append(unkID)
                }
                previousWasUnk = true
            }
        }
    }

    private func bpe(_ text: String) -> [String] {
        var symbols = text.unicodeScalars.map(String.init)
        let count = symbols.count
        if count <= 1 {
            return count == 0 ? [] : symbols
        }

        var prevIndex = [Int](repeating: -1, count: count)
        var nextIndex = [Int](repeating: -1, count: count)
        var alive = [Bool](repeating: true, count: count)
        for i in 0 ..< count {
            prevIndex[i] = i - 1
            nextIndex[i] = (i == count - 1) ? -1 : i + 1
        }

        var heap = CohereMinHeap<CohereMergeCandidate>()
        heap.reserveCapacity(count)

        func enqueue(left: Int) {
            let right = nextIndex[left]
            guard right != -1, alive[left], alive[right] else { return }
            if let rank = bpeRanks[CohereBytePair(symbols[left], symbols[right])] {
                heap.push(CohereMergeCandidate(rank: rank, left: left))
            }
        }

        for i in 0 ..< (count - 1) {
            enqueue(left: i)
        }

        while let top = heap.pop() {
            let i = top.left
            guard alive[i] else { continue }
            let j = nextIndex[i]
            guard j != -1, alive[j] else { continue }
            guard let actualRank = bpeRanks[CohereBytePair(symbols[i], symbols[j])],
                  actualRank == top.rank
            else { continue }

            symbols[i] += symbols[j]
            let k = nextIndex[j]
            nextIndex[i] = k
            if k != -1 { prevIndex[k] = i }
            alive[j] = false

            if prevIndex[i] != -1 {
                enqueue(left: prevIndex[i])
            }
            enqueue(left: i)
        }

        var pieces: [String] = []
        pieces.reserveCapacity(count)
        var cursor = 0
        while cursor != -1 {
            pieces.append(symbols[cursor])
            cursor = nextIndex[cursor]
        }
        return pieces
    }

    /// Normalize a BCP-47 / ISO language string (e.g. `"en-US"`, `"ZH"`, `"ja_JP"`) into
    /// one of the checkpoint's supported 2-letter codes, or `nil` for auto-detect (`nil` / empty).
    /// Throws `CohereError.unsupportedLanguage` for any explicit unsupported language
    /// (including Traditional Chinese `zh-Hant`/`zh-TW`/`zh-HK`/`zh-MO` and Cantonese `yue`).
    public func normalizedLanguage(_ language: String?) throws -> String? {
        guard let raw = language?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lower = raw.lowercased().replacingOccurrences(of: "_", with: "-")
        let parts = lower.split(separator: "-").map(String.init)
        guard let code = parts.first, allowedLanguages.contains(code) else {
            throw CohereError.unsupportedLanguage(raw)
        }
        if code == "zh" {
            let subtags = Set(parts.dropFirst())
            if subtags.contains("hant") || subtags.contains("yue") {
                throw CohereError.unsupportedLanguage(raw)
            }
            if !subtags.contains("hans") && !subtags.isDisjoint(with: ["tw", "hk", "mo"]) {
                throw CohereError.unsupportedLanguage(raw)
            }
        }
        return code
    }

    /// Build the 6-token decoder prompt IDs for `(language, mode)`.
    /// `mode` must be `"clean"` or `"verbatim"` (or empty to use the processor default).
    public func promptTokenIDs(language: String?, mode: String) throws -> [Int] {
        let resolvedMode: String
        let trimmedMode = mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmedMode.isEmpty {
            resolvedMode = defaultMode
        } else if allowedModes.contains(trimmedMode) {
            resolvedMode = trimmedMode
        } else {
            throw CohereError.unsupportedMode(mode)
        }

        let resolvedLanguage = try normalizedLanguage(language) ?? autoLanguageValue
        var ids: [Int] = []
        ids.reserveCapacity(promptTemplate.count)
        for slot in promptTemplate {
            let expanded = slot
                .replacingOccurrences(of: "{transcript_mode}", with: resolvedMode)
                .replacingOccurrences(of: "{language}", with: resolvedLanguage)
            guard let id = tokenToID[CohereUTF8Key(expanded)] else {
                throw CohereError.unusableTokenizer("\(expanded) is not in vocabulary")
            }
            ids.append(id)
        }
        return ids
    }

    /// Validate that every prompt token (start tokens, both modes, auto language, and all 14 languages)
    /// exists in the vocabulary and matches `config.decoder.decoderStartTokenID`.
    public func validate(against config: CohereConfig) throws {
        for mode in allowedModes {
            let autoPrompt = try promptTokenIDs(language: nil, mode: mode)
            if autoPrompt.first != config.decoder.decoderStartTokenID {
                throw CohereError.unusableTokenizer(
                    "prompt start token \(autoPrompt.first ?? -1) != decoder_start_token_id \(config.decoder.decoderStartTokenID)"
                )
            }
        }
        for lang in allowedLanguages {
            _ = try promptTokenIDs(language: lang, mode: defaultMode)
        }
    }

    /// Decode token IDs to text:
    /// 1. Skip special tokens (when `skipSpecialTokens` is true).
    /// 2. Replace `"▁"` (U+2581) with `" "`.
    /// 3. ByteFallback: consecutive `<0xNN>` tokens decode together as UTF-8, each ill-formed
    ///    subsequence becoming one `U+FFFD` (as swift-transformers does). Hugging Face's
    ///    `ByteFallback` instead turns a whole run with one bad byte into `U+FFFD`s, which
    ///    erases every valid character of a long byte-fallback run.
    /// 4. Strip at most one leading `" "` (`Strip(content: " ", start: 1, stop: 0)`).
    public func decode(tokens: [Int], skipSpecialTokens: Bool = true) -> String {
        var decoded = ""
        decoded.reserveCapacity(tokens.count * 4)
        var pendingBytes: [UInt8] = []

        func flushPendingBytes() {
            guard !pendingBytes.isEmpty else { return }
            decoded.append(String(decoding: pendingBytes, as: UTF8.self))
            pendingBytes.removeAll(keepingCapacity: true)
        }

        for id in tokens {
            guard id >= 0, id < idToToken.count else { continue }
            if skipSpecialTokens && specialTokenIDs.contains(id) { continue }
            let piece = idToToken[id]
            if let byte = Self.parseByteFallback(piece) {
                pendingBytes.append(byte)
            } else {
                flushPendingBytes()
                decoded.append(piece.replacingOccurrences(of: "▁", with: " "))
            }
        }
        flushPendingBytes()

        if decoded.first == " " {
            decoded.removeFirst()
        }
        return decoded
    }

    /// Parse `<0xNN>` (6 ASCII bytes) into its byte value, or nil.
    static func parseByteFallback(_ token: String) -> UInt8? {
        let utf8 = token.utf8
        guard utf8.count == 6 else { return nil }
        var iter = utf8.makeIterator()
        guard iter.next() == 0x3C, // '<'
              iter.next() == 0x30, // '0'
              iter.next() == 0x78, // 'x'
              let hiChar = iter.next(),
              let loChar = iter.next(),
              iter.next() == 0x3E  // '>'
        else { return nil }
        guard let hi = hexNibble(hiChar), let lo = hexNibble(loChar) else { return nil }
        return (hi << 4) | lo
    }

    private static func hexNibble(_ ascii: UInt8) -> UInt8? {
        switch ascii {
        case 0x30 ... 0x39: return ascii - 0x30
        case 0x41 ... 0x46: return ascii - 0x41 + 10
        case 0x61 ... 0x66: return ascii - 0x61 + 10
        default: return nil
        }
    }

    // MARK: - Chunk joining (verbatim from Yuwp's CohereTranscriber)

    public static func joinChunks(_ texts: [String], language: String?) -> String {
        let nonEmpty = texts.filter { !$0.isEmpty }
        guard let first = nonEmpty.first else { return "" }
        guard nonEmpty.count > 1 else { return first }
        let joined = ([trimTrailingWhitespace(first)]
            + nonEmpty.dropFirst().map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }).joined()
        if let language {
            return noSpaceLanguages.contains(language) ? joined : spaced(nonEmpty)
        }
        return isMostlyChineseOrJapanese(joined) ? joined : spaced(nonEmpty)
    }

    private static func spaced(_ texts: [String]) -> String {
        guard let first = texts.first else { return "" }
        return ([trimTrailingWhitespace(first)]
            + texts.dropFirst().map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            .joined(separator: " ")
    }

    private static func trimTrailingWhitespace(_ text: String) -> String {
        var result = text
        while let last = result.last, last.isWhitespace {
            result.removeLast()
        }
        return result
    }

    public static func isMostlyChineseOrJapanese(_ text: String) -> Bool {
        var letters = 0
        var cjk = 0
        for scalar in text.unicodeScalars where isLetter(scalar) {
            letters += 1
            if isChineseOrJapanese(scalar) { cjk += 1 }
        }
        return 2 * cjk > letters
    }

    private static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
            return true
        default:
            return false
        }
    }

    private static func isChineseOrJapanese(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x4E00 ... 0x9FFF, 0x3400 ... 0x4DBF, 0x20000 ... 0x2A6DF, 0x2A700 ... 0x2B73F,
             0x2B740 ... 0x2B81F, 0x2B820 ... 0x2CEAF, 0xF900 ... 0xFAFF, 0x2F800 ... 0x2FA1F,
             0x3040 ... 0x30FF, 0x31F0 ... 0x31FF, 0xFF66 ... 0xFF9F:
            return true
        default:
            return false
        }
    }
}
