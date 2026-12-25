# Terminal

**Terminal** opens a shell on a host saved on this iPhone or iPad. It connects over SSH straight from the device, not through the Oppi server. A host can also open into [Herdr](#herdr), tmux, or [Rex](#rex).

## Set up a host

1. Open **Terminal** in the sidebar and tap **＋**.
2. Enter the host, port (default 22), and username. The host needs Remote Login (macOS) or `sshd`.
3. Choose how to sign in:
   - **Password:** entered at connect. **Save Password** is optional.
   - **This Device's Key:** copy the public key and add it as one line to `~/.ssh/authorized_keys` on the host. A **Sudo Password** is optional, for [Fill Password](#passwords).
4. Tap **Connect**. Compare the host-key fingerprint Oppi shows with the host's own, and trust it only if they match. On a Mac, `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` prints it. Oppi sends no credentials before you trust the key.

The **Terminal** page lists saved hosts. Tap one to connect; its **…** offers **Edit Host** and **Delete Host**. **Settings → Terminal** holds the hosts, **Rex on Your Tailnet**, **Tap in Terminal**, and the **Bottom Bar**.

### Run on Connect

**Run on Connect** runs one command instead of a login shell, as `ssh -t host 'command'` does. The connection ends when the command exits. The command must be on the `PATH` that non-interactive SSH commands see.

**Multiplexer** fills it in for you:

| Choice | Effect |
|---|---|
| **None** | A login shell, or your own command |
| **Herdr** | Runs `herdr` |
| **tmux** | Runs `tmux new -A -s main` |
| **Rex** | Opens the host's [Rex sessions](#rex) instead of a terminal |

### Open Terminal here

A workspace's or a chat's **Terminal** button opens that folder on the saved host whose address matches the workspace's server. On a [Pi Roam](pi-roam.md) project's page it is in the title menu. A chat opens its own worktree when it has one. With no matching host, **Add Host** opens with the server's address filled in.

| The host runs | The folder opens |
|---|---|
| Herdr | In the host's Herdr session: Oppi asks Herdr to focus or create a workspace there |
| tmux | In a tmux session named after the workspace, which survives a disconnect |
| Anything else | In a login shell in the folder |

A sandbox workspace offers no Terminal.

## Type and touch

The **bottom bar** holds the buttons you chose. **Settings → Terminal → Bottom Bar** (also **Edit** in the bar's **…** menu) turns each on or off and sets their order; what does not fit moves into **…**.

- **Type in Terminal** opens the terminal keyboard: Esc, Ctrl, Alt, Tab, arrows, Paste, and the program's keys. **Tap in Terminal** decides whether a tap on the terminal also raises it.
  - Tap **Ctrl** or **Alt** for the next key only; double-tap to lock it on until you tap it again.
  - Swipe up on **Esc**, **Ctrl**, or **Tab** for Esc Esc, Ctrl-C, or Shift-Tab. Touch and hold **Esc**, **Ctrl**, **Alt**, or **Tab** for a row of more keys, then slide up onto one and lift to send it: Ctrl offers Ctrl-C, Ctrl-D, and the program's own Ctrl keys, Alt its Alt keys. Lifting on the key is a plain tap; dragging down sends nothing. VoiceOver offers each key, and Lock, as actions.
- **Dictate** collects what you say in a growing bubble above the bar (or at the top when the cursor is near the bottom) without typing into the shell while you speak. Tap **Dictate** again to stop and run the final pass (with **Show** and **Undo** when words changed), then tap **Insert** to paste once without Return, **Send** to paste and press Return, **Copy**, or **×** to dismiss (with **Undo**). Starting another take appends to waiting text; multiline text asks before pasting. Each waiting take stays with its pane.
- **Attach** offers **Photo Library**, **Camera**, **Choose File**, and **Canvas**. The file is saved on the host in an owner-only `oppi-ssh-<uid>` folder under `$TMPDIR` (or `/tmp`), and its path is typed without Return. Each file is limited to 32 MB. Oppi never deletes these files.
- **Program Shortcuts** adds buttons for the program in front. A coding agent that reports its status (pi, Claude Code, Codex) gets its own keys, such as Thinking and Model, read from its keybinding file. A shell gets History and Clear.
- **Add Custom Key…** adds a button that sends one key combination, for all programs, the shell, or one agent.

While a coding agent reports its status, the bar's Return key shows as **Send**, and its interrupt key shows as **Stop** while the agent works.

| Touch | Result |
|---|---|
| Tap a link, URL, or path | Opens it ([Links and files](#links-and-files)) |
| Double-tap a word | Copies it |
| Touch and hold, then lift | Marks the word and opens a menu with **Open**, **Copy Link**, **Comment**, **Copy**, and **Paste**. In a program that takes the mouse, such as pi's full-screen view, the menu starts with **Select Text**. |
| Touch and hold, then drag | Selects a range and opens a menu with **Comment** and **Copy** on release. In a program that takes the mouse, the drag goes to the program unless you chose **Select Text** first; when the program marks and copies the text itself, as Claude Code does, the menu opens on what it copied. |
| Drag | Scrolls history. In a program that takes the mouse, it sends wheel steps; in a pager, arrow keys. |
| Hold the space bar and slide | Moves the cursor |

A tap, a scroll, or closing the menu clears the selection.

**Back** is at the bottom left. An orange dot on it means a program, Herdr, or Rex wants you. **Edit Host**, **Disconnect**, and **Reconnect** are in the **…** menu.

### Comment on output

You can comment on terminal output the way you comment on chat text, and send all the comments to the program in one tap.

1. Select text: touch and hold a word, or hold and drag over a range. In a program that takes the mouse, a drag goes to the program. One that copies what you drag over, such as Claude Code, gets the menu when you lift your finger. In one that does not, such as pi's full-screen view, touch and hold, choose **Select Text**, then hold and drag.
2. Choose **Comment**, or the microphone to dictate it. A comment box opens at the selection, with your quick comments. Tap the arrow to stage the comment.
3. While comments are staged, the bar shows the comment count and a **Send** button. Tap the count to see, edit, or remove the comments.
4. Tap **Send**. When a coding agent in front reports that it is idle, done, or working, and it takes bracketed paste, the comments are pasted as one message and Return is pressed. Otherwise the button reads **Paste**: the comments are pasted after you confirm, and Return is not pressed. That includes an agent waiting on a question, where Return would pick an answer. In a program without bracketed paste, each pasted line may run, as the confirmation says.

The comments are sent as one Markdown block that names the host and pane, quotes the selected text, and gives your comment. Only the comments that were sent leave the list. If the terminal is disconnected or the paste is refused, they stay staged and Oppi says why.

Each terminal keeps its own staged comments, and they survive a reconnect and an app restart. A Rex session shares one list across its panes, so you can comment on one pane and send the comments to the agent in another.

### Hardware keyboard

| Keys | Result |
|---|---|
| ⌘C | Copies the selection |
| ⌘V | Pastes. Text with a newline asks first. |
| ⌘K | Clears the screen and local history |
| ⌘. | Esc |
| Option | Meta: Option-B and Option-F move by word |
| Shift-Return | Shift+Enter (a new line in pi) |
| Option-Return | Alt+Enter (a queued follow-up in pi) |

### Passwords

A password prompt on the cursor's line (`sudo`, `su`, `ssh`) turns on the keyboard's secure entry, and the bar shows **Secure Input**. Third-party keyboards, dictation, and keyboard learning then do not see what you type.

**Fill Password** types a saved password at that prompt: the sign-in password of a host with **Save Password** on, or the **Sudo Password** of a host that signs in with a key.

- Every tap asks for Face ID, Touch ID, or the passcode, and names the host.
- Return is not pressed. You decide when to answer.
- It fills whatever program shows the prompt. In a pane that ran `ssh` to another machine, the prompt is that machine's. Read the host name before you approve.

### Links and files

- An `http` or `https` URL opens in the browser chosen in **Settings → General → Open Links**.
- A path opens in Oppi's viewer when the SSH host is also a paired Oppi server. The file is read through that server, not over SSH. A relative path needs the shell to report its folder (OSC 7). On other hosts a path can only be copied.
- **Browse Files Here** opens the Files browser at the shell's folder, under the same conditions.

### Colors, fonts, and images

- The terminal uses **Settings → Text → Code Font** and **Code Text Size**.
- Colors come from the host's [Ghostty](https://ghostty.org) theme when it has one: `theme`, `palette`, `background`, `foreground`, `cursor-color`, and `selection-background` from its Ghostty config. **Terminal Colors** in the host form chooses **Host's Ghostty theme**, **Oppi theme**, or one named theme.
- With no host palette or background, the 16 ANSI colors are the Oppi theme's: grey text such as shell autosuggestions stays readable, and faint text draws at 65%.
- Images sent with the Kitty graphics protocol (`kitten icat`, chafa, timg, Yazi) draw in the grid, but not inside tmux.
- The terminal sets `LC_TERMINAL=Oppi` so the host's shell can detect it.

## Program status and notifications

A program that reports its status, as pi does, shows a status symbol on the bar: blue while working, orange while it waits on you, grey at rest. When a program is blocked, a card over the terminal shows its message; you answer in the terminal.

A program's notification shows as a card for six seconds, and its progress reports draw as a ring around the status symbol. A program's copy goes to this device's clipboard while its terminal is on screen; the host can never read the clipboard. The sequences are listed under [Protocol support](#protocol-support).

## Herdr

When `herdr` is on the host, a button on the bar lists Herdr's workspaces and agents with their status, and turns orange while an agent waits on you. Tap a row to focus that workspace or agent in Herdr. Machines saved in the host's Herdr (`herdr machine add`) show in the same list.

In a terminal that Oppi started in Herdr, **Browse Files Here** and relative paths use the folder of Herdr's focused pane.

## Rex

[Rex](https://www.superlogical.com/rex/docs/) keeps terminal sessions running on a host. Oppi shows a host's Rex sessions and panes, and opens a session as a terminal you can swipe through pane by pane.

### Find your Rex sessions

**Rex** in the sidebar lists every Rex this device reaches, one section each. A section's heading names the machine, then the account, **via Tailscale** or **via SSH**, and how many panes need you.

Each pane row starts with the mark of the coding agent running in it, such as Claude Code, pi, or Codex, found from the processes Rex reports; a shell or other program shows a terminal tile. The row shows the pane's title, its folder, and the program's status. A session with no panes is one line that says **No panes**.

Oppi reaches a Rex in two ways:

| Way | Set it up |
|---|---|
| Through a saved SSH host | Save the host under **Terminal**. Set **Multiplexer** to **Rex** to make tapping the host open its sessions. |
| Straight over Tailscale, without SSH | On the Rex computer run `rex server tailscale on`; `rex server tailscale pair` shows its name. Then add the name with **Add Rex by Tailscale Name…** in **Settings → Terminal → Rex on Your Tailnet**, or turn on **Find Rex on Your Tailnet** there. This device must be on the tailnet as the Tailscale account Rex admits. |

After Oppi has reached a saved host's Rex over SSH once, it uses that Rex's Tailscale address when there is one, with no SSH sign-in, and falls back to SSH when Tailscale does not answer. If Oppi's own Tailscale is on but not connected yet, it waits a few seconds for it to connect first.

- A saved host that needs a password, Face ID, or a trust decision shows **Tap to connect**. The screen never asks by itself.
- If Rex is installed but not running, the section offers **Start Rex**. Listing sessions never starts it.
- **New Session** is in a heading's **…**. Swipe a session for **Rename** and **Close**. A session's **⊕** adds a pane.
- Panes that keep running in no window (`rex block detach`) are listed under **Detached**, after the session's windows, and open like any other pane. A new pane from a detached one opens beside the last pane in a window.

### In a Rex terminal

A Rex terminal stands for the whole session. It has the same keyboard, Dictate, Attach, and links as any terminal, plus:

- **Swipe sideways** to move to the next or previous pane. Swipe past the last pane to open a **New Pane**.
- **The Rex control** at the bottom right shows the pane's icon and status. Tap it for the Rex panel: **This pane** (program status, or what is running where when nothing reports any), **Panes in this session**, and **Sessions**. Touch and hold it for a quick list of panes.
- **In the Rex panel** each pane row shows its running program and folder. Tap a pane to switch to it, swipe left to close a pane or session, or touch and hold a pane for **Interrupt** (Ctrl-C), **New Pane to the Right/Below**, **Close Other Panes**, and **Close Pane** (or hold a session for **Rename** / **Close**). Closing a running program asks first.
- Only the pane on screen takes this screen's size. Showing a pane never moves focus on the host.
- A pane draws with the colors Rex gives its programs, as the Rex app or another client showing the pane set them, so a program that picked dark or light colors reads on what Oppi draws. When Rex sets none, Oppi draws its own theme's dark side, which is what Rex tells programs. **Oppi theme** or a named theme in the host's **Terminal Colors** still applies as chosen.
- If the connection drops, or Rex stops answering, the terminal says **Reconnecting** and comes back by itself where it left off, at once when the network changes or you return to it. It tries for about a minute while it is on screen, then shows **Disconnected** with **Reconnect**. The panes keep running in Rex whatever this device does.
- An error names the Rex it came from, such as `Rex 0.1.0-preview.25, API 24`. Oppi works with Rex API revisions 7 to 24; a Rex outside them says which side to update.

Without SSH, Oppi cannot run commands on that computer: a Rex reached only over Tailscale has no Herdr button, no keybinding files, and no **Edit Host**, and paths can only be copied.

A link `oppi://terminal/rex?session=<id>&block=<id>` opens a pane ([Deep links](deeplinks.md#terminal-links)).

## Connections

- **Leaving the screen** keeps a terminal connected while Oppi is in the foreground. Tap its host again to return to the same shell. With more than one terminal open, **Switch terminal** on the bar lists them.
- **In the background,** the shell keeps running for about 25 seconds. After that Oppi closes the connection, and a terminal that was on screen reconnects when you return.
- **Reconnect** opens a fresh shell and does not replay input. Use tmux or Rex on the host if work must survive a disconnect.
- A terminal ends when you tap **Disconnect**, when the shell or command exits, or when you edit or delete its host.

## Credentials and host trust

- **Saved passwords and sudo passwords** live in this device's Keychain, never synced, behind Face ID, Touch ID, or the passcode. Saving one needs a device passcode. Changing a host's address, port, username, or sign-in method removes them, and **Remove Saved Sudo Password** in the host form removes that one.
- **The device key** is a per-device P-256 SSH key in the Secure Enclave. Signing needs your approval.
- **Trusted host keys** are stored in the Keychain. A changed host key blocks sign-in until you choose **Forget Trusted Key**; verify why the key changed first.
- If the saved host list cannot be read, the **Terminal** page offers **Reset Host List**, which removes it so you can add your hosts again.
- **Approval reuse:** Oppi remembers a Face ID, Touch ID, or passcode approval for 5 minutes, separately for the device key and each host's saved password. Unlocking Oppi with App Lock counts as one. **Fill Password** asks every time.

## Limits

- There is no private-key import, keyboard-interactive sign-in, or port forwarding.
- Supported: Ed25519 and ECDSA host and user keys, Curve25519 and ECDH key exchange, and AES-GCM. RSA-only servers fail with an unsupported-algorithm error.

## Protocol support

| Sequence | Use |
|---|---|
| OSC 7 | The shell's folder, for paths and **Browse Files Here**. Only a `file:` URL from the connection's first host is accepted. |
| OSC 52 | Copy to this device's clipboard: UTF-8 text up to 1 MB. Queries get no reply. |
| OSC 7501 | [Program status](https://www.superlogical.com/rex/docs/build/program-status), revision 0.4. The terminal answers the support query. |
| OSC 9;4 | Progress |
| OSC 9, OSC 777 | Notifications |
| Kitty graphics | Images sent in the escape code (`t=d`) as RGBA, RGB, zlib, or PNG. File and shared-memory mediums are refused, so a host can never make the app open a local file. Unicode placeholders (tmux) do not draw. |
