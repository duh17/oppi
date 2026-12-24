/**
 * Background reporters for `oppi.sessions`: deliver a message to a child once, report the child's
 * answers to its parent as follow-ups, and follow the child until it is idle with no pending work.
 * Wait and spawn share the same report, answer and follow primitives.
 */
import {
  LiveDoc,
  SESSION_REPORTER_TASK,
  SubmissionSettled,
  defineTask,
  wakingTasks,
  type AssistantMessage,
  type Context,
  type ConversationId,
  type DocumentReader,
  type DurableSessionsHost,
  type EntryId,
  type ExecutionEnv,
  type InputSubmissionDraft,
  type SessionSender,
  type Task,
  type TaskId,
  type Tx,
} from "oppi/v1";
import { DurableJobs, endsOnItsOwn } from "../background-jobs/contract.js";
import { sentBy, type MessageOrigin } from "../../src/shared/agent-message.js";
import { Subagents, ensureSubagentWidget, type Child, type SubagentWorktree } from "./contract.js";
import { ChildChanged, childState, isLive, liveTasks, type ChildOutside } from "./wakers.js";
import { SubagentWidget } from "./widget.js";

type Sender = SessionSender;

export type ReporterInput = {
  conversationId: ConversationId;
  sessionId: string;
  name: string;
  /** The message it delivers: a spawn's task, or a `send`'s message. */
  task: string;
  /** The spawning session; absent on reporters created before agent messages. */
  parent?: Sender;
  /** A `send`: how the message reaches a busy child, and its request id. Absent for a spawn. */
  send?: { whenBusy: "steer" | "followUp"; requestId: string };
};
type ReporterState =
  | { phase: "deliver" }
  | {
      phase: "report";
      report?: string;
      /** Length of the report's model-only header. */
      textOffset?: number;
      /** Follow the child afterwards, for its answers after this entry; absent: end. */
      after?: EntryId;
      /** The newest child answer this report carries; its request id is `reportRequestId`. */
      answer?: EntryId;
      /** How the child's run ended; absent on a report checkpointed before outcomes. */
      outcome?: Extract<MessageOrigin, { kind: "session" }>["outcome"];
    }
  | {
      phase: "follow";
      after: EntryId;
      /** Rounds parked so far after `after`; with it, names the next round's key. */
      round?: number;
    };
export type ReportCheckpoint = Extract<ReporterState, { phase: "report" }>;

/**
 * Model-only header of a finished child's report of `count` answers; the transcript shows the
 * text after it.
 */
function reportHeader(name: string, sessionId: string, count = 1): string {
  const many = count > 1 ? `; ${count} answers, oldest first` : "";
  return `[session ${name} (${sessionId}) finished, no reply needed${many}] `;
}

/** What a report or `wait` puts between a child's answers. */
export const ANSWER_SEPARATOR = "\n\n---\n\n";

/** A child's final answer and its text. */
export type Answer = { id: EntryId; text: string };

/** The texts of `answers` a report or `wait` shows, oldest first: those that say something. */
export function shownTexts(answers: readonly Answer[]): string[] {
  return answers.map(({ text }) => text).filter((text) => text !== "");
}

/** What `report` says after its header (`offset`), less a `worktree` child's worktree line. */
export function reportBody(report: string, offset = 0, worktree?: SubagentWorktree): string {
  const body = report.slice(offset);
  return worktree ? body.replace(/\n\n\[worktree: [^\n]*\]$/, "") : body;
}

/**
 * The request id of a report in `child`'s parent, named by `answer`, the newest answer it
 * carries: one per answer, whichever reporter posts it, so `wait` can withdraw it.
 */
export function reportRequestId(child: ConversationId, answer: EntryId): string {
  return `oppi-report:${child}:${answer}`;
}

export function textOf(message: AssistantMessage | undefined): string {
  return (message?.content ?? [])
    .flatMap((part) => (part.type === "text" ? [part.text] : []))
    .join("");
}

/** A conversation's newest entry; 0 before its first. */
export async function newestEntry(tx: Tx, conversationId: ConversationId): Promise<EntryId> {
  return (await tx.scanEntries({ conversationId }, 1)).items[0]?.id ?? (0 as EntryId);
}

/**
 * The newest answer of `record`'s child a report, `wait` or `spawn` took (`reported`). A record
 * from a server before has none, though its `spawn` may have returned answers: `floor` stands in.
 */
export function takenUpTo(record: Child | undefined, floor: EntryId): EntryId {
  const reported = record?.reported;
  if (reported === undefined) return floor;
  return reported.reduce((newest, id) => (id > newest ? id : newest), 0 as EntryId);
}

/**
 * What child `conversationId` said that its parent has not read: its final answers after
 * `taken` (`takenUpTo`), oldest first, and `ended` when its newest assistant entry after them
 * failed (`failure`, its error) or was stopped (no `failure`).
 */
export async function untaken(
  tx: Tx,
  conversationId: ConversationId,
  taken: EntryId,
): Promise<{ answers: Answer[]; ended?: { id: EntryId; failure?: string } }> {
  const answers: Answer[] = [];
  let ended: { id: EntryId; failure?: string } | undefined;
  let newest = true;
  let cursor;
  do {
    const page = await tx.scanEntries({ conversationId }, 50, cursor);
    for (const entry of page.items) {
      if (entry.id <= taken) return { answers: answers.reverse(), ...(ended ? { ended } : {}) };
      const message = entry.model?.[0];
      if (message?.role !== "assistant") continue;
      const { stopReason, errorMessage } = message as AssistantMessage;
      if (newest && stopReason === "error")
        ended = { id: entry.id, failure: errorMessage || "the model returned an error" };
      else if (newest && stopReason === "aborted") ended = { id: entry.id };
      newest = false;
      if (stopReason !== "toolUse" && stopReason !== "error" && stopReason !== "aborted")
        answers.push({ id: entry.id, text: textOf(message as AssistantMessage) });
    }
    cursor = page.next;
  } while (cursor);
  return { answers: answers.reverse(), ...(ended ? { ended } : {}) };
}

/**
 * What one follow round of child `conversationId` reads before its deciding commit: what
 * `childState` needs, then the child's pending wakers from the host (blocked tasks dropped), and
 * before those `mark`, its newest entry (from `newest`, a commit). The deciding commit goes round
 * again at once when the child is idle with a newer entry than `mark`: a run that started a job
 * or answered since, so the wakers read may be stale. A busy child parks the round instead.
 */
export async function lookAt(
  reader: DocumentReader,
  newest: () => Promise<EntryId>,
  sessions: DurableSessionsHost,
  conversationId: ConversationId,
  context: Context,
): Promise<ChildOutside & { mark: EntryId; wakers: TaskId[] }> {
  // After the mark: a first run that starts later places an entry after it, so a round that
  // missed its `pi.live` goes round again.
  const mark = await newest();
  const started = (await reader.snapshot(LiveDoc, conversationId, context)) !== undefined;
  const jobs = await reader.snapshot(DurableJobs, conversationId, context);
  return { started, jobs, mark, wakers: await sessions.pendingWakers(conversationId) };
}

/**
 * In a follower's deciding commit, after its reads: with `park`, register `task` as parked on
 * `park.key` until child `child` of `parent` is no longer in state `park.seen` (`ChildChanged`),
 * and make sure the pill's watcher that wakes it runs; without, drop its registration. A task
 * registers once per child: a new round replaces its earlier key.
 */
export async function awaitChange(
  tx: Tx,
  parent: ConversationId,
  child: ConversationId,
  task: TaskId,
  park?: { key: string; seen: string },
): Promise<void> {
  const state = await tx.doc(Subagents, parent);
  const id = String(child);
  const registered = state.followers?.[id] ?? [];
  if (!park && !registered.some((entry) => entry.task === task)) return;
  const kept = registered
    .filter((entry) => entry.task !== task)
    .map(({ task, key, seen }) => ({ task, key, seen }));
  if (park) kept.push({ task, key: park.key, seen: park.seen });
  if (kept.length > 0) {
    state.followers ??= {};
    state.followers[id] = kept;
  } else if (state.followers) delete state.followers[id];
  if (park) await ensureSubagentWidget(tx, parent, SubagentWidget);
}

/** A background job of a child whose command still runs. */
export type RunningJob = { id: string; command: string; endsOnItsOwn: boolean };

/**
 * A child's live wakers: still-running jobs (`running`), and `others`, a declared waking task or an
 * undelivered job receipt. A running job may never end, so `wait` returns once only running jobs
 * are left, and a follower holds answers only while each ends on its own (`endsOnItsOwn`).
 */
export async function wakerJobs(
  tx: Tx,
  conversationId: ConversationId,
  wakers: readonly TaskId[],
): Promise<{ running: RunningJob[]; others: boolean }> {
  let others = false;
  const jobTasks: TaskId[] = [];
  for (const id of wakers) {
    const task = await tx.task(id);
    if (task && wakingTasks(conversationId, [task], null).length > 0) others = true;
    else jobTasks.push(id);
  }
  // A child without jobs has no jobs document, and a read must not create it.
  if (jobTasks.length === 0) return { running: [], others };
  const jobs = (await tx.doc(DurableJobs, conversationId)).jobs;
  const running: RunningJob[] = [];
  for (const id of jobTasks) {
    const job = jobs.find((candidate) => candidate.taskId === id);
    if (job?.status === "running")
      running.push({ id: job.id, command: job.command, endsOnItsOwn: endsOnItsOwn(job) });
    else others = true;
  }
  return { running, others };
}

/**
 * Whether a follower holds the answer a child gave with `wakers` still live: its own background
 * work will wake it to answer again, so that answer is interim. Not when a running job may never
 * end on its own: the child may not answer again, so its answer goes out now.
 */
async function holds(
  tx: Tx,
  conversationId: ConversationId,
  wakers: readonly TaskId[],
): Promise<boolean> {
  if (wakers.length === 0) return false;
  const { running } = await wakerJobs(tx, conversationId, wakers);
  return running.every((job) => job.endsOnItsOwn);
}

/**
 * The report checkpoint for the child's `answers` (oldest first, the newest recorded in
 * `record`'s `reported`) and, when its run after them failed, its `failure`; then follow the
 * child after `after`. A report with answers adds the worktree line `state`.
 */
function answerReport(
  { name, sessionId }: ReporterInput,
  record: Child | undefined,
  answers: readonly Answer[],
  after: EntryId,
  failure: string | undefined,
  state: string | undefined,
): { status: "running"; checkpoint: ReporterState } {
  const failed = failure === undefined ? "" : `[session ${name} (${sessionId}) failed: ${failure}]`;
  const outcome = failure === undefined ? "done" : "failed";
  const answer = answers.at(-1)?.id;
  if (answer === undefined)
    return { status: "running", checkpoint: { phase: "report", report: failed, after, outcome } };
  if (record) record.reported = [answer];
  const texts = shownTexts(answers);
  const header = reportHeader(name, sessionId, texts.length);
  const report =
    header +
    texts.join(ANSWER_SEPARATOR) +
    (failed ? `\n\n${failed}` : "") +
    (state ? `\n\n[${state}]` : "");
  return {
    status: "running",
    checkpoint: { phase: "report", report, textOffset: header.length, after, answer, outcome },
  };
}

/**
 * Where a child's worktree stands: the one line it adds to `list` and to its answers, and the
 * progress its pill row shows (`noteProgress`).
 */
export type WorktreeReport = { line: string; progress?: NonNullable<Child["progress"]> };

export async function worktreeReport(
  sessions: DurableSessionsHost,
  worktree: SubagentWorktree | undefined,
): Promise<WorktreeReport | undefined> {
  if (!worktree) return undefined;
  const state = await sessions.worktreeState(worktree);
  const where = `worktree: ${worktree.branch ?? "detached"} \u00b7 ${worktree.id}`;
  if (state.gone) return { line: `${where} \u00b7 gone` };
  const { ahead, dirty, head } = state;
  return {
    line: [
      where,
      worktree.path,
      ahead === 1 ? "1 commit ahead" : `${ahead} commits ahead`,
      dirty ? "dirty" : "clean",
    ].join(" \u00b7 "),
    progress: { ahead, dirty, ...(head ? { head } : {}) },
  };
}

/** Records on the child's entry where its worktree stood at this report, for the pill row. */
export function noteProgress(record: Child | undefined, report: WorktreeReport | undefined): void {
  if (record && report?.progress) record.progress = report.progress;
}

/** The key under which a reporter's message, settled, signals it (`SubmissionSettled`). */
const DELIVER_KEY = "deliver";

/**
 * The submission a reporter makes of its message. `wait` submits the same draft to deliver a
 * message not delivered yet; the request id makes both one submission, which signals the reporter
 * when it settles, whichever submitted it.
 */
export function messageDraft(
  reporter: TaskId,
  input: ReporterInput,
): InputSubmissionDraft & { requestId: string } {
  const { task, parent, send } = input;
  const notify = { taskId: reporter, key: DELIVER_KEY };
  return send
    ? {
        type: "input",
        content: task,
        whenBusy: send.whenBusy,
        requestId: send.requestId,
        notify,
        ...sentBy(parent, "message"),
      }
    : {
        type: "input",
        content: task,
        requestId: `oppi-spawn:${reporter}`,
        notify,
        ...sentBy(parent, "task"),
      };
}

/**
 * Never resolves: rejects with `signal`'s reason once the server's shutdown aborts the running
 * task, so the task stays pending and runs again after the restart.
 */
export function aborted(signal: AbortSignal | undefined): Promise<never> {
  return new Promise((_, reject) => {
    if (!signal) reject(new Error("The server is stopping"));
    else if (signal.aborted) reject(signal.reason);
    else signal.addEventListener("abort", () => reject(signal.reason), { once: true });
  });
}

const COMPLETED = { status: "terminal", outcome: { status: "completed", result: null } } as const;

/**
 * Delivers one message to a background child (a spawn's task or a `send`) and posts the answer
 * back to the parent as a follow-up (pi-durable example 23). Background too, so the parent's
 * Stop and idle waits leave it alone. Request ids make a restart deliver the message once and
 * each report once; the registry's `reported` list makes several messages that end in one
 * answer report it once.
 *
 * A failure to start or to answer is reported at once, with the answers not reported yet; a Stop
 * reports nothing. An answer is reported only once the child has settled: idle, and not waiting
 * on pending wakers (`pendingWakers`: undelivered jobs, its own reporters; never tickers, which
 * do not end) that will wake it to answer again (`holds`). A running job that may never end on
 * its own does not hold it. One report carries every answer the parent has not read
 * (`untaken`), oldest first.
 *
 * Then it follows the child, so held answers and answers no parent message caused come back: a
 * child busy again at once (a job's result queued during its run starts the next) or one that
 * ends its turn waiting on a background job of its own answers again later. While the child is
 * busy or holds, the reporter waits for it to change, then reports its untaken answers, with the
 * failure of its newest run when that failed. One reporter per child follows (`follower`); it
 * ends once the child is idle with no pending wakers, so it never keeps the store open longer
 * than the child's own work does.
 */
export function defineReporter(
  host: (env: ExecutionEnv | undefined) => DurableSessionsHost,
): Task<ReporterInput, ReporterState, null, object> {
  return defineTask<ReporterInput, ReporterState, null>({
    name: SESSION_REPORTER_TASK,
    version: 1,
    initial: () => ({ phase: "deliver" }),
    phases: {
      deliver: async (reporter, runtime, context) => {
        const { conversationId, sessionId, name } = reporter.input;
        const delivery = await runtime.readSignal(SubmissionSettled, DELIVER_KEY, context);
        if (delivery === undefined) {
          const child = await runtime.conversation(conversationId, context);
          if (!child) throw new Error(`Subagent ${name} (${sessionId}) conversation disappeared`);
          // A child stops once it settles with nothing pending: attach it while the message lands.
          const delivered = await host(await runtime.env(context)).activate(sessionId, () =>
            child.submit(messageDraft(reporter.id, reporter.input), context),
          );
          if ("failed" in delivered) {
            // A stopping server cut this off: rerun after the restart instead of reporting.
            if (delivered.shuttingDown) await aborted(runtime.signal);
            // The message never reached the child; the parent hears why, and this reporter ends.
            await runtime.commit(
              () => ({
                status: "running",
                checkpoint: {
                  phase: "report",
                  report: `[session ${name} (${sessionId}) failed: could not start: ${delivered.failed}]`,
                  outcome: "failed",
                },
              }),
              context,
            );
            return;
          }
          // Until the child settles the message, which signals this task (the draft's `notify`),
          // whoever submitted it first: this reporter, or a `wait`. A message submitted by a
          // release before parks has no `notify`, and submitting it again returns that record:
          // nothing would signal, so follow the child from its entry instead.
          const { requestId } = messageDraft(reporter.id, reporter.input);
          await runtime.commit(async (tx) => {
            const record = await tx.submissionByRequest(conversationId, requestId);
            if (record && record.notify === undefined)
              return {
                status: "running",
                checkpoint: {
                  phase: "follow",
                  after: record.entry ?? (await newestEntry(tx, conversationId)),
                },
              };
            return {
              status: "sleeping",
              signals: [SubmissionSettled.key(DELIVER_KEY)],
              checkpoint: { phase: "deliver" },
            };
          }, context);
          return;
        }
        if (delivery.kind === "expired") throw new Error("A delivery without a deadline expired");
        const settled = delivery.value;
        const answered = settled.status === "done" && settled.type === "input";
        const sessions = host(await runtime.env(context));
        // Read outside the commit, as a follow round does; the commit keeps those still live.
        const wakers = answered ? await sessions.pendingWakers(conversationId) : [];
        // Read outside the commit: where a worktree child's tree stands is git work, not a
        // document read, and the Session line must not wait on it.
        const worktree = await worktreeReport(
          sessions,
          (await runtime.snapshot(Subagents, runtime.conversationId, context))?.children[name]
            ?.worktree,
        );
        // One commit decides the report and records the answers, so a restart does not decide
        // again.
        await runtime.commit(async (tx) => {
          const follow = (after: EntryId) =>
            ({ status: "running", checkpoint: { phase: "follow", after } }) as const;
          if (settled.status === "unanswered") {
            const after = await newestEntry(tx, conversationId);
            // Aborted: stopped or withdrawn; whoever stopped it knows, so nothing to report.
            if (settled.reason === "aborted")
              return { status: "running", checkpoint: { phase: "report", after } };
            // A failure is reported at once, with the answers before it the parent has not read.
            const record = (await tx.doc(Subagents, runtime.conversationId)).children[name];
            const taken = takenUpTo(record, settled.entry ?? after);
            const { answers } = await untaken(tx, conversationId, taken);
            return answerReport(reporter.input, record, answers, after, settled.reason, undefined);
          }
          if (settled.type !== "input") return follow(await newestEntry(tx, conversationId));
          // An answer given while the child is busy again, or idle while its own work that ends
          // on its own runs, is interim: the follower reports it with the answers after it.
          const busy = (await tx.doc(LiveDoc, conversationId)).run !== undefined;
          if (busy || (await holds(tx, conversationId, await liveTasks(tx, wakers))))
            return follow(settled.entry);
          const record = (await tx.doc(Subagents, runtime.conversationId)).children[name];
          noteProgress(record, worktree);
          const taken = takenUpTo(record, settled.entry);
          const { answers } = await untaken(tx, conversationId, taken);
          const newest = answers.at(-1);
          if (!newest) return follow(settled.answer);
          return answerReport(
            reporter.input,
            record,
            answers,
            newest.id,
            undefined,
            worktree?.line,
          );
        }, context);
      },
      report: async (reporter, runtime, context) => {
        const { report, textOffset: saved, after, answer, outcome } = reporter.state.checkpoint;
        const { sessionId, name } = reporter.input;
        // A report checkpointed before agent messages has no offset; its header is the same text.
        const header = reportHeader(name, sessionId);
        const textOffset = saved ?? (report?.startsWith(header) ? header.length : undefined);
        if (report !== undefined) {
          const parent = await runtime.conversation(runtime.conversationId, context);
          if (!parent) throw new Error("Parent conversation disappeared");
          // A follow-up starts a turn when the parent is idle, or waits for its answer.
          await parent.submit(
            {
              type: "input",
              content: report,
              whenBusy: "followUp",
              // An answer's report is named by the answer; a failure by this reporter.
              requestId:
                answer === undefined
                  ? `oppi-report:${reporter.id}`
                  : reportRequestId(reporter.input.conversationId, answer),
              ...sentBy({ sessionId, name }, "report", textOffset, outcome),
            },
            context,
          );
        }
        await runtime.commit(
          () =>
            after === undefined
              ? COMPLETED
              : { status: "running", checkpoint: { phase: "follow", after } },
          context,
        );
      },
      follow: async (reporter, runtime, context) => {
        const { conversationId, name } = reporter.input;
        const { after, round = 0 } = reporter.state.checkpoint;
        const sessions = host(await runtime.env(context));
        // Round by round: one that finds the child idle with a newer entry than it marked goes
        // round at once; otherwise its commit reports the child's untaken answers, ends the
        // reporter (no wakers left), or parks it until the child changes.
        for (;;) {
          let mark = 0 as EntryId;
          const outside = await lookAt(
            runtime,
            async () => {
              await runtime.commit(async (tx) => {
                mark = await newestEntry(tx, conversationId);
                return undefined;
              }, context);
              return mark;
            },
            sessions,
            conversationId,
            context,
          );
          const worktree = await worktreeReport(
            sessions,
            (await runtime.snapshot(Subagents, runtime.conversationId, context))?.children[name]
              ?.worktree,
          );
          let again = false;
          await runtime.commit(async (tx) => {
            const record = (await tx.doc(Subagents, runtime.conversationId)).children[name];
            if (!record) return COMPLETED;
            noteProgress(record, worktree);
            if (record.follower !== reporter.id) {
              // Another reporter already follows this child.
              if (record.follower !== undefined && isLive(await tx.task(record.follower)))
                return COMPLETED;
              record.follower = reporter.id;
            }
            const { busy, head, seen } = await childState(tx, conversationId, outside);
            if (!busy) {
              if (head !== outside.mark) {
                again = true;
                return undefined;
              }
              const live = await liveTasks(tx, outside.wakers);
              if (!(await holds(tx, conversationId, live))) {
                const taken = takenUpTo(record, after);
                const { answers, ended } = await untaken(tx, conversationId, taken);
                const newest = answers.at(-1);
                // A Stop reports nothing. A failed newest run goes with the answers before it,
                // named unless the delivery already reported it (at or before `after`).
                if (newest && (ended === undefined || ended.failure !== undefined)) {
                  const failure = ended && ended.id > after ? ended.failure : undefined;
                  return answerReport(
                    reporter.input,
                    record,
                    answers,
                    ended?.id ?? newest.id,
                    failure,
                    worktree?.line,
                  );
                }
              }
              if (live.length === 0) return COMPLETED;
            }
            // Busy, or idle with wakers that will wake it. `after` grows with each report, so
            // with the round it names a key this reporter never slept on.
            const key = `${after}:${round + 1}`;
            await awaitChange(tx, runtime.conversationId, conversationId, reporter.id, {
              key,
              seen,
            });
            return {
              status: "sleeping",
              signals: [ChildChanged.key(key)],
              checkpoint: { phase: "follow", after, round: round + 1 },
            };
          }, context);
          if (!again) return;
        }
      },
    },
    abort: (_reporter, runtime, context) =>
      runtime.commit(() => ({ status: "terminal", outcome: { status: "aborted" } }), context),
  });
}
