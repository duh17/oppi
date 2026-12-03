# rex-panes

A built-in Oppi plugin, off by default because it needs Rex. It lets a durable chat run other programs, such as another coding agent (`claude`, `agy`, `pi`) or a shell, as jobs in [Rex](https://www.superlogical.com/rex/docs) terminal panes on the server's Mac, and shows what each one is doing:

- three tools: `rex_start` runs a command in a new Rex pane (`rex run --label <name> --focus=false`) and records it for the chat, `rex_send` types text into a recorded pane and presses Return (with `wait: true` it also waits for the turn that text starts, see [Waiting for a turn](#waiting-for-a-turn)), and `rex_read` returns the last lines of a recorded pane's screen;
- the chat's panes kept in a pi-durable document (`defineDoc`), so they are listed after a server restart;
- a pill by the composer while at least one of the chat's panes is open, such as **Rex Panes · 1 needs you · 2 working**, and a drawer with a row per pane, a view placed with `chat()`. Open panes come first, newest first; ended ones wait in a folded **Ended** section (see [Ended panes](#ended-panes)). A row leads with the mark of the harness in the pane (see [Row icons](#row-icons)), says what runs and where (see [Row subtitles](#row-subtitles)), shows the pane's status and, once its program exits, the exit code (**Ended · exit 0**, **Ended · exit 3**); it opens the pane in the app's terminal through `oppi://terminal/rex?session=<id>&block=<id>` ([Terminal links](../../../docs/deeplinks.md#terminal-links)). Swiping a row (on a Mac, right-clicking it) offers **Close** while the pane is open, which asks first and then closes the pane in Rex (`rex block close`), ending its program, and **Remove** once it ended, which takes the row off the chat's list.

The tools pass every argument to `rex` as a list, so no shell reads the agent's text. The first pane of a chat opens a new Rex session named after the chat; later panes are tabs in it that do not take the Mac's focus.

## Status

Status comes from Rex's events, not from asking on a timer. For each Rex session that holds a pane it follows, the plugin keeps one `rex --autostart=false events -s <session> --json` child, shared by every chat. It starts the child again, waiting longer each time up to 30 seconds, if the child dies, and stops it when the session holds no open pane it follows. Following a pane lasts as long as the pane, not the chat: ending or deleting a chat leaves its open panes followed until they close in Rex. The child is run through a small `sh` wrapper that kills it when its stdin closes, so it dies with the server even when the server is killed outright. Removing the plugin leaves its children running until their panes close or the server exits: Chord gives a plugin no hook when it is removed.

After each connection it asks Rex once what every pane is doing, so a pane's status catches up after the child was down or the server was off. An exit code it can recover only from a pane that is still open; `rex_start` panes close when their program exits, so a pane that ended while the child was down or the server was off shows **Ended** without a code.

| Rex says                                                           | Row                                                       | Pill                      |
| ------------------------------------------------------------------ | --------------------------------------------------------- | ------------------------- |
| program status `blocked` (kind `permission`, `question` or `auth`) | **Needs you · permission**                                | **N needs you**, orange   |
| program status `working`                                           | **Working**                                               | **N working**             |
| `idle`, `done`, `error` while the program runs                     | **Idle**, **Done**, **Error**                             | **N open**                |
| no program status                                                  | **Running · `<program>`** from the process                | **N open**                |
| the program exited in a pane kept open                             | **Done · exit 0**, **Error · exit 1**, **Ended · exit 3** | none once no pane is open |
| the pane closed: its program exited, or its Rex session was killed | **Ended · exit 0**, **Ended**                             | none once no pane is open |
| Rex cannot be asked                                                | **Unknown**                                               | hidden                    |

Program status is what the program running in a pane reports through the [OSC 7501 program status protocol](https://www.superlogical.com/rex/docs/build/program-status). Any program can claim any status, so the plugin only shows it: it never approves, sends, or types anything because of a status. Unknown event types, states and kinds are ignored. Exit codes are kept in memory only.

## Ended panes

A pane has ended once Rex closes it or its program exits. The first time the drawer or the pill loads after that, the plugin saves the time in the chat's document, so an ended pane stays ended after a server restart, even while Rex cannot be asked (its row then reads **Ended** without a code).

- Ended panes are listed in the **Ended** section, folded until you open it, the most recently ended first. The pill counts open panes only.
- An ended pane leaves the chat's list an hour after it ended, and the chat keeps the 5 most recently ended at most. There is no timer: a pane past its hour goes the next time the drawer or pill loads.
- **Clear Ended**, at the end of the section, takes every ended pane off the list at once; **Remove** on a row takes one.

A pane taken off the list, by hand or by age, is gone for `rex_send` and `rex_read` too. Its id is never handed out again: the next pane gets the next number.

## Row subtitles

A row's subtitle is the program and the directory it runs in, such as **agy · ~/workspace/oppi**, not the command the agent wrote. `command.ts` reads the words `rex_start` was given, without running them, and looks through the wrappers agents put around a program: `bash -lc '…'`, `sh -c`, `zsh -lic` and other shells' `-c` scripts, `cd <dir> &&` and `;` before the program, `env`, `exec` and `NAME=value` in front of it. The program is the harness's name when [Row icons](#row-icons) finds one, else the program's own; the title leaves it out when it already names it. The directory is the last `cd` before the program, else the directory the pane started in, with your home as `~` and a long one cut to its last parts (`~/…/Features/Rex/UI`). A script that starts with the shell's own syntax (`while …`) shows the shell.

The row's detail, under its disclosure, has the whole command, quoted as a shell would need it, and the whole directory. The same unwrapped program names a pane that `rex_start` gives no name.

## Limits

A chat keeps at most 16 panes open at once, a soft cap: `rex_start` refuses another and says why, but calls made in parallel at 15 panes can each pass the check. Rex.app's server allows 64 sessions, 64 windows and 1024 blocks for the whole Mac, shared with every chat and your own panes.

## Row icons

`harness.ts` names the coding-agent harness a pane runs from what Rex reports, never from the screen or a title: the foreground process and the processes above it (an interpreter's script path first, then the invoked and resolved paths, then the name), then the program inside the command `rex_start` ran (see [Row subtitles](#row-subtitles)), so an ended `bash -lc 'cd … && agy'` pane keeps Antigravity's mark. The program's OSC 7501 `app` counts only until Rex reports a process, because Rex keeps a program's status record after the program exits. An ended pane keeps the last processes Rex reported.

The row then leads with, in order:

1. the harness's own mark from `marks/harness/` (Claude Code's Claude icon, pi, Antigravity, Cursor, Gemini, OpenCode, Amp, Droid, Copilot, Qwen Code, Crush, herdr);
2. for a harness without a published mark of its own, its provider's icon from `marks/providers/` (OpenAI for Codex, Kimi, xAI for Grok, Mistral for Vibe), kept apart from the marks;
3. a terminal tile for a plain shell;
4. the terminal symbol for any other program (Aider, Goose and unknown ones).

The images ship with the plugin and reach the app through `defineImage` ([Images](../../../docs/extensions/views.md#images)). Every image comes from a file its owner publishes; `NOTICE.txt` lists each file's source, what was changed and whose mark it is.

## Waiting for a turn

`rex_send` with `wait: true` drives one turn of the program in a pane, as a subagent call would: it types the text, waits until the program stops working, and returns the status it ended on and the output that appeared since the send (the scrollback's lines from the first one that changed, at most its last 16,000 characters). It waits on the same Rex events as the drawer, never on a timer that asks Rex. It ends on the first of:

| What happens after the send                                                                                                               | It returns                     |
| ----------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------ |
| the program reports `done`, `blocked` (needs you) or `error`; or `idle` once it reported `working`                                        | that status                    |
| a program that reports no status (a shell) has had its own process in the foreground, with nothing about the pane changing, for 2 seconds | that it went quiet             |
| the program exits, or its pane closes                                                                                                     | the exit code, when Rex has it |
| `timeout` seconds pass (default 600, at most 3600)                                                                                        | the status it is still in      |

Only a change after the send ends a turn: the `done` left from the program's last turn does not, so a program that reports `working` a moment after the text arrives is waited for. Text sent while the program already works ends at that work's end, and the reply says so: the program may take up the text after. Rex sends no event for output, so the quiet rule watches processes, not output: a shell command that prints for longer without starting a process may still run when the call returns. A program that reports status but never starts working on the text (a command it answers without working) returns at the timeout. Cancelling the call stops the wait; the program keeps running.

## Turn it on

It needs Rex on the server's Mac: `rex` on `PATH`, or Rex.app in `/Applications`. Without it the tools say Rex is not installed. Rex runs a command through your login shell's environment, so a program that only your interactive shell configuration (such as `~/.zshrc`) puts on `PATH` needs its full path.

Plugins run only in durable sessions. New sessions are durable while **Server Settings → Durable Sessions** is on; it is off until you turn it on (or `oppi config set experimental.serverDurable true` and restart the server). Then:

```bash
oppi extensions enable rex-panes
```

Or turn it on from its page under **Extensions** in the sidebar. New sessions get the tools at once; an open session gets them the next time it attaches. It loads in host sessions only: Rex runs on the Mac, outside any sandbox. `oppi extensions disable rex-panes` turns it off again.

Start a durable session and ask it to "start `claude` in a Rex pane and ask it to review the last commit". The pill appears; tap it, then tap the pane to watch or type in it yourself. The terminal opens it on the SSH host or Rex you set up for this server ([Rex](../../../docs/terminal.md#rex)). `oppi view show rex-panes --scope session:<id>` prints the drawer as text.

## What it does not do

It does not install or set up Rex, and the agent cannot close panes: a pane ends when its program exits, when you close it in Rex, or when you close it from the drawer. A pane is found by its block id, so one whose tab you move to another Rex session still opens from the drawer, and its status follows it there. Rex has no read of the visible screen alone, so `rex_read` reads the scrollback and returns its end.

## Test it

```bash
cd server/plugins/rex-panes && bun test
```

The tests run the plugin against a fake `rex` that replays events recorded from Rex (`testdata/events.ndjson`), and drive `rex_send`'s wait through it.

## Copy it

It doubles as a template for a plugin with tools, a document, and a live chat view. To start your own from it, copy the folder to `~/.pi/agent/plugins/<your-name>/` and rename the package, the extension, its tools, the view `id`, the document's `kind`, and the monitor's two `Symbol.for` keys in `server.ts`. A built-in keeps its names even while it is off, so a copy that keeps them fails to load. See [Chat views](../../../docs/extensions/views.md#chat-views).
