import { execFileSync, spawn, type ChildProcess } from "node:child_process";
import { dirname, join } from "node:path";
import {
  existsSync,
  lstatSync,
  mkdtempSync,
  mkdirSync,
  readFileSync,
  readdirSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { fileURLToPath, pathToFileURL } from "node:url";
import { createLogger } from "./logger.js";
import { McpError } from "./mcp-config.js";
import { PI_PACKAGE_ENTRY } from "./pi-private.js";
import { VaultError } from "./vault/errors.js";
import type { VaultChildGatewayConfig } from "./vault/gateway.js";
import { findNonLiteralField, secretFieldValues } from "./vault/placeholders.js";
import type { VaultRuntimeHandle } from "./vault/runtime.js";

const log = createLogger({ base: { component: "mcp_cli" } });

/** Resolve the package's declared CLI, not dist/cli.js (the unbundled shim). */
function piCliPath(): string {
  const root = dirname(dirname(PI_PACKAGE_ENTRY));
  const pkg = JSON.parse(readFileSync(join(root, "package.json"), "utf8")) as {
    bin: { pi: string };
  };
  return join(root, pkg.bin.pi);
}

/** Resolve the compiled vault preload module for the spawned pi mcp child. */
export function resolveVaultChildPreloadPath(): string {
  const here = dirname(fileURLToPath(import.meta.url));
  const candidates: string[] = [join(here, "vault", "mcp-child-preload.js")];
  if (process.env.OPPI_TEST_CLI) {
    candidates.push(join(dirname(process.env.OPPI_TEST_CLI), "vault", "mcp-child-preload.js"));
  }
  if (process.versions.bun) {
    candidates.push(join(here, "vault", "mcp-child-preload.ts"));
  }
  candidates.push(join(here, "..", "dist", "src", "vault", "mcp-child-preload.js"));
  for (const candidate of candidates) {
    if (existsSync(candidate)) return candidate;
  }
  throw new McpError(502, "Vault MCP child preload module is unavailable");
}

/** Snapshot before signalling: Pi's detached stdio groups reparent when the CLI dies.
 * This does not depend on the CLI processing a signal or running JS exit hooks. */
function descendantGroups(pid: number): Set<number> {
  const rows = execFileSync("ps", ["-A", "-o", "pid=,ppid=,pgid="], {
    encoding: "utf8",
    timeout: 1000,
    maxBuffer: 4 * 1024 * 1024,
  })
    .trim()
    .split("\n")
    .map((line) => line.trim().split(/\s+/).map(Number));
  const descendants = new Set([pid]);
  const groups = new Set<number>();
  for (const parent of descendants) {
    for (const [child, ppid, pgid] of rows) {
      if (ppid === parent && child > 0 && pgid > 0) {
        descendants.add(child);
        groups.add(pgid);
      }
    }
  }
  return groups;
}
export interface McpCliProcess {
  child: ChildProcess;
  done: Promise<{ code: number; stdout: string }>;
  stop(immediate?: boolean): void;
}
export class McpCli {
  readonly globalCwd: string;
  private readonly phonePath: string;
  constructor(
    readonly agentDir: string,
    private readonly onStart?: (process: McpCliProcess) => void,
    private readonly vault?: VaultRuntimeHandle,
  ) {
    // A neutral cwd prevents global operations from resolving a project's shadowing entry.
    this.globalCwd = mkdtempSync(join(tmpdir(), "oppi-mcp-"));
    const bin = join(this.globalCwd, "bin");
    mkdirSync(bin);
    for (const command of ["open", "xdg-open"])
      writeFileSync(join(bin, command), "#!/bin/sh\nexit 0\n", { mode: 0o700 });
    this.phonePath = `${bin}:${process.env.PATH ?? ""}`;
  }
  /**
   * Remove the neutral cwd; call once no child started by this CLI can still run. A failed
   * removal is logged, never thrown, so shutdown still completes.
   */
  dispose(): void {
    try {
      rmSync(this.globalCwd, { recursive: true, force: true });
    } catch (error) {
      log.warn("mcp_cli.cwd_cleanup_failed", {
        error: error instanceof Error ? error.message : String(error),
      });
    }
  }

  private symlinkIfMissing(target: string, link: string): void {
    try {
      lstatSync(link);
      return;
    } catch {
      /* create the link */
    }
    try {
      symlinkSync(target, link);
    } catch {
      /* another spawn may have created it */
    }
  }

  private prepareVaultAgentDir(): string {
    const dir = mkdtempSync(join(this.globalCwd, "vault-agent-"));
    const sharedFiles = [
      "mcp.json",
      "mcp-auth.json",
      "models.json",
      "models-store.json",
      "settings.json",
    ];
    if (existsSync(this.agentDir)) {
      for (const entry of readdirSync(this.agentDir)) {
        if (entry === "auth.json" || entry === "auth.json.lock") continue;
        this.symlinkIfMissing(join(this.agentDir, entry), join(dir, entry));
      }
    }
    for (const file of sharedFiles) {
      this.symlinkIfMissing(join(this.agentDir, file), join(dir, file));
    }
    return dir;
  }

  private readNonVaultAuthEntries(knownProviders: ReadonlySet<string>): Record<string, unknown> {
    const authPath = join(this.agentDir, "auth.json");
    if (!existsSync(authPath)) return {};
    let parsed: unknown;
    try {
      parsed = JSON.parse(readFileSync(authPath, "utf8"));
    } catch {
      return {};
    }
    if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) return {};
    const preserved: Record<string, unknown> = {};
    for (const [providerId, entry] of Object.entries(parsed as Record<string, unknown>)) {
      // Keep extension providers and managed-elsewhere (!cmd / $VAR) entries; never copy literal
      // known-provider secrets into the child folder.
      if (!knownProviders.has(providerId) || findNonLiteralField(entry) !== undefined) {
        preserved[providerId] = entry;
      }
    }
    return preserved;
  }

  private async prepareVaultSpawn(): Promise<{
    dir: string;
    env: Record<string, string>;
    runtimeArgs: string[];
  }> {
    const vault = this.vault;
    if (!vault) throw new Error("Vault mode is not enabled");
    if (vault.configError) {
      throw new McpError(503, vault.configError);
    }
    const preloadPath = resolveVaultChildPreloadPath();
    const status = await vault.client.status();
    const authEntries: Record<string, unknown> = this.readNonVaultAuthEntries(
      new Set(status.knownProviders),
    );
    const placeholderMappings: Array<{ placeholder: string; providerId: string }> = [];
    for (const summary of status.credentials) {
      try {
        const credential = await vault.client.ensureFresh(summary.providerId);
        if (credential) {
          authEntries[summary.providerId] = credential;
          for (const value of secretFieldValues(credential)) {
            if (value.length > 0) {
              placeholderMappings.push({ placeholder: value, providerId: summary.providerId });
            }
          }
        }
      } catch (error) {
        if (error instanceof VaultError && error.code === "sign_in_again") continue;
        throw error;
      }
    }
    const dir = this.prepareVaultAgentDir();
    writeFileSync(join(dir, "auth.json"), `${JSON.stringify(authEntries, null, 2)}\n`, {
      mode: 0o600,
    });
    const childConfig: VaultChildGatewayConfig = {
      paths: vault.paths,
      ...(vault.expectedPeerUid !== undefined ? { expectedPeerUid: vault.expectedPeerUid } : {}),
      ...(vault.testMode ? { testMode: true } : {}),
      placeholders: placeholderMappings,
    };
    const childConfigPath = join(dir, "vault-child.json");
    writeFileSync(childConfigPath, `${JSON.stringify(childConfig)}\n`, { mode: 0o600 });
    const runtimeArgs = process.versions.bun
      ? ["--preload", preloadPath]
      : ["--import", pathToFileURL(preloadPath).href];
    return {
      dir,
      runtimeArgs,
      env: {
        PI_CODING_AGENT_DIR: dir,
        OPPI_VAULT_CHILD_CONFIG: childConfigPath,
      },
    };
  }

  start(
    args: string[],
    cwd: string,
    options: { phone?: boolean; onLine?: (line: string) => void; timeoutMs?: number } = {},
  ): McpCliProcess {
    if (!this.vault) return this.spawnProcess(args, cwd, options);
    let real: McpCliProcess | undefined;
    let stopRequest: "none" | "graceful" | "immediate" = "none";
    const command: McpCliProcess = {
      child: null as unknown as ChildProcess,
      done: Promise.resolve({ code: 1, stdout: "" }),
      stop: (immediate = false) => {
        if (stopRequest === "immediate") return;
        stopRequest = immediate ? "immediate" : stopRequest === "none" ? "graceful" : stopRequest;
        real?.stop(immediate);
      },
    };
    const done = (async (): Promise<{ code: number; stdout: string }> => {
      let prepared: { dir: string; env: Record<string, string>; runtimeArgs: string[] };
      try {
        prepared = await this.prepareVaultSpawn();
      } catch (error) {
        throw error instanceof McpError
          ? error
          : new McpError(502, "Could not prepare the vault MCP child");
      }
      const cleanupDir = (): void => {
        try {
          rmSync(prepared.dir, { recursive: true, force: true });
        } catch {
          /* best effort */
        }
      };
      if (stopRequest !== "none") {
        cleanupDir();
        return { code: stopRequest === "immediate" ? 137 : 143, stdout: "" };
      }
      real = this.spawnProcess(args, cwd, options, prepared.env, false, prepared.runtimeArgs);
      command.child = real.child;
      if (stopRequest !== "none") real.stop(stopRequest === "immediate");
      try {
        return await real.done;
      } finally {
        cleanupDir();
      }
    })();
    command.done = done;
    this.onStart?.(command);
    return command;
  }

  private spawnProcess(
    args: string[],
    cwd: string,
    options: { phone?: boolean; onLine?: (line: string) => void; timeoutMs?: number } = {},
    extraEnv: Record<string, string> = {},
    notify = true,
    runtimeArgs: string[] = [],
  ): McpCliProcess {
    const child = spawn(process.execPath, [...runtimeArgs, piCliPath(), "mcp", ...args], {
      cwd,
      detached: process.platform !== "win32",
      stdio: ["ignore", "pipe", "pipe"],
      env: {
        ...process.env,
        PI_CODING_AGENT_DIR: this.agentDir,
        NO_COLOR: "1",
        ...extraEnv,
        ...(options.phone ? { PATH: this.phonePath } : {}),
      },
    });
    let exited = false;
    let stopping: Promise<void> | undefined;
    let finishStop: (() => void) | undefined;
    let killTimer: NodeJS.Timeout | undefined;
    const groups = new Set<number>();
    const signal = (kind: NodeJS.Signals): void => {
      for (const group of groups) {
        try {
          process.kill(-group, kind);
        } catch {
          /* already stopped */
        }
      }
      if (process.platform === "win32" && !exited) {
        try {
          child.kill(kind);
        } catch {
          /* already stopped */
        }
      }
    };
    const stop = (immediate = false): void => {
      if (!child.pid || (exited && !stopping) || (stopping && !immediate)) return;
      if (process.platform !== "win32") {
        try {
          // A shutdown can interrupt the grace period. Retain the old snapshot
          // (orphaned groups) and collect any still-parented new descendants.
          if (!exited) for (const group of descendantGroups(child.pid)) groups.add(group);
        } catch {
          // Even if process-table access fails, still terminate the CLI's own group.
        }
        groups.add(child.pid);
      }
      if (immediate) {
        clearTimeout(killTimer);
        signal("SIGKILL");
        finishStop?.();
        stopping ??= Promise.resolve();
        return;
      }
      signal("SIGTERM");
      stopping = new Promise((resolve) => {
        finishStop = resolve;
        // CLI close must not cancel escalation for its now-orphaned stdio groups.
        killTimer = setTimeout(() => {
          signal("SIGKILL");
          resolve();
        }, 1500);
      });
    };
    const done = new Promise<{ code: number; stdout: string }>((resolve, reject) => {
      let stdout = "";
      let pending = "";
      let bytes = 0;
      let failure: Error | undefined;
      const timer = setTimeout(() => {
        failure = new McpError(504, "Pi MCP command timed out");
        stop();
      }, options.timeoutMs ?? 90_000);
      timer.unref();
      const consume = (chunk: Buffer, output: boolean): void => {
        bytes += chunk.length;
        if (bytes > 4 * 1024 * 1024) {
          failure = new McpError(502, "Pi MCP output exceeded the limit");
          stop();
          return;
        }
        const text = chunk.toString("utf8");
        if (output) stdout += text;
        if (!output || !options.onLine) return;
        pending += text;
        let end: number;
        while ((end = pending.indexOf("\n")) >= 0) {
          const line = pending.slice(0, end).trim();
          pending = pending.slice(end + 1);
          // No child output is logged: authorization URLs and config secrets stay private.
          options.onLine(line);
        }
      };
      child.stdout?.on("data", (chunk: Buffer) => consume(chunk, true));
      child.stderr?.on("data", (chunk: Buffer) => consume(chunk, false));
      child.once("error", () => {
        failure = new McpError(502, "Could not start Pi MCP command");
      });
      child.once("close", (code) => {
        exited = true;
        clearTimeout(timer);
        if (pending) options.onLine?.(pending.trim());
        // Management (including login cancel/expiry) stays owned until escalation ends.
        void (stopping ?? Promise.resolve()).then(() => {
          if (failure) reject(failure);
          else resolve({ code: code ?? 1, stdout });
        });
      });
    });
    const command = { child, done, stop };
    if (notify) this.onStart?.(command);
    return command;
  }
  async run(
    args: string[],
    cwd: string,
    options: { timeoutMs?: number } = {},
  ): Promise<{ code: number; stdout: string }> {
    return this.start(args, cwd, options).done;
  }
}
