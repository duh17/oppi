import { join } from "node:path";
import { fileURLToPath } from "node:url";

import * as ts from "typescript";
import { describe, expect, it } from "vitest";

import * as v1 from "../src/oppi-v1.js";

// `oppi/v1` is a published API: every name a plugin can import from it, grouped by the package
// that declares it, `oppi` for Oppi's own. A name added, dropped, renamed, or turned from a value
// into a type changes what plugins compile and run against, an upstream bump's included, so this
// list changes in the same commit, on purpose. `type ` marks a name only the type checker sees.
const EXPORTS: Record<string, readonly string[]> = {
  "@earendil-works/chord": [
    "BACKGROUND_CONTEXT",
    "type Context",
    "type Facet",
    "type FacetHost",
    "type FacetSelf",
    "type JsonValue",
    "type NativeWatchCall",
    "type WatchCall",
    "type WatchEnd",
    "type WatchHandle",
    "defineFacet",
    "sleep",
    "withAbortSignal",
    "withCancel",
  ],
  "@earendil-works/pi-ai": [
    "type AssistantMessage",
    "type Message",
    "type Model",
    "type Usage",
    "calculateCost",
  ],
  "@earendil-works/pi-durable": [
    "type AfterFailedRun",
    "type AfterToolsDecision",
    "type Agent",
    "type AgentChange",
    "AgentDoc",
    "type AgentState",
    "type AnyTask",
    "AssistantEntry",
    "type BlockedReason",
    "type CheckpointInfo",
    "type CommitChange",
    "type CommitObservation",
    "type CommitObserver",
    "type CommitOptions",
    "type CommitPersistence",
    "type CommitPublication",
    "type CommitResult",
    "type CommonDocDefinition",
    "type CompactionCheckpoint",
    "CompactionEntry",
    "type CompactionFailure",
    "type CompactionHooks",
    "type CompactionInput",
    "type CompactionPolicy",
    "type CompactionReason",
    "type CompactionResult",
    "type CompactionSettings",
    "type CompactionStatus",
    "CompactionTask",
    "type ContextEdit",
    "type ContextView",
    "type Conversation",
    "type ConversationAbortOptions",
    "ConversationBusy",
    "type ConversationCreateOptions",
    "type ConversationDocFamilyToken",
    "type ConversationDocToken",
    "type ConversationHandle",
    "type ConversationId",
    "ConversationIdle",
    "type ConversationInit",
    "type ConversationOwnership",
    "type ConversationQuery",
    "type ConversationRecord",
    "type ConversationRetryPolicy",
    "type ConversationStreamOptions",
    "ConversationTranscript",
    "type ConversationTranscriptOptions",
    "type ConversationView",
    "type ConversationWatch",
    "type ConversationWindow",
    "type Cursor",
    "DEFAULT_COMPACTION_POLICY",
    "DEFAULT_HARNESS_IDENTITY",
    "DEFAULT_PROGRESS_POLICY",
    "DEFAULT_RESTART_LIMIT",
    "DEFAULT_RETRY_POLICY",
    "DURABLE_TELEMETRY_SCHEMA",
    "type DocDefinition",
    "type DocFamilyDefinition",
    "type DocFamilyToken",
    "type DocToken",
    "type DocumentAddress",
    "type DocumentCommitChange",
    "type DocumentContent",
    "type DocumentCopySource",
    "type DocumentCreate",
    "type DocumentId",
    "type DocumentObserver",
    "type DocumentPoint",
    "type DocumentQuery",
    "type DocumentReader",
    "type DocumentRecord",
    "type DocumentSemantics",
    "type DocumentWatch",
    "type Entry",
    "type EntryDraft",
    "type EntryId",
    "type EntryLoader",
    "type EntryQuery",
    "type EntryRecord",
    "type EnvTarget",
    "type ExecutionEnv",
    "type Extension",
    "type GenerationCheckpoint",
    "type GenerationHooks",
    "type GenerationInput",
    "type GenerationResult",
    "GenerationTask",
    "Harness",
    "type HarnessInspection",
    "type HarnessOptions",
    "type HarnessSettings",
    "type HookApi",
    "type HookRegistration",
    "type HookResult",
    "type HookRunner",
    "type HookTask",
    "type HooksOf",
    "type HostCallback",
    "type Id",
    "InboxDoc",
    "type InboxItem",
    "type InboxState",
    "type InputEntry",
    "type InputSubmissionDraft",
    "type JoinPolicy",
    "type JsonObject",
    "type LatestConversationSemantics",
    "LiveDoc",
    "type LiveRun",
    "type LiveState",
    "MemoryStorage",
    "type ModelRef",
    "NestedCallDoc",
    "type NestedCallState",
    "type NestedToolCall",
    "type NestedToolExecutionResult",
    "type NestedToolSlot",
    "type NestedToolSummary",
    "type NextTaskState",
    "type Observation",
    "type Observer",
    "type Page",
    "type PhaseHandler",
    "type ProgressPolicy",
    "type PromptInput",
    "type PromptSection",
    "ProviderDoc",
    "type ProviderState",
    "type QueueMode",
    "ROOT_CONVERSATION_ID",
    "ReadAfterWrite",
    "ReadOnlySession",
    "type Registry",
    "type RegistryReader",
    "type RegistrySnapshot",
    "type Report",
    "type ReportFrom",
    "type ReportInfo",
    "type ReportTask",
    "ResetEntry",
    "type RewindableConversationDocFamilyToken",
    "type RewindableConversationDocToken",
    "type RewindableConversationSemantics",
    "type RunFailure",
    "type RunFailureReason",
    "type RunSummary",
    "type RunningTask",
    "type ScanOrder",
    "type Seq",
    "type Session",
    "type SessionDocFamilyToken",
    "type SessionDocToken",
    "type SessionEnd",
    "SessionFailed",
    "type SetTimer",
    "type Settings",
    "type SettledSubmissionRecord",
    "type SettledTask",
    "type SignalDefinition",
    "type SignalKey",
    "type SignalResult",
    "type SignalState",
    "type SignalToken",
    "type Storage",
    "StorageRequestError",
    "type StorageWrite",
    "type StoredDocument",
    "type Submission",
    "type SubmissionCreate",
    "type SubmissionDraft",
    "type SubmissionId",
    "type SubmissionNotify",
    "type SubmissionQuery",
    "type SubmissionRecord",
    "SubmissionSettled",
    "type SubmissionSettlement",
    "type SummaryRequest",
    "SystemEntry",
    "type TableCommitChange",
    "type Task",
    "type TaskDefinition",
    "type TaskDocFamilyToken",
    "type TaskDocToken",
    "type TaskGraph",
    "type TaskGraphNode",
    "type TaskGraphState",
    "type TaskGraphWatch",
    "type TaskId",
    "type TaskInspection",
    "type TaskOptions",
    "type TaskOutcome",
    "type TaskOutcomeError",
    "type TaskOwnership",
    "type TaskQuery",
    "type TaskRecord",
    "type TaskRuntime",
    "type TaskState",
    "type ToolControl",
    "type ToolDiagnostic",
    "type ToolExecutionApi",
    "type ToolExecutionMode",
    "type ToolExecutionResult",
    "type ToolHookCall",
    "type ToolHooks",
    "type ToolNamespace",
    "type ToolPark",
    "type ToolRegistration",
    "ToolResultEntry",
    "type ToolSlot",
    "ToolTask",
    "type ToolTaskCheckpoint",
    "type ToolTaskInput",
    "type ToolTaskResult",
    "type TranscriptItem",
    "type TranscriptView",
    "type Tx",
    "type TypedEntry",
    "type TypedEntryDraft",
    "UsageDoc",
    "type UsageState",
    "UserEntry",
    "type UserInput",
    "type Wake",
    "type WakeReason",
    "type Wrap",
    "type YieldDecision",
    "configure",
    "createReadTool",
    "createRegistry",
    "createSession",
    "defineDoc",
    "defineDocFamily",
    "defineEntry",
    "defineSignal",
    "defineTask",
    "defineTool",
    "hook",
    "hookTask",
    "registryReader",
    "section",
    "wrapSection",
    "wrapTool",
  ],
  oppi: [
    "type Activated",
    "type AppPlace",
    "COMPOSER_SUGGESTIONS_MAX",
    "COMPOSER_SUGGESTION_MAX_CHARS",
    "type ComposerSuggestion",
    "type ComposerSuggestionsOptions",
    "type DataSourceAnswer",
    "type DataSourceCell",
    "type DataSourceDefinition",
    "DataSourceError",
    "type DataSourceKind",
    "type DataSourceReadContext",
    "type DataSourceRow",
    "type DataSourceTrack",
    "DataSources",
    "DurableInputCards",
    "DurableSessionDoc",
    "type DurableSessionName",
    "type DurableSessionsHost",
    "DurableUI",
    "Extensions",
    "Images",
    "type InternalTarget",
    "type McpAddServerRequest",
    "type McpAuthFlowSnapshot",
    "type McpElicitation",
    "type McpExposure",
    "type McpScopeSnapshot",
    "type McpServerSummary",
    "type McpServersResponse",
    "type NotifyInput",
    "type NotifyOutcome",
    "type OppiChildSessions",
    "type OppiComposerSuggestions",
    "type OppiDictionaryHost",
    "type OppiDurableHost",
    "type OppiFileTool",
    "type OppiFileToolsHost",
    "type OppiInternalUrlsHost",
    "type OppiListedPin",
    "type OppiLiveStreamEnd",
    "type OppiLiveStreamPublisher",
    "type OppiLiveStreams",
    "type OppiMcpHost",
    "type OppiPinsHost",
    "type OppiServerMetricsHost",
    "type OppiSessionActivity",
    "type OppiSessionLiveStreams",
    "type OppiSessionStatus",
    "type OppiSessionStreams",
    "type OppiSkillsHost",
    "type OppiToolLiveStream",
    "type OppiUsageHost",
    "type PinRoute",
    "type PluginCommand",
    "type PluginDefinition",
    "type PluginExtension",
    "type PluginExtensionSelection",
    "type PluginImage",
    "type PluginRuntime",
    "type ProjectTrustState",
    "type ResolvedSubagent",
    "SESSION_REPORTER_TASK",
    "type SchemeReader",
    "type SchemeView",
    "type SchemeViewer",
    "type ScreenBarItem",
    "type ScreenButtonRow",
    "type ScreenChoiceRow",
    "type ScreenConfirm",
    "type ScreenCount",
    "type ScreenCountsRow",
    "type ScreenEndReason",
    "type ScreenFieldRow",
    "type ScreenItemAction",
    "type ScreenItemRow",
    "type ScreenMarkdownRow",
    "type ScreenMenuAction",
    "type ScreenMenuEntry",
    "type ScreenMenuGroup",
    "type ScreenMenuPage",
    "type ScreenNav",
    "type ScreenOrder",
    "type ScreenPage",
    "type ScreenPageState",
    "type ScreenRow",
    "type ScreenRowKind",
    "type ScreenSection",
    "type ScreenSessionMark",
    "type ScreenSessionRow",
    "type ScreenSidebarEntry",
    "type ScreenStatus",
    "type ScreenSummary",
    "type ScreenSwitcher",
    "type ScreenTally",
    "type ScreenTextRow",
    "type ScreenToggleRow",
    "type ScreenTone",
    "type ScreenValue",
    "type ScreenValueRow",
    "type ScreensClientMessage",
    "type ScreensServerMessage",
    "type ServerDoc",
    "ServerDocConflict",
    "type ServerDocDefinition",
    "type ServerDocSnapshot",
    "ServerDocUnavailable",
    "ServerDocs",
    "type ServerResourceRecord",
    "type ServerSkillDetail",
    "type ServerSkillSummary",
    "type SessionReading",
    "type SessionSender",
    "type SessionStream",
    "type StoredComposerSuggestions",
    "type SubagentRequest",
    "type SubagentWorktreePlan",
    "type SubagentWorktreeRequest",
    "type TimeWindow",
    "UIAnswer",
    "type UINotification",
    "type UIOutcome",
    "type UIPark",
    "type UIRequest",
    "type UIRequestHook",
    "type UIRequestHookApi",
    "type UIResponse",
    "type UIState",
    "type View",
    "type ViewAction",
    "type ViewActionInput",
    "type ViewActionResult",
    "type ViewAt",
    "type ViewButtonRow",
    "type ViewConversation",
    "type ViewConversationOf",
    "type ViewDefinition",
    "ViewError",
    "type ViewItemAction",
    "type ViewItemRow",
    "type ViewMenuEntry",
    "type ViewPage",
    "type ViewPlacement",
    "type ViewRow",
    "type ViewSection",
    "type ViewSessionTarget",
    "type ViewSubmitDraft",
    "type ViewTarget",
    "type ViewWhere",
    "type ViewWhereTarget",
    "Views",
    "answerUI",
    "appPlace",
    "bindOppiHost",
    "chat",
    "declareWakingTask",
    "defineCommand",
    "defineDataSource",
    "defineExtension",
    "defineImage",
    "definePlugin",
    "defineServerDoc",
    "defineView",
    "oppiHost",
    "requestUI",
    "serverMenu",
    "settings",
    "sidebar",
    "stripPromptContext",
    "timeWindow",
    "uiRequestAcceptsTypedAnswer",
    "wakingTasks",
    "withdrawUI",
  ],
};

const serverRoot = fileURLToPath(new URL("..", import.meta.url));

/** The module specifier of the import or export declaration `node` sits in. */
function moduleSpecifierOf(node: ts.Node): ts.StringLiteral | undefined {
  for (let at: ts.Node | undefined = node; at; at = at.parent) {
    if ((ts.isImportDeclaration(at) || ts.isExportDeclaration(at)) && at.moduleSpecifier)
      return ts.isStringLiteral(at.moduleSpecifier) ? at.moduleSpecifier : undefined;
  }
  return undefined;
}

/**
 * `oppi/v1`'s exports as the type checker reads `src/oppi-v1.ts`, in the shape of `EXPORTS`.
 *
 * A program of everything `src/oppi-v1.ts` imports parses about 2,000 files (the server, the
 * model SDKs, Node's types) and ran past the 10 s test timeout under gate load. Only the files
 * an export's alias chain passes through decide where it is declared, so every other file reads
 * as empty. Each round loads the modules a loaded file re-exports (`export … from`, which covers
 * `export *` chains) and the module behind each import alias the empty files left unresolved,
 * until a round loads nothing new: about 200 files, a quarter of the time.
 */
function exportSurface(): Record<string, string[]> {
  const entry = join(serverRoot, "src", "oppi-v1.ts");
  const config = ts.getParsedCommandLineOfConfigFile(
    join(serverRoot, "tsconfig.json"),
    {},
    {
      ...ts.sys,
      onUnRecoverableConfigFileDiagnostic: (diagnostic) => {
        throw new Error(ts.flattenDiagnosticMessageText(diagnostic.messageText, "\n"));
      },
    },
  );
  // Where a name is declared needs no default library or ambient `@types`.
  const options: ts.CompilerOptions = { ...config!.options, noLib: true, types: [] };
  const host = ts.createCompilerHost(options, true);
  const readSourceFile = host.getSourceFile.bind(host);
  const loaded = new Set([entry]);
  const parsed = new Map<string, ts.SourceFile | undefined>();
  host.getSourceFile = (file, language, onError) => {
    if (!loaded.has(file)) return ts.createSourceFile(file, "", language);
    if (!parsed.has(file)) parsed.set(file, readSourceFile(file, language, onError));
    return parsed.get(file);
  };
  const load = (specifier: ts.StringLiteral): void => {
    const from = specifier.getSourceFile().fileName;
    const resolved = ts.resolveModuleName(specifier.text, from, options, host).resolvedModule;
    if (!resolved) throw new Error(`cannot resolve "${specifier.text}" from ${from}`);
    loaded.add(resolved.resolvedFileName);
  };

  let program: ts.Program | undefined;
  let checker: ts.TypeChecker;
  let exports: ts.Symbol[];
  for (;;) {
    const before = loaded.size;
    program = ts.createProgram([entry], options, host, program);
    checker = program.getTypeChecker();
    for (const file of program.getSourceFiles()) {
      if (!loaded.has(file.fileName)) continue;
      for (const statement of file.statements) {
        if (ts.isExportDeclaration(statement)) {
          const specifier = moduleSpecifierOf(statement);
          if (specifier) load(specifier);
        }
      }
    }
    exports = checker.getExportsOfModule(
      checker.getSymbolAtLocation(program.getSourceFile(entry)!)!,
    );
    for (const symbol of exports) {
      let alias = symbol;
      while (alias.flags & ts.SymbolFlags.Alias) {
        const target = checker.getImmediateAliasedSymbol(alias);
        if (!target?.declarations?.length) {
          const specifier = moduleSpecifierOf(alias.declarations![0]!);
          if (specifier) load(specifier);
          break;
        }
        alias = target;
      }
    }
    if (loaded.size === before) break;
  }

  const surface: Record<string, string[]> = {};
  for (const symbol of exports) {
    const declared =
      symbol.flags & ts.SymbolFlags.Alias ? checker.getAliasedSymbol(symbol) : symbol;
    if (!declared.declarations?.length)
      throw new Error(`cannot find where ${symbol.name} is declared`);
    const typeOnly = (symbol.declarations ?? []).some(
      (node) => ts.isExportSpecifier(node) && (node.isTypeOnly || node.parent.parent.isTypeOnly),
    );
    const isValue = !typeOnly && (declared.flags & ts.SymbolFlags.Value) !== 0;
    const file = declared.declarations![0]!.getSourceFile().fileName;
    const origin = /\/node_modules\/(@earendil-works\/[^/]+)\//.exec(file)?.[1] ?? "oppi";
    (surface[origin] ??= []).push(isValue ? symbol.name : `type ${symbol.name}`);
  }
  const name = (entry: string): string => entry.replace(/^type /, "");
  for (const names of Object.values(surface))
    names.sort((a, b) => (name(a) < name(b) ? -1 : name(a) > name(b) ? 1 : 0));
  return surface;
}

describe("oppi/v1 exports", () => {
  it("names every export, upstream ones by the package that declares them", () => {
    expect(exportSurface()).toEqual(EXPORTS);
  });

  it("exports at run time exactly the names that are not types", () => {
    const values = Object.values(EXPORTS)
      .flat()
      .filter((name) => !name.startsWith("type "));
    expect(Object.keys(v1).sort()).toEqual(values.sort());
  });
});
