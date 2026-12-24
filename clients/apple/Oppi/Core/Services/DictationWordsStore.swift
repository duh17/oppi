import Foundation

/// Words: the names and terms this device expects when someone dictates, one list kept on this
/// device. On-device takes use it together with the paired server's Dictation Dictionary, and the
/// dictation server gets it as keywords; a paired server never does. It keeps the limits every
/// dictation dictionary has (`DictationContextualStrings`). Never logged.
@MainActor @Observable
final class DictationWordsStore {
    static let shared = DictationWordsStore()

    private(set) var words: [String]
    @ObservationIgnored private let defaults: UserDefaults

    private static let key = "\(AppIdentifiers.subsystem).dictation.words"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        words = defaults.stringArray(forKey: Self.key) ?? []
    }

    enum Refusal: Error, Equatable {
        case empty, duplicate, tooLong, full

        func message(_ word: String) -> String {
            switch self {
            case .empty: String(localized: "Enter a name or term.")
            case .duplicate: String(localized: "\u{201C}\(word)\u{201D} is already in the list.")
            case .tooLong: String(localized: "\u{201C}\(word.prefix(40))\u{2026}\u{201D} is too long: a word has at most \(DictationContextualStrings.maxPhraseUTF8Bytes) bytes.")
            case .full: String(localized: "The list is full: it holds at most \(DictationContextualStrings.maxPhraseCount) words and \(DictationContextualStrings.maxTotalUTF8Bytes) bytes. Delete one first.")
            }
        }
    }

    /// What an add of several words left out, and why.
    struct Added: Equatable {
        var count = 0
        var refused: [(word: String, why: Refusal)] = []
        static func == (a: Self, b: Self) -> Bool {
            a.count == b.count && a.refused.map(\.word) == b.refused.map(\.word) && a.refused.map(\.why) == b.refused.map(\.why)
        }
    }

    /// Adds each line of `text`; blank lines are nothing.
    @discardableResult
    func add(lines text: String) -> Added { add(text.components(separatedBy: .newlines)) }

    @discardableResult
    func add(_ candidates: [String]) -> Added {
        let (next, added) = adding(each: candidates)
        save(next)
        return added
    }

    /// What `add` would do, without doing it.
    func preview(_ candidates: [String]) -> Added { adding(each: candidates).added }

    private func adding(each candidates: [String]) -> (words: [String], added: Added) {
        var next = words
        var added = Added()
        for candidate in candidates {
            do {
                next.append(try Self.checked(candidate, in: next))
                added.count += 1
            } catch .empty {
                continue
            } catch {
                added.refused.append((candidate.trimmingCharacters(in: .whitespaces), error))
            }
        }
        return (next, added)
    }

    /// Changes `word` in place.
    func replace(_ word: String, with text: String) throws(Refusal) {
        guard let index = words.firstIndex(of: word) else { return }
        var others = words
        others.remove(at: index)
        others.insert(try Self.checked(text, in: others), at: index)
        save(others)
    }

    func remove(_ word: String) { save(words.filter { $0 != word }) }

    /// An on-device take's phrases: `own`, those it uses today, then Words, without duplicates and
    /// within a take's limits. The dictionary comes first, so Words never pushes one of its out.
    func adding(to own: [String]) -> [String] {
        guard !words.isEmpty else { return own }
        return DictationDictionarySelection.make(workspace: own, global: words).selected
    }

    private static func checked(_ text: String, in list: [String]) throws(Refusal) -> String {
        // A tab from a pasted table is a space here; no other control character is kept.
        let text = text.components(separatedBy: .controlCharacters).joined(separator: " ")
        guard !text.allSatisfy(\.isWhitespace) else { throw .empty }
        guard let word = DictationContextualStrings.prepared([text]).first else { throw .tooLong }
        guard !list.contains(word) else { throw .duplicate }
        guard DictationContextualStrings.prepared(list + [word]).count == list.count + 1 else { throw .full }
        return word
    }

    private func save(_ next: [String]) {
        guard next != words else { return }
        words = next
        if next.isEmpty {
            defaults.removeObject(forKey: Self.key)
        } else {
            defaults.set(next, forKey: Self.key)
        }
    }
}
