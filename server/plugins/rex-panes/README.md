# rex-panes

A built-in Oppi plugin, off by default because it needs Rex. It lets a durable chat run other programs, such as another coding agent (`claude`, `agy`, `pi`) or a shell, as jobs in [Rex](https://www.superlogical.com/rex/docs) terminal panes on the server's Mac, and shows what each one is doing:

- three tools: `rex_start` runs a command in a new Rex pane (`rex run --label <name> --focus=false`, with optional `cwd`, launch `brief`, and session-only harness adapters) and records it for the chat, `rex_send` types text into a recorded pane and presses Return (empty text with `enter: true` presses Return only; with `wait: true` it waits synchronously for the turn, and with `report: true` it returns at once and delivers the result as a follow-up, see [Waiting and reporting](#waiting-and-reporting)), and `rex_read` returns the last lines of a recorded pane's screen;
- the chat's panes saved with the chat, so they are listed after a server restart;
- a pill by the composer while at least one of the chat's panes is open, such as **Rex Panes · 1 needs you · 2 working**, and a drawer with a row per pane. Open panes come first, newest first; ended ones wait in a folded **Ended** section (see [Ended panes](#ended-panes)). A row leads with the mark of the harness in the pane (see [Row icons](#row-icons)), says what runs and its folder name (see [Row subtitles](#row-subtitles)), shows the pane's status and OSC 7501 detail (**Needs you · Trust this folder?**, **Done · rex-panes**, **Error · `<msg>`**) and, once ended, keeps a final **Done · `<msg>`** or **Error · `<msg>`** status (or shows **Ended · `<msg>`** / **Ended · exit N** / **Ended**); it opens the pane in the app's terminal through `oppi://terminal/rex?session=<id>&block=<id>` ([Terminal links](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/deeplinks.md#terminal-links)). Expanding a row shows its **Result** preview (or a short **Brief** preview while there is no result yet), **Model** (with context % once above 0%), a **Details** link (`pane/<id>`) holding the full Brief, Result, **Took** duration, turns, launched command, and full directory, and a copyable **Resume** code block once ended. Swiping a row (on a Mac, right-clicking it) offers **Close** while the pane is open, which asks first and then closes the pane in Rex (`rex block close`), ending its program, and **Remove** once it ended, which takes the row off the chat's list.

The tools pass every argument to `rex` as a list, so no shell reads the agent's text. The first pane of a chat opens a new Rex session named after the chat; later panes are tabs in it that do not take the Mac's focus.

## Status

Status comes from Rex's events, not from asking on a timer. For each Rex session that holds a pane it follows, the plugin keeps one `rex --autostart=false events -s <session> --json` child, shared by every chat. It starts the child again, waiting longer each time up to 30 seconds, if the child dies, and stops it when the session holds no open pane it follows. Following a pane lasts as long as the pane, not the chat: ending or deleting a chat leaves its open panes followed until they close in Rex. The child is run through a small `sh` wrapper that kills it when its stdin closes, so it dies with the server even when the server is killed outright. Removing the plugin leaves its children running until their panes close or the server exits: Chord gives a plugin no hook when it is removed.

After each connection it asks Rex once what every pane is doing, so a pane's status catches up after the child was down or the server was off. An exit code it can recover only from a pane that is still open; `rex_start` panes close when their program exits, so a pane that ended while the child was down or the server was off shows **Ended** without a code.

| Rex says                                                                       | Row                                                                                         | Pill                      |
| ------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------- | ------------------------- |
| program status `blocked` (kind `permission`, `question` or `auth`)             | **Needs you · `<msg>`** (or **Needs you · `<kind>`** with no msg)                           | **N needs you**, orange   |
| program status `working`                                                       | **Working** (or **Working · `<msg>`**)                                                      | **N working**             |
| `idle`, `done`, `error` while the program runs                                 | **Idle**, **Done · `<msg>`**, **Error · `<msg>`**                                           | **N open**                |
| no program status                                                              | **Running · `<program>`** from the process                                                  | **N open**                |
| the program exited or its pane closed after reporting `done`/`error`/`blocked` | **Done · `<msg>`**, **Error · `<msg>`**, or **Ended · `<msg>`** (persisted across restarts) | none once no pane is open |
| the program exited or its pane closed without a final status                   | **Ended · exit 0**, **Ended · exit 3**, or **Ended**                                        | none once no pane is open |
| Rex cannot be asked                                                            | **Unknown**                                                                                 | hidden                    |

Program status is what the program running in a pane reports through the [OSC 7501 program status protocol](https://www.superlogical.com/rex/docs/build/program-status), including its one-line `msg` (control characters collapsed to spaces, at most 2,048 bytes) and `updated_at` timestamp. Any program can claim any status, so the plugin only shows it: it never approves, sends, or types anything because of a status. (Closing a finished pane after a delivered report is the plugin acting on its own report task's outcome, never typing into or approving for the program.) Unknown event types, states and kinds are ignored. Exit codes are kept in memory only.

## Harness adapters and launch briefs

`rex_start` accepts four optional launch parameters in addition to `command` and `name`:

- `cwd`: overrides the directory passed to `rex run -c` (by default the chat's working directory; relative paths are resolved against the chat's working directory), so an agent does not need to wrap a command in `bash -lc 'cd … && …'`.
- `brief`: writes an initial prompt to `brief.md` (mode `0600`) inside a per-pane `0700` folder in `$TMPDIR` (`oppi-rex-*`, outside any repo), keeps the brief text on the pane for the drawer, launches the harness with its prompt flag, and automatically starts a [report](#waiting-and-reporting) for that first turn. Refused for programs without an adapter (use `rex_send` instead).
- `model`: passes the harness's `--model` flag unless `command` already sets `--model`. Refused for commands without an adapter.
- `unattended`: opts in to the harness's unattended/trust flag only when `true` (never added by default). Refused for commands without an adapter.

Session-only launch adapters live in one table keyed by the `harness.ts` id of `command[0]` directly (never when wrapped in a shell script). Every flag change (and every flag left alone) plus the **provider** the brief goes to are named in `rex_start`'s tool result, while the pane's Details page keeps the launched command with session-shaping flags (`--model`, unattended/trust) and without adapter plumbing (`--settings`, preset `--session-id`, or launch brief):

| Harness      | Provider (brief goes to) | Model     | Unattended (`unattended: true`)                                                                                                 | Brief at launch                   | Conversation id & transcript                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               | Resume (keeps model & unattended flags)                               |
| ------------ | ------------------------ | --------- | ------------------------------------------------------------------------------------------------------------------------------- | --------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | --------------------------------------------------------------------- |
| **`agy`**    | Google                   | `--model` | `--dangerously-skip-permissions` (plus session-only `trustedWorkspaces: [<cwd>]` in `--settings`)                               | `-i "Read <brief.md> and do it."` | Session-only `--settings` `statusLine` sidecar → `~/.gemini/antigravity-cli/brain/<id>/.system_generated/logs/transcript.jsonl` (skipped if `--settings` was already passed)                                                                                                                                                                                                                                                                                                                                                                                                                                                               | `agy -r <id> …`                                                       |
| **`claude`** | Anthropic                | `--model` | `--dangerously-skip-permissions`                                                                                                | `-- "Read <brief.md> and do it."` | Preset `--session-id <uuid>` (skipped when `--session-id`, `--resume`, `-r`, `--continue`, or `-c` is already passed; valid UUIDs on `--session-id`/`--resume`/`-r` are still tracked) → `<CLAUDE_CONFIG_DIR or ~/.claude>/projects/<cwd-slug>/<id>.jsonl` (very long working directory paths may not match Claude's project folder name, leaving the pane open instead of auto-closing)                                                                                                                                                                                                                                                   | `claude --resume <id> …`                                              |
| **`pi`**     | the model pi runs        | `--model` | `--approve` (trusts project-local files for this run; skipped if `--approve`, `-a`, `--no-approve`, or `-na` is already passed) | `-- "Read <brief.md> and do it."` | Preset `--session <path>/<uuid>.jsonl` (skipped when `--session-id`, `--session`, `--resume`, `-r`, `--continue`, `-c`, `--fork`, or `--no-session` is already passed) → `--session-dir` / `PI_CODING_AGENT_SESSION_DIR` directly, else `<--agent-dir or PI_CODING_AGENT_DIR or ~/.pi/agent>/sessions/--<cwd-slug>--/<id>.jsonl`. For a preset session, the pi id shown is the session file's name and the Resume command uses the file path. Lead-supplied UUIDs on `--session-id`/`--session` resume by id and have no transcript (no Turns, no transcript-proven end, no auto-close), since the plugin never lists the sessions folder. | `pi --session <path> …` (`pi --session <id> …` for lead-supplied ids) |

Other harnesses (`codex`, `cursor-agent`, `opencode`) and arbitrary programs keep plain-pane behavior (no adapter; machine-specific flags stay in machine config or the lead's command).

When a pane leaves the chat's list (by **Remove**, **Clear Ended**, or aging out), its `oppi-rex-*` folder is deleted.

## Waiting and reporting

`rex_send` drives one turn of the program in a pane in two modes (`wait` and `report` are mutually exclusive):

- **`wait: true`** types the text, waits synchronously for the turn to end (`timeout` default 600 s, at most 3,600 s), and returns how it ended and the output since the send (at most its last 16,000 characters). Cancelling the tool call stops the wait; the program keeps running. Refused while a live `report` is already outstanding on the pane.
- **`report: true`** (and `rex_start` with `brief`) starts a background report and returns immediately. While a report is waiting, it keeps the chat session awake (out of auto-stop and idle timeout), keeps parent subagent waits waiting, and stops if you stop the session (the pane itself keeps running). When the turn ends (`timeout` default 2 h, at most 24 h), the plugin delivers the result once as a follow-up to the chat and saves the answer text alone (at most 4,000 bytes) plus the turn duration on the pane for the drawer:
  - for `done` when the turn's answer is found in the pane's conversation transcript, the result is that final answer (end capped at 16,000 characters); otherwise it falls back to the `done` message plus the screen output since the send;
  - `blocked` reports **Needs you · `<kind>`: `<msg>`**, `error` reports the error message, exit reports **Ended · exit N** with the screen tail, and timeout reports `"still working; stopped watching"`.
  - **`done` auto-close and attach rule**: after a `done` follow-up has been delivered, if the pane's harness supports resuming (`agy -r <id> …`, `claude --resume <id> …`, `pi --session <path> …`), its starting folder still exists on disk, the turn's whole (uncut) answer was confirmed in the tracked conversation transcript, and no non-CLI client (Rex.app, Rex for iOS, or Oppi's terminal) is attached to the pane's Rex session, the plugin ends the follow-up (after a blank line) with ``Closing the pane; resume with: `cd <cwd> && <resume>` `` and closes the pane once on a best-effort basis (skipping close if you attached in between, Rex inspect failed, or a newer report started). Otherwise it leaves the pane open and says why (`Left the pane open: you are attached to it.`, `Left the pane open: could not ask Rex who is attached.`, `Left the pane open: <cwd> no longer exists.`, `Left the pane open: agy's transcript cut the answer.`, or `Left the pane open: this turn was not found in the tracked conversation transcript.`). When `agy`'s compact transcript cuts an answer, both the follow-up report and the Details page note that the answer was cut. Panes are never auto-closed on `blocked`, `error`, exit, quiet, timeout, a replaced report, or without a known conversation id. Ended rows keep their conversation id, final status, and (while the pane's folder still exists) a copyable **Resume** fenced code block in their detail; when the folder no longer exists, Resume is hidden on the row and the Details page shows `Can't resume: <cwd> no longer exists.`.
- **One report per pane**: sending again with `report: true` replaces any outstanding report on that pane (the older watcher exits without reporting or closing the pane). A plain `rex_send` (neither `wait` nor `report`) is allowed while a report is active so you can steer the running turn.

### What ends a turn

Both `wait` and `report` follow the same event-driven end rule:

| What happens after the send (or launch)                                                                                                                                                                      | Turn ends as                                                                          |
| ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------- |
| Program reports `done` or `error` newer than the send once the turn has started, on the watcher's first look, on a launch brief, or after a restart (ignoring a repaint of the previous turn's `done`)       | **Done** or **Error**                                                                 |
| Program reports `idle` after reporting `working` (or after text was sent while it was already `working`)                                                                                                     | **Idle**                                                                              |
| Program reports a new `blocked` state that holds for 2 seconds (skipping brief startup flashes such as `agy`'s `blocked:auth`, and ignoring a pre-existing `blocked` prompt you are answering)               | **Needs you**                                                                         |
| Adapted harness has reported no OSC 7501 record in this turn and its transcript records this turn's final answer with a terminal stop reason (`claude` `stop_reason: "end_turn"`, `pi` `stopReason: "stop"`) | **Finished** (stat-polled every 2 s; disabled as soon as any OSC 7501 record arrives) |
| Program without an adapter reports no status (such as a shell) and its own process holds the foreground, quiet, for 2 seconds                                                                                | **Quiet** (not used for launch briefs or adapted harnesses)                           |
| The program exits, or its pane closes in Rex                                                                                                                                                                 | **Ended** (with exit code when Rex has it)                                            |
| `timeout` seconds pass (checking the pane's current status once first after a long outage)                                                                                                                   | **Timeout** (pane keeps running)                                                      |

Programs that omit timestamps on status records fall back to detecting changes from the status known before the send (keeping the 2-second hold for `blocked`). Text sent while the program is already working stays in that turn (for example, `agy` remains `working` and finishes the combined work with one `done`) and ends at that work's end, noting that it was already working.

## Details page

Each drawer row keeps its status chip short and plain: Markdown is stripped, whitespace is collapsed, and messages are cut at a word boundary to ~60 characters with `…`. When a `done` status message just repeats the start of the Result preview below it, the chip shows `Done · <took>` (or plain `Done`).

Expanding a pane row in the drawer shows, in order: a **Result** preview (the answer's first sentence, at most ~160 bytes, Markdown-safe and cut at a sentence or word boundary with `…`; before a result arrives, a 2-line / ~120-byte **Brief** preview is shown instead), **Model** (adding `· context N%` once rounded usage is above 0%), a **Details** link to `pane/<id>`, and (when ended) a copyable **Resume** fenced code block.

Opening **Details** (`pane/<id>`, titled `<name> · Details`) shows the full **Brief**, a **Took** duration row (plus a **Result** section only when there are no transcript turns to show), any conversation turns read on demand from `transcript.jsonl` (the drawer list never reads transcripts, and turns are never stored on the chat), and a **Pane** section with **Command**, **Directory**, and (when ended) the copyable **Resume** code block. Any length cap on the page cuts only between whole Markdown blocks with `…` (collapsing, then dropping, the oldest turns first while keeping the newest turn's answer whole if the page approaches the byte budget). Each turn renders without repeating the launch brief on Turn 1, merges consecutive unlabelled tool calls (`read_file ×8`) while keeping labelled `toolSummary` steps individual, and shows the Markdown answer, time, and token counts.

## Privacy

- **Provider disclosure**: `rex_start` names the provider (`Google` for `agy`, `Anthropic` for `claude`, `the model pi runs` for `pi`) in its tool result so the lead always sees where a launch brief goes.
- **Allow-listed sidecar**: `agy`'s status-line helper writes only `{ conversationId, model, contextUsedPercent }` into the pane's `0700` folder (`0600` file, atomic rename), rewriting only when the first conversation id, model, or rounded context percentage changes. Account email, plan, quota, and workspace paths are never written.
- **Scoped transcript reads**: every reader accepts only a UUID-shaped `conversationId` (first recorded id for `agy`; preset or lead-supplied UUID for `claude` and `pi`), verifies resolved paths and realpaths stay under the harness's transcript root (`~/.gemini/antigravity-cli/brain/`, `<CLAUDE_CONFIG_DIR or ~/.claude>/projects/`, or `pi`'s `--session-dir` / `PI_CODING_AGENT_SESSION_DIR` / `sessions/`), never lists `brain/`, `projects/`, `sessions/`, or any project/session subfolder, and opens only that pane's single `<id>.jsonl` (or `transcript.jsonl`) file (following `parentId` from the newest entry for `pi` to show only the active branch).
- **Redacted turn data**: `thinking`, raw tool arguments, and tool results are never read out into the Turns page or follow-up reports. For `claude` and `pi`, only real user prompts and the assistant's final text per turn are extracted (no thinking, no tool calls, no tool results, no sidechains, and for `claude` no `isCompactSummary`, `isMeta`, `<local-command-`, `<command-`, `<bash-`, or hook feedback entries).
- **Session-only configuration**: no harness's settings, hooks, or auth are ever modified; everything passes through per-run CLI flags (`--settings`, `--session-id`, `--session`, `--model`, opt-in unattended flags). The brief's text is kept in a `0600` file, not on the command line shown in `ps`.

## Ended panes

A pane has ended once Rex closes it or its program exits. The first time the drawer or the pill loads after that, the plugin saves the end time and any final program status (`done`, `error`, or `blocked`) in the chat's document, so an ended pane stays ended and keeps its final status (**Done · `<msg>`**, **Error · `<msg>`**, or **Ended · `<msg>`**) after a server restart, even while Rex cannot be asked (a pane with no final status reads **Ended** without an exit code).

- Ended panes are listed in the **Ended** section, folded until you open it, the most recently ended first. The pill counts open panes only.
- An ended pane leaves the chat's list an hour after it ended, and the chat keeps the 5 most recently ended at most. There is no timer: a pane past its hour goes the next time the drawer or pill loads.
- **Clear Ended**, at the end of the section, takes every ended pane off the list at once; **Remove** on a row takes one.

A pane taken off the list, by hand or by age, is gone for `rex_send` and `rex_read` too, and its `oppi-rex-*` folder is removed. Its id is never handed out again: the next pane gets the next number.

When the last pane the plugin follows in one of its own `oppi-` Rex sessions closes, the plugin inspects that session (`rex session inspect`) and removes it (`rex kill`) only if its label still starts with `oppi-` and it has no windows or blocks left at all (any tab you opened in that session keeps it alive). The chat's next `rex_start` opens a new session automatically.

## Row subtitles

A row's subtitle is the program and the last folder name of the directory it runs in, such as **agy · oppi**, not the full path or the command the agent wrote. `command.ts` reads the words `rex_start` was given, without running them, and looks through the wrappers agents put around a program: `bash -lc '…'`, `sh -c`, `zsh -lic` and other shells' `-c` scripts, `cd <dir> &&` and `;` before the program, `env`, `exec` and `NAME=value` in front of it. The program is the harness's name when [Row icons](#row-icons) finds one, else the program's own; the subtitle leaves it out when the title already names it. The folder name comes from the last `cd` before the program, else the directory the pane started in. A script that starts with the shell's own syntax (`while …`) shows the shell.

The row's folded detail holds the **Result** preview (or a 3-line **Brief** preview until a result arrives), **Model**, the **Details** link, and a copyable **Resume** code block once ended. The launched command (quoted as a shell would need it, without adapter rewrites) and the full directory live on the **Details** page. The same unwrapped program names a pane that `rex_start` gives no name.

## Limits

A chat keeps at most 16 panes open at once, a soft cap: `rex_start` refuses another and says why, but calls made in parallel at 15 panes can each pass the check. Rex.app's server allows 64 sessions, 64 windows and 1024 blocks for the whole Mac, shared with every chat and your own panes.

## Row icons

`harness.ts` names the coding-agent harness a pane runs from what Rex reports, never from the screen or a title: the foreground process and the processes above it (an interpreter's script path first, then the invoked and resolved paths, then the name), then the program inside the command `rex_start` ran (see [Row subtitles](#row-subtitles)), so an ended `bash -lc 'cd … && agy'` pane keeps Antigravity's mark. The program's OSC 7501 `app` counts only until Rex reports a process, because Rex keeps a program's status record after the program exits. An ended pane keeps the last processes Rex reported.

The row then leads with, in order:

1. the harness's own mark from `marks/harness/` (Claude Code's Claude icon, pi, Antigravity, Cursor, Gemini, OpenCode, Amp, Droid, Copilot, Qwen Code, Crush, herdr);
2. for a harness without a published mark of its own, its provider's icon from `marks/providers/` (OpenAI for Codex, Kimi, xAI for Grok, Mistral for Vibe), kept apart from the marks;
3. a terminal tile for a plain shell;
4. the terminal symbol for any other program (Aider, Goose and unknown ones).

The images ship with the plugin and reach the app through `defineImage` ([Images](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/views.md#images)). Every image comes from a file its owner publishes; `NOTICE.txt` lists each file's source, what was changed and whose mark it is.

## Turn it on

It needs Rex on the server's Mac: `rex` on `PATH`, or Rex.app in `/Applications`. Without it the tools say Rex is not installed. Rex runs a command through your login shell's environment, so a program that only your interactive shell configuration (such as `~/.zshrc`) puts on `PATH` needs its full path.

Plugins run only in durable sessions. New sessions are durable while **Server Settings → Durable Sessions** is on; it is off until you turn it on (or `oppi config set experimental.serverDurable true` and restart the server). Then:

```bash
oppi extensions enable rex-panes
```

Or turn it on from its page under **Extensions** in the sidebar. New sessions get the tools at once; an open session gets them the next time it attaches. It loads in host sessions only: Rex runs on the Mac, outside any sandbox. `oppi extensions disable rex-panes` turns it off again.

Start a durable session and ask it to "start `claude` in a Rex pane and ask it to review the last commit". The pill appears; tap it, then tap the pane to watch or type in it yourself. The terminal opens it on the SSH host or Rex you set up for this server ([Rex](../../../docs/terminal.md#rex)). `oppi view show rex-panes --scope session:<id>` prints the drawer as text.

## What it does not do

It does not install or set up Rex, and the agent has no tool to close panes: a pane ends when its program exits, when you close it in Rex or from the drawer, or when the plugin auto-closes a finished resumable pane after delivering its `done` report while nobody is attached. A pane is found by its block id, so one whose tab you move to another Rex session still opens from the drawer, and its status follows it there. Rex has no read of the visible screen alone, so `rex_read` reads the scrollback and returns its end.

## Test it

```bash
cd server/plugins/rex-panes && bun test
```

The tests run the plugin against a fake `rex` that replays samples recorded from Rex (`testdata/events.ndjson`, `testdata/agy-events.ndjson`, `testdata/agy-question-error.ndjson`, `testdata/program-status-probe.json`, `testdata/session-inspect-busy.json`, `testdata/session-inspect-empty.json`) and cover status parsing, the shared turn-end rule, adapters, sidecar filtering, transcript parsing, report delivery/auto-close, and the drawer and Turns pages.

## Copy it

It doubles as a template for a plugin with tools, persisted state, background reports, and a live chat view. To start your own from it, copy the folder to `~/.pi/agent/plugins/<your-name>/` and rename the package, the extension, its tools, its background task name, the view `id`, the document `kind`, and the monitor's `Symbol.for` keys in `server.ts`. A built-in keeps its names even while it is off, so a copy that keeps them fails to load. See [Chat views](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/views.md#chat-views).
