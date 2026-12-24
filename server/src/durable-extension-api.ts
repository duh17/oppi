import type { Context } from "@earendil-works/chord/context";
import type { Api, Model } from "@earendil-works/pi-ai";
import type {
  Agent,
  ConversationId,
  DocumentReader,
  EntryRecord,
  HookApi,
  PromptInput,
  TaskId,
  ToolExecutionApi,
  ToolExecutionResult,
  Tx,
} from "@earendil-works/pi-durable";
import type { ExecutionEnv } from "@earendil-works/pi-durable/env";
import type { Job } from "../plugins/background-jobs/contract.js";
import type { SubagentWorktree, SubagentWorktreeState } from "../plugins/subagents/contract.js";
import type { NotifyInput, NotifyOutcome } from "../plugins/notify/contract.js";
import type { SchemeReader, SchemeViewer } from "./internal-urls.js";
import type { McpService } from "./mcp-service.js";
import type { ServerResourceService } from "./server-resource-service.js";
import type { OppiServerMetricsHost } from "./server-metrics-history.js";
import type { OppiUsageHost } from "./server-stats.js";
import type { OppiSessionStreams } from "./live-streams/session-streams.js";
import type { OppiPinsHost } from "./pins-service.js";
import type { TraceEvent } from "./trace.js";
import type { Session } from "./types.js";
import type { IconChoice } from "./shared/types/icon.js";
import type { ComposerSuggestion, ComposerSuggestionsOptions, UIRequest } from "./durable-ui.js";

export type { InternalTarget, SchemeReader, SchemeView, SchemeViewer } from "./internal-urls.js";
/** What `oppiHost().notify` sends and what it reports back. */
export type { NotifyInput, NotifyOutcome } from "../plugins/notify/contract.js";
export type { OppiServerMetricsHost, ServerResourceRecord } from "./server-metrics-history.js";
export type { OppiUsageHost } from "./server-stats.js";
export type { OppiSessionStreams, SessionStream } from "./live-streams/session-streams.js";
export type { OppiListedPin, OppiPinsHost } from "./pins-service.js";
export type { PinRoute } from "./types/pins.js";

/**
 * The host API a plugin reaches through `oppi/v1` (`oppi-v1.ts` re-exports this module) for what
 * only Oppi provides. Tool schemas use pi-schema's builders; this API offers no TypeBox.
 *
 * The host the server binds lives in one process-wide slot that is written once and never
 * replaced, so the built-ins' contracts the server imports directly and the plugin code the plugin
 * host evaluates read the same host. Documents are matched by kind, not by object.
 * @public
 */

/**
 * Oppi's extension UI: dialogs (`requestUI`), persistent notifications, and transcript cards, kept
 * in the conversation's `oppi.extension-ui` and `oppi.input-cards` documents and shown by the
 * server's generic projection.
 */
export {
  answerUI,
  COMPOSER_SUGGESTION_MAX_CHARS,
  COMPOSER_SUGGESTIONS_MAX,
  DurableInputCards,
  DurableUI,
  requestUI,
  UIAnswer,
  uiRequestAcceptsTypedAnswer,
  withdrawUI,
  type ComposerSuggestion,
  type ComposerSuggestionsOptions,
  type StoredComposerSuggestions,
  type UINotification,
  type UIOutcome,
  type UIPark,
  type UIRequest,
  type UIResponse,
  type UIState,
} from "./durable-ui.js";

/** The Oppi Session a conversation belongs to: `snapshot(DurableSessionDoc, id)`, for a hook or task with no env. */
export { DurableSessionDoc } from "./durable-session-doc.js";

// ---------------------------------------------------------------------------------------------
// The host: server internals Oppi's own built-ins need. The server binds it before it loads any
// package; extension code reads it with `oppiHost()`.
// ---------------------------------------------------------------------------------------------

/**
 * What Oppi's server offers durable extensions beyond pi-durable. `env` is a tool call's
 * `api.env`; the server knows which conversation each env it made runs, and scopes what it
 * returns to that conversation.
 */
export interface OppiDurableHost {
  /**
   * `subagent`'s side of Oppi for the conversation running `env`: it reaches only that
   * conversation's own children. Undefined for an env the server did not make, or until the
   * server binds its threads.
   */
  sessions(env: ExecutionEnv | undefined): DurableSessionsHost | undefined;
  /**
   * A push to the user's devices for the Session bound to the conversation running `env`, the
   * send behind Oppi's `notify` tool and open to any plugin. It sends only for a top-level
   * Session while a device has push on (`{ status: "off" }` otherwise), at most once a minute per
   * Session across every plugin (`throttled`). Undefined for an env the server did not make, or a
   * conversation without a Session.
   */
  notify(
    env: ExecutionEnv | undefined,
  ): ((input: NotifyInput) => Promise<NotifyOutcome>) | undefined;
  /**
   * `speak`'s voice for the Session bound to the conversation running `env`: plays the words on
   * its Live Voice call, and throws when no call is attached. Undefined for an env the server did
   * not make, or a conversation without a Session.
   */
  liveVoice(env: ExecutionEnv | undefined): ((text: string) => void) | undefined;
  /**
   * The server's live streams, for a tool that shows its work as video: it publishes into a stream
   * by name and never sees the stream's publish key. Paired devices watch the stream as they watch
   * any other (`oppi://stream/<name>`, `![label](stream:<name>)`, `details.liveStream` on a tool
   * result). Undefined for an env the server did not make.
   */
  liveStreams(env: ExecutionEnv | undefined): OppiLiveStreams | undefined;
  /**
   * The live streams for the Session the conversation `api` is for, read like `sessionName`, for a
   * hook or task (which has no execution env): what `liveStreams(env)` offers, plus
   * `showOnRunningCall`, which names a stream on the row of whatever tool call runs now. Undefined
   * for a conversation without a live Session, or until the server binds its live streams.
   */
  sessionLiveStreams(
    api: DocumentReader & { readonly conversationId: ConversationId },
    context: Context,
  ): Promise<OppiSessionLiveStreams | undefined>;
  /**
   * The Oppi Session of the conversation `api` is for, for a hook or task (which has no execution
   * env): its name, and a way to set it (the same write as renaming it in the app). It reads the
   * conversation id from `api`, the object pi-durable hands the hook or task, so it names that
   * conversation's Session and takes no id of its own. The host cannot tell a hand-built `api`
   * from pi-durable's (pi-durable marks none), and extension code runs in the server process
   * with its permissions anyway; this keeps an honest extension from naming another Session by
   * mistake. Undefined for a conversation the server has not bound to a Session, or until the
   * server binds naming.
   */
  sessionName(
    api: DocumentReader & { readonly conversationId: ConversationId },
    context: Context,
  ): Promise<DurableSessionName | undefined>;
  /**
   * Which models a plugin may give a user message to beside the chat's own, from the message's
   * entry: the person who sent it from an app allows each provider and host on that device, and
   * a message on its way to another one must not be sent there. Undefined when no app sent it (a
   * schedule, an agent, the CLI, an older app): any model may have it.
   */
  allowedModels(
    entry: EntryRecord | undefined,
  ): ((model: Model<Api>) => Promise<boolean>) | undefined;
  /**
   * What the Session the conversation `api` is for has done so far, read like `sessionName`: the
   * files it changed and the subagent Sessions it started. It only reads. Undefined for a
   * conversation without a Session, or until the server binds it.
   */
  sessionActivity(
    api: DocumentReader & { readonly conversationId: ConversationId },
    context: Context,
  ): Promise<OppiSessionActivity | undefined>;
  /**
   * The composer suggestions of the chat the conversation `api` is for, read like `sessionName`:
   * short next messages the app shows above the empty composer while the chat is idle, which a tap
   * puts in the composer and never sends. One set per chat, whichever plugin wrote it last.
   * Undefined for a conversation without a live Session, for a child (subagent) Session, or
   * until the server binds it.
   */
  composerSuggestions(
    api: DocumentReader & { readonly conversationId: ConversationId },
    context: Context,
  ): Promise<OppiComposerSuggestions | undefined>;
  /**
   * Work that reaches the conversation `api` is for from one of its own tasks (a background job's
   * result), read like `sessionName`: attach its Oppi Session, starting it again when it was
   * stopped or auto-stopped, then run `submit`, the commit that delivers the work, as
   * `DurableSessionsHost.activate` does for a child. Undefined, without running `submit`, for a
   * conversation without a Session, or until the server binds it.
   */
  wakeSession<T>(
    api: DocumentReader & { readonly conversationId: ConversationId },
    submit: () => Promise<T>,
    context: Context,
  ): Promise<Activated<T> | undefined>;
  /**
   * Stops a subagent Session of the Session the conversation `api` is for, read like
   * `sessionName`, as the owner's Stop in the app does: the child's Session stops, and a failure
   * its parent's pill keeps under Needs You is dismissed with it. False, stopping nothing, when
   * `childSessionId` is not a child of that Session (another chat's child, say), or the
   * conversation has no Session; rejects until the server binds the owner's Stop.
   */
  stopSubagent(
    api: DocumentReader & { readonly conversationId: ConversationId },
    childSessionId: string,
    context: Context,
  ): Promise<boolean>;
  /**
   * The Sessions that the Session the conversation `api` is for launched, read like
   * `sessionName`: each one's status as the session list shows it, and the app's Dismiss. A
   * child's failure belongs to its Session: dismissed here, it is dismissed in the list too.
   * Undefined for a conversation without a Session; rejects until the server binds it.
   */
  childSessions(
    api: DocumentReader & { readonly conversationId: ConversationId },
    context: Context,
  ): Promise<OppiChildSessions | undefined>;
  /**
   * Whether the store of the Session the conversation `api` is for finished its previous close
   * cleanly (every running process was killed before it closed), rather than crashing or failing a
   * guest kill. False outside an Oppi server, or when the previous close did not finish cleanly.
   */
  storeClosedCleanly(
    api: DocumentReader & { readonly conversationId: ConversationId },
    context: Context,
  ): Promise<boolean>;
  /**
   * The processes `env` started that still run, by pid: one per `exec` in flight, the shell (or
   * program) it spawned, which leads its own process group. What those started is theirs to find
   * in the host's process table. Empty for an env the server did not make, and for a sandbox
   * env, whose processes run in its VM.
   */
  execPids(env: ExecutionEnv | undefined): readonly number[];
  /**
   * The host paired devices reach this server at, as its pairing invite names it (its
   * `publicUrl` host, its Tailscale name or address, or its local name): where a device finds
   * another port on this machine. Undefined when the server cannot name one.
   */
  deviceHost(): Promise<string | undefined>;
  /** Pi's file tools over the host or a sandbox session's Gondolin VM. */
  readonly files: OppiFileToolsHost;
  /**
   * The server's MCP management (the global and project `mcp.json`, Pi's probe, OAuth sign-in),
   * for a built-in's sidebar screen. Undefined while the server has none.
   */
  mcp(): OppiMcpHost | undefined;
  /**
   * The server's Skills catalog (what Pi resolves on the host, and each Skill's server default),
   * for a built-in's sidebar screen. Undefined while the server has none.
   */
  skills(): OppiSkillsHost | undefined;
  /**
   * The server's Dictation Dictionary (the lists `oppi dictionary` edits and dictation reads), for
   * a built-in's settings screen. Undefined while the server has none.
   */
  dictionary(): OppiDictionaryHost | undefined;
  /**
   * The server's resource sampler (Server Metrics): its switch, its latest sample, and its
   * history over any window. Undefined while the server has none.
   */
  serverMetrics(): OppiServerMetricsHost | undefined;
  /**
   * The server's token and cost usage (Usage): what `GET /server/stats` aggregates, over the
   * sessions a filter keeps. Undefined while the server has none.
   */
  usage(): OppiUsageHost | undefined;
  /**
   * The live streams each Session publishes (its `oppi stream add` or `show`, or a plugin in it),
   * for a built-in's chat view, and word when that changes. Undefined while the server has none.
   */
  sessionStreams(): OppiSessionStreams | undefined;
  /**
   * The server's pins, the flat list `oppi pin` and the app change, for a plugin's page of them,
   * and word when it changes. Undefined while the server has none.
   */
  pins(): OppiPinsHost | undefined;
}

/** `oppiHost().dictionary()`: the Dictation Dictionary, as the HTTP routes use it. */
export interface OppiDictionaryHost {
  /** A list: `null` is All Workspaces, else one host workspace's. Throws while the store is damaged. */
  get(workspaceId: string | null): { revision: number; phrases: string[] };
  /**
   * Saves a list read at `revision`. Throws, with a reason to show, when it changed since or a
   * phrase is refused (empty, padded, over 256 UTF-8 bytes, repeated, or over 100).
   */
  replace(
    workspaceId: string | null,
    revision: number,
    phrases: string[],
  ): { revision: number; phrases: string[] };
  /** The provider server dictation sends phrases to, or null while server dictation is off. */
  provider(): string | null;
}

/** `oppiHost().skills()`: the server's Skills catalog, as the HTTP routes use it. */
export type OppiSkillsHost = Pick<
  ServerResourceService,
  "listSkills" | "getSkillDetail" | "setSkillEnabled"
>;

/** `oppiHost().mcp()`: the server's MCP management, as the HTTP routes use it. */
export type OppiMcpHost = Pick<
  McpService,
  "list" | "add" | "patch" | "remove" | "login" | "logout"
> & { readonly auth: Pick<McpService["auth"], "get" | "cancel" | "submit" | "active"> };

/** `oppiHost().liveStreams(env)`: the server's live streams, as an extension publishes to them. */
export interface OppiLiveStreams {
  /**
   * Starts publishing to stream `name`, adding the stream when the server has none of that name.
   * An added stream is kept in memory, not saved: it stays between publishes, so a link to it keeps
   * working, and goes about 10 minutes after it was last live or watched, or with a server restart.
   * A stream `oppi stream add` made stays until it is removed. Rejects, with a reason to show the model, when Live Streams is off (Server
   * Settings), `name` is not a stream name (1–32 lowercase letters, digits and hyphens), the
   * server keeps 32 streams already, or the stream will not take this publish (another program
   * publishes to it, or it is stopped).
   */
  publish(name: string): Promise<OppiLiveStreamPublisher>;
  /** Devices watching stream `name` now; 0 for a stream the server does not have. */
  viewers(name: string): number;
  /**
   * Calls `listener` with stream `name`'s watchers: the devices watching it plus the local
   * programs reading it (`oppi stream read`), everything that takes its frames. It hears the
   * number soon after this call (never during it), then at each change, until the returned call
   * stops it. It follows the name, not one publish: it keeps listening through a publish that
   * ends and a new one, a pause, and the stream's removal (0, and the number again once a stream
   * of that name is back). A producer stops capturing and encoding at 0, keeps its publish open,
   * and at the next watcher sends a keyframe at once. Stop it when the producer stops; nothing
   * else does.
   */
  onWatchers(name: string, listener: (watchers: number) => void): () => void;
}

/** A live stream as a tool row names it: `details.liveStream`. */
export interface OppiToolLiveStream {
  /** The stream's name. */
  readonly name: string;
  /** What the row's live view calls it; the stream's name when absent. */
  readonly label?: string;
}

/** `oppiHost().sessionLiveStreams(api, context)`: live streams, for one Session. */
export interface OppiSessionLiveStreams extends OppiLiveStreams {
  /**
   * Names `stream` on the row of the tool call the Session runs now (the newest model-issued call,
   * when several run), as if that call had set `details.liveStream` itself: the app shows the
   * stream under the row from now until the call ends. Any tool's row takes it, so an extension
   * can show work it watches under the call that caused it, such as a code mode script driving a
   * browser. Returns that call's id, for an `afterTool` hook that keeps the stream in the stored
   * result; undefined while no call runs.
   */
  showOnRunningCall(stream: OppiToolLiveStream): string | undefined;
}

/** One publish into a live stream (`OppiLiveStreams.publish`). */
export interface OppiLiveStreamPublisher {
  /** The stream's name, for `details.liveStream`, `![label](stream:<name>)`, `oppi://stream/<name>`. */
  readonly name: string;
  /**
   * The next bytes of an FLV stream, as `ffmpeg … -f flv pipe:1` writes them, split anywhere: H.264
   * video, or HEVC through Enhanced RTMP. Audio and script data are skipped. Send a keyframe every
   * second or two and no B-frames, so a device that joins starts at once. Bytes that are not FLV
   * end the publish (`invalid`); after it ends, writes are ignored.
   */
  write(chunk: Uint8Array): void;
  /** Ends the publish: devices show Not live. Safe to call more than once. */
  end(): void;
  /**
   * Settles once the publish has ended: by `end()`, a write that was not FLV, or the server, when
   * the stream was removed or stopped, Live Streams went off, or the server is stopping.
   */
  readonly ended: Promise<OppiLiveStreamEnd>;
}

/** Why a publish ended. */
export interface OppiLiveStreamEnd {
  /**
   * `ended`: the extension ended it. `invalid`: the bytes were not FLV video the relay reads.
   * `removed`: the stream was removed. `off`: Live Streams went off. `closed`: the server closed
   * it otherwise (the stream was stopped from the app, or the server is stopping).
   */
  readonly reason: "ended" | "invalid" | "removed" | "off" | "closed";
  /** What was wrong with the bytes, for `invalid`. */
  readonly detail?: string;
}

/** `oppiHost().sessionActivity`: what one Session has done, as the server recorded it. */
export interface OppiSessionActivity {
  /** The Oppi Session id, for its links (`oppi://file?session=<id>&path=…`). */
  readonly sessionId: string;
  /**
   * The files its `edit` and `write` calls named, in the order it first changed each, as paths
   * relative to its working folder. A file outside that folder is left out. The server keeps the
   * first 100.
   */
  readonly changedFiles: readonly string[];
  /** The subagent Sessions it started, oldest first. */
  readonly children: readonly { readonly id: string; readonly name?: string }[];
}

/** A Session's status as the session list shows it (`Session.programStatus`). */
export interface OppiSessionStatus {
  readonly state: "idle" | "working" | "done" | "blocked" | "error";
  /** One line: the run's error, the question it waits on, or the session's name. */
  readonly message?: string;
  /** Epoch ms when this state began. A dismissed error reads `idle` since its Dismiss. */
  readonly since: number;
}

/** `oppiHost().childSessions`: the Sessions one Session launched, as they are when it is called. */
export interface OppiChildSessions {
  /** Each child's status by its Session id. */
  readonly statuses: ReadonlyMap<string, OppiSessionStatus>;
  /**
   * The app's Dismiss of one child: a child resting on an error reads idle from now on. True
   * when it cleared an error; false for a child resting on none, or a Session this one did not
   * launch.
   */
  dismiss(childSessionId: string): Promise<boolean>;
  /**
   * Calls `listener` each time a child's status changes from now on, whoever changed it (a run,
   * the app's Dismiss, the command line), including children launched later. Returns its stop.
   */
  watch(listener: () => void): () => void;
}

/**
 * What an extension's `onUIRequest` hook receives: committed reads on the conversation whose
 * dialog request just appeared, and the server's model runtime.
 */
export type UIRequestHookApi = DocumentReader &
  Pick<HookApi, "conversationId" | "models" | "entries">;

/**
 * Runs best-effort on live arrival when a dialog request appears in an attached durable
 * conversation that selects this extension; not replayed across attach or server restart.
 */
export type UIRequestHook = (
  request: UIRequest,
  api: UIRequestHookApi,
  context: Context,
) => void | Promise<void>;

/** `oppiHost().composerSuggestions`: one chat's composer suggestions. */
export interface OppiComposerSuggestions {
  /**
   * Show `items` in the chat's composer suggestion chips, replacing any existing set; an empty
   * list clears them. Throws for more than `COMPOSER_SUGGESTIONS_MAX` items, or a text that is not
   * one trimmed line of 1 to `COMPOSER_SUGGESTION_MAX_CHARS` characters, or repeats another.
   *
   * - `{ after }`: turn-scoped suggestions for the turn that ended with entry `after`
   *   (`RunSummary.last` in an `afterRun` hook). False, showing nothing, once another entry has
   *   landed since `after` or while a dialog is pending, and the next message takes them down.
   * - `{ request }`: request-scoped suggestions for a pending extension-UI request that accepts a
   *   typed answer (a single-question `ask` allowing custom answers, or an `input` dialog). False,
   *   showing nothing, for multi-question asks, confirm/approval, fixed-option-only, unknown, or
   *   settled requests; taken down when that request is answered, cancelled, or expires.
   */
  set(items: readonly ComposerSuggestion[], options: ComposerSuggestionsOptions): Promise<boolean>;
}

/** A Session's name, as Oppi lists it. */
export interface DurableSessionName {
  /** The Oppi Session id, for an extension's own bookkeeping. */
  readonly sessionId: string;
  /** Undefined while the Session has none. */
  get(): string | undefined;
  set(name: string): Promise<void>;
}

const HOST = Symbol.for("oppi.durable.host");
type HostSlot = { [HOST]?: OppiDurableHost };

/** The host the Oppi server bound. Throws outside a server that loads durable extensions. */
export function oppiHost(): OppiDurableHost {
  const host = (globalThis as HostSlot)[HOST];
  if (!host) throw new Error("oppi/v1: no Oppi server has bound its durable host");
  return host;
}

/**
 * Server only: bind the host once, before any plugin loads. The slot cannot be written,
 * deleted, or bound again, and the host's objects are frozen, so plugin code cannot replace
 * the host or wrap one of its functions (`control`, a file tool's `execute`).
 */
export function bindOppiHost(host: OppiDurableHost): void {
  if (Object.hasOwn(globalThis, HOST))
    throw new Error("oppi/v1: the Oppi durable host is already bound");
  // Freeze is shallow: freeze each object a built-in calls through.
  for (const tool of [host.files.ls, host.files.find, host.files.grep, host.files.internalUrls])
    Object.freeze(tool);
  Object.freeze(host.files);
  Object.freeze(host);
  Object.defineProperty(globalThis, HOST, {
    value: host,
    writable: false,
    configurable: false,
    enumerable: false,
  });
}

// --- sessions (`oppi.sessions`) --------------------------------------------------------------

/** Registered name of the subagent reporter task, the first waking task kind. */
export const SESSION_REPORTER_TASK = "oppi.session-reporter";

/** Task kinds whose live tasks keep their conversation awake until they end. */
const wakingTaskKinds = new Set<string>();

/**
 * Declares `kind` (a `defineTask` name) a waking task: a live task of this kind keeps the
 * Session of the conversation it belongs to awake until it ends, as a subagent reporter does.
 * Call it as the plugin loads; declaring a kind again changes nothing. The declaration is
 * process-wide and lasts for the server's lifetime. A blocked task does not hold the Session
 * (`pendingWakers` drops it), and Stop aborts a conversation's live waking tasks
 * (`abortWakingTasks`).
 */
export function declareWakingTask(kind: string): void {
  wakingTaskKinds.add(kind);
}

declareWakingTask(SESSION_REPORTER_TASK);

/**
 * The tasks that wake conversation `id` when they end: its waking tasks among `tasks` (live task
 * records, of any conversation) and its background jobs not yet delivered, from `jobs`, its
 * `DurableJobs` document. Tickers that never end (pills, working words) are not among them. The
 * one rule behind `SessionHost.pendingWakers` (`DurableSessionsHost`), which reads `tasks` from
 * the scheduler and also drops blocked tasks, and the subagent pill, which reads them in a
 * commit, where blocked is not known.
 */
export function wakingTasks(
  id: ConversationId,
  tasks: Iterable<{
    readonly id: TaskId;
    readonly conversationId?: ConversationId;
    readonly kind: string;
  }>,
  jobs: { readonly jobs: readonly Job[] } | null | undefined,
): TaskId[] {
  const waking: TaskId[] = [];
  for (const task of tasks)
    if (task.conversationId === id && wakingTaskKinds.has(task.kind)) waking.push(task.id);
  for (const job of jobs?.jobs ?? [])
    if (job.decision === "background" && !job.delivered) waking.push(job.taskId);
  return waking;
}

/** A session as the sender of an agent message. */
export type SessionSender = { sessionId: string; name?: string };

/** What `subagent spawn` asks for. */
export type SubagentRequest = {
  /** A saved Agent, by id or name. */
  agent?: string;
  /** provider/model; overrides the saved Agent's. */
  model?: string;
  /** Overrides the saved Agent's. */
  thinking?: string;
  allowNestedDelegation?: boolean;
  /** Narrow the child's tools; a child never gains one its parent lacks. */
  tools?: string[];
  excludeTools?: string[];
  /** Read and run commands only (`bash` is not a sandbox). */
  readOnly?: boolean;
  /**
   * The other workspace the child runs in, as `resolveWorkspace` returned it; omitted: the
   * caller's. There a spawn without `agent` launches as the caller's own saved Agent, if it has
   * one, so that Agent's launch constraints are checked against this workspace.
   */
  workspaceId?: string;
};

/**
 * `subagent spawn`'s `worktree`, which runs the child in a checkout of its own. For a child in
 * another workspace it is a worktree of that workspace, and the HEAD is its main checkout's.
 */
export type SubagentWorktreeRequest =
  /** A new branch named from the child, based on the parent's HEAD. */
  | "new"
  /** Create or adopt the worktree of a branch; `base` defaults to the parent's HEAD. */
  | { branch: string; base?: string }
  /** Adopt an existing worktree of the workspace by id (`wt_…`). */
  | { id: string };

/**
 * What a worktree spawn asks the host to provision: the plan `planWorktree` made, before any
 * checkout exists. A `"new"` plan is never adopted back: a rerun plans the next free branch and
 * the untouched orphan stays for the daily safe cleanup.
 */
export type SubagentWorktreePlan = (
  { mode: "adopt"; id: string } | { mode: "create"; branch: string; base: string }
) & {
  /** The other workspace the worktree is in; absent: the caller's. */
  workspaceId?: string;
};

/** A spawn the host resolved: how the child conversation is configured. */
export interface ResolvedSubagent {
  /** The saved Agent's name, for `list`. */
  agent?: string;
  /** The saved Agent's icon, which leads the child's row on its parent's subagents page. */
  icon?: Exclude<IconChoice, { kind: "default" }>;
  /**
   * Configure the new child inside its creating commit: its agent (`configure`), runtime, and
   * `oppi.agent` documents, so it never exists unconfigured; plus, for a worktree spawn, where
   * it runs.
   */
  apply(tx: Tx, child: ConversationId, worktree?: SubagentWorktree): Promise<void>;
}

/**
 * `DurableSessionsHost.activate`'s outcome: what `submit` returned, or why the child's Session
 * could not be attached (`submit` did not run). `shuttingDown`: the server is stopping, so the
 * caller should wait for its abort and run again after the restart instead of failing.
 */
export type Activated<T> = { submitted: T } | { failed: string; shuttingDown: boolean };

/** Read-only access to Sessions for internal URLs, scoped to one calling conversation. */
export interface SessionReading {
  /** The caller's own Session. */
  readonly sessionId: string;
  /** The Sessions of the caller's workspace, the caller included. */
  workspaceSessions(): Session[];
  /** A Session's server-durable transcript; null for any other engine. */
  transcript(sessionId: string): Promise<TraceEvent[] | null>;
}

/**
 * What the subagent tool needs from Oppi (see `DurableThreads.forCaller`), for one calling
 * conversation. Every Session it takes must be bound to a child conversation that the caller
 * owns; any other is refused.
 */
export interface DurableSessionsHost {
  /** The store of the calling conversation. */
  readonly storeId: string;
  /** What `agent://` and `history://` read; undefined while the caller has no Oppi Session. */
  readonly reading: SessionReading | undefined;
  /**
   * The Oppi Session bound to a child conversation the caller owns, created on first use (not
   * attached: `activate` does that with the first message). Idempotent: one Session per
   * conversation id, however often this runs.
   */
  materialize(child: { conversationId: ConversationId; name: string }): Promise<string>;
  /** The calling conversation's own Oppi session: who sent an agent message. */
  sender(): SessionSender | undefined;
  /**
   * Live tasks of a child conversation the caller owns that wake it when they end: its
   * background jobs not yet delivered and its own waking tasks (a subagent reporter, or a kind
   * a plugin declared with `declareWakingTask`). Tickers that never end (pills, working words)
   * are not among them. The same set holds the child's idle timeout (`hasPendingWake`). By
   * conversation, not Session: the wakers belong to the conversation, which outlives a deleted
   * Session. Rejects for a conversation the caller does not own.
   */
  pendingWakers(child: ConversationId): Promise<TaskId[]>;
  /**
   * Undefined when a Session is bound to a child conversation the caller owns, otherwise why
   * not, as a message for the model. `subagent` follows a child in parked rounds that read its
   * state in commits, so it asks only this of the host before each round.
   */
  checkChild(sessionId: string): Promise<string | undefined>;
  /**
   * Attach a child's Session (or keep it attached) and run `submit`, the commit that delivers
   * a message to it. A child stops once it settles with no pending wake; until `submit`
   * settles it does not, and a stop already under way finishes first. Errors of `submit`
   * propagate; a Session that cannot be attached is a `failed` result.
   */
  activate<T>(sessionId: string, submit: () => Promise<T>): Promise<Activated<T>>;
  /**
   * Resolve a spawn: the saved Agent, model, and thinking level, checked against the caller's
   * delegation grant and workspace. `agent` is the caller's current agent. Rejects with a
   * message for the model.
   */
  resolveAgent(request: SubagentRequest, agent: Agent): Promise<ResolvedSubagent>;
  /**
   * The workspace a spawn's `workspace` names, by id or unique name as `oppi session create
   * --workspace` takes it, when it is another than the caller's; undefined for the caller's own.
   * Rejects with a message for the model: no such workspace, a name several workspaces have, a
   * sandbox caller (it reaches no other workspace), or a sandbox workspace. `resolveAgent` and
   * `planWorktree` take the id it returns and check it again.
   */
  resolveWorkspace(reference: string): Promise<{ id: string; name: string } | undefined>;
  /**
   * Check a spawn's `worktree` and return what to provision: it must be a host workspace that is
   * a git repository, and an adopted id must be a worktree of it. A `"new"` name stays held for
   * `call` until `provisionWorktree` settles, so concurrent spawns cannot plan the same branch.
   * With `workspaceId` (from `resolveWorkspace`) the worktree is that workspace's and a new
   * branch starts from its main checkout's HEAD, never the caller's. Reads only.
   */
  planWorktree(
    request: SubagentWorktreeRequest,
    name: string,
    call: string,
    workspaceId?: string,
  ): Promise<SubagentWorktreePlan>;
  /**
   * Create the planned worktree and release the name `call` held. `adopt` takes the worktree a
   * branch already has (an explicit `{ branch }` request); without it, a worktree this spawn did
   * not create is never adopted, so a `"new"` spawn cannot share another spawn's checkout.
   */
  provisionWorktree(
    plan: SubagentWorktreePlan,
    options: { call: string; adopt: boolean },
  ): Promise<SubagentWorktree>;
  /** Where a child's worktree stands: its commits ahead of its base and whether it is dirty. */
  worktreeState(worktree: SubagentWorktree): Promise<SubagentWorktreeState>;
}

// --- file tools (`oppi.file-tools`) ----------------------------------------------------------

/**
 * A file tool over the calling session's execution env: the host for a host session, the VM for a
 * sandbox session. Throws for an env the server did not make.
 */
export interface OppiFileTool {
  readonly description: string;
  /** JSON Schema of the tool's arguments: Pi's, for its own file tools. */
  readonly parameters: object;
  execute(args: unknown, api: ToolExecutionApi, context: Context): Promise<ToolExecutionResult>;
}

/**
 * The operations behind Pi's ls, find, and grep. Schemas and descriptions are Pi's; a host session
 * runs Pi's own tools in its cwd, a sandbox session runs them over its VM, never host rg/fd.
 */
export interface OppiFileToolsHost {
  readonly ls: OppiFileTool;
  readonly find: OppiFileTool;
  /** Host rg in a host session; guest rg or grep in a sandbox. */
  readonly grep: OppiFileTool;
  /**
   * Read an image file (PNG, JPEG, GIF, WebP) through the sandbox VM. Undefined when the call
   * does not run in a sandbox or the file is not an image, so the caller reads it as text.
   */
  readImage(
    args: { path: string },
    api: ToolExecutionApi,
    context: Context,
  ): Promise<Pick<ToolExecutionResult, "output"> | undefined>;
  /** Internal URLs the `read` tool resolves. */
  readonly internalUrls: OppiInternalUrlsHost;
}

/**
 * `agent://`, `history://`, `mcp://`, and `ssh://` are the server's; a built-in registers the
 * scheme of the state it owns (`proc://`). Resolution is read only.
 */
export interface OppiInternalUrlsHost {
  /**
   * The text of `args.path` when it is an internal URL, paged by `offset` and `limit` (lines);
   * undefined for a file path. Throws for a URL that names nothing or a scheme Oppi does not serve.
   */
  read(
    args: { path: string; offset?: number; limit?: number },
    api: ToolExecutionApi,
    context: Context,
  ): Promise<Pick<ToolExecutionResult, "output" | "structuredOutput"> | undefined>;
  /**
   * Serve `scheme://` with `reader`, replacing an earlier registration. Throws for a server scheme.
   * With `viewer`, the app shows the scheme's URLs too: a status, facts, a command, and live
   * terminal output, opened from a link (`InternalUrlView`).
   */
  register(scheme: string, reader: SchemeReader, viewer?: SchemeViewer): void;
  /**
   * What `read` tells a request's model of the server's schemes it can reach there: `agent://`
   * and `history://` unless its Agent turned session history off, `mcp://` while an MCP server
   * is selected, `ssh://` outside a sandbox. Undefined when the request offers no `read`. A
   * plugin's own scheme is its own prompt's to name.
   */
  describe(input: PromptInput, context: Context): Promise<string | undefined>;
}
