# Terminal

**Terminal** opens an SSH shell straight from your iPhone or iPad to a host saved on the device. No Pi Roam or Oppi server needed. A host can also open into [Herdr](#herdr), tmux or [Rex](#rex).

## Set up a host

1. Open **Terminal** in the sidebar and tap **＋**.
2. Enter the host, port (22) and username. The host needs Remote Login (macOS) or `sshd`.
3. Choose **Password** (asked on connect; **Save Password** is optional) or **This Device's Key** (add the public key to `~/.ssh/authorized_keys` on the host).
4. Tap **Connect**. **Compare the host-key fingerprint with the host's own** and trust it only if they match; on a Mac, `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` prints it. Oppi sends no credentials before you trust the key.

**Run on Connect** runs one command instead of a login shell, and the connection ends with it. **Multiplexer** fills it in: Herdr, `tmux new -A -s main`, or the host's [Rex sessions](#rex).

From a chat or a project's title menu, **Terminal** opens that folder on the saved host matching the server's address (in Herdr or tmux if the host uses them).

## Type and touch

Pick the bar's buttons in **Settings → Terminal → Bottom Bar**.

- **Type in Terminal** shows the keyboard with Esc, Ctrl, Alt, Tab and arrows. Tap Ctrl or Alt for one key, double-tap to lock. Hold a key for more.
- **Dictate** collects your words in a bubble. Nothing is typed until you tap **Insert** (no Return) or **Send** (with Return).
- **Attach** saves a photo or file (up to 32 MB) on the host, in an `oppi-ssh-<uid>` folder under `$TMPDIR` or `/tmp`, and types its path. Oppi never deletes these files.
- A coding agent that reports its status (pi, Claude Code, Codex) gets its own shortcut keys. **Add Custom Key…** adds more.

| Touch | Result |
| --- | --- |
| Tap a link or path | Opens it ([Links and files](#links-and-files)) |
| Double-tap a word | Copies it |
| Hold and lift | Menu: **Open**, **Copy**, **Comment**, **Paste** |
| Hold and drag | Selects a range |
| Drag | Scrolls |
| Hold the space bar and slide | Moves the cursor |

In a program that uses the mouse, choose **Select Text** from the menu first.

### Comment on output

Select text, choose **Comment** (or dictate it), and stage it. **Send** pastes all comments as one message with what you quoted, and presses Return only when a coding agent reports it can take it. Otherwise the button reads **Paste**, asks first and doesn't press Return. In a program without bracketed paste, each pasted line may run.

### Hardware keyboard

| Keys | Result |
| --- | --- |
| ⌘C / ⌘V | Copy / paste (asks first on a newline) |
| ⌘K | Clear screen and local history |
| ⌘. | Esc |
| Option | Meta |
| Shift-Return / Option-Return | Shift+Enter / Alt+Enter |

### Passwords

At a `sudo`, `su` or `ssh` password prompt, the keyboard turns secure. **Fill Password** types a saved sign-in or **Sudo Password** after Face ID, Touch ID or your passcode each time, without Return. It fills whatever program shows the prompt, even on another machine: read the host name before you approve.

### Links and files

A web link opens in the browser set under **Settings → General → Open Links**. A path opens in Oppi only when the SSH host is also a paired Oppi server; on other hosts you can copy it. Relative paths and **Browse Files Here** need the shell to report its folder (OSC 7).

## Herdr

With `herdr` on the host, a bar button lists its workspaces and agents, and turns orange while one waits on you.

## Rex

[Rex](https://www.superlogical.com/rex/docs/) keeps sessions running on a host. **Rex** in the sidebar lists them, through a saved SSH host or straight over Tailscale without SSH:

- **SSH:** save the host and set **Multiplexer** to **Rex**.
- **Tailscale:** on the computer, run `rex server tailscale on` (`rex server tailscale pair` shows the name), then open **Settings → Terminal → Rex on Your Tailnet**. The device must be signed in to the Tailscale account Rex allows.

Each Rex terminal is a whole session: swipe sideways between panes, and use the Rex control at the bottom right for panes and sessions. Closing a running program asks first. Over Tailscale alone, there's no Herdr button, you can't edit the host, and paths can only be copied. Oppi works with Rex API revisions 7 to 24. `oppi://terminal/rex?session=<id>&block=<id>` opens a pane ([Deep links](deeplinks.md)).

## Connections

A terminal stays connected while Oppi is in front. In the background it lasts about 25 seconds, then reconnects when you return. **Reconnect** opens a fresh shell, so use tmux or Rex for work that must survive.

## Credentials and host trust

- Saved passwords stay in this device's Keychain, never synced, behind Face ID, Touch ID or your passcode. Changing a host's address, port, username or sign-in removes them.
- The device key is a P-256 SSH key in the Secure Enclave.
- A changed host key blocks sign-in until you choose **Forget Trusted Key**. Find out why it changed first.
- One approval lasts 5 minutes for the key and saved password; unlocking with App Lock counts. **Fill Password** asks every time.

## Limits

No private-key import, keyboard-interactive sign-in or port forwarding. Uses Ed25519 and ECDSA keys, Curve25519 and ECDH, and AES-GCM; RSA-only servers fail. The terminal uses the host's Ghostty colors if it has a theme.

## Protocol support

| Sequence | Use |
| --- | --- |
| OSC 7 | The shell's folder (`file:` URLs of the first host only) |
| OSC 52 | Copy to the device's clipboard, 1 MB; never read |
| OSC 7501 | [Program status](https://www.superlogical.com/rex/docs/build/program-status) |
| OSC 9;4 | Progress |
| OSC 9, OSC 777 | Notifications |
| Kitty graphics | Images sent in the escape code (not from files; not in tmux) |

The terminal sets `LC_TERMINAL=Oppi`.
