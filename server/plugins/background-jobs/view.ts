import {
  chat,
  defineView,
  oppiHost,
  ViewError,
  type Context,
  type ConversationId,
  type DocumentReader,
  type ScreenStatus,
  type ScreenSummary,
  type TaskId,
  type ViewConversation,
  type ViewItemRow,
  type ViewRow,
  type ViewSection,
  type ViewTarget,
} from "oppi/v1";
import { DurableJobs, type Job } from "./contract.js";
import { displayCommand, displayLines } from "./jobs.js";
import { readTrees, signalTree, type ListeningPort, type ProcessInfo } from "./processes.js";

// The jobs view of a durable chat: a process manager for what the chat started. A pill by the
// composer counts the jobs that run and the failures the person has not seen; the page lists each
// running job (its background jobs, and a `bash` call still in the foreground) with its CPU,
// memory and listening ports, Stop and Kill, and the jobs that finished, until cleared.
//
// It is drawn from the saved job list (`DurableJobs`) whenever someone looks, so it needs no
// restore after a restart. Output and processes are memory: the runner registers itself in
// `runningJobs`, and the processes are sampled only while the page is on screen (`watch`, never
// for the pill), and only for the processes the chat's jobs started. The classic extension
// (`index.ts`) keeps its widget; a Classic chat has no chat views.

/** A running job's output as its runner holds it: the last 64,000 characters, and how many came before. */
export type LiveOutput = { output: string; truncated: boolean; dropped: number };

/** A runner that runs now, in this server process. */
export interface RunningJob {
  /** The chat it runs for (`chatKey`). */
  readonly chat: string;
  readonly jobId: string;
  /** The output it holds; read, never copied into a document. */
  output(): LiveOutput;
  /** The processes its command runs as now (`oppiHost().execPids`); none in a sandbox. */
  pids(): readonly number[];
}

/**
 * Every running runner of this process, by chat and task (`runnerKey`): the view's output and
 * process roots. Each chat's store numbers its own conversations and tasks from 1, so two chats'
 * runners share a task id (and a conversation id) all the time: a key without the chat would
 * hand one chat another's processes.
 */
export const runningJobs = new Map<string, RunningJob>();

/**
 * Which chat a conversation is, across stores: its Oppi session's id. Without one (a bare
 * Harness, no Oppi server) its conversation id, unique within that one store.
 */
export async function chatKey(
  api: DocumentReader & { readonly conversationId: ConversationId },
  context: Context,
): Promise<string> {
  let sessionId: string | undefined;
  try {
    sessionId = (await oppiHost().sessionName(api, context))?.sessionId;
  } catch {
    // Outside an Oppi server.
  }
  return sessionId ? sessionChat(sessionId) : `conversation:${api.conversationId}`;
}

function sessionChat(sessionId: string): string {
  return `session:${sessionId}`;
}

/** The key of the runner of `taskId` in `chat`. */
export function runnerKey(chat: string, taskId: TaskId): string {
  return `${chat}/${taskId}`;
}

/** How much of a running job's output the view reads: a tail shows at most 480 characters. */
const LIVE_TAIL_CHARS = 16_384;
/** A tail: the last lines of output, within a budget the page affords per job. */
const TAIL_LINES = 8;
const TAIL_CHARS = 480;
/** A title is one line on a phone, beside the count and Stop. */
const TITLE_CHARS = 32;
/** The finished jobs the page lists, newest first; the rest wait behind them until cleared. */
const FINISHED_SHOWN = 20;
/** The processes a job's detail lists, its roots first. */
const PROCESSES_SHOWN = 8;
/** How often an open page samples its processes and reads new output. */
const SAMPLE_MS = 2_000;

function clamp(value: string, chars: number): string {
  const characters = Array.from(value);
  return characters.length <= chars ? value : `${characters.slice(0, chars - 1).join("")}…`;
}

/**
 * The last lines of a job's output, plain, cut at a character budget from the front. Escape codes
 * are removed, and a progress line that redraws itself with a carriage return shows its latest
 * state.
 */
export function outputTail(output: string | undefined): string | undefined {
  const tail = displayLines(output ?? "")
    .slice(-TAIL_LINES)
    .join("\n");
  if (!tail) return undefined;
  const characters = Array.from(tail);
  return characters.length <= TAIL_CHARS
    ? tail
    : `…${characters.slice(characters.length - TAIL_CHARS + 1).join("")}`;
}

const LEADING_CD = /^cd\s+(?:"[^"]*"|'[^']*'|[^\s;&|]+)\s*(?:&&|;)\s*/u;
/** A word that ends the command proper: a pipe, a list operator, or a redirect. */
const SHELL_OPERATOR = /^(?:\|\|?|&&?|;|\d*[<>])/u;

/** A path is named by its file: `~/tools/scripts/build.ts` is `build.ts`. */
function pathLeaf(word: string): string {
  return word.split("/").length > 2 ? (word.split("/").at(-1) ?? word) : word;
}

/**
 * What a job is called: the program and its first plain arguments, one short line. A leading
 * `cd <dir> &&` is where the shell starts, not what runs, and everything from the first option,
 * pipe, or redirect on is detail the full output's view carries.
 */
export function commandTitle(command: string): string {
  let rest = displayCommand(command);
  for (let match = LEADING_CD.exec(rest); match && match[0].length < rest.length;) {
    rest = rest.slice(match[0].length);
    match = LEADING_CD.exec(rest);
  }
  const words = rest.match(/(?:[^\s"']+|"[^"]*"|'[^']*')+/gu) ?? [];
  const title: string[] = [];
  let skipping = true;
  for (const word of words) {
    if (SHELL_OPERATOR.test(word)) break;
    // Leading `NAME=value` words configure the program; they are not it.
    if (skipping && /^[A-Za-z_]\w*=/u.test(word)) continue;
    // The program, then arguments up to the first option.
    if (!skipping && (word.startsWith("-") || title.length >= 3)) break;
    skipping = false;
    const cut = word.endsWith(";");
    title.push(pathLeaf(cut ? word.slice(0, -1) : word));
    if (cut) break;
  }
  return clamp(title.join(" ") || displayCommand(command), TITLE_CHARS);
}

/** A process as `ps` words it, its program named by its file: `python3 -m http.server 0`. */
function processName(command: string): string {
  const [program = "", ...args] = command.split(" ");
  return clamp([leaf(program), ...args].join(" "), 40);
}

function leaf(path: string): string {
  return path.replace(/\/+$/u, "").split("/").at(-1) || path;
}

/** `1.2 GB`, `12 MB`, `9.8 MB`, `640 KB`. */
export function formatBytes(bytes: number): string {
  const units = ["KB", "MB", "GB", "TB"];
  let value = bytes / 1024;
  let unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return `${value < 10 && unit > 0 ? value.toFixed(1) : Math.round(value)} ${units[unit]}`;
}

/** How long something ran: `14s`, `2m 14s`, `1h 5m`. */
export function formatDuration(ms: number): string {
  const total = Math.max(0, Math.floor(ms / 1000));
  if (total < 60) return `${total}s`;
  const minutes = Math.floor(total / 60);
  if (minutes < 60) return `${minutes}m ${total % 60}s`;
  return `${Math.floor(minutes / 60)}h ${minutes % 60}m`;
}

/** Time left before a timeout kills a job, in words: `kills in 4m`, `kills in 1h 5m`. */
function killsIn(ms: number): string {
  if (ms <= 0) return "timing out";
  const minutes = Math.floor(ms / 60_000);
  if (minutes < 1) return "kills in <1m";
  return `kills in ${minutes < 60 ? `${minutes}m` : `${Math.floor(minutes / 60)}h ${minutes % 60}m`}`;
}

/** A job as the page shows it. */
interface ShownJob {
  id: string;
  command: string;
  cwd: string;
  status: Job["status"];
  startedAt: number;
  endedAt?: number;
  exitCode: number | null;
  /** A `bash` call still waiting in the foreground, not a background job. */
  foreground: boolean;
  /** The person sent it a signal from this view; it has not ended yet. */
  stopping: boolean;
  timeoutAt?: number;
  tail?: string;
  /** Its processes as last sampled, roots first; none while nobody looks, or in a sandbox. */
  processes?: ProcessInfo[];
}

export interface JobsState {
  sessionId: string;
  /** Running jobs, oldest first, then finished ones, newest first. */
  jobs: ShownJob[];
  /** Finished jobs that failed since the person last had the page open. */
  unseenFailed: number;
  /** When it was read: a timeout's words count down from it. */
  at: number;
  /** The host paired devices reach this server at (`oppiHost().deviceHost`), for Open. */
  deviceHost?: string;
}

const FAILED: ReadonlySet<Job["status"]> = new Set(["failed", "timed_out", "interrupted"]);

/** A job's processes as an open page last sampled them, by chat (`chatKey`), then job. */
const samples = new Map<string, { watchers: number; trees: Map<string, ProcessInfo[]> }>();

/** The host paired devices reach this server at; none outside an Oppi server. */
async function deviceHost(): Promise<string | undefined> {
  try {
    return await oppiHost().deviceHost();
  } catch {
    return undefined;
  }
}

function conversationOf(target: ViewTarget): ViewConversation | undefined {
  return target.scope === "session" ? target.conversation : undefined;
}

/** Whether a finished job is still listed: backgrounded, kept by this view, not cleared. */
function listedFinished(job: Job): boolean {
  return (
    job.decision === "background" &&
    job.status !== "running" &&
    job.tail !== undefined &&
    !job.cleared
  );
}

/** The chat a view's target is: its session. */
function chatOf(target: ViewTarget): string | undefined {
  return target.scope === "session" ? sessionChat(target.sessionId) : undefined;
}

/** `chat`'s runner of `job`, never another chat's that shares its task id. */
function runnerOf(chat: string, job: Job): RunningJob | undefined {
  return runningJobs.get(runnerKey(chat, job.taskId));
}

/** A runner's root pids, or none when it does not run here. */
function rootsOf(chat: string, job: Job): readonly number[] {
  return runnerOf(chat, job)?.pids() ?? [];
}

/**
 * Samples the processes of a chat's running jobs into `samples`, then calls `changed`. The roots
 * are the chat's own runners' (`runningJobs`), so a sample reads no document.
 */
async function sample(chat: string): Promise<void> {
  const entry = samples.get(chat);
  if (!entry) return;
  const roots = new Map<string, readonly number[]>();
  for (const runner of runningJobs.values())
    if (runner.chat === chat) roots.set(runner.jobId, runner.pids());
  const trees = await readTrees(roots, { ports: true });
  // The last watch may have stopped while it read.
  if (samples.get(chat) === entry) entry.trees = trees;
}

async function load(
  target: ViewTarget,
  summary: boolean,
  context: Context,
): Promise<JobsState | undefined> {
  const conversation = conversationOf(target);
  if (!conversation || target.scope !== "session") return undefined;
  const saved = await conversation.snapshot(DurableJobs, conversation.conversationId, context);
  const jobs = saved?.jobs ?? [];
  const running = jobs.filter((job) => job.status === "running" && job.decision !== "foreground");
  const finished = jobs.filter(listedFinished);
  // Nothing backgrounded to show: no view, so no pill. A `bash` call in the foreground alone
  // does not make one; it is listed only beside background jobs.
  if (!running.some((job) => job.decision === "background") && finished.length === 0)
    return undefined;
  const seenAt = saved?.seenAt ?? 0;
  let unseenFailed = finished.filter(
    (job) => FAILED.has(job.status) && (job.endedAt ?? 0) > seenAt,
  ).length;
  // The page on screen is the person seeing it: what failed is seen, and the pill stops counting
  // it. The pill's own read (`summary`) sees nothing.
  if (!summary && unseenFailed > 0) {
    await conversation.commit(async (tx) => {
      (await tx.doc(DurableJobs, conversation.conversationId)).seenAt = Date.now();
    }, context);
    unseenFailed = 0;
    jobsView.changed({ target: { scope: "session", sessionId: target.sessionId } });
  }
  const chat = sessionChat(target.sessionId);
  const trees = summary ? undefined : samples.get(chat)?.trees;
  const shown: ShownJob[] = [
    ...running.sort((a, b) => a.startedAt - b.startedAt),
    ...finished.sort((a, b) => (b.endedAt ?? 0) - (a.endedAt ?? 0)).slice(0, FINISHED_SHOWN),
  ].map((job) => {
    const live = job.status === "running" ? runnerOf(chat, job)?.output() : undefined;
    const processes = trees?.get(job.id);
    return {
      id: job.id,
      command: job.command,
      cwd: job.cwd,
      status: job.status,
      startedAt: job.startedAt,
      ...(job.endedAt === undefined ? {} : { endedAt: job.endedAt }),
      exitCode: job.exitCode,
      foreground: job.decision !== "background",
      stopping: job.status === "running" && (job.signal !== undefined || job.cancelRequested),
      ...(job.status === "running" && job.timeout !== undefined
        ? { timeoutAt: job.startedAt + job.timeout * 1000 }
        : {}),
      ...(() => {
        const tail = live ? outputTail(live.output.slice(-LIVE_TAIL_CHARS)) : job.tail;
        return tail ? { tail } : {};
      })(),
      ...(processes ? { processes } : {}),
    };
  });
  // Only a port someone can open needs the host: never for the pill.
  const wide = shown.some((job) =>
    job.processes?.some((info) => info.ports.some((p) => !p.loopback)),
  );
  const host = wide ? await deviceHost() : undefined;
  return {
    sessionId: target.sessionId,
    jobs: shown,
    unseenFailed,
    at: Date.now(),
    ...(host ? { deviceHost: host } : {}),
  };
}

/** `proc://<id>` beside the chat: all the output the runner keeps, or the delivered result. */
function outputLink(sessionId: string, job: string): string {
  return `oppi://read?session=${encodeURIComponent(sessionId)}&url=${encodeURIComponent(`proc://${job}`)}`;
}

/** CPU, memory and ports of `processes` together: `0.4% · 12 MB · :5173`. */
function usage(processes: readonly ProcessInfo[]): string[] {
  const cpu = processes.reduce((sum, info) => sum + info.cpu, 0);
  const rss = processes.reduce((sum, info) => sum + info.rss, 0);
  const ports = listening(processes);
  return [
    `${cpu.toFixed(1)}%`,
    formatBytes(rss),
    ...(ports.length > 0 ? [ports.map(({ port }) => `:${port}`).join(" ")] : []),
  ];
}

/** The ports `processes` listen on, ascending: loopback only when no process binds it wider. */
function listening(processes: readonly ProcessInfo[]): ListeningPort[] {
  const ports = new Map<number, boolean>();
  for (const { port, loopback } of processes.flatMap((info) => info.ports))
    ports.set(port, (ports.get(port) ?? true) && loopback);
  return [...ports].map(([port, loopback]) => ({ port, loopback })).sort((a, b) => a.port - b.port);
}

/**
 * A listening port's row in a job's detail. A port another device can reach opens on the host
 * that device reaches this server at, the one its invite names; never the device's own
 * localhost. A port bound to loopback only, or one with no such host to name, shows without Open.
 */
export function portRow(jobId: string, { port, loopback }: ListeningPort, host?: string): ViewRow {
  const id = `${jobId}.port${port}`;
  if (loopback)
    return { kind: "text", id, text: `Port ${port} · localhost only`, style: "footnote" };
  if (!host) return { kind: "text", id, text: `Port ${port}`, style: "footnote" };
  const bare = host.includes(":") && !host.startsWith("[");
  const authority = `${bare ? `[${host}]` : host}:${port}`;
  return { kind: "button", id, title: `Open ${authority}`, url: `http://${authority}` };
}

function runningRow(job: ShownJob, state: JobsState): ViewItemRow {
  const processes = job.processes ?? [];
  const root = processes[0];
  const ports = listening(processes);
  const notes = [
    ...(job.foreground ? ["bash call in the foreground"] : []),
    ...(job.timeoutAt === undefined ? [] : [killsIn(job.timeoutAt - state.at)]),
  ];
  const detail: ViewRow[] = [
    {
      kind: "text",
      id: `${job.id}.tail`,
      text: job.tail ?? "No output yet",
      mono: true,
      style: "footnote",
    },
    // Each process, its usage, and Kill: the person can end one that ignores Stop.
    ...processes.slice(0, PROCESSES_SHOWN).map((info): ViewItemRow => ({
      kind: "item",
      id: `${job.id}.pid${info.pid}`,
      title: `${info.pid} ${processName(info.command)}`,
      status: { text: usage([info]).join(" · "), tone: "secondary" },
      action: { id: "kill", values: { job: job.id, pid: String(info.pid), started: info.started } },
    })),
    ...ports.map((port) => portRow(job.id, port, state.deviceHost)),
    {
      kind: "item",
      id: `${job.id}.output`,
      title: "Full output",
      symbol: "doc.text",
      link: outputLink(state.sessionId, job.id),
    },
  ];
  const status: ScreenStatus = {
    text: [
      job.stopping ? "Stopping" : "Running",
      leaf(job.cwd),
      ...(processes.length > 0 ? usage(processes) : []),
    ].join(" · "),
    tone: job.stopping ? "warning" : "accent",
  };
  return {
    kind: "item",
    id: job.id,
    title: commandTitle(job.command),
    symbol: "terminal",
    ...(notes.length > 0 ? { subtitle: notes.join(" · ") } : {}),
    status,
    since: job.startedAt,
    // The root as shown: Stop refuses when the pid now names another process.
    action: {
      id: "stop",
      values: {
        job: job.id,
        ...(root ? { pid: String(root.pid), started: root.started } : {}),
      },
    },
    detail,
  };
}

/** How a finished job ended: `exit 1`, `stopped`, `timed out`. */
function outcome(job: ShownJob): { text: string; tone: ScreenStatus["tone"] } {
  if (job.status === "cancelled") return { text: "stopped", tone: "warning" };
  if (job.status === "timed_out") return { text: "timed out", tone: "warning" };
  if (job.status === "interrupted") return { text: "interrupted", tone: "danger" };
  const text = job.exitCode === null ? "failed" : `exit ${job.exitCode}`;
  return { text, tone: job.status === "completed" ? "success" : "danger" };
}

function finishedRow(job: ShownJob, state: JobsState): ViewItemRow {
  const ended = outcome(job);
  const ran = job.endedAt === undefined ? [] : [formatDuration(job.endedAt - job.startedAt)];
  return {
    kind: "item",
    id: job.id,
    title: commandTitle(job.command),
    symbol: "terminal",
    status: { text: [ended.text, ...ran].join(" · "), tone: ended.tone },
    detail: [
      {
        kind: "text",
        id: `${job.id}.tail`,
        text: job.tail ?? "No output",
        mono: true,
        style: "footnote",
      },
      {
        kind: "item",
        id: `${job.id}.output`,
        title: "Full output",
        symbol: "doc.text",
        link: outputLink(state.sessionId, job.id),
      },
    ],
  };
}

/** The pill: how many jobs run, and the failures not seen yet. */
function summaryOf(state: JobsState): ScreenSummary {
  const running = state.jobs.filter((job) => job.status === "running" && !job.foreground);
  const finished = state.jobs.filter((job) => job.status !== "running").length;
  const words = running.length > 0 ? `${running.length} running` : `${finished} finished`;
  return {
    title: "Jobs",
    symbol: "terminal",
    status: {
      text: state.unseenFailed > 0 ? `${words} · ${state.unseenFailed} failed` : words,
      tone: state.unseenFailed > 0 ? "danger" : running.length > 0 ? "accent" : "secondary",
    },
    ...(running.length > 0 ? { since: Math.min(...running.map((job) => job.startedAt)) } : {}),
  };
}

/**
 * The job `values.job` names in `conversation`, while it runs; a refusal in words otherwise.
 */
async function runningJob(
  conversation: ViewConversation,
  values: Readonly<Record<string, string | boolean>>,
  context: Context,
): Promise<Job> {
  const id = String(values.job ?? "");
  const job = (
    await conversation.snapshot(DurableJobs, conversation.conversationId, context)
  )?.jobs.find((candidate) => candidate.id === id);
  if (job?.status !== "running") throw new ViewError(`${id || "That job"} is not running.`);
  return job;
}

/** Records the person's signal on a job that runs, so it reports itself cancelled when it ends. */
async function markSignal(
  conversation: ViewConversation,
  jobId: string,
  signal: "SIGTERM" | "SIGKILL",
  context: Context,
): Promise<void> {
  await conversation.commit(async (tx) => {
    const job = (await tx.doc(DurableJobs, conversation.conversationId)).jobs.find(
      (candidate) => candidate.id === jobId,
    );
    if (job?.status === "running") job.signal = signal;
  }, context);
}

/**
 * Asks for job `jobId`'s kill as `background_job cancel` does: it marks the job, if it still runs,
 * and the job's runner, which watches the list, kills its process group. False when it does not
 * run.
 */
export async function requestJobStop(
  conversation: Pick<ViewConversation, "conversationId" | "commit">,
  jobId: string,
  context: Context,
): Promise<boolean> {
  return conversation.commit(async (tx) => {
    const current = (await tx.doc(DurableJobs, conversation.conversationId)).jobs.find(
      (item) => item.id === jobId,
    );
    if (current?.status !== "running") return false;
    current.cancelRequested = true;
    return true;
  }, context);
}

const GONE = "That process has ended, or its pid now belongs to another program.";

export const jobsView = defineView<JobsState>({
  id: "background-jobs",
  title: "Jobs",
  icon: "terminal",
  placement: chat({ size: "wide" }),
  load: ({ target, summary }, _previous, context) => load(target, summary === true, context),
  page: (state) => {
    const running = state.jobs.filter((job) => job.status === "running");
    const finished = state.jobs.filter((job) => job.status !== "running");
    const sections: ViewSection[] = [];
    if (running.length > 0)
      sections.push({
        id: "running",
        header: "Running",
        rows: running.map((job) => runningRow(job, state)),
      });
    if (finished.length > 0)
      sections.push({
        id: "finished",
        header: "Finished",
        collapsed: true,
        rows: [
          ...finished.map((job) => finishedRow(job, state)),
          { kind: "button", id: "clear", action: "clear" },
        ],
      });
    return { title: "Jobs", summary: summaryOf(state), sections };
  },
  actions: {
    stop: {
      title: "Stop",
      role: "destructive",
      pending: "Stopping…",
      confirm: {
        title: "Stop this job?",
        message: "Its processes get SIGTERM and may clean up first.",
        button: "Stop",
      },
      run: async ({ values }, { at }, context) => {
        const conversation = conversationOf(at.target);
        const chat = chatOf(at.target);
        if (!conversation || !chat) throw new ViewError("This chat has no jobs.");
        const job = await runningJob(conversation, values, context);
        // This chat's own runner's processes: never another chat's that shares its task id.
        const roots = rootsOf(chat, job);
        // A sandbox job's processes run in its VM: it stops as `background_job cancel` stops it.
        if (roots.length === 0) {
          if (!(await requestJobStop(conversation, job.id, context)))
            throw new ViewError(`${job.id} is not running.`);
          return;
        }
        // The root as the page showed it, which the first sample writes on the row: until then
        // there is nothing to check the tree against, so Stop waits for it.
        if (typeof values.pid !== "string" || typeof values.started !== "string")
          throw new ViewError("Still reading this job; try again.");
        const shown = { pid: Number(values.pid), started: values.started };
        // The root as the page showed it must still be the job's: then its whole tree gets it.
        if (!roots.includes(shown.pid)) throw new ViewError(GONE);
        const sent = await signalTree(roots, shown, "SIGTERM", {
          before: () => markSignal(conversation, job.id, "SIGTERM", context),
        });
        if (sent === "refused") throw new ViewError(GONE);
      },
    },
    kill: {
      title: "Kill",
      role: "destructive",
      pending: "Killing…",
      confirm: {
        title: "Kill this process?",
        message:
          "It and the processes it started get SIGKILL and end at once, without cleaning up.",
        button: "Kill",
      },
      run: async ({ values }, { at }, context) => {
        const conversation = conversationOf(at.target);
        const chat = chatOf(at.target);
        if (!conversation || !chat) throw new ViewError("This chat has no jobs.");
        const job = await runningJob(conversation, values, context);
        const pid = Number(values.pid);
        if (!Number.isInteger(pid) || typeof values.started !== "string") throw new ViewError(GONE);
        const roots = rootsOf(chat, job);
        const sent = await signalTree(roots, { pid, started: values.started }, "SIGKILL", {
          // Killing the job's own process ends the job.
          before: async ({ root }) => {
            if (root) await markSignal(conversation, job.id, "SIGKILL", context);
          },
        });
        if (sent === "refused") throw new ViewError(GONE);
      },
    },
    clear: {
      title: "Clear Finished",
      pending: "Clearing…",
      run: async (_input, { at }, context) => {
        const conversation = conversationOf(at.target);
        if (!conversation) throw new ViewError("This chat has no jobs.");
        await conversation.commit(async (tx) => {
          for (const job of (await tx.doc(DurableJobs, conversation.conversationId)).jobs)
            if (listedFinished(job)) {
              job.cleared = true;
              delete job.tail;
            }
        }, context);
      },
    },
  },
  // While the page is on screen: sample its jobs' processes, and draw it again with them and
  // with new output, every 2 seconds. The pill's watch (`summary`) samples nothing: a job's
  // start and end draw the pill (`jobsView.changed`), and its count is the app's.
  watch: ({ target, summary }, changed) => {
    const id = chatOf(target);
    if (summary || id === undefined) return () => undefined;
    const entry = samples.get(id) ?? { watchers: 0, trees: new Map<string, ProcessInfo[]>() };
    entry.watchers++;
    samples.set(id, entry);
    let stopped = false;
    const tick = (): void => {
      void sample(id).then(() => {
        if (!stopped) changed();
      });
    };
    tick();
    const timer = setInterval(tick, SAMPLE_MS);
    timer.unref?.();
    return () => {
      stopped = true;
      clearInterval(timer);
      if (--entry.watchers === 0 && samples.get(id) === entry) samples.delete(id);
    };
  },
});
