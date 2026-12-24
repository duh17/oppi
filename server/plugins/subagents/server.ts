import { arr, bool, lit, obj, opt, str, union } from "oppi/v1/schema";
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
  type EntryId,
  type ExecutionEnv,
  type Extension,
  type JsonValue,
  type SignalKey,
  type TaskId,
  type TaskRecord,
  type ToolExecutionApi,
  type ToolExecutionResult,
  type ToolPark,
  type Tx,
  type SubagentWorktreeRequest,
} from "oppi/v1";
import { agentMessageOrigin, sentBy } from "../../src/shared/agent-message.js";
import { Subagents, ensureSubagentWidget, type Child, type SubagentWorktree } from "./contract.js";
import {
  ANSWER_SEPARATOR,
  aborted,
  awaitChange,
  defineReporter,
  lookAt,
  messageDraft,
  newestEntry,
  noteProgress,
  reportBody,
  reportRequestId,
  shownTexts,
  takenUpTo,
  textOf,
  untaken,
  wakerJobs,
  worktreeReport,
  type Answer,
  type ReportCheckpoint,
  type ReporterInput,
  type RunningJob,
  type WorktreeReport,
} from "./reporter.js";
import { ChildChanged, childState, isLive, liveTasks } from "./wakers.js";
import { subagentsView } from "./view.js";
import { SubagentWidget } from "./widget.js";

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

/**
 * Ends once the calls `on` have. A `wait` parks on it, as a call can park only on tasks it owns:
 * waiting in its own run would keep the VM of the script that made it for as long as a child
 * works, and the child's own scripts may be in line for one (`codemodeScriptSandbox`).
 */
const EarlierCalls = defineTask<{ on: TaskId[] }, { phase: "wait" | "done" }, null>({
  name: "oppi.subagent-earlier-calls",
  version: 1,
  initial: () => ({ phase: "wait" }),
  phases: {
    wait: (task, runtime, context) =>
      runtime.commit(
        () => ({
          status: "waiting",
          checkpoint: { phase: "done" },
          on: task.input.on,
          policy: "allSettled",
        }),
        context,
      ),
    done: (_task, runtime, context) =>
      runtime.commit(
        () => ({ status: "terminal", outcome: { status: "completed", result: null } }),
        context,
      ),
  },
  abort: (_task, runtime, context) =>
    runtime.commit(() => ({ status: "terminal", outcome: { status: "aborted" } }), context),
});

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

/**
 * The subagent tools' namespace: the old single tool's name, so an allowlist that names
 * `subagent` (a saved Agent's, a spawn's `tools`) grants every one of them. Each action is a tool
 * of its own, `subagent__<action>`, which a request offering codemode leaves to scripts.
 */
const SUBAGENT_NAMESPACE = {
  name: "subagent",
  description: "Child sessions: spawn, message, wait for, stop and list them by name.",
  instructions:
    'A child starts in your folder, or with worktree in a checkout of its own: "new" for a ' +
    "branch named after it, a { branch } to create or adopt that branch (from base or your " +
    "HEAD), or an existing worktree id (wt_…) to adopt. Work that may land should use worktree, " +
    "so your checkout stays untouched; spawn never removes the worktree it made, landing or the " +
    "daily cleanup does. Those children's answers and list rows also report their worktree, " +
    "commits ahead and whether they are dirty. workspace starts the child in another workspace, " +
    "by id or unique name: in its main checkout, or with worktree in a worktree of it. Tools " +
    "narrow only: tools and readOnly name an exact set (readOnly keeps read and bash, and bash " +
    "is not a sandbox), excludeTools only removes the tools it names; naming a namespace in " +
    "tools gives its tools. Neither send nor wait waits for a child's own background jobs that " +
    "still run once it is idle: its answer then ends with a note naming them.",
} as const;

/** The installed name of the subagent tool of `action`. */
function subagentTool(action: "spawn" | "send" | "wait" | "stop" | "list"): string {
  return `${SUBAGENT_NAMESPACE.name}__${action}`;
}

/** Every subagent tool's name: a `wait` waits for the earlier calls of its round to these. */
const SUBAGENT_TOOLS: ReadonlySet<string> = new Set(
  (["spawn", "send", "wait", "stop", "list"] as const).map(subagentTool),
);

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

// The tools' descriptions and parameters say what each does; this adds only how answers arrive,
// which none says.
const GUIDANCE =
  "A child's answers arrive as follow-up messages: do not poll for them. A child reports once " +
  "it is idle and its own background work that ends by itself has ended (its subagents, or " +
  "jobs started with a timeout or in the foreground); that one message carries every answer it " +
  "gave since its last report, oldest first. When it fails to answer your message, that " +
  "failure arrives at once, with any answers not reported yet; a failed run you did not cause " +
  "(on a job's result, say) arrives only with answers it held, once it settles. An answer " +
  "that wait returns does not arrive again. For work in another workspace, spawn with " +
  "workspace instead of oppi session create.";

/** How a request that offers the subagent tools only to scripts calls them. */
const SCRIPT_CALLS =
  "The subagent tools are a codemode script's: `await tools.subagent__spawn({ name, task })`, " +
  "`subagent__send({ name, message })`, `subagent__wait({ names })`, `subagent__stop`, " +
  "`subagent__list`; each resolves to its text. Start children and end the script: a script " +
  "awaiting `subagent__wait` or `spawn` with `wait: true` holds your turn until they answer.";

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

  // A rerun after a crash finds the same child, Session, and submissions (every tool is
  // `replay: "safe"`); stop records its decision before it aborts, so a rerun does not stop newer
  // work.
  const spawnTool = defineTool({
    name: subagentTool("spawn"),
    namespace: SUBAGENT_NAMESPACE,
    description:
      "Start child session `name` on `task`. In the background by default: its answer arrives " +
      "later as a follow-up message. wait: true instead returns every answer it gave, oldest " +
      "first, once it has no background work of its own pending. tools, excludeTools and " +
      "readOnly narrow its tools; it never gains one you lack.",
    parameters: obj({
      name: str({ description: "The child's name, unique among your children." }),
      task: str({ description: "What the child should do." }),
      agent: opt(str({ description: "A saved Agent, by name or id." })),
      model: opt(str({ description: "provider/model; default: the Agent's or yours." })),
      thinking: opt(str({ description: "Thinking level; default: the Agent's or yours." })),
      wait: opt(bool({ description: "Wait for the child's answer and return it." })),
      allowNestedDelegation: opt(bool({ description: "Let the child spawn children of its own." })),
      workspace: opt(
        str({
          description: "Run the child in another workspace, by id or unique name; default: yours.",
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
              'Run the child in its own worktree. "new" branches from your HEAD with a branch ' +
              "named after the child; { branch } creates or adopts that branch, based on `base` " +
              'or your HEAD; a "wt_…" id adopts that worktree of this workspace. With ' +
              "`workspace`, the worktree and the HEAD are that workspace's. Use it for work " +
              "that may land.",
          },
        ),
      ),
      tools: opt(
        arr(str(), {
          description:
            "Only these tools, or every tool of a namespace named here; a child never gains one you lack.",
        }),
      ),
      excludeTools: opt(arr(str(), { description: "Never these tools." })),
      readOnly: opt(
        bool({
          description:
            "read and bash only, and the task says so. bash is not a sandbox: it can still write.",
        }),
      ),
    }),
    replay: "safe",
    execute: (args, api, context) => spawn(args, api, context),
  });

  const sendTool = defineTool({
    name: subagentTool("send"),
    namespace: SUBAGENT_NAMESPACE,
    description:
      "Message child `name`: it steers its current work, or with followUp: true queues after its " +
      "current answer. Its answer arrives later as a follow-up message, once it is idle and its " +
      "own background work that ends by itself has ended, with its other answers since its last " +
      "report.",
    parameters: obj({
      name: str({ description: "The child." }),
      message: str({ description: "The message." }),
      followUp: opt(bool({ description: "Queue after the child's current answer." })),
    }),
    replay: "safe",
    async execute(args, api, context) {
      const name = args.name.trim();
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
    },
  });

  const waitTool = defineTool({
    name: subagentTool("wait"),
    namespace: SUBAGENT_NAMESPACE,
    description:
      "Block until the named children answered your messages and are idle with no background " +
      "work of their own pending; returns every answer of theirs not reported yet, oldest first, " +
      "or else their latest. An answer it returns does not arrive again as a message.",
    parameters: obj({ names: arr(str(), { description: "The children to wait for." }) }),
    replay: "safe",
    async execute(args, api, context) {
      const names = args.names;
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
      // Earlier subagent calls of this round (a `send` in the same answer) take effect first, and
      // those of the same script, when a script made this call.
      if (api.wake === undefined) {
        const live = await api.snapshot(LiveDoc, api.conversationId, context);
        const nested = live?.nestedTools ?? [];
        const caller = nested.find((slot) => slot.taskId === api.taskId)?.parentTaskId;
        const slots = [
          ...(live?.tools ?? []),
          ...(caller === undefined ? [] : nested.filter((slot) => slot.parentTaskId === caller)),
        ];
        const earlier = slots.flatMap((slot) =>
          SUBAGENT_TOOLS.has(slot.name) &&
          slot.taskId !== undefined &&
          slot.taskId < api.taskId &&
          slot.status !== "done"
            ? [slot.taskId]
            : [],
        );
        if (earlier.length > 0) {
          // A rerun after a crash finds the same task, which needs the same input.
          const on = await api.memo("earlier-calls", earlier, context);
          const ended = await api.createTask(
            EarlierCalls,
            { on },
            { ownership: { kind: "task", taskId: api.taskId }, key: "earlier-calls" },
            context,
          );
          return { kind: "wait", on: [ended], policy: "allSettled" };
        }
      }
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
    },
  });

  const stopTool = defineTool({
    name: subagentTool("stop"),
    namespace: SUBAGENT_NAMESPACE,
    description: "Abort child `name`'s current work; it stays usable.",
    parameters: obj({ name: str({ description: "The child." }) }),
    replay: "safe",
    async execute(args, api, context) {
      const name = args.name.trim();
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
    },
  });

  const listTool = defineTool({
    name: subagentTool("list"),
    namespace: SUBAGENT_NAMESPACE,
    description:
      "Every child: whether it works, waits on background work or is idle, its Agent, model, " +
      "session, workspace and worktree.",
    parameters: obj({}),
    replay: "safe",
    async execute(_args, api, context) {
      const known = Object.entries(await children(api, context));
      if (known.length === 0) return reply("No subagents.", { children: [] });
      const sessions = bound(api.env);
      const rows = await Promise.all(
        known.map(async ([name, child]) => {
          const busy =
            (await api.snapshot(LiveDoc, child.conversationId, context))?.run !== undefined;
          const wakers = busy ? [] : await sessions.pendingWakers(child.conversationId);
          const waiting = (await Promise.all(wakers.map((id) => api.getTask(id, context)))).some(
            isLive,
          );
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
    },
  });

  async function spawn(
    args: {
      name: string;
      task: string;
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
    const name = args.name.trim();
    const task = args.task.trim();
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
    tools: [spawnTool, sendTool, waitTool, stopTool, listTool],
    tasks: [Anchor, EarlierCalls, Reporter, SubagentWidget],
    sections: [
      // Where this request reaches the tools: offered, or from scripts only.
      section("sessions", ({ agent }) => {
        if (agent.tools.some((tool) => SUBAGENT_TOOLS.has(tool.name))) return GUIDANCE;
        if (!agent.callable.some((tool) => SUBAGENT_TOOLS.has(tool.name))) return undefined;
        return `${GUIDANCE} ${SCRIPT_CALLS}`;
      }),
    ],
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
