// Loaded before every test file of the Pi Roam plugins, and through NODE_OPTIONS into the Pi Roams and session workers
// they start: `fs.watch` watches nothing there. Each test Roam and each worker opens dozens of watches, and macOS's
// fseventsd, which every program on the Mac shares, slows down under them until other programs stand still.
//
// What a test changes on disk is still seen, since it asks for that itself: `server.apply`, `config.check` and a restart
// read the files again. For what must be noticed without being asked there is `watchReally`.

import { EventEmitter } from "node:events";
import fs from "node:fs";
import { syncBuiltinESMExports } from "node:module";
import { sep } from "node:path";

class Silent extends EventEmitter {
  #closed = false;
  close() {
    if (this.#closed) return;
    this.#closed = true;
    process.nextTick(() => this.emit("close"));
  }
  ref() {
    return this;
  }
  unref() {
    return this;
  }
}

const real = fs.watch as (...args: unknown[]) => fs.FSWatcher;
const watched: string[] = [];
/** From now on this process watches `folder` and what is in it as ever. Not the workers it starts. */
export const watchReally = (folder: string) => void watched.push(folder);

fs.watch = ((...args: unknown[]) => {
  const path = String(args[0]);
  if (watched.some((folder) => path === folder || path.startsWith(folder + sep))) return real(...args);
  // As the real one: what isn't there can't be watched.
  fs.statSync(path);
  return new Silent();
}) as typeof fs.watch;
syncBuiltinESMExports();

const load = `--import=${import.meta.url}`;
if (!process.env.NODE_OPTIONS?.includes(load)) process.env.NODE_OPTIONS = `${process.env.NODE_OPTIONS ?? ""} ${load}`.trim();
