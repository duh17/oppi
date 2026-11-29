# example-shelf

An example Oppi plugin that ships with the server, turned off. It shows a panel of tiles:

- a pill above the composer, **Shelf · N**, that opens a panel pane;
- a `tiles` node per group: the files the chat wrote or changed (pictures, PDFs, and documents first) and the subagents it started;
- tiles drawn as the Pinned screen draws pins, each opening its `oppi://` link in the panel's pane, with **Back** to the tiles;
- no tool and no state of its own: `oppiHost().sessionActivity` reads what the server already knows, and a `GenerationTask` hook draws the shelf again after each round of tool calls, publishing through `oppiHost().sessionSurfaces`.

## Turn it on

Plugins run only in durable sessions. New sessions are durable while **Server Settings → Durable Sessions** is on, as it is on a new server; a server set up before durable was the default has it off until you turn it on (or `oppi config set experimental.serverDurable true` and restart the server). Then:

```bash
oppi extensions enable example-shelf
```

Or turn it on from its page under **Extensions** in the sidebar. New sessions get the shelf at once; an open session gets it the next time it attaches. `oppi extensions disable example-shelf` turns it off again.

Start a durable session and ask it to write a file. After its tool call the pill appears; tap it, then tap a tile.

## What it does not show

The server records the files a session's `edit` and `write` calls name, and nothing else. A picture or PDF the agent makes with `bash` (a script, `sips`, a converter) is not on the shelf, and neither is a file outside the session's folder.

## Copy it

To start your own plugin from this one, copy the folder to `~/.pi/agent/plugins/<your-name>/` and rename the package, the extension, and the surface `id`. A built-in keeps its names even while it is off, so a copy that keeps them fails to load. See [Tiles](../../../docs/extensions/native-ui.md#tiles) and [Plugins](../../../docs/extensions/plugins.md).
