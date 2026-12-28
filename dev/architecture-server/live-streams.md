# Live streams

Direction: the app's viewer stays, shown where a server offers `liveStreams`. The ingest, relay, and stream records belong to the Oppi server alone.

Part of [Oppi server architecture](../architecture-server.md). Local programs publish RTMP to loopback; paired devices watch over `WS /media/v1/streams/{name}`. Feature switch `liveStreams` (off by default). Wire: `protocol/live-streams.json`; user docs: linked from `docs/oppi-server.md`.

## Owners

| Fact | Owner |
| --- | --- |
| Stream records, keys, paused flags (`<dataDir>/live-streams.json`, 0600) | `server/src/live-streams/store.ts` |
| Plugin ephemeral streams (10 min idle TTL) & FLV publish | `LiveStreams.publish`, `sweepPluginStreams`, `live-streams/flv-stream.ts` |
| Listener lifecycle, pause/resume, origins, `live_streams_changed` | `live-streams/live-streams.ts` (`LiveStreams`), `SessionPushNotifier.liveStreamStarted` |
| RTMP handshake, AMF0, key check, refusal log | `live-streams/rtmp-ingest.ts`, `amf0.ts` |
| FLV video (AVC/HEVC, Enhanced RTMP) & AAC audio tags | `live-streams/flv-video.ts`, `live-streams/flv-audio.ts` |
| Tool-row attachment (`showOnRunningCall`, `oppi stream show/hide`) | `showStreamOnRow` (`durable-conversation-stream.ts`), `DurableClassicEvents.showLiveStream` |
| Keyframe group cache, backpressure drops, `subscribe` tracks, local FLV read | `live-streams/relay.ts`, `live-streams/flv-writer.ts` |
| Watcher count signal (`onWatchers`, `GET …/watchers`, `oppi stream watch`) | `LiveStreams.onWatchers` over the relay's `audience` callback; `routes/live-streams.ts` |
| 24-byte media header | `live-streams/media-frame.ts`; Apple `LiveStreamFrameHeader` |
| HTTP/CLI/pins & Live chat view | `routes/live-streams.ts`, `cli/commands/stream.ts`, `storage/pins-store.ts`, `live-streams/session-streams.ts`, `server/plugins/live-streams` |

## Invariants

- **Loopback & bounds:** Ingest binds `127.0.0.1` only while enabled with ≥1 stream, drops non-loopback peers, and bounds pre-publish message sizes/timeouts (`rtmp-ingest.ts`). One publisher per stream.
- **Keys:** Compared via constant-time SHA-256 digests; never logged, never sent to devices, and never exposed to plugins.
- **Auth:** `WS /media/v1/streams/{name}` admits device `at_` principals only (owner tokens get 404 before upgrade, matching unknown/off). Revocation/rotation closes it; supports `auth_renew`. Devices can pause/resume, never add/remove/read keys.
- **Frames & tracks:** Sent uncompressed (`compress: false`), shared buffer per frame. Viewers receive video only until `subscribe` opts into audio (keeps pre-audio clients safe); unsupported audio drops without killing video. Backpressure drops skip to the next keyframe (`relay.ts` holds limits).
- **Lifecycle:** `ended` (removed/switch off) is final; other closes reconnect. Paused state persists across restarts, keeps viewers connected, denies keys (`NetStream.Publish.Denied`), and rate-limits refusal logs (`RefusalLog`).
- **Watchers:** devices plus local readers. Listeners follow the stream name, so they survive reconnects, pauses and removal.
- **Attribution & local reads:** CLI origins pass `OPPI_CALLER_SESSION_ID` (informational only); sandbox VMs reach neither ingest nor API. `GET …/flv` (`oppi stream read`) is Unix-socket only (`isLocalRequest`), excluded from `viewers`, and ends cleanly on publish end/config change/pause/stop (`X-Oppi-Read-End`).

## Apple client

- `LiveStreamClient` (`Core/Networking`): dedicated pinned `URLSession`, `maximumMessageSize` 16 MiB (default 1 MiB breaks large keyframes), `StreamAuthRenewer`, ping keepalive; 404 upgrade maps to `closed(refused:)`.
- `LiveStreamDirectory` refreshes device lists on `live_streams_changed` for `Pinned` rows and `LiveStreamIndicator`. `LiveStreamControls` owns viewer actions.
- `LiveStreamPlayer` / `LiveStreamPictureInPicture` (`Features/LiveStreams`): connects only while active (on-screen in its own window's active scene + unlocked, PiP, or background with sound; PiP while the device is locked keeps only the sound, via the protected-data notifications, which need a passcode); 3 consecutive decode failures without 1 s playback become final `undecodable`. PiP activates the `.playback` audio session before it starts (`preparePictureInPicture`), sound or not: without it AVKit never makes PiP possible and fails silently. Its steps log under client-log category `LiveStreams`.
- `LiveStreamPlayout`: syncs video + AAC on `AVSampleBufferRenderSynchronizer` and acquires `AudioPlayerService`'s `ExternalPlaybackOwner` slot when unmuted.
- `LiveStreamDecoder`: parameter sets come from the config record (updated on in-band keyframe change); samples hold 4-byte-length picture NALs only; P-frames must carry `DependsOnOthers` + `NotSync` or VideoToolbox fails them.
- Routes & embeds: `PaneRoute.stream` (`oppi://stream/<name>`, `LiveStreamScreens`); Markdown `stream:<name>` embeds (`NativeMarkdownLiveStreamView`) pull players from `AppRootEnvironment.liveStreamPlayer` (timeline holds no connections; exports never connect); tool-row embeds use `ToolLiveStream` / `TimelineLiveStreamTail`. `ServerFeature.isOnByDefault` is `false` for `liveStreams`.

## Tests

Server: `live-stream*.test.ts`, `sandbox-live-streams.test.ts`, `durable-live-streams.test.ts` (replays real ffmpeg fixtures in `server/tests/fixtures/live-streams/`). Apple: `LiveStream*Tests`, `MarkdownLiveStreamEmbedTests`, `TimelineLiveStreamTailTests`, `PinnedScreenTests`, `PaneLinkCodecTests`. Plugins: `npm test` in `pi-extensions/live-browser` and `live-blender`.
