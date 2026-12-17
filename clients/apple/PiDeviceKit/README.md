# PiDeviceKit

Standalone Swift package for Stage 1 of on-device Pi: runs `@earendil-works/pi-durable`, `@earendil-works/pi-ai`, and `@earendil-works/pi-schema` (pinned to `server/package-lock.json` at `1.10.0`) inside JavaScriptCore on one serial queue, with no Node and no WebView.

## Layout

- `Sources/PiDeviceKit/PiRuntime.swift` — `JSContext` host bridge (`fetch` over `URLSession`, timers, `crypto.getRandomValues` and SHA-256, credentials, loopback HTTP listener, SQLite, confined filesystem)
- `Sources/PiDeviceKit/PiCredentialStore.swift` — the credentials every runtime shares: the host's backing (the app's Keychain) behind one write lock per provider, so pi-ai's OAuth refresh runs once per provider across sessions
- `Sources/PiDeviceKit/PiLoopbackHTTPServer.swift` — `NWListener` on a loopback address for OAuth sign-in callbacks (`node:http` in the bundle)
- `Sources/PiDeviceKit/NativeSQLite.swift` — system `libsqlite3` adapter (WAL mode, statement cache)
- `Sources/PiDeviceKit/ConfinedFileSystem.swift` — workspace-confined file operations (blocks `..`, outside absolute paths, and escaping/dangling symlinks)
- `Sources/PiDeviceKit/PiDeviceCatalog.swift` — loads the bundled built-in model catalogs (`Resources/<provider>-models.json`)
- `Sources/PiDeviceKit/Resources/pi-device.js` — checked-in esbuild bundle (`bundle.lock` pins versions and SHA-256)
- `Sources/PiDeviceKit/Resources/anthropic-models.json`, `openai-models.json`, `openrouter-models.json` — pinned built-in model catalogs emitted from `@earendil-works/pi-ai`
- `js/` — TypeScript runtime shims (`runtime.ts`, and `node-http.ts`/`node-crypto.ts` for pi-ai's ChatGPT sign-in), `ConfinedEnv` (`env.ts`), `NativeSqliteDatabase` (`sqlite.ts`), workspace tools (`tools.ts`: `ls`, `find`, `grep`), Pi session entrypoint (`pi.ts`), and the host's provider sign-in (`host.ts`: the server's `server/src/provider-auth` routes and manager over pi-ai)
- `scripts/build-bundle.ts` — rebuilds `Resources/pi-device.js`, `<provider>-models.json`, and `bundle.lock` from `server/node_modules`

## Host API

Swift calls `PiRuntime.call(_:_:)` with a `PiDevice` method name and JSON/string arguments; every method returns a promise of a JSON string. Events reach `PiRuntime.Configuration`'s `onEvent` as `(name, json)`.

- `open(configJson)` — opens the per-session SQLite store and Harness.
- `snapshot()` — ensures the root conversation and watch, returning `{ id, head, entries, docs, context }` with projected entries, `pi.live`/`pi.inbox`/`pi.agent`/`pi.usage` documents, and `context: { window?, tokens }` (the model's context window and the context's size, by the server's `durableContextTokens`).
- `command(frameJson, sessionId)` — runs one client session command frame with the server's own handler (`server/src/durable-session-stats.ts`, `prompt-sections.ts`, bundled from the repo) and answers its `command_result` data: `get_session_stats`, `get_prompt_section`. Anything else throws `Command not supported on this device`. `commands()` lists them; `PiDeviceSessionCommands.forwarded` is the Swift copy a test pins to it.
- `submit(text, requestId, whenBusy?)` / `wait(submissionId)` — prompt and wait on the session.
- `abort()` — aborts the session's active turn (including background tasks).
- `configure(changeJson)` — updates the session's durable `AgentDoc` (model, thinking level).
- `resume()` — attaches the root watch and resumes unfinished durable tasks after a kill/reopen.
- `close()` — stops the watch and cleanly closes the Harness.
- `hostOpen(configJson)` / `hostRequest(requestJson)` / `hostSetCustomEndpoints(endpointsJson)` — a host runtime (no session) answering `/provider-auth/*` as `{ status, body }` with the server's provider-auth code; `credential-changed` events name a provider whose credential was saved, renewed or deleted.
- Events: `view` carries incremental `{ conversationId, entries?, docs?, context? }` updates on every pi-durable conversation watch revision (only newly added/changed entries and changed docs); `first-partial` marks the first streamed partial.

## Commands

### Rebuild or verify the JS bundle

From the repo root (after `node server/scripts/ensure-installed-deps.mjs`):

```bash
bun clients/apple/PiDeviceKit/scripts/build-bundle.ts
bun clients/apple/PiDeviceKit/scripts/build-bundle.ts --check
```

The pre-push gate runs `--check` on every push with a server or Apple change, so an edit to a bundled `server/src` module or to `js/` fails until the rebuilt bundle is committed.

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
