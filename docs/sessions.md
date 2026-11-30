# Sessions

A session is one conversation with an agent, in a workspace: a folder on your server. To pair a server first, see [Get started](onboarding.md).

![Session and search](demo/session-combined.png)

## The session list

**All Sessions** lists every session on the active server:

- **Pinned**: the sessions you [pinned](#pins), in your order, one line each with its status. A pinned session is listed only here, and its thread stays in its thread strip until you open it there. With more than six pins, all but the first five fold behind **N More**. **Edit** reorders and removes pins.
- **Your Turn**: sessions waiting on you for an answer, an approval, a sign-in, or a result you have not opened. Blocked sessions come first.
- **Working**: busy sessions, and sessions that a background job or a subagent will wake.
- Stopped sessions follow, grouped by day.

| Status | Color |
|---|---|
| **Working** | Blue |
| **Needs approval**, **Question**, **Sign-in** | Orange |
| **Error** | Red |
| **Done** | Green until you open the session on this device; then it reads **Idle** |
| **Stopped** | Grey |

Swipe a row, or touch and hold it, to pin, stop, resume, lock, or delete the session. A workspace's own list has the same rows, and its **Pinned** lists only that workspace's sessions, from any worktree. It adds the worktree picker and the host's Pi sessions, which you can import.

**Settings → Session Rows** chooses the details a row shows (model, time, context usage, cost, files touched, compactions), the icon size, and with **Agent Summary** whether the thread strip shows.

### Threads

A session that started subagents is one row with a strip under it. The strip names the child that needs you, shows one dot for each active child (blue working, orange needs you, red error), and counts the idle and stopped ones with the thread's cost.

- Tap the row to open its chat.
- Tap the strip to list the thread's sessions under the row. Stopped ones fold behind an **N Stopped** row.

## Start a session

**Quick Session** opens a composer without creating a session yet. Open it from the message bar at the bottom of a session list, with ⌘N, from Control Center or the Action Button, or with the Shortcuts **New Session** action. Choose:

- the workspace and worktree;
- an [Agent](agents.md), or none for plain Pi;
- the model and thinking level. Type `@` in any composer to mention a file or a model;
- **Incognito** (the eye-slash pill): the session lives in server memory only, with no transcript, search entry, or resume after a restart. Leaving its chat deletes it. Not offered with an Agent selected;
- **Durable** or **Classic**, the [engine](#durable-sessions) the session runs on. While Durable Sessions is on, the pill shows and starts on **∞ Durable**.

## Prompt, steer, follow up, stop

When the session is idle, **Send** starts a turn. While the agent works, choose how the next message is sent:

| Mode | Composer says | What it does |
|---|---|---|
| **Steering** | Steer agent… | Guides the current turn. |
| **Follow-up** | Queue follow-up… | Waits until this turn ends. |

With an empty composer during a turn, the main button is **Stop**. When the agent asks a question, an Ask card shows above the composer and the composer answers it. Tap the card's title to fold it so you can read the chat behind it; your selections stay.

Tap a tool row to see its command, output, diff, or file; double-tap it for full screen.

Tap a chat's title for the session's menu: **Copy Session ID**, **Rename** (a session has no name until you give it one, or turn on [`auto-name`](settings.md#extensions)), **Share Session** (a sheet previews what is redacted before you share), and **Edit Agent**, or **Pi Settings** for a session without an Agent.

## Siri, Shortcuts, and the share sheet

- **Siri:** "Start a session in Oppi", optionally followed by "in" and a workspace name. Siri shows the prompt, workspace, and server for you to confirm before anything is sent.
- **Siri with an Agent:** name a saved Agent. "Talk to Coder in Oppi" or "Call Coder in Oppi" starts a [Live Voice](#voice) call with it; "New Coder session in Oppi" or "Open Coder in Oppi" opens Quick Session with it. The workspace is the one Quick Session picks for that Agent. Renaming or archiving an Agent in Oppi reaches Siri right away, and so does pairing or removing a server. An Agent added or renamed anywhere else reaches Siri when Oppi next lists Agents (the Agents tab or Quick Session); one archived elsewhere leaves Siri the next time Oppi starts. A server that does not answer within 5 seconds is left out of Siri's Agent and workspace names, and out of the Shortcuts Agent and workspace pickers, until the next time they are read. Agents on two servers that share a name sound the same to Siri, so give one another name.
- **Shortcuts:** the **New Session** action opens Quick Session with an optional mode (Message, Dictation, or Live Voice), Agent, workspace, text, and image. The **Ask Pi** action sends a prompt that starts a session without opening the app.
- **Share sheet:** share text, URLs, images, or files to Oppi, choose a workspace, and start the session there.

Siri, Shortcuts, and the share sheet send nothing to a model provider you have not allowed in the app ([Privacy](privacy.md#ai-sharing-consent)).

## Attach files and photos

The composer's **+** offers **Photo Library**, **Camera**, **Choose File**, and **Canvas** (a drawing). Attachments upload when you send; cancel before sending and nothing is uploaded. Images go to the model as image input, and videos and other files are saved in the workspace for the agent to read. A failed upload shows a badge you tap to retry. There is no size limit unless the [server sets one](server-admin.md#attachment-uploads).

## Review what changed

A chat's top bar and its **…** menu open four panels, as a sheet on iPhone and a column beside the chat on iPad:

- **Git** (workspaces that are Git repositories): the branch, the changed files, and the commit graph. Tap a file for its diff or a commit for its detail. A session in its own worktree opens on **This worktree**. A session in the main checkout opens on **This session**, the files its edit and write calls touched (shell changes are not included), with **All changes** for the whole checkout.
- **Files**: the session's checkout, with search by name or path. A changed file carries a colored dot and line counts. Touch and hold a file for **Share…**, **Open**, **Copy Path**, and **Pin**.
- **Outline**: the chat's messages, and **Tree** for the branches of a durable session.
- **Context**: the context window's usage, then the session's prompt. **Whole prompt** opens the prompt exactly as the model got it; the sections below list its parts with what adds them. Tools the model loads on demand, an MCP server's tools among them, are not in it; the prompt lists each MCP server by name and description. Every size is in tokens, as the window counts them. **Base prompt** holds what Pi, you, your Agent, or the provider wrote. **Oppi additions** holds the [hints and guide](agents.md#what-an-agent-sees) you turned on. The AGENTS files, Skills, tools, MCP servers, and extensions the session loaded each list the prompt text they add, with its size. Tap a part to read it; its switch icon opens the screen that turns it on or off. The reload button reloads the session as `/reload` does. It asks first, because the next message then sends the whole conversation without the prompt cache.

**Settings → Chat → Top Bar** chooses which of these, and **Terminal**, are buttons on the bar.

**Comments.** Select text in a message, a file, or a diff and choose **Comment**. Staged comments go with your next message, each with the text you selected and where it points.

File links in a reply open in [viewers](viewers.md), where text files can also be edited.

## Pins

Pin anything you open often: sessions, folders, files, web pages, [live streams](live-streams.md), and extension panels. **Pin** is in a session row's swipe and hold menus, a chat's **…** menu (**Pin Session**), a stream viewer's **…** menu (**Pin Stream**), a file or folder's hold menu, and an iPad pane's menu. Touch and hold a link in a chat or a reader for **Pin** on what it names: a page, a file, a folder, a stream, or a session.

**Pinned** in the sidebar shows them: sessions as cards with live status, a stream with its state (**Live**, **Not live**, **Stopped**), everything else as tiles with a preview. Touch and hold a pin for **Unpin** and **Rename…**. Pinned sessions also lead All Sessions and their workspace's list. A deleted session's pin shows only on the **Pinned** screen, as **Not found**, where you can remove it. Pins are kept on the server, so every paired device shows the same ones.

## Voice

- **Dictation.** The composer's microphone dictates into the message. **Settings → Voice & Dictation → Dictation Engine** is **On-device** (Apple's speech recognition; audio stays on the device) or **Server** (audio streams to your server's [speech-to-text backend](server-admin.md#voice)). A phone call, Siri, or a lost microphone or connection stops dictation and keeps what you said in the message; tap the microphone to go on after it.
- **Read aloud.** When the server has a [text-to-speech backend](server-admin.md#voice), a finished reply has a speaker button. Tap it again to stop.
- **Live Voice** (an experiment; **Settings → Experiments → Live Voice**) starts a session as a voice call, from Control Center, the Action Button, or Siri ("Talk to Oppi", or "Talk to Coder in Oppi" for a saved Agent). It needs a [voice backend](server-admin.md#voice) on the server. The call runs inside Oppi, not as a phone-style system call, and continues with the screen locked or in another app; a phone call or Siri pauses it until they end. One call runs at a time, and dictation and read aloud are off while it runs.

## Durable sessions

New sessions run on **Classic**, Pi's own session runtime, unless the server has **Durable Sessions** on. Classic works as Pi's coding agent does, and gets fixes and keeps up with Pi.

The **durable** engine is opt-in: turn on **Server Settings → Durable Sessions**. The server saves each turn as it happens and resumes interrupted work after a restart without your message being sent again. A durable session shows **∞** after its title. New session features come to durable sessions. Stay on Classic for what a durable session lacks:

- **Pi extensions.** A durable session runs [plugins](extensions/plugins.md), not Pi extensions: an extension without a plugin adds no tools, hooks, or commands there, and Pi prompt templates are not offered. **Extensions** marks each row **Plugin**, **Pi extension**, or both.
- **Incognito** sessions and sessions imported from terminal Pi, which are always Classic.

Where the engine is chosen:

- **Per server:** **Server Settings → Durable Sessions**, off unless you turn it on. On, new sessions that name no engine start durable, from every paired device. Off, every new session is Classic, and sessions that are already durable keep working. From the host: `oppi config set experimental.serverDurable true` (or `false`), then restart.
- **Per session:** while Durable Sessions is on, Quick Session shows an **∞ Durable** pill; tap it for **Classic**. Sessions started elsewhere (the session list's new-session button, a Review quick action, Siri, Shortcuts, the share sheet, schedules, the CLI) use the server's default.
- **Per device:** while Durable Sessions is on, turn off **Server Settings → Start Sessions as Durable** and Quick Session on this device starts on **Classic**.
- **Per Agent:** an Agent can [require the durable engine](agents.md#launch-constraints).
- **From the CLI:** `oppi session create --workspace <id> --prompt <text> --engine durable` (or `classic`), and `--engine` on `oppi schedule create`. Naming `durable` needs Durable Sessions on.

In a durable session, **Outline → Tree** shows the branches: pick an earlier message of an idle session and choose **Switch branch** to continue from there. The branch you left stays in the tree. To branch into a separate session, fork from a message.

### Subagents

With the `subagents` plugin on ([Extensions](settings.md#extensions)) or an Agent's **Subagents** switch on, a durable session can start child sessions with its `subagent` tool. Each child is a session in the parent's [thread](#threads). The **Subagents** pill above the composer shows while a child works or needs you. It says the most urgent count: how many failed (**1 failed**, in red), else how many need you (**1 needs you**), else how many work (**2 working**, with how long the oldest has worked). Open it for a list of the children:

- **Needs You**: a child that asks a question, or whose run failed. A failure shows its error and **Dismiss**, which hides it without touching the child until a later run fails again; with two or more failures, **Clear Failed** dismisses them all. Dismissals last across server restarts.
- **Working**: what each child is doing now (the tool it runs, or the latest line it writes, such as **Waiting on background work**), its model, how long it has worked, and **Stop**, which stops the child's session after you confirm.
- **Recent**: folded. The finished children, newest first.

A child started as a saved Agent leads its row with that Agent's icon. Tap a row to open the child. Expand it for the child's newest answer, its session ID and its worktree branch, which you can select and copy. The newest twelve children of each section are listed; a last row opens the thread for the rest. What a child is doing updates only while the list is on screen. An app from before chat views (build 59 and earlier) shows no subagents pill on a durable session.

A child can work in a Git worktree of its own, so it never edits its parent's checkout.

A message another session sends a durable session (a child's report, `subagent` `send`, or `oppi session send` and `oppi session create --prompt` run by an agent) shows as a card that names that session, not as a message of yours. The agent still reads which session sent it.

### Background jobs

With the `background-jobs` plugin on ([Extensions](settings.md#extensions)), a long `bash` command moves to the background and its result reaches the agent when it ends. In a durable session the **Jobs** pill above the composer says how many jobs run (**2 running**), and adds **· 1 failed**, with its icon in red, while a job has failed since you last opened it. Open it for a list of everything the chat started:

- **Running**: each job and each `bash` call still in the foreground, with its folder, CPU, memory and listening ports, how long it has run, and when its timeout kills it. **Stop** sends it SIGTERM, after you confirm. Expand a row for its last output, each of its processes with **Kill** (SIGKILL, also confirmed), its listening ports, and **Full output**. A port bound to all interfaces shows **Open host:PORT**, which opens the page on the server's Mac at the address your device pairs with, as a web link does. A port bound only to `127.0.0.1` or `::1` says **localhost only**: no other device can reach it.
- **Finished**: folded. Each job's exit code and how long it ran (`exit 1 · 2m 14s`) and its last output. **Clear Finished** removes them, and with nothing left the pill goes.

It shows only processes the chat's own commands started, and reads their CPU, memory and ports only while the list is on screen. A job you stop, or whose own process you kill, reports itself cancelled to the agent. A Classic session keeps the terminal-style widget; a sandbox session's jobs run in its VM, so they show no CPU, memory or ports. An app from before chat views (build 59 and earlier) shows no jobs pill on a durable session.

### What the agent can read

A durable session's `read` tool also reads these URLs, read only: `agent://<id>` (the latest answer of a session it started), `history://<id>` (the transcript of a session in the same workspace), `proc://<id>` (one of its background jobs), `mcp://<resource-uri>` (a resource of one of its MCP servers), and `ssh://[user@]host/<path>` (a file or folder, read with the server account's own `ssh`; never in a sandbox). Sessions in other workspaces are never readable.

The session's prompt mentions `agent://` and `history://` only when its Agent has **Read past sessions** on, `mcp://` only when it has MCP servers, and `ssh://` only while **Oppi Docs Hint** is on. In the app, a `proc://` link opens that job's status and output beside the chat.

## After a server restart

Sessions that were running when the server stopped resume when it starts again. A durable session continues the interrupted turn. A Classic session that was mid-turn gets a short message asking the agent to continue; your own message or **Stop** takes priority. Incognito and Mirror sessions are not resumed. To restart without interrupting turns, see [Restart](server-admin.md#restart).
