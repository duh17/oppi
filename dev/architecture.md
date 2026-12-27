# Oppi architecture

The Oppi app views, prompts, and steers Pi sessions on a person's own computer. There it is served by Oppi's plugins in Pi Roam, or by the Oppi server. Details: [Server architecture](architecture-server.md), [Client architecture](architecture-client.md), [Networking](networking.md).

## Where this is going

On the computer, Pi Roam is the server Oppi builds for.

```mermaid
flowchart LR
  App["Oppi app"]
  subgraph Roam["Pi Roam"]
    Phone["oppi-roam"]
    Schedule["oppi-schedule"]
    Agents["oppi-agents"]
    Chats["oppi-chats"]
    Canvas["oppi-canvas"]
  end
  Server["Oppi server"]
  Shared["Shared code (oppi-shared)"]
  Relay["Push relay"]
  App --> Roam
  App --> Server
  Shared --> Phone
  Shared --> Server
  Phone --> Relay
  Server --> Relay
  Relay --> App
```

- **Pi Roam** has the sessions, projects, things and documents, roles, models and sign-ins, search, subagents, files, Git, and terminals. Schedules come through a plugin.
- **Oppi's plugins** run inside it, as `oppi-mirror` runs inside Pi's terminal app. `oppi-roam` has the phone gate, pairing, push, the page stream, the app's chat frames, and what Roam lacks for a phone. `oppi-schedule` has schedules, `oppi-agents` saved agents, `oppi-chats` lets agents read other chats, and `oppi-canvas` puts a board behind a chat's **+**. Each does one job; the last two need `oppi-roam`.
- **The app** is the native client of that. Dictation, the terminal, Rex, and the document viewers are on the device alone.
- **Shared code** (`server/src/shared/`, package `oppi-shared`) is what the Oppi server and the plugin both use. The push relay serves both.
- **The Oppi server** serves the app too, for whoever runs it. It is being retired step by step, without a date: 0.61.0 is its last planned version, and its work goes on in the plugins.

Rules for new work:

1. A new feature goes into a Roam plugin, the shared code, or the app, not into the Oppi server.
2. Never build a second way of something Roam has. If Roam lacks a piece, ask upstream or build it as a plugin.
3. App code asks what a connection can do (its capabilities), never which kind of server it is.
4. The Oppi server changes only for faults, security, and what the shared code needs. Nothing its users have goes away as a side effect.

## Runtime topology

With either server the app is a remote control and renderer. In Pi Roam, Roam is the authority, and `oppi-roam` gives the app Roam's state in Oppi's own client protocol. The rest of this page describes that protocol and the Oppi server, which is the authority for its own sessions, workspace access, runtime configuration, saved Agents and schedules, and their projection for the app. Execution there belongs to its Pi SDK runtime or to a terminal Pi TUI connected through the mirror bridge (the Oppi Mirror extension).

```mermaid
graph TD
  App[iOS app] --> HTTP[Network REST API]
  App --> Streams[Focused session, app event, audio streams]
  CLI[Local oppi CLI] --> LocalHTTP[HTTP over owner Unix socket]
  LocalHTTP --> Router[SessionRuntimes]
  HTTP --> Router
  Streams --> Router
  Router --> Managed[SessionManager + Pi SDK]
  Router --> Mirror[Pi TUI mirror runtime]
  Bridge[Mirror bridge WebSocket] --> Mirror
  Automations[Saved Agents and schedule runner] --> Managed
  Managed --> Projection[Shared Pi session projection]
  Mirror --> Projection
  Projection --> Storage[SQLite session store]
```

## Runtime ownership and projection

Managed SDK sessions, mirrored terminal sessions, and local JSONL imports are adapters into one Pi-backed session model. Adapters differ only where ownership differs (start, stop, abort, commands, queue control, extension UI responses); shared projection owns event translation, session mutation, media, titles, summaries, and the SQLite read model. Live mirror and JSONL import coalesce by `Session.id` and canonical `piSessionFile`, so one terminal session is one row. `Session.runtime` is `"oppi"` (server-owned) or `"pi-tui"` (terminal-owned); `SessionRuntimes` dispatches on it.

## Transport map

| Lane | Transport | Carries |
| --- | --- | --- |
| Local CLI | HTTP over Unix socket | CLI routes, no host, port, TLS, DNS, or Tailscale |
| Sessions inbox, workspace catalog, workspace recent list, archive buckets | HTTP | summaries, counts, attention, compact Git summary, importable local rows |
| Files and media, host files | HTTP GET/HEAD | listings, bytes, uploads, attachments, byte ranges |
| Quick actions, review comments, Agents, schedules | HTTP | definitions, launches, runs |
| App event stream | server → client WebSocket | row updates, extension attention, workspace invalidation |
| Focused session stream | bidirectional WebSocket | timeline events, prompts, commands, queue sync |
| Focused session catch-up | HTTP GET | missed durable events after reconnect |
| Mirror bridge | bidirectional WebSocket | terminal session registration, takeover, commands, extension UI proxying |
| Dictation stream | JSON + binary WebSocket | control frames, PCM, transcripts |

Prompt to pixel: `ClientMessage` → `ws-message-handler.ts` → `SessionRuntimes` → SDK or mirror → shared projection → `session-broadcast.ts` (durable sequence) → focused stream → `ServerConnection.routeStreamMessage` → `ChatSessionManager` → `DeltaCoalescer` → `TimelineReducer` → timeline. Durable events carry per-session sequence numbers for catch-up; high-frequency deltas are hot traffic repaired from paged trace history, never a full trace load.

## Cross-system invariants

- The local CLI uses bearer-authenticated HTTP over the owner Unix socket and never discovers or falls back to a network listener.
- The socket also takes live WebSocket upgrades for a same-machine client, which never sends `sk_` over HTTPS/WSS. No route enrolls a device over the socket; a device an earlier server enrolled there (`pairing.method` `local`) is refused on every network listener. Unauthenticated `GET /health` may use localhost HTTPS.
- Remote access is HTTPS/WSS, independent of the CLI socket; remote failures fail closed without disabling local routes. Device credentials bind a per-device P-256 key and a short-lived token; `/pair*` stays network-only.
- Workspace navigation is HTTP-first. The app-event stream is store-level only: never timeline deltas, full state, queue state, command results, audio, or raw `GitStatus`; compact Git state comes from the catalog snapshot. An app-event reconnect replays the events it missed when the server still holds them all (same boot, within the replay ring) and otherwise repairs from HTTP snapshots. Replay never stands in for state no event announces: pins, live-stream viewers, Git status of tracked checkouts, and the catalog's freshness window are still read over HTTP after every handshake.
- The Workspaces root is a server-scoped active-session inbox. The hot recent list is time-bounded; older history is in archive buckets. Session-list endpoints return summaries, not full `Session` payloads.
- Hot workspace endpoints never reread `~/.pi/agent/sessions/*.jsonl`; importable TUI metadata comes from the cached local-session catalog and SQLite read models. Imported sessions stay resumable without mutating their JSONL.
- Mirror sessions are terminal-owned: the server never auto-starts an SDK runtime for a `runtime == "pi-tui"` session.
- Hot timeline traffic stays separate from cold projections: everything the transport map puts on HTTP stays there, and only the created or focused session uses the session stream.
- Scheduled runs use the managed-session launch path, not a separate adapter.
- The client applies shared store updates exactly once per inbound live event, and never derives lifecycle status from events: `state`, `session_summary`, `session_ended`, and `session_deleted` are the only status writers. A still-stopped session stays history-only: opening its focused stream can resume server-owned execution.
- Server protocol types (`server/src/shared/types/protocol.ts`) and their Apple mirrors (`OppiCore/Models/`) change together with their tests: a mismatched pair fails at the transport boundary ([checklist](architecture-server.md#protocol-boundary)).
