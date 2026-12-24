# Oppi server architecture: State storage

Direction: this page belongs to the Oppi server alone, except the shared device records (`server/src/shared/storage/device-auth.ts`). In Pi Roam, Roam stores sessions and projects; a plugin stores only what its own job needs, as `oppi-roam` does paired phones and alerts.

Part of [Oppi server architecture](../architecture-server.md).

## What the data directory holds

Must survive means: chats, plugin state, pins and schedules come back after the disk is replaced. "Store" is where the state lives when `OPPI_STATE_STORE_URL` names a state store.

| Path (under `$OPPI_DATA_DIR`) | Owner | Format, writes | Size | Must survive | Store |
|---|---|---|---|---|---|
| `durable/sessions/<id>/session.sqlite` | `SessionHost` (`durable-harness.ts`), pi-durable `SqliteStorage` | SQLite WAL, group commits through a turn | KB to 100s of MB a chat | yes: transcripts, tasks, per-chat plugin docs | database `durable/<id>`, never local |
| `durable/sessions/<id>/meta.json` | `durable-store.ts` | JSON, once per store | < 1 KB | yes: `openHost` needs its `cwd` | mirrored |
| `durable/sessions/<id>/.lock`, `.clean-close` | `SessionHost` | lock dir refreshed each second; marker | 0 | no: a missing marker reads as a crash | local |
| `session-state.db` | `SessionSqliteStore`, `AgentDefinitionStore`, `AgentScheduleStore`, `local-sessions.ts` | SQLite WAL, a write per session change | MB to 50 MB | yes: Session rows (the chat list), saved Agents, schedules and runs, held inputs, restart resume, migration ledger | mirrored |
| `config.json`, `identity_ed25519*` | `ConfigStore`, `security.ts` | JSON rewritten on change (devices, tokens, push registrations); keys once | KB | yes: settings, pairing, devices, push | mirrored |
| `settings/` (`pins.json`, dictation dictionary) | `PinsStore`, `DictationDictionaryStore` | JSON, atomic | KB | yes | mirrored |
| `workspaces/*.json` | `WorkspaceStore` | JSON per workspace | KB | yes | mirrored |
| `plugins/<plugin>/<kind>.json` | `plugin-server-docs.ts` (`defineServerDoc`) | JSON, atomic per change | ≤ 1 MiB each | yes: plugin state | mirrored |
| `icon-assets/` | `IconAssetStore` | content-addressed blobs and metadata | MB | yes: workspace, Agent and plugin icons | mirrored |
| `session-attachments/` | `session-attachments.ts` | immutable media and a manifest per session | up to GB | yes: chat media | mirrored; media restored on first read |
| `live-streams.json`, `live-activity-state.json` | `live-streams/store.ts`, `live-activity-state-store.ts` | JSON | < 1 KB | streams yes; cards keep updating | mirrored |
| `session-search.db` | `SearchIndex` | SQLite FTS5 | 10s to 100s of MB | rebuilt on a new disk: catch-up reads every store once | local |
| `mcp-tool-cache.json` | `mcp-tool-cache.ts` | JSON | MB | rebuilt | local |
| `uploads/` | `local-upload-store.ts` | pending upload blobs, 24 h TTL | up to GB | no: copied into the workspace on send | local |
| `voice-calls.json` | `voice-call-store.ts` | JSON | small | no: a restart fences active calls | local |
| `tls/`, `run/`, logs, `diagnostics/`, `backups/`, `resource-catalog-cwd/`, `mcp-cwd/`, `state-mirror.json` (this disk's id) | TLS, local socket, logging, telemetry, migrations, catalog, mirror | runtime files | MB | no, or regenerated | local |
| `worktrees/`, workspace folders | `worktrees.ts`, the user | git checkouts | GB | the user's files, not server state | not covered |

Outside the data directory: Pi's agent directory (`auth.json`, `models.json`, settings, user plugins, classic Pi session JSONL) belongs to Pi and the deploy, and Gondolin VM images are rebuilt. Neither is covered by the store.

## State store seam

- `OPPI_STATE_STORE_URL` (environment, read at startup; bearer token `OPPI_STATE_STORE_TOKEN`) selects one HTTP protocol for everything. Not in `config.json`: that file is mirrored state. `state-store/remote-sqlite.ts` documents the protocol and `RemoteSqliteDatabase` is pi-durable's `SqliteDatabase` over it; `state-store/reference-server.ts` serves it from SQLite files (`npm run state-store:reference`, token required, loopback by default). Tests run pi-durable's storage conformance suite against the pair. The URL must be https, or http to loopback; `OPPI_STATE_STORE_ALLOW_HTTP=1` admits any http host, for a hop inside the provider (a Cloudflare container's Worker on `http://state.oppi.internal`).
- One writer per database: every request carries the process's random `owner`; a claim takes the lease; anyone else's statements answer `409 lease_lost` before they run. Fencing epochs: claiming `state` (once per start) raises the store's epoch; every other claim and drop carries it, and a database refuses one lower than it recorded. Claimed and lost sets are per process (`remote-sqlite.ts`), so a runtime rebuilt by a fallback restart never takes back a store the process lost.
- `DurableHarness.openStoreStorage` is the only place a store's storage opens: `SqliteStorage` on database `durable/<storeId>` with a store, `session.sqlite` without. A store with a local `session.sqlite` refuses to open under a state store rather than starting empty; stores are never copied. `lease_lost` seals the host like a lost lock (`runtime.loseLock`), never reopening; any other storage failure reopens through `recover`. `deleteStore` drops the database before the directory.
- `StateMirror` (`state-store/state-mirror.ts`) owns `MIRRORED_PATHS` and the `state` database: `cli.ts` restores before `Storage` opens anything (a failed restore stops the start), syncs every 2 s, and syncs last after `Server.stop`. A new must-survive file joins `MIRRORED_PATHS`; a cache never does. Syncs stream files in 256 KiB chunks, upload at most 4 MiB a request, then commit the file list; every commit is idempotent, so after a failure the mirror reloads the store's list and retries. `lease_lost` stops it for good.
- Restore rule: the store records the id of the disk that last restored or created it, and `state-mirror.json` holds this disk's id. The same id means no other disk wrote since, so the disk is as new or newer (a crash, or a lost answer to its last commit) and stays; any other id restores. Lazy paths (attachment media, named by content) stay in the store until `getSessionAttachment` reads one; a sync keeps them while their folder exists.
- A hard kill loses at most the last mirror interval of the mirrored files; durable commits are already in the store. A chat created in that window keeps its store but has no Session row.
- Search: `durable-search-source.ts` reads a store's revision (a probe) instead of file mtimes, so a restart skips unchanged stores. The revision moves only for a commit that wrote a row or changed the schema, since opening a store commits pi-durable's migration check. `session-search.db` is a cache and is not mirrored: a new disk rebuilds it, reading every store once.
- Phase 2 (a Durable Object per database) implements the same protocol: the `state` object holds the epoch; each object records its owner and highest epoch, and moves its revision only when a commit's `rowsWritten` is above zero. Cloudflare caps a SQLite-backed Durable Object at 10 GB of storage, 100 bound parameters a query, 100 KB a statement, and 8 MB a row or blob ([Durable Objects limits](https://developers.cloudflare.com/durable-objects/platform/limits/)). The `state` database holds every mirrored file, attachments included, so its 10 GB is the server's limit for them; the mirror's queries bind at most 16 parameters and its chunks are 256 KiB.
