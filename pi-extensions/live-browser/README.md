# live-browser

An example Oppi [plugin](../../docs/extensions/plugins.md): the agent drives a private headless browser, and while it works you watch that browser live in the chat. It uses only Oppi's public extension API, so it is also the reference for streaming a tool's work live.

## What the agent gets

| Tool | Does |
|---|---|
| `browser_navigate` | Opens an `http(s)` address. `watch: true` first waits up to 20 s for you to open the live view. |
| `browser_snapshot` | The page as an accessibility tree, one line per element, with a ref (`[ref=e12]`) on each one it can act on |
| `browser_click` | Clicks by ref, or by screenshot pixel (`x`, `y`) |
| `browser_type` | Types into a field by ref (replacing what it holds) or where the focus is; `submit` presses Enter |
| `browser_press` | Presses Enter, Tab, Escape, Backspace, Delete, Space, an arrow, Home, End, PageUp, or PageDown |
| `browser_scroll` | Scrolls the page, or what is under a ref or point |
| `browser_screenshot` | The page as a 1280×800 image; its pixels are click coordinates |
| `browser_close` | Closes the browser and deletes its profile |

Each conversation has its own browser. It starts at the first tool call and closes after `browser_close`, after 10 minutes without one, or with the server. The tools are not offered to code mode scripts, so every action is its own row in the chat.

## What you see

While a turn uses the browser, the chat shows it live under the newest browser row, with **Open** for the full viewer (beside the chat on iPad). The live view starts with the first action and stops 20 seconds after the last one, or as soon as the turn ends. It publishes to the stream `browser`, or `browser-2` to `browser-4` while another session's browser uses the first; `oppi stream list` shows them, and **Live Streams** must be on (Server Settings → Features). Without it, or without ffmpeg, the tools still work and say there is no live view.

## Privacy

- The browser runs a new temporary profile, deleted when it closes: none of your logins, cookies, history, or extensions. It opens only `http` and `https` addresses, refuses downloads, declines `confirm` and `prompt` dialogs, and follows a link that opens a new tab in its one page.
- It is still a browser on your Mac: it reaches whatever your Mac reaches, including your local network and `localhost`. Page content can try to steer the agent.
- No macOS permission is needed: Chromium draws its own frames.

## Install

Needs an Oppi server with durable sessions, Chromium (Playwright's headless shell: `npx playwright install chromium-headless-shell`, or Google Chrome), and ffmpeg (`brew install ffmpeg`).

```bash
ln -s "$PWD" ~/.pi/agent/plugins/live-browser   # from this folder
oppi extensions reload
oppi extensions disable live-browser             # off for sessions without an Agent
oppi agent update <agent> --plugins <the agent's plugins>,live-browser
```

An Agent gets a plugin it names even while the plugin is off for other sessions. `LIVE_BROWSER_CHROME` and `LIVE_BROWSER_FFMPEG` in the server's environment pick other binaries.

## How it streams

`live-view.ts` takes the page's frames (CDP screencast JPEGs) through ffmpeg (x264 `zerolatency`, a keyframe every 2 s) into `oppiHost().liveStreams(api.env).publish(name)`, which takes FLV and keeps the stream's key to the server. Each tool names the stream in its row's details, `{ liveStream: { name, label } }`, before it acts, and the app shows the stream under that row. See [Stream a tool's work live](../../docs/extensions/plugins.md#stream-a-tools-work-live).

## Tests

`npm test` here runs the suites with the server's Vitest against a real Chromium and ffmpeg; `npm run typecheck` checks it against the server's `oppi/v1`.
