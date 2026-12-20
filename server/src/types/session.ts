import type { IconChoice } from "./icon.js";

// ─── Sessions ───

export interface TokenUsage {
  input: number;
  output: number;
  cacheRead: number;
  cacheWrite: number;
}

/**
 * What a session's edit/write tool calls touched. Line counts come from Git, not
 * from here: tool arguments miss `bash` and other writers.
 */
export interface SessionChangeStats {
  /** Count of mutating file tool calls (edit/write) observed in this session. */
  mutatingToolCalls: number;
  /** Number of successful compaction cycles observed in this session. */
  compactionCount?: number;
  /** Unique file count mutated by edit/write tools (the session's touched files). */
  filesChanged: number;
  /** Deduplicated file paths touched by this session's edit/write calls (bounded sample). */
  changedFiles: string[];
  /** Count of additional changed files not included in changedFiles sample. */
  changedFilesOverflow?: number;
}

/**
 * OSC 7501 program status vocabulary. One server-derived value per session; lifecycle
 * `Session.status` keeps driving controls (stop, resume, open) while status surfaces
 * read this.
 */
export type ProgramStatusState = "idle" | "working" | "done" | "blocked" | "error";
export type ProgramStatusKind = "permission" | "question" | "auth";

export interface ProgramStatus {
  state: ProgramStatusState;
  /** Blocked only. */
  kind?: ProgramStatusKind;
  /** One line; never prompts or model output. */
  message?: string;
  /** Epoch ms when this state began. */
  since: number;
}

export type SessionRuntimeKind = "oppi" | "pi-tui";

/** Agent engine a create request selects. Omitted means classic. */
export type SessionEngine = "classic" | "durable";

export interface PiTuiMirrorTerminalInfo {
  bridgeId?: string;
  hostname?: string;
  pid?: number;
  cwd?: string;
  connectedAt?: number;
  lastSeenAt?: number;
  disconnectedAt?: number;
  disconnectReason?: string;
}

/**
 * The host a mirror bridge says it mirrors (bridge hello `host`, `experimental.mirrorHosts`),
 * such as `{ id: "pi-roam", name: "Pi Roam" }`. Absent for a terminal Pi. A session with a host
 * belongs to that host: Oppi never promotes it to an Oppi-owned session.
 */
export interface PiTuiMirrorHostInfo {
  id: string;
  /** What the app shows in place of the terminal mark. */
  name: string;
  /** An http(s) link to the session in the host. */
  sessionUrl?: string;
}

export interface PiTuiMirrorSessionMetadata {
  status: "connected" | "disconnected";
  terminal?: PiTuiMirrorTerminalInfo;
  host?: PiTuiMirrorHostInfo;
  capabilities?: string[];
  protocolVersion?: number;
}

export type AgentConfigurationFailureCode =
  | "agent_workspace_incompatible"
  | "agent_workspace_unavailable"
  | "agent_tools_unavailable"
  | "agent_plugins_unavailable"
  | "agent_skills_unavailable"
  /** The stored Agent is still in the v1 shape the migration could not rewrite. */
  | "agent_definition_v2_required"
  /**
   * An Agent that cannot edit files, and Oppi could not read the plugin inventory that keeps
   * unnamed tools out of its session: refused rather than launched wider than the Agent said.
   */
  | "agent_builtin_plugins_unavailable";

export interface AgentConfigurationFailureDetails {
  targetWorkspaceId?: string;
  targetWorkspaceName?: string;
  allowedWorkspaceIds?: string[];
  requiredRuntime?: "host" | "sandbox";
  actualRuntime?: "host" | "sandbox";
  workspaceError?: string;
  missingTools?: string[];
  unavailablePlugins?: string[];
  /** True when the unavailable plugins are installed/configured but held back (off, crash-disabled, removed, or safe mode). */
  heldBack?: boolean;
  unavailableSkills?: string[];
}

export interface AgentConfigurationFailure {
  code: AgentConfigurationFailureCode;
  retryable: false;
  details: AgentConfigurationFailureDetails;
}

export interface SessionLaunchMetadata {
  source?: "human" | "agent" | "schedule" | "workspace-wrapper" | "api" | "cli";
  agentId?: string;
  agentVersion?: number;
  /** Immutable launch-time presentation snapshot; never used for execution identity. */
  agentIcon?: IconChoice;
  parentSessionId?: string;
  /**
   * This session may create children, and the authorization propagates down
   * the delegation subtree: children inherit the grant, so explicitly
   * requested grandchild (or deeper) sessions can be created without
   * re-authorizing at each level.
   */
  allowsNestedDelegation?: boolean;
  /** Client-supplied key used to make agent launch retries create at most one session. */
  idempotencyKey?: string;
  /** Stop this session as soon as a turn settles with no pending user-reply dialog. */
  autoStop?: boolean;
  schedule?: {
    scheduleId: string;
    runId: string;
    scheduledForMs?: number;
    slotKey: string;
    scheduleVersion?: number;
  };
  target?: {
    workspaceId?: string;
    worktreeId?: string;
    runtime?: "sandbox" | "host";
    server?: true;
    displayCwd?: string;
  };
  model?: string;
  /** Required launch models must resolve exactly enough to start; Pi fallback is forbidden. */
  modelPolicy?: "required";
  thinkingLevel?: string;
  tools?: {
    allowed?: string[];
    excluded?: string[];
    noTools?: "all" | "builtin";
  };
  status: "launching" | "accepted" | "failed" | "created";
  promptDispatch?: "delivered" | "not_sent";
  promptError?: string;
  /** Typed terminal launch failure retained for audit and idempotent retry policy. */
  failure?: AgentConfigurationFailure;
  requestedAt: number;
  completedAt?: number;
  lease?: {
    owner: string;
    acquiredAt: number;
    expiresAt: number;
  };
}

export interface Session {
  id: string;
  workspaceId?: string; // workspace that owns this session
  /** Display name of the workspace. Not stored: `Storage` sets it from the workspace record on every read and save. */
  workspaceName?: string;
  worktreeId?: string; // workspace checkout that owns this session; absent sessions use main
  name?: string;
  status: "starting" | "ready" | "busy" | "stopping" | "stopped" | "error";
  createdAt: number;
  lastActivity: number;
  /** Timestamp (ms) of the latest live assistant message_end observed by this server. */
  lastAgentReplyAt?: number;
  /** Timestamp (ms) when the currently active agent turn began. */
  currentTurnStartedAt?: number;
  /**
   * Server-derived OSC 7501 program status. Persisted so a stopped session keeps its
   * last run outcome (done/error/idle) across a server restart.
   */
  programStatus?: ProgramStatus;
  model?: string;

  // Stats
  messageCount: number;
  tokens: TokenUsage;
  cost: number;
  changeStats?: SessionChangeStats;

  // Context usage (pi TUI-style)
  contextTokens?: number; // context size from last message usage (see NormalizedUsage.contextTokens)
  contextWindow?: number; // model's total context window

  // Preview
  firstMessage?: string; // first user message (immutable once set)
  lastMessage?: string;

  // Health
  warnings?: string[]; // bootstrap/session warnings surfaced to iOS

  // Agent config state (synced from pi get_state)
  thinkingLevel?: string;

  // Runtime ownership. New sessions persist this explicitly as "oppi" or "pi-tui".
  runtime?: SessionRuntimeKind;
  mirror?: PiTuiMirrorSessionMetadata;

  /**
   * Durable-engine enrollment, set only when the create request asked for
   * `engine: "durable"`; the binding is saved before first submission. Full
   * `Session` payloads carry it as is. `SessionSummary` projects enrollment as `engine`.
   * `storeId` is the root session id of the pi-durable store (server-internal; list rows omit it).
   * `branches`: every conversation of a session that navigated its tree, `conversationId` (the
   * current one) among them, mirrored from its `oppi.branches` document (server-internal).
   */
  serverDurable?: {
    storeId?: string;
    conversationId?: number;
    branches?: number[];
  };

  // Trace metadata (used for trace recovery/replay)
  // Local pi JSONL paths under ~/.pi/agent/sessions are deleted with the Oppi
  // session so deleted sessions are not rediscovered as importable local sessions.
  piSessionFile?: string; // latest absolute JSONL path reported by pi get_state
  piSessionFiles?: string[]; // all observed session JSONL paths for this session

  // Agent launch metadata. Session rows own launch idempotency; there is no
  // separate launch record table.
  launch?: SessionLaunchMetadata;

  // Privacy / persistence
  ephemeral?: boolean; // true for in-memory pi sessions (incognito mode)
}

/**
 * Session projection for workspace lists and cross-session status surfaces.
 *
 * This is the cold lane for mobile UI. It intentionally excludes trace paths,
 * warnings, and other non-list metadata so high-frequency live events do not
 * have to broadcast full `Session` snapshots.
 */
export interface SessionSummary {
  id: string;
  workspaceId?: string;
  workspaceName?: string;
  worktreeId?: string;
  name?: string;
  status: Session["status"];
  createdAt: number;
  lastActivity: number;
  lastAgentReplyAt?: number;
  currentTurnStartedAt?: number;
  programStatus?: ProgramStatus;
  model?: string;
  messageCount: number;
  tokens: TokenUsage;
  cost: number;
  changeStats?: SessionChangeStats;
  contextTokens?: number;
  contextWindow?: number;
  firstMessage?: string;
  lastMessage?: string;
  thinkingLevel?: string;
  runtime?: SessionRuntimeKind;
  mirror?: PiTuiMirrorSessionMetadata;
  /** Saved-Agent identity projected for presentation and generic fallback semantics. */
  agentId?: string;
  /** Immutable launch-time icon snapshot; malformed values remain decode-safe. */
  agentIcon?: IconChoice;
  ephemeral?: boolean;
  /** Launching session; clients build session threads from this edge. */
  parentSessionId?: string;
  /** Present only for durable-engine sessions; omitted means classic. */
  engine?: "durable";
  /** Cold-list ask badge count; omitted outside list endpoints. */
  pendingAskCount?: number;
}

export interface SessionMessage {
  id: string;
  sessionId: string;
  role: "user" | "assistant" | "system";
  content: string;
  timestamp: number;

  // For assistant messages
  model?: string;
  tokens?: { input: number; output: number; cacheRead?: number; cacheWrite?: number };
  cost?: number;
}
