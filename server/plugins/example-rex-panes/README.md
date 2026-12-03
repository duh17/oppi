# example-rex-panes

An example Oppi plugin that ships with the server, turned off. It lets a durable chat run other programs, such as another coding agent (`claude`, `agy`, `pi`) or a shell, as jobs in [Rex](https://www.superlogical.com/rex/docs) terminal panes on the server's Mac, and shows what each one is doing:

- three tools: `example_rex_start` runs a command in a new Rex pane (`rex run --label <name> --focus=false`) and records it for the chat, `example_rex_send` types text into a recorded pane and presses Return, and `example_rex_read` returns the last lines of a recorded pane's screen;
- the chat's panes kept in a pi-durable document (`defineDoc`), so they are listed after a server restart;
- a pill by the composer while at least one of the chat's panes is open, such as **Rex Panes · 1 needs you · 2 working**, and a drawer with a row per pane, a view placed with `chat()`. A row shows the pane's status and, once its program exits, the exit code (**Done · exit 0**, **Ended · exit 3**); it opens the pane in the app's terminal through `oppi://terminal/rex?session=<id>&block=<id>` ([Terminal links](../../../docs/deeplinks.md#terminal-links)).

The tools pass every argument to `rex` as a list, so no shell reads the agent's text. The first pane of a chat opens a new Rex session named after the chat; later panes are tabs in it that do not take the Mac's focus.

## Status

Status comes from Rex's events, not from asking on a timer. For each Rex session that holds a pane it follows, the plugin keeps one `rex --autostart=false events -s <session> --json` child, shared by every chat. It starts the child again, waiting longer each time up to 30 seconds, if the child dies, and stops it when the session holds no open pane it follows. Following a pane lasts as long as the pane, not the chat: ending or deleting a chat leaves its open panes followed until they close in Rex. The child is run through a small `sh` wrapper that kills it when its stdin closes, so it dies with the server even when the server is killed outright. Removing the plugin leaves its children running until their panes close or the server exits: Chord gives a plugin no hook when it is removed.

After each connection it asks Rex once what every pane is doing, so a pane's status catches up after the child was down or the server was off. An exit code it can recover only from a pane that is still open; `example_rex_start` panes close when their program exits, so a pane that ended while the child was down or the server was off shows **Ended** without a code.

| Rex says                                                           | Row                                                       | Pill                      |
| ------------------------------------------------------------------ | --------------------------------------------------------- | ------------------------- |
| program status `blocked` (kind `permission`, `question` or `auth`) | **Needs you · permission**                                | **N needs you**, orange   |
| program status `working`                                           | **Working**                                               | **N working**             |
| `idle`, `done`, `error` while the program runs                     | **Idle**, **Done**, **Error**                             | **N open**                |
| no program status                                                  | **Running · `<program>`** from the process                | **N open**                |
| the program exited                                                 | **Done · exit 0**, **Error · exit 1**, **Ended · exit 3** | none once no pane is open |
| Rex cannot be asked                                                | **Unknown**                                               | hidden                    |

Program status is what the program running in a pane reports through the [OSC 7501 program status protocol](https://www.superlogical.com/rex/docs/build/program-status). Any program can claim any status, so the plugin only shows it: it never approves, sends, or types anything because of a status. Unknown event types, states and kinds are ignored. Exit codes are kept in memory only.

A chat keeps at most 16 panes open at once, a soft cap: `example_rex_start` refuses another and says why, but calls made in parallel at 15 panes can each pass the check. Rex.app's server allows 64 sessions, 64 windows and 1024 blocks for the whole Mac, shared with every chat and your own panes.

## Turn it on

It needs Rex on the server's Mac: `rex` on `PATH`, or Rex.app in `/Applications`. Without it the tools say Rex is not installed. Rex runs a command through your login shell's environment, so a program that only your interactive shell configuration (such as `~/.zshrc`) puts on `PATH` needs its full path.

Plugins run only in durable sessions. New sessions are durable while **Server Settings → Durable Sessions** is on; it is off until you turn it on (or `oppi config set experimental.serverDurable true` and restart the server). Then:

```bash
oppi extensions enable example-rex-panes
```

Or turn it on from its page under **Extensions** in the sidebar. New sessions get the tools at once; an open session gets them the next time it attaches. It loads in host sessions only: Rex runs on the Mac, outside any sandbox. `oppi extensions disable example-rex-panes` turns it off again.

Start a durable session and ask it to "start `claude` in a Rex pane and ask it to review the last commit". The pill appears; tap it, then tap the pane to watch or type in it yourself. The terminal opens it on the SSH host or Rex you set up for this server ([Rex](../../../docs/terminal.md#rex)). `oppi view show example-rex-panes --scope session:<id>` prints the drawer as text.

## What it does not do

It does not install or set up Rex, and it does not close panes: a pane ends when its program exits or when you close it in Rex. A pane is found by its block id, so one whose tab you move to another Rex session still opens from the drawer, and its status follows it there. Rex has no read of the visible screen alone, so `example_rex_read` reads the scrollback and returns its end.

## Test it

```bash
cd server/plugins/example-rex-panes && bun test
```

The tests run the plugin against a fake `rex` that replays events recorded from Rex (`testdata/events.ndjson`).

## Copy it

To start your own plugin from this one, copy the folder to `~/.pi/agent/plugins/<your-name>/` and rename the package, the extension, its tools, the view `id`, the document's `kind`, and the monitor's two `Symbol.for` keys in `server.ts`. A built-in keeps its names even while it is off, so a copy that keeps them fails to load. See [Chat views](../../../docs/extensions/views.md#chat-views).
