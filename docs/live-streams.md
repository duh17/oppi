# Live streams

Watch live video from the server's Mac in Oppi: the iOS Simulator, a headless browser, the desktop through a screen recorder, or anything else that publishes RTMP. Live streams are view only.

## Turn it on

1. Turn on **Live Streams** in **Server Settings → Features**. It is off on a new server. From the host: `oppi config set features.liveStreams true`, then restart.
2. Add a stream: `oppi stream add sim`. It prints the stream's push URL, `rtmp://127.0.0.1:1935/live/sim-…`, and commands that publish to it.

| Command | What it does |
|---|---|
| `oppi stream add <name>` | Adds a stream and prints its push URL and producer commands. A name is 1 to 32 lowercase letters, digits, and hyphens. |
| `oppi stream list` | Lists streams, whether each is live, how many devices watch it, and its push URL |
| `oppi stream remove <name>` | Removes a stream. Its publisher is disconnected, and devices watching it show **Stream removed**. |

Add `--json` for an agent. Sessions can run these commands.

## Publish

The server takes streams on `127.0.0.1` only, on port 1935, while Live Streams is on and a stream exists. `oppi config set liveStreams.rtmpPort <port>` moves it.

| Source | How |
|---|---|
| iOS Simulator | `idb video-stream --udid <udid> --format mjpeg --fps 30 \| ffmpeg -fflags nobuffer -flags low_delay -probesize 32 -analyzeduration 0 -use_wallclock_as_timestamps 1 -f mjpeg -i - -fps_mode passthrough -c:v libx264 -preset ultrafast -tune zerolatency -g 30 -bf 0 -pix_fmt yuv420p -f flv '<push URL>'`. Needs [idb](https://fbidb.io); no Screen Recording permission. The Simulator need not be on screen. idb's own `--format h264` works with `-c copy`, but arrives about 100 ms later and with a keyframe only every few seconds. |
| Test pattern | `ffmpeg -re -f lavfi -i testsrc2=size=1280x720:rate=30 -c:v libx264 -preset ultrafast -tune zerolatency -g 30 -bf 0 -pix_fmt yuv420p -f flv '<push URL>'` |
| A file or a URL | `ffmpeg -re -i <input> -an -c:v libx264 -preset ultrafast -tune zerolatency -g 30 -bf 0 -pix_fmt yuv420p -f flv '<push URL>'` |
| The screen | A recorder that publishes RTMP, such as OBS (Settings → Stream → Custom: the server `rtmp://127.0.0.1:1935/live` and the part after `live/` as the key) or rec-rs. The recorder asks macOS for Screen Recording itself. |

- Video is H.264, or HEVC over Enhanced RTMP. Audio is ignored.
- For low delay, send a keyframe every second or two and no B-frames. With ffmpeg, encode with x264 and `-tune zerolatency`: its VideoToolbox encoders hold back 5 to 12 frames (about 170 to 400 ms) even with `-realtime 1`, where x264 takes about 5 ms.
- One program publishes to a stream at a time. A push with a key that names no stream is refused.

## Watch

- `oppi://stream/sim` opens the stream: full screen on iPhone, in a pane on iPad. Pinch to zoom, and double-tap for 2×. The picture keeps the stream's own shape.
- In a reply or a Markdown note, `![Simulator](stream:sim)` or `![[stream:sim]]` shows a small live view in place. `[Simulator](stream:sim)` and `[[stream:sim]]` link to the stream. In an Org note, `[[stream:sim]]` shows it in place. Tap a live view to open the stream.
- `![Simulator|300x600](stream:sim)` sets the size, as it does for an image. Without one, the view takes the stream's shape, at most 1¼ times as tall as it is wide.
- The stream is the one on the server the reply or note came from.

| It says | Meaning |
|---|---|
| **Live** | Pictures are arriving |
| **Connecting…**, **Starting…** | The stream is opening, or waiting for its first picture |
| **Reconnecting…** | The connection dropped, or a picture did not decode; Oppi tries again after a pause |
| **Not live** | Nothing is publishing to the stream right now |
| **Can't play this stream** | The device failed to decode the stream three times in a row, as with 10-bit or 4:4:4 HEVC. **Retry** tries again. |
| **Stream removed**, **No stream named …**, **Live Streams is off** | Nothing to show. **Retry** tries again. |

A live view connects only while it is on screen. Scrolled away, in the background, or behind App Lock, it disconnects and shows nothing. An image or PDF export of a reply or note shows a card with the stream's name instead.

## Privacy and security

- Only programs on the server's Mac can publish, and only with the stream's key. The key is a publishing name, not a password to Oppi: it opens nothing else and never reaches a device. Programs on the Mac can read it in the server's data directory (`live-streams.json`).
- A producer that takes the push URL on its command line, as ffmpeg does, shows the key in the process list while it runs: any user or program on the Mac can read it with `ps`.
- Only paired devices can watch, over the server's connection. The server's owner token cannot, so agents on the Mac cannot watch through Oppi. Revoking a device disconnects its streams.
- Nothing is recorded or kept.
