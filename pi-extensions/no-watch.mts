// Loaded before every test file of the Pi Roam plugins, and through NODE_OPTIONS into the Pi Roams and session workers
// they start: `fs.watch` watches nothing there. Each test Roam and each worker opens dozens of watches, and macOS's
// fseventsd, which every program on the Mac shares, slows down under them until other programs stand still.
//
// What a test changes on disk is still seen, since it asks for that itself: `server.apply`, `config.check` and a restart
// read the files again. For what must be noticed without being asked, `changed` says what the system would, at once.

import { EventEmitter } from "node:events";
import fs from "node:fs";
import { syncBuiltinESMExports } from "node:module";
import { sep } from "node:path";

const open = new Set<Silent>();
class Silent extends EventEmitter {
  readonly path: string;
  constructor(path: string) {
    super();
    this.path = path;
    open.add(this);
  }
  close() {
    if (!open.delete(this)) return;
    process.nextTick(() => this.emit("close"));
  }
  ref() {
    return this;
  }
  unref() {
    return this;
  }
}

/**
 * Tells whoever watches `path` or a folder it is in, in this process alone, that something changed there, not what: as the
 * system does when it lost count. Whoever watches looks for itself.
 */
export function changed(path: string): void {
  for (const each of [...open]) if (path === each.path || path.startsWith(each.path.endsWith(sep) ? each.path : each.path + sep)) each.emit("change", "rename", null);
}

fs.watch = ((...args: unknown[]) => {
  const path = String(args[0]);
  // As the real one: what isn't there can't be watched.
  fs.statSync(path);
  const watcher = new Silent(path);
  const listener = args.findLast((each) => typeof each === "function");
  if (listener) watcher.on("change", listener as () => void);
  return watcher;
}) as typeof fs.watch;
syncBuiltinESMExports();

const load = `--import=${import.meta.url}`;
if (!process.env.NODE_OPTIONS?.includes(load)) process.env.NODE_OPTIONS = `${process.env.NODE_OPTIONS ?? ""} ${load}`.trim();
