import { defineFacet, defineRegistry, type Facet, type Principal } from "@earendil-works/chord";
import type { Extension, RegistrySnapshot, ToolRegistration } from "@earendil-works/pi-durable";
import type { UIRequestHook } from "./durable-extension-api.js";
import { Images, type PluginImage } from "./plugin-images.js";
import { defineCommand, pluginCommands, type PluginCommand } from "./plugin-commands.js";
import { ServerDocs, type ServerDoc } from "./plugin-server-docs.js";
import {
  pluginRuntimes,
  pluginSelection,
  type PluginExtensionSelection,
  type PluginRuntime,
} from "./plugin-runtimes.js";
import { Views, type View } from "./plugin-views.js";
import { DataSources, type DataSourceDefinition } from "./sources.js";

/**
 * `oppi/v1`: Oppi's plugin API, version 1. A plugin's `server.ts` default-exports a plugin: the
 * durable extension it gives sessions, any sources it gives documents, and any views it gives
 * people.
 *
 * ```ts
 * import { defineExtension, definePlugin, defineTool } from "oppi/v1";
 * import { obj, str } from "oppi/v1/schema";
 *
 * const hello = defineTool({ name: "hello", description: "Say hello", parameters: obj({ to: str() }),
 *   execute: async ({ to }) => ({ output: [{ type: "text", text: `Hello, ${to}` }] }) });
 *
 * export default definePlugin({
 *   extension: defineExtension({ name: "hello", tools: [hello], runtimes: ["host"] }),
 * });
 * ```
 *
 * The plugin host hands plugins the server's own instance of this module and of the packages it
 * re-exports, so a plugin's tasks and documents are the Harness's. Every export is named here,
 * upstream ones too, and never re-exported with `*`: what Chord, pi-durable or pi-ai add reaches no
 * plugin until it is listed, and what they rename or drop fails this file's typecheck, to be
 * aliased here or broken on purpose. `tests/plugin-v1-exports.test.ts` pins the whole surface.
 * @public
 */

/**
 * Chord's facet, which `definePlugin` returns. `defineFacet` writes one by hand, for a plugin that
 * also runs code as it loads (`self.contribute`, `host.serve`).
 * @public
 */
export {
  defineFacet,
  sleep,
  type Facet,
  type FacetHost,
  type FacetSelf,
} from "@earendil-works/chord";
/** Chord's cancellation context, and the JSON values documents hold. */
export {
  BACKGROUND_CONTEXT,
  withAbortSignal,
  withCancel,
  type Context,
} from "@earendil-works/chord/context";
export type { JsonValue } from "@earendil-works/chord/json";
/** pi-durable's authoring API: tools, tasks, hooks, sections, wraps, documents. */
export {
  AgentDoc,
  AssistantEntry,
  CompactionEntry,
  CompactionTask,
  ConversationBusy,
  ConversationIdle,
  ConversationTranscript,
  DEFAULT_COMPACTION_POLICY,
  DEFAULT_HARNESS_IDENTITY,
  DEFAULT_PROGRESS_POLICY,
  DEFAULT_RESTART_LIMIT,
  DEFAULT_RETRY_POLICY,
  DURABLE_TELEMETRY_SCHEMA,
  GenerationTask,
  Harness,
  InboxDoc,
  LiveDoc,
  MemoryStorage,
  NestedCallDoc,
  ProviderDoc,
  ROOT_CONVERSATION_ID,
  ReadAfterWrite,
  ReadOnlySession,
  ResetEntry,
  SessionFailed,
  StorageRequestError,
  SubmissionSettled,
  SystemEntry,
  ToolResultEntry,
  ToolTask,
  UsageDoc,
  UserEntry,
  configure,
  createRegistry,
  createSession,
  defineDoc,
  defineDocFamily,
  defineEntry,
  defineSignal,
  defineTask,
  defineTool,
  hook,
  hookTask,
  registryReader,
  section,
  wrapSection,
  wrapTool,
} from "@earendil-works/pi-durable";
export type {
  AfterFailedRun,
  AfterToolsDecision,
  Agent,
  AgentChange,
  AgentState,
  AnyTask,
  BlockedReason,
  CheckpointInfo,
  CommitChange,
  CommitObservation,
  CommitObserver,
  CommitOptions,
  CommitPersistence,
  CommitPublication,
  CommitResult,
  CommonDocDefinition,
  CompactionCheckpoint,
  CompactionFailure,
  CompactionHooks,
  CompactionInput,
  CompactionPolicy,
  CompactionReason,
  CompactionResult,
  CompactionSettings,
  CompactionStatus,
  ContextEdit,
  ContextView,
  Conversation,
  ConversationAbortOptions,
  ConversationCreateOptions,
  ConversationDocFamilyToken,
  ConversationDocToken,
  ConversationHandle,
  ConversationId,
  ConversationInit,
  ConversationOwnership,
  ConversationQuery,
  ConversationRecord,
  ConversationRetryPolicy,
  ConversationStreamOptions,
  ConversationTranscriptOptions,
  ConversationView,
  ConversationWatch,
  ConversationWindow,
  Cursor,
  DocDefinition,
  DocFamilyDefinition,
  DocFamilyToken,
  DocToken,
  DocumentAddress,
  DocumentCommitChange,
  DocumentContent,
  DocumentCopySource,
  DocumentCreate,
  DocumentId,
  DocumentObserver,
  DocumentPoint,
  DocumentQuery,
  DocumentReader,
  DocumentRecord,
  DocumentSemantics,
  DocumentWatch,
  Entry,
  EntryDraft,
  EntryId,
  EntryLoader,
  EntryQuery,
  EntryRecord,
  EnvTarget,
  Extension,
  GenerationCheckpoint,
  GenerationHooks,
  GenerationInput,
  GenerationResult,
  HarnessInspection,
  HarnessOptions,
  HarnessSettings,
  HookApi,
  HookRegistration,
  HookResult,
  HookRunner,
  HookTask,
  HooksOf,
  HostCallback,
  Id,
  InboxItem,
  InboxState,
  InputEntry,
  InputSubmissionDraft,
  JoinPolicy,
  JsonObject,
  LatestConversationSemantics,
  LiveRun,
  LiveState,
  ModelRef,
  NativeWatchCall,
  NestedCallState,
  NestedToolCall,
  NestedToolExecutionResult,
  NestedToolSlot,
  NestedToolSummary,
  NextTaskState,
  Observation,
  Observer,
  Page,
  PhaseHandler,
  ProgressPolicy,
  PromptInput,
  PromptSection,
  ProviderState,
  QueueMode,
  Registry,
  RegistryReader,
  RegistrySnapshot,
  Report,
  ReportFrom,
  ReportInfo,
  ReportTask,
  RewindableConversationDocFamilyToken,
  RewindableConversationDocToken,
  RewindableConversationSemantics,
  RunFailure,
  RunFailureReason,
  RunSummary,
  RunningTask,
  ScanOrder,
  Seq,
  Session,
  SessionDocFamilyToken,
  SessionDocToken,
  SessionEnd,
  SetTimer,
  Settings,
  SettledSubmissionRecord,
  SettledTask,
  SignalDefinition,
  SignalKey,
  SignalResult,
  SignalState,
  SignalToken,
  Storage,
  StorageWrite,
  StoredDocument,
  Submission,
  SubmissionCreate,
  SubmissionDraft,
  SubmissionId,
  SubmissionNotify,
  SubmissionQuery,
  SubmissionRecord,
  SubmissionSettlement,
  SummaryRequest,
  TableCommitChange,
  Task,
  TaskDefinition,
  TaskDocFamilyToken,
  TaskDocToken,
  TaskGraph,
  TaskGraphNode,
  TaskGraphState,
  TaskGraphWatch,
  TaskId,
  TaskInspection,
  TaskOptions,
  TaskOutcome,
  TaskOutcomeError,
  TaskOwnership,
  TaskQuery,
  TaskRecord,
  TaskRuntime,
  TaskState,
  ToolControl,
  ToolDiagnostic,
  ToolExecutionApi,
  ToolExecutionMode,
  ToolExecutionResult,
  ToolHookCall,
  ToolHooks,
  ToolNamespace,
  ToolPark,
  ToolRegistration,
  ToolSlot,
  ToolTaskCheckpoint,
  ToolTaskInput,
  ToolTaskResult,
  TranscriptItem,
  TranscriptView,
  Tx,
  TypedEntry,
  TypedEntryDraft,
  UsageState,
  UserInput,
  Wake,
  WakeReason,
  WatchCall,
  WatchEnd,
  WatchHandle,
  Wrap,
  YieldDecision,
} from "@earendil-works/pi-durable";
/** A session's command and file runtime (`api.env`), and pi-durable's built-in `read` tool. */
export type { ExecutionEnv } from "@earendil-works/pi-durable/env";
export { createReadTool } from "@earendil-works/pi-durable/tools";
/** Model messages, usage, and cost from pi-ai. */
export {
  calculateCost,
  type AssistantMessage,
  type Message,
  type Model,
  type Usage,
} from "@earendil-works/pi-ai";
/** What only Oppi provides: its host (`oppiHost()`), extension UI dialogs and cards. */
export {
  COMPOSER_SUGGESTION_MAX_CHARS,
  COMPOSER_SUGGESTIONS_MAX,
  DurableInputCards,
  DurableSessionDoc,
  DurableUI,
  SESSION_REPORTER_TASK,
  UIAnswer,
  answerUI,
  bindOppiHost,
  declareWakingTask,
  oppiHost,
  requestUI,
  uiRequestAcceptsTypedAnswer,
  wakingTasks,
  withdrawUI,
} from "./durable-extension-api.js";
export type {
  Activated,
  ComposerSuggestion,
  ComposerSuggestionsOptions,
  DurableSessionName,
  DurableSessionsHost,
  InternalTarget,
  NotifyInput,
  NotifyOutcome,
  OppiChildSessions,
  OppiDictionaryHost,
  OppiDurableHost,
  OppiComposerSuggestions,
  OppiFileTool,
  OppiFileToolsHost,
  OppiInternalUrlsHost,
  OppiLiveStreamEnd,
  OppiLiveStreamPublisher,
  OppiLiveStreams,
  OppiListedPin,
  OppiMcpHost,
  OppiPinsHost,
  OppiServerMetricsHost,
  OppiSessionActivity,
  OppiSessionLiveStreams,
  OppiSessionStatus,
  OppiSessionStreams,
  OppiSkillsHost,
  OppiToolLiveStream,
  OppiUsageHost,
  PinRoute,
  ResolvedSubagent,
  SchemeReader,
  SchemeView,
  SchemeViewer,
  ServerResourceRecord,
  SessionReading,
  SessionSender,
  SessionStream,
  StoredComposerSuggestions,
  SubagentRequest,
  SubagentWorktreePlan,
  SubagentWorktreeRequest,
  UINotification,
  UIOutcome,
  UIPark,
  UIRequest,
  UIRequestHook,
  UIRequestHookApi,
  UIResponse,
  UIState,
} from "./durable-extension-api.js";

/**
 * What `oppiHost().mcp()` lists and takes, `oppiHost().skills()` reads, and the workspace trust a
 * project's MCP servers wait for.
 */
export type {
  McpAddServerRequest,
  McpAuthFlowSnapshot,
  McpElicitation,
  McpExposure,
  McpScopeSnapshot,
  McpServerSummary,
  McpServersResponse,
} from "./types/mcp.js";
export type { ServerSkillDetail, ServerSkillSummary } from "./server-resource-service.js";
export type { ProjectTrustState } from "./types/workspace.js";

export type { PluginExtensionSelection, PluginRuntime } from "./plugin-runtimes.js";
/** Prompt-expanding slash commands a durable plugin declares on `defineExtension({ commands })`. */
export { defineCommand, type PluginCommand };
/** Views: pages of rows a plugin computes, listed at a placement (built-in plugins only). */
export type { ViewConversation, ViewSubmitDraft } from "./plugin-view-conversation.js";
export type { AppPlace } from "./plugin-view-validation.js";
export {
  appPlace,
  chat,
  defineView,
  serverMenu,
  settings,
  sidebar,
  ViewError,
  type View,
  type ViewAction,
  type ViewActionInput,
  type ViewActionResult,
  type ViewAt,
  type ViewButtonRow,
  type ViewConversationOf,
  type ViewDefinition,
  type ViewItemAction,
  type ViewItemRow,
  type ViewMenuEntry,
  type ViewPage,
  type ViewPlacement,
  type ViewRow,
  type ViewSection,
  type ViewSessionTarget,
  type ViewTarget,
  type ViewWhere,
  type ViewWhereTarget,
  /** The registry `definePlugin({ views })` contributes to, for a plugin that writes its own facet. */
  Views,
} from "./plugin-views.js";
export type {
  ScreenBarItem,
  ScreenButtonRow,
  ScreenChoiceRow,
  ScreenConfirm,
  ScreenCount,
  ScreenCountsRow,
  ScreenEndReason,
  ScreenFieldRow,
  ScreenItemAction,
  ScreenItemRow,
  ScreenMarkdownRow,
  ScreenMenuAction,
  ScreenMenuEntry,
  ScreenMenuGroup,
  ScreenMenuPage,
  ScreenNav,
  ScreenOrder,
  ScreenPage,
  ScreenPageState,
  ScreenRow,
  ScreenRowKind,
  ScreenSection,
  ScreenSessionMark,
  ScreenSessionRow,
  ScreenSidebarEntry,
  ScreenStatus,
  ScreenSummary,
  ScreenSwitcher,
  ScreenTally,
  ScreenTextRow,
  ScreenToggleRow,
  ScreenTone,
  ScreenValue,
  ScreenValueRow,
  ScreensClientMessage,
  ScreensServerMessage,
} from "./shared/types/screens.js";
/** Data sources: named read-only reads a document charts, maps or plays by a `datasource:` path. */
export {
  defineDataSource,
  DataSourceError,
  DataSources,
  timeWindow,
  type DataSourceAnswer,
  type DataSourceCell,
  type DataSourceDefinition,
  type DataSourceReadContext,
  type DataSourceRow,
  type DataSourceTrack,
  type TimeWindow,
} from "./sources.js";
export type { DataSourceKind } from "./types/sources.js";
/** A plugin's state for the whole server: a revisioned JSON document in its own folder. */
export {
  defineServerDoc,
  ServerDocConflict,
  ServerDocs,
  ServerDocUnavailable,
  type ServerDoc,
  type ServerDocDefinition,
  type ServerDocSnapshot,
} from "./plugin-server-docs.js";
/** Images a plugin ships, which its view rows show as their `icon`. */
export { defineImage, Images, type PluginImage } from "./plugin-images.js";
/** A message's typed text without the context block the server puts before it for the model. */
export { stripPromptContext } from "./shared/prompt-context.js";

/** A durable extension with the runtimes whose sessions may select it, how it is selected, and any slash commands or UI-request hooks it declares. */
export interface PluginExtension<
  Tool extends ToolRegistration = ToolRegistration,
> extends Extension<Tool> {
  readonly runtimes: readonly PluginRuntime[];
  readonly selection: PluginExtensionSelection;
  readonly commands?: readonly PluginCommand[];
  readonly onUIRequest?: UIRequestHook;
}

/**
 * pi-durable's `defineExtension`, plus `runtimes` (by default `["host"]`), `selection` (by
 * default `"default"`), optional `commands` (prompt-expanding slash commands listed and
 * expanded in sessions that select the extension), and optional `onUIRequest` (runs best-effort
 * on live arrival when a pending dialog request appears in an attached conversation that selects
 * the extension; not replayed across attach or restart). Code always runs
 * in the server process; list `"sandbox"` only when every command and file access goes through
 * `api.env`. Set `selection: "named"` so the extension loads only in sessions whose saved Agent
 * names it in `capabilities.plugins`.
 * @public
 */
export function defineExtension<Tool extends ToolRegistration = ToolRegistration>(
  extension: Extension<Tool> & {
    readonly runtimes?: readonly PluginRuntime[];
    readonly selection?: PluginExtensionSelection;
    readonly commands?: readonly PluginCommand[];
    readonly onUIRequest?: UIRequestHook;
  },
): PluginExtension<Tool> {
  const commands = pluginCommands(extension.commands);
  if (extension.onUIRequest !== undefined && typeof extension.onUIRequest !== "function")
    throw new Error("`onUIRequest` must be a function");
  return {
    ...extension,
    runtimes: pluginRuntimes(extension.runtimes),
    selection: pluginSelection(extension.selection),
    ...(commands ? { commands } : {}),
    ...(extension.onUIRequest ? { onUIRequest: extension.onUIRequest } : {}),
  };
}

/**
 * Oppi's registry of durable extensions. A plugin contributes one extension to it; the server
 * composes every contribution into the registry its Harness reads.
 */
export const Extensions = defineRegistry<Extension, RegistrySnapshot>("oppi.extensions", {
  version: 1,
});

/**
 * What a plugin offers: one extension for sessions, sources for documents, views for people, and
 * the images its views show. A plugin that offers only views may leave its extension out: it then
 * has no switch, and the extension lists do not show it.
 */
export type PluginDefinition =
  | {
      /**
       * The tools, prompt sections, hooks and tasks sessions get (`defineExtension`). Its
       * name is the plugin's switch: `oppi extensions disable <name>` turns off its sources with it.
       */
      readonly extension: Extension;
      /** Data sources a document reads by a `datasource:` path (`defineDataSource`). */
      readonly dataSources?: readonly DataSourceDefinition[];
      /** Pages the app lists at their placement (`defineView`). */
      readonly views?: readonly View[];
      /** Images the views' rows show as their `icon` (`defineImage`), kept while it is loaded. */
      readonly images?: readonly PluginImage[];
      /** State for the whole server (`defineServerDoc`), kept in the plugin's own folder. */
      readonly serverDocs?: readonly ServerDoc[];
    }
  | {
      readonly extension?: undefined;
      readonly dataSources?: undefined;
      readonly views: readonly View[];
      readonly images?: readonly PluginImage[];
      readonly serverDocs?: readonly ServerDoc[];
    };

/**
 * A plugin that only contributes. It returns the Chord facet the host loads, so plugin code names
 * no Chord concept. A plugin that must also run code as it loads (register a URL scheme) writes
 * that facet itself with `defineFacet`.
 * @public
 */
export function definePlugin(plugin: PluginDefinition): Facet<Principal> {
  return defineFacet((_host, self) => {
    if (plugin.extension) self.contribute(Extensions, plugin.extension);
    if (plugin.dataSources) self.contribute(DataSources, plugin.dataSources);
    if (plugin.views) self.contribute(Views, plugin.views);
    if (plugin.images) self.contribute(Images, plugin.images);
    if (plugin.serverDocs) self.contribute(ServerDocs, plugin.serverDocs);
  });
}
