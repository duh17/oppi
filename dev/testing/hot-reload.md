# Swift hot reload (simulator, agents)

`clients/apple/scripts/hot-reload.ts` loads one saved Swift file into the running Debug app on a pool simulator in 1-2 s and keeps the screen's state. Use it to look at an edit fast; it is never proof. Final proof is a normal `sim-pool.sh` build and run.

## When to use it

- Use it for method bodies: colors, text, cell `configure`, `updateProperties`, view-model logic, and SwiftUI `body` values whose view types stay the same (no Oppi file with a `body` passes the checks today). A layout constant reloads as a computed `static var inset: CGFloat { 16 }`, not as a `static let`, and shows only where code that runs again reads it: set a constraint's `constant` in `apply` or `configure`, not only where `init` builds the constraint. A cache a file must store (`private static var cache`) goes in a file of its own, so the file you polish holds no stored static.
- Rebuild instead for a new file; a stored property, static or global; an enum case, signature or protocol requirement; adding, removing or renaming a non-`private` declaration, overloads and protocol witnesses included; async, launch or `init` code; assets, packages, `project.yml`. About 950 of the app's 1,400 Swift files always refuse (private or local types, stored statics, async functions, generic classes, `UIHostingController` subclasses); the refusal says so.
- One hot-reload session per Oppi session: `launch` claims your session's iPhone simulator, and a second checkout's `launch` on that simulator is refused.

```bash
cd clients/apple
bun scripts/hot-reload.ts build                  # own DerivedData; cold the first time, then incremental
bun scripts/hot-reload.ts launch [--screen NAME] [--env KEY=VALUE]
bun scripts/hot-reload.ts wait Oppi/Path/File.swift [--timeout 60]   # after each save
bun scripts/hot-reload.ts stop                   # always: stops app and watcher, releases the claim
```

`wait` exits 0 when the new code of that save is in place; 1 on a compile error (`file:line:col: error:`), a refusal, or an app that exited (it names `.build/hot-reload/app.log` and the crash report); 2 on a timeout or no session. Each compile and load is one line in `.build/hot-reload/events.jsonl`; `launch` empties it, so copy it first to keep a launch's record.

## Refusals

A refusal patches nothing; the pill on the simulator and `wait` give the reason. Rebuild and relaunch unless the row says otherwise. The first four rows come from the watcher's object-file check and fail like a compile error: a fixed save reloads, and until then other files' saves are refused as stale. The check reads the whole file, not your edit, so undoing the edit does not clear a private-type or stored-static refusal. The rest, but the last, taint the launch: every later save is refused until `build` and `launch` run again.

| Reason | Cause |
| --- | --- |
| the build's object for this file is newer than the running app | a `build` failed or stopped after compiling this file; rebuild and relaunch |
| interface changed (added: …; removed: …) | a non-`private` declaration, override or overload was added, removed or renamed; make a new helper `private` instead |
| private or local types would get a second copy | the file has a `private`, `fileprivate` or function-local type |
| static or global stored values keep the value they had at launch | a stored `static` or global; a computed one reloads |
| `Type`: the runtime builds this class's vtable; a generic subclass copied its vtable | a generic class, a `UIHostingController<…>` subclass, or an app superclass of a generic class (the engine's start event names these) |
| `Type`: stored properties, enum cases, `` `x` changed its type ``, methods or requirements, class layout, size | shape change |
| the `some` result type of `X.body` changed | a SwiftUI edit that adds, removes or swaps a view or modifier |
| async functions do not reload | an async function |
| N other sources changed since the build and did not reload | another file differs from the app's build (a failed edit, `git pull`, a branch switch); `launch` refuses this up front |
| a hot-reload build finished after this launch | relaunch |
| not compiled into the app's hot-reload build | a new file, or one only an extension compiles |

A compile error is not a refusal: fix the file and save again.

## What "reloaded" means

The new code is loaded and the app's call slots, vtables, witness tables and ObjC methods point at it; it does not mean the code ran. Closures already handed out (timers, `UIAction`s, `Task`s), `init` bodies of live objects and launch code stay old until recreated. After a load the engine reruns UIKit update and layout passes, reconfigures visible list rows, and makes every SwiftUI view on screen reevaluate its `body`. A struct, enum or protocol the file defines becomes a second type to the new code, so its `as?`, `is` and `AnyHashable` equality against the app's values and conformances can fail; `wait` lists these types.

## Cost

- `clients/apple/.build/hot-reload/dd` takes about 3.4 GB, with the compilation cache off: the first `build` of a worktree is a cold build, later ones are incremental. Nothing trims it; delete `.build/hot-reload` when done in a long-lived worktree.
- Each reload runs `swift-frontend` for 0.6-2 s. Reload dylibs are never unloaded, so memory grows until the next launch.
- The hot-reload settings (`-Xlinker -interposable`, frontend command lines) are on the `xcodebuild` command line only: no normal Debug, beta or Release build contains the engine.
