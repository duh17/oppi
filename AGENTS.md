# Oppi - Agent Guide

Oppi brings [Pi](https://github.com/earendil-works/pi) coding sessions to iPhone, iPad, and Mac through a self-hosted server.

## Project Invariants

- **Architecture boundaries:** `dev/architecture.md` (`dev/architecture-server.md`, `dev/architecture-client.md`), enforced by `server/scripts/check-architecture-boundaries.ts` and ESLint.
- **UI framework:** Every iOS view and structure is UIKit. SwiftUI is allowed only where Apple requires it (Charts, `RealityView`, widgets/Live Activities, TipKit), enforced by `scripts/uikit-structure-guard.ts`.
- **Mac = Catalyst:** There is no separate Mac app; shared iOS/Mac code belongs in `OppiCore`.
- **Protocol boundary:** Keep server types, Apple models, snapshots, and tests aligned (`dev/architecture-server.md`). Never rewrite tracked fixtures in ordinary tests; regenerate deliberately.
- **Generic extension UI:** Drive display behavior from protocol metadata; never branch on specific tool, extension, status, widget, or display names.
- **iOS accessibility:** Keep stable scoped accessibility identifiers, shared touch/accessibility actions, and reuse resets (`dev/testing/ios-accessibility-testability.md`).
- **`dev/` docs:** Record owners, boundaries, invariants, entry points, and test commands — not feature flows or slice history (`dev/README.md`, checked by `bun scripts/dev-docs-guard.ts`).
- **Directory layout:** `.internal/` lasting private work · `.pi/` session state, worktrees, temporary caches · `docs/` public docs · `dev/` contributor architecture and testing docs.

## Build & Test

- **Build/test/release guides:** `oppi-dev` skill (from a worktree, read `.pi/skills/oppi-dev/SKILL.md` in the main checkout, the first entry of `git worktree list`).
- **`Oppi.xcodeproj` is generated:** Edit `project.yml` (plist keys under `info.properties`) and run `clients/apple/scripts/generate-project.sh`.
- **Simulators are shared:** Run Apple builds/tests through `clients/apple/scripts/sim-pool.sh` (bare `xcodebuild` needs a unique `-derivedDataPath`). See `dev/testing/README.md`.
- **iPad & media:** "iPad" means iPad mini (`iphone`, `ipad`, `duo` profiles); record video only for UI/animation/interaction changes. Save review media under `.pi/review/<branch-or-stage>/` in the main checkout (landing deletes worktrees).
