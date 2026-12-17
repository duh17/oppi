import Foundation

/// Recognizes a secret prompt from the terminal's own text so the grid can ask
/// the keyboard for secure entry. There is no flag for this in libghostty, so
/// the row left of the cursor is matched against what prompts actually print:
/// a line that ends in a colon and names a password, passphrase, or PIN as a
/// whole word.
///
///   `Password:`                          `su`, `ssh`, `mysql`
///   `[sudo] password for alex:`          `sudo`
///   `alex@host's password:`              `ssh`
///   `Enter passphrase for key '/x/id':`  `ssh-agent`
///   `Passphrase:` `PIN:`                 `gpg`, LUKS, smartcards
///   `│ Password:`                        a Herdr pane's border
///
/// Only the live screen is matched, and never while libghostty says the cursor
/// is at the shell's own input (OSC 133), where `echo Password:` is a command
/// being typed rather than a secret. One-time codes (`Verification code:`)
/// stay on the ordinary keyboard: they are read out and retyped, and secure
/// entry would only get in the way.
enum SSHTerminalPasswordPrompt {
    /// Words that name a secret. Whole words only, so `spin:` and `shipping:`
    /// are not prompts.
    private static let secretWords: Set<Substring> = ["password", "passphrase", "pin"]

    /// What prompts that echo one mark per key (`sudo-rs` with `pwfeedback`,
    /// `sudo -S`, some `ssh` builds) print after the prompt. They are the
    /// secret, not part of the prompt, so they never decide the match.
    private static let echoes: Set<Character> = ["*", "\u{2022}", "\u{25CF}"]

    /// The prompt a line is asking for a secret at, or nil. `lineBeforeCursor`
    /// is the cursor row's text left of the cursor, as the terminal drew it,
    /// trimmed of trailing spaces and of the mark a prompt echoes for each key
    /// typed. Nothing after the cursor that is not such an echo counts: a
    /// prompt that echoes what was typed (`Password: hunter2`) is no longer a
    /// prompt.
    static func prompt(inLineBeforeCursor lineBeforeCursor: String, atShellPrompt: Bool) -> String? {
        guard !atShellPrompt else { return nil }
        let text = trimmingEcho(lineBeforeCursor)
        guard text.last == ":" else { return nil }
        // Split the text before the colon into words: `[sudo]`, `for`, and
        // `alex@host's` all become tokens to ignore.
        let words = text.dropLast().lowercased().split { !$0.isLetter && !$0.isNumber }
        guard words.contains(where: { secretWords.contains($0) }) else { return nil }
        return String(text)
    }

    static func matches(lineBeforeCursor: String, atShellPrompt: Bool) -> Bool {
        prompt(inLineBeforeCursor: lineBeforeCursor, atShellPrompt: atShellPrompt) != nil
    }

    /// `line` without trailing whitespace or echoed key marks. The same trim
    /// keeps a latched prompt matching while the secret is typed into it.
    static func trimmingEcho(_ line: String) -> Substring {
        var text = Substring(line)
        while let last = text.last, last.isWhitespace || echoes.contains(last) { text = text.dropLast() }
        return text
    }
}

/// When the keyboard's secure entry is on: on while the live screen asks for a
/// secret (`Password:`, `[sudo] password for alex:`), off once two painted
/// frames of shell output agree the prompt is gone. The grid feeds it each
/// frame and applies what it returns; the latch reads no terminal and owns no
/// UIKit.
///
/// The terminal is asked again only when its output or the cursor's row
/// changed. The painted snapshot answers when it covers the newest output.
/// When it does not (a paint bailed: renderer not ready, ring full, no
/// drawable, scene inactive), the live screen may turn secure entry on or keep
/// it latched, so a prompt is not undetected until some later frame paints.
/// The live screen never counts toward turning it off: mid-update it can show
/// the cursor parked in another pane, and the frozen painted line would have
/// kept the latch. A resize, scroll, or recolour is no vote. History and a
/// hidden cursor leave the state alone.
struct SSHTerminalSecureEntryLatch {
    /// The prompt secure entry latched to: the cursor row it appeared on and
    /// its text. A prompt that echoes one mark per key (`pwfeedback`) stops
    /// matching as soon as the secret is typed, so the latch, not a fresh
    /// match, keeps the keyboard secure until that row is left behind.
    struct Prompt: Equatable {
        var row: Int
        var text: String
    }

    private(set) var prompt: Prompt?
    /// The output change count of the first check that no longer saw the
    /// prompt. The latch ends only when a check on a later picture of the
    /// shell's output agrees, so one half-drawn frame (a repaint in a
    /// neighbouring Herdr pane that moves the cursor away and back) cannot
    /// drop secure entry under the rest of the secret.
    /// Output, not `changeCount`: a resize from a keyboard transition or a
    /// rotation is a picture too, and it must not stand in for the second look
    /// at a prompt that is still live.
    private var offOutputChanges: Int?
    /// The change count and cursor row of the last completed check, so an
    /// idle frame costs two reads and no string.
    private var checkedChanges = -1
    private var checkedRow = -1

    /// The connection dropped: no prompt is latched. The last check stays
    /// stamped, so the same picture is not asked again.
    mutating func disconnected() {
        prompt = nil
        offOutputChanges = nil
    }

    /// One frame's check. `true` turns secure entry on (or keeps it on),
    /// `false` turns it off, nil leaves it as it is. `painted` is the cursor
    /// row's text left of the cursor from the painted snapshot, nil when that
    /// snapshot is history, has a hidden cursor, or lags the output; `live`
    /// then reads the terminal now, nil while a synchronized update holds the
    /// screen half-drawn. Both, and `atShellPrompt`, are read only after the
    /// change gate, so an idle frame formats no string.
    mutating func check(
        changes: Int, outputChanges: Int, row: Int,
        painted: () -> String?, live: () -> String?, atShellPrompt: () -> Bool
    ) -> Bool? {
        guard changes != checkedChanges || row != checkedRow else { return nil }
        let paintedLine = painted()
        let fromLive = paintedLine == nil
        guard let line = paintedLine ?? live() else { return nil }
        let latched = prompt.map {
            $0.row == row && SSHTerminalPasswordPrompt.trimmingEcho(line).hasPrefix($0.text)
        } ?? false
        if !latched {
            guard let text = SSHTerminalPasswordPrompt.prompt(inLineBeforeCursor: line, atShellPrompt: atShellPrompt())
            else {
                // A live read that shows no prompt decides nothing and is not
                // stamped, so the next frame reads again; only painted frames
                // turn it off.
                if fromLive { return nil }
                checkedChanges = changes
                checkedRow = row
                // Off, after one frame: one more check on a later picture of
                // output decides, so a single half-drawn frame changes nothing,
                // and a layout picture (a resize, a scroll) is no vote at all.
                if let off = offOutputChanges, off != outputChanges {
                    offOutputChanges = nil
                    prompt = nil
                    return false
                }
                offOutputChanges = outputChanges
                return nil
            }
            // Turning it on is immediate: the prompt is on screen now.
            prompt = Prompt(row: row, text: text)
        }
        checkedChanges = changes
        checkedRow = row
        offOutputChanges = nil
        return true
    }
}
