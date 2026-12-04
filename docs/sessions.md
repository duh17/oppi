# Sessions

A session is one conversation with an agent inside a workspace (a folder on your server). To pair a server first, see [Get started](onboarding.md).

![Session and search](demo/session-combined.png)

## The session list

**All Sessions** shows every session on the active server:

- **Pinned:** Sessions you [pinned](#pins), in your chosen order (more than six fold behind **N More**; **Edit** reorders or unpins).
- **Your Turn:** Sessions waiting on you for an answer, approval, sign-in, or unread result (blocked first).
- **Working:** Busy sessions, plus idle ones waiting on a background job or subagent.
- **Stopped:** Grouped by day.

| Status | Color |
|---|---|
| **Working** | Blue |
| **Needs approval**, **Question**, **Sign-in** | Orange |
| **Error** | Red |
| **Done** | Green until opened on this device, then **Idle** |
| **Stopped** | Grey |

Swipe or hold a row to pin, stop, resume, lock, or delete it. A workspace's list adds a worktree picker and host Pi sessions you can import. Customize row details, icon size, and thread strips in **Settings → Session Rows**.

### Threads

A session that spawned subagents shows a summary strip under its row (active child dots, waiting child name, counts, and total cost). Tap the row to open the parent chat; tap the strip to expand its children.

## Start a session

Open **Quick Session** from the bottom bar of a session list, ⌘N, Control Center, the Action Button, or Shortcuts (**New Session**). Pick:

- workspace and worktree;
- a saved [Agent](agents.md), or none for plain Pi;
- model and thinking level (type `@` in any composer to mention a file or model);
- **Incognito** (eye-slash pill): memory-only session with no transcript, search entry, or resume; deleted when you leave its chat (not offered with an Agent);
- **Durable** or **Classic** ([engine](#durable-sessions)): shown while **Durable Sessions** is on.

## Prompt, steer, follow up, stop

When idle, **Send** starts a turn. While working:

| Mode | Composer says | Does |
|---|---|---|
| **Steering** | Steer agent… | Redirects the current turn |
| **Follow-up** | Queue follow-up… | Queues until this turn finishes |

With an empty composer during a turn, the main button is **Stop**. When the agent asks a question, an Ask card appears above the composer (tap its title to fold it while reading the chat).

In a durable session, a plugin such as [`composer-suggestions`](settings.md#extensions) can suggest up to 3 next messages, shown as chips above the empty composer while the chat is idle. A tap puts the text in the composer to edit; it never sends. Typing or sending hides them.

Tap a tool row to inspect command, output, diff, or file; double-tap for full screen. Tap the chat title for **Copy Session ID**, **Rename** (or enable [`auto-name`](settings.md#extensions)), **Share Session** (previews redactions first), and **Edit Agent** / **Pi Settings**.

## Siri, Shortcuts, and the share sheet

- **Siri:** Say `"Start a session in Oppi"` (optionally `"in <workspace>"`) and confirm. Name a saved Agent to target it directly: `"Talk to Coder in Oppi"` / `"Call Coder in Oppi"` starts [Live Voice](#voice); `"New Coder session in Oppi"` / `"Open Coder in Oppi"` opens Quick Session. Give Agents distinct names across servers so Siri can tell them apart.
- **Shortcuts:** **New Session** opens Quick Session (optional mode, Agent, workspace, text, image). **Ask Pi** starts a session in the background.
- **Share sheet:** Share text, URLs, images, or files to Oppi and pick a workspace.

None of these send to a model provider until you have allowed that provider in the app ([Privacy](privacy.md#ai-sharing-consent)).

## Attach files and photos

Tap **+** in the composer for **Photo Library**, **Camera**, **Choose File**, or **Canvas**. Attachments upload on send (cancel before sending to upload nothing). Images go to the model; videos and other files save into the workspace. Tap a failed-upload badge to retry. Size caps are optional ([Attachment uploads](server-admin.md#attachment-uploads)).

## Review what changed

The chat top bar and **…** menu open four panels (sheet on iPhone, side column on iPad; customize bar buttons in **Settings → Chat → Top Bar**):

- **Git:** Branch, changed files, and commit graph. Worktree sessions open on **This worktree**; main-checkout sessions open on **This session** (files touched by `edit`/`write`) with **All changes** for the whole checkout.
- **Files:** Checkout browser and search with changed-file indicators; hold a file to share, open, copy path, or pin.
- **Outline:** Message jump list, plus **Tree** for session branches.
- **Context:** Context-window usage and exact prompt breakdown in tokens (**Whole prompt**, **Base prompt**, **Oppi additions**, `AGENTS.md`, Skills, tools, MCP servers, and extensions—on-demand MCP tools are listed by server name/description only). Tap a section to inspect or toggle it; reload runs `/reload` (asks first because it invalidates the prompt cache).

**Comments:** Select text in a message, file, or diff and choose **Comment** to attach staged review comments to your next message. File links open in [viewers](viewers.md).

## Pins

Pin sessions, folders, files, web pages, [live streams](live-streams.md), and pinnable [chat views](extensions/views.md#chat-views) from row menus, chat/viewer **…** menus, iPad pane menus, or by holding a link.

**Pinned** in the sidebar displays pinned sessions as live status cards, streams with live state, and everything else as preview tiles. Hold a pin to **Unpin** or **Rename…**. Pins sync across paired devices via the server.

A Markdown or Org file's tile shows the top of its page and, under its name, the file's summary: Org `#+SUMMARY:` (else `#+DESCRIPTION:`), or Markdown front matter `summary:` (else `description:`). Without one, the tile says when the file last changed. Files over 256 KB show no page. A tile never loads a page's live data (`datasource:` blocks): those blocks show as they do before you choose Load live data in the reader.

A folder is pinned once. Pinning a folder you already pinned another way, from a workspace, by its path in your home folder, or through a link to it, keeps the pin you already have. If you already had two pins of one folder, the first one stays.

On the server's Mac, you or an agent can manage the same list with `oppi pin`: `list` shows each pin's position and status, `add` takes an `oppi://` [link](deeplinks.md), a file or folder in your home folder, a web page URL, or a session id, and `rename`, `move --to <position>`, and `remove` name a pin by its id or label. Run `oppi pin --help` for details.

## Voice

- **Dictation:** Tap the composer mic (**Settings → Voice & Dictation → Dictation Engine**: **On-device** via Apple speech, or **Server** via your [STT backend](server-admin.md#voice)). Calls or interruptions stop recording and keep your text.
- **Read aloud:** Finished replies show a speaker button when a [TTS backend](server-admin.md#voice) is configured.
- **Live Voice** (**Settings → Experiments → Live Voice**): Starts an in-app voice call (continues locked or in the background; pauses for phone calls or Siri; pauses dictation and read aloud). Launch from Control Center, the Action Button, or Siri.

## Durable sessions

New sessions run on **Classic** (Pi's own runtime) unless **Durable Sessions** is turned on. Classic receives bug fixes and Pi updates; new session features land on **Durable**.

A **durable** session (**∞** badge) saves each turn as it executes and resumes interrupted work after a server restart without resending your message. Stay on Classic for:

- **Pi extensions** without a [plugin](extensions/plugins.md) (durable sessions run plugins, not Pi extensions or Pi prompt templates).
- **Incognito** sessions and sessions imported from terminal Pi (always Classic).

Choosing an engine:

- **Server default:** **Server Settings → Durable Sessions** (off by default; CLI: `oppi config set experimental.serverDurable true` + restart). Turning it off keeps existing durable sessions working.
- **Device default:** While Durable Sessions is on, turn off **Server Settings → Start Sessions as Durable** to default Quick Session on this device to Classic.
- **Per session:** Tap the **∞ Durable / Classic** pill in Quick Session, or pass `--engine durable|classic` to `oppi session create` / `oppi schedule create`.
- **Per Agent:** Set **Launch Constraints → Engine → Durable** ([Agents](agents.md#launch-constraints)).

Both engines support branching via **Outline → Tree** (Classic can also summarize the previous branch) and forking into a new session.

### Composer pills: Subagents, Jobs, and Live

Durable sessions show live status pills above the composer (built as [chat views](extensions/views.md#chat-views)):

- **Subagents** (with `subagents` plugin or Agent **Subagents** switch): Shows counts for failed, waiting, or working child sessions. Tap to inspect **Needs You** (dismiss or clear failures), **Working** (current activity, model, elapsed time, **Stop**), and **Recent**; tap a row to open the child, or expand for its latest answer, session ID, and worktree branch. Children can run in their own Git worktrees. If a child's worktree was removed (its branch landed, or cleanup took it), opening the child shows that once, and **Resume** (or `oppi session resume`) puts the worktree back at the same path: on its branch if that still exists, else on a new branch of the same name from the commit the branch landed as, or from the main checkout's HEAD. The child is told what it was restored from; work it had not committed is gone. An agent can also start a child in another host workspace (`subagent` spawn with `workspace`, by id or unique name): the child runs in that workspace's folder or a worktree of it, and still appears in this pill and reports back to its parent. Inter-session messages display as cards naming the sender.
- **Jobs** (with `background-jobs` plugin): Long `bash` commands move to the background and report back when done. Shows running and failed counts; tap for **Running** (folder, CPU, memory, listening ports with one-tap open for non-localhost ports, timeout, **Stop**, tail + **Full output**) and **Finished** (exit code, duration, **Clear Finished**). Sandbox jobs run inside the VM and report no host CPU/memory/ports.
- **Live** (with `live-streams` plugin): Appears while the session or one of its plugins publishes a [live stream](live-streams.md#watch); tap to watch in the drawer or expand full screen / side pane.

### What the agent can read

Durable `read` also accepts read-only internal URLs (scoped to the current workspace/session): `agent://<id>` (child's latest answer), `history://<id>` (same-workspace transcript), `proc://<id>` (background job output), `mcp://<resource-uri>` (MCP resource), and `ssh://[user@]host/<path>` (host sessions only, never sandbox). In the app, `proc://` links open job output beside the chat.

## After a server restart

Running sessions resume automatically when the server restarts: durable sessions continue their interrupted turn, while Classic sessions receive a short continuation prompt (your own message or **Stop** takes priority). Incognito and Mirror sessions do not resume. For zero-interruption restarts, see [Restart](server-admin.md#restart).
