# Testing Guide: Apple

Part of [Testing Guide](README.md). Commands run from `clients/apple/` unless noted.

## Generated project

`Oppi.xcodeproj` is untracked: `scripts/generate-project.sh` writes it with the xcodegen pinned in `scripts/xcodegen-version.txt`. Every lane runs it; run it before a bare `xcodebuild` or Xcode. Pins live in the tracked `Package.resolved`; pins Xcode re-resolves are copied back there to commit.

## Prebuilt frameworks

- The Oppi target links two untracked XCFrameworks under `Vendor/` (TailscaleKit, libghostty-vt), checked while Xcode plans the build, so a fresh worktree fails with `There is no XCFramework found at …/Vendor/…`. `sim-pool.sh run` and Xcode Cloud run `scripts/ensure-prebuilt-frameworks.sh` first; run it before a bare `xcodebuild` or GUI build (it copies from `~/Library/Caches/oppi-*/<build-id>/`, building only on a miss).
- Xcode caches a failed build plan: after filling `Vendor/`, delete `<DerivedData>/Build/Intermediates.noindex/XCBuildData/*.xcbuilddata` or use a fresh `-derivedDataPath`.
- The architecture-check build phase and the E2E server need `server/node_modules`; `sim-pool.sh run` and `e2e.sh` run `node server/scripts/ensure-installed-deps.mjs` first, a bare `xcodebuild` does not.
- Builders: `./scripts/build-tailscalekit.sh` (a cache miss needs Go with cgo); `./scripts/build-ghostty-vt.sh` (exactly Zig 0.17.1, fetched if absent; iOS only). Rex encodes pane snapshots with that ghostty revision, and one older than `781c58e96` fails a whole snapshot on an unknown record kind: after a bump, check a Rex pane showing an image.

## Privacy manifests

```bash
./scripts/check-privacy-manifests.sh             # manifest contents and project.yml membership
./scripts/check-privacy-manifests.sh self-test
xcodebuild -project Oppi.xcodeproj -scheme Oppi -configuration Release \
  -destination 'generic/platform=iOS' -archivePath .build/privacy/Oppi.xcarchive \
  CODE_SIGNING_ALLOWED=NO archive
./scripts/check-privacy-manifests.sh --archive .build/privacy/Oppi.xcarchive
```

These prove placement and contents, not that every required-reason API is declared. Before distribution an authorized maintainer runs Xcode Organizer's **Generate Privacy Report** on a normally signed archive (no export or upload), saves it under `.internal/reports/privacy/`, and reviews every declaration: a mandatory manual gate that `-exportArchive` does not replace.

## Simulator build

```bash
./scripts/sim-pool.sh run -- xcodebuild -project Oppi.xcodeproj -scheme Oppi build
```

Without the pool, use a unique `-derivedDataPath` and `-destination 'platform=iOS Simulator,name=iPhone 16 Pro'`.

- **Xcode toolchain:** every lane builds with the Xcode pinned in `scripts/xcode-toolchain.txt` (27.1) through `DEVELOPER_DIR`, never `xcode-select`; an explicit `DEVELOPER_DIR` wins; a missing app fails, no fallback. A bare `xcodebuild` uses your shell's `DEVELOPER_DIR` (check `DTSDKName` in the built `Info.plist`). Xcode Cloud's `ci_scripts/ci_post_clone.sh` fails unless `xcode-select -p` reports 27.1.
- **Profiles:** `iphone` (iPhone 16 Pro, run slots 0–5, default), `ipad` (iPad mini (A17 Pro), slots 6–9), `duo` (`--device-profile duo` or `OPPI_SIM_DEVICE_PROFILE=duo`, slot 10, iOS 27.1), `ipad-large` (iPad Pro 13-inch (M5), slot 11; large iPads ship with the Mac build, so only Mac-build layout work uses it). Duo screenshots: `xcrun simctl io <udid> screenshot --display=1` (outer) or `--display=3` (inner). A lane of your own takes a free slot inside the map (12–19); a range past `OPPI_SIM_POOL_MAX_SLOT` (57) is refused, so no slot outside the map strands a device nothing retires.
- **Claimed simulators:** never `simctl create`. `U=$(./scripts/sim-pool.sh claim --device-profile duo)` leases a slot runs never use (iPhone 20–27, Duo 30–37, iPad 40–47, large iPad 50–57) owned by your session; call `claim` before each use instead of caching a booted state, and `./scripts/sim-pool.sh release "$U"` when done (another session cannot release yours).
- **Idle reaping:** every run, `claim`, and `release` reaps simulators idle over `OPPI_SIM_POOL_IDLE_MINUTES` (15) beyond the `OPPI_SIM_POOL_KEEP_WARM` (2) newest, and claims of stopped owners; no background reaper (`sim-pool.sh reap` runs one pass). At most `OPPI_SIM_POOL_MAX_BOOTED` (6) simulators boot; a run waits for capacity, then fails `none is idle in the pool`. Unmanaged simulators are never touched. The same pass retires pool devices: `sim-pool.sh retire` deletes a shut-down, unclaimed `Oppi-Pool-N` unused for `OPPI_SIM_POOL_RETIRE_DAYS` (14), and one over `OPPI_SIM_POOL_DEVICE_CAP_GB` (24 GiB, above a busy slot's 13-16 GiB without its caches) first loses its caches; either costs the next run's first boot.

## iOS unit tests

```bash
./scripts/sim-pool.sh run -- \
  xcodebuild -project Oppi.xcodeproj -scheme OppiUnitTests test -only-testing:OppiTests
./scripts/sim-pool.sh run --root /path/to/worktree -- \
  xcodebuild -project Oppi.xcodeproj -scheme OppiUnitTests test -only-testing:OppiTests
bun clients/apple/scripts/unit-shards.ts     # whole suite, OPPI_UNIT_SHARDS (4) slots, what pre-push runs
```

- Use `OppiUnitTests` for `OppiTests` (an OppiTests-only `-scheme Oppi` run is rewritten to it). `run` executes in the resolved checkout (`--root`, `OPPI_ROOT`, or this git root) wherever it was launched. Run baselines in a separate worktree, never a checkout Xcode.app has open.
- Markdown golden corpus (`OppiTests/Fixtures/markdown-corpus`): only `scripts/markdown-corpus-update.sh` rewrites it; review the diff.
- `unit-shards.ts`: the last shard runs `-skip-testing` of the others' type lists, so a type the scan misses still runs; a zero-test shard fails the run. `--strict` (release gates) ignores quarantine and reruns. `--record` refreshes timings from the last full run.
- UI shards: `bun clients/apple/scripts/ui-shards.ts --profile iphone -- OppiUITests/<Suite> ...` (`--plan` prints the shards; `OPPI_UI_SHARDS` caps and `--shards N` forces the count; `--record <pool log>...` refreshes timings). A heavy class splits into methods plus a catch-all shard, so a method the scan missed still runs once; a shard fails when a planned test is missing from its xcresult. Counts come from the xcresult; one sim-pool could not read (it stops an xcodebuild that lingers after the summary) fails the shard as `result unreadable`. Gate formats: [Gate reports](README.md#gate-reports).

## Warnings ratchet

```bash
bun scripts/apple-warnings.ts --latest clients/apple/.build/logs   # newest sim-pool build log, from the repo root
bun scripts/apple-warnings.ts <build log> --update                 # lower the baseline
```

- The pre-push Apple lane runs it on its build log. Compiler, SwiftLint and SwiftPM warnings count separately per folder and per file. A count above `scripts/apple-warnings-baseline.json` in app, extension or package sources fails and prints the new warnings; test-target warnings print as a note without failing. Fix the warning; counts only go down.
- It checks only what the build compiled. `--update` never raises a count and lowers one only from a complete log: build into fresh DerivedData, then commit the baseline with the fix.

## Swift Testing filters

With Xcode 27 a function filter takes its single `()`; the old doubled `()()` matches nothing.

```bash
-only-testing:OppiTests/MySuiteStruct
-only-testing:'OppiTests/MySuiteStruct/myTestFunc()'
```

Swift Testing for unit tests; XCTest only for `XCUIApplication`. Put `@MainActor` on the suite when every test needs it. Take a test window down with `hideTestWindow(_:)` (`Support/TestFactories.swift`), closing an inline review-comment composer with `closeInlineComposer(in:)` first: hiding a window does not resign its first responder, and an orphaned software keyboard stays up for the rest of the run.

## Gotchas

Each has cost a false red or green.

- **A filter that matches nothing passes in raw xcodebuild** ("0 tests passed"). sim-pool and every gate lane fail it as `zero tests ran for ...`, and sim-pool also fails (exit 65) a passing run where any `-only-testing` selector matched no executed test, such as a file name beside a type name. Name declared types in land-queue `--tests`.
- **A removed cell lingers** one run-loop turn on iOS 27: assert on the data source, not on walking `subviews`.
- **A first-responder ask lands on a turn, not a deadline** (UIKit can refuse one while another text view is resigning): await the turn (`nextRunLoopPass()`) or the responder state; a fixed sleep races both.
- **An anchored confirmation has no Cancel** (iOS 26+ popover action sheets drop `.cancel`): dismiss by tapping outside.
- **Sheet and alert buttons can appear twice** on iOS 27: query by identifier and take `firstMatch`.
- **A `UIAction`/`UIAlertAction` handler can't run in a unit test:** test the owner method it calls and prove the menu item in a UI test; never add a test-only property to reach the closure.
- **A server's Rex or Herdr off** is an explicit `SSHTerminalMultiplexerAccess` in unit tests; no test stores a switch.
- **`waitForExistence` costs a second even when the element is there** (its first check comes about 1 s in): UI tests use `waitUntilExists`/`waitUntilGone`, which read `exists` first. Before claiming something stays or ran once after an action that could change it, call `hold()` (a stated second of run loop), then read. A claim that something never shows keeps `XCTAssertFalse(x.waitForExistence(timeout:))`, which waits the whole timeout.
- **Launch arguments are strings:** `-key YES` reads as `"YES"`; use `bool(forKey:)`.
- **A popover menu's actions are buttons** on iOS 26/27, not `app.menuItems`: query enabled buttons whose whole `label` is the title and assert `isHittable` in Swift (`hittable` is not a predicate key); a broad `descendants(matching: .any)[title]` can match a same-text list row.
- **A row array can't prove a row works:** mount the page and activate the row through its owner.
- **Prove a new test can fail:** when the fix predates its test, put the old code back once and watch it go red.

## sim-pool behaviour that bites

- **Builds:** `run` builds outside simulator slots into one DerivedData per checkout (`.build/dd`) under a checkout lock and an `xcode-build` heavy slot, then clones the products (APFS) and leases a slot only for `test-without-building`. A UI/E2E-only run strips hosted unit-test bundles from its clone.
- **Build skip:** `.build/dd/oppi-build-stamp.json` keys the checkout (HEAD, `git diff HEAD`, untracked files, reachable `.xcconfig`s including `Local.xcconfig`, `Vendor/*/BUILD_ID`), the Xcode and build environment, and the full invocation; the log says `Build skipped`. One stamp per DerivedData, so another scheme, commit, edit, or raw `xcodebuild` into `.build/dd` rebuilds. Other env vars and tool versions (`bun`, `node`) are not keyed; a checkout with an untracked nested repo never skips. To repeat a test, rerun it; `-test-iterations` runs 0 Swift Testing tests.
- **Unfinished builds:** after a failed or killed build the Swift driver's `*.priors` can miss dependents of an edited struct (a stale-layout crash). sim-pool then deletes them (`.build/dd/oppi-build-unsettled`, log `did not finish`); a raw `xcodebuild` gets no such guard.
- **Compilation cache:** shared per Xcode in `~/Library/Caches/oppi-xcode/<Xcode>/` with prefix mapping, which compiles `#filePath` to `/^src/...` (`ios-test-no-source-paths`; tests read their bundle or `TEST_RUNNER_OPPI_SOURCE_ROOT`). `OPPI_XCODE_CACHE_DIR` replaces the `~/Library/Caches/oppi-xcode` parent; the `<Xcode>/` folder is kept. `OPPI_SIM_POOL_COMPILATION_CACHE=0` disables it.
- **Build root:** `OPPI_BUILD_ROOT=<dir>` (a RAM disk) makes `scripts/build-root.ts` link each checkout's `.build` to `<dir>/<checkout>-<hash>` and moves the cache to `<dir>/xcode-cache`. Unset or unmounted, `.build` is the ordinary folder, but a link into the gone volume fails fast. Debug builds use `dwarf`, not a dSYM.
- **Slot reset:** each run uninstalls `dev.chenda.Oppi`, resets the keychain, and revokes microphone before `xcodebuild` (~1–2 s).
- **E2E contamination:** `simctl boot` keeps `SIMCTL_CHILD_*` as device environment until shutdown, so a slot an E2E lane booted starts every later app in E2E mode. The pool probes reused slots and recycles contaminated ones; a raw `xcodebuild` on a pool device bypasses this (check `xcrun simctl getenv <udid> PI_E2E_INVITE_URL`).
- **Interrupted runs:** a canceled, hung, or dead-holder run marks its slot `interrupted` for a clean boot.
- **Slimming:** background daemons are off after boot unless `OPPI_SIM_SLIM=0`; `sharingd` too, so share sheets stay blank.
- **Hang detection:** `OPPI_SIM_POOL_SILENCE_TIMEOUT` (180 s) counts log growth, DerivedData mtime, and the xcodebuild tree's CPU (CPU alone extends at most five windows, `alive-on-cpu-only=`). A Swift runtime crash (`Fatal error:`) fails at once without retry; so does a stall before `Resolve Package Graph`, usually Xcode.app holding the project.
- **Finished runs:** sim-pool stops xcodebuild `OPPI_SIM_POOL_COMPLETION_TIMEOUT` (30 s; Swift Testing 5 s) after a test summary; while its xcresult lacks `Info.plist`, up to `OPPI_SIM_POOL_RESULT_TIMEOUT` (660 s) until written (else `result unreadable`), keeping the result (`completion_hang_detected`).
- **Slot ownership:** `flock(2)` on `$OPPI_SIM_POOL_LOCK_DIR/slot-N.lock`; a dead wrapper pid alone never authorizes reuse, and a surviving orphan (other than a leftover `simctl io`) keeps the slot. First boots take the `sim-first-boot` heavy slot, and every test phase takes a `ui-suite` heavy slot before it takes a simulator, waiting up to `OPPI_SIM_POOL_WAIT` (default 30 minutes, gate or not).
- **Cache pruning:** `./scripts/sim-pool.sh prune-cache` (dry run), `--apply`, `--keep-slots 0-5`. Never copy `.build` between checkouts.

## iOS coverage gate

```bash
./clients/apple/scripts/sim-pool.sh self-test
./clients/apple/scripts/check-coverage.sh self-test
./scripts/check-coverage.sh                                   # full local gate
```

Exit codes: `2` only for coverage below an enforced threshold; `7` package resolution failed twice; anything else nonzero is a collection failure, not a shortfall. Boot waits: two 120 s readiness waits (`OPPI_SIM_POOL_BOOT_TIMEOUT`, `OPPI_SIM_POOL_BOOT_RETRIES`).

## iOS E2E tests

`clients/apple/scripts/e2e.sh` starts a paired E2E server (Docker by default, `--native` for a local process), launches XCUITests, and cleans up. Artifacts: `.internal/reports/e2e-runs/<timestamp>/` (`E2E_ARTIFACT_DIR`).

```bash
clients/apple/scripts/e2e.sh --native           # no video; --record-video=on-failure|always opts in
clients/apple/scripts/e2e.sh --native --only-testing OppiE2ETests/<Suite>/<test>
clients/apple/scripts/e2e.sh --group gate         # preferred release gate (ReleaseGateE2ETests)
clients/apple/scripts/e2e.sh --group extended     # gate + recovery, history, quick-session, extension-attention
clients/apple/scripts/e2e.sh --group regression   # also media, screenshot; all, full-regression
```

- The app's invite outlives the 90 s short-invite window, so the server requires approval; `server/scripts/e2e-pairing-approver.mjs` approves as the bootstrap device (`pairing-approver.log`), keeping the shipped policy.
- Prerequisite: an OpenCode Go credential in `~/.pi/agent/auth.json` or `OPENCODE_API_KEY`; the server gets only that key (`server/e2e/model-lane.ts`).
- Strict receipts: [qa-verification.md](qa-verification.md).
- **Firewall:** in native runs with a LAN invite host, a firewall-blocked node fails at once naming `socketfilterfw --unblockapp <path>`; `e2e-firewall-preflight.sh self-test` proves it.
- **Order independence:** all cases share one app, server, and simulator; `E2ETestCase` resets orientation and relaunches after a failure. Before each case it resets the server to a baseline (all sessions and workspaces but `e2e-workspace` deleted; `E2E-RESET` log lines), relaunching first when it deletes a workspace or a chat shows: the app drops deleted sessions live, not deleted workspaces. A case finds fixtures by id (`session.nav.<id>`, `scrollToElement`), never title; restores screen-local state; sets `e2eRequiresFreshLaunch` when it needs rows seeded after launch; and overrides `e2eAutoOpenWorkspaceName`, never sets `OPPI_E2E_AUTO_OPEN_WORKSPACE`.
- **Durable and faux model:** `--durable` keeps the server's default (Durable Sessions on) and creates sessions with `engine: "durable"` (`DurableSessionE2ETests` skips without it); every other lane turns Durable Sessions off, native by `config set` and Docker in `docker-compose.e2e.yml`, because its creates name no engine; `--faux-model` (needs `--durable`) selects `server/src/e2e-faux-provider.ts`, which echoes the last user text slowly (~17 s) and ends `End of faux reply.`. The server registers it only with `OPPI_E2E_UI_HARNESS=1` and `OPPI_E2E_FAUX_PROVIDER=1`, for durable sessions. `--no-provider` (needs `--faux-model`) registers it signed out, a new install's state, until a test saves its key (`NoProviderFirstRunE2ETests`). `POST /e2e/ui/sessions/:id/disconnect` drops the focused socket with 1011.
- **Back after a push:** UIKit drops a pop mid-push: `tapChatBack()`, `waitForNavigationIdle()`.
- **Labs** (`E2ELabFixtures.swift`, `E2ELabWorkspaceFixture`) are for UI needing real server state; screenshots land in `/tmp/oppi-screenshots/`. A lab test asserts what the screen shows: a screenshot-only test rots unseen.

## Debug harnesses

Harnesses, `--screenshot-preview` screens, and fixtures live in `clients/apple/OppiDebugHarness/` and compile only in Debug: Release sets `EXCLUDED_SOURCE_FILE_NAMES` to `$(SRCROOT)/OppiDebugHarness/*` and `*/*`, and Xcode's `*` does not match `/`, so files stay at most one folder deep (`ios-debug-harness-depth`), each still wrapped in `#if DEBUG`. The app's one hook is `OppiApp.makeRootViewController()` → `DebugHarnessLaunch.rootViewController(root:)`. Same target (tests launch the Debug app with arguments; harnesses use internal types). Route a new harness or preview in `DebugHarnessLaunch` (UIKit controllers; `PreviewRootController` for a preview that is its own window root); fixture seams that set private state stay in the type's file under `#if DEBUG`.

## Screenshot previews

- `--screenshot-preview` is for isolated visuals, not paired-server behaviour; add a fixture to an existing named preview instead of a new test method.
- `OppiUITests/UIValidateTests/testDumpNamedPreview` is the one generic dump (tree, PNG, manifest):

```bash
TEST_RUNNER_SCREENSHOT_SCREEN=session-timeline \
TEST_RUNNER_OPPI_UI_VALIDATE_DIR=/tmp/oppi-ui-validate/session-timeline \
  ./scripts/sim-pool.sh run -- xcodebuild -project Oppi.xcodeproj -scheme Oppi test \
  -only-testing:OppiUITests/UIValidateTests/testDumpNamedPreview
```

  Inputs (`TEST_RUNNER_`-prefixed): `SCREENSHOT_SCREEN` (required), `OPPI_UI_VALIDATE_DIR`, `OPPI_UI_VALIDATE_AUDIT` (automation types only), `OPPI_UI_VALIDATE_READY` (default `screenshot.ready`; the dump waits for nothing else), `OPPI_UI_VALIDATE_ORIENTATION`, `OPPI_UI_VALIDATE_CONTENT_SIZE` (an unknown category renders default size), `OPPI_UI_VALIDATE_ARGUMENTS`, `OPPI_UI_VALIDATE_TAPS` (`doubletap:`, `swipeup:`, `swipedown:`, `scrollto:`, `x:y`, `wait:<seconds>`), and every other `SCREENSHOT_*` or `CHAT_ROUTES_*` variable.
- `scripts/screenshot-screen-guard.ts` sees only literal screen names: grep the tests for sub-page keys (`SCREENSHOT_SWEEP_PAGE`, `SCREENSHOT_WORKSPACE_PAGE`, `SCREENSHOT_MODAL_SITE`) before deleting one. A visual no test needs is deleted.
- After Apple UI or rendering changes, run `bun scripts/duplication-scan.ts` from the repo root.
