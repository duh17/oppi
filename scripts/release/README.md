# Tracked release operations

These scripts contain release-critical logic that must remain reviewable from a fresh Oppi checkout. Any wrapper around them must delegate to these files rather than duplicate their behavior.

- `preflight.ts` — verifies component versions, Apple build numbers, What's New, release-note readiness, and tracked release paths. `--whats-new-from-build` (from `release/intent.json`'s `whatsNewFromBuild`) is the first build that carries the current What's New page; it must equal `WhatsNewManager.releaseBuild` and be at or before the target build. The app shows the page once to a user upgrading from an earlier build, so TestFlight builds that keep the page do not show it again.
- `changelog.ts` — `preview` prints the next release's `CHANGELOG.md` sections from the fragments in `changelog/`; `cut --version X.Y.Z` writes them under a new version heading and deletes the fragments; `check` caps fragment bullets at 320 visible characters and verifies relative links and anchors in the fragments and the newest release (the pre-push hook runs it). See [`changelog/README.md`](../../changelog/README.md).
- `release-notes.ts` — creates and updates the internal changelog. TestFlight What to Test remains a separate brief summary.
- `npm-published.ts` — read-only post-publish check for `oppi-server` and `oppi-mirror`: waits for the registry's `latest` to name the version (reads pass `--prefer-online`), requires the `oppi-server` shrinkwrap, compares the published tarball's SHA-256 with the verified one from `release-npm` (`--tarball` to name it), runs `server/scripts/check-pack-contents.mjs` on it, and installs the version from the registry into a temporary prefix that must report it.
- `apple/testflight.ts` — after a successful upload of a verified clean archive, tags its source commit `testflight/<build>` locally (never pushed), the baseline the next build's changes are counted from. It archives and uploads with Xcode 27.1 (`/Applications/Xcode-27.1.app`, or an explicit `DEVELOPER_DIR`), and exposes separate Internal TestFlight, external-group, and beta-review operations. The archive command refuses to run while `YUWPKIT_PATH` is set (releases build the tagged YuwpKit), and logs `xcodebuild -version` before `xcodegen` and `xcodebuild`. Every run (including `--build-only`) first exports the IPA locally and fails unless the signed `Oppi.app` has `aps-environment=production` and the time-sensitive entitlement, and the app and notification extension carry the App Group from their entitlements files; the upload export runs only after that check passes.
- `apple/asc.ts` — provides read-only App Store Connect release-status and usage helpers.
- `apple/app-store-version.ts` — `show` reads the app's App Store versions with the build, localizations, screenshot sets and review detail each holds; `rename`, `recreate` and `attach` print the App Store Connect requests they would send and write only with `--apply`, only to a version in `PREPARE_FOR_SUBMISSION`.
- `apple/app-store-version.ts` `create` — POSTs a new App Store version for the app when neither it nor another editable version exists, then attaches `--build` when given; prints the requests and writes only with `--apply`.
- `apple/app-store-version.ts` `submit` — refuses unless the version is `PREPARE_FOR_SUBMISSION` with the named build attached, then sets the version to release after approval, no earlier than the next Tuesday 09:00 America/Los_Angeles (`SCHEDULED` with `earliestReleaseDate`; `--release-at` overrides), creates or reuses a `READY_FOR_REVIEW` review submission, adds the version and submits it; only `submit --apply` writes, and only on the owner's explicit go. Phased release is never turned on.
- `apple/app-store-version.ts` `hold-release` — the Wednesday 18:00 guard: a version still waiting for or in App Review is switched to manual release so it cannot go out late in the week; an approved version is left alone. Dry run unless `--apply`.
- `apple/app-store-candidate.ts` — read-only check of the week's TestFlight build, the newest upload: quiet when its version is not newer than the live App Store version; otherwise ready or held, with every hold reason (not `VALID`, expired, not externally `IN_BETA_TESTING`, uploaded under `--min-days` (default 2) days ago, TestFlight crashes or feedback, or app telemetry from devices that ran exactly that build, read with `server/scripts/telemetry-review.ts --commit` on its `testflight/<build>` source tag, missing or with an app SLO over; no data is never a pass). It also prints the live and editable/in-review App Store versions; `--json` prints the same data.
- `apple/asc-listing.ts` — `plan` diffs the App Store listing in App Store Connect (app information, age rating, version text, App Review notes, price, availability) against `apple/app-store-listing.json`; `apply` writes only the differences. Version text includes `whatsNew` only when the desired-state file names it; absent leaves What's New in This Version untouched. It never submits for review, never changes the attached build, and only sets a price when none exists, and then only free. It creates no encryption declaration: the app's Info.plist declares `ITSAppUsesNonExemptEncryption` NO. Review credentials stay out of the repository: `<FILL: label>` placeholders are filled from an untracked JSON file (`ASC_LISTING_FILLS`, default `~/.config/oppi-private/app-review.json`), `apply` refuses to write a field with an unfilled placeholder, and output masks password fills. App Privacy labels and EU trader status are not in the API and stay manual.

Xcode Cloud builds use the Xcode version selected for the workflow. Set that version to 27.1 in App Store Connect (workflow Environment). `clients/apple/ci_scripts/ci_post_clone.sh` fails the build when the selected Xcode is not 27.1.

For an internal candidate, run these commands in order:

```bash
bun scripts/release/preflight.ts --build-number 45 --whats-new-from-build 43 --server-version 0.46.0 --mirror-version 0.46.0
# Run the release-candidate gates: server `npm run test:gate:ci-coverage`,
# `clients/apple/scripts/check-coverage.sh`, and the E2E groups in dev/testing/apple.md.
# After explicit upload approval:
bun scripts/release/apple/testflight.ts --build-number 45
bun scripts/release/apple/testflight.ts sync-internal 45
```

External groups and beta review are never part of the internal upload step:

```bash
bun scripts/release/apple/testflight.ts add-external-groups 45 "Oppi Public Beta" "Pi Discord Beta"
bun scripts/release/apple/testflight.ts submit-beta-review 45
```
