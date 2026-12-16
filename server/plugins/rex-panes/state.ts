/**
 * Rex pane state and process resources for `rex-panes`: the chat's pane document, the one shared
 * Rex monitor (retired on plugin reload), and the plugin's temporary pane folders.
 */
import { chmodSync, mkdtempSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join, resolve, sep } from "node:path";

import { defineDoc } from "oppi/v1";

import type { PanesDocument } from "./pages.js";
import { RexMonitor } from "./status.js";

export const PanesDoc = defineDoc<PanesDocument>({
  kind: "oppi.rex-panes",
  version: 1,
  scope: "conversation",
  history: "latest",
  fork: "initial",
  initial: () => ({ panes: [] }),
  checkpointWhen: () => false,
});

/**
 * Rex's events for every chat's panes. One per server process: a plugin reload loads this module
 * again, and the new copy retires the old monitor on its first use, not when it loads, so a reload
 * Chord rejects leaves the old code a working monitor and any in-flight watches on the old copy
 * keep receiving events until their last listener unsubscribes, then the old monitor stops. Chord
 * gives a facet no close hook, so removing the plugin leaves its children until their panes close
 * or the server exits.
 */
const MONITOR = Symbol.for("oppi.rex-panes.monitor");
const LIVE_MONITORS = Symbol.for("oppi.rex-panes.live-monitors");
const EXIT_HOOK = Symbol.for("oppi.rex-panes.exit-hook");
type SharedMonitor = Pick<RexMonitor, "stop"> & Partial<Pick<RexMonitor, "retire">>;
const shared = globalThis as {
  [MONITOR]?: SharedMonitor;
  [LIVE_MONITORS]?: Set<SharedMonitor>;
  [EXIT_HOOK]?: true;
};
const ownMonitor = new RexMonitor({
  onStop: () => {
    shared[LIVE_MONITORS]?.delete(ownMonitor);
  },
});
let active = false;

/** This code's monitor, made the process's one on first use. */
export function monitor(): RexMonitor {
  if (active) return ownMonitor;
  active = true;
  const live = (shared[LIVE_MONITORS] ??= new Set<SharedMonitor>());
  const previous = shared[MONITOR];
  if (previous && previous !== ownMonitor) {
    if (typeof previous.retire === "function") previous.retire();
    else previous.stop();
  }
  shared[MONITOR] = ownMonitor;
  live.add(ownMonitor);
  // A child outlives a server that exits: it would wait for its session's next event to notice.
  if (!shared[EXIT_HOOK]) {
    shared[EXIT_HOOK] = true;
    process.once("exit", () => {
      const live = [...(shared[LIVE_MONITORS] ?? [])];
      for (const mon of live) mon.stop();
      const current = shared[MONITOR];
      if (current && !live.includes(current)) current.stop();
    });
  }
  return ownMonitor;
}

/** Returns the shared monitor and registers `doc.rexSession` for empty-session cleanup. */
export function monitorFor(doc?: Pick<PanesDocument, "rexSession"> | null): RexMonitor {
  const mon = monitor();
  if (doc?.rexSession) mon.trackSession(doc.rexSession);
  return mon;
}

const PANE_DIR_PREFIX = "oppi-rex-";

/** Creates a 0700 folder in tmpdir for one pane's brief and sidecar files. */
export function makePaneDir(): string {
  const dir = mkdtempSync(join(tmpdir(), PANE_DIR_PREFIX));
  chmodSync(dir, 0o700);
  return dir;
}

/** True when `path` is unset or currently exists on disk as a directory (Resume needs its folder). */
export function isExistingDir(path: string | undefined): boolean {
  if (!path) return true;
  try {
    return statSync(path).isDirectory();
  } catch {
    return false;
  }
}

/** Removes pane folders owned by this plugin when panes leave the list or launch fails. */
export function cleanupPaneDirs(dirs: readonly (string | undefined)[]): void {
  const root = resolve(tmpdir());
  for (const dir of dirs) {
    if (!dir) continue;
    const resolved = resolve(dir);
    if (!resolved.startsWith(`${root}${sep}`)) continue;
    if (!basename(resolved).startsWith(PANE_DIR_PREFIX)) continue;
    try {
      rmSync(resolved, { recursive: true, force: true });
    } catch {
      // Ignore cleanup failures (already gone, etc.).
    }
  }
}
