import { arr, bool, lit, obj, oneOf, opt, str, union } from "oppi/v1/schema";
import {
  AgentDoc,
  InboxDoc,
  LiveDoc,
  SESSION_REPORTER_TASK,
  defineExtension,
  definePlugin,
  defineTask,
  defineTool,
  oppiHost,
  section,
  SubmissionSettled,
  type AssistantMessage,
  type Context,
  type ConversationId,
  type DurableSessionsHost,
  type DocumentReader,
  type EntryId,
  type ExecutionEnv,
  type Extension,
  type InputSubmissionDraft,
  type JsonValue,
  type SignalKey,
  type Task,
  type TaskId,
  type TaskRecord,
  type ToolExecutionApi,
  type ToolExecutionResult,
  type ToolPark,
  type Tx,
  type SessionSender,
  type SubagentWorktreeRequest,
} from "oppi/v1";
import { DurableJobs, endsOnItsOwn } from "../background-jobs/contract.js";
import { agentMessageEntry, agentMessageOrigin, type MessageOrigin } from "./agent-message.js";
import { Subagents, ensureSubagentWidget, type Child, type SubagentWorktree } from "./contract.js";
import { ChildChanged, childState, isLive, liveTasks, type ChildOutside } from "./wakers.js";
import { subagentsView } from "./view.js";
import { SubagentWidget } from "./widget.js";

type Sender = SessionSender;

function sentBy(
  sender: Sender | undefined,
  intent: MessageOrigin["intent"],
  textOffset?: number,
): { entry?: ReturnType<typeof agentMessageEntry> } {
  return sender
    ? { entry: agentMessageEntry({ kind: "session", ...sender, intent }, textOffset) }
    : {};
}

/**
 * Owner of a background child. It finishes at once; being a background task it is the
 * boundary that keeps the parent's Stop and idle waits away from the child
 * (pi-durable example 23).
 */
const Anchor = defineTask<null, { phase: "done" }, null>({
  name: "oppi.session-anchor",
  version: 1,
  initial: () => ({ phase: "done" }),
  phases: {
    done: (_anchor, runtime, context) =>
      runtime.commit(
        () => ({ status: "terminal", outcome: { status: "completed", result: null } }),
        context,
      ),
  },
  abort: (_anchor, runtime, context) =>
    runtime.commit(() => ({ status: "terminal", outcome: { status: "aborted" } }), context),
});

type ReporterInput = {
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
    }
  | {
      phase: "follow";
      after: EntryId;
      /** Rounds parked so far after `after`; with it, names the next round's key. */
      round?: number;
    };
type ReportCheckpoint = Extract<ReporterState, { phase: "report" }>;

/**
 * Model-only header of a finished child's report of `count` answers; the transcript shows the
 * text after it.
 */
function reportHeader(name: string, sessionId: string, count = 1): string {
  const many = count > 1 ? `; ${count} answers, oldest first` : "";
  return `[session ${name} (${sessionId}) finished, no reply needed${many}] `;
}

/** What a report or `wait` puts between a child's answers. */
const ANSWER_SEPARATOR = "\n\n---\n\n";

/** A child's final answer and its text. */
type Answer = { id: EntryId; text: string };

/** The texts of `answers` a report or `wait` shows, oldest first: those that say something. */
function shownTexts(answers: readonly Answer[]): string[] {
  return answers.map(({ text }) => text).filter((text) => text !== "");
}

/** What `report` says after its header (`offset`), less a `worktree` child's worktree line. */
function reportBody(report: string, offset = 0, worktree?: SubagentWorktree): string {
  const body = report.slice(offset);
  return worktree ? body.replace(/\n\n\[worktree: [^\n]*\]$/, "") : body;
}

/**
 * The request id of a report in `child`'s parent, named by `answer`, the newest answer it
 * carries: one per answer, whichever reporter posts it, so `wait` can withdraw it.
 */
function reportRequestId(child: ConversationId, answer: EntryId): string {
  return `oppi-report:${child}:${answer}`;
}

function textOf(message: AssistantMessage | undefined): string {
  return (message?.content ?? [])
    .flatMap((part) => (part.type === "text" ? [part.text] : []))
    .join("");
}

/** A conversation's newest entry; 0 before its first. */
async function newestEntry(tx: Tx, conversationId: ConversationId): Promise<EntryId> {
  return (await tx.scanEntries({ conversationId }, 1)).items[0]?.id ?? (0 as EntryId);
}

/**
 * The newest answer of `record`'s child a report, `wait` or `spawn` took (`reported`). A record
 * from a server before has none, though its `spawn` may have returned answers: `floor` stands in.
 */
function takenUpTo(record: Child | undefined, floor: EntryId): EntryId {
  const reported = record?.reported;
  if (reported === undefined) return floor;
  return reported.reduce((newest, id) => (id > newest ? id : newest), 0 as EntryId);
}

/**
 * What child `conversationId` said that its parent has not read: its final answers after
 * `taken` (`takenUpTo`), oldest first, and `ended` when its newest assistant entry after them
 * failed (`failure`, its error) or was stopped (no `failure`).
 */
async function untaken(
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
async function lookAt(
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
async function awaitChange(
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
type RunningJob = { id: string; command: string; endsOnItsOwn: boolean };

/**
 * What `wakers`, a child's live pending wakers, are: its background jobs whose command still
 * runs (`running`), and whether any other waker is left (`others`): a reporter of the child (a
 * subagent of its own) or a finished job whose receipt is not delivered yet, each of which wakes
 * the child soon to answer again. A running job may never end (a dev server, a watcher), so
 * `wait` returns the child's answer once only running jobs are left, and a follower holds the
 * child's answers only while each running job ends on its own (`endsOnItsOwn`).
 */
async function wakerJobs(
  tx: Tx,
  conversationId: ConversationId,
  wakers: readonly TaskId[],
): Promise<{ running: RunningJob[]; others: boolean }> {
  let others = false;
  const jobTasks: TaskId[] = [];
  for (const id of wakers)
    if ((await tx.task(id))?.kind === SESSION_REPORTER_TASK) others = true;
    else jobTasks.push(id);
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
  const answer = answers.at(-1)?.id;
  if (answer === undefined)
    return { status: "running", checkpoint: { phase: "report", report: failed, after } };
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
    checkpoint: { phase: "report", report, textOffset: header.length, after, answer },
  };
}

/** What `wait` and `spawn` with `wait: true` add to the answer of a child whose jobs still run. */
function stillRunning(name: string, jobs: readonly RunningJob[], followed: boolean): string {
  const named = jobs
    .map(({ id, command }) => {
      const line = command.trimStart().split("\n", 1)[0]?.trimEnd() ?? "";
      return `job ${id} \`${line.length > 80 ? `${line.slice(0, 79)}…` : line}\``;
    })
    .join(", ");
  return (
    `[still running: ${named}. ${name} keeps running and answers again when its job ` +
    (followed
      ? "ends; that answer arrives as a follow-up message, so do not poll.]"
      : "ends, but that answer does not arrive on its own. wait returns at once while the job " +
        `runs, so wait again only after the job should have ended, or message ${name}.]`)
  );
}

/**
 * What `wait` or `spawn` returns for a child: what it `took` (`takeAnswers`), with `note` when
 * the newest answer it took is still the answer the note was made for. A newer answer came after
 * the child's turn on its job (the job ended), so the note would be wrong.
 */
function answerWithNote(
  took: Answer | undefined,
  note: { text: string; answer?: EntryId } | undefined,
): string {
  const text = took?.text ?? "(no answer yet)";
  return note !== undefined && took?.id === note.answer ? `${text}\n\n${note.text}` : text;
}

/**
 * How following a child ended for `wait` or `spawn`: why the caller cannot follow it, or the note
 * for an answer given while only jobs of its own still run. A parked `wait` keeps each child's in
 * its checkpoint.
 */
type Followed = { error?: string; note?: { text: string; answer?: EntryId }; park?: never };

/** A parked `wait` or foreground `spawn`: its rounds so far, and the children `wait` finished. */
type FollowCheckpoint = { round: number; done?: Record<string, Followed> };

/** A parked `wait` or foreground `spawn` until one of `signals` comes. */
function parkOn(signals: Array<SignalKey<unknown>>, checkpoint: FollowCheckpoint): ToolPark {
  // `Followed`'s optional fields are absent, never undefined: the checkpoint is JSON.
  return { kind: "sleep", signals, checkpoint: checkpoint as unknown as JsonValue };
}

/** The key under which a foreground spawn's task, settled, signals the call. */
const SPAWN_KEY = "spawn";

const COMPLETED = { status: "terminal", outcome: { status: "completed", result: null } } as const;

const SUBAGENT_TOOL = "subagent";

/**
 * What a `readOnly` child reads before its task. `bash` is not a sandbox: a command can still
 * write, so the line says so instead of promising more than the tools do.
 */
const READ_ONLY_PREFIX =
  "[Read-only subagent: you have `read` and `bash` only. `bash` is not a sandbox, so a command " +
  "can still change files: do not edit, commit, or run anything that writes.]";

/** `spawn`'s `worktree`: `"new"`, a branch request, or an existing worktree's id. */
function worktreeRequest(
  value: string | { branch: string; base?: string } | undefined,
): SubagentWorktreeRequest | undefined {
  if (value === undefined) return undefined;
  if (value === "new") return "new";
  if (typeof value === "string") return { id: value.trim() };
  return { branch: value.branch.trim(), ...(value.base ? { base: value.base } : {}) };
}

/**
 * Where a child's worktree stands: the one line it adds to `list` and to its answers, and the
 * progress its pill row shows (`noteProgress`).
 */
type WorktreeReport = { line: string; progress?: NonNullable<Child["progress"]> };

async function worktreeReport(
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
function noteProgress(record: Child | undefined, report: WorktreeReport | undefined): void {
  if (record && report?.progress) record.progress = report.progress;
}

/** `noteProgress` in a commit of its own, for a report whose commit does not touch the record. */
async function recordProgress(
  api: Pick<ToolExecutionApi, "commit" | "conversationId">,
  name: string,
  report: WorktreeReport | undefined,
  context: Context,
): Promise<void> {
  if (!report?.progress) return;
  await api.commit(async (tx) => {
    noteProgress((await tx.doc(Subagents, api.conversationId)).children[name], report);
  }, context);
}

/** The key under which a reporter's message, settled, signals it (`SubmissionSettled`). */
const DELIVER_KEY = "deliver";

/**
 * The submission a reporter makes of its message. `wait` submits the same draft to deliver a
 * message not delivered yet; the request id makes both one submission, which signals the reporter
 * when it settles, whichever submitted it.
 */
function messageDraft(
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
function aborted(signal: AbortSignal | undefined): Promise<never> {
  return new Promise((_, reject) => {
    if (!signal) reject(new Error("The server is stopping"));
    else if (signal.aborted) reject(signal.reason);
    else signal.addEventListener("abort", () => reject(signal.reason), { once: true });
  });
}

/** The live (not yet ended) reporters of `parent` for its child `child`. */
async function liveReporters(
  tx: Tx,
  parent: ConversationId,
  child: ConversationId,
): Promise<Array<TaskRecord<JsonValue, JsonValue, JsonValue>>> {
  const found: Array<TaskRecord<JsonValue, JsonValue, JsonValue>> = [];
  // A reporter parks while its message is delivered and while it follows the child.
  for (const status of ["pending", "running", "waiting", "sleeping"] as const) {
    let cursor;
    do {
      const page = await tx.scanTasks(
        { conversationId: parent, kind: SESSION_REPORTER_TASK, status },
        50,
        cursor,
      );
      for (const task of page.items)
        if ((task.input as ReporterInput).conversationId === child) found.push(task);
      cursor = page.next;
    } while (cursor);
  }
  return found;
}

/** The calling conversation's live reporters for `child` that have not delivered their message. */
async function undelivered(
  api: ToolExecutionApi,
  child: ConversationId,
  context: Context,
): Promise<Array<{ id: TaskId; input: ReporterInput }>> {
  return api.commit(
    async (tx) =>
      (await liveReporters(tx, api.conversationId, child)).flatMap((task) => {
        const phase = (task.state.checkpoint as { phase?: string } | undefined)?.phase;
        // A reporter Stop aborted must not have its message delivered after all.
        return phase === "deliver" && !task.abortRequested
          ? [{ id: task.id, input: task.input as ReporterInput }]
          : [];
      }),
    context,
  );
}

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
function defineReporter(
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
        const { report, textOffset: saved, after, answer } = reporter.state.checkpoint;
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
              ...sentBy({ sessionId, name }, "report", textOffset),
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

// The tool's description and parameters say what each action does; this adds only how answers
// arrive, which neither says.
const GUIDANCE =
  "A child's answers arrive as follow-up messages: do not poll for them. A child reports once " +
  "it is idle and its own background work that ends by itself has ended (its subagents, or " +
  "jobs started with a timeout or in the foreground); that one message carries every answer it " +
  "gave since its last report, oldest first. When it fails to answer your message, that " +
  "failure arrives at once, with any answers not reported yet; a failed run you did not cause " +
  "(on a job's result, say) arrives only with answers it held, once it settles. An answer " +
  "that wait returns does not arrive again. For work in another workspace, spawn with " +
  "workspace instead of oppi session create.";

type ReplyDetails = Record<string, JsonValue>;

function reply(
  text: string,
  details: ReplyDetails,
  isError = false,
): ToolExecutionResult<ReplyDetails> {
  return { output: [{ type: "text" as const, text }], details, ...(isError ? { isError } : {}) };
}

/**
 * The `oppi.sessions` extension over `host`, which finds Oppi's subagent host for a tool call's
 * execution env. The package's entry binds it to `oppiHost()`; tests bind their own.
 */
export function createDurableSessions(
  host: (env: ExecutionEnv | undefined) => DurableSessionsHost | undefined,
): Extension {
  const bound = (env: ExecutionEnv | undefined): DurableSessionsHost => {
    const current = host(env);
    if (!current) throw new Error("subagent is not available: the Oppi host is not bound");
    return current;
  };
  const children = async (
    api: ToolExecutionApi,
    context: Context,
  ): Promise<Readonly<Record<string, Child>>> =>
    (await api.snapshot(Subagents, api.conversationId, context))?.children ?? {};
  /** The child's Session; bound again when a crash came between the spawn commit and the bind. */
  const sessionIdOf = (api: ToolExecutionApi, name: string, child: Child): Promise<string> =>
    child.sessionId !== undefined
      ? Promise.resolve(child.sessionId)
      : bound(api.env).materialize({ conversationId: child.conversationId, name });
  const Reporter = defineReporter(bound);
  /**
   * One round of following child `name` (`conversationId`) of the caller until it is idle with
   * no background work of its own pending: idle alone may be an interim answer ("still waiting on
   * the job"), and the waker's receipt wakes it to answer again. Its `error` when the caller cannot
   * follow it. Idle with only jobs of its own still running is enough, as such a job may never
   * end: then `note` names them, for the child's newest answer then (`note.answer`). Otherwise
   * the key of `round` to park the call on until the child changes (`awaitChange`): the call's
   * abort (the parent's Stop) ends that wait, and a restart keeps it.
   */
  const follow = async (
    api: ToolExecutionApi,
    sessions: DurableSessionsHost,
    {
      name,
      conversationId,
      sessionId,
    }: { name: string; conversationId: ConversationId; sessionId: string },
    round: number,
    context: Context,
  ): Promise<Followed | { park: SignalKey<unknown> }> => {
    const refused = await sessions.checkChild(sessionId);
    if (refused !== undefined) return { error: refused };
    for (;;) {
      const outside = await lookAt(
        api,
        () => api.commit((tx) => newestEntry(tx, conversationId), context),
        sessions,
        conversationId,
        context,
      );
      const decided = await api.commit(
        async (tx): Promise<"again" | Followed | { park: SignalKey<unknown> }> => {
          const { busy, head, seen } = await childState(tx, conversationId, outside);
          const park = async (): Promise<{ park: SignalKey<unknown> }> => {
            const key = `${conversationId}:${round}`;
            await awaitChange(tx, api.conversationId, conversationId, api.taskId, { key, seen });
            return { park: ChildChanged.key(key) };
          };
          if (busy) return park();
          if (head !== outside.mark) return "again";
          const live = await liveTasks(tx, outside.wakers);
          let followed: Followed = {};
          if (live.length > 0) {
            const { running: jobs, others } = await wakerJobs(tx, conversationId, live);
            if (others) return park();
            // A reporter that follows the child reports its next answer to the caller. One that
            // only reports a failure to start (`report` without `after`) ends after it.
            const reported = (await liveReporters(tx, api.conversationId, conversationId)).some(
              (task) => {
                const checkpoint = task.state.checkpoint as { phase?: string; after?: EntryId };
                return (
                  !task.abortRequested &&
                  (checkpoint.phase === "deliver" ||
                    checkpoint.phase === "follow" ||
                    (checkpoint.phase === "report" && checkpoint.after !== undefined))
                );
              },
            );
            const answer = (await latestText(tx, conversationId))?.id;
            followed = {
              note: {
                text: stillRunning(name, jobs, reported),
                ...(answer === undefined ? {} : { answer }),
              },
            };
          }
          await awaitChange(tx, api.conversationId, conversationId, api.taskId);
          return followed;
        },
        context,
      );
      if (decided !== "again") return decided;
    }
  };
  /**
   * `wait` for child `name`: on the call's first run (`first`), it delivers the child's messages
   * whose reporters have not yet: such a message is not in the child, so the child can look idle
   * with the previous answer. Submitting a reporter's draft returns the reporter's submission (one
   * request id), which signals the reporter when it settles; the child runs it, so following the
   * child waits for its answer. Then one round of `follow`.
   */
  const waitFor = async (
    api: ToolExecutionApi,
    sessions: DurableSessionsHost,
    ids: { name: string; conversationId: ConversationId; sessionId: string },
    first: boolean,
    round: number,
    context: Context,
  ): Promise<Followed | { park: SignalKey<unknown> }> => {
    const { name, conversationId, sessionId } = ids;
    if (first) {
      const conversation = await api.conversation(conversationId, context);
      if (!conversation) return { error: `Subagent ${name} has no conversation.` };
      // The child is attached while they land, as their reporters attach it.
      for (const { id, input } of await undelivered(api, conversationId, context)) {
        const delivered = await sessions.activate(sessionId, () =>
          conversation.submit(messageDraft(id, input), context),
        );
        if ("failed" in delivered) {
          if (delivered.shuttingDown) await aborted(context.abortSignal);
          return { error: `Subagent ${name} could not start: ${delivered.failed}` };
        }
      }
    }
    return follow(api, sessions, ids, round, context);
  };
  const background = { ownership: { kind: "conversation" }, background: true } as const;

  const subagent = defineTool({
    name: SUBAGENT_TOOL,
    description:
      "Manage child sessions by name. spawn (name, task; optional agent, model, thinking, wait, " +
      "allowNestedDelegation, workspace, worktree, tools, excludeTools, readOnly) starts one: in the " +
      "background by default, its answer arrives later as a follow-up message; wait: true " +
      "instead returns every answer it gave, oldest first, once it has no background work of " +
      "its own pending. " +
      'worktree runs the child in a checkout of its own: "new" for a branch named after it, a ' +
      "{ branch } to create or adopt that branch, or an existing worktree id to adopt; work " +
      "that may land should use worktree, so the parent's checkout stays untouched. Those " +
      "children's answers and list rows also report their worktree, commits ahead and whether " +
      "they are dirty. spawn never removes the worktree it made; landing or the daily cleanup " +
      "does. workspace starts the child in another workspace, by id or unique name: in its " +
      "main checkout, or with worktree in a worktree of it. " +
      "Tools narrow only: tools and readOnly name an exact set (readOnly keeps read and bash, " +
      "and bash is not a sandbox), while excludeTools only removes the tools it names. " +
      "send (name, message; " +
      "followUp: true queues after its current answer instead of steering) messages one; its " +
      "answer arrives later as a follow-up message too, once the child is idle and its own " +
      "background work that ends by itself has ended, together with its other answers since " +
      "its last report. wait (names) blocks until they answered your messages and are idle with no " +
      "background work of their own pending, and returns every answer of theirs not reported " +
      "yet, oldest first, or else their latest. Neither waits for a child's own background " +
      "jobs that still run once it is idle: its answer then ends with a note naming them. stop " +
      "(name) aborts its current work; it stays usable. list shows every child.",
    parameters: obj({
      action: oneOf(["spawn", "send", "wait", "stop", "list"]),
      name: opt(str({ description: "The child, for spawn, send, and stop." })),
      names: opt(arr(str(), { description: "The children to wait for." })),
      task: opt(str({ description: "spawn: what the child should do." })),
      message: opt(str({ description: "send: the message." })),
      followUp: opt(bool({ description: "send: queue after the child's current answer." })),
      agent: opt(str({ description: "spawn: a saved Agent, by name or id." })),
      model: opt(str({ description: "spawn: provider/model; default: the Agent's or yours." })),
      thinking: opt(str({ description: "spawn: thinking level; default: the Agent's or yours." })),
      wait: opt(bool({ description: "spawn: wait for the child's answer and return it." })),
      allowNestedDelegation: opt(
        bool({ description: "spawn: let the child spawn children of its own." }),
      ),
      workspace: opt(
        str({
          description:
            "spawn: run the child in another workspace, by id or unique name; default: yours.",
        }),
      ),
      worktree: opt(
        union(
          [
            lit("new"),
            str({ description: "An existing worktree id (wt_…), to adopt it." }),
            obj({ branch: str(), base: opt(str()) }),
          ],
          {
            description:
              'spawn: run the child in its own worktree. "new" branches from your HEAD with a ' +
              "branch named after the child; { branch } creates or adopts that branch, based on " +
              '`base` or your HEAD; a "wt_…" id adopts that worktree of this workspace. With ' +
              "`workspace`, the worktree and the HEAD are that workspace's. Use it for work " +
              "that may land.",
          },
        ),
      ),
      tools: opt(
        arr(str(), { description: "spawn: only these tools; a child never gains one you lack." }),
      ),
      excludeTools: opt(arr(str(), { description: "spawn: never these tools." })),
      readOnly: opt(
        bool({
          description:
            "spawn: read and bash only, and the task says so. bash is not a sandbox: it can " +
            "still write.",
        }),
      ),
    }),
    // A rerun after a crash finds the same child, Session, and submissions; stop records its
    // decision before it aborts, so a rerun does not stop newer work.
    replay: "safe",
    async execute(args, api, context) {
      switch (args.action) {
        case "spawn":
          return spawn(args, api, context);
        case "send": {
          const name = args.name?.trim() ?? "";
          const child = (await children(api, context))[name];
          if (!child) return reply(`No subagent named ${name}.`, { name }, true);
          if (!args.message) return reply("send needs a message.", { name }, true);
          const sessions = bound(api.env);
          // Its reporter attaches the child when it delivers the message.
          const sessionId = await sessionIdOf(api, name, child);
          const whenBusy = args.followUp === true ? "followUp" : "steer";
          const requestId = `oppi-send:${sessions.storeId}:${api.conversationId}:${api.taskId}`;
          const parent = sessions.sender();
          const message = args.message;
          // A reporter delivers the message and reports its answer, keyed by this call so a
          // rerun creates no second one.
          await api.commit(async (tx) => {
            const state = await tx.doc(Subagents, api.conversationId);
            state.reporters ??= {};
            if (state.reporters[String(api.taskId)] !== undefined) return;
            state.reporters[String(api.taskId)] = await tx.createTask(
              Reporter,
              {
                conversationId: child.conversationId,
                sessionId,
                name,
                task: message,
                ...(parent ? { parent } : {}),
                send: { whenBusy, requestId },
              },
              background,
            );
          }, context);
          return reply(
            `Sent to ${name} (${whenBusy}). Its answer arrives later as a follow-up message; ` +
              "do not poll.",
            { name, conversationId: child.conversationId, sessionId, requestId },
          );
        }
        case "wait": {
          const names = args.names ?? (args.name ? [args.name] : []);
          if (names.length === 0) return reply("wait needs names.", {}, true);
          const known = await children(api, context);
          const found = names.flatMap((name) => {
            const child = known[name];
            return child ? [{ name, child }] : [];
          });
          const missing = names.filter((name) => !known[name]);
          if (missing.length)
            return reply(`No subagent named ${missing.join(", ")}.`, { missing }, true);
          const sessions = bound(api.env);
          // Earlier subagent calls of this round (a `send` in the same answer) take effect first.
          const slots = (await api.snapshot(LiveDoc, api.conversationId, context))?.tools ?? [];
          for (const slot of slots)
            if (
              slot.name === SUBAGENT_TOOL &&
              slot.taskId !== undefined &&
              slot.taskId < api.taskId &&
              slot.status !== "done"
            )
              await api.waitForTask(slot.taskId, context);
          // Parked until a child it follows changes; each run follows those not done yet.
          const parked = api.checkpoint as FollowCheckpoint | undefined;
          const round = (parked?.round ?? 0) + 1;
          const done: Record<string, Followed> = { ...parked?.done };
          const parks: Array<SignalKey<unknown>> = [];
          const outcomes = await Promise.all(
            found.map(async ({ name, child }) => {
              const sessionId = await sessionIdOf(api, name, child);
              const ids = { name, conversationId: child.conversationId, sessionId };
              const outcome =
                done[name] ?? (await waitFor(api, sessions, ids, !parked, round, context));
              if (outcome.park) {
                parks.push(outcome.park);
                return [];
              }
              done[name] = outcome;
              return [{ ids, name, ...outcome }];
            }),
          );
          if (parks.length > 0) return parkOn(parks, { round, done });
          const waited = outcomes.flat();
          // Only once every child is done: an answer taken (and its report withdrawn) is in
          // this call's result, so no abort or other child's error can lose it.
          const idle = waited.filter((result) => result.error === undefined);
          const answers = await takeAnswers(
            api,
            idle.map(({ name, ids }) => ({ name, conversationId: ids.conversationId })),
            context,
          );
          const reports = await Promise.all(
            waited.map((result) =>
              result.error === undefined
                ? worktreeReport(sessions, known[result.name]?.worktree)
                : undefined,
            ),
          );
          for (const [index, result] of waited.entries())
            await recordProgress(api, result.name, reports[index], context);
          const states = reports.map((report) => report?.line);
          const lines = waited.map((result, index) => {
            const line =
              result.error === undefined
                ? `${result.name}: ${answerWithNote(answers[idle.indexOf(result)], result.note)}`
                : `${result.name}: ${result.error}`;
            const state = states[index];
            return state ? `${line}\n[${state}]` : line;
          });
          const failed = waited.some((result) => result.error !== undefined);
          return reply(lines.join("\n\n"), { children: waited.map((r) => r.ids) }, failed);
        }
        case "stop": {
          const name = args.name?.trim() ?? "";
          const child = (await children(api, context))[name];
          if (!child) return reply(`No subagent named ${name}.`, { name }, true);
          const details = {
            name,
            conversationId: child.conversationId,
            ...(child.sessionId ? { sessionId: child.sessionId } : {}),
          };
          const conversation = await api.conversation(child.conversationId, context);
          if (!conversation) return reply(`Subagent ${name} has no conversation.`, details, true);
          // The commit that stores this call's token decides to abort; a rerun finds an earlier
          // decision and skips the abort, which may already have reached newer work.
          const decision = globalThis.crypto.randomUUID();
          if ((await api.memo<JsonValue>("stopped", decision, context)) === decision)
            await conversation.abort(context);
          return reply(`Stopped ${name}.`, details);
        }
        case "list": {
          const known = Object.entries(await children(api, context));
          if (known.length === 0) return reply("No subagents.", { children: [] });
          const sessions = bound(api.env);
          const rows = await Promise.all(
            known.map(async ([name, child]) => {
              const busy =
                (await api.snapshot(LiveDoc, child.conversationId, context))?.run !== undefined;
              const wakers = busy ? [] : await sessions.pendingWakers(child.conversationId);
              const waiting = (
                await Promise.all(wakers.map((id) => api.getTask(id, context)))
              ).some(isLive);
              const model = (await api.snapshot(AgentDoc, child.conversationId, context))?.model;
              const worktree = (await worktreeReport(sessions, child.worktree))?.line;
              return {
                line: [
                  name,
                  busy ? "working" : waiting ? "waiting on background work" : "idle",
                  `agent: ${child.agent ?? "none"}`,
                  `model: ${model ? `${model.provider}/${model.modelId}` : "default"}`,
                  `session: ${child.sessionId ?? "pending"}`,
                  ...(child.workspace ? [`workspace: ${child.workspace.name}`] : []),
                  ...(worktree ? [worktree] : []),
                ].join(" | "),
                ids: {
                  name,
                  conversationId: child.conversationId,
                  ...(child.sessionId !== undefined ? { sessionId: child.sessionId } : {}),
                },
              };
            }),
          );
          return reply(rows.map((row) => row.line).join("\n"), {
            children: rows.map((row) => row.ids),
          });
        }
      }
    },
  });

  async function spawn(
    args: {
      name?: string;
      task?: string;
      agent?: string;
      model?: string;
      thinking?: string;
      wait?: boolean;
      allowNestedDelegation?: boolean;
      workspace?: string;
      worktree?: string | { branch: string; base?: string };
      tools?: string[];
      excludeTools?: string[];
      readOnly?: boolean;
    },
    api: ToolExecutionApi,
    context: Context,
  ): Promise<ToolExecutionResult<ReplyDetails> | ToolPark> {
    const sessions = bound(api.env);
    const name = args.name?.trim();
    const task = args.task?.trim();
    if (!name) return reply("spawn needs a name.", {}, true);
    if (!task) return reply("spawn needs a task.", { name }, true);
    const request = worktreeRequest(args.worktree);
    if (typeof args.worktree === "string" && args.worktree.trim() === "")
      return reply(`worktree needs "new", a branch, or a worktree id.`, { name }, true);
    const call = String(api.taskId);
    const before = await api.snapshot(Subagents, api.conversationId, context);
    const rerun = before?.calls[call] === name;
    if (!rerun && before?.children[name])
      return reply(`${name} already exists; use send.`, { name }, true);
    const foreground = args.wait === true;
    const prompt = args.readOnly === true ? `${READ_ONLY_PREFIX}\n\n${task}` : task;
    // A rerun finds its child below; only a new spawn resolves where it runs and the Agent.
    const elsewhere =
      rerun || args.workspace === undefined
        ? undefined
        : await sessions.resolveWorkspace(args.workspace);
    const resolved = rerun
      ? undefined
      : await sessions.resolveAgent(
          {
            ...(elsewhere ? { workspaceId: elsewhere.id } : {}),
            ...(args.agent ? { agent: args.agent } : {}),
            ...(args.model ? { model: args.model } : {}),
            ...(args.thinking ? { thinking: args.thinking } : {}),
            ...(args.allowNestedDelegation ? { allowNestedDelegation: true } : {}),
            ...(args.tools ? { tools: args.tools } : {}),
            ...(args.excludeTools ? { excludeTools: args.excludeTools } : {}),
            ...(args.readOnly ? { readOnly: true } : {}),
          },
          await api.agent(context),
        );
    // The child's own checkout: planned and checked first, then provisioned. A rerun's child
    // already has the worktree its first run bound (or none): it is read from the record, never
    // provisioned again. A `"new"` spawn never adopts a worktree, so a rerun after a crash
    // before the child commit takes the next free branch; the orphaned untouched checkout is
    // clean and merged, and the daily safe cleanup removes it.
    const earlier = rerun ? before?.children[name] : undefined;
    let worktree: SubagentWorktree | undefined = earlier?.worktree;
    if (earlier === undefined && request !== undefined) {
      const plan = await sessions.planWorktree(request, name, call, elsewhere?.id);
      worktree = await sessions.provisionWorktree(plan, { call, adopt: request !== "new" });
    }
    const conversationId = await api.commit(async (tx) => {
      const state = await tx.doc(Subagents, api.conversationId);
      const existing = state.calls[call];
      const earlier = existing === undefined ? undefined : state.children[existing];
      if (earlier) return earlier.conversationId;
      if (!resolved) throw new Error(`Subagent ${name} spawn record disappeared`);
      if (Object.hasOwn(state.children, name)) throw new Error(`${name} already exists; use send.`);
      // First: it reads the task table, which a commit cannot do after a table write.
      await ensureSubagentWidget(tx, api.conversationId, SubagentWidget);
      // Foreground: the child belongs to this call, so aborting the call aborts it and the
      // parent stays busy until it is idle. Background: an anchor owns it.
      const owner = foreground
        ? api.taskId
        : await tx.createTask(Anchor, null, {
            ownership: { kind: "conversation" },
            background: true,
          });
      const child = await tx.createConversation({ ownership: { kind: "task", taskId: owner } });
      await resolved.apply(tx, child.id, worktree);
      state.children[name] = {
        conversationId: child.id,
        background: !foreground,
        reported: [],
        ...(resolved.agent ? { agent: resolved.agent } : {}),
        ...(resolved.icon ? { icon: resolved.icon } : {}),
        ...(elsewhere ? { workspace: elsewhere } : {}),
        ...(worktree ? { worktree } : {}),
      };
      state.calls[call] = name;
      return child.id;
    }, context);
    // A rerun or wake keeps the Session it bound, also one deleted since: as `sessionIdOf`.
    const sessionId = earlier?.sessionId ?? (await sessions.materialize({ conversationId, name }));
    await api.commit(async (tx) => {
      const child = (await tx.doc(Subagents, api.conversationId)).children[name];
      if (child && child.sessionId === undefined) child.sessionId = sessionId;
    }, context);
    await api.details({ name, conversationId, sessionId }, context);
    const parent = sessions.sender();

    if (!foreground) {
      // The reporter is created after the Session is bound, so the child never runs unattached.
      await api.commit(async (tx) => {
        const child = (await tx.doc(Subagents, api.conversationId)).children[name];
        if (!child) throw new Error(`Subagent ${name} spawn record disappeared`);
        if (child.reporter !== undefined) return;
        child.reporter = await tx.createTask(
          Reporter,
          { conversationId, sessionId, name, task: prompt, ...(parent ? { parent } : {}) },
          background,
        );
      }, context);
      const placed = earlier?.workspace ?? elsewhere;
      return reply(
        `Started ${name} (session ${sessionId})${placed ? ` in workspace ${placed.name}` : ""} ` +
          "in the background. Its answer arrives later as a follow-up message; do not poll.",
        { name, conversationId, sessionId, background: true },
      );
    }

    // A follow round's park carries a checkpoint; the delivery's does not.
    const following = api.checkpoint as FollowCheckpoint | undefined;
    const delivery = following
      ? undefined
      : await api.readSignal(SubmissionSettled, SPAWN_KEY, context);
    if (!following && delivery === undefined) {
      const requestId = `oppi-spawn:${api.taskId}`;
      const child = await api.conversation(conversationId, context);
      if (!child) throw new Error(`Subagent ${name} (${sessionId}) conversation disappeared`);
      const delivered = await sessions.activate(sessionId, () =>
        child.submit(
          {
            type: "input",
            content: prompt,
            requestId,
            notify: { taskId: api.taskId, key: SPAWN_KEY },
            ...sentBy(parent, "task"),
          },
          context,
        ),
      );
      if ("failed" in delivered) {
        if (delivered.shuttingDown) await aborted(context.abortSignal);
        throw new Error(`Subagent ${name} (${sessionId}) could not start: ${delivered.failed}`);
      }
      // Until the child settles its task, which signals this call (`notify`). A task submitted
      // by a release before parks has no `notify`, and submitting it again returns that record:
      // nothing would signal, so follow the child instead, which waits for it to be idle.
      const legacy = await api.commit(async (tx) => {
        const record = await tx.submissionByRequest(conversationId, requestId);
        return record !== undefined && record.notify === undefined;
      }, context);
      if (!legacy) return { kind: "sleep", signals: [SubmissionSettled.key(SPAWN_KEY)] };
    } else if (delivery !== undefined) {
      if (delivery.kind === "expired") throw new Error("A delivery without a deadline expired");
      const settled = delivery.value;
      if (settled.status !== "done" || settled.type !== "input")
        throw new Error(`Subagent ${name} (${sessionId}) did not answer: ${settled.status}`);
    }
    // Its answer to the task may be interim, given while a job of its own runs: as `wait`.
    const round = (following?.round ?? 0) + 1;
    const followed = await follow(
      api,
      sessions,
      { name, conversationId, sessionId },
      round,
      context,
    );
    if (followed.park) return parkOn([followed.park], { round });
    const { error, note } = followed;
    if (error !== undefined) throw new Error(`Subagent ${name} (${sessionId}): ${error}`);
    const [took] = await takeAnswers(api, [{ name, conversationId }], context);
    const report = await worktreeReport(
      sessions,
      (await api.snapshot(Subagents, api.conversationId, context))?.children[name]?.worktree,
    );
    await recordProgress(api, name, report, context);
    const state = report?.line;
    const answer = answerWithNote(took, note);
    return reply(state ? `${answer}\n\n[${state}]` : answer, {
      name,
      conversationId,
      sessionId,
    });
  }

  return defineExtension({
    name: "oppi.sessions",
    runtimes: ["host", "sandbox"],
    tools: [subagent],
    tasks: [Anchor, Reporter, SubagentWidget],
    sections: [section("sessions", () => GUIDANCE)],
  });
}

/** A conversation's newest assistant message that has text: what `wait` returns. */
async function latestText(
  tx: Tx,
  conversationId: ConversationId,
): Promise<{ id: EntryId; text: string } | undefined> {
  let cursor;
  do {
    const page = await tx.scanEntries({ conversationId }, 50, cursor);
    for (const entry of page.items) {
      const message = entry.model?.[0];
      if (message?.role !== "assistant") continue;
      const text = textOf(message as AssistantMessage);
      if (text) return { id: entry.id, text };
    }
    cursor = page.next;
  } while (cursor);
  return undefined;
}

/** The report of `child`'s `answer` a live reporter of `parent` decided on and has not posted. */
async function decidedReport(
  tx: Tx,
  parent: ConversationId,
  child: ConversationId,
  answer: EntryId,
): Promise<{ report: string; textOffset?: number } | undefined> {
  for (const task of await liveReporters(tx, parent, child)) {
    const checkpoint = task.state.checkpoint as Partial<ReportCheckpoint>;
    if (checkpoint.phase === "report" && checkpoint.answer === answer)
      return { report: checkpoint.report ?? "", textOffset: checkpoint.textOffset };
  }
  return undefined;
}

/**
 * What `wait` and `spawn` return for each of the idle `children`, taken in one commit just before
 * they return: everything of it the parent has not read, oldest first, and its newest answer.
 * That is the text of its newest report when that has not reached the parent, which is withdrawn,
 * then its untaken answers (`untaken`), the newest recorded as reported so no reporter decides to
 * post them afterwards. While `wait` runs the parent is busy, so a submitted report is still
 * queued: it is settled `withdrawn` and leaves the inbox, as `Harness.abortSubmission` does. A
 * report not submitted yet has its request id taken by a record already settled `withdrawn`, so
 * the reporter's submit returns that one. The parent reads each answer once: as the `wait`
 * result, or as the report when `wait` ends before this commit. With none of those, or for a
 * record from a server before (`takenUpTo`), the child's latest answer.
 */
async function takeAnswers(
  api: ToolExecutionApi,
  children: Array<{ name: string; conversationId: ConversationId }>,
  context: Context,
): Promise<Array<Answer | undefined>> {
  return api.commit(async (tx) => {
    // pi-durable refuses a table read after a table write in one commit: read everything first.
    const state = await tx.doc(Subagents, api.conversationId);
    const plans = [];
    for (const { name, conversationId } of children) {
      const record = state.children[name];
      if (record?.reported === undefined) {
        const took = await latestText(tx, conversationId);
        plans.push({ record, took, mark: took ? [took.id] : [] });
        continue;
      }
      const newest = takenUpTo(record, 0 as EntryId);
      const { answers } = await untaken(tx, conversationId, newest);
      // The newest take, when a report made it: withdrawn unless it reached the parent.
      const requestId = newest === 0 ? undefined : reportRequestId(conversationId, newest);
      const report =
        requestId === undefined
          ? undefined
          : await tx.submissionByRequest(api.conversationId, requestId);
      let withdrawn: string | undefined;
      if (report?.status === "queued") {
        const item = (await tx.doc(InboxDoc, api.conversationId)).items.find(
          (candidate) => candidate.id === report.id,
        );
        if (item && item.mode !== "write" && typeof item.content === "string")
          withdrawn = reportBody(
            item.content,
            agentMessageOrigin(item.entry?.kind, item.entry?.data)?.textOffset,
            record.worktree,
          );
      }
      // Recorded by an earlier `wait` and no reporter decided it: nothing to withdraw.
      const decided =
        requestId !== undefined && report === undefined
          ? await decidedReport(tx, api.conversationId, conversationId, newest)
          : undefined;
      if (decided) withdrawn = reportBody(decided.report, decided.textOffset, record.worktree);
      const text = [withdrawn, ...shownTexts(answers)].filter(Boolean).join(ANSWER_SEPARATOR);
      const last = answers.at(-1);
      const took = text ? { id: last?.id ?? newest, text } : await latestText(tx, conversationId);
      plans.push({ record, took, mark: last && [last.id], requestId, report, decided });
    }
    const results: Array<Answer | undefined> = [];
    for (const { record, took, mark, requestId, report, decided } of plans) {
      results.push(took);
      if (!record) continue;
      if (mark) record.reported = mark;
      if (report?.status === "queued") {
        tx.settleSubmission(report.id, { status: "unanswered", reason: "withdrawn" });
        const items = (await tx.doc(InboxDoc, api.conversationId)).items;
        const index = items.findIndex((item) => item.id === report.id);
        if (index >= 0) items.splice(index, 1);
      } else if (decided && requestId !== undefined)
        await tx.createSubmission({
          conversationId: api.conversationId,
          requestId,
          type: "input",
          status: "unanswered",
          reason: "withdrawn",
        });
    }
    return results;
  }, context);
}

const DurableSessions = createDurableSessions((env) => oppiHost().sessions(env));

/**
 * The plugin: `subagent` over the server's threads in durable sessions. `index.ts` is the
 * classic Pi extension of the same feature. A built-in: the plugin host skips the owner's copy of
 * this package and lets its classic ID stand for this one. Its chat view (`view.ts`) is the
 * subagents pill and page, under the extension's switch.
 */
export default definePlugin({ extension: DurableSessions, views: [subagentsView] });
