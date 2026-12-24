# Oppi server architecture: Server blocks and HTTP/WebSocket boundaries

Direction: the client protocol stays, as do the pairing and push blocks in shared code. In Pi Roam, `oppi-roam` has a gate and routes of its own, and `oppi-schedule` has schedules. Every other block, listener, and route here belongs to the Oppi server alone.

Part of [Oppi server architecture](../architecture-server.md).

## Main server blocks

| Block | Owns | Does not own |
| --- | --- | --- |
| `server.ts`, `http-request-gate.ts`, `ws-connection-registry.ts` | startup, wiring, HTTPS, WebSocket, auth, lifecycle | session semantics |
| `routes/*` | HTTP parsing, auth-checked boundaries, response shapes, app-event emission | lifecycle, list, trace, runtime policy |
| `session-lifecycle-service.ts` | create/import, resume, stop, fork, delete, mirror promotion | HTTP mapping |
| `session-list-service.ts` | recent/workspace/archive rows, runtime overlays, catalog joins | query parsing |
| `session-trace-service.ts` | trace precedence, tool output lookup, diffs, changed files | streaming bytes |
| `current-file.ts` | origin resolution, sandbox realpath confinement, servable limits, ranges, sidecars | HTTP status mapping |
| `git-safe.ts` | the only place the host runs git: mount confinement, read-only shadow git dir, no sandbox worktrees | status/diff parsing |
| `token-usage.ts` | static built-in pricing | lifecycle |
| `sources.ts` + `source-reads.ts` | plugin `DataSources` (`GET /data-sources`), validation, caps, ETag cache, `ServedTrack` audio via `sendFileBytes` (requires a plugin extension) | `timeWindow`, documents |
| `agent-launch-service.ts` | idempotent saved-Agent and schedule launches | HTTP mapping |
| `agent-schedules.ts` + `agent-schedule-runner.ts` | schedule definitions, due runs, leases, run history | Apple UI |
| `app-event-stream.ts` | app-event WebSocket and its allowlist | focused replay, commands |
| `render-preview.ts` | render providers, device choice, request clocks, pages; `render_*` events to one socket | drawing, consent |
| `stream.ts` + `ws-message-handler.ts` | focused session and audio framing, fan-out, client-message routing | workspace lists |
| `runtime-router.ts` | ownership dispatch (`SessionRuntimes`) | projection semantics |
| `sessions.ts` + `session-*` | managed lifecycle, queue, stop, event translation | HTTP shaping |
| `durable-session-access.ts` | durable trace, stream, fork | live state |
| `pi-tui-mirror-runtime.ts` | bridge registration, takeover, queue, command proxying | Apple transport |
| `session-sqlite-store.ts` + `local-sessions.ts` | read models, local JSONL catalog | command delivery |

## Listeners

- The local listener is mandatory: HTTP over an owner-only Unix socket at `$OPPI_DATA_DIR/run/oppi.sock` (deep data paths use a deterministic socket in the user's temp runtime dir). Directory `0700`, socket and startup lock `0600`, stale paths ownership-checked, concurrent owners refused.
- The network listener serves HTTPS and scoped WebSockets; TLS preparation runs off the main thread after the local socket listens. An expected Tailscale availability failure disables the remote listener; unexpected errors are fatal; TLS failure never falls back to plaintext.
- The mirror bridge (`/mirror/v1/bridge`) is bearer-free and lives only on the Unix socket, whose ownership is the trust boundary; the network listener answers 404 for it and rejects owner `sk_` tokens.

## Routes

`RouteHandler` dispatches to `server/src/routes/`; `sessions.ts` delegates workspace session policy to session services. Every route needs a [registry row](../architecture-server.md#route-registry).

**Current files** (`host-files.ts`, writes in `workspace-file-edit.ts`, owners in `file-edit-owner.ts`):

- `resolveFileEditOwner` alone decides the edit origin (Pi, Skill, deepest checkout, then home outside `isProtectedHostPath`); sandbox reads/links stay confined to that workspace. Never decide editability from the request origin.
- Every `GET`/`HEAD` file, attachment, and `/paths` route returns a strong `ETag` and honours `If-None-Match` / `If-Modified-Since` with `304` (`http-conditional.ts`); client caches key on it.
- `X-Oppi-Edit-Resolve: 1` returns `X-Oppi-Edit-Origin` + content-hash `ETag`, or `X-Oppi-Edit-Refusal` (a refused read's `ETag` is version-only, never an edit tag).
- `PUT ?origin=host` requires owner or `at_` device (403 refused, 409 narrower owner). `origin=skill` resolves through `ServerResourceService.skillEditRoot`; `origin=pi` and `origin=oppi` allowlist through `pi-agent-files.ts` and `oppi-prompt-texts.ts` on canonical paths.
- Reads never filter by credential name; only exports (`X-Oppi-Exclude-Credentials: 1`, `FileShareService.exportReads`) return 403 `credential_file` on `isCredentialPath`.
- Missing allowlisted Pi files (`X-Oppi-Creatable: 1`) create via `PUT` with `If-None-Match: *` and fsynced temp `link` (412 if raced). Writes serialize in-process per canonical file and verify tag/inode before rename; same-host external writers remain an accepted race.

## WebSocket upgrades

| Path | Owner | Purpose |
| --- | --- | --- |
| `/workspaces/:workspaceId/sessions/:sessionId/stream` | `BoundSessionStreamMux` | focused timeline, commands, queue, state |
| `/app/events/stream` | `AppEventStreamMux` | session rows, extension attention |
| `/dictation/stream` | `DictationStreamMux` | dictation control and audio |
| `/screens/stream` | `ScreensStreamMux` | [plugin screen](plugin-screens.md) pages |
| `/media/v1/streams/:name` | `LiveStreams` | a [live stream](live-streams.md)'s video and audio, paired devices only |
| `/mirror/v1/bridge` (Unix socket only) | `PiTuiMirrorRuntime` | terminal mirror registration and commands |

## Files Pi reads in a folder

Pi reads a folder's Skills, extensions, prompts and settings synchronously by path, so their lists and switches go through `runPiResources` (`pi-resources-process.ts`): a child process with limits on time, bytes and memory, or the server itself for a trusted host folder or one without Pi files. `piResourceFolder` decides by who can write the folder, not whose workspace asks. `mcp.json`: `readPlainFile`.
