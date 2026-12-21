# Oppi

Oppi runs Pi coding sessions on your own computer and brings them to iPhone, iPad, and Mac.

## What We Value

- **Capability, not workflow.** Give users small, composable primitives they can inspect, copy, and customize. Have opinions about composability, not about how people should work.
- **Generic client.** Drive the iOS and Mac app from server protocol metadata, so a server change works without a new app build. Never branch on a specific tool, plugin, or extension name.
- **No interest in user data.** Oppi's makers never collect what users do. Code and keys live on the user's own server, and every outside service is one the user picks and can replace with their own. Show what was sent, run, and decided.
- **The user decides.** Users choose how and when they are notified, which models and services they use, and how they work; Oppi supplies the options, not the policy.
- **Real security, not theater.** Keep auth, pairing, sandbox VMs, and permission changes hard to bypass. Skip hoops that add friction without isolation, such as file-path blocklists in a host session that already has `bash`.
- **Keep capability; drop what is superseded.** Remove code only when another capability covers it, and add no compatibility layer nobody asked for. Never trim a capability because the maintainers use it rarely: Oppi is built for more uses than ours.

## Repo Basics

- **Architecture and protocol:** `dev/architecture.md`. Keep server types, Apple models, and protocol fixtures in sync; regenerate fixtures deliberately, never rewrite them in ordinary tests.
- **Apple app:** UIKit on iOS; SwiftUI only where Apple requires it (Charts, `RealityView`, widgets, Live Activities, TipKit). The Mac app is Catalyst; shared code goes in `OppiCore`. Keep accessibility identifiers stable and scoped (`dev/testing/ios-accessibility-testability.md`).
- **Xcode and simulators:** `Oppi.xcodeproj` is generated: edit `project.yml` and run `clients/apple/scripts/generate-project.sh`. Run simulator builds and tests through `clients/apple/scripts/sim-pool.sh`; a bare `xcodebuild` needs its own `-derivedDataPath` (`dev/testing/README.md`).
- **Build, test and release:** `dev/testing/README.md` (which check covers which change, the pre-push gate) and `scripts/release/README.md` (release cuts).
- **Layout:** `.internal/` holds lasting private work; `.pi/` holds session state, worktrees and temporary caches.
- **Docs:** `docs/` is for users. `dev/` records owners, boundaries, invariants, and commands (`dev/README.md`); run `bun scripts/dev-docs-guard.ts` after editing it. Charts in Markdown are ` ```vega-lite ` blocks (`dev/vega-lite-views.md`).
- **This iPhone is frozen:** the on-device runtime (`clients/apple/Oppi/Core/DeviceHost`, `PiDeviceKit`) keeps its current features behind the Run Agents on This iPhone experiment. Fix bugs there; port no new server features or routes. `OppiTests/DeviceHost/DeviceHostRouteSurfaceTests` pins its routes. Phone tools that servers call through the phone's MCP server are not frozen.
