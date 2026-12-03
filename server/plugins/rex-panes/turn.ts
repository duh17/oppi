/**
 * Typing into a pane, and one turn of its program for `rex_send` with `wait: true`: type the text,
 * wait until the program stops working, and return how it ended and what it printed meanwhile.
 *
 * The end comes from the monitor's events (`status.ts`), never from asking Rex on a timer:
 *
 * - A program that reports OSC 7501 status ends its turn when its status changes after the send
 *   to done, blocked (needs you) or error, or to idle once it worked. The status it showed before
 *   the send ends nothing: a "done" left from its last turn is not this one's.
 * - A program that reports none, such as a shell, ends its turn once its own process has held the
 *   foreground, with nothing about the pane changing, for a quiet moment (`QUIET_MS`): a command
 *   it ran has returned. Rex sends no event for output, so this is quiet of processes and status,
 *   not of output: a shell loop of builtins that prints for longer is cut short.
 * - Either ends when its process exits or its pane closes, or at the timeout. Cancelling the call
 *   stops the wait; the program keeps running.
 */
import { failure, gone, rex } from "./rex.js";
import {
  headline,
  type BlockedKind,
  type BlockStatus,
  type ProgramState,
  type RexMonitor,
} from "./status.js";

/** How long a program without status must be quiet, its own process in front, to have finished. */
export const QUIET_MS = 2_000;
/** How long to wait for Rex's events to know the pane before typing into it. */
const READY_MS = 10_000;
/** Lines of a cut capture that must match the earlier one to line the two up. */
const ANCHOR_LINES = 4;

/** Types `text` into `block`, then presses Return unless told not to. False: Rex no longer has it. */
export async function typeText(block: string, text: string, enter: boolean): Promise<boolean> {
  // `--` ends Rex's options: text that starts with `-` is still text.
  const typed = await rex(["send", "-b", block, "--", text]);
  if (gone(typed)) return false;
  if (typed.code !== 0) throw failure("rex send", typed);
  // Return is a key press of its own: `rex send` types text exactly as given.
  if (enter) {
    const pressed = await rex(["send-key", "-b", block, "enter"]);
    if (pressed.code !== 0) throw failure("rex send-key", pressed);
  }
  return true;
}

/** A pane's scrollback, its trailing blank lines cut; `cut`: only its end, as it was too long. */
export type Capture = { text: string; cut: boolean };

/**
 * The pane's scrollback; undefined when Rex no longer has the pane. Rex has no read of the visible
 * screen alone.
 */
export async function capture(block: string): Promise<Capture | undefined> {
  const captured = await rex(["capture", "-b", block, "--trim"]);
  if (gone(captured)) return undefined;
  if (captured.code !== 0) throw failure("rex capture", captured);
  return { text: captured.stdout.replace(/\n$/, ""), cut: captured.cut };
}

/**
 * What `after` adds to `before`, two captures of one pane: its lines from the first that differs,
 * blank lines skipped, as a program that redraws its screen (an agent's) may add or drop a few.
 * The line the text was typed on differs, so the result starts with it; a program that redraws its
 * bottom lines (an agent's input box) shows them again after its new output. A screen that was
 * cleared or redrawn whole is all new.
 *
 * A long scrollback comes as its end only (`cut`), where `after` starts later than `before` did:
 * then the two are lined up on `after`'s second line, as its first may be cut mid-line.
 */
export function newOutput(before: Capture, after: Capture): string {
  const old = before.text.split("\n");
  const now = after.text.split("\n");
  const blank = (line: string | undefined): boolean => line !== undefined && line.trim() === "";
  /** Matches `now` from `now[from]` on against `old` from `old[at]` on, blank lines skipped. */
  const match = (at: number, from: number): { parted: number; lines: number; reached: number } => {
    let i = at;
    let j = from;
    let lines = 0;
    for (;;) {
      while (blank(old[i])) i += 1;
      while (blank(now[j])) j += 1;
      if (i >= old.length || j >= now.length || old[i] !== now[j]) {
        return { parted: j, lines, reached: i };
      }
      i += 1;
      j += 1;
      lines += 1;
    }
  };
  if (!after.cut) return now.slice(match(0, 0).parted).join("\n");
  for (let at = 0; at < old.length; at += 1) {
    if (blank(old[at])) continue;
    const { parted, lines, reached } = match(at, 1);
    // Enough lines match, or they match up to `before`'s last line, the one typed on.
    if (lines >= ANCHOR_LINES || (lines > 0 && reached >= old.length - 1)) {
      return now.slice(parted).join("\n");
    }
  }
  return after.text;
}

export type TurnEnd =
  /** The program reported this status after the send: its turn ended. */
  | { reason: "status"; state: Exclude<ProgramState, "working">; kind?: BlockedKind }
  /** Its process exited, or its pane closed. */
  | { reason: "exited"; exitCode?: number }
  /** It reports no status, and its own process held the foreground, quiet, for `quietMs`. */
  | { reason: "quiet"; quietMs: number }
  /** The timeout passed first; it may still be working. */
  | { reason: "timeout" };

export type Turn = TurnEnd & {
  /** The program reported working before the text arrived: the end may be that work's. */
  alreadyWorking: boolean;
  /** What appeared in the pane since the send; undefined when Rex no longer has the pane. */
  output?: string;
  /** What Rex last said about the pane. */
  status?: BlockStatus;
  /** From the send to the end. */
  elapsedMs: number;
};

export type TurnOptions = {
  /** How long to wait for the end, from the send. */
  timeoutMs: number;
  /** How long a program without status must be quiet to have finished; default `QUIET_MS`. */
  quietMs?: number;
  /** Stops the wait, which then rejects with its reason; the program keeps running. */
  signal?: AbortSignal;
};

/**
 * Types `text` into `pane` and waits for the turn of its program that the text starts to end
 * (see this module's comment). Undefined: Rex no longer has the pane, and nothing was typed.
 */
export async function sendTurn(
  monitor: RexMonitor,
  pane: { session: string; block: string },
  text: string,
  enter: boolean,
  options: TurnOptions,
): Promise<Turn | undefined> {
  const { block } = pane;
  const { signal } = options;
  const quietMs = options.quietMs ?? QUIET_MS;
  signal?.throwIfAborted();
  monitor.follow(pane.session, block);

  let wake = (): void => undefined;
  /**
   * Resolves with what `read()` gives once it gives anything: read now, then at each change of the
   * block, timer and abort.
   */
  const until = <T>(read: () => T | undefined): Promise<T> =>
    new Promise((resolve, reject) => {
      wake = () => {
        const value = read();
        if (signal?.aborted) reject(signal.reason);
        else if (value !== undefined) resolve(value);
      };
      wake();
    });

  // What the block showed at the send, and since: only a change of its status ends a turn.
  let watching = false;
  let typed = false;
  let last: string | undefined;
  let worked = false;
  let end: TurnEnd | undefined;
  let quiet: ReturnType<typeof setTimeout> | undefined;
  const look = (): void => {
    if (!watching || end) return;
    clearTimeout(quiet);
    const status = monitor.status(block);
    // Rex is not answering: what the block does is unknown until the monitor connects again.
    if (!status || status.open === undefined) return;
    if (status.open === false || status.running === false) {
      end = {
        reason: "exited",
        ...(status.exitCode !== undefined ? { exitCode: status.exitCode } : {}),
      };
      return;
    }
    const head = headline(status);
    const key = head && `${head.state}:${head.kind ?? ""}`;
    if (key !== last) {
      last = key;
      if (head?.state === "working") worked = true;
      else if (head && (head.state !== "idle" || worked)) {
        end = { reason: "status", state: head.state, ...(head.kind ? { kind: head.kind } : {}) };
        return;
      }
    }
    if (typed && !head && status.busy !== true) {
      quiet = setTimeout(() => {
        end ??= { reason: "quiet", quietMs };
        wake();
      }, quietMs);
    }
  };
  const unsubscribe = monitor.subscribe((changed) => {
    if (changed !== block) return;
    look();
    wake();
  });
  const onAbort = (): void => wake();
  signal?.addEventListener("abort", onAbort, { once: true });
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    // A pane the monitor has just started following is known once its events connect.
    const known = (): boolean => monitor.status(block)?.open !== undefined;
    let late = false;
    timer = setTimeout(() => {
      late = true;
      wake();
    }, READY_MS);
    await until(() => (known() || late ? true : undefined));
    clearTimeout(timer);
    if (!known()) throw new Error("Rex is not answering about this pane; nothing was sent.");

    const prior = monitor.status(block);
    const head = prior && headline(prior);
    last = head && `${head.state}:${head.kind ?? ""}`;
    const alreadyWorking = head?.state === "working";
    worked = alreadyWorking;
    watching = true;
    const before = await capture(block);
    if (before === undefined || !(await typeText(block, text, enter))) return undefined;
    const sent = Date.now();
    typed = true;
    look();
    timer = setTimeout(() => {
      end ??= { reason: "timeout" };
      wake();
    }, options.timeoutMs);
    const over = await until(() => end);
    const elapsedMs = Date.now() - sent;
    const after = await capture(block);
    const status = monitor.status(block);
    return {
      ...over,
      alreadyWorking,
      ...(after !== undefined ? { output: newOutput(before, after) } : {}),
      ...(status ? { status } : {}),
      elapsedMs,
    };
  } finally {
    watching = false;
    clearTimeout(timer);
    clearTimeout(quiet);
    unsubscribe();
    signal?.removeEventListener("abort", onAbort);
  }
}
