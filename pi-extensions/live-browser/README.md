# live-browser

An example Oppi [plugin](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/plugins.md): while an agent works in a browser with the tools it already has, you watch that browser live in the chat, under the tool row doing the work. It adds no way to drive a browser: the agent keeps the Chrome DevTools MCP, agent-browser, and code mode scripts that use either, with their logins. It uses only Oppi's public extension API, so it is also the reference for streaming work an extension watches.

## What you see

When the agent works in a watched browser with a browser tool (by the [configuration](#configuration)), the chat shows that browser live under the row of the call running then, with **Open** for the full viewer (beside the chat on iPad). A code mode script that drives the browser with those tools shows it under the code mode row. It stops 20 seconds after the browser goes quiet, and the view keeps the last picture, marked **Paused · waiting for the agent**, until the agent's next step in the browser starts it again; it goes as soon as the turn ends.

It captures the tab only while someone watches the stream (a device, or `oppi stream read`): with nobody watching, the screencast stops and ffmpeg sits idle while the stream stays live, and the picture comes back within about a second of someone opening it. **Stop Stream** in the app stops it until you resume the stream, when it comes back by itself.

The stream is `browser` (`browser-2` to `browser-4` while another program publishes to the first); `oppi stream list` shows it, and **Live Streams** must be on (Server Settings). The plugin adds the stream each time it starts; the server keeps it in memory and drops it about 10 minutes after it was last live or watched.

## When it starts

While any tool call runs in a session (code mode, bash, an MCP tool, anything), the plugin watches the configured browsers over CDP. These start the live view, or keep it on:

- a call that is browser work by the configuration below starts or ends, including the calls a code mode script makes. These cover what a page shows no sign of, such as reading a snapshot or typing into a field;
- while such a call runs, a tab is created, or its address changes (a load, a link, a form, a history change);
- while such a call runs, a tab comes to the front: CDP has no event for that, so the tab order (`/json/list`, newest activated first) is read every second while the browser is watched.

A watched browser is shared: other sessions, other programs such as a search tool, you, and pages that reload or redirect by themselves all change its tabs. So a browser's own changes count only for the sessions running a browser-work call, else for the session that started the view by hand or whose running call shows it already (a page that finishes loading after the call that clicked); a session running only other calls (bash, a search, a file read) never shows it. A program that drives the browser outside the configured tools and commands shows nothing until you add it to `tools` or `commands`. Changes on screen alone (screencast frames) do not keep it on: a blinking caret or an animated page would hold it open with no agent at work.

## Which tab

The tab of the newest activity: the one created, navigated, or brought to the front last. For an agent-browser call, it is that agent-browser session's tab (`~/.agent-browser/<session>.target`), so the view stays on its pinned tab while another tab changes. When the followed tab closes, the tab in front.

Chrome paints a tab only while it can be seen: a tab behind another in a visible window sends no frames, and the view shows its last frame until the tab comes to the front. The plugin never brings a tab forward.

## Configuration

`~/.pi/agent/live-browser.json`, read at each tool call; every key is optional:

```json
{
  "endpoints": ["http://127.0.0.1:9333"],
  "tools": ["mcp__chrome_devtools__*"],
  "commands": ["agent-browser"],
  "agentBrowser": true
}
```

| Key | Default | Means |
|---|---|---|
| `endpoints` | `http://127.0.0.1:9333` | The browsers to watch: `http://host:port` of a `--remote-debugging-port`, or a browser `ws://` URL |
| `tools` | the Chrome DevTools MCP's tools | Tool names that are browser work; `*` matches any run of characters |
| `commands` | `agent-browser` | Programs that are browser work when a call's `command` argument runs them (bash, a code mode script's bash) |
| `agentBrowser` | `true` | Also watch the browser an agent-browser session runs itself (`agent-browser get cdp-url`, asked only while that session's daemon runs) and follow its session tab. A path names the `agent-browser` to ask |

An empty list turns that kind of match off. `LIVE_BROWSER_FFMPEG` in the server's environment picks another ffmpeg.

## By hand

`browser_live_view` with `action: "start"` shows a tab (`tab`: a target id, or text of its address or title; default the tab used last, else the tab in front) until the agent stops it or its turn ends. `action: "stop"` stops it, and it does not start by itself again in that session until the turn ends. The tool description tells the model to use it only when you ask.

## Privacy

- It shows your **signed-in** browser, with whatever its tabs hold, to your own paired devices only, through your server's live streams. The stream counts as started by the session it streams for: the server pill's menu lists it under **Live Now** with that session, and the first stream of each session sends **Live Stream Started** to devices with push on ([Who started a stream](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/live-streams.md#who-started-a-stream)).
- It streams only while a session runs a browser-work call (or one that started the view by hand), and for at most 20 seconds after; never in the background, and never after the turn ends. It cannot tell your own clicks in that browser from the agent's while such a call runs: switching tabs there then shows your tab.
- It watches the configured browsers' tab addresses while any tool call runs, and closes the connections 20 seconds after the last call ends.
- It only observes. Its CDP client sends target discovery and a tab's screencast (`Target.setDiscoverTargets`, `getTargets`, `attachToTarget`, `detachFromTarget`, `Page.startScreencast`, `stopScreencast`, `screencastFrameAck`) and refuses anything else, so it never launches, closes, focuses, or navigates a browser or tab, and never runs script in a page.

## Install

Needs an Oppi server with durable sessions and ffmpeg (`brew install ffmpeg`), and a browser with a debugging port: the Chrome the Chrome DevTools MCP uses (`--browser-url`), or agent-browser's.

```bash
ln -s "$PWD" ~/.pi/agent/plugins/live-browser   # from this folder
oppi extensions reload
oppi extensions disable live-browser             # off for sessions without an Agent
oppi agent update <agent> --plugins <the agent's plugins>,live-browser
```

An Agent gets a plugin it names even while the plugin is off for other sessions.

## How it works

| File | Does |
|---|---|
| `server.ts` | `ToolTask` hooks report every call's start and end, a code mode script's nested calls included (`call.parent`), to the controller, by the Oppi Session they run in (`DurableSessionDoc`: a conversation id is unique only within its Session's store); an `afterTool` hook keeps the stream in the result of a call whose row showed it; `onYield` ends the turn |
| `controller.ts` | When the view runs, which tab it shows, and which row shows it: names the stream on the running call's row with `oppiHost().sessionLiveStreams(api, context).showOnRunningCall()` |
| `watch.ts` | One watched browser: tab creation, address changes, and the front tab |
| `cdp.ts` | The observe-only CDP client |
| `live-view.ts` | The tab's screencast JPEGs through ffmpeg (x264 `zerolatency`, a keyframe every 2 s, one 1280×800 frame size so it can switch tabs) into the stream's FLV publish; the screencast runs only while someone watches (`onWatchers`), and a publish the server lets go of is published again with backoff |
| `agent-browser.ts` | An agent-browser session's tab and browser, read without starting anything |
| `config.ts` | `live-browser.json`, and which calls are browser work |

See [Show work you watch](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/plugins.md#show-work-you-watch).

## Tests

`npm test` here runs the suites with the server's Vitest against a throwaway headless Chromium on its own debugging port (never your browser) and real ffmpeg; `npm run typecheck` checks it against the server's `oppi/v1`.
