# Sessions

> **With an Oppi server.** On Pi Roam: [Using Oppi with Pi Roam](using-pi-roam.md).

A session is one conversation with an agent inside a workspace (a folder on your server). To pair a server first, see [Get started](onboarding.md).

## The session list

**All Sessions** shows every session on the active server, each with its workspace's name:

- **Pinned:** Sessions you [pinned](#pins), in your chosen order (more than six fold behind **N More**; **Edit** reorders or unpins).
- **Your Turn:** Sessions waiting on you for an answer, approval, sign-in, or unread result (blocked first), and top-level sessions that stopped on an error, with the error's first line under the name until you dismiss it. A subagent that stopped on an error counts as an error on its thread's strip instead, after the working ones, until you open it, it runs again, three others end after it, or a day passes; its own row keeps saying Error.
- **Working:** Busy sessions, plus idle ones waiting on a background job or subagent.
- **Stopped:** Grouped by day.

| Status | Color |
|---|---|
| **Working** | Blue |
| **Needs approval**, **Question**, **Sign-in** | Orange |
| **Error** | Red |
| **Done** | Green until opened on this device, then **Idle** |
| **Stopped** | Grey |

Swipe or hold a row to pin, stop, resume, lock, or delete it. **Dismiss** on a session that stopped on an error clears the error, and the session moves to Stopped; `oppi session dismiss <id>` does the same, and stopping a session dismisses its error too. A workspace's list adds a worktree picker and host Pi sessions you can import. Customize row details, icon size, and thread strips in **Settings → Session Rows**.

### Import a terminal Pi session

A workspace's list shows Pi sessions you started in a terminal whose folder is inside that workspace. Tap one to import it; from the server's Mac, `oppi session import` does the same and prints the session id:

```bash
oppi session import ~/.pi/agent/sessions/<folder>/<session>.jsonl --workspace <workspace>
oppi session import <pi-session-id> --workspace <workspace> --json
```

`--workspace` takes an id or unique name; without it, the CLI infers the workspace from the current directory. `--worktree`, `--name`, and `--model` set the worktree and override the imported session's name or model. The file must be a Pi session JSONL under `~/.pi/agent/sessions/`, and its working directory must be the workspace folder or inside it. `oppi session list --workspace <workspace> --json` shows each importable local session's `pi_session_id`. Importing a file that is already imported returns that session instead of adding a second one.

An import is **Classic** unless you pass `--engine durable` or the server is [durable-only](#durable-only-servers), whatever **Durable Sessions** says:

- **Classic** keeps the file as the session's own: the terminal and the app can both continue it.
- **Durable** copies the file's current branch into a new durable session as finished history: messages, tool calls and their results (diffs, Ask answers), images, and compactions show as they were recorded, and no model runs. Each answer keeps the model that wrote it; your next message uses `--model`, else the model the branch last used while you are signed in to its provider, else the server's default model. Pi custom messages and branch summaries show as notices, and what Pi hides stays hidden. Files over 64 MB are refused. The file is never changed, and a later terminal turn does not reach the copy. Pi's own prompt, model and thinking-level switches, extension state, and labels are not copied, nor are branches you left.

### Threads

A session that spawned subagents shows a summary strip under its row (active child dots, waiting child name, counts, and total cost). Tap the row to open the parent chat; tap the strip to expand its children.

## Start a session

Open **Quick Session** from the bottom bar of a session list, ⌘N, Control Center, the Action Button, Spotlight, or Shortcuts (**New Session**) to start a session without opening a workspace first. Pick:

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

With an empty composer during a turn, the main button is **Stop**. When the agent asks a question, it opens on the composer, and the field takes your answer.

- An answer with an arrow is sent by a tap. One with a circle or box, such as a picture or one of several questions, is marked by a tap and sent with the send button.
- What you type is your own answer or, beside a pick, a remark to it. A tap never discards it.
- Tap a picture or file to see it large.
- **Skip** passes over one of several questions. **Decline** refuses all of them.
- Tap the question's title to fold it while reading the chat. The field still takes your answer. Your message draft comes back once the question is settled.

In a durable session, a plugin such as [`composer-suggestions`](settings.md#extensions) can suggest up to 3 replies, shown as chips above the empty composer while the chat is idle or while a single-question Ask card allows a typed answer. A tap puts the text in the composer to edit; it never sends. Typing or sending hides them.

Tap a tool row to inspect command, output, diff, or file; double-tap for full screen. A chat's **…** has **Pin Session**, **Rename** (or enable [`auto-name`](settings.md#extensions)), **Copy Session ID**, **Share Session** (previews redactions first; shown when the server has GitHub CLI installed and signed in, since a share is a secret gist), and **Edit Agent** / **Pi Settings**.

## Siri, Shortcuts, and the share sheet

- **Siri:** Say `"Start a session in Oppi"` (optionally `"in <workspace>"`) and confirm. Name a saved Agent to target it directly: `"Talk to Coder in Oppi"` / `"Call Coder in Oppi"` starts [Live Voice](#voice); `"New Coder session in Oppi"` / `"Open Coder in Oppi"` opens Quick Session. Give Agents distinct names across servers so Siri can tell them apart.
- **Shortcuts:** **New Session** opens Quick Session (optional mode: Message, Dictation, or Live Voice; Agent, workspace, text, image). **Ask Pi** starts a session in the background.
- **Share sheet:** Share text, URLs, images, or files to Oppi and pick a workspace.

None of these send to a model provider until you have allowed that provider in the app ([Privacy](privacy.md#ai-sharing-consent)).

## Attach files and photos

Tap **+** in the composer for **Photo Library**, **Camera**, **Scan Object**, or **Choose File**. On a Pi Roam, **+** also has [**Canvas**](pi-roam.md#canvas). Attachments upload on send (cancel before sending to upload nothing). Images go to the model; videos and other files save into the workspace. Tap a failed-upload badge to retry. Size caps are optional ([Attachment uploads](server-admin.md#attachment-uploads)).

**Scan Object** (iPhone and iPad models with LiDAR, such as the Pro models) walks you around an object with Apple's Object Capture: tap **Continue** to find the object, **Start Capture**, and move slowly around it. When a pass completes, tap **Scan Another Side** (flip the object or keep it as it is) or **Finish**. The device then builds a USDZ model at real-world scale, which attaches like a chosen file (`scan-2026-12-17-142305.usdz`) and adds a line with its size in millimetres to your message, which you can edit before sending. Once sent, the scan opens in the [3D viewer](viewers.md#3d-models). Keep Oppi open while the model builds; **Cancel** stops at any step.

## Review what changed

**+** beside the chat's name opens its views, each as a tab: over the chat on iPhone, in a side column on iPad. A plugin's views and what the chat made are there too. A check marks an open one, and **+2** says that two open ones have no room in the bar. When the chat makes something, or a plugin adds a view, **+** shows its symbol for a moment and keeps a dot until you open it; it stands first in the menu, under **New**. Tap a tab to show it, hold it to close it or the others. **…** at the right acts on what is shown: the file, the page, or the chat itself. The ring around the chat's icon is how full its context window is. **Edit Views…** in **+** (also **Settings → Chat → Top Bar**) sets their order and gives some a button in the bar. On an iPhone Duo's outer display, wherever its bar stands at the side, and in a split pane there is no **+**: the same views open from the bar's buttons and from **…**, and the ring is a button that opens **Session Info**.

- **Changes:** Branch, changed files, and commit graph. Worktree sessions open on **This worktree**; main-checkout sessions open on **This session** (files touched by `edit`/`write`) with **All changes** for the whole checkout.
- **Files:** Checkout browser and search with changed-file indicators; hold a file to share, open, copy path, or pin.
- **Outline:** Message jump list, plus **Tree** for session branches.
- **Session Info:** Context-window usage and exact prompt breakdown in tokens (**Whole prompt**, **Base prompt**, **Oppi additions**, `AGENTS.md`, Skills, tools, MCP servers, and extensions—on-demand MCP tools are listed by server name/description only). Tap a section to inspect or toggle it; reload runs `/reload` (asks first because it invalidates the prompt cache).

**Comments:** Select text in a message, file, or diff and choose **Comment** to attach staged review comments to your next message. On a [Pi Roam](pi-roam.md), comments on a diff under **All changes** or a commit are those of Pi Roam's Changes pane: they show on both sides, and **Send** gives them to the agent. File links open in [viewers](viewers.md).

## Pins

Pin sessions, folders, files, web pages, [live streams](live-streams.md), and pinnable [chat views](extensions/views.md#chat-views) from row menus, chat/viewer **…** menus, iPad pane menus, or by holding a link.

**Pinned** in the sidebar displays pinned sessions as live status cards, streams with live state, and everything else as preview tiles. Hold a pin for **Open** (on a wide iPad window, **Open in New Pane** and **Open in Pane**), **Move to Group**, **Rename…** or **Unpin**; on iPad, drag it into a pane. A web page's tile shows the page's own title unless you renamed the pin. A pin whose file, folder, session or workspace is gone draws dimmed, and tapping it offers **Remove Pin**. Pins sync across paired devices via the server.

Pinned can sort pins into groups:

- **Groups:** Hold a pin and choose **Move to Group ▸ New Group…** to start one. Pins in no group come first, without a heading. A group's **⋯** (or right-click its heading with a pointer) renames it, switches its **Layout** between **Tiles** and **Rows**, moves it up or down, or deletes it; deleting a group keeps its pins, in no group. Tap a heading to fold the group; each device keeps its own folds.
- **Edit:** Drag pins within a group and between groups, then tap **Done**.
- **Segments:** A segment is a set of groups. A group's **⋯** has **Edit Segments…**, which adds segments and, from a segment's menu or swipe, moves or deletes one; tap a segment to rename it or choose its groups. With one or more, a switcher above the list shows **All** or one segment's groups; each device remembers its choice.

A group has a name of 1 to 40 characters, unlike any other group's. Pinned keeps at most 20 groups and 10 segments.

A Markdown or Org file's tile shows the top of its page and, under its name (in a group drawn as rows, under the row's title), the file's summary: Org `#+SUMMARY:` (else `#+DESCRIPTION:`), or Markdown front matter `summary:` (else `description:`). Without one, it says when the file last changed. Files over 256 KB show no page. A tile never loads a page's live data (`datasource:` blocks): those blocks show as they do before you choose Load live data in the reader.

A folder is pinned once. Pinning a folder you already pinned another way, from a workspace, by its path in your home folder, or through a link to it, keeps the pin you already have. If you already had two pins of one folder, the first one stays.

On the server's Mac, you or an agent can manage the same list with `oppi pin`: `list` shows each pin's position and status, `add` takes an `oppi://` [link](deeplinks.md), a file or folder in your home folder, a web page URL, or a session id, and `rename`, `move --to <position>`, and `remove` name a pin by its id or label. Run `oppi pin --help` for details. Unpinning a pin also takes it out of its group.

Groups and segments are Pinned's own, changed with `oppi view run oppi.pinned <action> field=value …`. Name a pin by its id, label or name as Pinned shows it, and a group or segment by its name:

| Action | Input | Does |
|---|---|---|
| `group-add` | `name=` `[layout=tiles\|rows]` `[pin=]` | Adds a group last, with that pin in it |
| `group-rename` | `group=` `name=` | Renames a group |
| `group-layout` | `group=` `layout=tiles\|rows` | Draws a group as tiles or rows |
| `group-move` | `group=` `to=<position>` | Moves a group to a position, from 1 |
| `group-remove` | `group=` | Deletes a group; its pins stay, in no group |
| `pin-group` | `pin=` `[group=]` | Moves a pin last into a group, or with no `group` out of every group |
| `segment-add` | `name=` `[groups=a,b]` | Adds a segment of those groups |
| `segment-set` | `segment=` `[name=]` `[groups=a,b]` | Renames a segment, sets its groups, or both |
| `segment-move` | `segment=` `to=<position>` | Moves a segment to a position, from 1 |
| `segment-remove` | `segment=` | Deletes a segment; its groups stay |

```bash
oppi view run oppi.pinned group-add name=Oppi pin=release-preflight.md
oppi view run oppi.pinned group-layout group=Oppi layout=rows
oppi view run oppi.pinned segment-add name=Work groups=Oppi,Agents
oppi view show oppi.pinned --page segment/<id>   # one segment; ids from oppi view show oppi.pinned --json
```

## Voice

- **Dictation:** Tap the composer mic. [Voice & Dictation](settings.md#voice--dictation) chooses the engine (on-device **Apple** or **Cohere Nano**, or your server's [STT backend](server-admin.md#voice)) and how the final pass shows the words it changed. An answered call or another interruption stops recording and keeps your text, and a notice says when the headset or another app took the microphone.
- **Read aloud:** Finished replies show a speaker button when a [TTS backend](server-admin.md#voice) is configured.
- **Live Voice** (**Settings → Experiments → Live Voice**): Starts an in-app voice call (continues locked or in the background; pauses for phone calls or Siri; pauses dictation and read aloud). Launch from Control Center, the Action Button, or Siri.

## Durable sessions

New sessions run on **Classic** (Pi's own runtime) unless **Durable Sessions** is turned on. Classic receives bug fixes and Pi updates; new session features land on **Durable**.

A **durable** session (**∞** badge) saves each turn as it executes and resumes interrupted work after a server restart without resending your message. Stay on Classic for:

- **Pi extensions** without a [plugin](extensions/plugins.md) (durable sessions run plugins, not Pi extensions or Pi prompt templates).
- **Incognito** sessions.
- **Terminal Pi sessions** you want to keep continuing from the terminal (a durable import is a copy).

Choosing an engine:

- **Server default:** **Server Settings → Durable Sessions** (off by default; CLI: `oppi config set experimental.serverDurable true` + restart). Turning it off keeps existing durable sessions working.
- **Device default:** While Durable Sessions is on, turn off **Server Settings → Start Sessions as Durable** to default Quick Session on this device to Classic.
- **Per session:** Tap the **∞ Durable / Classic** pill in Quick Session, or pass `--engine durable|classic` to `oppi session create` / `oppi schedule create`.
- **Per Agent:** Set **Launch Constraints → Engine → Durable** ([Agents](agents.md#launch-constraints)).

Both engines support branching via **Outline → Tree** (Classic can also summarize the previous branch) and forking into a new session.

### Tools and code mode

When a durable session has `codemode`, the model is offered five tools directly: `read`, `write`, `edit`, `bash`, and `codemode`, plus any tool a script cannot call (such as `fresh_start`). Every other tool (a plugin's such as `ask`, the subagent and background job tools, an extension's, and every MCP server's whatever its [exposure](mcp.md#exposure)) is called from a `codemode` script, as `await tools.<name>(args)`. The prompt lists those tools and their namespaces in one line each, and a script looks one up with `api("<namespace>")`, `api("<tool>")`, or `api({ query })` before calling it. A call resolves to the tool's typed value when it declares one, else to its text. This keeps every request's tool list short, whatever plugins and servers you add.

- Tools with several actions are one tool per action in a namespace named after the old tool: `subagent__spawn`, `subagent__send`, `subagent__wait`, `subagent__stop`, `subagent__list` (namespace `subagent`), and `background_job__start`, `background_job__cancel` (namespace `background_job`).
- A tool list that names a namespace grants or excludes all its tools: `oppi session create --tools read,bash,background_job`, a subagent spawn's `tools` or `excludeTools` (such as `["read", "subagent"]`), and lists saved before the split. In a spawn's `tools`, a tool that scripts call brings `codemode` with it. A durable Agent with its own Pi tool set gets `codemode` when it turns on **Ask**, **Notify**, **Subagents**, a plugin, or an MCP server, unless a spawn excludes `codemode`; its tools are then offered directly.
- Without `codemode` (turned off under **Agents → Pi → Tools**, or by an Agent that does not name it and reaches no other tool), every tool is offered directly, as before.
- The server runs at most 32 scripts at once across all sessions. A script that waits only on you (an `ask`), on a subagent, or on a `bash` job doesn't count. When all 32 places are taken, the next script, or one that goes on after waiting, waits for its turn. **Stop** and the script's own time limit still end it there.
- **Classic** sessions are unchanged: every tool is offered directly.

### When a model fails

A durable run that fails on its model (an error, a quota, a 429, or a model that is not available) leaves a **Run failed** row with **Switch model…**. Pick a model: the session switches to it, a **Switched to** row says from what and why, and the failed message is answered. If you sent something since, the switch alone applies and your newer message runs on the new model. The switch stays with the session; switch back with the model picker.

An Agent's **Fallback Models** ([Agents](agents.md#create-and-edit-an-agent)) do this without you: when a run fails on a quota, rate limit or 429 after its retries, the session switches to the next model on the list and retries, leaving a **Switched to** row each time. Each model is tried once per failed request; when the list runs out, the **Run failed** row offers **Switch model…**. Oppi never picks a model you did not list.

### Durable-only servers

A server set up with `oppi config set profile durable-only` (and a restart) runs only durable sessions, for a deploy such as a cloud container with no terminal Pi. Durable Sessions is always on there, and the app leaves out what the server cannot run:

- no **∞** badge on session rows, no **Durable / Classic** pill in Quick Session, no **Engine** constraint in the Agent editor, and no **Durable Sessions** switches in **Server Settings**;
- no **Incognito** pill;
- no terminal Pi sessions to import in a workspace's list; `oppi session import` brings a session file in as a durable copy;
- no Oppi Mirror: a terminal Pi cannot connect;
- no **Resume** or fork of a classic session the server already had, which still opens to read;
- no Pi extensions without a plugin in **Settings → Extensions** or an Agent's plugin list, since only Classic loads them.

Nothing is deleted: remove `profile` from `config.json` and restart to get it all back.

### Composer pills: Subagents, Jobs, and Live

Durable sessions show live status pills above the composer (built as [chat views](extensions/views.md#chat-views)):

- **Subagents** (with `subagents` plugin or Agent **Subagents** switch): Shows counts for failed, waiting, or working child sessions, and a quiet grey `N done` once every child has finished. It lists the children of the subagent tools and every session launched with this chat as its parent (`oppi agent launch`, `oppi session create` from inside the chat). Tap to inspect **Needs You** (dismiss or clear failures), **Working** (current activity, model, elapsed time, **Stop**), and **Recent**; tap a row to open the child, or expand for its latest answer, session ID, and worktree branch. Children can run in their own Git worktrees. If a child's worktree was removed (its branch landed, or cleanup took it), opening the child shows that once, and **Resume** (or `oppi session resume`) puts the worktree back at the same path: on its branch if that still exists, else on a new branch of the same name from the commit the branch landed as, or from the main checkout's HEAD. The child is told what it was restored from; work it had not committed is gone. An agent can also start a child in another host workspace (`subagent__spawn` with `workspace`, by id or unique name): the child runs in that workspace's folder or a worktree of it, and still appears in this pill and reports back to its parent. Inter-session messages display as cards naming the sender.
- **Jobs** (with `background-jobs` plugin): Long `bash` commands move to the background and report back when done. Shows running and failed counts; tap for **Running** (folder, CPU, memory, listening ports with one-tap open for non-localhost ports, timeout, **Stop**, tail + **Full output**) and **Finished** (exit code, duration, **Clear Finished**). Sandbox jobs run inside the VM and report no host CPU/memory/ports.
- **Live** (with `live-streams` plugin): Appears while the session or one of its plugins publishes a [live stream](live-streams.md#watch); tap to watch in the drawer or expand full screen / side pane.

### What the agent can read

Durable `read` also accepts read-only internal URLs (scoped to the current workspace/session): `agent://<id>` (child's latest answer), `history://<id>` (same-workspace transcript), `proc://<id>` (background job output), `mcp://<resource-uri>` (MCP resource), and `ssh://[user@]host/<path>` (host sessions only, never sandbox). In the app, `proc://` links open job output beside the chat.

## After a server restart

Running sessions resume automatically when the server restarts: durable sessions continue their interrupted turn, while Classic sessions receive a short continuation prompt (your own message or **Stop** takes priority). The server accepts connections before they are back and resumes them in the background; opening one resumes it first. Incognito and Mirror sessions do not resume. For zero-interruption restarts, see [Restart](server-admin.md#restart).
