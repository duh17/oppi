# PiDeviceKit

Standalone Swift package for Stage 1 of on-device Pi: runs `@earendil-works/pi-durable`, `@earendil-works/pi-ai`, and `@earendil-works/pi-schema` (pinned to `server/package-lock.json` at `1.10.0`) inside JavaScriptCore on one serial queue, with no Node and no WebView.

## Layout

- `Sources/PiDeviceKit/PiRuntime.swift` — `JSContext` host bridge (`fetch` over `URLSession`, timers, `crypto.getRandomValues` and SHA-256, credentials, loopback HTTP listener, SQLite, confined filesystem)
- `Sources/PiDeviceKit/PiCredentialStore.swift` — the credentials every runtime shares: the host's backing (the app's Keychain) behind one write lock per provider, so pi-ai's OAuth refresh runs once per provider across sessions
- `Sources/PiDeviceKit/PiLoopbackHTTPServer.swift` — `NWListener` on a loopback address for OAuth sign-in callbacks (`node:http` in the bundle)
- `Sources/PiDeviceKit/NativeSQLite.swift` — system `libsqlite3` adapter (WAL mode, statement cache)
- `Sources/PiDeviceKit/ConfinedFileSystem.swift` — workspace-confined file operations (blocks `..`, outside absolute paths, and escaping/dangling symlinks)
- `Sources/PiDeviceKit/PiMCPServer.swift` — MCP servers the host app runs in process (`Configuration.mcpServers`): a name, a request timeout, and a connection that carries JSON-RPC messages as JSON text
- `Sources/PiDeviceKit/PiRemoteMCPServer.swift` — network MCP servers the owner added (`Configuration.remoteMCPServers`), over Streamable HTTP: a name, a URL, the host's credentials (`PiMCPAuthorization`), and the host's approval of each call that is not read-only
- `Sources/PiDeviceKit/PiDeviceCatalog.swift` — loads the bundled built-in model catalogs (`Resources/<provider>-models.json`)
- `Sources/PiDeviceKit/Resources/pi-device.js` — checked-in esbuild bundle (`bundle.lock` pins versions and SHA-256)
- `Sources/PiDeviceKit/Resources/anthropic-models.json`, `openai-models.json`, `openrouter-models.json` — pinned built-in model catalogs emitted from `@earendil-works/pi-ai`
- `js/` — TypeScript runtime shims (`runtime.ts`, and `node-http.ts`/`node-crypto.ts` for pi-ai's ChatGPT sign-in and the server's request fingerprints), `ConfinedEnv` (`env.ts`), `NativeSqliteDatabase` (`sqlite.ts`), workspace tools (`tools.ts`: `ls`, `find`, `grep`), the session's MCP client (`mcp.ts`: pi-mcp's `McpClient` per server, with the server's `server/src/mcp-tool-mapping.ts`), Pi session entrypoint (`pi.ts`), the session's socket frames (`session-stream.ts`: the server's own conversation stream, classic events and session protocol), and the host's provider sign-in (`host.ts`: the server's `server/src/provider-auth` routes and manager over pi-ai)
- `scripts/build-bundle.ts` — rebuilds `Resources/pi-device.js`, `<provider>-models.json`, and `bundle.lock` from `server/node_modules`

## Host API

Swift calls `PiRuntime.call(_:_:)` with a `PiDevice` method name and JSON/string arguments; every method returns a promise of a JSON string. Events reach `PiRuntime.Configuration`'s `onEvent` as `(name, json)`.

- `open(configJson)` — opens the per-session SQLite store and Harness. With code mode on, a request offers the model only `read`, `write`, `edit` and `codemode`; every other tool (`ls`, `find`, `grep`, MCP tools) is script-only, called from a code mode script and found with `api()`. Without code mode every workspace tool is offered directly. MCP servers (`PiRuntime.Configuration.mcpServers`) connect at `open` and exist only beside code mode: each tool is `mcp__<server>__<tool>` under the namespace `mcp__<server>`; a tool with an output schema gives scripts its `structuredContent`, and a failure's `{ error: { code, message } }`; after a restart a call reruns by its server's rule (`PiMCPServer.replayReadOnly`: read-only tools only, else read-only or idempotent ones); a stopped turn sends `notifications/cancelled`. Network servers (`Configuration.remoteMCPServers`) use pi-mcp's Streamable HTTP transport over this runtime's `fetch`, replay by the normal rule, and connect without breaking the session when they cannot (the namespace is listed as unavailable). Their credentials never enter the context: `fetchStart` adds `PiMCPAuthorization`'s headers only to requests for the server's exact origin (scheme, host, port), a redirect to another origin drops them, and a 401 or 403 renews them once and sends the request again. A call of a tool without `readOnlyHint` first waits on `__native.mcpApprove`; a refusal is the error the script sees. pi-mcp's OAuth is never bundled (`build-bundle.ts`). Each `tools/call` carries `_meta["oppi/caller"]`: the session's name (`Configuration.sessionName`) and the call's model. The hooks (`__native.mcp*`, `__native.sessionName`, `__native.fetchStart`) live only in this context, never in a code mode worker. The system prompt uses the server's section keys: this runtime's own `preamble`, `tools` (the direct tools, one line each from their definitions, and code mode's limits when it is on) and `rules` (`js/prompt.ts`), the workspace root's AGENTS file as `project_context` (read again before each `submit`), and the workspace's instructions as `oppi_append`.
- `snapshot()` — ensures the root conversation and its session stream, returning `{ frame, facts }`: the conversation stream `snapshot` a fresh attach gets (the server's `durable-conversation-stream.ts`), and the session record's facts (tokens, cost, `context: { tokens, window? }` by the server's `durableContextTokens`, model, thinking level, message count and previews, whether a run holds it).
- `entries()` — every entry of the conversation, oldest first, as its stream's `older` pages show them (the history a server's trace pages read), with the session record's facts: `{ entries, facts }`.
- `queue()` — the queue as a server's `get_queue` answers it: `{ steering, followUp }`.
- `attach(socket, generation, attachJson)` / `detach(socket)` / `older(socket, olderJson)` — one socket's conversation stream, as a server runs it per socket: `attach` answers the first frame (`snapshot`, or a resume `update`), later frames arrive as `conversation` events tagged with the host's `generation` for that attach; `older` answers the page.
- `suggest(itemsJson, after)` — shows composer suggestions for the turn that ended with entry `after`, as the server's `composer-suggestions` plugin does (`{ shown }`).
- `command(frameJson, sessionId)` — runs one client session command frame with the server's own handler (`server/src/durable-session-stats.ts`, `prompt-sections.ts`, bundled from the repo) and answers its `command_result` data: `get_session_stats`, `get_prompt_section`. Anything else throws `Command not supported on this device`. `commands()` lists them; `PiDeviceSessionCommands.forwarded` is the Swift copy a test pins to it.
- `submit(text, requestId, whenBusy?)` / `wait(submissionId)` — prompt and wait on the session.
- `abort()` — aborts the session's active turn (including background tasks).
- `configure(changeJson)` — updates the session's durable `AgentDoc` (model, thinking level).
- `resume()` — attaches the root watch and resumes unfinished durable tasks after a kill/reopen.
- `close()` — stops the watch and cleanly closes the Harness.
- `hostOpen(configJson)` / `hostRequest(requestJson)` / `hostSetCustomEndpoints(endpointsJson)` — a host runtime (no session) answering `/provider-auth/*` as `{ status, body }` with the server's provider-auth code; `credential-changed` events name a provider whose credential was saved, renewed or deleted.
- Events: `frames` carries `{ frames }`, the classic frames every socket of the session gets (run boundaries and errors, from the server's `durable-classic-events.ts` and `session-protocol.ts`, less what the conversation stream restates); `conversation` carries `{ socket, generation, frame }` for one socket's conversation stream; `run` carries `{ state: "started" }` or `{ state: "settled", answered }`; `facts` carries the session record's facts whenever they change; `first-partial` marks the first streamed partial. The host adds only what it owns: `state` and `session_summary` from its session record.

## Commands

### Rebuild or verify the JS bundle

From the repo root (after `node server/scripts/ensure-installed-deps.mjs`):

```bash
bun clients/apple/PiDeviceKit/scripts/build-bundle.ts
bun clients/apple/PiDeviceKit/scripts/build-bundle.ts --check
```

The pre-push gate runs `--check` on every push with a server or Apple change, so an edit to a bundled `server/src` module or to `js/` fails until the rebuilt bundle is committed. Both modes also fail when a bundled `server/src` or `server/plugins` module imports a Node built-in, which JavaScriptCore does not have.

### Build and test on macOS

```bash
cd clients/apple/PiDeviceKit
swift build
swift test
```

### Test on iOS Simulator

Run from `clients/apple/PiDeviceKit` with an isolated `-derivedDataPath` (replace `iPhone 18 Pro` with any available iPhone from `xcrun simctl list devices available`). This package uses a bare `xcodebuild` with its own `-derivedDataPath` because `clients/apple/scripts/sim-pool.sh` only drives `Oppi.xcodeproj`.

```bash
cd clients/apple/PiDeviceKit
xcodebuild test \
  -scheme PiDeviceKit \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -derivedDataPath ../../../.build/xcode-dd
```

### Build for Mac Catalyst

```bash
cd clients/apple/PiDeviceKit
xcodebuild build \
  -scheme PiDeviceKit \
  -destination 'platform=macOS,variant=Mac Catalyst' \
  -derivedDataPath ../../../.build/xcode-dd
```

### Run the live Anthropic turn test

`liveAnthropicTurnWritesIndexHTML` is skipped unless `PIDEVICE_ANTHROPIC_API_KEY` is set in the test process environment. The key is never printed, logged, or persisted.

Never put the key on the command line. Read it silently into the environment first.

On macOS:

```bash
cd clients/apple/PiDeviceKit
read -s PIDEVICE_ANTHROPIC_API_KEY
export PIDEVICE_ANTHROPIC_API_KEY
swift test --filter liveAnthropicTurnWritesIndexHTML
```

On iOS Simulator (`xcodebuild test` forwards environment variables prefixed with `TEST_RUNNER_` into the test process, prefix stripped; it does not forward `SIMCTL_CHILD_` ones):

```bash
cd clients/apple/PiDeviceKit
read -s TEST_RUNNER_PIDEVICE_ANTHROPIC_API_KEY
export TEST_RUNNER_PIDEVICE_ANTHROPIC_API_KEY
xcodebuild test \
  -scheme PiDeviceKit \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -derivedDataPath ../../../.build/xcode-dd \
  -only-testing:PiDeviceKitTests/PiDeviceKitTests/liveAnthropicTurnWritesIndexHTML()
```
