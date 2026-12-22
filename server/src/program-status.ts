/**
 * Server-side OSC 7501 program status: one derivation, one owner.
 *
 * Every status surface (session list, app events, Live Activity, push, CLI `wait`) reads
 * `Session.programStatus` produced here. Lifecycle `Session.status` stays as is and only
 * drives controls.
 *
 * Two layers, both in this file:
 * - `trackProgramRunEvent` folds Pi events into a small run tracker. It mirrors Pi 1.1.0's own
 *   terminal reporter (`ProgramStatusReporter`): the latest assistant response decides a run's
 *   outcome, so a retried error is replaced by its successful retry, and `agent_settled.aborted`
 *   means idle. A backend that reports run state (durable) feeds the same steps through
 *   `trackProgramRunState` instead.
 * - `deriveProgramStatus` is the pure table: lifecycle status + tracker + pending dialogs.
 *
 * Privacy line (same as Pi): messages are the session name, a dialog title's first line, the first question
 * of an `ask`, or the first line of an error. Never prompts or model output.
 */

import type { BackendRunState } from "./agent-backend.js";
import { isPendingUserReplyRequest } from "./session-attention.js";
import type { ProgramStatus, ProgramStatusKind, Session } from "./types.js";

/** Outcome of a run while no run is active. */
interface RestingOutcome {
  state: "done" | "error" | "idle";
  /** Error outcomes carry the first line of the error. */
  message?: string;
}

/** Event-folded run state. In-memory; the resting outcome survives restarts through `Session.programStatus`. */
export interface ProgramRunTracker {
  runActive: boolean;
  compacting: boolean;
  /** Outcome of the current run, applied when it settles. */
  runResult: RestingOutcome;
  /** Outcome while no run is active. */
  resting: RestingOutcome;
  /**
   * A settled session still has a background job or child that will start its next turn.
   * Set by the lifecycle coordinator's wake watch; cleared when that turn starts. Never
   * persisted: a restart drops the work the flag stands for.
   */
  awaitingWake: boolean;
}

/** Pending dialog fields the derivation reads; satisfied by `ExtensionUIRequest`. */
interface ProgramStatusDialog {
  type?: string;
  method?: string;
  title?: string;
  questions?: unknown;
  options?: unknown;
}

/** Anything that owns a session plus live runtime state: active sessions, mirror sessions, startup state. */
export interface ProgramStatusHost {
  session: Session;
  pendingUIRequests?: ReadonlyMap<string, ProgramStatusDialog>;
  programRun?: ProgramRunTracker;
}

export interface ProgramStatusSync {
  previous: ProgramStatus | undefined;
  current: ProgramStatus;
  /** State, kind, or message differs from the previous value. */
  changed: boolean;
}

/** Notified when a sync changes a session's state, kind, or message. */
export type ProgramStatusChangeListener = (session: Session, change: ProgramStatusSync) => void;

const MAX_MESSAGE_LENGTH = 512;
const COMPACTING_MESSAGE = "Compacting context";
/**
 * The line a stopped session's error carries when its error had none. A stopped error always has a
 * line: clients read one as "stopped on an error" (servers before `sessionDismiss` kept none).
 */
export const STOPPED_ERROR_FALLBACK = "Run failed";

/** One display line: control characters (including newlines) become spaces, then trim and cap. */
function oneLine(text: string | undefined): string | undefined {
  if (typeof text !== "string") return undefined;
  const line = text
    // eslint-disable-next-line no-control-regex
    .replace(/[\u0000-\u001f\u007f-\u009f\u2028\u2029]+/g, " ")
    .trim();
  if (line.length === 0) return undefined;
  return line.length > MAX_MESSAGE_LENGTH ? `${line.slice(0, MAX_MESSAGE_LENGTH - 1)}…` : line;
}

function firstLine(text: unknown): string | undefined {
  if (typeof text !== "string") return undefined;
  return oneLine(text.split(/\r\n|[\r\n\u2028\u2029]/, 1)[0]);
}

function errorOutcome(text: unknown): RestingOutcome {
  const message = firstLine(text);
  return message ? { state: "error", message } : { state: "error" };
}

export function newProgramRunTracker(persisted?: ProgramStatus): ProgramRunTracker {
  const resting: RestingOutcome =
    persisted?.state === "done" || persisted?.state === "idle"
      ? { state: persisted.state }
      : persisted?.state === "error"
        ? errorOutcome(persisted.message)
        : { state: "idle" };
  return {
    runActive: false,
    compacting: false,
    runResult: { state: "done" },
    resting,
    awaitingWake: false,
  };
}

/** Pi event shapes this tracker reads. Loose on purpose: the mirror forwards raw JSON from older and newer Pi TUIs. */
interface ProgramRunEvent {
  type: string;
  aborted?: unknown;
  reason?: unknown;
  errorMessage?: unknown;
  message?: { role?: unknown; stopReason?: unknown; errorMessage?: unknown };
}

function startRun(tracker: ProgramRunTracker): void {
  tracker.runActive = true;
  tracker.awaitingWake = false;
  tracker.runResult = { state: "done" };
}

/** The latest response decides the outcome, so a retried error is replaced by its retry. */
function answered(
  tracker: ProgramRunTracker,
  answer: { stopReason?: unknown; errorMessage?: unknown },
): void {
  tracker.runResult =
    answer.stopReason === "error" ? errorOutcome(answer.errorMessage) : { state: "done" };
}

function compactionEnded(
  tracker: ProgramRunTracker,
  end: { reason?: unknown; aborted?: unknown; errorMessage?: unknown },
): void {
  tracker.compacting = false;
  const aborted = end.aborted === true;
  if (tracker.runActive) {
    // A failed recovery compaction ends the run unless a later response succeeds.
    if (aborted) tracker.runResult = { state: "idle" };
    else if (end.errorMessage) tracker.runResult = errorOutcome(end.errorMessage);
  } else if (aborted) {
    tracker.resting = { state: "idle" };
  } else if (end.reason === "manual") {
    tracker.resting = end.errorMessage ? errorOutcome(end.errorMessage) : { state: "done" };
  }
}

function settleRun(tracker: ProgramRunTracker, aborted: boolean): void {
  tracker.runActive = false;
  tracker.resting = aborted ? { state: "idle" } : tracker.runResult;
}

export function trackProgramRunEvent(tracker: ProgramRunTracker, event: ProgramRunEvent): void {
  switch (event.type) {
    case "agent_start":
      startRun(tracker);
      return;
    case "message_end":
      if (event.message?.role === "assistant") answered(tracker, event.message);
      return;
    case "compaction_start":
      tracker.compacting = true;
      return;
    case "compaction_end":
      compactionEnded(tracker, event);
      return;
    case "agent_settled":
      // `aborted` exists from Pi 1.1.0; older mirrored TUIs omit it and count as finished.
      settleRun(tracker, event.aborted === true);
      return;
    default:
      return;
  }
}

/**
 * The same steps for a backend that reports run state (`AgentBackend.reportsRunState`). Its
 * settle carries no abort: a stopped run's outcome is its answer, as its events said.
 */
export function trackProgramRunState(tracker: ProgramRunTracker, state: BackendRunState): void {
  if (state === "started") return startRun(tracker);
  if (state === "settled") return settleRun(tracker, false);
  if (state.answer) answered(tracker, state.answer);
  for (const end of state.compactionsEnded) compactionEnded(tracker, end);
  if (state.failure !== undefined && tracker.runResult.state !== "error")
    tracker.runResult = errorOutcome(state.failure);
  tracker.compacting = state.compacting;
}

/**
 * Only the first line of a dialog title: extensions put the command, diff, or tool input they
 * ask about on the lines below (a permission gate's `select`), and this message reaches session
 * rows and push alerts.
 */
function blockedFromDialog(dialog: ProgramStatusDialog): {
  kind: ProgramStatusKind;
  message?: string;
} {
  if (dialog.method === "confirm") {
    return { kind: "permission", message: firstLine(dialog.title) };
  }
  if (dialog.method === "ask" && Array.isArray(dialog.questions)) {
    const first = dialog.questions[0] as { question?: unknown } | undefined;
    return {
      kind: "question",
      message: oneLine(typeof first?.question === "string" ? first.question : dialog.title),
    };
  }
  return { kind: "question", message: firstLine(dialog.title) };
}

function lifecycleErrorMessage(session: Session): string | undefined {
  // A typed launch failure stores its machine code (`agent_tools_unavailable`) in promptError;
  // that is not a line a person should read, and clients render typed failures themselves.
  const promptError = session.launch?.failure ? undefined : session.launch?.promptError;
  return firstLine(promptError) ?? firstLine(session.warnings?.at(-1));
}

function withMessage(
  state: ProgramStatus["state"],
  message: string | undefined,
): Omit<ProgramStatus, "since"> {
  return message === undefined ? { state } : { state, message };
}

/**
 * The derivation table. `pending` lists open dialogs in the order they opened; the most recent
 * blocking one wins.
 */
export function deriveProgramStatus(input: {
  session: Session;
  tracker: ProgramRunTracker;
  pending: Iterable<ProgramStatusDialog>;
  now: number;
}): ProgramStatus {
  const { session, now } = input;
  const body = deriveBody(input);
  const previous = session.programStatus;
  // `since` is when this state began: keep it while state and kind are unchanged.
  const since =
    previous && previous.state === body.state && previous.kind === body.kind ? previous.since : now;
  return { ...body, since };
}

function deriveBody(input: {
  session: Session;
  tracker: ProgramRunTracker;
  pending: Iterable<ProgramStatusDialog>;
}): Omit<ProgramStatus, "since"> {
  const { session, tracker } = input;

  if (session.status === "stopped") {
    // A run cut short by the stop has no outcome. Otherwise the last outcome stays, and an error
    // keeps its first line: the list shows why the session stopped until it is dismissed.
    if (tracker.runActive) return { state: "idle" };
    const { state, message } = tracker.resting;
    return state === "error" ? { state, message: message ?? STOPPED_ERROR_FALLBACK } : { state };
  }
  if (session.status === "error") {
    return withMessage("error", lifecycleErrorMessage(session));
  }

  let blocking: ProgramStatusDialog | undefined;
  for (const dialog of input.pending) {
    if (isPendingUserReplyRequest(dialog)) blocking = dialog;
  }
  if (blocking) {
    const { kind, message } = blockedFromDialog(blocking);
    return { ...withMessage("blocked", message), kind };
  }

  // A mirror's bridge left mid-run: how that run goes, or went, is unknown until it returns.
  if (session.status === "ready" && session.mirror?.terminal?.runInterrupted) {
    return { state: "idle" };
  }

  if (tracker.compacting) return { state: "working", message: COMPACTING_MESSAGE };

  // `agent_end` clears the turn marker before `agent_settled`, so a stop in that gap has no
  // turn but its run is still unsettled.
  const working =
    session.status === "starting" ||
    session.status === "busy" ||
    (session.status === "stopping" &&
      (session.currentTurnStartedAt !== undefined || tracker.runActive));
  // A ready session that a background job will wake is still working, not done.
  if (working || (session.status === "ready" && tracker.awaitingWake)) {
    return withMessage("working", oneLine(session.name));
  }

  // A run the lifecycle already calls settled but whose `agent_settled` we never saw (a mirrored
  // TUI that reported idle first) ends with its own result, not the previous run's.
  const resting = tracker.runActive ? tracker.runResult : tracker.resting;
  if (resting.state === "done") return withMessage("done", oneLine(session.name));
  return withMessage(resting.state, resting.message);
}

/**
 * A person's Dismiss (and the owner's Stop): a session resting on an error reads idle from now
 * on. False, changing nothing, while a run is active or the session rests on no error. The
 * caller syncs and stores the session. A lifecycle `error` (a failed launch) is not a run's
 * outcome and stays.
 */
export function dismissProgramError(host: ProgramStatusHost): boolean {
  if (host.session.status === "error") return false;
  const tracker = programRunFor(host);
  if (tracker.runActive || tracker.resting.state !== "error") return false;
  tracker.resting = { state: "idle" };
  return true;
}

/** The host's run tracker, created from the persisted outcome on first use. */
export function programRunFor(host: ProgramStatusHost): ProgramRunTracker {
  host.programRun ??= newProgramRunTracker(host.session.programStatus);
  return host.programRun;
}

/**
 * Recompute and store `session.programStatus` from the host's live state. Idempotent; call it
 * after anything that can change the inputs. The previous value gates `since`, so repeated
 * calls never churn the wire value.
 */
export function syncProgramStatus(host: ProgramStatusHost, now = Date.now()): ProgramStatusSync {
  const { session } = host;
  const previous = session.programStatus;
  const current = deriveProgramStatus({
    session,
    tracker: programRunFor(host),
    pending: host.pendingUIRequests?.values() ?? [],
    now,
  });
  const changed =
    !previous ||
    previous.state !== current.state ||
    previous.kind !== current.kind ||
    previous.message !== current.message;
  if (changed || previous?.since !== current.since) {
    session.programStatus = current;
  }
  return { previous, current, changed };
}
