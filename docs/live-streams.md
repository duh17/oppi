# Live streams

Watch live video, with its sound, from the server's Mac in Oppi: the iOS Simulator, a headless browser, the desktop through a screen recorder, an app that draws its own frames such as Blender, or anything else that publishes RTMP. Live streams are view only. Programs on the Mac can [read a stream](#read-a-stream) too, to record it or take a frame.

## Turn it on

1. Turn on **Live Streams** in **Server Settings**. It is off on a new server. From the host: `oppi config set features.liveStreams true`, then restart.
2. Add a stream: `oppi stream add sim`. It prints the stream's push URL, `rtmp://127.0.0.1:1935/live/sim-…`, and commands that publish to it.

| Command | What it does |
|---|---|
| `oppi stream add <name>` | Adds a stream and prints its push URL and producer commands. A name is 1 to 32 lowercase letters, digits, and hyphens. |
| `oppi stream list` | Lists streams, whether each is live, not live, or paused, how many devices watch it, how many local programs read it, who added it and who started its publish ([Who started a stream](#who-started-a-stream)), and its push URL |
| `oppi stream read <name>` | Writes the stream to stdout as FLV ([Read a stream](#read-a-stream)) |
| `oppi stream pause <name>` | Stops a stream, as **Stop Stream** in the app does: its publisher is disconnected and refused until you resume it, across server restarts |
| `oppi stream resume <name>` | Takes publishes to a paused stream again |
| `oppi stream remove <name>` | Removes a stream. Its publisher is disconnected, and devices watching it show **Stream removed**. |
| `oppi stream show <name>` | Run from a tool call (bash, or bash in a code mode script) of a durable session: the chat shows the stream live under that call's row until the call ends. `--label <text>` names it; `--session <id>` picks another running session's current call. |
| `oppi stream hide <name>` | Takes the stream off the calling session's rows before the call ends |

Add `--json` for an agent. Sessions can run these commands.

## From an agent

In a durable session, an agent shows you its work live in four steps:

1. `oppi stream add demo` prints the stream's push URL.
2. Start the producer in the background, so the tool call returns: `ffmpeg -re -f lavfi -i testsrc2=size=1280x720:rate=30 -c:v libx264 -preset ultrafast -tune zerolatency -g 30 -bf 0 -pix_fmt yuv420p -f flv '<push URL>' >/dev/null 2>&1 &`
3. `oppi stream show demo` from a tool call: the chat shows the stream live under that call's row while the turn runs.
4. Put `![demo](stream:demo)` in the final reply or a note, so it stays in place after the turn.

While the stream is live, the chat's **Live** pill above the composer plays it too ([Watch](#watch)).

## Who started a stream

Oppi records who started each stream, so you always know what your Mac streams.

| Started by | When |
|---|---|
| You | `oppi stream add` in a terminal outside any session |
| A session | That session's tool call ran `oppi stream add`. The command reads the session it runs in from `OPPI_CALLER_SESSION_ID`, which Oppi sets in every tool call's shell. |
| A plugin in a session | A plugin's tool or hook published into the stream from that session ([`live-browser`](https://github.com/duh17/oppi/tree/main/pi-extensions/live-browser), say) |

A publish counts as started by:

- a plugin's publish: the plugin, in the session it published from;
- a program's publish (ffmpeg, OBS): the session whose tool call ran `oppi stream show <name>` during that publish or within a minute before it, and the producer's reconnects within a minute; otherwise whoever added the stream.

A stream added before Oppi kept this names no one. This is attribution, not a lock: a program can leave out or change `OPPI_CALLER_SESSION_ID`.

In the app, while any stream on a server is live, that server's pill (on a wide iPad, its item on the rail) wears a red dot on the server's badge. Its menu opens with **Live Now**: each live stream with who started it, and **Stop**, which stops the stream as **Stop Stream** does, without asking. **Resume** in the stream's viewer takes it back.

When a session, or a plugin in a session, starts publishing to a stream, every device with [push](notifications.md) on gets **Live Stream Started**, such as "Coder started streaming sim": the session's Agent, else its name. It comes once per session and stream: a reconnect, or that session's next publish to the stream, sends none. Streams you started never alert.

## Publish

The server takes streams on `127.0.0.1` only, on port 1935, while Live Streams is on and a stream exists. `oppi config set liveStreams.rtmpPort <port>` moves it.

| Source | How |
|---|---|
| iOS Simulator | `idb video-stream --udid <udid> --format mjpeg --fps 30 \| ffmpeg -fflags nobuffer -flags low_delay -probesize 32 -analyzeduration 0 -use_wallclock_as_timestamps 1 -f mjpeg -i - -fps_mode passthrough -c:v libx264 -preset ultrafast -tune zerolatency -g 30 -bf 0 -pix_fmt yuv420p -f flv '<push URL>'`. Needs [idb](https://fbidb.io); no Screen Recording permission. The Simulator need not be on screen. idb's own `--format h264` works with `-c copy`, but arrives about 100 ms later and with a keyframe only every few seconds. |
| Test pattern with a tone | `ffmpeg -re -f lavfi -i testsrc2=size=1280x720:rate=30 -f lavfi -i sine=frequency=440 -c:v libx264 -preset ultrafast -tune zerolatency -g 30 -bf 0 -pix_fmt yuv420p -c:a aac -f flv '<push URL>'` |
| A file or a URL, with its sound | `ffmpeg -re -i <input> -c:v libx264 -preset ultrafast -tune zerolatency -g 30 -bf 0 -pix_fmt yuv420p -c:a aac -f flv '<push URL>'`. Add `-an` for the picture alone. |
| An app that draws its own frames (Blender, a game engine, a canvas, matplotlib or p5, headless browser screenshots) | The app writes each frame to ffmpeg's stdin as it draws it: raw pixels to `ffmpeg -f rawvideo -pix_fmt rgba -s 1280x720 -use_wallclock_as_timestamps 1 -i - -fps_mode passthrough -c:v libx264 -preset ultrafast -tune zerolatency -g 30 -bf 0 -pix_fmt yuv420p -f flv '<push URL>'`, or PNG and JPEG images with `-f image2pipe` in place of `-f rawvideo -pix_fmt rgba -s 1280x720`. Better than capturing the screen: it needs no Screen Recording permission, the stream holds the app's picture and nothing else on the screen, and it goes on while the window is behind others. See [Stream an app's own frames](#stream-an-apps-own-frames). |
| The screen | A recorder that publishes RTMP, such as OBS (Settings → Stream → Custom: the server `rtmp://127.0.0.1:1935/live` and the part after `live/` as the key) or rec-rs. The recorder asks macOS for Screen Recording itself. OBS sends its desktop audio and microphone as AAC unless you mute them in its mixer. |
| A plugin's tool | The tool publishes through the server, adding its stream, and never sees the key ([Stream a tool's work live](extensions/plugins.md#stream-a-tools-work-live)). A stream a plugin adds is not saved: it goes about 10 minutes after it was last live or watched, and with a server restart. The example [`live-browser`](https://github.com/duh17/oppi/tree/main/pi-extensions/live-browser) plugin streams the browser an agent drives with its own tools, under the tool row at work. |

- Video is H.264, or HEVC over Enhanced RTMP. Audio is AAC, the audio RTMP carries by default: point any RTMP publisher with AAC audio at your stream key, and Oppi plays the sound. AAC-LC and HE-AAC (v1 and v2) play. Other audio (MP3, Opus, Speex, another AAC profile) is dropped and the video plays on; the server logs why once a publish (`live_stream.unsupported_audio`).
- A publish needs video: audio alone stays at **Starting…**.
- For low delay, send a keyframe every second or two and no B-frames. With ffmpeg, encode with x264 and `-tune zerolatency`: its VideoToolbox encoders hold back 5 to 12 frames (about 170 to 400 ms) even with `-realtime 1`, where x264 takes about 5 ms.
- One program publishes to a stream at a time. A push with a key that names no stream is refused.
- A push to a paused stream is refused with `NetStream.Publish.Denied`: ffmpeg prints `Stream <name> is paused` and exits, and a producer that tries again (a shell loop, a recorder's reconnect) is refused each time. The server logs these refusals at most once a minute per stream, without the key.

## Stream an app's own frames

An app that renders its own picture can publish it without the screen: it reads each frame back as pixels and writes them to ffmpeg's stdin, with the command in [Publish](#publish).

- `-use_wallclock_as_timestamps 1` stamps each frame with the time it arrived, so frames that come unevenly play at their real pace.
- Width and height must be even, for `yuv420p`.
- A GPU readback (OpenGL, Blender) starts at the bottom row: add `-vf vflip`.
- Leave the sound out. A stream with sound, even silence from `anullsrc`, holds each picture back to keep it in step ([Watch](#watch)), and ffmpeg keeps running on an endless `anullsrc` after the app closes its stdin.
- Write from a thread of its own and keep only the newest frame. A full pipe blocks the writer, and a blocked draw loop freezes the app.
- Stop by closing ffmpeg's stdin: the publish ends and viewers show **Paused**. When the stream is stopped or removed, ffmpeg exits, so check it before each frame.

### Blender's 3D viewport

The example [`live-blender`](https://github.com/duh17/oppi/tree/main/pi-extensions/live-blender) plugin ([Examples](extensions/plugins.md#examples)) streams the viewport under each Blender MCP tool row while the call runs. Its [`viewport.py`](https://github.com/duh17/oppi/blob/main/pi-extensions/live-blender/viewport.py) is the reference for capturing Blender by hand:

- A `PRE_VIEW` draw handler on `SpaceView3D` reads the region's colour buffer (`gpu.state.active_framebuffer_get().read_color(...)`), which holds the frame Blender already rendered for the view: a few milliseconds a frame, about 15 frames a second even in Material Preview. A timer calls `area.tag_redraw()` so frames keep coming while nothing changes.
- That frame is scene-linear, before Blender's overlays and view transform: encode it for display in ffmpeg (`lutrgb` with the sRGB curve, as the plugin's `live-view.ts` does), and expect no grid, gizmos or outlines. Its size is the region's: start again when the view changes size.
- Rendering the view again with `GPUOffScreen.draw_view3d` keeps the overlays and view transform, but costs a second render each frame: in EEVEE about 0.3 s, which stalls Blender's own window.

## Watch

- `oppi://stream/sim` opens the stream: full screen on iPhone, in a pane on iPad. Pinch to zoom, and double-tap for 2×. The picture keeps the stream's own shape.
- In a reply or a Markdown note, `![Simulator](stream:sim)` or `![[stream:sim]]` shows a small live view in place. `[Simulator](stream:sim)` and `[[stream:sim]]` link to the stream. In an Org note, `[[stream:sim]]` shows it in place. Tap a live view to open the stream.
- `![Simulator|300x600](stream:sim)` sets the size, as it does for an image. Without one, the view takes the stream's shape, at most 1¼ times as tall as it is wide.
- The stream is the one on the server the reply or note came from.
- A tool that streams its work names the stream on its row, and an agent can put a stream under the call it runs with `oppi stream show <name>`. While the turn runs, the chat shows the stream live under the newest row that names it, with **Open**; when the turn ends, the view goes.
- A durable chat's **Live** pill, above the composer, stays while a stream its session publishes is live: one it added or showed (`oppi stream add`, `oppi stream show`), or a plugin's from it ([Who started a stream](#who-started-a-stream)). It reads the stream's name and **live** beside a red dot, or how many streams. For a minute after the publish ends it says **paused**, so a producer that starts again keeps it. Open it to play the stream in the drawer; the drawer's button opens it full screen on iPhone, or beside the chat on iPad. The stream plays only while its drawer or page is open. `oppi extensions disable live-streams` turns the pill off.
- **Stop Stream**, in the viewer's **…** menu, asks first, then stops the stream on the server: the program publishing to it is disconnected and refused until someone resumes it. Every viewer of it shows **Stopped**, and the viewer offers **Resume**. A stop or resume from any device, or from `oppi stream pause|resume`, shows on every screen that shows the stream.
- **Picture in Picture**, the button beside **…** in the viewer and an item in a live view's hold menu, plays the stream in a floating window over other sessions and other apps. Pause in the window disconnects and keeps the last picture; play connects again. The window says **Paused**, **Not live**, **Stopped** or **Can't play this stream** in place of the picture. Its restore button returns to the viewer, or opens it again. Closing the window disconnects. One stream plays in Picture in Picture at a time: starting another replaces it. A Mac without Picture in Picture offers neither.
- A stream with sound plays it in step with the picture: the viewer and Picture in Picture with sound on, a live view in a reply, a note or a tool row muted. The speaker shows while the publish has sound: in the viewer's bar, and in a live view's corner. Its sound and picture wait just long enough for the latest frames to arrive in time, so an uneven moment on the network does not break up the sound: about a quarter of a second behind ffmpeg on the same Mac, more over a slower network, and less again once it settles. A stream without sound shows each picture as it arrives.
- One sound plays at a time. A stream's sound stops other audio the app plays (a voice reply, an audio file), and other audio starting mutes the stream. The lock screen and Control Center show the stream's name, with play and pause. A call pauses the sound and it comes back after; unplugged headphones pause it until you play it again.
- **Pin Stream**, in the same menu, keeps the stream on the **Pinned** screen, which says whether it is **Live**, **Not live**, or **Stopped**. A tap opens it. A stream link's hold menu and an iPad pane's menu pin it too.

| It says | Meaning |
|---|---|
| **Live** | Pictures are arriving |
| **Connecting…**, **Starting…** | The stream is opening, or waiting for its first picture |
| **Reconnecting…** | The connection dropped, or a picture did not decode; Oppi tries again after a pause |
| **Paused** | The publish ended after this view showed it: the last picture stays until the next publish, which plays by itself. Under a tool row it says **Paused · waiting for the agent**. |
| **Not live** | Nothing is publishing to the stream right now, and this view has no picture of it |
| **Stopped** | The stream is stopped (`oppi stream pause`): nothing can publish to it until **Resume** in the viewer, or `oppi stream resume <name>` |
| **Can't play this stream** | The device failed to decode the stream three times in a row, as with 10-bit or 4:4:4 HEVC. **Retry** tries again. |
| **Stream removed**, **No stream named …**, **Live Streams is off** | Nothing to show. **Retry** tries again. |

A live view connects only while it is on screen. Scrolled away, in the background, or behind App Lock, it disconnects and shows nothing, so a paused picture is gone when it comes back. A view playing sound is the exception: in the background or behind App Lock it keeps playing the sound alone, with the lock screen's controls, and the picture comes back when you return. Scrolled away or closed, it stops. A stream in Picture in Picture stays connected until you close its window, even with the app in the background or locked. An image or PDF export of a reply or note shows a card with the stream's name instead.

## Read a stream

`oppi stream read <name>` writes a stream to stdout as FLV: the stream's last keyframe and the frames since, then each frame as it arrives, video and AAC audio, with the publisher's timestamps. Pipe it to ffmpeg or any program that reads FLV.

| To | Run |
|---|---|
| Record | `oppi stream read sim \| ffmpeg -f flv -i - -c copy -movflags +frag_keyframe+empty_moov sim.mp4` |
| Take one frame | `oppi stream read sim \| ffmpeg -f flv -i - -frames:v 1 -update 1 sim.png` |
| Show it on an Apple TV | `oppi stream read sim \| tvpipe play --to "Living Room" --no-realtime -- -f flv -i pipe:0` |

- It waits for a publish when the stream is not live, and exits 0 when the publish ends or the publisher changes its resolution or codec, so one read is one playable file. Run it again for the next publish.
- It exits 1 when the stream is removed, Live Streams goes off, or the server stops.
- A reader that falls behind skips ahead to the next keyframe, as a slow device does, so a recording can have gaps.
- HEVC streams come out as Enhanced FLV, which needs ffmpeg 6.1 or later.
- A read works only on the server's own Mac, through the owner's local socket; no device or network request can read a stream this way.

## Privacy and security

- Only programs on the server's Mac can publish, and only with the stream's key. The key is a publishing name, not a password to Oppi: it opens nothing else and never reaches a device. Programs on the Mac can read it in the server's data directory (`live-streams.json`).
- A producer that takes the push URL on its command line, as ffmpeg does, shows the key in the process list while it runs: any user or program on the Mac can read it with `ps`.
- Only paired devices can watch, over the server's connection. Revoking a device disconnects its streams.
- Local programs running as you can read any stream with `oppi stream read`, and that includes agents: a session can record or look at a stream when you ask it to. A stream of the screen then reaches them without their own Screen Recording permission. To keep an agent from reading streams, refuse `oppi stream read` in a plugin's `beforeTool` hook, as a permission gate does ([Ask the user](extensions/plugins.md#ask-the-user)). Programs running as another user cannot read a stream, and nothing on the network can.
- A paired device can stop and resume a stream, and pin it. Only the server's owner adds and removes streams, and no device ever sees a key.
- A [sandbox](sandbox.md) session cannot publish or get a key: its VM reaches neither the ingest nor Oppi's API on the Mac's loopback, since the VM passes only HTTP and TLS and never to loopback or private addresses, and it mounts neither the key file nor the local socket. A plugin the workspace opts in runs on the Mac and can publish for it, as any plugin can.
- The server records and keeps nothing. A program that reads a stream keeps what it writes.
