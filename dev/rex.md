# Rex client

Direction: Rex stays in the app, on the device alone, and needs neither Pi Roam nor the Oppi server. Only the `rex-panes` plugin belongs to the Oppi server.

The Apple app talks to Rex directly, as any client of Rex's control API does. Nothing about Rex goes through the Oppi server; anything that joins an Oppi feature to Rex is an extension or plugin.

## Boundary

- **Owner:** `clients/apple/Oppi/Features/Rex`. `Client/` holds the wire: `RexControl` (control connection, hello, revision), `RexWebSocket` and `RexTerminalStream` (frames, data handshake), `RexRemote` (`RexMonitor`, `RexMirror`, the reply and event decoders), `RexClient` (`RexSessionConnection`). `UI/` draws Rex's lists and panel.
- **Rule:** method names, JSON keys, event names, close codes, and the API revision appear only under `Features/Rex/Client`. Other features read Rex through value types (`RexSnapshot`, `RexSessionState`, `RexPaneTarget`, `RexServerIdentity`) and open panes through `RexSessionConnection.open` and the transports (`RexHostTransport`, `RexTailnetTransport`). `SSHTerminalConnectSession` still assembles those transports itself; narrow it before adding another caller.
- **Pane harness:** Rex's API reports a pane's processes (`name`, `path`, `invoked_path`, `argv0`, `script`), never an icon, so the client matches them itself: `RexHarness` (`Client/RexHarness.swift`), with the marks and their sources in `Resources/RexHarnessMarks.xcassets` and `RexHarnessMarks-NOTICE.txt`. The `rex-panes` server plugin keeps its own table (`server/plugins/rex-panes/harness.ts`, `marks/`) because the app shares no code with the server; change the two together.
- **Docs to follow:** the server's own `GET /llms.txt` (also printed by its binary) documents the control framing, revisions, events, and the data handshake. Prefer a documented method to decoding a stream: a pane's program reads from `process`/`process_changed`, not from screen text.

## Revisions and failing soft

- `RexControl.apiRevision` is the revision the client is written for, `minimumRevision` the oldest it accepts. Rex translates every message to the negotiated revision, so raising `apiRevision` changes shapes only where a later revision renamed or removed something; read Rex's notes for each revision crossed.
- Revision 17 and later send `client_prompt_requested` to apps: `RexControl` answers every request in `declinedRequests` with `client.reply` `not_supported`, or the asking script waits out its timeout.
- Fail soft: skip unknown event types, block creators, and record states (`ProgramStatusState.unknown`); read an unknown placement as detached and an unknown layer kind as floating; treat `method_not_found` as an older Rex. A method this client added after `minimumRevision` must work, or be skipped, when Rex answers that way (`RexBlockList.detached` returns nil).
- `event_dropped` means re-read: the session it names, else the whole server.
- Error and compatibility copy names the Rex (`RexServerIdentity.label`: version from `server.version`, negotiated revision from the welcome), so a person can tell a Rex that changed from an Oppi that broke. A 1008 "no common API revision" close becomes `RexClientError.incompatible`.

## Upstream watch

Run after any Rex update, from the repo root:

```bash
bun clients/apple/scripts/rex-api-watch.ts           # diff this Mac's Rex against the baseline; exit 1 on a change
bun clients/apple/scripts/rex-api-watch.ts --record  # accept: rewrite clients/apple/scripts/rex-api-baseline.json
```

The script reads `rex version`, `help.all`, and `block_creator.list`, keeps only the methods and terminal events the Swift sources under `Features/Rex` name, and diffs their schemas as `path: type` lines (`*` marks required). For each change, update the decoder that reads it, then re-record `OppiTests/Fixtures/rex-api-24.json` (renamed for the new revision) from a scratch session's real replies and events, sanitized, and rerun `RexAPIRevisionTests`, `RexClientTests`, and the Rex tests in `SSHTerminalTests`. Rex's per-revision notes ship only inside its binary (`strings` on `rex`); `help.all` is the same at every revision.
