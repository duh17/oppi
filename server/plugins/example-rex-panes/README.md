# example-rex-panes

An example Oppi plugin that ships with the server, turned off. It lets a durable chat run other programs, such as another coding agent (`claude`, `agy`, `pi`) or a shell, in [Rex](https://www.superlogical.com/rex/docs) terminal panes on the server's Mac, and opens each pane from the chat:

- three tools: `example_rex_start` runs a command in a new Rex pane and records it for the chat, `example_rex_send` types text into a recorded pane and presses Return, and `example_rex_read` reads the end of a recorded pane's screen;
- the chat's panes kept in a pi-durable document (`defineDoc`), so they are listed after a server restart;
- a pill by the composer, **Rex Panes · N open**, while at least one of the chat's panes still runs, and a drawer with a row per pane, a view placed with `chat()`. A row shows what the pane runs now and opens it in the app's terminal through `oppi://terminal/rex?session=<id>&block=<id>` ([Terminal links](../../../docs/deeplinks.md#terminal-links));
- a pane that Rex no longer has shown as **Ended**, with nothing to open. Ended panes stay in the drawer but keep no pill.

The tools pass every argument to `rex` as a list, so no shell reads the agent's text. The first pane of a chat opens a new Rex session named after the chat; later panes are tabs in it.

## Turn it on

It needs Rex on the server's Mac: `rex` on `PATH`, or Rex.app in `/Applications`. Without it the tools say Rex is not installed. Rex runs a command through your login shell's environment, so a program that only your interactive shell configuration (such as `~/.zshrc`) puts on `PATH` needs its full path.

Plugins run only in durable sessions. New sessions are durable while **Server Settings → Durable Sessions** is on; it is off until you turn it on (or `oppi config set experimental.serverDurable true` and restart the server). Then:

```bash
oppi extensions enable example-rex-panes
```

Or turn it on from its page under **Extensions** in the sidebar. New sessions get the tools at once; an open session gets them the next time it attaches. It loads in host sessions only: Rex runs on the Mac, outside any sandbox. `oppi extensions disable example-rex-panes` turns it off again.

Start a durable session and ask it to "start `claude` in a Rex pane and ask it to review the last commit". The pill appears; tap it, then tap the pane to watch or type in it yourself. The terminal opens it on the SSH host or Rex you set up for this server ([Rex](../../../docs/terminal.md#rex)). `oppi view show example-rex-panes --scope session:<id>` prints the drawer as text.

## What it does not do

It does not install or set up Rex, and it does not close panes: a pane ends when its program exits or when you close it in Rex. The status of each pane is asked of Rex while the drawer is open (every 5 seconds) and for the pill every 15 seconds while one of the chat's panes is open, so a pane that ends shows as ended within that time. A pane is found by its block id, so one whose tab you move to another Rex session still opens from the drawer. Nothing notifies you when a pane needs attention.

## Copy it

To start your own plugin from this one, copy the folder to `~/.pi/agent/plugins/<your-name>/` and rename the package, the extension, its tools, the view `id`, and the document's `kind`. A built-in keeps its names even while it is off, so a copy that keeps them fails to load. See [Chat views](../../../docs/extensions/views.md#chat-views).
