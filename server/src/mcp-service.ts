import { join } from "node:path";
import type { Workspace } from "./types.js";
import type {
  McpAddServerRequest,
  McpElicitation,
  McpExposure,
  McpPatchServerRequest,
  McpScopeSnapshot,
  McpServersResponse,
  McpServerSummary,
} from "./types/mcp.js";
import type { ProviderAuthLaunchMode } from "./provider-auth/types.js";
import type { VaultRuntimeHandle } from "./vault/runtime.js";
import { McpCli, type McpCliProcess } from "./mcp-cli.js";
import { McpAuthManager } from "./mcp-auth.js";
import { isRecord } from "./json-shape.js";
import {
  deleteEmptyMcpConfig,
  elicitationOf,
  McpError,
  MCP_ELICITATIONS,
  MCP_EXPOSURES,
  patchMcpConfig,
  readMcpDocument,
  redactMcpDiagnostic,
  safeMcpConfig,
} from "./mcp-config.js";
import { ProjectTrustStore } from "@earendil-works/pi-coding-agent";
import { projectTrustState } from "./project-trust.js";
import { sandboxMcpBlockReason } from "./sandbox-mcp.js";
import { workspaceMountRoot } from "./session-work-root.js";

interface Scope {
  id: string;
  title: string;
  kind: "global" | "project" | "sandbox";
  cwd: string;
  /** The mcp.json this scope edits. A sandbox reads the global file and edits nothing. */
  path: string;
  /** Sandbox only: the workspace's Allowed Hosts. */
  allowedHosts?: string[];
}
interface PiReport {
  name: string;
  scope: string;
  state: string;
  tools: string[];
  error?: string;
  toolExposure?: Record<string, McpExposure>;
}
function serverEntries(document: Record<string, unknown>): Record<string, unknown> {
  return isRecord(document.mcpServers) ? document.mcpServers : {};
}
/** One row per configured server, with Pi's live report when it has one. */
function summarize(
  entries: Record<string, unknown>,
  report: (name: string) => PiReport | undefined,
  unreportedState: (name: string, enabled: boolean) => string,
  redact: (text: string) => string,
): McpServerSummary[] {
  return Object.entries(entries).flatMap(([name, config]): McpServerSummary[] => {
    if (!isRecord(config)) return [];
    const found = report(name);
    const enabled = config.enabled !== false;
    return [
      {
        name,
        transport: typeof config.url === "string" ? "http" : "stdio",
        config: safeMcpConfig(config),
        enabled,
        exposure: MCP_EXPOSURES.includes(config.exposure as McpExposure)
          ? (config.exposure as McpExposure)
          : "codemode",
        elicitation: elicitationOf(config),
        state: found?.state ?? unreportedState(name, enabled),
        tools: found?.tools ?? [],
        toolExposure: found?.toolExposure,
        error: found?.error ? redact(found.error) : undefined,
        supportsOAuth:
          typeof config.url === "string" &&
          !Object.keys(isRecord(config.headers) ? config.headers : {}).some(
            (key) => key.toLowerCase() === "authorization",
          ),
      },
    ];
  });
}
/**
 * The running server's MCP management as built-in plugins reach it (`oppiHost().mcp()`): the
 * newest service, until it is disposed. One process-wide slot, outside `oppi/v1`, so plugin code
 * cannot replace it.
 */
let servedToPlugins: McpService | undefined;

export function mcpForPlugins(): McpService | undefined {
  return servedToPlugins;
}

function serveToPlugins(service: McpService | undefined): void {
  servedToPlugins = service;
}

export class McpService {
  private readonly cli: McpCli;
  readonly auth: McpAuthManager;
  private queue: Promise<unknown> = Promise.resolve();
  private pendingOperations = 0;
  /** One live probe per scope. Probes of different scopes may overlap, as they did when
   * one refresh probed every scope; mutations still wait for none of them to be running. */
  private readonly listFlights = new Map<string, Promise<McpServersResponse>>();
  /** Last live probe per scope: a cached list answers with it at once, and a sign-in, which
   * owns Pi's credential store, serves it instead of probing. A change drops every scope's,
   * since a global edit also changes each project's inherited rows. */
  private readonly lastProbe = new Map<string, McpScopeSnapshot>();
  private get globalPath(): string {
    return join(this.options.agentDir, "mcp.json");
  }
  private readonly children = new Set<McpCliProcess>();
  private disposed = false;
  private disposal?: Promise<void>;
  constructor(
    private readonly options: {
      agentDir: string;
      listWorkspaces: () => Workspace[];
      loginTtlMs?: number;
      /** How long a sign-in may prepare before it fails for want of a sign-in page. */
      signInPrepareMs?: number;
      /** Deadline for one Pi CLI call. The default leaves room below the iOS 30-second
       * resource deadline for termination and transport. */
      cliTimeoutMs?: number;
      /** Upper bound on waiting for killed children during dispose. */
      disposeDeadlineMs?: number;
      /** Vault mode: the child gets a placeholder-only agent folder and broker proxy/CA env. */
      vault?: VaultRuntimeHandle;
    },
  ) {
    this.cli = new McpCli(
      options.agentDir,
      (child) => {
        this.children.add(child);
        const settled = (): void => {
          this.children.delete(child);
        };
        void child.done.then(settled, settled);
      },
      options.vault,
    );
    // A finished sign-in changed the server's status, like any other change.
    this.auth = new McpAuthManager(
      this.cli,
      options.loginTtlMs,
      () => this.lastProbe.clear(),
      options.signInPrepareMs,
    );
    serveToPlugins(this);
  }
  private get cliTimeoutMs(): number {
    return this.options.cliTimeoutMs ?? 20_000;
  }
  private scopes(): Scope[] {
    return [
      {
        id: "global",
        title: "Global",
        kind: "global",
        cwd: this.cli.globalCwd,
        path: this.globalPath,
      },
      ...this.options.listWorkspaces().flatMap((workspace): Scope[] => {
        // A sandbox loads only global servers its owner picked (sandbox-mcp.ts); its
        // scope lists which of them may run there.
        if (workspace.runtime === "sandbox")
          return [
            {
              id: workspace.id,
              title: workspace.name,
              kind: "sandbox",
              cwd: this.cli.globalCwd,
              path: this.globalPath,
              allowedHosts: workspace.sandboxConfig?.allowedHosts,
            },
          ];
        // Every host workspace gets the cwd its sessions (and its Extensions settings)
        // use, so the project file matches.
        const cwd = workspaceMountRoot(workspace, { create: true });
        return [
          {
            id: workspace.id,
            title: workspace.name,
            kind: "project",
            cwd,
            path: join(cwd, ".pi", "mcp.json"),
          },
        ];
      }),
    ];
  }
  /** Display-only identity lookup: read keys, never expand credentials or probe a server.
   * Host project names are scoped to the session's workspace; sandbox names are
   * limited to its owner-selected global servers. This does not grant execution trust.
   */
  configuredServerNames(workspaceId?: string): string[] {
    const workspace = this.options.listWorkspaces().find((w) => w.id === workspaceId);
    const scopes = this.scopes().filter(
      (scope) => scope.kind === "global" || (scope.kind === "project" && scope.id === workspaceId),
    );
    const names = new Set<string>();
    for (const scope of scopes) {
      try {
        for (const [name, config] of Object.entries(serverEntries(readMcpDocument(scope.path)))) {
          if (isRecord(config)) names.add(name);
        }
      } catch {
        // Missing/malformed config must not make an otherwise readable trace fail.
      }
    }
    return [...names].filter(
      (name) =>
        workspace?.runtime !== "sandbox" || workspace.sandboxConfig?.mcpServers?.includes(name),
    );
  }

  /** Changes go to the global list or a host workspace's file, never through a sandbox. */
  private scope(id: string, access: "list" | "edit" = "edit"): Scope {
    const scope = this.scopes().find((entry) => entry.id === id);
    if (!scope) throw new McpError(404, "Workspace scope not found");
    if (scope.kind === "sandbox" && access === "edit")
      throw new McpError(
        409,
        "Sandbox workspaces use global servers. Change them from MCP Servers in the sidebar.",
      );
    return scope;
  }
  /** Global servers with whether each may run in this sandbox. No probe: that needs the VM. */
  private sandboxSnapshot(scope: Scope): McpScopeSnapshot {
    const snapshot: McpScopeSnapshot = {
      id: scope.id,
      title: scope.title,
      kind: "sandbox",
      servers: [],
      errors: [],
    };
    let document: Record<string, unknown>;
    try {
      document = readMcpDocument(this.globalPath);
    } catch (error) {
      snapshot.errors.push(error instanceof McpError ? error.message : "Could not read mcp.json");
      return snapshot;
    }
    const entries = serverEntries(document);
    const blocked = (name: string): string | undefined =>
      isRecord(entries[name])
        ? sandboxMcpBlockReason(entries[name], scope.allowedHosts)
        : undefined;
    snapshot.servers = summarize(
      entries,
      () => undefined,
      (name, enabled) => (blocked(name) ? "blocked" : enabled ? "available" : "disabled"),
      (text) => text,
    ).map((row) => ({ ...row, ...(blocked(row.name) ? { error: blocked(row.name) } : {}) }));
    return snapshot;
  }
  private entry(scope: Scope, name: string): Record<string, unknown> {
    const entries = serverEntries(readMcpDocument(scope.path));
    if (!Object.hasOwn(entries, name) || !isRecord(entries[name]))
      throw new McpError(404, "MCP server not found in this scope");
    return entries[name];
  }
  /** `pi mcp list/login/logout` read a project file only for a remembered Trust, not for
   * `defaultProjectTrust` or a session-only answer the way a session does. */
  private cliReadsProject(scope: Scope): boolean {
    return (
      scope.kind === "global" ||
      new ProjectTrustStore(this.options.agentDir).get(scope.cwd) === true
    );
  }
  /** Without this, `pi mcp login <name>` would miss the project entry and could act on
   * a same-name global server instead. */
  private requireCliTrust(scope: Scope): void {
    if (this.cliReadsProject(scope)) return;
    throw new McpError(
      409,
      projectTrustState(scope.cwd, this.options.agentDir) === "distrusted"
        ? "This project is not trusted. Change that in Pi on the host to sign in to its MCP servers."
        : "Signing in to project MCP servers needs a remembered trust. Choose Trust (remember) when a session in this workspace asks, or trust the project in Pi on the host.",
    );
  }
  /** Serialize mutations, reject them during login, and run each after the list probes running
   * when it arrives: a page opens while its probe runs in the background, so a change made
   * there waits a few seconds instead of failing. New probes wait for the mutation (`list`).
   * Probes of different scopes may overlap; independent Pi processes may refresh credentials. */
  private exclusive<T>(operation: () => Promise<T> | T): Promise<T> {
    if (this.disposed) return Promise.reject(new McpError(503, "MCP management is shutting down"));
    // A mutation queued behind another could outlive the phone deadline before its CLI starts.
    if (this.pendingOperations > this.listFlights.size)
      return Promise.reject(new McpError(409, "MCP management is busy. Retry when it finishes."));
    this.pendingOperations += 1;
    const probes = Promise.allSettled(this.listFlights.values());
    const result = Promise.all([this.queue, probes])
      .then(() => {
        if (this.disposed) throw new McpError(503, "MCP management is shutting down");
        if (this.auth.hasActive())
          throw new McpError(409, "Finish or cancel the current MCP sign-in first");
        return operation();
      })
      .finally(() => {
        this.pendingOperations -= 1;
      });
    this.queue = result.catch(() => undefined);
    return result;
  }
  /** Lists one scope: the global file, or one host workspace's project file. Pi's live probe
   * starts every configured server, which takes seconds. With `cached`, the answer comes at once:
   * the scope's last probe, or its configured rows with status `unknown` before the first, and a
   * probe starts (or continues) in the background for the caller's live list to join. */
  async list(scopeId: string, options: { cached?: boolean } = {}): Promise<McpServersResponse> {
    const scope = this.scope(scopeId, "list");
    if (scope.kind === "sandbox") {
      const activeSignIn = this.auth.active();
      return { scope: this.sandboxSnapshot(scope), ...(activeSignIn ? { activeSignIn } : {}) };
    }
    // Pi's login child writes ~/.pi/agent/mcp-auth.json, and a probe may refresh tokens
    // into the same file. Do not run a second writer beside a live sign-in: serve the last
    // live snapshot (config-only rows if never probed) plus the flow to resume. The flow is
    // host-wide, so every scope reports it.
    const activeSignIn = this.auth.active();
    if (activeSignIn && !this.disposed)
      return {
        scope: this.lastProbe.get(scope.id) ?? (await this.probe(scope, "paused")),
        activeSignIn,
      };
    if (options.cached) {
      const cached = this.lastProbe.get(scope.id) ?? (await this.probe(scope, "config"));
      // Busy (a change is running) or shutting down: the caller's live list says so.
      void this.refresh(scope).catch(() => undefined);
      return { scope: cached };
    }
    return this.refresh(scope);
  }
  /** Pi's live probe of one scope, shared by every caller while it runs. */
  private async refresh(scope: Scope): Promise<McpServersResponse> {
    // Coalesce simultaneous refreshes of a scope instead of starting another 20-second probe.
    const existing = this.listFlights.get(scope.id);
    if (existing) return existing;
    if (this.disposed) throw new McpError(503, "MCP management is shutting down");
    // Do not spend the phone's deadline waiting behind a mutation. Every pending operation
    // that is not a list flight is a mutation or sign-in start.
    if (this.pendingOperations > this.listFlights.size)
      throw new McpError(409, "MCP management is busy. Retry refresh when it finishes.");
    this.pendingOperations += 1;
    const flight = this.listScope(scope).finally(() => {
      this.pendingOperations -= 1;
      this.listFlights.delete(scope.id);
    });
    this.listFlights.set(scope.id, flight);
    return flight;
  }
  private async listScope(scope: Scope): Promise<McpServersResponse> {
    const live = await this.probe(scope, "live");
    this.lastProbe.set(scope.id, live);
    return { scope: live };
  }
  /** `live` asks Pi; `config` and `paused` (a sign-in owns the credential store) list the
   * configured rows without a status. */
  private async probe(scope: Scope, mode: "live" | "config" | "paused"): Promise<McpScopeSnapshot> {
    const live = mode === "live";
    // The same answer Workspace settings show for skills and extensions. It says whether a
    // session loads the project file; the probe below reads it only for a remembered Trust.
    const projectTrust =
      scope.kind === "project" ? projectTrustState(scope.cwd, this.options.agentDir) : undefined;
    const cliReadsProject = this.cliReadsProject(scope);
    const snapshot: McpScopeSnapshot = {
      id: scope.id,
      title: scope.title,
      kind: scope.kind,
      ...(projectTrust ? { projectTrust } : {}),
      servers: [],
      errors: [],
    };
    let document: Record<string, unknown>;
    try {
      document = readMcpDocument(scope.path);
    } catch (error) {
      snapshot.errors.push(error instanceof McpError ? error.message : "Could not read mcp.json");
      return snapshot;
    }
    // The global list reports errors in the global file; a project list only inherits rows.
    let globalDocument: Record<string, unknown> = document;
    if (scope.kind === "project")
      try {
        globalDocument = readMcpDocument(this.globalPath);
      } catch {
        globalDocument = {};
      }
    let reports: PiReport[] = [];
    if (mode === "paused")
      snapshot.errors.push("Live status is paused while a sign-in is in progress.");
    else if (live)
      try {
        // Pi skips the project file without a remembered Trust; global servers still probe here.
        const result = await this.cli.run(["list", "--json"], scope.cwd, {
          timeoutMs: this.cliTimeoutMs,
        });
        const report: unknown = JSON.parse(result.stdout);
        if (!isRecord(report) || !Array.isArray(report.servers) || !Array.isArray(report.errors))
          throw new Error("Invalid Pi response");
        reports = report.servers.filter(
          (item): item is PiReport =>
            isRecord(item) &&
            (item.scope === "global" || item.scope === "project") &&
            typeof item.name === "string" &&
            typeof item.state === "string" &&
            Array.isArray(item.tools),
        );
        // JSON parser excerpts can contain credentials; never echo them to the phone.
        snapshot.errors = report.errors.map((error) =>
          typeof error === "string" &&
          !/JSON|Unexpected token|position|line \d+ column/i.test(error)
            ? redactMcpDiagnostic(error, [document, globalDocument])
            : "Invalid mcp.json. Check the config on the host.",
        );
      } catch (error) {
        snapshot.errors.push(
          error instanceof McpError && error.status === 504
            ? `This scope's live probe timed out after ${this.cliTimeoutMs / 1000} seconds.`
            : "Pi could not probe this scope. Check its path and MCP configuration on the host.",
        );
      }
    const redact = (text: string): string => redactMcpDiagnostic(text, [document, globalDocument]);
    const reported = (kind: Scope["kind"], name: string): PiReport | undefined =>
      reports.find((item) => item.scope === kind && item.name === name);
    const own = serverEntries(document);
    snapshot.servers = summarize(
      own,
      (name) => reported(scope.kind, name),
      // Unreadable comes first: the host commands cannot see even a disabled entry.
      (_, enabled) =>
        !cliReadsProject ? "untrusted" : !enabled ? "disabled" : live ? "failed" : "unknown",
      redact,
    );
    if (scope.kind === "project") {
      // A same-name project server replaces the global one wherever Pi loads the project
      // file: a trusted project, or an `ask` project a session trusts at start. When Pi read
      // the file and still reports the global row, it rejected the project entry.
      const replaced = new Set(
        projectTrust === "distrusted"
          ? []
          : Object.keys(own).filter((name) => !(cliReadsProject && reported("global", name))),
      );
      snapshot.inherited = summarize(
        serverEntries(globalDocument),
        (name) => (replaced.has(name) ? undefined : reported("global", name)),
        (name, enabled) =>
          replaced.has(name) ? "replaced" : !enabled ? "disabled" : live ? "failed" : "unknown",
        redact,
      );
    }
    return snapshot;
  }
  /** A mutation: a cached list after it never shows the probe from before it. */
  private change(operation: () => Promise<void> | void): Promise<void> {
    return this.exclusive(async () => {
      try {
        await operation();
      } finally {
        this.lastProbe.clear();
      }
    });
  }
  add(scopeId: string, input: McpAddServerRequest): Promise<void> {
    return this.change(async () => {
      if (!isRecord(input)) throw new McpError(400, "Expected an MCP server object");
      const allowed = new Set([
        "name",
        "url",
        "command",
        "args",
        "cwd",
        "env",
        "headers",
        "oauth",
        "exposure",
      ]);
      if (Object.keys(input).some((key) => !allowed.has(key)))
        throw new McpError(400, "Unexpected server field");
      if (
        typeof input.name !== "string" ||
        !/^[A-Za-z0-9_-]+$/.test(input.name) ||
        ["__proto__", "constructor", "prototype", "--help", "-h"].includes(input.name)
      )
        throw new McpError(
          400,
          "Use letters, digits, underscores, and hyphens for the server name",
        );
      const scope = this.scope(scopeId);
      const doc = readMcpDocument(scope.path);
      if (isRecord(doc.mcpServers) && Object.hasOwn(doc.mcpServers, input.name))
        throw new McpError(
          409,
          "A server with this name already exists in this scope. Remove it before adding a replacement.",
        );
      const args = ["add", ...(scope.kind === "project" ? ["--local"] : [])];
      const option = (key: string, value: unknown): void => {
        if (value === undefined) return;
        if (
          typeof value !== "string" ||
          value.includes("\0") ||
          value === "--help" ||
          value === "-h"
        )
          throw new McpError(400, `Invalid ${key}`);
        args.push(key, value);
      };
      const pairs = (key: string, values: unknown): void => {
        if (values === undefined) return;
        if (
          !isRecord(values) ||
          Object.keys(values).some((name) => !name || name.includes("=") || name.includes("\0"))
        )
          throw new McpError(400, `Invalid ${key} keys`);
        for (const [name, value] of Object.entries(values)) {
          if (typeof value !== "string") throw new McpError(400, `Invalid ${key} value`);
          option(key, `${name}=${value}`);
        }
      };
      if ((input.url === undefined) === (input.command === undefined))
        throw new McpError(400, "Choose a URL or a command, not both");
      if (input.url !== undefined) {
        if (input.args !== undefined || input.env !== undefined || input.cwd !== undefined)
          throw new McpError(400, "Command options cannot be used for a URL server");
        option("--url", input.url);
        pairs("--header", input.headers);
        if (input.oauth !== undefined) {
          if (
            !isRecord(input.oauth) ||
            Object.keys(input.oauth).some(
              (key) => !["clientId", "clientSecret", "callbackPort"].includes(key),
            )
          )
            throw new McpError(400, "Invalid OAuth options");
          option("--oauth-client-id", input.oauth.clientId);
          option("--oauth-client-secret", input.oauth.clientSecret);
          if (input.oauth.callbackPort !== undefined) {
            if (
              !Number.isInteger(input.oauth.callbackPort) ||
              input.oauth.callbackPort < 1 ||
              input.oauth.callbackPort > 65535
            )
              throw new McpError(400, "Invalid callback port");
            option("--oauth-callback-port", String(input.oauth.callbackPort));
          }
        }
      } else {
        if (input.headers !== undefined || input.oauth !== undefined)
          throw new McpError(400, "HTTP options cannot be used for a command server");
        if (
          typeof input.command !== "string" ||
          !input.command.trim() ||
          input.command.includes("\0") ||
          ["--help", "-h"].includes(input.command)
        )
          throw new McpError(400, "Invalid command");
        if (
          input.args !== undefined &&
          (!Array.isArray(input.args) ||
            input.args.some(
              (value) =>
                typeof value !== "string" ||
                value.includes("\0") ||
                ["--help", "-h"].includes(value),
            ))
        )
          throw new McpError(400, "Invalid command arguments");
        option("--cwd", input.cwd);
        pairs("--env", input.env);
      }
      if (input.exposure !== undefined && !MCP_EXPOSURES.includes(input.exposure))
        throw new McpError(400, "Invalid exposure");
      option("--exposure", input.exposure === "codemode" ? undefined : input.exposure);
      args.push(
        "--",
        input.name,
        ...(input.command === undefined ? [] : [input.command, ...(input.args ?? [])]),
      );
      const result = await this.cli.run(args, scope.cwd, { timeoutMs: this.cliTimeoutMs });
      if (result.code !== 0)
        throw new McpError(
          422,
          "Pi rejected this MCP configuration. Check the URL, command, and options.",
        );
    });
  }
  patch(scopeId: string, name: string, patch: McpPatchServerRequest): Promise<void> {
    return this.change(() => {
      if (
        !isRecord(patch) ||
        !Object.keys(patch).length ||
        Object.keys(patch).some((key) => !["enabled", "exposure", "elicitation"].includes(key)) ||
        (patch.enabled !== undefined && typeof patch.enabled !== "boolean") ||
        (patch.exposure !== undefined &&
          (typeof patch.exposure !== "string" ||
            !MCP_EXPOSURES.includes(patch.exposure as McpExposure))) ||
        (patch.elicitation !== undefined &&
          !MCP_ELICITATIONS.includes(patch.elicitation as McpElicitation))
      )
        throw new McpError(400, "Expected enabled, a valid exposure, or a valid elicitation");
      const scope = this.scope(scopeId);
      this.entry(scope, name);
      patchMcpConfig(scope.path, name, patch);
    });
  }
  remove(scopeId: string, name: string): Promise<void> {
    return this.change(async () => {
      const scope = this.scope(scopeId);
      this.entry(scope, name);
      const result = await this.cli.run(
        ["remove", ...(scope.kind === "project" ? ["--local"] : []), "--", name],
        scope.cwd,
        { timeoutMs: this.cliTimeoutMs },
      );
      if (result.code !== 0) throw new McpError(422, "Pi could not remove the MCP server");
      // Only a project file: its mere presence makes sessions in the folder ask for trust.
      // The global file asks nothing, so it keeps Pi's empty list.
      if (scope.kind === "project") deleteEmptyMcpConfig(scope.path);
    });
  }
  /**
   * Starts the host's sign-in. `again` first removes the stored credentials: Pi's login
   * otherwise connects with them and, when the server still accepts them, finishes as
   * "already signed in" without a sign-in page, so a fresh grant could never be made.
   */
  login(
    scopeId: string,
    name: string,
    mode: ProviderAuthLaunchMode,
    options: { again?: boolean } = {},
  ): Promise<ReturnType<McpAuthManager["start"]>> {
    return this.exclusive(async () => {
      if (!["phone_browser", "server_browser", "none"].includes(mode))
        throw new McpError(400, "Invalid launchMode");
      const scope = this.scope(scopeId);
      this.entry(scope, name);
      // Trust is a decision for this cwd, not the outcome of connecting sibling servers.
      this.requireCliTrust(scope);
      if (options.again) {
        this.lastProbe.clear();
        await this.signOut(scope, name);
      }
      return this.auth.start(scopeId, name, scope.cwd, mode);
    });
  }
  logout(scopeId: string, name: string): Promise<void> {
    return this.change(async () => {
      const scope = this.scope(scopeId);
      this.entry(scope, name);
      this.requireCliTrust(scope);
      await this.signOut(scope, name);
    });
  }
  private async signOut(scope: Scope, name: string): Promise<void> {
    const result = await this.cli.run(["logout", "--", name], scope.cwd, {
      timeoutMs: this.cliTimeoutMs,
    });
    if (result.code !== 0)
      throw new McpError(
        422,
        "Pi could not sign out. Check project trust and OAuth configuration.",
      );
  }
  dispose(): Promise<void> {
    if (this.disposal) return this.disposal;
    this.disposed = true;
    if (servedToPlugins === this) serveToPlugins(undefined);
    // Shutdown must not depend on a grace timer surviving process exit. This
    // includes probes/mutations as well as OAuth children from the same CLI.
    const children = [...this.children];
    for (const child of children) child.stop(true);
    this.auth.dispose();
    // SIGKILL is already sent; a child that cannot be reaped must not stall shutdown.
    let timer: NodeJS.Timeout | undefined;
    const deadline = new Promise<void>((resolve) => {
      timer = setTimeout(resolve, this.options.disposeDeadlineMs ?? 3000);
    });
    const settled = Promise.allSettled(children.map((child) => child.done)).then(() => {});
    this.disposal = Promise.race([settled, deadline]).finally(() => {
      clearTimeout(timer);
      this.cli.dispose();
    });
    return this.disposal;
  }
}
