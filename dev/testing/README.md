# Testing Guide

## Pick a command

| You changed | Run first | Details |
| --- | --- | --- |
| Server code | `cd server && npm run check && npm run test:bun` | [Server](#server) |
| A Pi Roam plugin (`pi-extensions/oppi-*`) | `npm run check` in its folder, as its README says; or as the gate does: `scripts/heavy.sh server-full -- bun scripts/roam-plugins.ts <plugin>` | [Roam plugins](#roam-plugins) |
| Wire protocol | Both sides' protocol tests and `protocol/*.json` snapshots | [Protocol checks](#protocol-checks) |
| iOS code, unit-level | `clients/apple/scripts/sim-pool.sh run -- xcodebuild -project Oppi.xcodeproj -scheme OppiUnitTests test -only-testing:OppiTests` (add `--root <worktree>` for a worktree) | [iOS unit tests](apple.md#ios-unit-tests), [Swift Testing filters](apple.md#swift-testing-filters) |
| iOS build only | `sim-pool.sh run -- xcodebuild -project Oppi.xcodeproj -scheme Oppi build` | [Simulator build](apple.md#simulator-build) |
| A Swift body you want to see at once (not proof) | `clients/apple/scripts/hot-reload.ts` | [Swift hot reload](hot-reload.md) |
| iOS user journey | The E2E lane | [iOS E2E tests](apple.md#ios-e2e-tests) |
| Coverage, privacy manifest, project file | Coverage gate, archive report, `clients/apple/scripts/generate-project.sh` | [Apple](apple.md) |
| `dev/**/*.md` | `bun scripts/dev-docs-guard.ts` | [dev/README.md](../README.md#what-belongs-in-dev) |
| `changelog/`, `CHANGELOG.md`, `docs/` | `bun scripts/release/changelog.ts check` | [changelog/README.md](../../changelog/README.md) |
| A red pre-push or land gate | Read the summary lines | [Gate reports](#gate-reports) |

- Never pipe `sim-pool.sh` output through `grep`, `tail`, or `head`; read its summary and log paths. Long runs go through `background_job__start`.
- Identifiers and semantic controls: [iOS accessibility and agent testability](ios-accessibility-testability.md); strict QA receipts: [qa-verification.md](qa-verification.md).

## Policy as code

- Hooks: `scripts/install-git-hooks.sh`. Pre-commit and commit-msg are maintainer-only; contributors skip them. `.githooks/pre-commit`: fast checks only (private paths and patterns, gitleaks, `tsc` per touched package, changelog). Pre-push gate: `.githooks/pre-push` (`--self-test`; fixtures only `--self-test --lanes-only`).
- Before landing: `scripts/worker-gate.sh [--tests <filter>]... [--profiles <list>]` runs the land queue's gate on HEAD.
- Full non-coverage server gate: `cd server && npm run check && npm run test:bun`. Coverage thresholds (no CI runs them): `cd server && npm run test:gate:ci-coverage` (`check` plus `test:coverage`; thresholds in `server/vitest.config.ts`) and `clients/apple/scripts/check-coverage.sh`. Release cuts: [`scripts/release/README.md`](../../scripts/release/README.md).
- Extended suite: `scripts/extended-suite/run.sh` runs lanes no gate runs (coverage, a Release compile, full E2E) on a spare machine; usage in its header.
- Weekly dependency check: `bun scripts/deps-check.ts [--out report.md]` prints one Markdown report (npm audit and OSV for every lockfile and Swift pin, outdated npm/Swift/Actions/toolchain pins, a ranked "Do this week" list, and a Gaps section). Read-only, needs network and signed-in `gh`, exits 0 on findings. Pin reasons live in comments next to `project.yml` packages; keep them.
- Test-health scoreboard: `bun scripts/test-health-audit.ts [--days N]` (header). Read-only, offline, exits 0.
- `.github/workflows/hygiene.yml` runs secret, file-size, and tracked-private-path checks on every push.

## The pre-push gate

- GitHub pushes and direct calls run the gate; others skip. `scripts/pre-push-plan.ts` classifies paths; passes cache by commit, range and selection. Two bases run full server and harness self-test. Lanes run concurrently (`server-bun`, `apple` build then units, `harness`, `roam-plugins`, docs/changelog checks); first failure stops the rest. `ios-release` is nightly-only. Selection fails closed on planner, `affected-tests.ts`, `vitest list` or parse failure.

| Changed | Runs |
| --- | --- |
| Server leaf / config, protocol, critical, plugin, script | leaf: checks + Vitest `--changed` (full if `server/src` selects none); config/protocol/critical/plugin/shared: full Vitest (protocol also app tests); plugin/script also names tests and host-boot. Server lane starts for a server path, gate/protocol, named selector, or a server test naming a changed basename |
| `pi-extensions/<plugin>/`, `server/src/shared/`, `protocol/`, `server/package*.json` | also Roam plugins' own checks ([below](#roam-plugins)) |
| Gate code (hook, planner, affected tests, batch gate, gate report, heavy/worker gate, unit runner) | full server, harness, the app tests that name it |
| iOS app/unit test; UI/E2E/perf/QA/widget/extension/debug | build + affected units (E2E named only); UI/E2E/perf/QA select no units |
| `clients/apple/scripts`; other scripts, hooks, dotfiles, dev data | harness + `tsc` where applicable, guards; Apple build for pins/sim-pool/runner; hook fixtures only for hook/`heavy.sh` |
| Changelog, docs (`docs/`, `dev/`, `*.md`), unknown | changelog check / dev-docs-guard; server tests naming basename run in server lane (`docs/oppi` also oppi-docs); unknown runs full server + the app tests that name it |

- `scripts/affected-tests.ts`: a changed test runs; a test runs when it names a changed app file's old/new Swift declaration, the changed basename (server tests only non-server files; generic names ignored), or its `OppiTests/<folder>`; extensions contribute app-declared types else member names. App tests: named suites, changed tests, critical paths and protocol, then those most changed files name, within 240 recorded seconds; the log lists what is left to the full run and why. A helper selects naming tests; assets run Icons plus naming tests; UI/E2E/perf/QA select none; missing weights count `TEST_SECONDS` per `@Test`; empty selection skips units.
- `server-bun` runs full for config, protocol, critical sources, shared plugin files and test harness; else changed, unioning checked Vitest `--changed` with plugin, script, basename, `docs/oppi` and named tests; a `server/src` change selecting none runs full. Static checks first; 4 Vitest workers beside iOS units.
- Harness runs `bun test --changed=<base>` over `scripts/` and `clients/apple/scripts/`, tests naming changed basenames there or `.githooks/`, `tsc`, changed guards, and hook fixtures only for the hook or `heavy.sh`. `unit-shards.ts --types A,B` uses `min(6, ceil(seconds/30))` shards; only full app runs record timings; named selectors fail when they ran no test in blocking shards (quarantined failure reported non-blocking).

## Roam plugins

The `roam-plugins` lane (`scripts/roam-plugins.ts`; its header has the variables) runs `npm run check` of each touched Pi Roam plugin: a folder of `pi-extensions/` with a `plugin.json` and a peer dependency on `@earendil-works/pi-roam`.

- **Touched:** a file in its folder. `no-watch.mts`, shared server code, protocol and server packages touch every plugin. Markdown and `LICENSE` alone touch none. A plugin whose tests load another (`oppi-schedule` loads `oppi-roam`) is not touched by it.
- **How:** one after another in the `server-full` slot, on Pi Roam's own Node, page tests in Google Chrome, `fs.watch` silent (`pi-extensions/no-watch.mts`).
- **Red:** a failed check, one that has tests and ran none, or one not over after 15 minutes; then it names the test files still running and ends every process the check started.
- **`NOT RUN`:** no such Node, a failed `npm install`, no Chrome. The gate passes, says so at its end, does not cache it, and the queue records it. No later run makes up for it.

## App tests: before and after a landing

`scripts/app-run.ts` (header: places, second Mac, ledger) keeps landings from waiting for simulators, which hang while the screen is locked.

- **Before:** the app compiles, and selected suites run here or on a second Mac: up to 30 minutes for a turn there, 15 for the run. Red stops the landing. No simulator in time is `NOT RUN` with its reason: the gate passes, the pass cache forgets it, the queue records it. Named UI tests likewise; E2E only here, 20 minutes.
- **After:** the land queue runs `app-run.ts full` for the newest tip and tells the leads when it is red.
- **Release, direct GitHub push:** `bun scripts/app-run.ts green <commit>` needs a green full run of exactly that tree.

## Heavy-job slots

`scripts/heavy.sh <class> -- <command...>` is a machine-wide counting semaphore (BSD `lockf`): `xcode-build` 2, `server-full` 2, `ui-suite` 8 (sim-pool's test phases), `sim-first-boot` 1 (env knobs: its header). Full server suite by hand: `scripts/heavy.sh server-full -- npm run test:bun` from `server/`.

- No queue: a waiting land-gate job (`LAND_QUEUE_BATCH`) goes before non-gate newcomers of its class (markers in `$OPPI_HEAVY_DIR/gate-waiting`).
- Non-gate jobs wait while load exceeds twice the cores (`OPPI_HEAVY_MAX_LOAD`) or memory pressure is up, at most `OPPI_HEAVY_LOAD_WAIT` (1800 s; `0` off). Status and wait-log files: its header.
- A waiter exits 143 once `OPPI_HEAVY_PARENT_PID` dies or it is orphaned; nested use runs directly.
- `sim-pool run` takes an `xcode-build` slot around its build only, never while holding a simulator, and honours `OPPI_HEAVY_HELD`.

## Batch gate (land queue)

- A queue runs `bun scripts/batch-gate.ts --worktree <path> --target <branch> --with-pre-push '<push row>' [--test <selector>[@<p>[,<p>]]]... [--profile <p>]...`; `--with-pre-push` is required for a gate run. UI lanes per profile start after the hook's `apple` lane passed (or with the hook when it has none), E2E lanes wait for the hook, and the first failed hook lane stops the rest (`CANCELLED`, `NOT RUN`); the gate exits 3 even if the hook then exits 0. It deletes every `swiftlint.stamp` and `architecture-boundaries.stamp` first so both build phases run.
- `--build-cache` lists the paths a queue keeps between batches and their Xcode key. `--supports-profile-scope`, `--supports-pre-push`, and `--check-tests` answer without a checkout; exit codes: `0` pass, `1` red lane or quarantine, `2` bad selector or argument, `3` hook failed, `143` signal, or the deps-sync exit.
- Named `OppiTests/...` and `server/tests/...` selectors go to the hook in `OPPI_PRE_PUSH_NAMED_TESTS`; the gate plans only UI lanes (`ui-iphone`, `ui-ipad`, `ui-duo`; `@<profile>` scopes one) and E2E lanes only when an entry names `OppiE2ETests/...` or `e2e-group:<name>` (no plan path adds E2E).
- Selectors: `OppiTests/<Suite>[/<test>]`; `OppiUITests/<Suite>[/<test>]`; `OppiE2ETests/<Suite>[/<test>]` (suites calling `TwoServerFixture.<member>` use `bun server/scripts/e2e-two-server.ts`); bare `<Suite>Tests[/<test>]` resolves to its one declaring target (ambiguity is an error); `e2e-group:<name>`; `server/tests/<file>.test.ts`. Unknown, undeclared, or ambiguous values fail as selectors.

## Gate reports

`scripts/gate-report.ts` writes these for the unit shards, UI shards, `batch-gate.ts`, and the pre-push `server-bun` lane.

- **Rerun once.** Unit shards (≤20 failed tests), UI shards and E2E (≤5, only when the run reached its XCTest summary), and the pre-push `server-bun` lane (≤5, only when every failure is inside a test case) rerun failures once in the same lane. A pass on rerun is `FLAKY` and the lane passes. Failed UI runs hold their slot 15–35 s longer collecting diagnostics (E2E: none).
- **Rerun ledger:** `$(git rev-parse --git-common-dir)/oppi/test-flakes.jsonl`, one line per rerun; a test that flaked in 2 distinct heads gets quarantined. Unit shards and `server-bun` fail on that second flake (`FLAKY AGAIN`). Unit shards, UI shards and `batch-gate.ts` print `N flakes hidden by rerun: ...` or `no flakes hidden by rerun` on every pass; `server-bun` prints it only after a rerun.
- **Red-lane ledger:** in a land-queue batch (`LAND_QUEUE_BATCH`), each failed lane appends to `$(git rev-parse --git-common-dir)/oppi/land-queue/red-lanes.jsonl` with a `cause_guess`, its evidence, `cause_confirmed: null` for a person to correct, and kept `logs`. The pre-push Apple build, harness and `roam-plugins` lanes do not write it yet.
- **Quarantine:** `dev/testing/quarantine.json`, entries `{id, owner, reason, addedAt, expires, backlog}` with ids under `OppiTests/`, `OppiUITests/`, or `OppiE2ETests/`, expiring at most 30 days out. The blocking run skips entries and a non-blocking run reports them; an expired or incomplete entry fails the gate before anything runs. Two-server suites cannot skip, so their entries still block. Server tests (`server/tests/`) have no quarantine: one that flakes in a second head fails `server-bun` until fixed.
- **Lane budgets:** `dev/testing/lane-budgets.json`; over budget prints `WARNING <lane> over budget` and never fails. Set one with `bun scripts/gate-report.ts budget <lane> <seconds>`.

Reading the summary lines (each sim-pool run also writes a log and `*.summary.json` under `clients/apple/.build/logs/` and prints `Artifact: <path>`; read them before rerunning a red lane):

- `INFRASTRUCTURE FAIL` (shard) / `INFRASTRUCTURE failure, no tests ran in shard-N` (summary): the shard ran no tests (no slot, simulator would not boot, runner never started). Not a test failure, and nothing reruns; sim-pool's own error line follows. Test failures read `FAIL` / `test failures in shard-N`.
- `«unknown»` in a Swift Testing summary: an issue recorded with no test to blame (often a request that outlived its test); it fails the run with nothing to rerun.
- `red lane <lane>: cause guess <cause> (<evidence>); recorded in <path>` in a land-queue batch, or `not recorded (no LAND_QUEUE_BATCH)` outside one.
- `quarantined (non-blocking): passed|failed <ids>`: the separate run of quarantined tests; it never fails the lane.
- `[ios-unit] no app tests selected`: the selection was empty.
- `not run: <lane>: <why>`: no simulator in time ([App tests](#app-tests-before-and-after-a-landing)), or a [Roam plugin](#roam-plugins) that could not be checked; neither passed nor red.
- `pre-push: FAIL (its <lane> lane failed; the hook exited 0)`: a hook lane failed under `--with-pre-push`.

### UI and E2E launch state

- Every UI/E2E launch builds its app through `OppiTestLaunch.makeApp(...)` (`clients/apple/QAVerificationSupport/OppiTestLaunch.swift`), never `XCUIApplication()`. It adds a reset token; the app owns the reset (`TestLaunchContract`, Debug only, first in `didFinishLaunching`), clearing app and app-group defaults and draft directories for a new token and pinning What's New as seen.
- UI tests use one token per test; E2E uses one per process (`OppiTestLaunch.processToken`), because a mixed token would clear a pairing whose single-use invite a later case needs.
- `-dev.chenda.Oppi.test.animations NO` turns animations off (`E2ETestCase` passes it).
- E2E launches pin the chat style to Full in the argument domain (`E2ETestCase.e2eChatStyle`), because a style saved in Settings outlives relaunch for the whole E2E process. A case that drives a saved Settings value returns nil there and launches against the saved value; the next pinned case relaunches.
- The reset leaves the Keychain (the pool resets it per slot), `TimelineCache`, `FileBrowserCache`, `LocalHTTPCache`, and Tailnet state alone; a test that needs those empty clears them.
- Harness and preview suites may reuse one launch (`UIHarnessTestCase.reusesLaunch`, `PreviewUITestCase.reusesLaunch`; `ReusedHarnessLaunch`). When launch args and non-`SCREENSHOT_*` env match, `HarnessLaunchReset` (`OPPI_TEST_REUSE_LAUNCH=1`) resets caches (`resetProcessCaches`, `resetHarnessFixtures`), clears presentation/editing, and installs a fresh root (waits up to 10 s for `harness.reset.generation`; fails on `harness.reset.failure`).
- Reused processes keep system-service state and unreset singletons, so cold-start/relaunch tests opt out (`freshProcess: true`; disable globally with `TEST_RUNNER_OPPI_UI_REUSE_LAUNCH=0`). Preview values that vary per test must come from `SCREENSHOT_*` at root build, never `static let`.
- An E2E launch configuration that fails its first-surface check fails the rest of that configuration at once (`E2ELaunchFailureLedger`).

## Server

From `server/`: `npm run check`, `npm run test:bun` (the push gate's runtime), and `npm test` (Node).

- Vitest caps file workers at 8 because CLI tests spawn children. Lower with `OPPI_VITEST_MAX_WORKERS` (1–8); never use `VITEST_MAX_WORKERS`, which bypasses the bound.
- Each test file gets its own `TMPDIR` under `/tmp/ovt<pid>` (`vitest.global-setup.ts`, `vitest.temp-guard.ts`), short so `<dataDir>/run/oppi.sock` stays under the 100-byte socket limit. A file that leaves an entry in its `TMPDIR` fails; use `makeTempDir(prefix)` from `server/tests/harness/temp-dir.ts`.
- Clean Linux check without a host bind mount: `./scripts/apple-container-copy-run.sh --source . --workdir /work/server --exclude .git --exclude .pi --exclude .internal --exclude clients --exclude server/node_modules --exclude server/dist --exclude server/coverage -- bash -lc 'set -euo pipefail; apt-get update && apt-get install -y --no-install-recommends ca-certificates git openssl && npm install -g bun@$(cat .bun-version) && npm ci --no-audit --no-fund && npm run check && npm test'` (after `container system start`). Writable host bind mounts are rejected by `server/scripts/check-compose-mounts.ts` (in `npm run check`).
- Reverse-proxy proof: `npm run test:proxy-review`. Server E2E: `server/e2e/README.md`; prefer `E2E_NATIVE=1 npm run test:e2e`.

## Protocol checks

Run server protocol tests, then Apple Codable tests, per the [protocol boundary checklist](../architecture-server.md#protocol-boundary).

## Failure investigation

Native E2E failures keep the temporary data dir; for XCUITest failures, inspect the `.xcresult` and its UI hierarchy attachment.
