# Testing Guide

## Pick a command

| You changed | Run first | Details |
| --- | --- | --- |
| Server code | `cd server && npm run check && npm run test:bun` | [Server](#server) |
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
- Extended suite: `scripts/extended-suite/run.sh` runs lanes no gate runs (coverage, Release compile, full E2E) on a spare machine; usage in its header.
- Weekly dependency check: `bun scripts/deps-check.ts [--out report.md]` prints one Markdown report (npm audit and OSV for every lockfile and Swift pin, outdated npm/Swift/Actions/toolchain pins, a ranked "Do this week" list, and a Gaps section). Read-only, needs network and signed-in `gh`, exits 0 on findings. Pin reasons live in comments next to `project.yml` packages; keep them.
- Test-health scoreboard: `bun scripts/test-health-audit.ts [--days N]` (header). Read-only, offline, exits 0.
- `.github/workflows/hygiene.yml` runs secret, file-size, and tracked-private-path checks on every push.

## The pre-push gate

- Only a push to GitHub, or a direct call such as the land queue's `.githooks/pre-push origin`, runs the gate; a push to another remote prints `pre-push: gate skipped: …` and exits 0 (`gate_skip_reason`).
- The hook classifies changed paths (`scripts/pre-push-plan.ts`) and runs lanes concurrently: `server-bun` (below), `apple` (build-for-testing with [warnings as errors](apple.md#warnings-are-errors), the whole OppiUnitTests suite in 6 slots via `unit-shards.ts`, `ios-release` when needed, `catalyst`), `harness` (the hook's self-test), and a docs check for `dev/**/*.md`. Each lane requires its relevant worktree paths to match the pushed commit; passes are cached by commit, range, lane mode, path set, and toolchain.
- The first failing lane or `apple` part stops the others' process trees (SIGTERM, SIGKILL after `OPPI_PRE_PUSH_STOP_GRACE`, 30 s).
- A planned server or harness lane first runs `server/scripts/ensure-installed-deps.mjs` (`npm ci` when `server/node_modules` is missing or differs from the lockfile). Never symlink or copy main's `node_modules` (a symlink counts as not installed).
- That install refuses while `dist/current`, or a build a live PID pins, lacks its own `node_modules` (its server imports `server/node_modules`); restart the server onto a new build (which gets its own copy) and rerun.
- `ios-release` (device SDK, pinned Xcode, `.build/pre-push-release`) runs only when `releaseCompileReason` in `scripts/pre-push-plan.ts` says the push compiles differently in Release, or with `OPPI_PRE_PUSH_RELEASE=1`; otherwise only a TestFlight archive compiles Release. It starts once the Debug build holds a slot. A red run prints compiler errors and its log.
- `catalyst` compiles the Mac app (Mac Catalyst, Debug, arm64) once the iOS Debug build passed, into `.build/pre-push-catalyst`. Compile only: a Mac UI test would take the host's screen. A red run prints compiler errors and `.git/oppi/pre-push-logs/catalyst-*.log`.
- Beside an Apple lane, `server-bun` runs 4 Vitest workers, not 8 (`OPPI_VITEST_MAX_WORKERS` wins).
- Unit shards split by `<git common dir>/oppi/unit-shard-seconds.json`, which green land-queue unit runs rewrite; else the checked-in seed (`--record`).
- `server-bun` is the only server lane on push: static checks, the `bun test` suites of `server/plugins/{background-jobs,subagents}` (on `server=full` all of them, else those whose imports a pushed path touches, `bun test --changed`), then Vitest under the Bun in `server/.bun-version`, the one the Mac app bundles. It runs affected tests, or the whole suite in the `server-full` slot when configuration, protocol, `server/scripts/`, the Bun pin, or `server/plugins/` changed (the plugin host loads plugins outside Vitest's import graph). `server/scripts/check-bun-version.mjs` fails it first when Bun is missing or differs; the cache key carries `bun --version`. A red run keeps `.git/oppi/pre-push-logs/server-bun-*`.
- The Node suite (`npm test`) is not a push lane; the release gate `server-coverage` (`scripts/extended-suite/run.sh`, [`scripts/release/README.md`](../../scripts/release/README.md)) runs it in full.
- The Apple lane builds `-scheme Oppi` when UI or E2E code changed (or `OPPI_PRE_PUSH_UI_LANES=1`), else `OppiUnitTests`; the unit shards reuse that build.
- Gates export `OPPI_SIM_POOL_GATE=1`: a sim-pool call that finds every slot busy queues up to 30 minutes instead of failing after 60 s (an explicit `OPPI_SIM_POOL_WAIT` wins).
- A run whose Swift Testing summary failed, or whose test runner crashed or restarted, never passes even on xcodebuild exit 0 (sim-pool exits 65; see `«unknown»` below).

## Heavy-job slots

`scripts/heavy.sh <class> -- <command...>` is a machine-wide counting semaphore (BSD `lockf`): `xcode-build` 2, `server-full` 1, `ui-suite` 8 (sim-pool's test phases), `sim-first-boot` 1 (env knobs: its header). Full server suite by hand: `scripts/heavy.sh server-full -- npm run test:bun` from `server/`.

- No queue: a waiting land-gate job (`LAND_QUEUE_BATCH`) goes before non-gate newcomers of its class (markers in `$OPPI_HEAVY_DIR/gate-waiting`).
- Non-gate jobs wait while load exceeds the cores (`OPPI_HEAVY_MAX_LOAD`) or memory pressure is up, at most `OPPI_HEAVY_LOAD_WAIT` (1800 s; `0` off). Status and wait-log files: its header.
- A waiter exits 143 once `OPPI_HEAVY_PARENT_PID` dies or it is orphaned; nested use runs directly.
- `sim-pool run` takes an `xcode-build` slot around its build only, never while holding a simulator, and honours `OPPI_HEAVY_HELD`.

## Batch gate (land queue)

A queue gates a batch with two repo-owned commands from a checkout of the batch:

1. `.githooks/pre-push` (refs on stdin), or under `bun scripts/batch-gate.ts --with-pre-push '<push row>'` when `--supports-pre-push` prints `batch-gate: runs-pre-push`. UI lanes start once the hook's `apple` lane passed; the first failed hook lane stops the rest (`CANCELLED`, `NOT RUN`) and the gate exits 3 even if the hook then exits 0. The gate deletes every `swiftlint.stamp` and `architecture-boundaries.stamp` first, so both build phases run. `--build-cache` lists the paths a queue may keep between batches and their Xcode key.
2. `bun scripts/batch-gate.ts --worktree <path> [--target <branch>] [--test <selector>[@<p>[,<p>]]]... [--profile <p>]...`. With `--target` and a matching pre-push lane, unit selectors are checked against `clients/apple/.build/unit-shards-last.json` and server test files against `<git-dir>/oppi/server-bun-last.json` instead of rerun. UI selectors run per profile (`iphone`, `ipad`, `duo`), sharded; `@<profile>` scopes one (probe `--supports-profile-scope` first).

Selectors: `OppiTests/<Suite>[/<test>]`; `OppiUITests/<Suite>[/<test>]`; `OppiE2ETests/<Suite>[/<test>]` (suites that call `TwoServerFixture.<member>` run through `bun server/scripts/e2e-two-server.ts`; `e2e.sh` groups skip them, so name them); bare `<Suite>Tests[/<test>]` resolves to its one declaring target (ambiguity is an error); `e2e-group:<name>`; `server/tests/<file>.test.ts`.

Exit codes: `0` pass or nothing named; `1` a lane failed (every lane runs) or a quarantine entry expired or lacks a field; `2` unknown or ambiguous selector, unknown profile, undeclared suite, bad argument, not an Oppi checkout; `143` signal; the deps-sync exit code. A named selector that executes zero tests fails as `zero tests ran for ...`. `--check-tests` checks selectors only, for a queue's `add`.

## Gate reports

`scripts/gate-report.ts` writes these for the unit shards, UI shards, `batch-gate.ts`, and the pre-push `server-bun` lane.

- **Rerun once.** Unit shards (≤20 failed tests), UI shards and E2E (≤5, only when the run reached its XCTest summary), and the pre-push `server-bun` lane (≤5, only when every failure is inside a test case) rerun failures once in the same lane. A pass on rerun is `FLAKY` and the lane passes. Failed UI runs hold their slot 15–35 s longer collecting diagnostics (E2E: none).
- **Rerun ledger:** `$(git rev-parse --git-common-dir)/oppi/test-flakes.jsonl`, one line per rerun; a test that flaked in 2 distinct heads gets quarantined. Unit shards and `server-bun` fail on that second flake (`FLAKY AGAIN`). Unit shards, UI shards and `batch-gate.ts` print `N flakes hidden by rerun: ...` or `no flakes hidden by rerun` on every pass; `server-bun` prints it only after a rerun.
- **Red-lane ledger:** in a land-queue batch (`LAND_QUEUE_BATCH`), each failed lane appends to `$(git rev-parse --git-common-dir)/oppi/land-queue/red-lanes.jsonl` with a `cause_guess`, its evidence, `cause_confirmed: null` for a person to correct, and kept `logs`. The pre-push Apple build, Release, and harness lanes do not write it yet.
- **Quarantine:** `dev/testing/quarantine.json`, entries `{id, owner, reason, addedAt, expires, backlog}` with ids under `OppiTests/`, `OppiUITests/`, or `OppiE2ETests/`, expiring at most 30 days out. The blocking run skips entries and a non-blocking run reports them; an expired or incomplete entry fails the gate before anything runs. Two-server suites cannot skip, so their entries still block. Server tests (`server/tests/`) have no quarantine: one that flakes in a second head fails `server-bun` until fixed.
- **Lane budgets:** `dev/testing/lane-budgets.json`; over budget prints `WARNING <lane> over budget` and never fails. Set one with `bun scripts/gate-report.ts budget <lane> <seconds>`.

Reading the summary lines (each sim-pool run also writes a log and `*.summary.json` under `clients/apple/.build/logs/` and prints `Artifact: <path>`; read them before rerunning a red lane):

- `INFRASTRUCTURE FAIL` (shard) / `INFRASTRUCTURE failure, no tests ran in shard-N` (summary): the shard ran no tests (no slot, simulator would not boot, runner never started). Not a test failure, and nothing reruns; sim-pool's own error line follows. Test failures read `FAIL` / `test failures in shard-N`.
- `«unknown»` in a Swift Testing summary: an issue recorded with no test to blame (often a request that outlived its test); it fails the run with nothing to rerun.
- `red lane <lane>: cause guess <cause> (<evidence>); recorded in <path>` in a land-queue batch, or `not recorded (no LAND_QUEUE_BATCH)` outside one.
- `quarantined (non-blocking): passed|failed <ids>`: the separate run of quarantined tests; it never fails the lane.
- `ios-unit: not run; the pre-push gate already ran every OppiUnitTests test in its unit shards, including …`: the unit selectors are covered by this HEAD's shards, not skipped.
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
