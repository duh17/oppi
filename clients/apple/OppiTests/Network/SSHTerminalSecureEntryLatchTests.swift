import Testing
@testable import Oppi

@Suite("SSH terminal secure entry latch")
struct SSHTerminalSecureEntryLatchTests {
    /// One frame fed to the latch and what it must decide. `painted` nil is a
    /// painted snapshot that cannot answer; `live` nil is a held or unreadable
    /// live screen.
    struct Frame {
        var changes: Int
        var output: Int
        var row = 3
        var painted: String?
        var live: String?
        var shell = false
        var expect: Bool?
        var prompt: String?
    }

    private func run(_ frames: [Frame], on latch: inout SSHTerminalSecureEntryLatch, sourceLocation: SourceLocation = #_sourceLocation) {
        for (index, frame) in frames.enumerated() {
            let decision = latch.check(
                changes: frame.changes, outputChanges: frame.output, row: frame.row,
                painted: { frame.painted }, live: { frame.live }, atShellPrompt: { frame.shell }
            )
            #expect(decision == frame.expect, "frame \(index)", sourceLocation: sourceLocation)
            #expect(latch.prompt?.text == frame.prompt, "frame \(index)", sourceLocation: sourceLocation)
        }
    }

    private func run(_ frames: [Frame], sourceLocation: SourceLocation = #_sourceLocation) {
        var latch = SSHTerminalSecureEntryLatch()
        run(frames, on: &latch, sourceLocation: sourceLocation)
    }

    @Test func aPaintedPromptTurnsItOnAtOnceAndEchoedMarksKeepIt() {
        run([
            Frame(changes: 1, output: 1, painted: "$ sudo ls", expect: nil),
            Frame(changes: 2, output: 2, painted: "[sudo] password for alex:", expect: true, prompt: "[sudo] password for alex:"),
            // pwfeedback: the prompt no longer matches on its own, the latch holds.
            Frame(changes: 3, output: 3, painted: "[sudo] password for alex: ***", expect: true, prompt: "[sudo] password for alex:"),
        ])
    }

    @Test func anUnchangedPictureAndRowIsNotAskedAgain() {
        var latch = SSHTerminalSecureEntryLatch()
        run([Frame(changes: 5, output: 5, painted: "Password:", expect: true, prompt: "Password:")], on: &latch)
        var read = false
        let decision = latch.check(
            changes: 5, outputChanges: 5, row: 3,
            painted: { read = true; return "" }, live: { read = true; return "" }, atShellPrompt: { read = true; return false }
        )
        #expect(decision == nil)
        #expect(!read, "an idle frame reads no line")
        // The same picture on another row is a new question.
        run([Frame(changes: 5, output: 5, row: 4, painted: "", expect: nil, prompt: "Password:")], on: &latch)
    }

    @Test func turningOffWaitsForASecondPaintedPictureOfOutput() {
        run([
            Frame(changes: 1, output: 1, painted: "Password:", expect: true, prompt: "Password:"),
            // First frame without the prompt: debounced.
            Frame(changes: 2, output: 2, painted: "$ ", expect: nil, prompt: "Password:"),
            // A resize or scroll is a new picture but no new output: no vote.
            Frame(changes: 3, output: 2, painted: "$ ", expect: nil, prompt: "Password:"),
            // A later picture of output agrees: off.
            Frame(changes: 4, output: 3, painted: "$ ", expect: false, prompt: nil),
            Frame(changes: 5, output: 4, painted: "$ ", expect: nil, prompt: nil),
        ])
    }

    @Test func oneHalfDrawnFrameDoesNotDropIt() {
        run([
            Frame(changes: 1, output: 1, painted: "Password:", expect: true, prompt: "Password:"),
            Frame(changes: 2, output: 2, row: 9, painted: "", expect: nil, prompt: "Password:"),
            Frame(changes: 3, output: 3, painted: "Password: **", expect: true, prompt: "Password:"),
            // The debounce starts over.
            Frame(changes: 4, output: 4, painted: "$ ", expect: nil, prompt: "Password:"),
            Frame(changes: 5, output: 5, painted: "$ ", expect: false, prompt: nil),
        ])
    }

    @Test func theLiveScreenTurnsItOnOrKeepsItButNeverOff() {
        var latch = SSHTerminalSecureEntryLatch()
        run([
            // Painted snapshot lags: the live line stands in.
            Frame(changes: 1, output: 1, painted: nil, live: "Passphrase:", expect: true, prompt: "Passphrase:"),
            Frame(changes: 2, output: 2, painted: nil, live: "Passphrase: *", expect: true, prompt: "Passphrase:"),
            // A live line without the prompt decides nothing, again and again.
            Frame(changes: 3, output: 3, painted: nil, live: "$ ", expect: nil, prompt: "Passphrase:"),
            Frame(changes: 4, output: 4, painted: nil, live: "$ ", expect: nil, prompt: "Passphrase:"),
            // Nothing readable at all leaves it alone.
            Frame(changes: 5, output: 5, painted: nil, live: nil, expect: nil, prompt: "Passphrase:"),
        ], on: &latch)
        // Unstamped live reads: the same picture is read again, and painted
        // frames then turn it off after their own debounce.
        run([
            Frame(changes: 5, output: 5, painted: "$ ", expect: nil, prompt: "Passphrase:"),
            Frame(changes: 6, output: 6, painted: "$ ", expect: false, prompt: nil),
        ], on: &latch)
    }

    @Test func aPaintedLineIsReadBeforeTheLiveOne() {
        run([Frame(changes: 1, output: 1, painted: "$ ", live: "Password:", expect: nil)])
    }

    @Test func theShellsOwnInputIsNotAPrompt() {
        run([
            Frame(changes: 1, output: 1, painted: "$ echo Password:", shell: true, expect: nil),
            // Two painted pictures without a prompt say off, even when it was never on.
            Frame(changes: 2, output: 2, painted: "Password:", shell: true, expect: false),
        ])
    }

    @Test func aPromptOnAnotherRowReplacesTheLatchedOne() {
        run([
            Frame(changes: 1, output: 1, row: 2, painted: "Password:", expect: true, prompt: "Password:"),
            Frame(changes: 2, output: 2, row: 5, painted: "PIN:", expect: true, prompt: "PIN:"),
            // Leaving the latched row starts the debounce, not the old prompt.
            Frame(changes: 3, output: 3, row: 2, painted: "$ ", expect: nil, prompt: "PIN:"),
        ])
    }

    @Test func disconnectingDropsThePromptButNotTheStamp() {
        var latch = SSHTerminalSecureEntryLatch()
        run([
            Frame(changes: 1, output: 1, painted: "Password:", expect: true, prompt: "Password:"),
            Frame(changes: 2, output: 2, painted: "$ ", expect: nil, prompt: "Password:"),
        ], on: &latch)
        latch.disconnected()
        run([
            // Same picture: not asked again.
            Frame(changes: 2, output: 2, painted: "Password:", expect: nil),
            // The pending off vote was dropped: one painted frame only starts it.
            Frame(changes: 3, output: 3, painted: "$ ", expect: nil),
            Frame(changes: 4, output: 4, painted: "Password:", expect: true, prompt: "Password:"),
        ], on: &latch)
    }
}
