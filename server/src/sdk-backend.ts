/**
 * Pi session backend — wraps pi's SDK AgentSession for in-process execution.
 *
 * Events flow through the translatePiEvent pipeline. The AgentEvent shapes
 * from subscribe() match the ServerMessage contract consumed by iOS.
 */

import { AgentConfigurationError } from "./agent-launch-errors.js";
import { safeErrorMessage } from "./log-utils.js";
import { noticeSettings, type NoticeSettings } from "./notices.js";
import { createLogger } from "./logger.js";
import { existsSync, mkdirSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { basename, dirname, join, posix, resolve as resolvePath } from "node:path";
import { isPathWithinRoot } from "./shared/path-utils.js";

import {
  createAgentSession,
  formatSkillsForPrompt,
  createAgentSessionRuntime,
  createBashToolDefinition,
  createReadToolDefinition,
  createWriteToolDefinition,
  createEditToolDefinition,
  createFindToolDefinition,
  createLsToolDefinition,
  type AgentSession,
  type AgentSessionEvent,
  type AgentSessionRuntime,
  type BuildSystemPromptOptions,
  type CreateAgentSessionRuntimeFactory,
  type ExtensionToolContext,
  type InlineExtension,
  type ResourceDiagnostic,
  type Skill,
  type ToolDefinition,
  type ToolInfo,
  type EventBus,
  SessionManager as PiSessionManager,
  createEventBus,
  DefaultResourceLoader,
  ModelRuntime,
  ModelRegistry,
  SettingsManager,
  getAgentDir,
  hasTrustRequiringProjectResources,
  resolveModelScopeWithDiagnostics,
} from "@earendil-works/pi-coding-agent";
import { getSystemMessageText, type ImageContent, type Message } from "@earendil-works/pi-ai";
import { getCurrentSystemMessage } from "@earendil-works/pi-ai/utils/transcript";
import {
  resolveEnabledScopedModels,
  resolveInitialScopedSessionPins,
} from "./session-scoped-models.js";

import type { AgentDefinition } from "./agent-definition.js";
import {
  agentPiTools,
  compileAgentCapabilities,
  type AgentBuiltinPluginFact,
  missingAgentSkillsWarning,
  selectAgentSkills,
  type CompiledAgentCapabilities,
} from "./agent-capabilities.js";
import { mcpServerFacts } from "./durable-mcp.js";
import { computeCacheWaste, type CacheMissModelPriceSource } from "./cache-miss.js";
import type { AgentBackend, SessionCommandList } from "./agent-backend.js";
import { extensionNameForAllowlist } from "./extension-loader.js";
import {
  addUsageToModelBreakdown,
  estimateTokensFromChars,
  estimateToolDeclarationTokens,
  sortedModelUsage,
  TOOLS_SUMMARIES_USAGE_KEY,
  TOOLS_SUMMARIES_USAGE_LABEL,
  type ContextToolSnapshot,
  type ContextToolSource,
  type SessionModelUsageSnapshot,
} from "./session-stats.js";
import {
  modelCandidatesFromRegistry,
  modelUnavailableMessage,
  RequiredModelUnavailableError,
  resolveModelRequest,
  resolveModelSwitch,
  stripModelThinkingLevel,
  typedProviderRefusal,
} from "./model-resolution.js";
import { isThinkingLevel, type ThinkingLevel } from "./shared/thinking-levels.js";
import { applyPendingProviderRegistrations } from "./extension-model-discovery.js";
import {
  managedProjectTrustContext,
  markedNotTrusted,
  resolveManagedProjectTrust,
  syncUntrustedProjectWarning,
  untrustedProjectResourcesWarning,
} from "./project-trust.js";
import { managedWorktreeMainCheckout } from "./worktrees.js";
import {
  availableMcpBuiltinNames,
  BUILTIN_EXTENSION_PATH_PREFIX,
  createMcpBuiltinExtensions,
  hostMcpOptions,
  mcpNeutralCwd,
  isBuiltinExtensionPath,
  type McpBuiltinName,
} from "./host-mcp-extensions.js";
import { classicSandboxMcp, sandboxMcpForWorkspace } from "./sandbox-mcp.js";
import { createLifecycleJournalExtension } from "./lifecycle-journal-extension.js";
import {
  createPromptContextJournalExtension,
  PromptContextJournal,
} from "./prompt-context-journal.js";
import { createNotifyExtension } from "./session-notify-extension.js";
import { shareCommands } from "./session-share.js";
import type { SessionNotifyPort } from "./session-push-notifier.js";
import {
  DEFAULT_MOBILE_OUTPUT_GUIDE_SETTINGS,
  type RevisionedEnabled,
} from "./settings/config-settings.js";
import type { ExtensionErrorEvent, PiStateSnapshot, SessionBackendEvent } from "./pi-events.js";
import { addSessionAttachmentFile, type SessionAttachmentKind } from "./session-attachments.js";
import type { ServerTelemetry } from "./telemetry/server-telemetry.js";
import type { ExtensionUIResponsePayload } from "./extension-ui-contract.js";
import {
  builtinPluginNames,
  resolveAgentPluginPaths,
  resolveAgentSkillPaths,
} from "./agent-plugin-selection.js";
import { piDefaultTools } from "./durable-agent.js";
import { piSystemPromptSections, piToolNames, SANDBOX_SYSTEM_PROMPT } from "./pi-global-config.js";
import {
  addendumParts,
  classicPromptSections,
  promptSectionSnapshots,
  promptSectionText,
  dropProviderPromptSource,
  providerPromptRows,
  providerPromptSections,
  trackProviderPromptReporters,
  type ProviderPromptSource,
  type ClassicPromptSources,
  type PromptSection,
} from "./prompt-sections.js";
import { readOppiPromptText } from "./oppi-prompt-texts.js";
import { resolveSandboxExtensions } from "./sandbox-host-extensions.js";
import { confineSandboxLoader, SandboxProjectFiles } from "./sandbox-project-files.js";
import { canonicalServerResourcePath } from "./server-resource-id.js";
import { SdkUiBridge } from "./sdk-ui-bridge.js";
import { hostMountValidationError } from "./host.js";
import { keepPreviousPiDefaults } from "./pi-defaults.js";
import { resolveSessionWorkRoot } from "./session-work-root.js";
import { resolveSandboxGuestCwd } from "./workspace-folder.js";
import { oppiAppendSystemPrompt } from "./oppi-docs.js";
import { CONTEXT_FILE_NAMES } from "./project-context-files.js";
import type { GondolinManager } from "./gondolin-manager.js";
import {
  readVmTextFileWithin,
  SANDBOX_RESOURCE_MAX_BYTES,
  type GondolinVm,
} from "./gondolin-ops.js";
import type { AiSharing, AiSharingRecipient } from "./shared/types/protocol.js";
import { answerSideModelAsks, modelRecipient, requireModelAllowed } from "./shared/ai-sharing.js";
import type { PromptContextItem, ServerConfig, Session, Workspace } from "./types.js";
import { callerSessionIdentityShellPrefix } from "./session-caller-identity.js";
import {
  SessionRuntimeTransaction,
  type SessionRuntimeTransactionPermit,
} from "./session-runtime-transaction.js";
import { createLiveEntryRendererLookup, type LiveEntryRendererSet } from "./trace.js";

export function toCommandLocation(
  value: string | undefined,
): "user" | "project" | "path" | undefined {
  if (value === "user" || value === "project" || value === "path") {
    return value;
  }
  return undefined;
}

type SessionCommandDescriptor = SessionCommandList["commands"][number];

/** `prompt`: the system prompt the panel's Whole prompt shows, which the window's split counts. */
function collectSessionContextComposition(
  session: AgentSession,
  prompt: string,
): {
  piSystemPromptChars: number;
  piSystemPromptTokens: number;
  agentsChars: number;
  agentsTokens: number;
  agentsFiles: Array<{ path: string; chars: number; tokens: number }>;
  skillsListingChars: number;
  skillsListingTokens: number;
  tools: ContextToolSnapshot[];
  compactionReserveTokens?: number;
} {
  const piSystemPromptChars = prompt.length;
  const piSystemPromptTokens = estimateTokensFromChars(piSystemPromptChars);

  const agentsFiles = session.resourceLoader.getAgentsFiles().agentsFiles.map((file) => {
    const chars = file.content.length;
    return {
      path: file.path,
      chars,
      tokens: estimateTokensFromChars(chars),
    };
  });

  const agentsChars = agentsFiles.reduce((sum, file) => sum + file.chars, 0);
  const agentsTokens = agentsFiles.reduce((sum, file) => sum + file.tokens, 0);

  const skillsListing = formatSkillsForPrompt(session.resourceLoader.getSkills().skills);
  const skillsListingChars = skillsListing.length;
  const skillsListingTokens = estimateTokensFromChars(skillsListingChars);

  return {
    piSystemPromptChars,
    piSystemPromptTokens,
    agentsChars,
    agentsTokens,
    agentsFiles,
    skillsListingChars,
    skillsListingTokens,
    tools: collectContextTools(session),
    // Auto-compaction runs once context passes the window minus this reserve.
    ...(session.autoCompactionEnabled
      ? {
          compactionReserveTokens: session.settingsManager.getCompactionReserveTokens(
            session.model,
          ),
        }
      : {}),
  };
}

/**
 * Tools the model can reach: the declared ones, sized with the description the request sends
 * (a `prepareLoadout` hook such as code mode's can rewrite it), and the ones it loads on demand.
 * Hidden tools and inactive direct tools are unreachable, so they cost nothing and are left out.
 */
function collectContextTools(session: AgentSession): ContextToolSnapshot[] {
  const hidden = hiddenDeclarations(session);
  const declared = new Map(
    session.agent.state.tools
      .filter((tool) => !hidden.has(tool.name))
      .map((tool) => [tool.name, tool]),
  );
  const extensionPaths = loadedExtensionPaths(session);
  return session.getAllTools().flatMap((tool) => {
    const offered = declared.get(tool.name);
    // A hidden declaration stays callable (code mode's `only` mode lists it), so it is on demand.
    const onDemand =
      hidden.has(tool.name) || tool.exposure === "codemode" || tool.exposure === "deferred";
    if (!offered && !onDemand) return [];
    return [
      {
        name: tool.name,
        tokens: estimateToolDeclarationTokens(offered ?? tool),
        inContext: offered !== undefined,
        source: contextToolSource(tool, extensionPaths),
      },
    ];
  });
}

/**
 * The options Pi builds the session's prompt from before any `before_agent_start` edit. Pi keeps
 * them only on the session's private state; the classic prompt sections test pins the field.
 */
function baseSystemPromptOptions(session: AgentSession): BuildSystemPromptOptions {
  return (session as unknown as { _baseSystemPromptOptions: BuildSystemPromptOptions })
    ._baseSystemPromptOptions;
}

/**
 * Declarations a `prepareLoadout` hook strips from every request while the tool stays active:
 * code mode's `only` mode hides each direct tool it can call. Pi keeps this set only on the
 * session's private state; the host MCP test pins the field.
 */
function hiddenDeclarations(session: AgentSession): ReadonlySet<string> {
  return (session as unknown as { _hiddenDeclarations: ReadonlySet<string> })._hiddenDeclarations;
}

/** Each extension's load path to the path its loaded-extension row reports. */
function loadedExtensionPaths(session: AgentSession): Map<string, string> {
  return new Map(
    session.resourceLoader
      .getExtensions()
      .extensions.map((extension) => [extension.path, loadedExtensionPath(extension)]),
  );
}

function loadedExtensionPath(extension: { path: string; resolvedPath?: string }): string {
  return extension.resolvedPath || extension.path;
}

const MCP_BUILTIN_EXTENSION_PATH = `${BUILTIN_EXTENSION_PATH_PREFIX}mcp`;

function contextToolSource(
  tool: ToolInfo,
  extensionPaths: ReadonlyMap<string, string>,
): ContextToolSource {
  const { path: loadPath, source } = tool.sourceInfo;
  if (tool.namespace && loadPath === MCP_BUILTIN_EXTENSION_PATH) {
    return { kind: "mcp", name: tool.namespace.aliases?.[0] ?? tool.namespace.name };
  }
  if (source === "builtin") return { kind: "builtin", name: "" };
  // The client joins an extension's tools to its row by this path, so report the row's path.
  const path = extensionPaths.get(loadPath) ?? loadPath;
  return { kind: "extension", name: extensionNameForAllowlist(path, tool.sourceInfo), path };
}

function collectLoadedSessionResources(session: AgentSession): {
  skills: Array<{ name: string; description?: string; path: string }>;
  extensions: Array<{ name: string; path: string }>;
} {
  const skills = session.resourceLoader.getSkills().skills.map((skill) => ({
    name: skill.name,
    description: skill.description,
    path: skill.baseDir,
  }));

  const extensions = session.resourceLoader.getExtensions().extensions.map((extension) => ({
    name: extensionNameForAllowlist(loadedExtensionPath(extension), extension.sourceInfo),
    path: loadedExtensionPath(extension),
  }));

  return { skills, extensions };
}

function collectModelUsage(entries: readonly unknown[]): SessionModelUsageSnapshot[] {
  const byModel = new Map<string, SessionModelUsageSnapshot>();

  for (const value of entries) {
    if (!value || typeof value !== "object") continue;
    const entry = value as Record<string, unknown>;

    if (entry.type === "message" && entry.message && typeof entry.message === "object") {
      const message = entry.message as Record<string, unknown>;
      if (message.role === "assistant") {
        const provider = typeof message.provider === "string" ? message.provider : "unknown";
        const configuredModel = typeof message.model === "string" ? message.model : "unknown";
        const model =
          typeof message.responseModel === "string" && message.responseModel.length > 0
            ? message.responseModel
            : configuredModel;
        addUsageToModelBreakdown(byModel, `${provider}/${model}`, model, provider, message.usage);
      } else if (message.role === "toolResult") {
        addUsageToModelBreakdown(
          byModel,
          TOOLS_SUMMARIES_USAGE_KEY,
          TOOLS_SUMMARIES_USAGE_LABEL,
          undefined,
          message.usage,
        );
      }
    } else if (entry.type === "compaction" || entry.type === "branch_summary") {
      addUsageToModelBreakdown(
        byModel,
        TOOLS_SUMMARIES_USAGE_KEY,
        TOOLS_SUMMARIES_USAGE_LABEL,
        undefined,
        entry.usage,
      );
    }
  }

  return sortedModelUsage(byModel);
}

const BUILTIN_SLASH_COMMANDS: readonly SessionCommandDescriptor[] = [
  {
    name: "reload",
    description: "Reload extensions, skills, prompts, and context files",
    source: "builtin",
  },
];

function collectSessionCommands(session: AgentSession): { commands: SessionCommandDescriptor[] } {
  const commands: SessionCommandDescriptor[] = [...BUILTIN_SLASH_COMMANDS, ...shareCommands()];

  for (const command of session.extensionRunner?.getRegisteredCommands() ?? []) {
    commands.push({
      name: command.name,
      description: command.description,
      source: "extension",
      path: command.sourceInfo.path,
    });
  }

  for (const template of session.promptTemplates) {
    commands.push({
      name: template.name,
      description: template.description,
      source: "prompt",
      location: toCommandLocation(template.sourceInfo.source),
      path: template.filePath,
    });
  }

  for (const skill of session.resourceLoader.getSkills().skills) {
    commands.push({
      name: `skill:${skill.name}`,
      description: skill.description,
      source: "skill",
      location: toCommandLocation(skill.sourceInfo.source),
      path: skill.filePath,
    });
  }

  return { commands };
}

type AttachmentToolExecute = ToolDefinition["execute"] & {
  __oppiAttachmentHelperWrapped?: true;
};

type AttachmentAddFileInput = {
  path: string;
  kind?: SessionAttachmentKind;
  mimeType?: string;
  fileName?: string;
  durationSeconds?: number;
  width?: number;
  height?: number;
  text?: string;
  deleteSource?: boolean;
};

type ExtensionContextWithAttachments = ExtensionToolContext & {
  attachments: {
    addFile(input: AttachmentAddFileInput): Record<string, unknown>;
  };
};

export function enforceLaunchModelPolicy(
  session: Session,
  resolvedModel: { provider: string; id: string } | undefined,
): void {
  if (session.launch?.modelPolicy !== "required" || !session.model) return;
  const requested = stripModelThinkingLevel(session.model).model.trim();
  const resolvedCanonical = resolvedModel
    ? `${resolvedModel.provider}/${resolvedModel.id}`
    : undefined;
  if (resolvedModel && (requested === resolvedCanonical || requested === resolvedModel.id)) return;
  throw new RequiredModelUnavailableError(session.model);
}

type PiThinkingLevel = Parameters<AgentSession["setThinkingLevel"]>[0];
// Fails to compile when AgentSession's levels and ours differ in either direction.
true satisfies [PiThinkingLevel, ThinkingLevel] extends [ThinkingLevel, PiThinkingLevel]
  ? true
  : false;

export function normalizeThinkingLevel(level: string | undefined): ThinkingLevel | undefined {
  if (level === undefined) return undefined;
  return isThinkingLevel(level) ? level : undefined;
}

/**
 * Resolve the model a session starts on. An exact stored `provider/id` keeps working
 * while its provider still has auth (Pi's available set), even after enabledModels
 * narrows the picker scope; Pi restores resumed sessions the same way. Everything
 * else, including unauthenticated local models, resolves through the catalog where
 * enabledModels scopes only the providers its patterns name.
 */
export function resolveSessionSeedModel(
  modelRegistry: Pick<ModelRegistry, "getAvailable" | "getAll">,
  modelId: string,
  enabledModels?: string[],
): ReturnType<ModelRegistry["find"]> {
  const requested = stripModelThinkingLevel(modelId).model.trim();
  const exact = modelRegistry
    .getAvailable()
    .find((model) => `${model.provider}/${model.id}` === requested);
  if (exact) return exact;
  const candidates = modelCandidatesFromRegistry(modelRegistry, enabledModels);
  return resolveModelRequest(modelId, candidates)?.candidate.model;
}

/**
 * Session start cwd: `resolveSessionWorkRoot` with creation, thrown on
 * unavailability. A start with no workspace row keeps the home fallback.
 */
export async function resolveSdkSessionCwdAsync(
  workspace?: Workspace,
  session?: Pick<Session, "workspaceId" | "worktreeId">,
  options: { dataDir?: string } = {},
): Promise<string> {
  const result = await resolveSessionWorkRoot(session ?? {}, workspace, options.dataDir, {
    create: true,
  });
  switch (result.kind) {
    case "ok":
      return result.root;
    case "worktree-unavailable":
      throw result.error;
    case "no-workspace":
    case "workspace-missing":
      return homedir();
  }
}

type AgentContextFile = { path: string; content: string };

type SkillLoadResult = {
  skills: Skill[];
  diagnostics: ResourceDiagnostic[];
};

type ExtensionLoadResult = ReturnType<DefaultResourceLoader["getExtensions"]>;

/** A resolved plugin path that no longer exists fails the reload before Pi presents it. */
export function assertSelectedAgentResourcesAvailable(
  selectedExtensionPaths: string[] | undefined,
): void {
  // `builtin:<name>` selections are not files; the selection resolver already
  // restricted them to built-ins this session supplies.
  const unavailableExtensions = (selectedExtensionPaths ?? []).filter(
    (path) => !isBuiltinExtensionPath(path) && !existsSync(path),
  );
  if (unavailableExtensions.length > 0) {
    throw new AgentConfigurationError(
      "agent_plugins_unavailable",
      { unavailablePlugins: unavailableExtensions },
      `Selected Agent plugin is unavailable: ${unavailableExtensions.join(", ")}`,
    );
  }
}

function assertSelectedAgentExtensionsLoaded(
  selectedPaths: string[] | undefined,
  result: ExtensionLoadResult,
): void {
  if (selectedPaths === undefined) return;
  const unavailableExtensions = selectedPaths.filter(
    (selectedPath) =>
      !result.extensions.some((extension) =>
        isBuiltinExtensionPath(selectedPath)
          ? extension.path === selectedPath
          : !extension.path.startsWith("<inline:") &&
            !isBuiltinExtensionPath(extension.path) &&
            (isPathWithin(selectedPath, extension.resolvedPath) ||
              isPathWithin(extension.resolvedPath, selectedPath)),
      ),
  );
  if (unavailableExtensions.length > 0) {
    throw new AgentConfigurationError(
      "agent_plugins_unavailable",
      { unavailablePlugins: unavailableExtensions },
      `Selected Agent plugin could not be loaded: ${unavailableExtensions.join(", ")}`,
    );
  }
}

function isPathWithin(parent: string, child: string): boolean {
  return isPathWithinRoot(resolvePath(child), resolvePath(parent));
}

/** Real path when it exists (symlinks followed), else the lexical path; like Pi's canonicalizePath. */

/**
 * A classic sandbox's `/skill:name args`, expanded through its workspace VM. Pi's own
 * expansion reads the Skill's (guest) path on the host; this `input` handler runs before it,
 * for prompts, steers, follow-ups, and extension-sent messages alike, and inline factories
 * load after file extensions, so it sees their transforms. An unreadable Skill is `handled`
 * here: throwing would only be caught by `emitInput`, after which `_expandSkillCommand`
 * `readFileSync`s that guest path on the host (a `SKILL.md` swapped for a symlink to a
 * VM-hidden `.env` would reach the prompt when the sandbox folder is `/workspace/<slug>`).
 */
function createSandboxSkillCommandExtension(
  expand: (text: string) => Promise<string>,
): InlineExtension {
  return {
    name: "oppi-sandbox-skill-command",
    factory: (pi) => {
      pi.on("input", async (event) => {
        if (!event.text.startsWith("/skill:")) return { action: "continue" };
        try {
          const text = await expand(event.text);
          return text === event.text ? { action: "continue" } : { action: "transform", text };
        } catch (error) {
          log.warn("sdk.sandbox_skill_command_unreadable", {
            error: safeErrorMessage(error),
          });
          return { action: "handled" };
        }
      });
    },
  };
}

/**
 * A classic sandbox's context file, read as a durable one is: the first of Pi's context-file
 * names at the guest root that the VM serves (its shadow and mount jail apply) within
 * `SANDBOX_RESOURCE_MAX_BYTES`, redacted. A refused or oversized file is left out.
 */
async function readSandboxContextFiles(
  vm: GondolinVm,
  hostCwd: string,
  guestCwd: string,
): Promise<AgentContextFile[]> {
  for (const name of CONTEXT_FILE_NAMES) {
    const path = posix.join(guestCwd, name);
    const read = await readVmTextFileWithin(vm, path, SANDBOX_RESOURCE_MAX_BYTES).catch(
      () => undefined,
    );
    if (read && "tooLarge" in read) {
      log.warn("sdk.sandbox_context_file_too_large", {
        path,
        maxBytes: SANDBOX_RESOURCE_MAX_BYTES,
      });
    } else if (read) {
      return [{ path, content: redactHostEnvironment(read.text, hostCwd, guestCwd) }];
    }
  }
  return [];
}

function replaceAllLiteral(value: string, search: string, replacement: string): string {
  return search ? value.split(search).join(replacement) : value;
}

export function redactHostEnvironment(value: string, hostCwd: string, guestCwd: string): string {
  let redacted = replaceAllLiteral(value, hostCwd, guestCwd);
  const home = homedir();
  redacted = replaceAllLiteral(redacted, home, "/workspace/.host-home");
  redacted = replaceAllLiteral(redacted, basename(home), "host-user");
  return redacted;
}

export interface SdkBackendConfig {
  session: Session;
  workspace?: Workspace;
  /** Called for SDK agent events and extension callback events. */
  onEvent: (event: SessionBackendEvent) => void;
  /** Called when the session ends. */
  onEnd: (reason: string) => void;
  /** Oppi server data directory for session-owned tool attachments. */
  dataDir: string;
  /** Every workspace, read when a sandbox VM boots (`SdkBackend.ensureSandboxWorkspaceVm`). */
  listWorkspaces: () => readonly Workspace[];
  /** Server telemetry for SDK session setup timing. */
  metrics?: ServerTelemetry;
  /** Saved Agent definition used to configure this runtime. */
  agentDefinition?: AgentDefinition;
  /**
   * Oppi's own plugin tools, for an Agent that cannot edit files and names no plugins (see
   * `agent-capabilities.ts`); `null` means the catalog could not be read, which refuses such an
   * Agent's launch.
   */
  getBuiltinPluginFacts?: () => Promise<readonly AgentBuiltinPluginFact[] | null>;

  /** The prompt hint switches, read at each resource load: absent adds no hint. */
  getPromptHints?: () => Pick<ServerConfig, "oppiDocsPrompt" | "oppiCliPrompt">;
  /** Reads one atomic Mobile Output Guide snapshot for each managed runtime rebuild. */
  getMobileOutputGuideSettings?: () => RevisionedEnabled;
  /**
   * The server's MCP switch (`features.mcp`), read at each runtime build: while off the session
   * loads no MCP servers, and an Agent's `builtin:mcp` selection is left out. Absent means on.
   */
  mcpEnabled?: () => boolean;
  /** Startup-only relay, registered before protected project resources load. */
  onUIBridgeReady?: (bridge: SdkUiBridge | undefined) => void;
  hasUI?: () => boolean;
  /** Offers the agent `notify` tool while the server allows it for this session. */
  notify?: SessionNotifyPort;
  /** Whether the `oppi-notify` plugin row is on, read at each resource load. Absent means on. */
  notifyEnabled?: () => boolean;
  /** Live Voice `speak` for this session's agent, active only while a call is attached. */
  liveVoiceExtension?: (sessionId: string) => InlineExtension | undefined;
}

type MobileOutputGuideSettingsHolder = {
  snapshot: RevisionedEnabled;
};

type QueuedModelTurnInput = {
  message: string;
  images?: Array<{ type: "image"; data: string; mimeType: string }>;
};

export type QueuedModelTurnBatch = {
  prompt?: QueuedModelTurnInput;
  steering: QueuedModelTurnInput[];
  followUp: QueuedModelTurnInput[];
};

export const QUEUE_RECONCILIATION_REQUIRED_ERROR =
  "Queue reconciliation required: restart the session to reconcile its native queue";

export const SDK_RUNTIME_LIFECYCLE_TIMEOUT_MS = 5_000;

type SdkRuntimeLifecycleOperation = "reload" | "stop";

type SdkBackendForcedDisposeResult = {
  disposal: "forced";
  /** Local cleanup failures retained even when Pi cleanup has a stronger primary cause. */
  diagnosticReason?: string;
} & (
  | {
      cause: "extension_shutdown_timeout";
      timeoutMs: number;
    }
  | {
      cause: "runtime_dispose_error";
    }
  | {
      cause: "lifecycle_timeout";
      operation: "reload" | "stop";
      timeoutMs: number;
    }
  | {
      cause: "local_cleanup_error";
    }
);

export type SdkBackendDisposeResult = { disposal: "graceful" } | SdkBackendForcedDisposeResult;

export class QueuedModelTurnsReconciliationError extends Error {
  constructor(
    readonly replacementError: unknown,
    readonly rollbackError: unknown,
  ) {
    super(
      `Queue reconciliation required: ${safeErrorMessage(replacementError)} and ${safeErrorMessage(rollbackError)}; restart the session to reconcile its native queue`,
    );
    this.name = "QueuedModelTurnsReconciliationError";
  }
}

/**
 * A classic extension list that is exact also has to carry the packages the capability toggles
 * need: `ask` and `subagents` are Pi packages, not Pi built-ins. A missing one loses that tool and
 * says nothing, because the Agent did not ask for it by name.
 */
async function withTogglePlugins(
  paths: string[],
  definition: AgentDefinition | undefined,
  where: {
    cwd: string;
    agentDir: string;
    settingsManager: Parameters<typeof resolveAgentPluginPaths>[3];
    sandboxHostExtensionIds: readonly string[] | undefined;
  },
): Promise<string[]> {
  if (!definition) return paths;
  const capabilities = definition.capabilities ?? {};
  const wanted = [
    ...(capabilities.ask === true ? ["ask"] : []),
    ...(capabilities.subagent === true ? ["subagents"] : []),
  ];
  if (!wanted.length) return paths;
  try {
    const extra = await resolveAgentPluginPaths(
      wanted,
      where.cwd,
      where.agentDir,
      where.settingsManager,
      undefined,
      where.sandboxHostExtensionIds,
    );
    return [...new Set([...paths, ...(extra ?? [])])];
  } catch {
    return paths;
  }
}

/**
 * The session's Pi settings with the Agent's own Pi tools (plus `codemode` when an admitted MCP
 * server is reached through it, from `agentPiTools`) in place of the Pi Tools setting.
 *
 * Pi grants a name in its `defaultTools` and denies one outside it; there is no third option, so an
 * Agent that states its tools states that session's `defaultTools`. Every method still runs on the
 * real manager — this session keeps reading and writing the same settings file — and only
 * `getDefaultTools` answers differently. The exclusions in the same plan deny what Pi would
 * otherwise add (a plugin's tools the Agent did not name).
 */
function withAgentTools<T extends object>(settings: T, tools: readonly string[]): T {
  const selected = [...tools];
  return new Proxy(settings, {
    get(target, property) {
      if (property === "getDefaultTools") return () => [...selected];
      const value = Reflect.get(target, property, target) as unknown;
      return typeof value === "function"
        ? (value as (...args: unknown[]) => unknown).bind(target)
        : value;
    },
  });
}

/** Whether the Agent's own Pi tools asked for the search, or it follows the setting. */
function wantsToolSearch(compiled: CompiledAgentCapabilities): boolean {
  return compiled.tools === undefined || compiled.tools.includes("tool_search");
}

/**
 * The Pi built-ins an exact extension list has to name. An Agent that selects plugins gets
 * `noExtensions: true`, so MCP, codemode, and tool search load only when they are listed: the
 * compiler already decided whether this session affords them.
 */
function withCompiledBuiltins(
  paths: string[] | undefined,
  compiled: CompiledAgentCapabilities | undefined,
  options: {
    mcpOn: boolean;
    /** Built-ins this runtime may load (`availableMcpBuiltinNames`). */
    builtins: readonly McpBuiltinName[];
    piTools: ReadonlySet<string>;
  },
): string[] | undefined {
  if (paths === undefined || compiled === undefined) return paths;
  const wanted: McpBuiltinName[] = [];
  if (compiled.mcp.enabled && options.mcpOn) wanted.push("mcp");
  // A plan that affords tool search loads it even with no server: a plugin's deferred tools are
  // declared to nobody until the search extension is there to load them.
  if ((compiled.mcp.enabled && options.mcpOn) || compiled.discovery.includes("tool_search"))
    wanted.push("tool-search");
  // An Agent that follows the Pi Tools setting keeps codemode when the setting enables it (local
  // JS batching); an Agent with its own tool set gets it only when it names it or an admitted MCP
  // server is reached through it.
  const codemode =
    compiled.discovery.includes("codemode") ||
    (compiled.tools === undefined && options.piTools.has("codemode"));
  if (codemode) wanted.push("codemode");
  const additions = wanted
    .filter((name) => options.builtins.includes(name))
    .map((name) => `${BUILTIN_EXTENSION_PATH_PREFIX}${name}`)
    .filter((path) => !paths.includes(path));
  return [...paths, ...additions];
}

/**
 * VM-backed file tools a sandbox session may expose. Host grep/find are not
 * in this set; customTools overwrite those names with guest implementations.
 */
const SANDBOX_TOOL_NAMES = ["read", "bash", "edit", "write", "ls", "find", "grep"] as const;
const SANDBOX_TOOL_NAME_SET = new Set<string>(SANDBOX_TOOL_NAMES);

/**
 * Intersect a sandbox allowlist with the VM file-tool set.
 *
 * workspace.tools is the fallback when no Agent/launch allowlist is set and
 * stays intersected with SANDBOX_TOOL_NAMES. Agent/launch allowlists replace
 * that fallback and keep selected host-side extension tools. File builtins
 * stay guest-backed via customTools + noTools:builtin. Unknown/stale
 * Agent/launch names stay listed so Pi can
 * ignore them and the existing session warning can report them.
 */
function intersectSandboxToolAllowlist(
  allowed: readonly string[] | undefined,
  reserved: readonly string[] = [],
  options: { keepHostExtensionTools?: boolean } = {},
): { allowed?: string[]; dropped: string[] } {
  if (!allowed) return { dropped: [] };
  const reservedSet = new Set(reserved);
  const kept: string[] = [];
  const dropped: string[] = [];
  const keepHostExtensionTools = options.keepHostExtensionTools === true;
  for (const name of allowed) {
    if (SANDBOX_TOOL_NAME_SET.has(name) || reservedSet.has(name)) {
      if (!kept.includes(name)) kept.push(name);
      continue;
    }
    if (keepHostExtensionTools) {
      // Selected host-side extension tools must survive an Agent/launch
      // allowlist. Stale names stay listed so Pi can ignore them and the
      // existing session warning can report them.
      if (!kept.includes(name)) kept.push(name);
      continue;
    }
    if (!dropped.includes(name)) dropped.push(name);
  }
  return { allowed: kept, dropped };
}

const log = createLogger({ base: { component: "sdk_backend" } });

function syncSessionIdentityFromManager(session: Session, manager: PiSessionManager): void {
  const sessionFile = manager.getSessionFile();
  if (sessionFile) {
    session.piSessionFile = sessionFile;
    const knownFiles = new Set(session.piSessionFiles ?? []);
    knownFiles.add(sessionFile);
    session.piSessionFiles = [...knownFiles];
  }
}

/** Product fork: mint Session.id first, then create a distinct Pi JSONL with that id. */
export function forkPiSessionFrom(
  sourcePath: string,
  targetCwd: string,
  id: string,
): { sessionFile?: string; sessionId: string } {
  const manager = PiSessionManager.forkFrom(sourcePath, targetCwd, undefined, { id });
  const sessionId = manager.getSessionId();
  if (sessionId !== id) {
    throw new Error(`Forked Pi session id ${sessionId} does not match minted Session.id ${id}`);
  }
  return {
    sessionFile: manager.getSessionFile(),
    sessionId,
  };
}

/**
 * Wraps a pi AgentSession for use by SessionManager.
 *
 * Lifecycle:
 *   const backend = await SdkBackend.create(config);
 *   backend.prompt("hello");
 *   backend.abort();
 *   backend.dispose();
 */
/**
 * Pi event-bus channel where an extension announces work that will wake its session later,
 * such as running background jobs or supervised children. Payload: `{ source, count,
 * survivesRestart?, lost? }`, the extension's current totals; zero withdraws them. Work that
 * does not survive a restart makes a restart prompt the session. `lost` counts notices about
 * work an earlier process already lost, queued for the session's next turn; a restart resume
 * prompts a session that reports any. See docs/extensions/index.md.
 */
export const PENDING_WAKE_CHANNEL = "oppi:pending-wake:v1";

/** Pi custom message type of a note from the server in a classic session's context. */
const CONTEXT_NOTE_CUSTOM_TYPE = "oppi-context-note";

export interface PendingWakeTracker {
  pending(): boolean;
  lostOnRestart(): boolean;
  reportsLostWork(): boolean;
}

interface WakeHold {
  waiting: boolean;
  survivesRestart: boolean;
  lost: boolean;
}

/** Listen on `bus` for the extensions' current pending wakes. */
export function trackPendingWake(bus: EventBus): PendingWakeTracker {
  const holds = new Map<string, WakeHold>();
  const positive = (value: unknown): boolean =>
    typeof value === "number" && Number.isFinite(value) && value > 0;
  bus.on(PENDING_WAKE_CHANNEL, (data) => {
    const { source, count, survivesRestart, lost } = (data ?? {}) as {
      source?: unknown;
      count?: unknown;
      survivesRestart?: unknown;
      lost?: unknown;
    };
    if (typeof source !== "string" || !source) return;
    const hold: WakeHold = {
      waiting: positive(count),
      survivesRestart: survivesRestart === true,
      lost: positive(lost),
    };
    if (hold.waiting || hold.lost) holds.set(source, hold);
    else holds.delete(source);
  });
  const some = (test: (hold: WakeHold) => boolean): boolean => [...holds.values()].some(test);
  return {
    pending: () => some((hold) => hold.waiting),
    lostOnRestart: () => some((hold) => hold.waiting && !hold.survivesRestart),
    reportsLostWork: () => some((hold) => hold.lost),
  };
}

export class SdkBackend implements AgentBackend {
  private static readonly DEFAULT_STEERING_MODE = "all" as const;
  private static readonly DEFAULT_FOLLOW_UP_MODE = "one-at-a-time" as const;
  /** Maximum graceful cleanup time within the documented stop bound. */
  static readonly RUNTIME_LIFECYCLE_TIMEOUT_MS = SDK_RUNTIME_LIFECYCLE_TIMEOUT_MS;
  private static _gondolinManager: GondolinManager | undefined;

  /**
   * Shared VM owner for both managed backends; never create a parallel VM. `listWorkspaces` is
   * read when the VM boots: a Skill another sandbox's guest can change is not mounted, and a
   * workspace folder another sandbox's guest can retarget refuses the boot.
   */
  static async ensureSandboxWorkspaceVm(
    workspace: Workspace,
    hostCwd: string,
    listWorkspaces: () => readonly Workspace[],
  ): Promise<GondolinVm> {
    const { GondolinManager, isQemuAvailable } = await import("./gondolin-manager.js");
    if (!(await isQemuAvailable())) {
      throw new Error(
        "Sandbox mode requires QEMU but it is not installed on the server. " +
          "Install with: brew install qemu (macOS) or apt install qemu-system (Linux)",
      );
    }
    // Lazy singleton — shared across all sessions for VM reuse.
    SdkBackend._gondolinManager ??= new GondolinManager();
    // Do not inject Oppi/pi provider credentials into the guest by default.
    // The host process owns model calls; sandbox commands must opt into any
    // future secret bridge explicitly instead of inheriting LLM API keys.
    return SdkBackend._gondolinManager.ensureWorkspaceVm(
      workspace,
      hostCwd,
      listWorkspaces,
      {},
      workspace.sandboxConfig?.env,
      resolveSandboxGuestCwd(workspace),
    );
  }

  /** Stop one workspace VM. No-op when sandbox mode has never booted. */
  static async stopWorkspaceVm(workspaceId: string): Promise<void> {
    await SdkBackend._gondolinManager?.stopWorkspaceVm(workspaceId);
  }

  /** Stop every workspace VM. Wired from server shutdown. */
  static async stopAllWorkspaceVms(): Promise<void> {
    await SdkBackend._gondolinManager?.stopAll();
  }

  /** Cancel idle VM teardown while this sandbox session is busy. */
  static noteWorkspaceBusy(workspaceId: string, sessionId: string): void {
    SdkBackend._gondolinManager?.noteWorkspaceBusy(workspaceId, sessionId);
  }

  /** Start idle VM teardown when this sandbox session is ready/stopped/error. */
  static noteWorkspaceIdle(workspaceId: string, sessionId: string): void {
    SdkBackend._gondolinManager?.noteWorkspaceIdle(workspaceId, sessionId);
  }

  private runtime: AgentSessionRuntime;
  private unsub: (() => void) | null = null;
  private readonly emitEvent: (event: SessionBackendEvent) => void;
  private readonly uiBridge: SdkUiBridge;
  private shutdownCleanupPromise: Promise<SdkBackendDisposeResult> | null = null;
  private forcedDisposalResult: SdkBackendDisposeResult | undefined;
  private readonly sessionManagerDisplayCwd?: string;
  private readonly oppiSessionId: string;
  private readonly dataDir?: string;
  private readonly mobileOutputGuideSettingsHolder?: MobileOutputGuideSettingsHolder;
  private readonly getMobileOutputGuideSettings?: () => RevisionedEnabled;
  private readonly assertSelectedResourcesAvailableBeforeReload?: () => void;
  private readonly consumeSelectedResourceReloadError?: () => Error | undefined;
  private entryRendererGeneration = 0;
  private selectedResourceInvariantError?: string;
  private runtimeTransaction = new SessionRuntimeTransaction();
  private requestedExclusiveOperations: Array<{ name: string }> = [];
  private queueReconciliationRequired = false;
  private disposed = false;
  private localCleanupFailures: string[] = [];
  private readonly pendingWake: PendingWakeTracker;
  /** This session's extension load, whose prompt declarations end when the backend does. */
  private readonly providerPrompts?: ProviderPromptSource;
  /** What the sender of the newest message allowed; undefined when no app sent it. */
  private messageSharing?: AiSharing;
  private readonly promptContextJournal?: { current?: PromptContextJournal };

  private constructor(
    runtime: AgentSessionRuntime,
    emitEvent: (event: SessionBackendEvent) => void,
    oppiSessionId: string,
    dataDir?: string,
    cwdOverrides?: { displayCwd?: string },
    mobileOutputGuideRuntimeSettings?: {
      holder: MobileOutputGuideSettingsHolder;
      get: () => RevisionedEnabled;
    },
    assertSelectedResourcesAvailableBeforeReload?: () => void,
    consumeSelectedResourceReloadError?: () => Error | undefined,
    uiBridge?: SdkUiBridge,
    pendingWake: PendingWakeTracker = {
      pending: () => false,
      lostOnRestart: () => false,
      reportsLostWork: () => false,
    },
    providerPrompts?: ProviderPromptSource,
    promptContextJournal?: { current?: PromptContextJournal },
    private readonly promptSources: ClassicPromptSources = {
      preamble: { kind: "pi", name: "" },
      appends: [],
    },
  ) {
    this.pendingWake = pendingWake;
    this.providerPrompts = providerPrompts;
    this.promptContextJournal = promptContextJournal;
    this.runtime = runtime;
    this.emitEvent = emitEvent;
    this.oppiSessionId = oppiSessionId;
    this.dataDir = dataDir;
    this.mobileOutputGuideSettingsHolder = mobileOutputGuideRuntimeSettings?.holder;
    this.getMobileOutputGuideSettings = mobileOutputGuideRuntimeSettings?.get;
    this.assertSelectedResourcesAvailableBeforeReload =
      assertSelectedResourcesAvailableBeforeReload;
    this.consumeSelectedResourceReloadError = consumeSelectedResourceReloadError;
    this.sessionManagerDisplayCwd = cwdOverrides?.displayCwd;
    this.uiBridge = uiBridge ?? new SdkUiBridge(emitEvent, () => this.disposed);
    this.restoreSessionManagerDisplayCwd();
    this.subscribeToCurrentSession();
  }

  private get piSession(): AgentSession {
    return this.runtime.session;
  }

  private get modelRegistry(): ModelRegistry {
    return new ModelRegistry(this.runtime.services.modelRuntime);
  }

  private restoreSessionManagerDisplayCwd(): void {
    if (!this.sessionManagerDisplayCwd) {
      return;
    }

    // Pi's cwd-existence guard runs in the host process, so sandbox session
    // switches need a host cwd override. Keep the live session manager aligned
    // with the sandbox-visible cwd after that guard has passed, so host paths do
    // not leak through extension/session-manager APIs.
    (this.piSession.sessionManager as unknown as { cwd?: string }).cwd =
      this.sessionManagerDisplayCwd;
  }

  private static createPiSessionManager(
    session: Session,
    cwd: string,
    cwdExistsOverride: string = cwd,
  ): PiSessionManager {
    const piSessionFile = session.piSessionFile;
    if (session.ephemeral) {
      return PiSessionManager.inMemory(cwd, { id: session.id });
    }
    if (piSessionFile) {
      return PiSessionManager.open(piSessionFile, undefined, cwdExistsOverride);
    }

    const manager = PiSessionManager.create(cwd, undefined, { id: session.id });
    const sessionFile = manager.getSessionFile();
    if (cwdExistsOverride === cwd || !sessionFile) {
      return manager;
    }

    const header = manager.getHeader();
    if (header) {
      mkdirSync(dirname(sessionFile), { recursive: true });
      writeFileSync(sessionFile, `${JSON.stringify(header)}\n`);
    }
    return PiSessionManager.open(sessionFile, undefined, cwdExistsOverride);
  }

  static async create(config: SdkBackendConfig): Promise<SdkBackend> {
    const createStartMs = Date.now();
    const { session, workspace, onEvent, onEnd: _onEnd } = config;
    const initialHostCwd = await resolveSdkSessionCwdAsync(workspace, session, {
      dataDir: config.dataDir,
    });
    const sandboxMode = workspace?.runtime === "sandbox";
    const displayCwd = sandboxMode ? resolveSandboxGuestCwd(workspace) : initialHostCwd;
    // Sandboxes persist a guest/display cwd in Pi session state and need a real
    // host path only for Pi's existence check.
    const piSessionCwd = sandboxMode ? displayCwd : initialHostCwd;
    const cwdExistsOverride = sandboxMode ? initialHostCwd : piSessionCwd;
    const hostMountError = hostMountValidationError(workspace?.hostMount);
    if (hostMountError) {
      throw new Error(hostMountError);
    }
    const agentDir = getAgentDir();
    const initialSessionManager = SdkBackend.createPiSessionManager(
      session,
      piSessionCwd,
      cwdExistsOverride,
    );
    syncSessionIdentityFromManager(session, initialSessionManager);

    const agentDefinition = config.agentDefinition;
    const managedSession = (session.runtime ?? "oppi") !== "pi-tui";
    const getMobileOutputGuideSettings =
      config.getMobileOutputGuideSettings ?? (() => DEFAULT_MOBILE_OUTPUT_GUIDE_SETTINGS);
    const mobileOutputGuideSettingsHolder: MobileOutputGuideSettingsHolder = {
      snapshot: DEFAULT_MOBILE_OUTPUT_GUIDE_SETTINGS,
    };
    let bridgeDisposed = false;
    const backendRef: { current?: SdkBackend } = {};
    // The running runtime's journal of placed prompt context: a reload builds a new runtime and
    // replaces it, so a placement never reaches the session file of a runtime Pi no longer runs.
    const promptContextJournal: { current?: PromptContextJournal } = {};
    // Where the prompt's `preamble` and `addendum` come from, for the Context panel; the
    // loader's append callback refreshes the appends on every load and reload.
    const promptSources: ClassicPromptSources = {
      preamble:
        agentDefinition?.instructions?.mode === "replace"
          ? { kind: "agent", name: agentDefinition.name }
          : sandboxMode
            ? { kind: "oppi", name: "Sandbox prompt" }
            : { kind: "pi", name: "" },
      appends: [],
    };
    // One bus for every loader this backend builds, so a reload or session replacement
    // keeps reporting pending wakes to the same listener.
    const extensionEvents = createEventBus();
    const pendingWake = trackPendingWake(extensionEvents);
    answerSideModelAsks(extensionEvents, () => {
      const backend = backendRef.current;
      return { sharing: backend?.messageSharing, models: backend?.runtime.services.modelRuntime };
    });
    // Above the loader: a provider's stream code declares what it sends as its extension loads, and
    // the source keeps this session's declaration apart from another session's.
    const providerPrompts = trackProviderPromptReporters(extensionEvents);
    const uiBridge = new SdkUiBridge(
      onEvent,
      () => bridgeDisposed || backendRef.current?.disposed === true,
    );
    config.onUIBridgeReady?.(uiBridge);
    const trustUI = uiBridge.createContext();
    let assertSelectedResourcesAvailableBeforeReload: (() => void) | undefined;
    let consumeSelectedResourceReloadError: (() => Error | undefined) | undefined;
    const createRuntimeFactory: CreateAgentSessionRuntimeFactory = async ({
      cwd,
      agentDir: runtimeAgentDir,
      sessionManager,
      sessionStartEvent,
    }) => {
      if (managedSession) {
        mobileOutputGuideSettingsHolder.snapshot = getMobileOutputGuideSettings();
      }
      const hostCwd = sandboxMode ? initialHostCwd : cwd;
      const guestCwd = sandboxMode && workspace ? resolveSandboxGuestCwd(workspace) : cwd;
      const sessionCwd = sandboxMode ? guestCwd : cwd;
      const modelRuntime = await ModelRuntime.create({
        authPath: join(runtimeAgentDir, "auth.json"),
        modelsPath: join(runtimeAgentDir, "models.json"),
      });
      const trustManagedProject = managedSession && !sandboxMode;
      const sandboxProjectFiles = sandboxMode
        ? new SandboxProjectFiles({
            cwd: hostCwd,
            agentDir: runtimeAgentDir,
            dataDir: config.dataDir,
          })
        : undefined;
      const settingsManager = keepPreviousPiDefaults(
        SettingsManager.create(hostCwd, runtimeAgentDir, {
          projectTrusted: !trustManagedProject && !sandboxMode,
        }),
      );
      await sandboxProjectFiles?.provideSettings(settingsManager);
      const sandboxHostExtensionIds = sandboxMode
        ? (workspace?.sandboxConfig?.hostExtensions ?? [])
        : undefined;
      // A project marked not trusted has no say in which program a global MCP server runs.
      let mcpStartsInProject = true;
      let sessionTrust: boolean | undefined;
      // The Agent's own plugin selection decides the classic extension list; undefined is Pi
      // discovery. It is resolved before the trust decision, which bootstraps the project-trust
      // extensions from exactly these paths while the project is still untrusted.
      // A bare Agent names no plugin: plain Pi, with none of the owner's extensions. Oppi's
      // built-in feature plugins are durable-only, so a classic session goes without them.
      const strictPluginPaths = agentDefinition
        ? await resolveAgentPluginPaths(
            agentDefinition.capabilities?.plugins ?? [],
            hostCwd,
            runtimeAgentDir,
            settingsManager,
            builtinPluginNames(
              config.getBuiltinPluginFacts ? await config.getBuiltinPluginFacts() : undefined,
            ),
            sandboxHostExtensionIds,
          )
        : undefined;
      const selectedAgentExtensionPaths =
        strictPluginPaths === undefined
          ? undefined
          : await withTogglePlugins(strictPluginPaths, agentDefinition, {
              cwd: hostCwd,
              agentDir: runtimeAgentDir,
              settingsManager,
              sandboxHostExtensionIds,
            });
      const resolveTrust = async (): Promise<void> => {
        if (!trustManagedProject) {
          syncUntrustedProjectWarning(session, undefined);
          return;
        }
        const inheritedTrustCwd = await managedWorktreeMainCheckout(
          workspace,
          hostCwd,
          config.dataDir,
        );
        // Nothing to gate is not a decision: do not cache it. Protected files
        // added mid-session (an agent can write `.pi/mcp.json`) must reach a real
        // trust decision on the next /reload, as in Pi's own per-call check.
        if (!hasTrustRequiringProjectResources(hostCwd)) {
          syncUntrustedProjectWarning(session, undefined);
          mcpStartsInProject = !markedNotTrusted(hostCwd, runtimeAgentDir, inheritedTrustCwd);
          settingsManager.setProjectTrusted(true);
          await settingsManager.reload();
          return;
        }
        // Remember a session-only/default-allow decision across /reload. A runtime
        // replacement gets a new cwd-bound decision through this factory.
        sessionTrust ??= await resolveManagedProjectTrust(
          hostCwd,
          runtimeAgentDir,
          settingsManager,
          managedProjectTrustContext(hostCwd, config.hasUI?.() ?? false, trustUI),
          (extensionPath, error) =>
            onEvent({
              type: "extension_error",
              extensionPath,
              event: "project_trust",
              error: safeErrorMessage(error),
            }),
          selectedAgentExtensionPaths,
          inheritedTrustCwd,
        );
        const trustWarning = sessionTrust ? undefined : untrustedProjectResourcesWarning(hostCwd);
        if (syncUntrustedProjectWarning(session, trustWarning) && trustWarning) {
          log.warn("sdk.project_untrusted", {
            sessionId: session.id,
            cwd: hostCwd,
            warning: trustWarning,
          });
        }
        mcpStartsInProject = sessionTrust;
        settingsManager.setProjectTrusted(sessionTrust);
        await settingsManager.reload();
      };
      await resolveTrust();
      // Pi MCP/codemode/tool-search: on for managed sessions; sandboxes get no codemode.
      const mcpBuiltinNames = availableMcpBuiltinNames({
        managed: managedSession,
        sandbox: sandboxMode,
      });
      // The server's MCP switch: off loads no MCP servers. An Agent that selects `builtin:mcp`
      // still starts, without it.
      const mcpOn = config.mcpEnabled?.() ?? true;
      const loadedBuiltinNames = mcpOn
        ? mcpBuiltinNames
        : mcpBuiltinNames.filter((name) => name !== "mcp");
      // A sandbox loads host extensions only by opt-in: its Agent's selection or the
      // workspace's `hostExtensions`. Their tools run in this process, past the VM.
      const sandboxExtensions = sandboxMode
        ? await resolveSandboxExtensions({
            cwd: hostCwd,
            agentDir: runtimeAgentDir,
            settingsManager,
            selectedPaths: selectedAgentExtensionPaths,
            hostExtensionIds: sandboxHostExtensionIds ?? [],
            builtinNames: mcpBuiltinNames,
          })
        : undefined;
      if (sandboxExtensions?.unavailable.length) {
        const warning = `This sandbox's host extensions are not installed, are turned off, or have a path with a character Pi changes (a space at the end, \\ or ?): ${sandboxExtensions.unavailable.join(", ")}. Fix the workspace's sandboxConfig.hostExtensions.`;
        session.warnings = [...new Set([...(session.warnings ?? []), warning])];
      }
      if (sandboxExtensions?.inWorkspace.length) {
        // Otherwise the extension is just missing: its package says it runs in a sandbox.
        const skipped = sandboxExtensions.inWorkspace
          .map((extension) => `${extension.package} (${extension.id})`)
          .join(", ");
        const warning = `This sandbox did not load extensions that its workspace folder holds or its .pi/settings.json names: ${skipped}. To load one on the host, add its ID to the workspace's sandboxConfig.hostExtensions.`;
        session.warnings = [...new Set([...(session.warnings ?? []), warning])];
      }
      // A sandbox gets only the global servers its owner picked, with stdio servers
      // run inside the VM. Servers connect at session_start, after the VM exists below.
      let sandboxVm: GondolinVm | undefined;
      const sandboxMcpPicks =
        sandboxMode && mcpOn ? (workspace?.sandboxConfig?.mcpServers ?? []) : [];
      // A classic sandbox has no codemode: its servers' codemode tools load through tool_search.
      const sandboxMcp =
        sandboxMode && mcpOn && workspace
          ? classicSandboxMcp(
              await sandboxMcpForWorkspace({
                workspace,
                agentDir: runtimeAgentDir,
                dataDir: config.dataDir ?? join(runtimeAgentDir, "oppi"),
                guestCwd,
                // This session's own VM. Re-ensuring could stop a newer session's VM whose
                // settings differ, and bring back this session's older Allowed Hosts.
                vm: async () => {
                  if (!sandboxVm) throw new Error("The sandbox VM is not ready");
                  return sandboxVm;
                },
              }),
            )
          : undefined;
      const hostMcp =
        !sandboxMode && loadedBuiltinNames.includes("mcp")
          ? await hostMcpOptions(() =>
              mcpStartsInProject ? undefined : mcpNeutralCwd(config.dataDir),
            )
          : undefined;
      // What this Agent may do here: one compiler answer, which the tool policy, the extension
      // list, the Skills filter, and the context toggles below all read.
      // Only an Agent's compile needs the catalog.
      const agentBuiltinFacts =
        agentDefinition && config.getBuiltinPluginFacts
          ? await config.getBuiltinPluginFacts()
          : undefined;
      const compiled = agentDefinition
        ? compileAgentCapabilities({
            definition: agentDefinition,
            engine: "classic",
            runtime: sandboxMode ? "sandbox" : "host",
            mcpServers: await mcpServerFacts({
              agentDir: runtimeAgentDir,
              cwd: hostCwd,
              projectTrusted: settingsManager.isProjectTrusted(),
              ...(sandboxMcp ? { sandbox: sandboxMcp } : {}),
              dataDir: config.dataDir,
            }),
            mcpAvailable: mcpOn,
            piToolNames: piToolNames(settingsManager.getDefaultTools() ?? null),
            ...(agentBuiltinFacts ? { builtinPlugins: agentBuiltinFacts } : {}),
            ...(agentBuiltinFacts === null ? { builtinPluginsUnknown: true } : {}),
          })
        : undefined;
      // An Agent's named Skills, resolved to Pi's own paths: including the Skills Pi's settings
      // disable, which its enabled discovery would drop before any override could keep them.
      const namedSkills = sandboxMode
        ? undefined
        : await resolveAgentSkillPaths(compiled?.skills, hostCwd, runtimeAgentDir, settingsManager);
      const loadedExtensionPaths = withCompiledBuiltins(
        sandboxExtensions?.paths ?? selectedAgentExtensionPaths,
        compiled,
        {
          mcpOn,
          builtins: mcpBuiltinNames,
          piTools: piDefaultTools(settingsManager),
        },
      );

      // Resource loader: follow Pi's normal cwd/settings/package discovery.
      // Oppi no longer applies a workspace-level skills/extensions policy for
      // host sessions. Project/user Pi settings remain the source of truth.
      //
      // The resource loader is reused by AgentSession.reload(). Build the
      // append list through a callback so the guide follows the frozen live
      // server setting on every reload, rather than the snapshot that
      // happened to exist when this loader was constructed.
      const replace = agentDefinition?.instructions?.mode === "replace";
      const oppiDataDir = config.dataDir;
      const buildCurrentAppendSystemPrompt = (base: string[]): string[] => {
        const oppi = oppiAppendSystemPrompt({
          target: !managedSession ? "terminal" : sandboxMode ? "sandbox" : "host",
          promptHints: config.getPromptHints?.(),
          workspacePrompt: workspace?.systemPrompt,
          mobileOutputGuide: mobileOutputGuideSettingsHolder.snapshot.enabled,
          replace,
          hostTools: sandboxHostTools(),
          ...(oppiDataDir
            ? { promptText: (name) => readOppiPromptText(oppiDataDir, name).content }
            : {}),
        });
        // A saved-Agent replacement remains authoritative: Oppi's appends, when there are
        // any, stand in for Pi's discovered APPEND_SYSTEM.md. Otherwise Pi's discovered
        // APPEND_SYSTEM.md comes first, then the Agent's append, then Oppi's appends
        // (`addendumParts`). A global SYSTEM.md replacement remains the base system prompt
        // and does not suppress them.
        promptSources.appends = replace
          ? addendumParts(oppi.length > 0 ? { base: [], oppi } : { base, oppi: [] })
          : addendumParts({
              base,
              oppi,
              ...(agentDefinition?.instructions?.mode === "append"
                ? {
                    agent: { name: agentDefinition.name, text: agentDefinition.instructions.text },
                  }
                : {}),
            });
        return promptSources.appends.map((part) => part.text);
      };
      // The Agent's Skills are names, filtered out of whatever this session discovers, so there
      // are no selected host paths left to checkpoint; the plugin paths still are.
      const recordMissingAgentSkills = (missing: readonly string[]): void => {
        const warning = missingAgentSkillsWarning(missing);
        if (!warning) return;
        session.warnings = [...new Set([...(session.warnings ?? []), warning])];
        log.warn("sdk.agent_skills_missing", { sessionId: session.id, missing: [...missing] });
      };
      assertSelectedResourcesAvailableBeforeReload = () =>
        assertSelectedAgentResourcesAvailable(selectedAgentExtensionPaths);
      // Resource selection is a startup and reload-preflight invariant. The
      // SdkBackend preflight rejects known missing paths before Pi shutdown.
      // During a live Pi reload, validation runs after Pi has emitted
      // session_shutdown. Let Pi finish rebuilding a coherent runtime, then
      // reject the reload and block model turns until an exact selection is
      // restored and a later reload satisfies the invariant.
      let isInitialResourceLoad = true;
      let selectedResourceReloadError: Error | undefined;
      const recordSelectedResourceReloadError = (error: unknown): void => {
        selectedResourceReloadError ??=
          error instanceof Error ? error : new Error(safeErrorMessage(error));
      };
      consumeSelectedResourceReloadError = () => {
        const error = selectedResourceReloadError;
        selectedResourceReloadError = undefined;
        return error;
      };
      // A sandbox's context file, as its VM last read it (`readSandboxContextFiles`).
      let sandboxContextFiles: AgentContextFile[] = [];
      // A sandbox's Skills, as its VM last presented them (`loadSandboxSkills`), at guest paths.
      let sandboxSkills: Skill[] = [];
      let sandboxSkillCommand: InlineExtension | undefined;
      let loadSandboxSkillsFromVm: (() => Promise<Skill[]>) | undefined;
      // The workspace VM comes before the loader: Skills and context files are what it mounts
      // and serves, whichever session booted it.
      if (sandboxMode && workspace) {
        const vm = await SdkBackend.ensureSandboxWorkspaceVm(
          workspace,
          hostCwd,
          config.listWorkspaces,
        );
        sandboxVm = vm;
        // Skills come only through the VM, as for durable sandbox sessions: never a host walk
        // or read of the guest-writable workspace.
        const { GondolinExecutionEnv } = await import("./durable-gondolin-env.js");
        const { expandSkillCommand, loadSandboxSkills } =
          await import("./durable-project-resources.js");
        const env = new GondolinExecutionEnv(vm, workspace.id, guestCwd);
        loadSandboxSkillsFromVm = () => loadSandboxSkills(env);
        sandboxSkillCommand = createSandboxSkillCommandExtension((text) =>
          expandSkillCommand(text, { skills: sandboxSkills }, (path) =>
            env.readSkillFile(path, BACKGROUND_CONTEXT),
          ),
        );
      }
      // The loaded host-side extensions' tools, which a sandbox's prompt names as host tools.
      const sandboxHostTools = (): string[] => {
        const hostSide = sandboxExtensions?.hostSide;
        if (!hostSide?.size) return [];
        return loader
          .getExtensions()
          .extensions.filter((extension) =>
            hostSide.has(canonicalServerResourcePath(extension.path)),
          )
          .flatMap((extension) => [...extension.tools.keys()]);
      };
      const journal = new PromptContextJournal(sessionManager);
      promptContextJournal.current = journal;
      const loader = new DefaultResourceLoader({
        cwd: hostCwd,
        agentDir: runtimeAgentDir,
        settingsManager,
        eventBus: extensionEvents,
        appendSystemPromptOverride: (base) =>
          buildCurrentAppendSystemPrompt(sandboxProjectFiles?.append ?? base),
        extensionFactories: [
          createLifecycleJournalExtension(sessionManager),
          createPromptContextJournalExtension(journal),
          ...(config.notify
            ? [
                createNotifyExtension(
                  session.id,
                  config.notify,
                  () => config.notifyEnabled?.() ?? true,
                ),
              ]
            : []),
          ...[config.liveVoiceExtension?.(session.id)].filter((ext) => ext !== undefined),
          ...createMcpBuiltinExtensions(loadedBuiltinNames, sandboxMcp ?? hostMcp),
          ...(sandboxSkillCommand ? [sandboxSkillCommand] : []),
        ],
        ...(namedSkills ? { noSkills: true, additionalSkillPaths: namedSkills.paths } : {}),
        ...(loadedExtensionPaths !== undefined
          ? { noExtensions: true, additionalExtensionPaths: loadedExtensionPaths }
          : {}),
        ...(compiled && !compiled.contextFiles ? { noContextFiles: true } : {}),
        ...(agentDefinition?.instructions?.mode === "replace"
          ? { systemPromptOverride: () => agentDefinition.instructions?.text }
          : {}),
        ...(sandboxProjectFiles
          ? {
              systemPrompt: SANDBOX_SYSTEM_PROMPT,
              // Pi follows links in the workspace's `.pi` on the host. `sandboxProjectFiles` reads
              // what the session presents; no session presents Pi's themes.
              appendSystemPrompt: [],
              promptsOverride: sandboxProjectFiles.keepConfined,
              noThemes: true,
              // Pi reads no context file on the host: the guest can make the workspace's
              // `AGENTS.md` a link to a file the VM hides (`.env`), or a huge one. The VM's
              // read, taken before each load, is the only text the session presents.
              noContextFiles: true,
              agentsFilesOverride: () => ({ agentsFiles: [...sandboxContextFiles] }),
              // Pi discovers no Skill on the host: its walk follows guest-planted links
              // (`.agents/skills/loop -> .`) and reads `SKILL.md` targets the VM hides. The
              // VM's discovery, taken before each load, is the only list the session presents.
              noSkills: true,
              skillsOverride: (): SkillLoadResult => ({
                skills:
                  compiled?.skills === undefined
                    ? sandboxSkills
                    : selectAgentSkills(sandboxSkills, compiled.skills).skills,
                diagnostics: [],
              }),
            }
          : {}),
      });
      if (sandboxProjectFiles) {
        confineSandboxLoader(loader, settingsManager, sandboxProjectFiles, (warning) => {
          session.warnings = [...new Set([...(session.warnings ?? []), warning])];
        });
      }
      const reload = loader.reload.bind(loader);
      loader.reload = async (options) => {
        selectedResourceReloadError = undefined;
        await resolveTrust();
        if (sandboxVm && compiled?.contextFiles !== false)
          sandboxContextFiles = await readSandboxContextFiles(sandboxVm, hostCwd, guestCwd);
        // A sandbox presents only what its VM discovers; an Agent that names Skills filters it.
        if (loadSandboxSkillsFromVm) sandboxSkills = await loadSandboxSkillsFromVm();
        await reload(options);
        try {
          if (namedSkills) recordMissingAgentSkills(namedSkills.missing);
          assertSelectedAgentExtensionsLoaded(selectedAgentExtensionPaths, loader.getExtensions());
        } catch (error) {
          if (isInitialResourceLoad) throw error;
          recordSelectedResourceReloadError(error);
        }
        if (selectedResourceReloadError) {
          log.warn("sdk.selected_agent_resource_reload_failed", {
            sessionId: session.id,
            error: safeErrorMessage(selectedResourceReloadError),
          });
        }
        isInitialResourceLoad = false;
        if (!sandboxMode) {
          const configuredShellCommandPrefix = settingsManager.getShellCommandPrefix();
          settingsManager.applyOverrides({
            shellCommandPrefix: [
              callerSessionIdentityShellPrefix(session.id),
              configuredShellCommandPrefix,
            ]
              .filter((prefix): prefix is string => Boolean(prefix))
              .join("\n"),
          });
        }
      };
      await loader.reload();

      // Apply providers that extensions registered during reload() before
      // resolving the seeded model, so custom provider models (e.g. kiro/
      // antigravity) resolve at session start instead of silently defaulting.
      // Mirrors pi's createAgentSessionServices; clearing the pending queue here
      // means the runner bind inside createAgentSession does not re-apply them.
      const providerRegistrations = applyPendingProviderRegistrations(
        modelRuntime,
        loader.getExtensions(),
      );
      for (const diagnostic of providerRegistrations.diagnostics) {
        log.warn("sdk.extension_provider_registration_failed", {
          sessionId: session.id,
          extensionPath: diagnostic.extensionPath,
          error: diagnostic.message,
        });
      }
      await modelRuntime.refresh({ allowNetwork: false });

      const modelRegistry = new ModelRegistry(modelRuntime);
      const shouldSeedFromSessionState = !sessionStartEvent;
      const model =
        shouldSeedFromSessionState && session.model
          ? resolveSessionSeedModel(
              modelRegistry,
              session.model,
              settingsManager.getEnabledModels(),
            )
          : undefined;
      if (shouldSeedFromSessionState && session.model) {
        if (session.launch?.modelPolicy === "required") {
          try {
            enforceLaunchModelPolicy(session, model);
          } catch (error) {
            log.error("sdk.model_resolve_required_failed", {
              sessionId: session.id,
              model: session.model,
              launchSource: session.launch.source,
              resolvedModel: model ? `${model.provider}/${model.id}` : undefined,
            });
            throw error;
          }
        }
        if (!model) {
          log.warn("sdk.model_resolve_defaulted", {
            model: session.model,
          });
        }
      }

      // Sandbox mode: create tools backed by Gondolin micro-VM
      // eslint-disable-next-line @typescript-eslint/no-explicit-any
      let sandboxTools: any[] | undefined;
      if (sandboxVm) {
        const vm = sandboxVm;
        const {
          createGondolinBashOps,
          createGondolinReadOps,
          createGondolinWriteOps,
          createGondolinEditOps,
          createGondolinFindOps,
          createSandboxLsOps,
          createSandboxGrepToolDefinition,
        } = await import("./gondolin-ops.js");

        // Authoritative sandbox set. Custom grep/find overwrite host builtins
        // in Pi's registry; do not call createGrepToolDefinition (host rg).
        sandboxTools = [
          createReadToolDefinition(sessionCwd, {
            operations: createGondolinReadOps(vm, sessionCwd, guestCwd),
          }),
          createBashToolDefinition(sessionCwd, {
            operations: createGondolinBashOps(vm, sessionCwd, guestCwd),
          }),
          createEditToolDefinition(sessionCwd, {
            operations: createGondolinEditOps(vm, sessionCwd, guestCwd),
          }),
          createWriteToolDefinition(sessionCwd, {
            operations: createGondolinWriteOps(vm, sessionCwd, guestCwd),
          }),
          createLsToolDefinition(sessionCwd, {
            operations: createSandboxLsOps(vm, sessionCwd, guestCwd),
          }),
          createFindToolDefinition(sessionCwd, {
            operations: createGondolinFindOps(vm, sessionCwd, guestCwd),
          }),
          createSandboxGrepToolDefinition(vm, sessionCwd, guestCwd),
        ];
        log.info("sdk.sandbox_vm_ready", { workspaceId: workspace?.id || "unknown" });
      }

      const workspaceTools = sandboxTools && workspace?.tools?.length ? workspace.tools : undefined;
      // An Agent's compiled policy is exclusions only, so the Pi Tools setting and the session's
      // own extensions stay in force. A session with no Agent (`oppi session create --tools`,
      // `POST /workspaces/:id/sessions`, a schedule that names no Agent) still carries the policy
      // it was launched with. A workspace Tools list is a sandbox VM policy, not an Agent's.
      const launchTools = compiled ? undefined : session.launch?.tools;
      const configuredToolPolicy = {
        allowed: launchTools?.allowed ?? workspaceTools,
        excluded: compiled
          ? compiled.excluded.length
            ? [...compiled.excluded]
            : undefined
          : launchTools?.excluded,
        // A sandbox runs Pi's built-in file tools itself, through `customTools`.
        noTools: sandboxTools ? ("builtin" as const) : launchTools?.noTools,
      };
      const sandboxAllowlist = sandboxTools
        ? intersectSandboxToolAllowlist(configuredToolPolicy.allowed, [])
        : { allowed: configuredToolPolicy.allowed, dropped: [] };
      // Pi admits extension tools by exact name, and MCP tool names are known only after
      // connecting, so a workspace Tools list leaves picked MCP servers unreachable.
      if (sandboxMcpPicks.length > 0 && workspaceTools) {
        const warning =
          "This sandbox's Tools list hides its MCP servers. Clear the workspace Tools list to use them.";
        session.warnings = [...new Set([...(session.warnings ?? []), warning])];
      }
      const effectiveToolPolicy = {
        ...configuredToolPolicy,
        ...(sandboxAllowlist.allowed ? { allowed: sandboxAllowlist.allowed } : {}),
      };
      const enabledModels = settingsManager.getEnabledModels();
      const scoped = await resolveEnabledScopedModels(enabledModels, (patterns) =>
        resolveModelScopeWithDiagnostics(patterns, modelRuntime),
      );
      for (const diagnostic of scoped.diagnostics) {
        log.warn("sdk.scoped_models.diagnostic", {
          sessionId: session.id,
          code: diagnostic.code,
          pattern: diagnostic.pattern,
          message: diagnostic.message,
        });
      }
      const existingMessages = sessionManager.buildSessionContext().messages.length > 0;
      const isResume =
        existingMessages ||
        (session.messageCount ?? 0) > 0 ||
        sessionStartEvent?.reason === "resume" ||
        sessionStartEvent?.reason === "fork" ||
        sessionStartEvent?.reason === "reload";
      const explicitThinkingLevel =
        normalizeThinkingLevel(session.thinkingLevel) ??
        normalizeThinkingLevel(session.launch?.thinkingLevel);
      const scopedPins = resolveInitialScopedSessionPins({
        scopedModels: scoped.scopedModels,
        catalogModels: modelCandidatesFromRegistry(modelRegistry, enabledModels),
        resolvedModel: model,
        sessionModel: session.model,
        explicitThinkingLevel,
        requiredLaunchModel: session.launch?.modelPolicy === "required",
        isResume,
        defaultProvider: settingsManager.getDefaultProvider(),
        defaultModel: settingsManager.getDefaultModel(),
      });
      if (!session.thinkingLevel && scopedPins.thinkingLevel) {
        session.thinkingLevel = scopedPins.thinkingLevel;
      }
      if (!session.model && scopedPins.model) {
        session.model = `${scopedPins.model.provider}/${scopedPins.model.id}`;
      }
      const ownPiTools = agentPiTools(compiled);
      const createResult = await createAgentSession({
        cwd: sessionCwd,
        agentDir: runtimeAgentDir,
        modelRuntime,
        model: scopedPins.model ?? model,
        thinkingLevel: scopedPins.thinkingLevel,
        sessionManager,
        settingsManager:
          ownPiTools === undefined ? settingsManager : withAgentTools(settingsManager, ownPiTools),
        resourceLoader: loader,
        sessionStartEvent,
        ...(scoped.scopedModels ? { scopedModels: scoped.scopedModels } : {}),
        ...(sandboxTools ? { customTools: sandboxTools } : {}),
        ...(effectiveToolPolicy.noTools ? { noTools: effectiveToolPolicy.noTools } : {}),
        ...(effectiveToolPolicy.allowed ? { tools: effectiveToolPolicy.allowed } : {}),
        ...(effectiveToolPolicy.excluded ? { excludeTools: effectiveToolPolicy.excluded } : {}),
      });

      // Pi registers `tool_search` inactive, so a plugin's deferred tools are declared to the
      // model only once it is on. A session that follows the Pi Tools setting gets it, as does an
      // Agent that names it; an Agent with its own set that did not name it does not, whatever an
      // MCP server's exposure reports (`discovery`), because the search reaches every plugin tool
      // and the Agent stated what it reaches. The extension is loaded either way, which
      // `withCompiledBuiltins` saw to.
      if (compiled?.discovery.includes("tool_search") && wantsToolSearch(compiled)) {
        const activeToolNames = createResult.session.getActiveToolNames();
        if (
          !activeToolNames.includes("tool_search") &&
          createResult.session.getToolDefinition("tool_search") !== undefined
        ) {
          createResult.session.setActiveToolsByName([...activeToolNames, "tool_search"]);
        }
      }

      // A name Oppi holds from creation (`oppi session create --name`, an Agent's session name)
      // is the session's name. Pi does not know it, so give it over, or an extension that names
      // unnamed sessions (auto-name) would overwrite it. A session that already talked gets its
      // name from its Pi file instead (an adopted terminal session keeps the name it has there).
      const talked = createResult.session.sessionManager
        .getBranch()
        .some((entry) => entry.type === "message" && entry.message.role === "user");
      if (session.name && !createResult.session.sessionName && !talked) {
        createResult.session.setSessionName(session.name);
      }

      // What this Agent asked for that this session cannot present, in plain words: the same
      // warnings the durable engine records, so the app's warning pill says what is missing.
      if (compiled?.warnings.length) {
        session.warnings = [...new Set([...(session.warnings ?? []), ...compiled.warnings])];
      }

      SdkBackend.applyDefaultQueueModes(createResult.session);

      return {
        ...createResult,
        services: {
          cwd: sessionCwd,
          agentDir: runtimeAgentDir,
          modelRuntime,
          settingsManager,
          resourceLoader: loader,
          diagnostics: [],
        },
        diagnostics: [],
      };
    };

    let runtime: AgentSessionRuntime;
    try {
      runtime = await createAgentSessionRuntime(createRuntimeFactory, {
        cwd: initialHostCwd,
        agentDir,
        sessionManager: initialSessionManager,
      });
    } catch (error) {
      bridgeDisposed = true;
      uiBridge.dispose();
      config.onUIBridgeReady?.(undefined);
      throw error;
    }

    const backend = new SdkBackend(
      runtime,
      onEvent,
      session.id,
      config.dataDir,
      sandboxMode ? { displayCwd } : undefined,
      managedSession
        ? {
            holder: mobileOutputGuideSettingsHolder,
            get: getMobileOutputGuideSettings,
          }
        : undefined,
      () => assertSelectedResourcesAvailableBeforeReload?.(),
      () => consumeSelectedResourceReloadError?.(),
      uiBridge,
      pendingWake,
      providerPrompts,
      promptContextJournal,
      promptSources,
    );

    backendRef.current = backend;
    const preBindMs = Date.now() - createStartMs;

    try {
      await backend.bindCurrentSessionExtensions();
    } catch (error) {
      await backend.dispose();
      throw error;
    } finally {
      config.onUIBridgeReady?.(undefined);
    }

    const totalMs = Date.now() - createStartMs;
    const bindMs = totalMs - preBindMs;
    config.metrics?.record("server.sdk_session_setup", { sdk_ms: preBindMs, bind_ms: bindMs }, {});

    log.info("sdk.session.created", {
      model: backend.piSession.model?.id ?? backend.piSession.model?.name,
      thinking: backend.piSession.thinkingLevel,
      setupMs: preBindMs,
      bindExtensionMs: bindMs,
      totalMs,
    });

    return backend;
  }

  get session(): AgentSession {
    return this.piSession;
  }

  abortBash(): void {
    this.piSession.abortBash();
  }

  queuedMessages(): ReturnType<AgentBackend["queuedMessages"]> {
    return {
      steering: this.piSession.getSteeringMessages(),
      followUp: this.piSession.getFollowUpMessages(),
    };
  }

  leafId(): string | null {
    return this.piSession.sessionManager.getLeafId();
  }

  sessionTree(): ReturnType<NonNullable<AgentBackend["sessionTree"]>> {
    return this.piSession.sessionManager;
  }

  toolDefinition(name: string): ToolDefinition | undefined {
    return this.piSession.getToolDefinition(name);
  }

  messages(): ReturnType<AgentBackend["messages"]> {
    return this.piSession.messages;
  }

  forkMessages(): ReturnType<AgentBackend["forkMessages"]> {
    return this.piSession.getUserMessagesForForking();
  }

  setThinkingLevel(level: ThinkingLevel, options?: { persist?: boolean }): void {
    if (options?.persist === true) this.piSession.setThinkingLevel(level, { persist: true });
    else this.piSession.setThinkingLevel(level);
  }

  setSessionName(name: string): void {
    this.piSession.setSessionName(name);
  }

  /** Context only: appended at once when idle, after the current turn otherwise; no turn starts. */
  appendContextNote(text: string): Promise<void> {
    return this.piSession.sendCustomMessage(
      { customType: CONTEXT_NOTE_CUSTOM_TYPE, content: text, display: false },
      { triggerTurn: false },
    );
  }

  navigateTree(
    targetId: string,
    options?: Parameters<AgentBackend["navigateTree"]>[1],
  ): ReturnType<AgentBackend["navigateTree"]> {
    return this.piSession.navigateTree(targetId, options);
  }

  async commands(): Promise<SessionCommandList> {
    return collectSessionCommands(this.piSession);
  }

  getSessionStats(): ReturnType<AgentBackend["getSessionStats"]> {
    const session = this.piSession;
    const entries = session.sessionManager.getEntries();
    const recorded = this.recordedPrompt();
    const prompt = this.promptRows(recorded);
    return {
      ...session.getSessionStats(),
      cacheWaste: computeCacheWaste(entries, this.cacheMissModelPriceSource),
      modelBreakdown: collectModelUsage(entries),
      contextComposition: {
        // What the model last got: Pi's build leaves out what extensions add per run (the MCP
        // server list). Before the first request, the prompt Pi builds.
        ...collectSessionContextComposition(session, recorded ?? session.systemPrompt),
        // A provider that reports what it sends tells the window's split the prompt it got, which
        // is not the one Pi measured above.
        ...(prompt.reportedChars === undefined
          ? {}
          : {
              piSystemPromptChars: prompt.reportedChars,
              piSystemPromptTokens: estimateTokensFromChars(prompt.reportedChars),
            }),
        promptSections: promptSectionSnapshots(prompt.rows),
      },
      loadedResources: collectLoadedSessionResources(session),
    };
  }

  /** One of the Context panel's prompt rows with its text. */
  promptSection(key: string): { key: string; text: string } {
    return promptSectionText(this.promptSections(), key);
  }

  /** The prompt the transcript last recorded, extensions' edits included; none before a request. */
  private recordedPrompt(): string | undefined {
    const recorded = getCurrentSystemMessage(this.piSession.messages as Message[]);
    return recorded ? getSystemMessageText(recorded) : undefined;
  }

  /** The panel's prompt rows, with the size of the prompt a provider reported sending. */
  private promptRows(recorded = this.recordedPrompt()): {
    rows: PromptSection[];
    reportedChars?: number;
  } {
    const session = this.piSession;
    const sections = piSystemPromptSections(baseSystemPromptOptions(session));
    const built = classicPromptSections({
      sections,
      text: getSystemMessageText({ role: "system", content: "", sections, timestamp: 0 }),
      recorded,
      preamble: this.promptSources.preamble,
      appends: this.promptSources.appends,
    });
    const provider = providerPromptSections({
      models: session.modelRuntime,
      provider: session.model?.provider,
      sessionId: session.sessionId,
    });
    return {
      rows: providerPromptRows(built, provider),
      ...(provider.replacesPrompt ? { reportedChars: provider.chars } : {}),
    };
  }

  /**
   * Pi's sections as it builds them now, and the prompt the transcript last recorded. A provider
   * an extension streams itself sends its own prompt: the sections it reports replace Pi's, which
   * are not what the model got.
   */
  private promptSections(recorded = this.recordedPrompt()): PromptSection[] {
    return this.promptRows(recorded).rows;
  }

  exportToHtml(outputPath: string): Promise<string> {
    return this.piSession.exportToHtml(outputPath);
  }

  /** Who a prompt to `model`, or to this session's model now, goes to on its own runtime. */
  async modelRecipient(model?: string): Promise<AiSharingRecipient | undefined> {
    const found = model ? resolveSessionSeedModel(this.modelRegistry, model) : this.piSession.model;
    return found && modelRecipient(this.runtime.services.modelRuntime, found);
  }

  compact(customInstructions?: string): ReturnType<AgentBackend["compact"]> {
    return this.piSession.compact(customInstructions);
  }

  /**
   * Queues a message's record for Pi to write when it starts the user message, so the record
   * lands with that message in the session file; a history page keeps the record of the message
   * it ends on, because the record draws no row of its own.
   */
  recordPromptContext(
    placed: { text: string; textOffset: number },
    items: readonly PromptContextItem[],
  ): void {
    this.promptContextJournal?.current?.place({ ...placed, items });
  }

  appendAssistantMessage(content: string, fallbackModel?: string): void {
    const runtimeModel = this.piSession.model;
    this.piSession.sessionManager.appendMessage({
      role: "assistant",
      content: [{ type: "text", text: content }],
      api: runtimeModel?.api ?? "openai-completions",
      provider: runtimeModel?.provider ?? "oppi-e2e",
      model: runtimeModel?.id ?? fallbackModel ?? "oppi-e2e",
      usage: {
        input: 0,
        output: 0,
        cacheRead: 0,
        cacheWrite: 0,
        totalTokens: 0,
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
      },
      stopReason: "stop",
      timestamp: Date.now(),
    });
  }

  getEntryRenderers(): LiveEntryRendererSet | undefined {
    return createLiveEntryRendererLookup(
      this.piSession.extensionRunner,
      this.entryRendererGeneration,
    );
  }

  get notices(): NoticeSettings {
    return noticeSettings(this.runtime.services.settingsManager);
  }

  get cacheMissModelPriceSource(): CacheMissModelPriceSource {
    return this.modelRegistry;
  }

  cacheMissHistory(): Promise<readonly unknown[]> {
    return Promise.resolve(this.piSession.sessionManager.getEntries());
  }

  cacheMissSeed(): Promise<readonly unknown[]> {
    return this.cacheMissHistory();
  }

  private subscribeToCurrentSession(): void {
    this.unsub?.();
    this.unsub = this.piSession.subscribe((event: AgentSessionEvent) => {
      this.emitEvent(event);
    });
  }

  private async bindCurrentSessionExtensions(): Promise<void> {
    SdkBackend.applyDefaultQueueModes(this.piSession);

    await this.piSession.bindExtensions({
      uiContext: this.createExtensionUIContext(),
      mode: "rpc",
      onError: (error) => {
        const event: ExtensionErrorEvent = {
          type: "extension_error",
          extensionPath: error.extensionPath,
          event: error.event,
          error: error.error,
        };
        this.emitEvent(event);
      },
    });
    this.entryRendererGeneration += 1;
    this.installSessionAttachmentToolHelpers();
  }

  private installSessionAttachmentToolHelpers(): void {
    if (!this.dataDir) return;

    for (const registered of this.piSession.extensionRunner.getAllRegisteredTools()) {
      const definition = registered.definition;
      const currentExecute = definition.execute as AttachmentToolExecute;
      if (currentExecute.__oppiAttachmentHelperWrapped === true) {
        continue;
      }

      const originalExecute = currentExecute.bind(definition) as ToolDefinition["execute"];
      const wrappedExecute: ToolDefinition["execute"] = (
        toolCallId,
        params,
        signal,
        onUpdate,
        ctx,
      ) => {
        return originalExecute(
          toolCallId,
          params,
          signal,
          onUpdate,
          this.contextWithSessionAttachments(ctx, toolCallId),
        );
      };
      (wrappedExecute as AttachmentToolExecute).__oppiAttachmentHelperWrapped = true;
      definition.execute = wrappedExecute;
    }
  }

  private contextWithSessionAttachments(
    ctx: ExtensionToolContext,
    toolCallId: string,
  ): ExtensionContextWithAttachments {
    const dataDir = this.dataDir;
    const context = Object.create(ctx) as ExtensionContextWithAttachments;
    Object.defineProperty(context, "attachments", {
      configurable: true,
      enumerable: true,
      value: {
        addFile: (input: AttachmentAddFileInput): Record<string, unknown> => {
          if (!dataDir) {
            throw new Error("Oppi session attachment storage is unavailable");
          }
          return addSessionAttachmentFile({
            dataDir,
            sessionId: this.oppiSessionId,
            toolCallId,
            path: input.path,
            ...(input.kind !== undefined ? { kind: input.kind } : {}),
            ...(input.mimeType !== undefined ? { mimeType: input.mimeType } : {}),
            ...(input.fileName !== undefined ? { fileName: input.fileName } : {}),
            ...(input.durationSeconds !== undefined
              ? { durationSeconds: input.durationSeconds }
              : {}),
            ...(input.width !== undefined ? { width: input.width } : {}),
            ...(input.height !== undefined ? { height: input.height } : {}),
            ...(input.text !== undefined ? { text: input.text } : {}),
            ...(input.deleteSource !== undefined ? { deleteSource: input.deleteSource } : {}),
          });
        },
      },
    });
    return context;
  }

  private static applyDefaultQueueModes(session: AgentSession): void {
    // AgentSession's public queue setters persist to Pi user settings. Oppi
    // wants these delivery defaults session-locally without rewriting
    // ~/.pi/agent/settings.json.
    const agent = (
      session as unknown as {
        agent?: {
          steeringMode?: "all" | "one-at-a-time";
          followUpMode?: "all" | "one-at-a-time";
        };
      }
    ).agent;
    if (!agent) {
      return;
    }

    agent.steeringMode = SdkBackend.DEFAULT_STEERING_MODE;
    agent.followUpMode = SdkBackend.DEFAULT_FOLLOW_UP_MODE;
  }

  private createExtensionUIContext(): ReturnType<SdkUiBridge["createContext"]> {
    return this.uiBridge.createContext();
  }

  respondToExtensionUIRequest(response: ExtensionUIResponsePayload): boolean {
    return this.uiBridge.respond(response);
  }

  async reloadResources(reloadRuntimeConfig?: () => void): Promise<{ success: true }> {
    return this.withExclusiveRuntimeOperation("reload", async () => {
      this.assertRuntimeIdle("reload");
      try {
        this.assertSelectedResourcesAvailableBeforeReload?.();
      } catch (error) {
        this.selectedResourceInvariantError = safeErrorMessage(error);
        throw error;
      }
      reloadRuntimeConfig?.();

      const holder = this.mobileOutputGuideSettingsHolder;
      const getSettings = this.getMobileOutputGuideSettings;
      const previousSnapshot = holder?.snapshot;
      if (holder && getSettings) {
        // Read before Pi emits session_shutdown so storage failures leave the
        // current runtime and its guide snapshot untouched.
        holder.snapshot = getSettings();
      }

      try {
        await this.reloadCurrentSessionWithinLifecycleBound();
      } catch (error) {
        if (holder && previousSnapshot) holder.snapshot = previousSnapshot;
        throw error;
      }

      const selectedResourceError = this.consumeSelectedResourceReloadError?.();
      if (selectedResourceError) {
        this.selectedResourceInvariantError = safeErrorMessage(selectedResourceError);
        throw selectedResourceError;
      }
      this.selectedResourceInvariantError = undefined;
      SdkBackend.applyDefaultQueueModes(this.piSession);
      this.installSessionAttachmentToolHelpers();
      return { success: true };
    });
  }

  // ─── Runtime transaction ───

  async withModelTurnAdmission<T>(
    commandType: string,
    operation: (permit: SessionRuntimeTransactionPermit) => Promise<T>,
  ): Promise<T> {
    this.assertSelectedResourceInvariant();
    if (this.isQueueReconciliationRequired) {
      throw new Error(QUEUE_RECONCILIATION_REQUIRED_ERROR);
    }
    const blocker = (this.requestedExclusiveOperations ?? [])[0]?.name;
    const unavailableMessage =
      blocker === "reload"
        ? `${commandType} cannot start while reload is rebuilding the session`
        : `${commandType} cannot start while the session runtime lifecycle is changing`;
    return this.getRuntimeTransaction().tryWithShared(unavailableMessage, async (permit) => {
      this.assertNotDisposed();
      if (this.isQueueReconciliationRequired) {
        throw new Error(QUEUE_RECONCILIATION_REQUIRED_ERROR);
      }
      return operation(permit);
    });
  }

  async withRuntimeLifecycleTransaction<T>(
    operationName: string,
    operation: (permit: SessionRuntimeTransactionPermit) => Promise<T>,
    options: { allowDisposed?: boolean } = {},
  ): Promise<T> {
    return this.withExclusiveRuntimeOperation(operationName, operation, options);
  }

  get isRuntimeLifecycleTransactionExclusive(): boolean {
    return this.getRuntimeTransaction().isExclusiveActive;
  }

  get isQueueReconciliationRequired(): boolean {
    return this.queueReconciliationRequired === true;
  }

  private getRuntimeTransaction(): SessionRuntimeTransaction {
    return (this.runtimeTransaction ??= new SessionRuntimeTransaction());
  }

  private async withExclusiveRuntimeOperation<T>(
    name: string,
    operation: (permit: SessionRuntimeTransactionPermit) => Promise<T>,
    options: { allowDisposed?: boolean } = {},
  ): Promise<T> {
    const request = { name };
    (this.requestedExclusiveOperations ??= []).push(request);
    try {
      return await this.getRuntimeTransaction().withExclusive(async (permit) => {
        if (!options.allowDisposed) this.assertNotDisposed();
        return operation(permit);
      });
    } finally {
      const index = this.requestedExclusiveOperations.indexOf(request);
      if (index !== -1) this.requestedExclusiveOperations.splice(index, 1);
    }
  }

  private assertNotDisposed(): void {
    if (this.disposed) throw new Error("Session backend is disposed");
  }

  private assertSelectedResourceInvariant(): void {
    if (this.selectedResourceInvariantError) {
      throw new Error(
        `${this.selectedResourceInvariantError}; restore the resource and reload before sending another prompt`,
      );
    }
  }

  private assertRuntimeIdle(operation: string): void {
    if (this.piSession.isStreaming || this.piSession.isCompacting) {
      throw new Error(`${operation} requires an idle session`);
    }
  }

  // ─── Commands ───

  /** Resolve after Pi accepts prompt preflight; model events continue through subscribe(). */
  async prompt(
    message: string,
    opts?: Parameters<AgentBackend["prompt"]>[1],
    permit?: SessionRuntimeTransactionPermit,
  ): Promise<void> {
    const commandType =
      opts?.streamingBehavior === "steer"
        ? "steer"
        : opts?.streamingBehavior === "followUp"
          ? "follow_up"
          : "prompt";
    if (permit) {
      this.getRuntimeTransaction().assertPermit(permit, "shared");
      this.assertNotDisposed();
      this.assertSelectedResourceInvariant();
      await this.promptWithoutTransaction(message, opts);
      return;
    }
    await this.withModelTurnAdmission(commandType, (admission) =>
      this.prompt(message, opts, admission),
    );
  }

  async replaceQueuedModelTurns(
    batch: QueuedModelTurnBatch,
    rollback?: QueuedModelTurnBatch,
    permit?: SessionRuntimeTransactionPermit,
  ): Promise<void> {
    if (!permit) {
      return this.withExclusiveRuntimeOperation("queue replacement", (transaction) =>
        this.replaceQueuedModelTurns(batch, rollback, transaction),
      );
    }

    this.getRuntimeTransaction().assertPermit(permit, "exclusive");
    this.assertNotDisposed();
    if (batch.prompt) this.assertSelectedResourceInvariant();
    const previous = rollback ?? this.sdkQueueSnapshot();
    try {
      await this.replayQueuedModelTurns(batch);
      this.queueReconciliationRequired = false;
    } catch (error) {
      try {
        await this.replayQueuedModelTurns(previous);
      } catch (rollbackError) {
        this.queueReconciliationRequired = true;
        log.error("sdk.queue_rollback.failed", {
          sessionId: this.oppiSessionId,
          replacementError: safeErrorMessage(error),
          rollbackError: safeErrorMessage(rollbackError),
        });
        throw new QueuedModelTurnsReconciliationError(error, rollbackError);
      }
      throw error;
    }
  }

  clearQueuedModelTurns(permit: SessionRuntimeTransactionPermit): void {
    this.getRuntimeTransaction().assertPermit(permit, "exclusive");
    this.assertNotDisposed();
    this.piSession.clearQueue();
    this.queueReconciliationRequired = false;
  }

  private sdkQueueSnapshot(): QueuedModelTurnBatch {
    return {
      steering: this.piSession.getSteeringMessages().map((message) => ({ message })),
      followUp: this.piSession.getFollowUpMessages().map((message) => ({ message })),
    };
  }

  private async replayQueuedModelTurns(batch: QueuedModelTurnBatch): Promise<void> {
    this.piSession.clearQueue();
    // Queue the remainder before starting an idle deferred prompt. If prompt
    // preflight rejects, rollback can still restore the complete prior intent.
    for (const item of batch.steering) await this.piSession.steer(item.message, item.images);
    for (const item of batch.followUp) await this.piSession.followUp(item.message, item.images);
    if (batch.prompt) {
      await this.promptWithoutTransaction(batch.prompt.message, { images: batch.prompt.images });
    }
  }

  private async promptWithoutTransaction(
    message: string,
    opts?: Parameters<AgentBackend["prompt"]>[1],
  ): Promise<void> {
    this.messageSharing = opts?.sharing;
    const images: ImageContent[] | undefined = opts?.images?.map((img) => ({
      type: "image" as const,
      data: img.data,
      mimeType: img.mimeType,
    }));

    let accepted = false;
    let acceptanceNotified = false;
    let preflightSettled = false;
    let resolvePreflight!: () => void;
    let rejectPreflight!: (error: unknown) => void;
    const preflight = new Promise<void>((resolve, reject) => {
      resolvePreflight = resolve;
      rejectPreflight = reject;
    });
    const acceptPreflight = (): void => {
      if (this.disposed) {
        rejectPreflight(new Error("Session backend is disposed"));
        return;
      }
      if (!acceptanceNotified) {
        acceptanceNotified = true;
        opts?.onPreflightAccepted?.();
      }
      resolvePreflight();
    };
    const completion = Promise.resolve(
      this.piSession.prompt(message, {
        images,
        streamingBehavior: opts?.streamingBehavior,
        preflightResult: (success) => {
          preflightSettled = true;
          accepted = success && !this.disposed;
          if (success) acceptPreflight();
        },
      }),
    );
    completion.then(
      () => {
        if (!preflightSettled) acceptPreflight();
        else if (!accepted) rejectPreflight(new Error("Pi prompt preflight rejected"));
      },
      (error: unknown) => {
        if (!accepted) {
          // Pi refuses a prompt whose model has no signed-in provider with a plain Error; name it,
          // so the client gets the refusal's code as it does from a durable session.
          void typedProviderRefusal(error, this.piSession.model?.provider).then(
            rejectPreflight,
            (classifyError: unknown) => {
              // Pi's formatter could not be read (it moved): the prompt still fails with its
              // text, without the code a client words itself.
              log.warn("sdk.prompt.refusal_unclassified", {
                sessionId: this.oppiSessionId,
                error: safeErrorMessage(classifyError),
              });
              rejectPreflight(error);
            },
          );
          return;
        }
        log.error("sdk.prompt.failed", { error: safeErrorMessage(error) });
        this.emitEvent({
          type: "prompt_error",
          error: error instanceof Error ? error.message : String(error),
        });
      },
    );
    await preflight;
  }

  async abort(permit?: SessionRuntimeTransactionPermit): Promise<void> {
    if (permit) {
      this.getRuntimeTransaction().assertPermit(permit, "exclusive");
      if (!this.disposed) await this.piSession.abort();
      return;
    }
    await this.withExclusiveRuntimeOperation("abort", (transaction) => this.abort(transaction), {
      allowDisposed: true,
    });
  }

  /**
   * Pi's persisted default appends a model outside a non-empty scoped set to enabledModels.
   * The catalog now shows unscoped providers whole, so put the model in this session's scope
   * instead: starring a picker row must not rewrite the user's Pi settings.
   */
  private keepPersistedModelInSessionScope(model: Parameters<AgentSession["setModel"]>[0]): void {
    const scoped = this.piSession.scopedModels;
    if (scoped.length === 0) return;
    if (
      scoped.some((entry) => entry.model.provider === model.provider && entry.model.id === model.id)
    ) {
      return;
    }
    this.piSession.setScopedModels([...scoped, { model }]);
  }

  async setModel(
    modelId: string,
    options?: { persist?: boolean; sharing?: AiSharing },
  ): Promise<{
    success: boolean;
    provider?: string;
    id?: string;
    name?: string;
    thinkingLevel?: string;
    error?: string;
  }> {
    return this.withRuntimeLifecycleTransaction("set_model", async () => {
      // Interactive model changes use the runtime's cached availability snapshot;
      // network refreshes must not block command or prompt admission.
      const candidates = modelCandidatesFromRegistry(
        this.modelRegistry,
        this.runtime.services.settingsManager.getEnabledModels(),
      );
      const model = resolveModelSwitch(modelId, candidates, options?.sharing !== undefined)?.model;
      if (!model) {
        return { success: false, error: modelUnavailableMessage(modelId, candidates) };
      }
      await requireModelAllowed(options?.sharing, this.runtime.services.modelRuntime, model);

      try {
        if (options?.persist === true) {
          this.keepPersistedModelInSessionScope(model);
          await this.piSession.setModel(model, { persist: true });
        } else {
          await this.piSession.setModel(model);
        }

        const activeModel = this.piSession.model;
        return {
          success: true,
          provider: activeModel?.provider,
          id: activeModel?.id,
          name: activeModel?.name,
          thinkingLevel: this.piSession.thinkingLevel,
        };
      } catch (err) {
        const message = err instanceof Error ? err.message : String(err);
        return { success: false, error: message };
      }
    });
  }

  /** Full state snapshot for client command responses. */
  getStateSnapshot(): PiStateSnapshot {
    const m = this.piSession.model;
    return {
      sessionFile: this.piSession.sessionFile,
      sessionId: this.piSession.sessionId,
      sessionName: this.piSession.sessionName,
      model: m ? { provider: m.provider, id: m.id, name: m.name } : undefined,
      thinkingLevel: this.piSession.thinkingLevel,
      isStreaming: this.piSession.isStreaming,
      isCompacting: this.piSession.isCompacting,
      autoCompaction: this.piSession.autoCompactionEnabled,
    };
  }

  get isDisposed(): boolean {
    return this.disposed;
  }

  async hasPendingWake(): Promise<boolean> {
    return this.pendingWake.pending();
  }

  async hasPendingWork(): Promise<boolean> {
    const { steering, followUp } = this.queuedMessages();
    return this.piSession.isStreaming || steering.length > 0 || followUp.length > 0;
  }

  get holdsWorkLostOnRestart(): boolean {
    return this.pendingWake.lostOnRestart();
  }

  get reportsLostWork(): boolean {
    return this.pendingWake.reportsLostWork();
  }

  get isStreaming(): boolean {
    return this.piSession.isStreaming;
  }

  get isCompacting(): boolean {
    return this.piSession.isCompacting;
  }

  private recordLocalCleanupFailure(message: string): void {
    const failures = (this.localCleanupFailures ??= []);
    if (!failures.includes(message)) failures.push(message);
  }

  private localCleanupDiagnostic(): string | undefined {
    const failures = this.localCleanupFailures ?? [];
    return failures.length > 0 ? failures.join("; ") : undefined;
  }

  private withLocalCleanupDiagnostic(result: SdkBackendDisposeResult): SdkBackendDisposeResult {
    const diagnosticReason = this.localCleanupDiagnostic();
    if (!diagnosticReason) return result;
    if (result.disposal === "graceful") {
      return {
        disposal: "forced",
        cause: "local_cleanup_error",
        diagnosticReason,
      };
    }
    if (result.diagnosticReason === diagnosticReason) return result;
    return {
      ...result,
      diagnosticReason: [result.diagnosticReason, diagnosticReason].filter(Boolean).join("; "),
    };
  }

  private markLocallyDisposed(): void {
    if (this.disposed) return;
    this.disposed = true;
    try {
      const cleanup = this.uiBridge.dispose();
      for (const failure of cleanup?.failures ?? []) {
        this.recordLocalCleanupFailure(failure.message);
      }
    } catch (error: unknown) {
      const errorMessage = safeErrorMessage(error);
      this.recordLocalCleanupFailure(`Extension UI bridge cleanup failed: ${errorMessage}`);
      log.error("sdk.local_cleanup.ui_bridge_failed", {
        sessionId: this.oppiSessionId,
        error: errorMessage,
      });
    }

    try {
      // The runtime is gone, so its report can never arrive: another session of the same provider
      // must not read this one's declaration as "not reported".
      if (this.providerPrompts) dropProviderPromptSource(this.providerPrompts);
    } catch (error: unknown) {
      const errorMessage = safeErrorMessage(error);
      this.recordLocalCleanupFailure(`Provider prompt cleanup failed: ${errorMessage}`);
    }

    try {
      this.unsub?.();
    } catch (error: unknown) {
      const errorMessage = safeErrorMessage(error);
      this.recordLocalCleanupFailure(`Session event unsubscribe failed: ${errorMessage}`);
      log.error("sdk.local_cleanup.unsubscribe_failed", {
        sessionId: this.oppiSessionId,
        error: errorMessage,
      });
    } finally {
      this.unsub = null;
    }
  }

  private forceDisposeAfterLifecycleTimeout(
    operation: "reload",
    session: AgentSession,
    timeoutMs: number,
  ): SdkBackendDisposeResult {
    const result: SdkBackendDisposeResult = {
      disposal: "forced",
      cause: "lifecycle_timeout",
      operation,
      timeoutMs,
    };
    this.markLocallyDisposed();
    // Same limit as the shutdown-timeout force path below: no session_shutdown,
    // so MCP stdio servers can survive if a handler was still pending.
    session.dispose();
    const diagnosedResult = this.withLocalCleanupDiagnostic(result);
    this.forcedDisposalResult = diagnosedResult;
    this.shutdownCleanupPromise ??= Promise.resolve(diagnosedResult);
    return diagnosedResult;
  }

  /**
   * Capture the current Pi session before stop waits for the runtime permit. The disposal is
   * synchronous, so a tool that ignores Pi's abort never holds the stop: `session.dispose()`
   * disconnects the session from its agent, and what the tool returns later reaches no listener
   * and is never saved. Known limit: Pi tracks no extension tool's processes (its `exec` neither
   * groups nor records them), so a process such a tool started lives until its extension ends it.
   */
  captureEmergencyDisposalForStop(): (timeoutMs: number) => SdkBackendDisposeResult {
    const capturedSession = this.piSession;
    return (timeoutMs) => this.emergencyDisposeAfterStopTimeout(capturedSession, timeoutMs);
  }

  private emergencyDisposeAfterStopTimeout(
    capturedSession: AgentSession,
    timeoutMs: number,
  ): SdkBackendDisposeResult {
    const existing = this.forcedDisposalResult;
    this.markLocallyDisposed();
    this.getRuntimeTransaction().poison(
      new Error(`stop timed out after ${timeoutMs}ms; session backend is disposed`),
    );

    let cleanupFailed = false;
    for (const session of new Set([capturedSession, this.piSession])) {
      try {
        session.dispose();
      } catch (error: unknown) {
        cleanupFailed = true;
        log.error("sdk.runtime_lifecycle.force_cleanup_failed", {
          sessionId: this.oppiSessionId,
          operation: "stop",
          error: safeErrorMessage(error),
        });
      }
    }

    const result = this.withLocalCleanupDiagnostic(
      existing ??
        (cleanupFailed
          ? { disposal: "forced", cause: "runtime_dispose_error" }
          : {
              disposal: "forced",
              cause: "lifecycle_timeout",
              operation: "stop",
              timeoutMs,
            }),
    );
    this.forcedDisposalResult ??= result;
    this.shutdownCleanupPromise ??= Promise.resolve(result);
    return result;
  }

  private disposeLateLifecycleContinuation(
    operation: SdkRuntimeLifecycleOperation,
    session: AgentSession,
  ): void {
    try {
      // Pi's reload mutates its AgentSession after session_shutdown settles.
      // Re-dispose the detached session after any abandoned continuation so a
      // rebuilt extension runner cannot revive resources on the poisoned backend.
      session.dispose();
    } catch (error: unknown) {
      log.error("sdk.runtime_lifecycle.late_cleanup_failed", {
        sessionId: this.oppiSessionId,
        operation,
        error: safeErrorMessage(error),
      });
    }
  }

  private reloadCurrentSessionWithinLifecycleBound(): Promise<void> {
    const operation = "reload" as const;
    const session = this.piSession;
    const timeoutMs = SdkBackend.RUNTIME_LIFECYCLE_TIMEOUT_MS;

    return new Promise<void>((resolve, reject) => {
      let timedOut = false;
      const timeout = setTimeout(() => {
        timedOut = true;
        log.warn("sdk.runtime_lifecycle.timeout_force_cleanup", {
          sessionId: this.oppiSessionId,
          operation,
          timeoutMs,
        });
        try {
          this.forceDisposeAfterLifecycleTimeout(operation, session, timeoutMs);
          reject(
            new Error(`${operation} timed out after ${timeoutMs}ms; session backend was disposed`),
          );
        } catch (error: unknown) {
          log.error("sdk.runtime_lifecycle.force_cleanup_failed", {
            sessionId: this.oppiSessionId,
            operation,
            error: safeErrorMessage(error),
          });
          reject(error);
        }
      }, timeoutMs);

      let reload: Promise<void>;
      try {
        reload = Promise.resolve(session.reload());
      } catch (error: unknown) {
        clearTimeout(timeout);
        reject(error);
        return;
      }

      void reload.then(
        () => {
          if (timedOut) {
            this.disposeLateLifecycleContinuation(operation, session);
            return;
          }
          clearTimeout(timeout);
          resolve();
        },
        (error: unknown) => {
          if (timedOut) {
            this.disposeLateLifecycleContinuation(operation, session);
            return;
          }
          clearTimeout(timeout);
          reject(error);
        },
      );
    });
  }

  private startShutdownCleanup(): Promise<SdkBackendDisposeResult> {
    if (this.shutdownCleanupPromise) {
      return this.shutdownCleanupPromise;
    }

    const session = this.piSession;
    const timeoutMs = SdkBackend.RUNTIME_LIFECYCLE_TIMEOUT_MS;
    this.shutdownCleanupPromise = new Promise<SdkBackendDisposeResult>((resolve, reject) => {
      let settled = false;
      const timeout = setTimeout(() => {
        if (settled) return;
        settled = true;
        log.warn("sdk.runtime_dispose.timeout_force_cleanup", {
          sessionId: this.oppiSessionId,
          timeoutMs,
        });
        try {
          // Pi waits for every extension's session_shutdown handler before it
          // invalidates the session. A broken handler must not retain Oppi's
          // lifecycle transaction and workspace locks forever.
          //
          // Known limit: dispose() does not emit session_shutdown. If an earlier
          // handler hung, Pi's MCP extension never closed its stdio servers and
          // they can outlive this session. Pi's public surface offers no handle
          // to close them: `createMcpExtension({ createTransport })` needs the
          // default transport, which Pi does not export, and rebuilding it would
          // copy Pi internals (process-group spawn and kill). Revisit when Pi
          // exposes connection close or transport tracking.
          session.dispose();
          const result = this.withLocalCleanupDiagnostic({
            disposal: "forced",
            cause: "extension_shutdown_timeout",
            timeoutMs,
          });
          this.forcedDisposalResult = result;
          resolve(result);
        } catch (error: unknown) {
          log.error("sdk.runtime_dispose.force_cleanup_failed", {
            sessionId: this.oppiSessionId,
            error: safeErrorMessage(error),
          });
          reject(error);
        }
      }, timeoutMs);

      void Promise.resolve()
        .then(() => this.runtime.dispose())
        .then(
          () => {
            if (settled) return;
            settled = true;
            clearTimeout(timeout);
            resolve(this.withLocalCleanupDiagnostic({ disposal: "graceful" }));
          },
          (error: unknown) => {
            // A timed-out runtime can settle after forced local cleanup. Its
            // result no longer owns disposal and must not emit a second failure.
            if (settled) return;
            settled = true;
            log.error("sdk.runtime_dispose.failed", {
              sessionId: this.oppiSessionId,
              error: safeErrorMessage(error),
            });
            clearTimeout(timeout);
            try {
              session.dispose();
              const result = this.withLocalCleanupDiagnostic({
                disposal: "forced",
                cause: "runtime_dispose_error",
              });
              this.forcedDisposalResult = result;
              resolve(result);
            } catch (forceError: unknown) {
              log.error("sdk.runtime_dispose.force_cleanup_failed", {
                sessionId: this.oppiSessionId,
                error: safeErrorMessage(forceError),
              });
              reject(forceError);
            }
          },
        );
    });

    return this.shutdownCleanupPromise;
  }

  async dispose(permit?: SessionRuntimeTransactionPermit): Promise<SdkBackendDisposeResult> {
    if (!permit) {
      return this.withExclusiveRuntimeOperation(
        "dispose",
        (transaction) => this.dispose(transaction),
        { allowDisposed: true },
      );
    }

    this.getRuntimeTransaction().assertPermit(permit, "exclusive");
    if (this.disposed) {
      return this.startShutdownCleanup();
    }
    this.markLocallyDisposed();
    return this.startShutdownCleanup();
  }
}
