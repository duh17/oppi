# example-board

An example Oppi plugin that ships with the server, turned off. It shows a chat view:

- a tool, `example_board_add`, that puts an item on the chat's board;
- a pill by the composer and a drawer that lists the items, a view placed with `chat()` from `oppi/v1`;
- a Done button whose tap saves the change in a pi-durable document (`defineDoc`);
- a page drawn from that document whenever someone looks, so it is there after a server restart with nothing to restore.

Each chat has its own board: a tap in one chat never changes another chat's.

## Turn it on

Plugins run only in durable sessions. New sessions are durable while **Server Settings → Durable Sessions** is on, as it is on a new server; a server set up before durable was the default has it off until you turn it on (or `oppi config set experimental.serverDurable true` and restart the server). Then:

```bash
oppi extensions enable example-board
```

Or turn it on from its page under **Extensions** in the sidebar. New sessions get the tool at once; an open session gets it the next time it attaches. `oppi extensions disable example-board` turns it off again, and hides every chat's board at once.

Start a durable session and ask it to "add 'Write the release notes' to the board". The pill appears; tap it, then tap **Done**. `oppi view show example-board --scope session:<id>` prints the board as text.

## Copy it

To start your own plugin from this one, copy the folder to `~/.pi/agent/plugins/<your-name>/` and rename the package, the extension, its tool, the view `id`, and the document's `kind`. A built-in keeps its names even while it is off, so a copy that keeps them fails to load. For now only built-in plugins add views, so a copy loads its tool and its view is refused with a load warning. See [Chat views](../../../docs/extensions/plugins.md#chat-views).
