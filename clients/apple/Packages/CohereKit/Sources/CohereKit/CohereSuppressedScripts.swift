// Cohere Transcribe 2 — scripts a decode may not write.
//
// With the auto language token, a short live window of Chinese (or of the quiet edge of
// one) often decodes as Japanese: kana inside Chinese and English text. The take's
// languages are known: the session language and the device's preferred ones, the same
// CJK-capable candidates the final pass splits a take between (`CohereStretchPlanner`).
// Greedy decoding skips every token that writes kana unless Japanese is one of them, and
// every token that writes Hangul unless Korean is. Han is shared by Chinese and Japanese
// and is never suppressed. Byte-fallback tokens carry no script and stay allowed.

/// Scripts a greedy decode may not write.
public struct CohereSuppressedScripts: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let kana = Self(rawValue: 1 << 0)
    public static let hangul = Self(rawValue: 1 << 1)

    /// The scripts no language in `languages` writes: kana unless Japanese is one, Hangul
    /// unless Korean is. `languages` are the CJK-capable languages a take may be in
    /// (`CohereStretchPlanner.candidates`); without any, every script stays allowed, as the
    /// final pass then decides a character stretch by its script alone.
    public init(allowing languages: [String]) {
        guard !languages.isEmpty else {
            self = []
            return
        }
        var scripts: Self = [.kana, .hangul]
        if languages.contains("ja") { scripts.remove(.kana) }
        if languages.contains("ko") { scripts.remove(.hangul) }
        self = scripts
    }

    /// Whether a token's text writes a character of one of these scripts.
    func suppresses(_ piece: String) -> Bool {
        piece.contains { character in
            (contains(.kana) && CohereTextAgreement.isKana(character))
                || (contains(.hangul) && CohereTextAgreement.isHangul(character))
        }
    }
}
