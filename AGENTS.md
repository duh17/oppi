# Oppi - Agent Guide

Oppi brings [Pi](https://github.com/earendil-works/pi) coding sessions to iPhone, iPad, and Mac through a server you run yourself.

## Rules

- Avoid unrequested compatibility layers. Explain breaking impacts and confirm surprises outside the agreed scope.
- Use a small function or local type instead of a new layer. Keep important context in comments next to the code.
- Architecture boundaries: `dev/architecture.md`, with server/client details in `dev/architecture-server.md` and `dev/architecture-client.md`. Consult the affected boundary; `server/scripts/check-architecture-boundaries.ts` (`--scope server|ios|relay`) and ESLint enforce it.
- UI framework: every iOS view and all iOS structure is UIKit. SwiftUI remains only where Apple requires it (Swift Charts, RealityKit's `RealityView`, widgets and Live Activities, TipKit), in the files `scripts/uikit-structure-guard.ts` allow-lists. See `dev/architecture-client.md` "UIKit and SwiftUI ownership".
- Mac is the Catalyst build of `Oppi` (in progress; see the Catalyst plan). There is no separate Mac app. Shared code that iOS uses, and that Mac may use later, belongs in `OppiCore`.
- Protocol changes follow the "Protocol boundary" checklist in `dev/architecture-server.md`: keep affected server types, Apple models, snapshots, and tests on both sides aligned. Ordinary tests must not rewrite tracked fixtures; regenerate deliberately.
- Generic extension UI must work for every extension. Read display behavior from protocol metadata; never branch on specific tool, extension, status, widget, or display names.
- iOS agent-facing controls keep native accessibility semantics: stable scoped identifiers, the same owner action for touch and accessibility activation, and reset semantics on reuse. See `dev/testing/ios-accessibility-testability.md`.
- `dev/` docs record owners, boundaries, invariants, entry points, and test commands and gotchas, never feature behaviour, flows, or slice history (those go in comments at the owner and in tests). Standard: `dev/README.md`; after editing `dev/`, run `bun scripts/dev-docs-guard.ts`, which enforces word and paragraph budgets.
- Keep agentic-loop evidence inspectable: claims, continuation decisions, blockers, and their reasons. Do not hide or over-truncate that output.
- Store files by purpose:
  - `.internal/` lasting private work (reports, research, diagrams)
  - `.pi/` session state, todos, attachments, prompts, worktrees, temporary caches
  - `docs/` public documentation (daily use and extension authoring only)
  - `dev/` contributor architecture, leftover transport notes, telemetry, testing docs

## Build and Test Rules

- Build, test, and validation guides are the `oppi-dev` skill. A worktree does not list it; read `.pi/skills/oppi-dev/SKILL.md` in the main checkout, the first entry of `git worktree list`.
- Charts in Markdown are ` ```vega-lite ` blocks: read `dev/vega-lite-views.md` before writing one, and check it with `bun scripts/vega-lite/check-view.ts`.
- `Oppi.xcodeproj` is generated and untracked. Edit `project.yml`, put plist keys under `info.properties`, and run `clients/apple/scripts/generate-project.sh` (pinned xcodegen; it also copies in the tracked `Package.resolved`).
- Use `dev/testing/README.md` for commands, schemes, and Swift Testing filters. Run the smallest documented check that proves the change; record video only for UI appearance, animation, or interaction.
- Simulators are shared by every session on the machine: build, test, and capture through `clients/apple/scripts/sim-pool.sh`. Bare `xcodebuild` needs a unique `-derivedDataPath`. Preserve the runner's summary and log paths. On failure or a stall, inspect the log and active build processes before retrying.
- "iPad" means the iPad mini; larger iPads come with the Catalyst build. UI proof uses the sim-pool profiles the change affects (`iphone`, `ipad`, `duo`).
- Save review screenshots and recordings under `.pi/review/<branch-or-stage>/` in the main checkout, because landing deletes the worktree.
