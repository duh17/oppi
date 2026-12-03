/**
 * What each pane a chat started is doing, as Rex reports it: one `rex events -s <session> --json`
 * child per Rex session that holds a followed block, shared by every chat, read into a status per
 * block id. A block is followed from when a tool starts it or a chat's view lists it until Rex
 * says it closed; a session's child stops when it holds no followed block.
 *
 * Status is the program's own word (OSC 7501 program status): anything running in a pane can
 * claim any state. It is shown, never acted on.
 */
import type { ChildProcess } from "node:child_process";

import type { ProcessFacts } from "./harness.js";
import { gone, rex, rexEvents } from "./rex.js";

export type ProgramState = "idle" | "working" | "done" | "blocked" | "error";
export type BlockedKind = "permission" | "question" | "auth";
/** One OSC 7501 record: the root one's id is "", a child's `build/test`. */
export type ProgramRecord = { state: ProgramState; kind?: BlockedKind; progress?: number };

export type BlockStatus = {
  /** Rex still has the block; undefined until Rex has been asked. */
  open?: boolean;
  /** The block's child process runs; undefined until known. */
  running?: boolean;
  /** The foreground program's name, as Rex last reported it. */
  program?: string;
  /**
   * A process the block's own child started holds the foreground, such as a command a shell runs;
   * false while the child itself does. Undefined until known.
   */
  busy?: boolean;
  /** The foreground process, then the processes above it, as Rex last reported them. */
  processes?: readonly ProcessFacts[];
  /** The program's own name in its last OSC 7501 report (`effective_app`). */
  app?: string;
  /** The child's exit code, once it exited. */
  exitCode?: number;
  /** The block's program status records, by record id. */
  records: Readonly<Record<string, ProgramRecord>>;
};

const STATES: ReadonlySet<string> = new Set(["idle", "working", "done", "blocked", "error"]);
const KINDS: ReadonlySet<string> = new Set(["permission", "question", "auth"]);
/** How many blocks are asked about at once after a (re)connect. */
const PROBES_AT_ONCE = 4;
/** How many closed blocks keep their last status (and exit code) for the drawer. */
const CLOSED_KEPT = 1024;
/** A child that printed nothing this long after it started, and still runs, is connected. */
const CONNECTED_AFTER_MS = 1_000;
/** Rex's exit code when the session it was asked for does not exist. */
const NOT_FOUND = 3;

/** A record Rex sent, or undefined when its state is not one this plugin knows (ignored). */
function record(value: unknown): ProgramRecord | undefined {
  if (!value || typeof value !== "object") return undefined;
  const { state, kind, progress } = value as Record<string, unknown>;
  if (typeof state !== "string" || !STATES.has(state)) return undefined;
  return {
    state: state as ProgramState,
    ...(state === "blocked" && typeof kind === "string" && KINDS.has(kind)
      ? { kind: kind as BlockedKind }
      : {}),
    ...((state === "working" || state === "blocked") &&
    typeof progress === "number" &&
    Number.isInteger(progress) &&
    progress >= 0 &&
    progress <= 100
      ? { progress }
      : {}),
  };
}

/** A process Rex described, kept to the facts that tell a harness apart. */
function processFacts(value: unknown): ProcessFacts | undefined {
  if (!value || typeof value !== "object") return undefined;
  const out: ProcessFacts = {};
  for (const key of ["name", "path", "invoked_path", "argv0", "script"] as const) {
    const field = (value as Record<string, unknown>)[key];
    if (typeof field === "string") out[key] = field;
  }
  return out;
}

/** `foreground`, its `ancestors`, then the terminal's own program: the processes worth matching. */
function chain(...groups: unknown[]): ProcessFacts[] {
  return groups
    .flatMap((group) => (Array.isArray(group) ? group : [group]))
    .map(processFacts)
    .filter((process): process is ProcessFacts => process !== undefined);
}

/** The `app` a status record names, as Rex resolved it from the record or its parents. */
function appOf(value: unknown): string | undefined {
  if (!value || typeof value !== "object") return undefined;
  const { effective_app: effective, app } = value as Record<string, unknown>;
  return typeof effective === "string" && effective
    ? effective
    : typeof app === "string" && app
      ? app
      : undefined;
}

function records(list: unknown): Record<string, ProgramRecord> {
  const out: Record<string, ProgramRecord> = {};
  if (!Array.isArray(list)) return out;
  for (const entry of list) {
    const parsed = record(entry);
    const id = (entry as { id?: unknown }).id;
    if (parsed) out[typeof id === "string" ? id : ""] = parsed;
  }
  return out;
}

/** Which of a block's records speaks for it: the one most worth a person's look. */
const PRIORITY: Record<ProgramState, number> = {
  blocked: 4,
  error: 3,
  working: 2,
  done: 1,
  idle: 0,
};

/** The record that speaks for a block; undefined when its program reports no status. */
export function headline(status: BlockStatus): ProgramRecord | undefined {
  let best: ProgramRecord | undefined;
  for (const value of Object.values(status.records)) {
    if (!best || PRIORITY[value.state] > PRIORITY[best.state]) best = value;
  }
  return best;
}

/** `records` without `ids` and every record beneath them. */
function removed(
  current: Readonly<Record<string, ProgramRecord>>,
  ids: string[],
): Record<string, ProgramRecord> {
  const out: Record<string, ProgramRecord> = {};
  for (const [id, value] of Object.entries(current)) {
    if (!ids.some((gone) => id === gone || id.startsWith(`${gone}/`))) out[id] = value;
  }
  return out;
}

type Stream = {
  session: string;
  child?: ChildProcess;
  /** The child is connected: it printed an event, or has run a moment without failing. */
  live: boolean;
  /** Restarts since the child last connected; the next waits longer for each. */
  attempt: number;
  timer?: ReturnType<typeof setTimeout>;
};

export type MonitorOptions = {
  /** The first restart's wait; each next one doubles it, up to `maxBackoffMs`. */
  backoffMs?: number;
  maxBackoffMs?: number;
};

export class RexMonitor {
  readonly #statuses = new Map<string, BlockStatus>();
  /** Followed blocks, each to the Rex session that holds it. */
  readonly #followed = new Map<string, string>();
  readonly #streams = new Map<string, Stream>();
  readonly #listeners = new Set<(block: string) => void>();
  /** Events seen per block: a probe that saw one arrive meanwhile keeps the newer event's word. */
  readonly #seen = new Map<string, number>();
  readonly #closed: string[] = [];
  readonly #queued = new Set<string>();
  #probing = 0;
  #stopped = false;
  readonly #backoffMs: number;
  readonly #maxBackoffMs: number;

  constructor(options: MonitorOptions = {}) {
    this.#backoffMs = options.backoffMs ?? 1_000;
    this.#maxBackoffMs = options.maxBackoffMs ?? 30_000;
  }

  /**
   * Follows `block`, which Rex session `session` held when it was recorded. Does nothing for a
   * block followed already or known closed.
   */
  follow(session: string, block: string): void {
    if (this.#stopped || this.#followed.has(block)) return;
    if (this.#statuses.get(block)?.open === false) return;
    this.#followed.set(block, session);
    if (!this.#statuses.has(block)) this.#statuses.set(block, { records: {} });
    const stream = this.#streams.get(session) ?? this.#start(session);
    if (stream.live) this.#probe(block);
  }

  /**
   * What `block` is doing; undefined while Rex cannot be asked about it (not connected yet, or
   * Rex is not answering). A closed block keeps its last status.
   */
  status(block: string): BlockStatus | undefined {
    const status = this.#statuses.get(block);
    if (!status || status.open === false) return status;
    const session = this.#followed.get(block);
    return session !== undefined && this.#streams.get(session)?.live ? status : undefined;
  }

  /** The Rex session that holds `block` now, when followed: a person may move its tab. */
  sessionOf(block: string): string | undefined {
    return this.#followed.get(block);
  }

  /** Calls `listener` with each block whose status changed. Returns its stop. */
  subscribe(listener: (block: string) => void): () => void {
    this.#listeners.add(listener);
    return () => this.#listeners.delete(listener);
  }

  /** Ends every child and timer; a stopped monitor follows nothing again. */
  stop(): void {
    this.#stopped = true;
    for (const session of [...this.#streams.keys()]) this.#release(session);
    this.#followed.clear();
    this.#listeners.clear();
  }

  // ─── Streams ──────────────────────────────────────────────────────────────────────────────────

  #start(session: string): Stream {
    const stream: Stream = { session, live: false, attempt: 0 };
    this.#streams.set(session, stream);
    this.#spawn(stream);
    return stream;
  }

  #spawn(stream: Stream): void {
    let child: ChildProcess;
    try {
      child = rexEvents(stream.session);
    } catch {
      // No `rex` at all: try again later, in case Rex gets installed.
      this.#ended(stream);
      return;
    }
    stream.child = child;
    // Its stdin stays open, and empty, while it should run: its end stops `rex events`.
    child.stdin?.on("error", () => undefined);
    const current = (): boolean =>
      this.#streams.get(stream.session) === stream && stream.child === child;
    const connected = (): void => {
      if (!current() || stream.live) return;
      clearTimeout(stream.timer);
      stream.live = true;
      // Events missed before (or between) connections: ask Rex about each followed block.
      for (const block of this.#blocksOf(stream.session)) this.#probe(block);
    };
    // Only an event proves the connection: a child that dies after the quiet start still backs off.
    stream.timer = setTimeout(connected, CONNECTED_AFTER_MS);
    stream.timer.unref?.();
    let buffered = "";
    child.stdout?.setEncoding("utf8").on("data", (chunk: string) => {
      if (!current()) return;
      buffered += chunk;
      let newline = buffered.indexOf("\n");
      while (newline >= 0) {
        const line = buffered.slice(0, newline).trim();
        buffered = buffered.slice(newline + 1);
        if (line) {
          connected();
          stream.attempt = 0;
          this.#event(line);
        }
        newline = buffered.indexOf("\n");
      }
    });
    child.stderr?.resume();
    let ended = false;
    const end = (code?: number | null): void => {
      if (ended) return;
      ended = true;
      // Ends its stdin watcher, which outlives it otherwise.
      child.stdin?.destroy();
      if (current()) this.#ended(stream, code === NOT_FOUND);
    };
    child.once("error", () => end());
    child.once("close", (code) => end(code));
  }

  /**
   * The child died: show its blocks as unknown and start it again later. When it had connected,
   * or Rex no longer has the session, ask Rex about each block first: they may have closed or
   * moved to another session. A Rex that is not running is not asked again on every retry.
   */
  #ended(stream: Stream, sessionGone = false): void {
    clearTimeout(stream.timer);
    stream.child = undefined;
    const wasLive = stream.live;
    stream.live = false;
    const blocks = this.#blocksOf(stream.session);
    if (wasLive) for (const block of blocks) this.#emit(block);
    if (wasLive || sessionGone) for (const block of blocks) this.#probe(block);
    this.#restartLater(stream);
  }

  #restartLater(stream: Stream): void {
    if (this.#stopped || this.#streams.get(stream.session) !== stream) return;
    if (this.#blocksOf(stream.session).length === 0) {
      this.#release(stream.session);
      return;
    }
    const wait = Math.min(this.#backoffMs * 2 ** stream.attempt, this.#maxBackoffMs);
    stream.attempt += 1;
    stream.timer = setTimeout(() => {
      if (this.#streams.get(stream.session) !== stream || stream.child) return;
      if (this.#blocksOf(stream.session).length === 0) this.#release(stream.session);
      else this.#spawn(stream);
    }, wait);
    stream.timer.unref?.();
  }

  /** Stops following Rex session `session`: no followed block is in it. */
  #release(session: string): void {
    const stream = this.#streams.get(session);
    if (!stream) return;
    this.#streams.delete(session);
    clearTimeout(stream.timer);
    stream.child?.stdin?.destroy();
    stream.child?.kill();
    stream.child = undefined;
  }

  #blocksOf(session: string): string[] {
    return [...this.#followed].filter(([, held]) => held === session).map(([block]) => block);
  }

  // ─── Events ───────────────────────────────────────────────────────────────────────────────────

  /** One line of `rex events --json`. Unknown event types and values are ignored. */
  #event(line: string): void {
    let message: unknown;
    try {
      message = JSON.parse(line);
    } catch {
      return;
    }
    const outer = message as { type?: unknown; payload?: { event?: unknown } };
    if (outer.type !== "session_event") return;
    const event = outer.payload?.event as { type?: unknown; payload?: unknown } | undefined;
    if (!event || typeof event.payload !== "object" || event.payload === null) return;
    const payload = event.payload as Record<string, unknown>;
    const block = typeof payload.block_id === "string" ? payload.block_id : undefined;
    if (!block || !this.#followed.has(block)) return;
    if (event.type === "block_closed") {
      // Closed in this session: ended, or its tab moved to another session. Rex tells which.
      this.#probe(block);
      return;
    }
    if (event.type !== "block_event") return;
    const data = (payload.payload ?? {}) as Record<string, unknown>;
    const current = this.#statuses.get(block) ?? { records: {} };
    let next: BlockStatus | undefined;
    switch (payload.name) {
      case "program_status_changed": {
        const changed = record(data.record);
        if (!changed) return;
        const id = typeof data.id === "string" ? data.id : "";
        const app = appOf(data.record);
        next = {
          ...current,
          open: true,
          ...(app ? { app } : {}),
          records: { ...current.records, [id]: changed },
        };
        break;
      }
      case "program_status_removed": {
        const ids = Array.isArray(data.ids) ? data.ids.filter((id) => typeof id === "string") : [];
        next = { ...current, records: removed(current.records, ids) };
        break;
      }
      case "child_exited": {
        // The terminal drops working and blocked records when its process exits (OSC 7501).
        const kept = Object.entries(current.records).filter(
          ([, value]) => value.state !== "working" && value.state !== "blocked",
        );
        next = {
          ...current,
          running: false,
          records: Object.fromEntries(kept),
          ...(typeof data.exit_code === "number" ? { exitCode: data.exit_code } : {}),
        };
        break;
      }
      case "process_changed": {
        const name = (data.foreground as { name?: unknown } | null | undefined)?.name;
        if (typeof name !== "string") return;
        // Rex lists the foreground's ancestors only when it is not the block's own child.
        const busy = Array.isArray(data.ancestors) && data.ancestors.length > 0;
        const processes = chain(data.foreground, data.ancestors);
        if (
          current.running === true &&
          current.program === name &&
          current.busy === busy &&
          JSON.stringify(current.processes) === JSON.stringify(processes)
        ) {
          return;
        }
        next = { ...current, open: true, running: true, program: name, busy, processes };
        break;
      }
      default:
        return;
    }
    this.#seen.set(block, (this.#seen.get(block) ?? 0) + 1);
    this.#statuses.set(block, next);
    this.#emit(block);
  }

  #close(block: string): void {
    const session = this.#followed.get(block);
    this.#followed.delete(block);
    this.#seen.delete(block);
    const current = this.#statuses.get(block) ?? { records: {} };
    this.#statuses.set(block, { ...current, open: false, running: false });
    this.#closed.push(block);
    while (this.#closed.length > CLOSED_KEPT) this.#statuses.delete(this.#closed.shift() ?? "");
    if (session !== undefined && this.#blocksOf(session).length === 0) this.#release(session);
    this.#emit(block);
  }

  #emit(block: string): void {
    for (const listener of this.#listeners) listener(block);
  }

  // ─── Probes ───────────────────────────────────────────────────────────────────────────────────

  /** Asks Rex once what `block` is doing now: after a (re)connect, or when its stream ended. */
  #probe(block: string): void {
    this.#queued.add(block);
    this.#drain();
  }

  #drain(): void {
    while (this.#probing < PROBES_AT_ONCE && this.#queued.size > 0) {
      const block = this.#queued.values().next().value as string;
      this.#queued.delete(block);
      this.#probing += 1;
      void this.#ask(block)
        .catch(() => undefined)
        .finally(() => {
          this.#probing -= 1;
          this.#drain();
        });
    }
  }

  async #ask(block: string): Promise<void> {
    if (this.#stopped || !this.#followed.has(block)) return;
    const seen = this.#seen.get(block) ?? 0;
    const [inspected, process, program] = await Promise.all([
      rex(["block", "inspect", block, "--json"]),
      rex(["block", "call", "-b", block, "process"]),
      rex(["block", "call", "-b", block, "program_status"]),
    ]);
    if (this.#stopped || !this.#followed.has(block)) return;
    if (gone(inspected)) {
      this.#close(block);
      return;
    }
    if (inspected.code !== 0) return;
    const json = <T>(text: string): T | undefined => {
      try {
        return JSON.parse(text) as T;
      } catch {
        return undefined;
      }
    };
    const holder = json<{ session_id?: string }>(inspected.stdout)?.session_id;
    const before = this.#followed.get(block);
    if (holder && before !== undefined && holder !== before) {
      // Its tab moved to another Rex session: follow that one's events instead.
      this.#followed.set(block, holder);
      if (!this.#streams.has(holder)) this.#start(holder);
      if (this.#blocksOf(before).length === 0) this.#release(before);
    }
    const current = this.#statuses.get(block) ?? { records: {} };
    // An event that arrived while Rex was asked is newer than the answer.
    if ((this.#seen.get(block) ?? 0) !== seen) {
      if (current.open !== true) this.#statuses.set(block, { ...current, open: true });
      this.#emit(block);
      return;
    }
    const facts =
      process.code === 0
        ? json<{
            child?: { name?: string; pid?: number } | null;
            foreground?: { name?: string; pid?: number } | null;
            ancestors?: unknown;
            last_exit?: { exit_code?: number } | null;
          }>(process.stdout)
        : undefined;
    const status = program.code === 0 ? json<{ records?: unknown }>(program.stdout) : undefined;
    const name = facts?.foreground?.name ?? facts?.child?.name;
    const processes = facts
      ? chain(facts.foreground, facts.ancestors, facts.child)
      : (current.processes ?? []);
    const app = Array.isArray(status?.records)
      ? status.records.map(appOf).find(Boolean)
      : current.app;
    const exitCode = facts?.last_exit?.exit_code;
    const busy =
      facts?.child && facts.foreground ? facts.foreground.pid !== facts.child.pid : undefined;
    this.#statuses.set(block, {
      open: true,
      ...(facts ? { running: Boolean(facts.child) } : { running: current.running }),
      ...(busy !== undefined ? { busy } : {}),
      ...(name ? { program: name } : current.program ? { program: current.program } : {}),
      // A program that exited leaves no process: the pane keeps the one it last ran.
      ...(processes.length > 0
        ? { processes }
        : current.processes
          ? { processes: current.processes }
          : {}),
      ...(app ? { app } : current.app ? { app: current.app } : {}),
      ...(typeof exitCode === "number"
        ? { exitCode }
        : current.exitCode !== undefined
          ? { exitCode: current.exitCode }
          : {}),
      records: status ? records(status.records) : current.records,
    });
    this.#emit(block);
  }
}
