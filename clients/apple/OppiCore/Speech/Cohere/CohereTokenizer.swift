// Cohere Transcribe 2 — decode-only BPE tokenizer & prompt builder.
//
// Reads `tokenizer.json` and `processor_config.json`:
// - Decoding follows tokenizer.json's decoder pipeline:
//   Replace("▁" -> " "), ByteFallback (<0xNN>), Fuse, Strip(content: " ", start: 1, stop: 0).
// - Special tokens are skipped when `skipSpecialTokens` is true.
// - Prompt tokens are built by direct vocab lookup from `processor_config.json`'s
//   `prompt_template` and `prompt_slots`.

import Foundation

public struct CohereTokenizer: Sendable {
    public static let supportedLanguages: Set<String> = [
        "ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh",
    ]
    public static let noSpaceLanguages: Set<String> = ["ja", "zh"]

    public let vocabSize: Int
    private let idToToken: [String]
    private let tokenToID: [String: Int]
    private let specialTokenIDs: Set<Int>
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
        try self.init(tokenizerJSON: tokenizerData, processorConfigJSON: processorData)
    }

    public init(tokenizerJSON: Data, processorConfigJSON: Data?) throws {
        guard let root = (try? JSONSerialization.jsonObject(with: tokenizerJSON)) as? [String: Any],
              let model = root["model"] as? [String: Any],
              let vocab = model["vocab"] as? [String: Any]
        else {
            throw CohereError.unusableTokenizer("tokenizer.json missing model.vocab")
        }

        var tokenToID: [String: Int] = [:]
        tokenToID.reserveCapacity(vocab.count + 256)
        var maxID = -1

        for (token, rawID) in vocab {
            guard let id = (rawID as? NSNumber)?.intValue, id >= 0 else { continue }
            tokenToID[token] = id
            if id > maxID { maxID = id }
        }

        var specialIDs = Set<Int>()
        if let addedTokens = root["added_tokens"] as? [[String: Any]] {
            for entry in addedTokens {
                guard let id = (entry["id"] as? NSNumber)?.intValue,
                      id >= 0,
                      let content = entry["content"] as? String
                else { continue }
                tokenToID[content] = id
                if id > maxID { maxID = id }
                if (entry["special"] as? NSNumber)?.boolValue == true {
                    specialIDs.insert(id)
                }
            }
        }

        guard maxID >= 0 else {
            throw CohereError.unusableTokenizer("tokenizer.json vocab is empty")
        }

        var idToToken = [String](repeating: "", count: maxID + 1)
        for (token, id) in tokenToID where id >= 0 && id < idToToken.count {
            idToToken[id] = token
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
        self.promptTemplate = template
        self.allowedLanguages = languages
        self.autoLanguageValue = autoLang
        self.allowedModes = modes
        self.defaultMode = defaultMode
    }

    public func tokenID(for token: String) -> Int? {
        tokenToID[token]
    }

    public func token(for id: Int) -> String? {
        guard id >= 0, id < idToToken.count else { return nil }
        return idToToken[id]
    }

    public func isSpecialToken(_ id: Int) -> Bool {
        specialTokenIDs.contains(id)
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
            guard let id = tokenToID[expanded] else {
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
    /// 3. ByteFallback: consecutive `<0xNN>` tokens decode as strict UTF-8; if a run is not
    ///    valid UTF-8, emit one `U+FFFD` per byte token (matching Hugging Face `ByteFallback`).
    /// 4. Strip at most one leading `" "` (`Strip(content: " ", start: 1, stop: 0)`).
    public func decode(tokens: [Int], skipSpecialTokens: Bool = true) -> String {
        var decoded = ""
        decoded.reserveCapacity(tokens.count * 4)
        var pendingBytes: [UInt8] = []

        func flushPendingBytes() {
            guard !pendingBytes.isEmpty else { return }
            if let valid = String(bytes: pendingBytes, encoding: .utf8) {
                decoded.append(valid)
            } else {
                decoded.append(String(repeating: "\u{FFFD}", count: pendingBytes.count))
            }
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
