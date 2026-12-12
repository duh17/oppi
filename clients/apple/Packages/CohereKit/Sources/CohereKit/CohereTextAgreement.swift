// Cohere Transcribe 2 — re-decode-and-commit text agreement.
//
// Ported from Yuwp's `CohereTextAgreement.swift` (pure Swift).
//
// The encoder has no cache, so a live step re-encodes a bounded window and
// re-decodes its transcript from the prompt. Text is committed only when two
// consecutive decodes of the same audio agree on it, with the newest unit held
// back. `apply` is pure bookkeeping: callers pass a hypothesis, it returns the
// text that became committed.
//
// A step's hypothesis is anchored on the words already committed: the
// uncommitted region starts after the last run of committed words the decode
// still contains. Without that anchor a decode that drops the first committed
// words would look entirely new and commit them again.
//
// What the person sees after the committed text is `shownTail`, kept apart from
// the uncommitted units agreement works on: a step that commits nothing and
// leaves no new tail (an unanchored decode, a silent window) keeps the tail
// already shown rather than blanking it. Agreement never reads it.
//
// Units follow the script, not only the session language: in a word-unit
// session a Han, kana or Hangul character is a unit of its own, so a Chinese
// run inside English speech anchors and agrees per character like a Chinese
// session does, instead of as one long "word" that a sliding window never
// decodes whole twice.

import Foundation

public struct CohereTextAgreement: Sendable {
    /// Newest units that agreement never commits right away.
    public let holdback: Int
    /// Chinese and Japanese transcripts have no word separators: their units are characters.
    public let characterMode: Bool

    private var committed: [Unit] = []
    /// This step's uncommitted units after committing what agreement allowed:
    /// what the next step must agree with.
    private var uncommitted: [Unit] = []
    /// Leading units of `uncommitted` that the previous decode and the last commit-eligible
    /// one agreed on: the held-back tail a pause may commit without another decode.
    private var agreedTailCount = 0
    /// A held tail a decode that could not anchor read again in full. Kept apart from
    /// `uncommitted` so confirming it does not change what is shown or committed until a
    /// pause actually commits it.
    private var pauseTail: [Unit] = []
    private var pauseTailCount = 0
    /// The tentative units shown after the committed text.
    private var shown: [Unit] = []
    /// Tentative units shown and then withdrawn without being committed: replaced by
    /// different units. A tail that grows or commits withdraws nothing.
    public private(set) var retractedUnits = 0
    /// Units of the last hypothesis before the ones it committed: the committed
    /// text it anchored on, or the context a forced commit skipped.
    public private(set) var lastOverlap = 0
    /// Whether the last preview decode still contained committed text. One that
    /// did is the continuation of real speech; one that did not is entirely new
    /// audio, and on a silent window that is a guess about room tone.
    public private(set) var lastPreviewAnchored = true
    /// Whether the last commit-eligible decode could not anchor but read the held
    /// tail again: the tail is confirmed, and a pause may commit its older units.
    public private(set) var lastTailMatched = false

    public init(holdback: Int = 1, characterMode: Bool) {
        self.holdback = holdback
        self.characterMode = characterMode
    }

    public var committedText: String { Self.text(committed) }

    /// The uncommitted tail that follows the committed text: what stop settles.
    public var activeTail: String { Self.text(uncommitted) }

    /// The tentative tail shown after the committed text. It follows `activeTail`,
    /// except that a step which commits nothing and brings no new units keeps the
    /// last tail shown until a later step replaces or commits it.
    public var shownTail: String { Self.text(shown) }

    /// Committed text and the active tail: what a stop now would settle.
    public var settledText: String { Self.text(committed + uncommitted) }

    /// Committed text and the shown tail: what the person sees.
    public var shownText: String { Self.text(committed + shown) }

    public var committedUnitCount: Int { committed.count }

    /// Committed text from `unit` on: the segment still being spoken after a batch pass
    /// replaced the display up to that unit.
    func committedText(fromUnit unit: Int) -> String {
        Self.text(committed.dropFirst(min(max(0, unit), committed.count)))
    }

    /// Committed text and the shown tail from `unit` on, with the same base.
    func shownText(fromUnit unit: Int) -> String {
        let units = committed + shown
        return Self.text(units.dropFirst(min(max(0, unit), units.count)))
    }

    /// Committed text and the active tail from `unit` on, with the same base.
    func settledText(fromUnit unit: Int) -> String {
        let units = committed + uncommitted
        return Self.text(units.dropFirst(min(max(0, unit), units.count)))
    }

    /// Forget the segment a batch pass replaced: its tentative tail on screen and the
    /// active tail stop settles. Committed text stays; the next decode starts a new
    /// segment after it.
    mutating func clearReplacedTail() {
        shown = []
        uncommitted = []
        agreedTailCount = 0
        pauseTail = []
        pauseTailCount = 0
    }

    /// Whether the previous decode and the last commit-eligible one agreed on at least one
    /// held-back unit.
    public var hasAgreedUncommitted: Bool { agreedTailCount > 0 || pauseTailCount > 0 }

    /// Drop the uncommitted tail: a step that decoded no speech has nothing new
    /// to agree with, and the last preview is stale. Committed text and the
    /// shown tail are untouched.
    public mutating func discardActiveTail() {
        uncommitted = []
        agreedTailCount = 0
        pauseTail = []
        pauseTailCount = 0
    }

    /// Commit the held-back leading units of `uncommitted` that the previous decode and the
    /// last commit-eligible one agreed on, without another decode. Used when speech pauses:
    /// holdback exists only while a word may still be in progress.
    ///
    /// With `droppingRemainder`, the unagreed units after them leave agreement too: they
    /// stay on screen as the last thing said, but a resume cannot commit them across the
    /// pause. The held-back units themselves are always committed.
    @discardableResult
    public mutating func commitAgreedTail(droppingRemainder: Bool = false) -> String {
        let shownBefore = shown.map(\.text)
        let committedBefore = committed.count
        defer {
            let shownNow = (Array(committed[committedBefore...]) + shown).map(\.text)
            retractedUnits += shownBefore.count - Self.commonPrefix(shownBefore, shownNow)
        }
        if agreedTailCount == 0, pauseTailCount > 0 {
            let count = pauseTailCount
            let candidate = Array(pauseTail.prefix(count))
            let remainder = Array(pauseTail.dropFirst(count))
            pauseTail = []
            pauseTailCount = 0
            committed.append(contentsOf: candidate)
            uncommitted = []
            // The remainder is still the last thing shown; stop settles only `uncommitted`.
            shown = remainder
            return Self.text(candidate)
        }
        let count = agreedTailCount
        agreedTailCount = 0
        pauseTail = []
        pauseTailCount = 0
        guard count > 0 else {
            if droppingRemainder { uncommitted = [] }
            return ""
        }
        let candidate = Array(uncommitted.prefix(count))
        let remainder = Array(uncommitted.dropFirst(count))
        committed.append(contentsOf: candidate)
        if droppingRemainder {
            uncommitted = []
            // The remainder is still the last thing shown; stop settles only `uncommitted`.
            shown = remainder
        } else {
            uncommitted = remainder
            show(committedNow: true, anchored: true)
        }
        return Self.text(candidate)
    }

    /// Commit what this decode and the previous one agree on.
    /// - Parameters:
    ///   - hypothesis: this step's decoded transcript.
    ///   - forced: the window reached its cap; commit the whole hypothesis
    ///     (minus the held-back units) instead of waiting for agreement.
    ///   - commits: false keeps the decode as a preview. The window does not
    ///     hold enough speech yet, so nothing is committed.
    ///   - spokenBefore: for a forced commit with no anchor, the leading units
    ///     the caller's word timing places in audio already committed: they are
    ///     the window's context, not new text.
    ///   - releasingHeld: a forced commit keeps no unit back; the caller's next
    ///     window no longer holds them whole.
    /// - Returns: the units added to the transcript, decoded as text.
    @discardableResult
    public mutating func apply(
        _ hypothesis: String,
        forced: Bool = false,
        commits: Bool = true,
        spokenBefore: Int = 0,
        releasingHeld: Bool = false
    ) -> String {
        let shownBefore = shown.map(\.text)
        let committedBefore = committed.count
        defer {
            let shownNow = (Array(committed[committedBefore...]) + shown).map(\.text)
            retractedUnits += shownBefore.count - Self.commonPrefix(shownBefore, shownNow)
        }
        let units = Self.pieces(hypothesis, characterMode: characterMode)
        lastTailMatched = false
        pauseTail = []
        pauseTailCount = 0
        let overlap = Self.anchor(committed: committed.map(\.text), hypothesis: units.map(\.text))
        let skipped = min(spokenBefore, units.count)
        lastOverlap = overlap ?? (forced ? skipped : 0)
        let anchored = overlap.map { Array(units.dropFirst($0)) }
        let tail = anchored ?? (forced ? Array(units.dropFirst(skipped)) : [])
        guard commits else {
            // An unanchored decode is entirely new audio: show all of it.
            lastPreviewAnchored = (overlap ?? 0) > 0
            uncommitted = anchored ?? units
            agreedTailCount = 0
            show(committedNow: false, anchored: overlap != nil)
            return ""
        }
        // A window that slid past all but one committed word cannot anchor, but the
        // previous held tail reappearing in it is still agreement: the decode read the
        // same units again. Keep that tail for a pause without changing what is shown or
        // committed; a later anchored decode continues normally.
        if overlap == nil, !forced,
           let start = Self.tailStart(uncommitted: uncommitted.map(\.text), units: units.map(\.text)) {
            let matchedTail = Array(units.dropFirst(start))
            let matched = Self.commonPrefix(uncommitted.map(\.text), matchedTail.map(\.text))
            lastOverlap = start
            pauseTail = matchedTail
            pauseTailCount = min(matched, holdback)
            lastPreviewAnchored = false
            lastTailMatched = true
            return ""
        }
        let matched = Self.commonPrefix(uncommitted.map(\.text), tail.map(\.text))
        let candidate: [Unit]
        if forced {
            candidate = Array(tail.dropLast(releasingHeld ? 0 : min(holdback, tail.count)))
            // The held-back units stay active: the next decode confirms them, and
            // a stop right after a cap step must not lose them.
            uncommitted = Array(tail.dropFirst(candidate.count))
        } else {
            let agreed = max(0, matched - holdback)
            candidate = Array(tail.prefix(agreed))
            uncommitted = Array(tail.dropFirst(candidate.count))
        }
        agreedTailCount = max(0, matched - candidate.count)
        committed.append(contentsOf: candidate)
        show(committedNow: !candidate.isEmpty, anchored: overlap != nil)
        return Self.text(candidate)
    }

    /// Shows this step's tail. A step that commits shows exactly what follows the
    /// commit. Otherwise new units replace the shown tail, and a step with none
    /// keeps it: it is still the last thing said. An unanchored decode that starts
    /// with the last committed units (a window holding only one committed word)
    /// does not show them twice.
    private mutating func show(committedNow: Bool, anchored: Bool) {
        if committedNow {
            shown = uncommitted
            return
        }
        let repeated = anchored ? 0 : Self.repeatedLead(uncommitted, committed: committed)
        if uncommitted.count > repeated {
            shown = Array(uncommitted.dropFirst(repeated))
        }
    }

    /// How many leading units of `tail` repeat the last units of `committed`.
    private static func repeatedLead(_ tail: [Unit], committed: [Unit]) -> Int {
        let lhs = normalized(committed.map(\.text))
        let rhs = normalized(tail.map(\.text))
        for count in stride(from: min(lhs.count, rhs.count), to: 0, by: -1)
            where lhs.suffix(count).elementsEqual(rhs.prefix(count)) {
            return count
        }
        return 0
    }

    // MARK: - Units

    /// A unit and the gap the decoder wrote before it: true for whitespace,
    /// false for none, nil for the first unit of a decode, whose left side came
    /// from another decode.
    struct Unit: Sendable {
        let text: String
        let spaced: Bool?
    }

    /// Word units, or characters for Chinese and Japanese. A Han, kana or Hangul
    /// character is a unit in a word session too. A unit carries its trailing
    /// punctuation, so a mark is a unit of its own only when the decoder wrote a space
    /// before it; its normalized form is then empty, and it agrees with any other such mark.
    static func units(_ text: String, characterMode: Bool) -> [String] {
        pieces(text, characterMode: characterMode).map(\.text)
    }

    /// Each whitespace-separated run keeps the gap the decoder wrote before it, in either
    /// mode: an English phrase in a Chinese or Japanese session keeps its spaces.
    private static func pieces(_ text: String, characterMode: Bool) -> [Unit] {
        var units: [Unit] = []
        for (index, word) in text.split(whereSeparator: \.isWhitespace).enumerated() {
            appendUnits(of: word, spaced: index == 0 ? nil : true, characterMode: characterMode, to: &units)
        }
        return units
    }

    /// Splits one whitespace-free run into units: every character in character mode,
    /// otherwise each Han, kana or Hangul character and each run of other letters and
    /// digits. Only the run's first unit can follow a space.
    private static func appendUnits(
        of text: Substring,
        spaced: Bool?,
        characterMode: Bool,
        to units: inout [Unit]
    ) {
        let first = units.count
        var leading = ""
        var inWord = false
        for character in text where !character.isWhitespace {
            let isCharacterUnit = startsUnit(character) && (characterMode || isCharacterScript(character))
            if isCharacterUnit || (startsUnit(character) && !inWord) {
                units.append(Unit(text: leading + String(character), spaced: units.count == first ? spaced : false))
                leading = ""
                inWord = !isCharacterUnit
            } else if units.count == first {
                leading.append(character)
            } else {
                let last = units.count - 1
                units[last] = Unit(text: units[last].text + String(character), spaced: units[last].spaced)
            }
        }
        // A run of nothing but marks still needs one unit to display.
        if !leading.isEmpty {
            units.append(Unit(text: leading, spaced: units.count == first ? spaced : false))
        }
    }

    /// The units as text: each gap the decoder wrote. Between two decodes, a space
    /// unless the letters on both sides are Han, kana or Hangul.
    private static func text<C: Collection>(_ units: C) -> String where C.Element == Unit {
        var text = ""
        var previous: Unit?
        for unit in units {
            if let previous, unit.spaced ?? !(endsInCharacterScript(previous) && startsInCharacterScript(unit)) {
                text.append(" ")
            }
            text += unit.text
            previous = unit
        }
        return text
    }

    private static func startsInCharacterScript(_ unit: Unit) -> Bool {
        unit.text.first(where: startsUnit).map(isCharacterScript) ?? false
    }

    private static func endsInCharacterScript(_ unit: Unit) -> Bool {
        unit.text.last(where: startsUnit).map(isCharacterScript) ?? false
    }

    private static func startsUnit(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        return CharacterSet.alphanumerics.contains(scalar)
    }

    /// Whether two displayed pieces meet without a space, as `text` writes them: only
    /// when both sides end and start in a Han, kana or Hangul character.
    static func joinsWithoutSpace(_ lhs: String, _ rhs: String) -> Bool {
        let left = lhs.last(where: startsUnit).map(isCharacterScript) ?? false
        let right = rhs.first(where: startsUnit).map(isCharacterScript) ?? false
        return left && right
    }

    /// Han, kana or Hangul: scripts whose characters are units in any session.
    static func isCharacterScript(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        return scalar.properties.isIdeographic || isKana(character) || isHangul(character)
    }

    static func isKana(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3040 ... 0x30FF, 0x31F0 ... 0x31FF, 0xFF66 ... 0xFF9F: return true
        default: return false
        }
    }

    static func isHangul(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x1100 ... 0x11FF, 0x3130 ... 0x318F, 0xA960 ... 0xA97F, 0xAC00 ... 0xD7AF, 0xD7B0 ... 0xD7FF:
            return true
        default:
            return false
        }
    }

    /// The script an explicit language names, or nil when the request leaves it
    /// open (no hint, or a language the checkpoint's prompt does not know).
    public static func charactersForLanguage(_ language: String?) -> Bool? {
        guard let language, let code = CohereTokenizer.promptLanguage(language) else { return nil }
        return CohereTokenizer.noSpaceLanguages.contains(code)
    }

    /// Comparison form of a unit: casefolded, without punctuation.
    static func normalized(_ units: [String]) -> [String] {
        units.map { unit in
            String(
                unit.lowercased().unicodeScalars
                    .filter { CharacterSet.alphanumerics.contains($0) }
                    .map(Character.init)
            )
        }
    }

    static func commonPrefix(_ a: [String], _ b: [String]) -> Int {
        let lhs = normalized(a)
        let rhs = normalized(b)
        var count = 0
        while count < lhs.count, count < rhs.count, lhs[count] == rhs[count] { count += 1 }
        return count
    }

    /// Where the uncommitted region starts: after the run of committed units
    /// (at most six) that this hypothesis also contains. The last such run wins,
    /// so a decode that repeats an earlier committed phrase does not re-commit
    /// it. A run is at least two units unless only one is committed: a single
    /// common word ("the", "の") recurs, and anchoring on its last occurrence
    /// would drop every new word before it. Nil when the hypothesis does not
    /// reach back to anything committed. Units with no comparable content are
    /// skipped, and the match maps back to the unit index the caller drops from.
    static func anchor(committed: [String], hypothesis: [String]) -> Int? {
        let lhs = normalized(committed).filter { !$0.isEmpty }
        let rhs = indexed(normalized(hypothesis))
        guard !hypothesis.isEmpty, !rhs.values.isEmpty else { return nil }
        if lhs.isEmpty { return 0 }
        let shortest = min(2, lhs.count)
        var count = min(6, lhs.count, rhs.values.count)
        while count >= shortest {
            let needle = Array(lhs.suffix(count))
            var start = rhs.values.count - count
            while start >= 0 {
                if Array(rhs.values[start ..< (start + count)]) == needle {
                    return rhs.indices[start + count - 1] + 1
                }
                start -= 1
            }
            count -= 1
        }
        return nil
    }

    /// Where the previous uncommitted tail reappears in a decode that could not anchor:
    /// the current hypothesis's tail starts there, so agreement can still confirm the held
    /// units and commit their older part. The longest matching prefix of `uncommitted` wins,
    /// and its last occurrence, so a repeated word earlier in the window does not match.
    static func tailStart(uncommitted: [String], units: [String]) -> Int? {
        let needle = normalized(uncommitted).filter { !$0.isEmpty }
        let rhs = indexed(normalized(units))
        guard !needle.isEmpty, !rhs.values.isEmpty else { return nil }
        var count = min(needle.count, rhs.values.count)
        while count > 0 {
            let pattern = Array(needle.prefix(count))
            var start = rhs.values.count - count
            while start >= 0 {
                if Array(rhs.values[start ..< (start + count)]) == pattern {
                    return rhs.indices[start]
                }
                start -= 1
            }
            count -= 1
        }
        return nil
    }

    /// The comparable units and the unit index each came from.
    private static func indexed(_ units: [String]) -> (values: [String], indices: [Int]) {
        var values: [String] = []
        var indices: [Int] = []
        for (index, unit) in units.enumerated() where !unit.isEmpty {
            values.append(unit)
            indices.append(index)
        }
        return (values, indices)
    }
}
