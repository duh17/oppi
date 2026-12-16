# PiDeviceKit

Standalone Swift package for Stage 1 of on-device Pi: runs `@earendil-works/pi-durable`, `@earendil-works/pi-ai`, and `@earendil-works/pi-schema` (pinned to `server/package-lock.json` at `1.10.0`) inside JavaScriptCore on one serial queue, with no Node, no WebView, and no app linkage yet.

## Layout

- `Sources/PiDeviceKit/PiRuntime.swift` — `JSContext` host bridge (`fetch` over `URLSession`, timers, `crypto.getRandomValues`, SQLite, confined filesystem)
- `Sources/PiDeviceKit/NativeSQLite.swift` — system `libsqlite3` adapter (WAL mode, statement cache)
- `Sources/PiDeviceKit/ConfinedFileSystem.swift` — workspace-confined file operations (blocks `..`, outside absolute paths, and escaping/dangling symlinks)
- `Sources/PiDeviceKit/Resources/pi-device.js` — checked-in esbuild bundle (`bundle.lock` pins versions and SHA-256)
- `js/` — TypeScript runtime shims (`runtime.ts`), `ConfinedEnv` (`env.ts`), `NativeSqliteDatabase` (`sqlite.ts`), workspace tools (`tools.ts`: `ls`, `find`, `grep`), and Pi session entrypoint (`pi.ts`)
- `scripts/build-bundle.ts` — rebuilds `Resources/pi-device.js` and `bundle.lock` from `server/node_modules`

## Commands

### Rebuild or verify the JS bundle

From the repo root (after `node server/scripts/ensure-installed-deps.mjs`):

```bash
bun clients/apple/PiDeviceKit/scripts/build-bundle.ts
bun clients/apple/PiDeviceKit/scripts/build-bundle.ts --check
```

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

On iOS Simulator (`xcodebuild`/`simctl` forwards environment variables prefixed with `SIMCTL_CHILD_` into the simulator test process):

```bash
cd clients/apple/PiDeviceKit
read -s PIDEVICE_ANTHROPIC_API_KEY
export SIMCTL_CHILD_PIDEVICE_ANTHROPIC_API_KEY="$PIDEVICE_ANTHROPIC_API_KEY"
xcodebuild test \
  -scheme PiDeviceKit \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -derivedDataPath ../../../.build/xcode-dd \
  -only-testing:PiDeviceKitTests/PiDeviceKitTests/liveAnthropicTurnWritesIndexHTML()
```
