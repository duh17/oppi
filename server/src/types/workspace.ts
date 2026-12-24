import type { IconChoice } from "../shared/types/icon.js";

// ─── Workspaces ───

export type WorkspaceSystemPromptMode = "append";
/**
 * What a managed host session will do with a folder's project resources (`.pi/settings.json`,
 * `.pi/mcp.json`, `.pi/extensions`, `.pi/skills`, ...). `ask` prompts on the phone at session
 * start and allows the session when unanswered. Sandbox sessions have no trust gate.
 */
export type ProjectTrustState = "trusted" | "ask" | "distrusted";
export type WorkspaceRuntimeMode = "host" | "sandbox";

export interface WorkspaceSandboxConfig {
  /** Allowed egress hosts for network access. Omitted = Gondolin default allow-all; [] = deny all. */
  allowedHosts?: string[];
  /** Non-secret guest config such as PATH or LANG. Do not put provider credentials here. */
  env?: Record<string, string>;
  /**
   * Names of global `~/.pi/agent/mcp.json` servers this sandbox may load, picked by the
   * owner. Stored here, outside the VM, so the agent cannot add servers.
   */
  mcpServers?: string[];
  /**
   * Extension IDs (`oppi extensions list`, as a saved Agent's `resources.extensionIds`) whose
   * host-side tools this sandbox's sessions may use. Without one, a sandbox session loads only
   * extensions that declare they run nothing on the host.
   */
  hostExtensions?: string[];
}

export interface WorkspaceMutableConfig {
  name: string; // "coding", "research"
  description?: string; // shown in workspace picker
  icon: IconChoice;

  // Context
  systemPrompt?: string; // Workspace prompt text appended to the Pi prompt
  systemPromptMode: WorkspaceSystemPromptMode;
  /**
   * Host directory this workspace owns, always stored (e.g. "~/workspace/oppi"). When the
   * owner leaves it empty, Oppi creates `<dataDir>/workspaces/<slug>` (host) or
   * `~/sandbox/<slug>` (sandbox) and stores that path at create time. Never `~` itself.
   */
  hostMount: string;

  // Tool allowlist is only a sandbox VM security policy. Host runtime uses Pi defaults.
  tools?: string[];

  // Git status
  gitStatusEnabled?: boolean; // Show git status context bar (default: true)

  // Runtime
  /** Workspace runtime mode. "host" = direct execution, "sandbox" = Gondolin micro-VM. */
  runtime: WorkspaceRuntimeMode;
  /** Sandbox configuration (only used when runtime is "sandbox"). */
  sandboxConfig?: WorkspaceSandboxConfig;
}

export interface Workspace extends WorkspaceMutableConfig {
  id: string;
  createdAt: number;
  updatedAt: number;
}

export interface WorkspaceGitSummary {
  isGitRepo: boolean;
  changedCount: number;
  ahead: number | null;
  behind: number | null;
}

export interface WorkspaceListSummary {
  workspaceId: string;
  activeCount: number;
  stoppedCount: number;
  hasAttention: boolean;
  hasErrorRoot: boolean;
  latestActivity?: number;
  gitSummary?: WorkspaceGitSummary;
}
