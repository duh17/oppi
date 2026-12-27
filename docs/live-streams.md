# Live streams

> **With an Oppi server.** On Pi Roam: not there yet.

Watch live video and audio from the server's Mac in Oppi: the iOS Simulator, a headless browser, the screen, an app that draws its own frames (such as Blender), or any RTMP publisher. Live streams are view-only; local programs on the Mac can also [read a stream](#read-a-stream) to record or grab frames.

## Turn it on

1. Turn on **Live Streams** in **Server Settings** (off on a new server). From the host: `oppi config set features.liveStreams true` and restart.
2. Add a stream: `oppi stream add sim`. It prints the push URL (`rtmp://127.0.0.1:1935/live/sim-…`) and example commands.

| Command | Does |
|---|---|
| `oppi stream add <name>` | Creates a stream (1–32 lowercase letters, digits, hyphens) and prints its push URL |
| `oppi stream list` | Shows status (`live`, `not live`, `paused`), viewer/reader counts, origin, and push URL |
| `oppi stream read <name>` | Writes the stream as FLV to stdout ([Read a stream](#read-a-stream)) |
| `oppi stream watch <name>` | Prints the stream's watchers as JSON lines, now and at each change ([Idle while nobody watches](#idle-while-nobody-watches)) |
| `oppi stream pause\|resume <name>` | Stops and refuses publishers across restarts, or resumes accepting them |
| `oppi stream remove <name>` | Deletes the stream and disconnects publishers and viewers |
| `oppi stream show <name>` | Run inside a durable tool call (or code mode bash) to show the stream under that call's row (`--label <text>`, `--session <id>`) |
| `oppi stream hide <name>` | Removes the stream from the calling session's rows early |

Add `--json` for machine-readable output. Sessions can run these commands directly.

## From an agent

In a durable session, show live work in four steps:

1. `oppi stream add demo` prints the push URL.
2. Start the producer in the background so the tool call returns:
   ```bash
   ffmpeg -re -f lavfi -i testsrc2=size=1280x720:rate=30 -c:v libx264 -preset ultrafast -tune zerolatency -g 30 -bf 0 -pix_fmt yuv420p -f flv '<push URL>' >/dev/null 2>&1 &
   ```
3. Run `oppi stream show demo` inside a tool call to display the stream under that row while the turn runs.
4. Put `![demo](stream:demo)` in the final reply or note so it stays playable after the turn.

While the stream is live, the chat's **Live** pill above the composer plays it too ([Watch](#watch)).

## Publish

The server listens on `127.0.0.1:1935` only while **Live Streams** is on and at least one stream exists (`oppi config set liveStreams.rtmpPort <port>` changes the port).

Use these low-delay output flags with `ffmpeg`:

```bash
-c:v libx264 -preset ultrafast -tune zerolatency -g 30 -bf 0 -pix_fmt yuv420p -f flv '<push URL>'
```

Add `-c:a aac` for audio, or `-an` for video only.

| Source | Input flags / Publisher |
|---|---|
| **iOS Simulator** (via [idb](https://fbidb.io), no Screen Recording permission) | `idb video-stream --udid <udid> --format mjpeg --fps 30 \| ffmpeg -fflags nobuffer -flags low_delay -probesize 32 -analyzeduration 0 -use_wallclock_as_timestamps 1 -f mjpeg -i - -fps_mode passthrough <output flags>` |
| **Test pattern + tone** | `ffmpeg -re -f lavfi -i testsrc2=size=1280x720:rate=30 -f lavfi -i sine=frequency=440 <output flags with -c:a aac>` |
| **File or URL** | `ffmpeg -re -i <input> <output flags with -c:a aac or -an>` |
| **App's own frames** (Blender, canvas, game engine, screenshots) | Pipe raw pixels (`-f rawvideo -pix_fmt rgba -s 1280x720 -use_wallclock_as_timestamps 1 -i - -fps_mode passthrough`) or PNG/JPEG (`-f image2pipe`) into `ffmpeg` ([below](#stream-an-apps-own-frames)) |
| **Screen** (OBS, `rec-rs`) | Custom RTMP server `rtmp://127.0.0.1:1935/live`, stream key = the part after `live/`. Recorder handles macOS Screen Recording permission and AAC audio. |
| **Plugin tool or hook** | Publish via `oppiHost().liveStreams` without seeing the key ([Stream a tool's work live](extensions/plugins.md#stream-a-tools-work-live)). Examples: [`live-browser`](https://github.com/duh17/oppi/tree/main/pi-extensions/live-browser), [`live-blender`](https://github.com/duh17/oppi/tree/main/pi-extensions/live-blender). |

- **Codecs:** Video must be H.264, or HEVC over Enhanced RTMP. Audio must be AAC-LC or HE-AAC (v1/v2); unsupported audio (MP3, Opus, Speex) is dropped while video plays on (`live_stream.unsupported_audio` in server logs). Video is required—audio-only streams stay at **Starting…**.
- **Low delay:** Send keyframes every 1–2 seconds with no B-frames (`-bf 0`). Prefer `libx264 -tune zerolatency` over VideoToolbox, which buffers ~5–12 frames.
- **Conflicts and pause:** Only one publisher may connect per stream. An unknown key is rejected; a paused stream refuses publishes with `NetStream.Publish.Denied` until resumed.

## Stream an app's own frames

Piping rendered frames straight to `ffmpeg` needs no Screen Recording permission, captures only the app's view, and keeps working behind other windows. Follow these rules:

- Pass `-use_wallclock_as_timestamps 1` so uneven frame arrivals play at real pace.
- Keep width and height **even** (required by `yuv420p`).
- Add `-vf vflip` for bottom-up GPU readbacks (OpenGL, Blender).
- **Omit audio** (no `anullsrc`): audio adds sync buffering and prevents `ffmpeg` from exiting when stdin closes.
- Write from a dedicated thread keeping only the newest frame so a full pipe never freezes the app's draw loop.
- Close `ffmpeg`'s stdin to stop (`Paused` on viewers), and check whether `ffmpeg` exited (e.g. if the user stopped or removed the stream) before writing the next frame.

For a complete Blender example (fast `PRE_VIEW` framebuffer readback vs offscreen rendering), see [`pi-extensions/live-blender`](https://github.com/duh17/oppi/tree/main/pi-extensions/live-blender).

## Idle while nobody watches

A stream's **watchers** are the paired devices watching it plus the local programs reading it (`oppi stream read`). The server tells a producer each time that number changes, so it can stop capturing and encoding while it is 0 instead of polling `oppi stream list`:

```bash
oppi stream watch blender
{"name":"blender","watchers":0}
{"name":"blender","watchers":1}
```

- It prints the number at once, then one line at each change. It follows the name: it keeps running through a publish that ends, a pause, and the stream's removal (`0`).
- It exits `1` when the server stops or the connection drops, so the producer can fall back to running and start the watch again.
- An RTMP publisher that sends nothing for 30 seconds is dropped. At 0, end the publish (stop `ffmpeg`); at the next watcher, publish again: the new publish starts with a keyframe, so the picture appears at once.
- Plugins get the same signal in process: `onWatchers(name, listener)` ([Stream a tool's work live](extensions/plugins.md#stream-a-tools-work-live)). The [`live-browser`](https://github.com/duh17/oppi/tree/main/pi-extensions/live-browser) and [`live-blender`](https://github.com/duh17/oppi/tree/main/pi-extensions/live-blender) plugins stop capturing at 0, keep their publish open, and show a picture within about a second of a viewer joining.

## Who started a stream

Oppi attributes every stream and publish so you always know what your Mac is streaming:

- **You:** `oppi stream add` run outside a session.
- **A session:** `oppi stream add` or `oppi stream show` from a tool call (via `OPPI_CALLER_SESSION_ID`), including producer reconnects within 1 minute.
- **A plugin:** published from a session's tool or hook.

Attribution is informational, not a security lock. While any stream is live, the server pill shows a red dot and lists **Live Now** (with origin and a one-tap **Stop**). When a session or plugin begins streaming, paired devices with push get a [**Live Stream Started**](notifications.md#what-you-get) alert.

## Watch

- **Viewer:** `oppi://stream/<name>` opens full screen on iPhone or in a pane on iPad (pinch/double-tap to zoom). **…** offers **Stop Stream** (pauses on the server until **Resume**) and **Pin Stream**.
- **Inline embeds:** `![Label](stream:name)` or `![[stream:name]]` in Markdown (or `[[stream:name]]` in Org) embeds a live view; `[Label](stream:name)` links to it. Optional size: `![Label|300x600](stream:name)`. Tap to open full viewer.
- **Tool rows & Live pill:** Tools setting `details.liveStream` or running `oppi stream show <name>` display the stream under the active row during the turn. A durable chat also shows a **Live** pill above the composer while its session publishes (and **paused** for 1 minute after a publish ends); tap it to watch in the drawer. Disable the pill with `oppi extensions disable live-streams`.
- **Audio & Picture in Picture:** Streams with AAC play sound in the viewer and PiP (muted inline until unmuted). Audio holds the app's single playback slot with Lock Screen / Control Center controls and adds ~250 ms jitter buffering; video-only streams draw each frame immediately. PiP plays one stream at a time over other apps.
- **Connection lifecycle:** Inline views connect only while visible (background/App Lock disconnects video-only views; views playing audio keep audio going; PiP stays connected until closed). Exports show a static card.

| Status | Meaning |
|---|---|
| **Live** | Receiving frames |
| **Connecting…** / **Starting…** / **Reconnecting…** | Opening, waiting for first frame, or retrying after a drop |
| **Paused** | Publish ended; last frame stays until the next publish resumes automatically |
| **Not live** | No active publisher |
| **Stopped** | Paused via **Stop Stream** or `oppi stream pause`; tap **Resume** or run `oppi stream resume` |
| **Can't play this stream** | Decode failed three times (e.g., 10-bit or 4:4:4 HEVC) |

## Read a stream

`oppi stream read <name>` writes FLV (latest keyframe onward, video + AAC) to stdout over the local Unix socket:

```bash
# Record to MP4
oppi stream read sim | ffmpeg -f flv -i - -c copy -movflags +frag_keyframe+empty_moov sim.mp4

# Grab one PNG frame
oppi stream read sim | ffmpeg -f flv -i - -frames:v 1 -update 1 sim.png
```

- Waits if not live; exits `0` when the publish ends or resolution/codec changes (so one read = one playable file). Exits `1` if removed, turned off, or the server stops.
- Slow readers skip to the next keyframe. HEVC outputs Enhanced FLV (needs `ffmpeg` 6.1+).

## Privacy and security

- **Loopback publish only:** Only local programs on the Mac can publish using the stream key (`live-streams.json`). The key opens nothing else and never leaves the Mac, though passing it on `ffmpeg`'s command line makes it visible in `ps`.
- **Paired devices watch:** Only paired devices watch, pause, resume, or pin streams; revoking a device disconnects it. Only the owner adds or removes streams.
- **Local reads:** Any process running as your Mac user (including host agents) can run `oppi stream read`. Block it with a `beforeTool` hook ([Ask the user](extensions/plugins.md#ask-the-user)) if you don't want agents reading streams. Network callers and other users cannot read streams.
- **Sandboxes:** A [sandbox](sandbox.md) VM cannot reach loopback ingest, the local API, or `live-streams.json`. Only an opted-in host plugin can publish for it.
- **Nothing stored:** The server keeps only the latest keyframe group in memory and writes no video or audio to disk.
