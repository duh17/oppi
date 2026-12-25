// Asks the process that reads Pi Roam's files, one read at a time for searches, one for chats and one for what other
// plugins read, so that a slow search holds up nobody who reads, and a plugin nobody at all. A process of its own, not a
// thread: SQLite can't be stopped in a thread, and two readers of a file in one process share what SQLite knows of it, so
// that ours could leave Pi Roam's own index unwritable. It starts with the first question, ends a while after the last, and
// is killed when a read takes too long or the plugin ends.

import { type ChildProcess, spawn } from "node:child_process";
import { awaitWithContext, type Context, reportError, sleep } from "@earendil-works/pi-roam/v1";
import { child as code } from "../core/child.js";
import type { Told } from "./child.ts";
import { CLOSING, type Reads } from "./files.ts";

/** Said to the person when a file of an archived chat can't be read: it still comes back by Restore. */
export const CANT_READ = "This archived chat can't be read here right now. Restore it to read it.";
/** What Pi Roam keeps can't be read: its file is missing, in use or of another shape. */
export class CantRead extends Error {}
/** One read took too long or its process died; the next may do. */
export class ReadFailed extends Error {}

/** How long a read may take, the start of its process included: the app waits 15 seconds. */
const LONGEST_MS = 10_000;
/** How long a file that Pi Roam is closing is asked for again, and how often. One it left so when it crashed stays so. */
const CLOSING_MS = 3_000;
const AGAIN_MS = 50;
/** How long a process stays after its last read. */
const IDLE_MS = 3 * 60_000;

/** One process, and the question it was asked last. */
class Child {
  readonly #process: ChildProcess;
  #asked: { readonly id: number; readonly answer: (told: Told) => void } | undefined;
  ended = false;

  constructor() {
    this.#process = spawn(process.execPath, ["--disable-warning=ExperimentalWarning", "--eval", code], { cwd: "/", env: {}, stdio: ["ignore", "ignore", "ignore", "ipc"], serialization: "advanced" });
    this.#process.unref();
    this.#process.channel?.unref();
    this.#process.on("message", (told: Told) => this.#tell(told.id, told));
    this.#process.on("error", (error) => this.end(error.name));
    this.#process.on("exit", () => this.end("the process ended"));
  }

  /** An answer counts for its own question alone. */
  #tell(id: number, told: Told): void {
    if (this.#asked?.id !== id) return;
    const { answer } = this.#asked;
    this.#asked = undefined;
    answer(told);
  }

  ask(id: number, question: { dataDir: string; read: string; args: unknown }, ms: number): Promise<Told> {
    return new Promise((answer) => {
      const limit = setTimeout(() => this.end("it took too long"), ms);
      this.#asked = {
        id,
        answer: (told) => {
          clearTimeout(limit);
          answer(told);
        },
      };
      // What goes wrong here also ends the process, which answers.
      this.#process.send({ id, ...question }, (error) => error && this.end(error.name));
    });
  }

  /** Kills it: SQLite hears nothing else in the middle of a read. The question open then fails, and no other. */
  end(failed: string): void {
    this.ended = true;
    this.#process.kill("SIGKILL");
    if (this.#asked) this.#tell(this.#asked.id, { id: this.#asked.id, failed });
  }
}

class Line {
  readonly #dataDir: string;
  readonly #longest: number;
  readonly #stops: boolean;
  #child: Child | undefined;
  #turn: Promise<unknown> = Promise.resolve();
  #idle: NodeJS.Timeout | undefined;
  #ids = 0;
  #closed = false;

  /** `stops`: a read whose asker is gone is ended, with its process. */
  constructor(dataDir: string, longest: number, stops = false) {
    this.#stops = stops;
    this.#dataDir = dataDir;
    this.#longest = longest;
  }

  /** What `read` answers. One whose asker is gone before its turn never runs. */
  ask<K extends keyof Reads>(read: K, args: Parameters<Reads[K]>[0], context: Context): Promise<ReturnType<Reads[K]>> {
    const mine = this.#turn.then(async () => {
      let told = await this.#once(read, args, context);
      for (const until = performance.now() + CLOSING_MS; told.unreadable === CLOSING && performance.now() < until; ) {
        await sleep(AGAIN_MS, context);
        told = await this.#once(read, args, context);
      }
      const { value, unreadable, failed } = told;
      if (failed !== undefined) throw new ReadFailed("This archived chat couldn't be read. Try again.", { cause: failed });
      if (unreadable === undefined) return value as ReturnType<Reads[K]>;
      report(read, unreadable, context);
      throw new CantRead(CANT_READ);
    });
    this.#turn = mine.catch(() => {});
    return awaitWithContext(mine, context);
  }

  async #once(read: keyof Reads, args: unknown, context: Context): Promise<Told> {
    context.abortSignal?.throwIfAborted();
    if (this.#closed) throw new CantRead(CANT_READ);
    clearTimeout(this.#idle);
    if (this.#child === undefined || this.#child.ended) this.#child = new Child();
    const child = this.#child;
    const stop = () => child.end("nobody waits for it");
    if (this.#stops) context.abortSignal?.addEventListener("abort", stop);
    const told = await child.ask((this.#ids += 1), { dataDir: this.#dataDir, read, args }, this.#longest);
    context.abortSignal?.removeEventListener("abort", stop);
    this.#idle = setTimeout(() => child.end("idle"), IDLE_MS).unref();
    return told;
  }

  close(): void {
    this.#closed = true;
    clearTimeout(this.#idle);
    this.#child?.end("closed");
  }
}

/** A file of another shape is an update of Pi Roam's this plugin doesn't know: told once, not at each search. */
const reported = new Set<string>();
function report(read: string, why: string, context: Context): void {
  if (why !== "another shape" || reported.has(read)) return;
  reported.add(read);
  reportError("oppi.mobile: archived chats", new Error(`Pi Roam keeps its files in another way than this plugin knows (${read}): archived chats can't be read`), context);
}

let lines: { readonly search: Line; readonly chats: Line; readonly others: Line } | undefined;
/** Reads the Pi whose data is in `dataDir`, until what it answers is called. */
export function openReader(dataDir: string, longest = LONGEST_MS): () => void {
  const mine = { search: new Line(dataDir, longest), chats: new Line(dataDir, longest), others: new Line(dataDir, longest, true) };
  lines = mine;
  return () => {
    if (lines === mine) lines = undefined;
    mine.search.close();
    mine.chats.close();
    mine.others.close();
  };
}
/** Asks for `read`. Whoever calls has asked Pi Roam first whether the person may read it (`rights.ts`). */
export function ask<K extends keyof Reads>(read: K, args: Parameters<Reads[K]>[0], context: Context): Promise<ReturnType<Reads[K]>> {
  if (lines === undefined) return Promise.reject(new CantRead(CANT_READ));
  return (read === "search" ? lines.search : lines.chats).ask(read, args, context);
}
/** The same for another plugin (`chats/`): any chat's file, an open one's too, one read at a time beside the phone's. */
export function askLate<K extends keyof Reads>(read: K, args: Parameters<Reads[K]>[0], context: Context): Promise<ReturnType<Reads[K]>> {
  return lines === undefined ? Promise.reject(new CantRead(CANT_READ)) : lines.others.ask(read, args, context);
}
