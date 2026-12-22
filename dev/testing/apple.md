# Testing Guide: Apple

Part of [Testing Guide](README.md). Commands run from `clients/apple/` unless noted.

## Generated project

`Oppi.xcodeproj` is untracked: `scripts/generate-project.sh` writes it with the xcodegen pinned in `scripts/xcodegen-version.txt`. Every lane runs it; run it before a bare `xcodebuild` or Xcode. Pins live in the tracked `Package.resolved`; pins Xcode re-resolves are copied back there to commit.

CohereKit, the Cohere dictation engine, comes from the `YuwpKit` package (`github.com/duh17/yuwp-kit`), pinned to a tag in `project.yml`; CohereKit changes land there, not here. To build against a local checkout without a tag, set `YUWPKIT_PATH` for every command that generates the project: `YUWPKIT_PATH=~/workspace/yuwp-kit scripts/sim-pool.sh run -- …` or `YUWPKIT_PATH=… scripts/generate-project.sh`. The project then uses that path; pins resolved meanwhile are never copied to `Package.resolved`, and the next run without `YUWPKIT_PATH` returns to the tag. Close Xcode before you unset it: an Xcode window still on the local-kit project can write its pins later, and the next run copies them into `Package.resolved`. sim-pool keeps a local-kit build's package clone inside the project, off the shared cache; the pre-push gate ignores `YUWPKIT_PATH`, and `testflight.ts` refuses to run with it set. The kit's `dictation-replay` CLI converts models and replays audio.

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
- **Profiles:** `iphone` (iPhone 16 Pro, run slots 0–7, default), `ipad` (iPad mini (A17 Pro), slots 8–11), `duo` (`--device-profile duo` or `OPPI_SIM_DEVICE_PROFILE=duo`, slot 12, iOS 27.1), `ipad-large` (iPad Pro 13-inch (M5), slot 13; large iPads ship with the Mac build, so only Mac-build layout work uses it). Duo screenshots: `xcrun simctl io <udid> screenshot --display=1` (outer) or `--display=3` (inner). A lane of your own takes a free slot inside the map (14–19); a range past `OPPI_SIM_POOL_MAX_SLOT` (57) is refused, so no slot outside the map strands a device nothing retires.
- **Claimed simulators:** never `simctl create`. `U=$(./scripts/sim-pool.sh claim --device-profile duo)` leases a slot runs never use (iPhone 20–27, Duo 30–37, iPad 40–47, large iPad 50–57) owned by your session; call `claim` before each use instead of caching a booted state, and `./scripts/sim-pool.sh release "$U"` when done (another session cannot release yours).
- **Idle reaping:** every run, `claim`, and `release` reaps simulators idle over `OPPI_SIM_POOL_IDLE_MINUTES` (15) beyond the `OPPI_SIM_POOL_KEEP_WARM` (2) newest, and claims of stopped owners; no background reaper (`sim-pool.sh reap` runs one pass). At most `OPPI_SIM_POOL_MAX_BOOTED` (8) simulators boot; a run waits for capacity, then fails `none is idle in the pool`. Unmanaged simulators are never touched. The same pass retires pool devices: `sim-pool.sh retire` deletes a shut-down, unclaimed `Oppi-Pool-N` unused for `OPPI_SIM_POOL_RETIRE_DAYS` (14), and one over `OPPI_SIM_POOL_DEVICE_CAP_GB` (24 GiB, above a busy slot's 13-16 GiB without its caches) first loses its caches; either costs the next run's first boot.

## iOS unit tests

```bash
./scripts/sim-pool.sh run -- \
  xcodebuild -project Oppi.xcodeproj -scheme OppiUnitTests test -only-testing:OppiTests
./scripts/sim-pool.sh run --root /path/to/worktree -- \
  xcodebuild -project Oppi.xcodeproj -scheme OppiUnitTests test -only-testing:OppiTests
bun clients/apple/scripts/unit-shards.ts     # whole suite, OPPI_UNIT_SHARDS (6) slots, what pre-push runs
bun clients/apple/scripts/unit-shards.ts --types A,B   # affected suites only (pre-push selection)
```

- Use `OppiUnitTests` for `OppiTests` (an OppiTests-only `-scheme Oppi` run is rewritten to it). `run` executes in the resolved checkout (`--root`, `OPPI_ROOT`, or this git root) wherever it was launched. Run baselines in a separate worktree, never a checkout Xcode.app has open.
- Markdown golden corpus (`OppiTests/Fixtures/markdown-corpus`): only `scripts/markdown-corpus-update.sh` rewrites it; review the diff.
- `unit-shards.ts`: a full run's last shard runs `-skip-testing` of the others' type lists, so a type the scan misses still runs; `--types A,B` runs only those suites, with `min(6, ceil(recorded seconds / 30))` shards (at least 1, at most the suite count) that name their own types. A zero-test shard fails the run. `--strict` (release gates) ignores quarantine and reruns. A shard that holds its slot past `OPPI_UNIT_SHARD_TIMEOUT` (900 s; time queued for a slot does not count) is stopped and fails as `hung`, an infrastructure failure the land queue regates once.
- Shard weights: after a full run, `bun clients/apple/scripts/unit-shards.ts --record` rewrites `unit-shard-seconds.json` from that run's per-test timings and prints how the shards split by the old and the new weights; commit the file. Only full runs record timings (a green land-queue full run writes `<git common dir>/oppi/unit-shard-seconds.json`); a selected run never does. The gate prints a refresh hint when its longest shard runs more than 10% over the mean.
- UI shards: `bun clients/apple/scripts/ui-shards.ts --profile iphone -- OppiUITests/<Suite> ...` (`--plan` prints the shards; `OPPI_UI_SHARDS` caps and `--shards N` forces the count; `--record <pool log>...` refreshes timings). A heavy class splits into methods plus a catch-all shard, so a method the scan missed still runs once; a shard fails when a planned test is missing from its xcresult. Counts come from the xcresult; one sim-pool could not read (it stops an xcodebuild that lingers after the summary) fails the shard as `result unreadable`. Gate formats: [Gate reports](README.md#gate-reports).

## Warnings are errors

`project.yml` sets `SWIFT_TREAT_WARNINGS_AS_ERRORS` on the Oppi app and its four extensions, so a Swift compiler warning fails every build of them: the Debug build, a TestFlight archive (Release), and the nightly Catalyst compile. The SwiftLint phase's normal pass keeps warnings for `OppiTests`; a second `swiftlint lint --strict` pass over `Oppi`, `OppiDebugHarness` and `Shared` makes app-source lint warnings fail too. Test targets and local and remote Swift packages keep their compiler warnings. Fix a warning at its source: a deprecated API gets its replacement, not a suppression. The one exception is `Packages/PencilKitLegacy`, which holds the deprecated `PKToolPicker.selectedTool` because `selectedToolItem` cannot set a live picker's ink color; its warning stays a warning, in a package that does not treat them as errors.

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
- **`waitForExistence` costs a second even when the element is there** (its first check comes about 1 s in): UI tests use `waitUntilExists`/`waitUntilGone`, which read `exists` first. Before claiming something stays or ran once after an action that could change it, call `hold()` (a stated second of run loop), then read. A claim that something never shows keeps `XCTAssertFalse(x.waitForExistence(timeout:))`, which waits the whole timeout.
- **Launch arguments are strings:** `-key YES` reads as `"YES"`; use `bool(forKey:)`.
- **A popover menu's actions are buttons** on iOS 26/27, not `app.menuItems`: query enabled buttons whose whole `label` is the title and assert `isHittable` in Swift (`hittable` is not a predicate key); a broad `descendants(matching: .any)[title]` can match a same-text list row.
- **A row array can't prove a row works:** mount the page and activate the row through its owner.
- **Prove a new test can fail:** when the fix predates its test, put the old code back once and watch it go red.

## sim-pool behaviour that bites

- **Builds & skip:** `run` builds outside simulator slots into `.build/dd` (under an `xcode-build` slot), APFS-clones products, and leases a slot only for `test-without-building`. `.build/dd/oppi-build-stamp.json` skips unchanged builds (`Build skipped`); unfinished builds delete stale `*.priors` automatically (`oppi-build-unsettled`). To repeat a test, rerun it—`-test-iterations` runs 0 Swift Testing tests.
- **Compilation cache & build root:** Shared cache in `~/Library/Caches/oppi-xcode/<Xcode>/` (`OPPI_SIM_POOL_COMPILATION_CACHE=0` disables) maps `#filePath` to `/^src/...` (`ios-test-no-source-paths`; read bundle resources or `TEST_RUNNER_OPPI_SOURCE_ROOT`). `OPPI_BUILD_ROOT=<dir>` links `.build` onto a RAM disk.
- **Slot isolation & gotchas:** Each run uninstalls `dev.chenda.Oppi`, resets Keychain, and revokes mic. `simctl boot` preserves `SIMCTL_CHILD_*` until shutdown, so sim-pool recycles E2E-contaminated slots (raw `xcodebuild` does not—check `simctl getenv <udid> PI_E2E_INVITE_URL`). Slimming disables background daemons (`OPPI_SIM_SLIM=0` restores), including `sharingd`, so share sheets stay blank.
- **Hangs, completion & locks:** `OPPI_SIM_POOL_SILENCE_TIMEOUT` (180 s) catches hangs; `Fatal error:` fails immediately. Completion/result waits (`OPPI_SIM_POOL_COMPLETION_TIMEOUT`, `OPPI_SIM_POOL_RESULT_TIMEOUT`) protect xcresult writes. Slots lock via `flock(2)` (`ui-suite` / `sim-first-boot` heavy slots; wait up to `OPPI_SIM_POOL_WAIT`). Prune with `./scripts/sim-pool.sh prune-cache [--apply]`; never copy `.build` between checkouts.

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
- **Order independence:** cases share one app/server/simulator; `E2ETestCase` resets the server to `e2e-workspace` before each case (relaunching if a workspace was deleted or a chat was open). Find fixtures by id (`session.nav.<id>`), set `e2eRequiresFreshLaunch` for post-launch seeded rows, and override `e2eAutoOpenWorkspaceName` instead of `OPPI_E2E_AUTO_OPEN_WORKSPACE`.
- **Durable and faux model:** `--durable` enables Durable Sessions (`engine: "durable"`; other lanes stay classic). `--faux-model` (needs `--durable`) registers `e2e-faux-provider.ts` (`OPPI_E2E_UI_HARNESS=1`, `OPPI_E2E_FAUX_PROVIDER=1`); `--no-provider` starts it signed out. `POST /e2e/ui/sessions/:id/disconnect` drops the focused socket with 1011.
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
