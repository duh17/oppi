/**
 * Typing into a pane, and the shared turn-end rule for `rex_send` (`wait` and `report`) and
 * `rex_start` (`brief`): wait on the monitor's Rex events (`status.ts`), never on a timer that
 * polls Rex.
 *
 * End rule:
 * - `since` is taken before typing (or before `rex run` for a launch brief).
 * - A turn has `started` once a record with `updated_at > since` shows `working` or `idle`
 *   (or immediately when the program was already `working` before the send).
 * - `idle` with `updated_at > since` ends the turn once `working` was seen after `since` (or the
 *   program was already `working` before the send).
 * - `done` or `error` with `updated_at > since` ends the turn once `started`, on the watch's first
 *   known look, on a launch brief, or after a server restart — unless (when not yet `started`) its
 *   `msg` and `owner.pid` match the pane's previous done record.
 * - `blocked` ends the turn only after it appeared as a change of state after `since` and then
 *   held for `BLOCKED_HOLD_MS` (2 s), passing over agy's 0.3 s startup `blocked:auth` blip; a
 *   brief Rex disconnect mid-hold resumes the 2 s hold when the reconnect probe sees `blocked`.
 * - A program that reports no status (a shell) ends once its own process has held the foreground,
 *   with nothing changing, for `QUIET_MS` (when quiet detection is enabled).
 * - Records without `updated_at` fall back to the in-memory "changed after the send" rule
 *   (still requiring the 2 s hold for `blocked`).
 * - Exit, close, or timeout ends the turn. On a rerun whose timeout is already up, the pane's
 *   status is read once before declaring a timeout.
 */
import { failure, gone, rex } from "./rex.js";
import {
  headline,
  type BlockedKind,
  type BlockStatus,
  type ProgramRecord,
  type ProgramState,
  type RexMonitor,
} from "./status.js";

/** How long a program without status must be quiet, its own process in front, to have finished. */
export const QUIET_MS = 2_000;
/** How long `blocked` must hold after a state change before ending a turn. */
export const BLOCKED_HOLD_MS = 2_000;
/** How often to stat-poll an adapted pane's transcript while no OSC 7501 status has arrived. */
export const TRANSCRIPT_POLL_MS = 2_000;
/** How long to wait for Rex's events to know the pane before typing into it. */
const READY_MS = 10_000;
/** Lines of a cut capture that must match the earlier one to line the two up. */
const ANCHOR_LINES = 4;

/**
 * Types `text` into `block`, then presses Return unless told not to. When `text` is empty and
 * `enter` is true, presses Return only (`rex send` rejects empty text). False: Rex no longer has it.
 */
export async function typeText(block: string, text: string, enter: boolean): Promise<boolean> {
  if (text.length > 0) {
    // `--` ends Rex's options: text that starts with `-` is still text.
    const typed = await rex(["send", "-b", block, "--", text]);
    if (gone(typed)) return false;
    if (typed.code !== 0) throw failure("rex send", typed);
  }
  // Return is a key press of its own: `rex send` types text exactly as given.
  if (enter) {
    const pressed = await rex(["send-key", "-b", block, "enter"]);
    if (gone(pressed)) return false;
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

/** Identity of a status record for detecting state changes (including msg changes on blocked). */
export function statusKey(head: ProgramRecord | undefined): string | undefined {
  return head ? `${head.state}:${head.kind ?? ""}:${head.msg ?? ""}` : undefined;
}

/** Previous turn's done/error fingerprint, to spot a repainted prior done after a restart. */
export type LastDoneStamp = {
  msg?: string;
  ownerPid?: number;
};

function isPriorDoneRepaint(head: ProgramRecord, prior: LastDoneStamp | undefined): boolean {
  if (!prior) return false;
  if (prior.msg === undefined && prior.ownerPid === undefined) return false;
  return head.msg === prior.msg && head.ownerPid === prior.ownerPid;
}

export type TurnEnd =
  /** The program reported this status after the send: its turn ended. */
  | {
      reason: "status";
      state: Exclude<ProgramState, "working">;
      kind?: BlockedKind;
      msg?: string;
      ownerPid?: number;
    }
  /** The pane reported no OSC 7501 status this turn, and its transcript recorded a terminal answer. */
  | { reason: "transcript" }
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

export type WatchTurnOptions = {
  /** Epoch ms taken before typing (or before `rex run` for a launch brief). */
  since: number;
  /** Status key (`statusKey`) known before the send; undefined on launch or once started. */
  priorKey?: string;
  /** Initial `started` state (true when checkpointed or already working before send). */
  started?: boolean;
  /** Initial `worked` state (true when checkpointed after `working` or already working before send). */
  worked?: boolean;
  /** True when the program was already `working` before the send. */
  alreadyWorking?: boolean;
  /** True when watching a launch brief (`rex_start { brief }`). */
  isLaunch?: boolean;
  /** True when resuming a watch after a server restart while `started` was still false. */
  resumed?: boolean;
  /** Previous turn's done/error stamp, to ignore repainted prior done after a restart. */
  priorDone?: LastDoneStamp;
  /** Called once each time `started` or `worked` first becomes true. */
  onProgress?: (progress: { started: boolean; worked: boolean }) => void;
  /** How long to wait before timing out. */
  timeoutMs: number;
  /** How long a program without status must be quiet to end; omit to disable quiet detection. */
  quietMs?: number;
  /** How long `blocked` must hold to end the turn; default `BLOCKED_HOLD_MS` (2,000 ms). */
  blockedHoldMs?: number;
  /**
   * Optional transcript-end check for adapted panes while no OSC 7501 record has arrived in this
   * turn. Polled every `transcriptPollMs` and disabled as soon as any OSC 7501 record arrives.
   */
  checkTranscriptEnd?: () => boolean;
  /** Interval between transcript-end checks; default `TRANSCRIPT_POLL_MS` (2,000 ms). */
  transcriptPollMs?: number;
  /** Stops the wait, rejecting with its reason. */
  signal?: AbortSignal;
};

export type WatchTurnResult = {
  end: TurnEnd;
  status?: BlockStatus;
  started: boolean;
  worked: boolean;
};

/**
 * Waits until `monitor` knows `block`'s status (open or closed), up to `readyMs`.
 * Returns true if known, false on timeout; rejects if `signal` aborts.
 */
export async function waitForKnown(
  monitor: RexMonitor,
  pane: { session: string; block: string },
  readyMs = READY_MS,
  signal?: AbortSignal,
): Promise<boolean> {
  signal?.throwIfAborted();
  monitor.follow(pane.session, pane.block);
  const known = (): boolean => monitor.status(pane.block)?.open !== undefined;
  if (known()) return true;

  return new Promise<boolean>((resolve, reject) => {
    let settled = false;
    const finish = (value?: boolean, err?: unknown): void => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      unsubscribe();
      signal?.removeEventListener("abort", onAbort);
      if (err !== undefined) reject(err);
      else resolve(value ?? false);
    };
    const onAbort = (): void => finish(undefined, signal?.reason);
    const unsubscribe = monitor.subscribe((changed) => {
      if (changed === pane.block && known()) finish(true);
    });
    signal?.addEventListener("abort", onAbort, { once: true });
    const timer = setTimeout(() => finish(false), readyMs);
    if (known()) finish(true);
  });
}

/**
 * Watches `pane` from `since` until the turn ends according to the shared end rule.
 * Used by both `sendTurn` (`rex_send wait`) and the durable report task (`rex_send report` /
 * `rex_start brief`).
 */
export async function watchTurn(
  monitor: RexMonitor,
  pane: { session: string; block: string },
  options: WatchTurnOptions,
): Promise<WatchTurnResult> {
  const { block } = pane;
  const { since, signal, quietMs, priorDone, checkTranscriptEnd } = options;
  const blockedHoldMs = options.blockedHoldMs ?? BLOCKED_HOLD_MS;
  const transcriptPollMs = options.transcriptPollMs ?? TRANSCRIPT_POLL_MS;
  const resumed = options.resumed ?? false;
  const isLaunch = options.isLaunch ?? false;
  signal?.throwIfAborted();
  monitor.follow(pane.session, block);

  let started = options.started ?? false;
  let worked = options.worked ?? options.alreadyWorking ?? false;
  let sawTurnStatus = started || options.alreadyWorking === true;
  let firstLook = true;
  let lastKey = options.priorKey;
  let end: TurnEnd | undefined;
  let quietTimer: ReturnType<typeof setTimeout> | undefined;
  let blockedTimer: ReturnType<typeof setTimeout> | undefined;
  let transcriptTimer: ReturnType<typeof setInterval> | undefined;
  let blockedKey: string | undefined;
  let blockedInterrupted = false;
  let timeoutTimer: ReturnType<typeof setTimeout> | undefined;

  const stopTranscriptPoll = (): void => {
    if (transcriptTimer !== undefined) {
      clearInterval(transcriptTimer);
      transcriptTimer = undefined;
    }
  };

  const markTurnStatus = (): void => {
    if (sawTurnStatus) return;
    sawTurnStatus = true;
    stopTranscriptPoll();
  };

  const markProgress = (nextWorked: boolean): void => {
    const startedChanged = !started;
    const workedChanged = nextWorked && !worked;
    if (!startedChanged && !workedChanged) return;
    started = true;
    if (nextWorked) worked = true;
    options.onProgress?.({ started, worked });
  };

  const clearBlocked = (): void => {
    clearTimeout(blockedTimer);
    blockedTimer = undefined;
    blockedKey = undefined;
  };

  let wake = (): void => undefined;

  const look = (): void => {
    if (end) return;
    clearTimeout(quietTimer);
    quietTimer = undefined;

    const status = monitor.status(block);
    // Rex is not answering: keep waiting until the monitor reconnects and probes.
    if (!status || status.open === undefined) {
      if (blockedTimer !== undefined) blockedInterrupted = true;
      clearBlocked();
      return;
    }

    const isFirstLook = firstLook;
    firstLook = false;
    const resumeBlocked = blockedInterrupted;
    blockedInterrupted = false;

    if (status.open === false || status.running === false) {
      clearBlocked();
      end = {
        reason: "exited",
        ...(status.exitCode !== undefined ? { exitCode: status.exitCode } : {}),
      };
      return;
    }

    const head = headline(status);
    if (!head) {
      clearBlocked();
      lastKey = undefined;
      if (quietMs !== undefined && status.busy !== true) {
        quietTimer = setTimeout(() => {
          end ??= { reason: "quiet", quietMs };
          wake();
        }, quietMs);
      }
      return;
    }

    const key = statusKey(head);

    if (head.updatedAt !== undefined) {
      // Timestamped record (real Rex / agy): records from before `since` belong to an earlier turn.
      if (head.updatedAt <= since) {
        clearBlocked();
        return;
      }
      markTurnStatus();

      if (head.state === "working") {
        clearBlocked();
        lastKey = key;
        markProgress(true);
        return;
      }

      if (head.state === "idle") {
        clearBlocked();
        lastKey = key;
        if (worked) {
          end = {
            reason: "status",
            state: "idle",
            ...(head.msg !== undefined ? { msg: head.msg } : {}),
            ...(head.ownerPid !== undefined ? { ownerPid: head.ownerPid } : {}),
          };
          return;
        }
        markProgress(false);
        return;
      }

      if (head.state === "done" || head.state === "error") {
        clearBlocked();
        lastKey = key;
        const workedSince = (monitor.lastWorkingAt(block) ?? -Infinity) > since;
        if (
          started ||
          (isFirstLook && workedSince) ||
          ((isFirstLook || resumed || isLaunch) && !isPriorDoneRepaint(head, priorDone))
        ) {
          end = {
            reason: "status",
            state: head.state,
            ...(head.msg !== undefined ? { msg: head.msg } : {}),
            ...(head.ownerPid !== undefined ? { ownerPid: head.ownerPid } : {}),
          };
        }
        return;
      }

      // `blocked`: ends only after appearing as a change of state after `since` and holding 2 s.
      if (key === blockedKey && blockedTimer !== undefined) {
        // Still holding the same blocked state across an unrelated event (e.g. process_changed).
        return;
      }
      if (key !== lastKey || resumeBlocked) {
        lastKey = key;
        clearBlocked();
        blockedKey = key;
        const snapshot: TurnEnd = {
          reason: "status",
          state: "blocked",
          ...(head.kind ? { kind: head.kind } : {}),
          ...(head.msg !== undefined ? { msg: head.msg } : {}),
          ...(head.ownerPid !== undefined ? { ownerPid: head.ownerPid } : {}),
        };
        blockedTimer = setTimeout(() => {
          blockedTimer = undefined;
          end ??= snapshot;
          wake();
        }, blockedHoldMs);
      }
      return;
    }

    // Fallback when a record has no `updated_at`: in-memory "changed after the send" rule,
    // keeping the 2 s hold for `blocked`.
    if (head.state === "blocked" && key === blockedKey && blockedTimer !== undefined) {
      return;
    }
    if (key !== lastKey || (head.state === "blocked" && resumeBlocked)) {
      markTurnStatus();
      lastKey = key;
      clearBlocked();
      if (head.state === "working") {
        markProgress(true);
      } else if (head.state === "blocked") {
        blockedKey = key;
        const snapshot: TurnEnd = {
          reason: "status",
          state: "blocked",
          ...(head.kind ? { kind: head.kind } : {}),
          ...(head.msg !== undefined ? { msg: head.msg } : {}),
          ...(head.ownerPid !== undefined ? { ownerPid: head.ownerPid } : {}),
        };
        blockedTimer = setTimeout(() => {
          blockedTimer = undefined;
          end ??= snapshot;
          wake();
        }, blockedHoldMs);
      } else if (head.state !== "idle" || worked) {
        end = {
          reason: "status",
          state: head.state,
          ...(head.msg !== undefined ? { msg: head.msg } : {}),
          ...(head.ownerPid !== undefined ? { ownerPid: head.ownerPid } : {}),
        };
      }
    }
  };

  const pollTranscript = (): void => {
    if (end || sawTurnStatus || !checkTranscriptEnd) return;
    if (checkTranscriptEnd()) {
      stopTranscriptPoll();
      clearBlocked();
      end = { reason: "transcript" };
      wake();
    }
  };

  if (options.timeoutMs <= 0) {
    if (monitor.status(block)?.open === undefined) {
      await waitForKnown(monitor, pane, READY_MS, signal);
    }
    look();
    pollTranscript();
    clearTimeout(quietTimer);
    clearBlocked();
    stopTranscriptPoll();
    const status = monitor.status(block);
    return {
      end: end ?? { reason: "timeout" },
      ...(status ? { status } : {}),
      started,
      worked,
    };
  }

  const unsubscribe = monitor.subscribe((changed) => {
    if (changed !== block) return;
    look();
    wake();
  });
  const onAbort = (): void => wake();
  signal?.addEventListener("abort", onAbort, { once: true });

  try {
    const resolved = await new Promise<TurnEnd>((resolve, reject) => {
      wake = () => {
        if (signal?.aborted) reject(signal.reason);
        else if (end !== undefined) resolve(end);
      };
      timeoutTimer = setTimeout(() => {
        end ??= { reason: "timeout" };
        wake();
      }, options.timeoutMs);
      look();
      if (checkTranscriptEnd && !sawTurnStatus && !end) {
        if (resumed) pollTranscript();
        if (!end && !sawTurnStatus) {
          transcriptTimer = setInterval(pollTranscript, transcriptPollMs);
        }
      }
      wake();
    });
    const status = monitor.status(block);
    return {
      end: resolved,
      ...(status ? { status } : {}),
      started,
      worked,
    };
  } finally {
    clearTimeout(timeoutTimer);
    clearTimeout(quietTimer);
    clearBlocked();
    stopTranscriptPoll();
    unsubscribe();
    signal?.removeEventListener("abort", onAbort);
  }
}

export type TurnOptions = {
  /** How long to wait for the end, from the send. */
  timeoutMs: number;
  /** How long a program without status must be quiet to have finished; default `QUIET_MS`, `null` disables. */
  quietMs?: number | null;
  /** How long `blocked` must hold to end the turn; default `BLOCKED_HOLD_MS`. */
  blockedHoldMs?: number;
  /** Optional transcript-end check (for adapted panes while no OSC 7501 arrives in this turn). */
  checkTranscriptEnd?: (since: number) => boolean;
  /** Interval between transcript-end checks; default `TRANSCRIPT_POLL_MS`. */
  transcriptPollMs?: number;
  /** Stops the wait, which then rejects with its reason; the program keeps running. */
  signal?: AbortSignal;
  /** Called right after text is typed into the pane (never called when the pane already ended). */
  onTyped?: () => Promise<void> | void;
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
  const quietMs = options.quietMs === null ? undefined : (options.quietMs ?? QUIET_MS);
  signal?.throwIfAborted();

  if (!(await waitForKnown(monitor, pane, READY_MS, signal))) {
    throw new Error("Rex is not answering about this pane; nothing was sent.");
  }

  const prior = monitor.status(block);
  const head = prior && headline(prior);
  const priorKey = statusKey(head);
  const alreadyWorking = head?.state === "working";
  const priorDone: LastDoneStamp | undefined =
    head && (head.state === "done" || head.state === "error")
      ? {
          ...(head.msg !== undefined ? { msg: head.msg } : {}),
          ...(head.ownerPid !== undefined ? { ownerPid: head.ownerPid } : {}),
        }
      : undefined;

  const before = await capture(block);
  if (before === undefined) return undefined;
  const since = Math.max(Date.now(), head?.updatedAt ?? 0, monitor.lastWorkingAt(block) ?? 0);
  if (!(await typeText(block, text, enter))) return undefined;
  await options.onTyped?.();

  const checkTranscriptEnd = options.checkTranscriptEnd;
  const result = await watchTurn(monitor, pane, {
    since,
    ...(priorKey !== undefined ? { priorKey } : {}),
    ...(priorDone !== undefined ? { priorDone } : {}),
    started: alreadyWorking,
    alreadyWorking,
    timeoutMs: options.timeoutMs,
    ...(quietMs !== undefined ? { quietMs } : {}),
    ...(options.blockedHoldMs !== undefined ? { blockedHoldMs: options.blockedHoldMs } : {}),
    ...(checkTranscriptEnd ? { checkTranscriptEnd: () => checkTranscriptEnd(since) } : {}),
    ...(options.transcriptPollMs !== undefined
      ? { transcriptPollMs: options.transcriptPollMs }
      : {}),
    ...(signal ? { signal } : {}),
  });

  const elapsedMs = Date.now() - since;
  const after = await capture(block);
  const status = result.status ?? monitor.status(block);
  return {
    ...result.end,
    alreadyWorking,
    ...(after !== undefined ? { output: newOutput(before, after) } : {}),
    ...(status ? { status } : {}),
    elapsedMs,
  };
}
