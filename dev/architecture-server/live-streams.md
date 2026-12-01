# Live streams

Part of [Oppi server architecture](../architecture-server.md). Programs on the server's Mac publish RTMP to a loopback ingest; paired devices watch over `WS /media/v1/streams/{name}`. Feature switch `liveStreams`, off by default. Wire: `protocol/live-streams.json`; user docs: `docs/live-streams.md`.

## Owners

| Fact | Owner |
| --- | --- |
| Stream names, publish keys, paused flags (`<dataDir>/live-streams.json`, 0600) | `server/src/live-streams/store.ts` |
| Plugin streams (in memory only, gone 10 min after last live or watched) | `LiveStreams.publish`, `sweepPluginStreams` |
| Listener lifecycle, lists, add, remove, pause, `live_streams_changed` | `live-streams/live-streams.ts` (`LiveStreams`, composed in `server.ts`) |
| Handshake, chunk stream, AMF0 commands, publish key check, refusal log | `live-streams/rtmp-ingest.ts`, `amf0.ts` |
| FLV video tags: legacy AVC and HEVC (id 12), Enhanced RTMP `avc1`/`hvc1` | `live-streams/flv-video.ts` |
| FLV audio tags (AAC) | `live-streams/flv-audio.ts` |
| A plugin's FLV publish (`oppiHost().liveStreams(env)`, `sessionLiveStreams(api)`) | `LiveStreams.publish`, `live-streams/flv-stream.ts` |
| A stream on a running call's row (`showOnRunningCall`, `oppi stream show`/`hide`) | `showStreamOnRow` (`durable-conversation-stream.ts`), `DurableClassicEvents.showLiveStream` |
| Decoder configuration, keyframe group cache, per-viewer and per-reader drops, per-viewer tracks (`subscribe`), control frames | `live-streams/relay.ts` |
| A local read as FLV (`GET /media/v1/streams/{name}/flv`, `oppi stream read`) | `live-streams/flv-writer.ts`, `LiveStreamRelay.read`, `routes/live-streams.ts` |
| The 24-byte media header | `live-streams/media-frame.ts`; Apple `LiveStreamFrameHeader` |
| `GET`/`POST /media/v1/streams`, `DELETE /media/v1/streams/{name}`, `POST …/{name}/pause|resume` | `routes/live-streams.ts` |
| Who started a stream (`origin`) and its publish (`publisher`); the Live Stream Started push | `LiveStreams` (`claim`, `notePublishes`); `SessionPushNotifier.liveStreamStarted` |
| A Session's streams, kept a minute past a publish's end (`oppiHost().sessionStreams()`); the Live chat view | `live-streams/session-streams.ts`; `server/plugins/live-streams` |
| `oppi stream add|list|read|pause|resume|remove` | `cli/commands/stream.ts`; `localApiStream` in `cli/local-api-client.ts` |
| Stream pins (`PinRoute` `stream`) | `storage/pins-store.ts`, `routes/pins.ts` |

## Invariants

- The ingest binds 127.0.0.1 only, and only while the switch is on and a stream exists. It drops a non-loopback peer. A key that names no stream gets `NetStream.Publish.BadName`; the connection half-closes and lingers (`closeAfterWrite`).
- Before a publish starts, a connection holds at most 64 KiB of unfinished messages, none longer; after, 16 MiB. Message buffers grow as chunks arrive. From accept: the handshake within 2 s, `connect` 3 s, the publish 10 s.
- A publish key is a local publishing name: never logged, never sent to a device (the device list has no `url`), and it opens nothing else. The relay compares SHA-256 digests in constant time, against every stream. A plugin never gets a key.
- The lane admits device `at_` principals only. The owner token gets the same 404 as an unknown stream or the switch off, before the upgrade (`server.ts`). Revocation, owner rotation and token expiry close it with the device's other sockets; it takes `auth_renew` as `media`.
- Media frames go out with `compress: false`, one buffer per frame shared by every viewer.
- A viewer gets video and no audio until it sends `subscribe`, so a pre-audio app never sees codec 3. Refused audio drops, not the publish.
- A viewer's `bufferedAmount` never passes its cap plus one frame. The cap is about a second of the stream (512 KiB to 4 MiB), or a joiner's cached group until its backlog first drains; a viewer with an empty backlog takes any frame. After a drop, the next frame a viewer gets is a keyframe. The group cache, keyframe included, stops at 8 MiB; past it, joiners wait for the next keyframe.
- `ended` (stream removed, switch off) is final; any other close is transient and the app reconnects. One publisher per stream: a second is refused while the first is connected.
- Paused outlasts a restart. A paused stream keeps its viewers (`hello` and `state` carry `paused`); its key gets `NetStream.Publish.Denied`. Refusals log at most once a minute per stream and reason (`RefusalLog`).
- Devices may pause and resume, never add, remove, or read a key: owner routes only.
- Origins are attribution: the CLI sends `OPPI_CALLER_SESSION_ID` as `callerSessionId`. A sandbox VM reaches neither ingest nor API (`sandbox-live-streams.test.ts`).
- A read is served on the owner's local socket only (`isLocalRequest`), never over TCP. Readers are not `viewers`. A read ends at its publish's end, a new configuration, pause, removal, switch-off, or server stop (`X-Oppi-Read-End` trailer); `stop()` ends reads first.

## Apple client

- `LiveStreamClient` (`Core/Networking`): one socket per viewer with its own pinned, routed `URLSession`, `maximumMessageSize` 16 MiB (the default 1 MiB ends the socket at a large keyframe), the connection's `StreamAuthRenewer`, and a ping keepalive. A 404 upgrade is `closed(refused:)`.
- The viewer's … menu: Pin Stream, Stop Stream (`LiveStreamControls`); Stopped follows the socket. `LiveStreamDirectory` (per `ServerConnection`) reads the device list for pinned rows and the server switcher's live indicator (`LiveStreamIndicator`, `SessionListServerSwitcher`), again on `live_streams_changed`.
- `LiveStreamPlayer` (`Features/LiveStreams`): one per viewer. It streams only between `setActive(true)` and `setActive(false)`: on screen, scene active, App Lock open; or while `setPictureInPicture(true)` holds it; or, sound on, in the background (audio only). A decode failure reconnects after the backoff, because a new socket starts at the cached keyframe; the third with no playback between is final (`undecodable`). Only playback, a second of frames with no decode failure, resets the backoff.
- `LiveStreamPictureInPicture` (`Features/LiveStreams`): the one Picture in Picture; it owns its source's player and picture until the window closes, drawing worded states as a card (`LiveStreamPictureView.showCard`). The `audio` background mode covers it.
- `LiveStreamPlayout`: picture and AAC on one `AVSampleBufferRenderSynchronizer`; playing sound holds `AudioPlayerService`'s slot (`ExternalPlaybackOwner`).
- `LiveStreamDecoder`: the format comes from the record's parameter sets, replaced by a keyframe's in-band sets when they differ. Samples hold only picture NAL units with 4-byte lengths, and a P-frame carries `DependsOnOthers` and `NotSync`, or the decoder takes it for a sync sample and fails it.
- `PaneRoute.stream` is `oppi://stream/<name>` (`protocol/links.json`, decoded by both sides); `LiveStreamScreens` builds its screen as a pane root or a pushed page.
- Markdown: `MarkdownWikiLinkRewriter` turns a `stream:<name>` bang embed into `MarkdownInline.streamEmbed`, then `FlatSegment.liveStream` and `NativeMarkdownLiveStreamView`, which gets its player from `AppRootEnvironment.liveStreamPlayer`: the timeline layer never holds a connection. An `.export` render never asks for a player.
- `ServerFeature.isOnByDefault` is false for `liveStreams`, so a server that does not list the switch offers none.
- A tool result's `details.liveStream`: `ToolLiveStream` (OppiCore), placed by `TimelineLiveStreamTail`, drawn by `LiveStreamTimelineRowContent`.

## Tests

Server: `live-stream-origins.test.ts`, `sandbox-live-streams.test.ts`, `live-stream-relay.test.ts`, `live-stream-flv-writer.test.ts`, `live-stream-flv-audio.test.ts`, `live-stream-ingest.test.ts` (replays real ffmpeg 9 publishes from `server/tests/fixtures/live-streams/`), `live-streams-lane.integration.test.ts`, `live-streams-fixtures.test.ts`, `live-stream-extension-publish.test.ts`, `durable-live-streams.test.ts`. Apple: `LiveStreamProtocolTests` (decodes the fixture media with VideoToolbox and the AAC decoder), `LiveStreamIndicatorTests`, `LiveStreamPlayerTests`, `LiveStreamPlayoutClockTests`, `LiveStreamViewerTests`, `MarkdownLiveStreamEmbedTests`, `PinnedScreenTests`, `PaneLinkCodecTests`, `TimelineLiveStreamTailTests`. `pi-extensions/live-browser`: `npm test` there (a throwaway Chromium and real ffmpeg; no gate lane).
