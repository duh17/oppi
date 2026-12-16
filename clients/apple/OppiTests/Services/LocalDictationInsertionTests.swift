import Foundation
import Testing
@testable import Oppi

/// Where the local home puts a take's words: at the cursor, over a selection,
/// a space apart from the words around them.
@Suite("Local dictation insertion")
struct LocalDictationInsertionTests {
    @Test("Words go in at the cursor, a space apart from the text after it")
    func insertsAtTheCursor() {
        let insertion = LocalDictationInsertion(text: "Hello world", selection: NSRange(location: 5, length: 0))
        #expect(insertion.before == "Hello")
        #expect(insertion.after == " world")
        // The composer's prefix adds the space before the take.
        #expect(insertion.joined("Hello there") == "Hello there world")

        let midWord = LocalDictationInsertion(text: "abcdef", selection: NSRange(location: 3, length: 0))
        #expect(midWord.joined("abc new") == "abc new def")
    }

    @Test("A selection is replaced, and punctuation after it keeps no space")
    func replacesASelection() {
        let insertion = LocalDictationInsertion(text: "Call Bob today.", selection: NSRange(location: 5, length: 9))
        #expect(insertion.before == "Call ")
        #expect(insertion.after == ".")
        #expect(insertion.joined("Call Alice tomorrow") == "Call Alice tomorrow.")
    }

    @Test("At the end the take only appends; a selection past the text is clamped")
    func appendsAtTheEnd() {
        let insertion = LocalDictationInsertion(text: "Notes", selection: NSRange(location: 99, length: 4))
        #expect(insertion.before == "Notes")
        #expect(insertion.after.isEmpty)
        #expect(insertion.joined("Notes and more") == "Notes and more")
    }

    @Test("UTF-16 positions split text with emoji where the text view puts the cursor")
    func splitsOnUTF16() {
        let text = "👋 hi"
        let cursor = ("👋" as NSString).length
        let insertion = LocalDictationInsertion(text: text, selection: NSRange(location: cursor, length: 0))
        #expect(insertion.before == "👋")
        #expect(insertion.after == " hi")
    }
}
