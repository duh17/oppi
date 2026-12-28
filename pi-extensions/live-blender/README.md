# live-blender

An example Oppi [plugin](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/plugins.md): while an agent drives Blender through the [Blender MCP](https://github.com/ahujasid/blender-mcp) (mcp-for-blender), you watch Blender's 3D viewport live in the chat, under the agent's tool rows. Blender hands over the frames it renders itself, so it needs no Screen Recording permission, and it adds no tools: the agent keeps the Blender MCP and the code mode scripts that call it. It uses only Oppi's public extension API, so it is also a reference for streaming an app that draws its own frames.

## What you see

At the agent's first Blender call in a turn, the chat shows Blender's largest 3D view live under that call's row, with **Open** for the full viewer (beside the chat on iPad). Each later Blender call moves it under its own row; a code mode script's Blender calls show it under the code mode row. It is the scene as the viewport renders it, in the viewport's shading, at up to 1280 pixels wide in the viewport's shape, and up to 15 frames a second.

The picture is read back from the frame Blender already rendered for the view, so streaming costs Blender a few milliseconds a frame rather than a second render, plus a redraw of the view when nothing else redraws it. It is taken before Blender adds the overlays (grid, gizmos, outlines, text) and its view transform, so the stream shows no overlays, its colours follow the sRGB **Standard** view transform rather than your scene's (AgX or Filmic compress bright areas that the stream clips), and empty background shows as Blender's default dark grey. `"capture": "offscreen"` streams the view as Blender displays it instead, overlays and view transform included, at the cost of a second render each frame: in EEVEE material preview or rendered shading on a heavy scene, about one frame a second.

Blender draws for the stream only while someone watches it (a device, or `oppi stream read`): with nobody watching, Blender captures nothing and asks for no redraws and ffmpeg sits idle, while the stream stays live; the picture comes back within about a second of someone opening it. It stops at the turn's final answer, or 60 seconds after the last Blender call ended, whichever comes first, and starts again at the next Blender call. **Stop Stream** in the app stops Blender drawing until you resume the stream, when it comes back by itself. When the 3D view changes size, the stream starts again at the new size.

The stream is `blender` (`blender-2` to `blender-4` while another program publishes to the first); `oppi stream list` shows it, and **Live Streams** must be on (Server Settings). The plugin adds the stream each time it starts; the server keeps it in memory and drops it about 10 minutes after it was last live or watched.

## When it cannot stream

It never holds up or fails a Blender call. When Blender is not running, the add-on does not answer, Blender shows no 3D view, Live Streams is off, or ffmpeg is missing, the call runs as usual with no stream. The reason goes to the server's log (`[live-blender] no live view: …`) and to the call's details (`liveBlender.unavailable`, which `oppi session inspect` shows), and the next Blender call tries again.

Capturing runs on Blender's main thread, which also runs the agent's commands and the UI, so what it adds keeps to about a third of Blender's time: the plugin times its reads and the redraws it asks for, and waits at least twice as long between them. A view that is slow to redraw, or a Blender too busy to keep up, streams fewer frames a second rather than slowing down.

## Configuration

`~/.pi/agent/live-blender.json`, read at each Blender call; every key is optional:

```json
{
  "servers": ["blender"],
  "tools": [],
  "stream": "blender",
  "port": 9876,
  "fps": 15,
  "width": 1280,
  "idleSeconds": 60,
  "capture": "viewport"
}
```

| Key | Default | Means |
|---|---|---|
| `servers` | `blender` | MCP servers (their names in `mcp.json`) whose tool calls are Blender work |
| `tools` | none | More tool names that are Blender work; `*` matches any run of characters |
| `stream` | `blender` | The live stream to publish to; at most 26 characters, so `-<port>` fits a stream name's 32 |
| `port` | `9876` | The Blender MCP add-on's port on 127.0.0.1, until a call's result names the session's own (below) |
| `fps` | `15` | Frames a second, 1 to 60 |
| `width` | `1280` | The largest frame width, 160 to 3840; the height follows the 3D view's shape |
| `idleSeconds` | `60` | How long it stays on after the last Blender call ended |
| `capture` | `viewport` | `viewport` reads back the frame Blender rendered; `offscreen` renders the view again as displayed, overlays and view transform included |

`LIVE_BLENDER_FFMPEG` in the server's environment picks another ffmpeg.

### A Blender for each session

An MCP server that opens a Blender of its own for each session names its port in every successful tool result, as `port` in `structuredContent` (a number), from a tool that declares an `outputSchema`: Oppi passes on structured results only from those. The plugin streams that Blender for that session from the next Blender call on, as `blender-<port>`, so each session's rows show its own scene. Sessions whose results name no port share the Blender on the configured one.

## Privacy and security

- It shows your Blender viewport to your own paired devices only, through your server's live streams. The stream counts as started by the session it streams for: the server pill's menu lists it under **Live Now** with that session, and the first stream of each session sends **Live Stream Started** to devices with push on ([Who started a stream](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/live-streams.md#who-started-a-stream)).
- It streams only from a session's Blender call until that turn ends or Blender goes quiet for `idleSeconds`; never in the background.
- The Python it runs in Blender is fixed: [`viewport.py`](viewport.py) and one `start(...)` call whose arguments are numbers, the capture name and the plugin's own token, never text from a model.
- Frames come back through a listener on an ephemeral port of 127.0.0.1 that takes one connection, from 127.0.0.1, that sends that stream's random token, then stops listening. The plugin never sees the stream's publish key.

## Install

Needs an Oppi server with durable sessions, ffmpeg (`brew install ffmpeg`), and Blender with the Blender MCP add-on listening on 127.0.0.1:9876 (the add-on's **Connect to MCP server**), driven by the `blender` MCP server in `~/.pi/agent/mcp.json`.

```bash
ln -s "$PWD" ~/.pi/agent/plugins/live-blender   # from this folder
oppi extensions reload
```

Once linked and reloaded, it is on for every durable session. `oppi extensions disable live-blender` turns it off, and `oppi extensions enable live-blender` back on. To keep it to one Agent, turn it off and name it in that Agent's plugins (`oppi agent update <agent> --plugins <the agent's plugins>,live-blender`): an Agent gets a plugin it names even while the plugin is off for other sessions.

## How it works

| File | Does |
|---|---|
| `server.ts` | `ToolTask` hooks report each Blender call's start and end, a code mode script's nested calls included (`call.parent`), to the controller; an `afterTool` hook keeps the stream, or why there was none, in the result of the call whose row showed it; `onYield` ends the turn; a Blender call's `structuredOutput` may name the session's port |
| `controller.ts` | Which Blender a session's stream shows, by port; when it streams and which row shows it: names the stream on the running call's row with `oppiHost().sessionLiveStreams(api, context).showOnRunningCall()` |
| `live-view.ts` | Publishes the stream, starts Blender's capture, and runs ffmpeg (scaled, the viewport's scene-linear colour encoded for display, x264 `ultrafast` `zerolatency`, a keyframe every 2 s) from Blender's raw frames into the stream's FLV publish; pauses Blender while nobody watches (`onWatchers`); publishes again with backoff when the server lets go of the publish or ffmpeg exits, and stops everything when Blender goes away or the stream is removed |
| `blender.ts` | The add-on's socket protocol (`execute_code`, as the Blender MCP server sends it) and the fixed code |
| `viewport.py` | In Blender: a `PRE_VIEW` draw handler reads back the view's rendered frame while a timer asks for a redraw up to `fps` times a second, spaced by the redraw's cost that a `POST_PIXEL` handler measures (or the timer renders it again off screen), and a thread sends the newest frame; it pauses and resumes at the plugin's `0` and `1` on the connection, and stops when the plugin closes it |
| `frames.ts` | The token-checked loopback listener for the frames |
| `config.ts` | `live-blender.json`, and which calls are Blender work |

See [Show work you watch](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/plugins.md#show-work-you-watch).

## Tests

`npm test` here runs the suites with the server's Vitest against a stand-in for the add-on (`test-blender.ts`, never your Blender) and real ffmpeg; `npm run typecheck` checks it against the server's `oppi/v1`.
