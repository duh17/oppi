import {
  chmodSync,
  existsSync,
  lstatSync,
  mkdirSync,
  readFileSync,
  readdirSync,
  rmSync,
  rmdirSync,
  writeFileSync,
} from "node:fs";
import { basename, dirname, join } from "node:path";

import { readdirSyncSorted } from "../shared/dir-order.js";
import { generateId } from "../shared/id.js";
import { isRecord } from "../shared/json-shape.js";
import {
  DEFAULT_ICON_CHOICE,
  migrateIconChoice,
  validateIconChoice,
  type IconAssetKind,
} from "../shared/icon-choice.js";
import { createLogger } from "../logger.js";
import { safeErrorMessage } from "../log-utils.js";
import { hostFolderClaimsHome, resolveHostPath } from "../host.js";
import { ensureOwnerOnlyRealDirectory } from "../owner-directory.js";
import type {
  CreateWorkspaceRequest,
  UpdateWorkspaceRequest,
  Workspace,
  WorkspaceSandboxConfig,
  WorkspaceSystemPromptMode,
} from "../types.js";
import {
  EXTENSION_ID,
  MCP_SERVER_NAME,
  parseSandboxConfig,
  validateWorkspaceWrite,
} from "../settings/registry.js";
import {
  defaultHostFolderSlug,
  defaultHostWorkspaceFolder,
  legacySandboxHostMount,
} from "../workspace-folder.js";
import { type AtomicWriteStep, writeFileAtomic } from "./atomic-file.js";
import type { ConfigStore } from "./config-store.js";

const log = createLogger({ base: { component: "workspace_store" } });

export interface WorkspaceStoreOptions {
  /** Deterministic fault seam for startup migration recovery tests. */
  faultInjector?: (phase: AtomicWriteStep) => void;
  /** Test seam: runs after a default folder was found free and before it is created. */
  beforeFolderCreate?: (path: string) => void;
}

function normalizeNameList(values: string[] | null | undefined): string[] | undefined {
  if (!values) {
    return undefined;
  }

  const unique = new Set<string>();
  const normalized: string[] = [];

  for (const value of values) {
    const name = value.trim();
    if (name.length === 0 || unique.has(name)) {
      continue;
    }

    unique.add(name);
    normalized.push(name);
  }

  return normalized;
}

function normalizeTools(tools: string[] | null | undefined): string[] | undefined {
  return normalizeNameList(tools);
}

function normalizeOptionalString(value: unknown): string | undefined {
  return typeof value === "string" ? value : undefined;
}

function normalizeHostMount(value: unknown): string | undefined {
  if (typeof value !== "string") {
    return undefined;
  }

  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}

/** A stored record's sandbox config, read leniently: older Oppi stored whatever it was sent. */
function readSandboxConfig(raw: unknown): WorkspaceSandboxConfig | undefined {
  if (!raw || typeof raw !== "object") {
    return undefined;
  }

  const obj = raw as Record<string, unknown>;
  const result: WorkspaceSandboxConfig = {};

  if (Array.isArray(obj.allowedHosts)) {
    result.allowedHosts = obj.allowedHosts.filter((h): h is string => typeof h === "string");
  }

  if (obj.env && typeof obj.env === "object" && !Array.isArray(obj.env)) {
    const filtered: Record<string, string> = {};
    for (const [key, value] of Object.entries(obj.env as Record<string, unknown>)) {
      if (typeof value === "string") {
        filtered[key] = value;
      }
    }
    if (Object.keys(filtered).length > 0) {
      result.env = filtered;
    }
  }

  if (Array.isArray(obj.mcpServers)) {
    // Pi server names: letters, digits, `_` and `-`.
    const names = obj.mcpServers.filter(
      (name): name is string => typeof name === "string" && MCP_SERVER_NAME.test(name),
    );
    if (names.length > 0) result.mcpServers = [...new Set(names)];
  }

  if (Array.isArray(obj.hostExtensions)) {
    const ids = obj.hostExtensions.filter(
      (id): id is string => typeof id === "string" && EXTENSION_ID.test(id),
    );
    if (ids.length > 0) result.hostExtensions = [...new Set(ids)];
  }

  return Object.keys(result).length > 0 ? result : undefined;
}

/**
 * An update's sandbox config, keeping the saved `hostExtensions` when the sent object has no such
 * key: clients that predate the field replace `sandboxConfig` whole when they edit Allowed Hosts
 * or MCP servers, and must not silently undo the owner's host-extension opt-in. `[]` clears the
 * list, and a `null` config clears everything.
 */
function keepHostExtensions(
  parsed: WorkspaceSandboxConfig | undefined | null,
  sent: unknown,
  saved: WorkspaceSandboxConfig | undefined,
): WorkspaceSandboxConfig | undefined {
  if (parsed === null) return undefined;
  const omitted = typeof sent === "object" && sent !== null && !("hostExtensions" in sent);
  if (!omitted || !saved?.hostExtensions?.length) return parsed;
  return { ...parsed, hostExtensions: saved.hostExtensions };
}

function normalizeSystemPromptMode(_value: unknown): WorkspaceSystemPromptMode {
  // Workspace prompts are append-only in Oppi. Older persisted "replace"
  // values are accepted on read/write and normalized back to append.
  return "append";
}

export class WorkspaceStore {
  constructor(
    private readonly configStore: ConfigStore,
    private readonly iconAssetKind?: (assetId: string) => IconAssetKind | undefined,
    private readonly options: WorkspaceStoreOptions = {},
  ) {}

  private getWorkspacePath(workspaceId: string): string {
    return join(this.configStore.getWorkspacesDir(), `${workspaceId}.json`);
  }

  createWorkspace(req: CreateWorkspaceRequest): Workspace {
    validateWorkspaceWrite(req, "create");
    const id = generateId(8);
    const now = Date.now();
    const runtime = req.runtime ?? "host";
    assertHostFolderDoesNotClaimHome(normalizeHostMount(req.hostMount));
    const folder = this.chooseHostMount(req.hostMount, { id, name: req.name, runtime });

    const workspace: Workspace = {
      id,
      name: req.name,
      description: normalizeOptionalString(req.description),
      icon: this.validateWorkspaceIcon(req.icon),
      systemPrompt: normalizeOptionalString(req.systemPrompt),
      systemPromptMode: normalizeSystemPromptMode(req.systemPromptMode),
      hostMount: folder.hostMount,
      tools: normalizeTools(req.tools),
      gitStatusEnabled: req.gitStatusEnabled,
      runtime,
      sandboxConfig:
        req.sandboxConfig === undefined
          ? undefined
          : (parseSandboxConfig(req.sandboxConfig, "create") ?? undefined),
      createdAt: now,
      updatedAt: now,
    };

    try {
      return this.saveWorkspace(workspace);
    } catch (error) {
      folder.undo?.();
      throw error;
    }
  }

  saveWorkspace(workspace: Workspace): Workspace {
    const sanitized = this.sanitizeWorkspace(workspace);
    this.writeWorkspaceFile(sanitized);
    return sanitized;
  }

  private writeWorkspaceFile(workspace: Workspace): void {
    const path = this.getWorkspacePath(workspace.id);
    const dir = dirname(path);

    if (!existsSync(dir)) {
      mkdirSync(dir, { recursive: true, mode: 0o700 });
    }

    writeFileSync(path, JSON.stringify(workspace, null, 2), { mode: 0o600 });
  }

  /** Normalizes a stored record. Every stored record has its folder and runtime by now. */
  private sanitizeWorkspace(raw: Workspace | Record<string, unknown>): Workspace {
    const id = typeof raw.id === "string" ? raw.id : "unknown";
    const hostMount = normalizeHostMount(raw.hostMount);
    if (!hostMount) {
      throw new Error(
        `Workspace ${id} has no folder yet: start the Oppi server once to migrate it`,
      );
    }

    return {
      id,
      name: typeof raw.name === "string" ? raw.name : "",
      description: normalizeOptionalString(raw.description),
      icon: migrateIconChoice(raw.icon),
      systemPrompt: normalizeOptionalString(raw.systemPrompt),
      systemPromptMode: normalizeSystemPromptMode(raw.systemPromptMode),
      hostMount,
      tools: normalizeTools(raw.tools as string[] | undefined),
      gitStatusEnabled:
        typeof raw.gitStatusEnabled === "boolean" ? raw.gitStatusEnabled : undefined,
      runtime: raw.runtime === "sandbox" ? "sandbox" : "host",
      sandboxConfig: readSandboxConfig(raw.sandboxConfig),
      createdAt: typeof raw.createdAt === "number" ? raw.createdAt : Date.now(),
      updatedAt: typeof raw.updatedAt === "number" ? raw.updatedAt : Date.now(),
    };
  }

  /**
   * The folder to store for a create or update: the owner's choice, else Oppi's default
   * (`~/sandbox/<slug>` for a sandbox, `<dataDir>/workspaces/<slug>` for host — both created
   * here). Never `~` itself: longest-prefix cwd matching would let such a workspace claim every
   * session under home.
   *
   * A default folder is only ever one this call created: the mkdir is exclusive, and a path
   * that exists (a leftover, a planted symlink or directory, a race) is taken, never adopted.
   * The one exception is the folder `current` already stores for this workspace, which is reused
   * after an `lstat` that refuses a symlink. So a deleted workspace's leftover folder is never
   * handed to the next same-named workspace and two records never share a directory. `undo`
   * removes a folder this call created if the write that stores it fails.
   */
  private chooseHostMount(
    requested: unknown,
    workspace: Pick<Workspace, "id" | "name" | "runtime">,
    current?: string,
  ): { hostMount: string; undo?: () => void } {
    const chosen = normalizeHostMount(requested);
    if (chosen) {
      return { hostMount: chosen };
    }

    const isSandbox = workspace.runtime === "sandbox";
    const parentDir = isSandbox
      ? resolveHostPath("~/sandbox")
      : this.configStore.getWorkspacesDir();
    mkdirSync(parentDir, { recursive: true, mode: 0o700 });
    const owned = this.ownedHostFolders(workspace.id);
    const own = current ? resolveHostPath(current) : undefined;
    let created = false;
    const claimedPath = defaultHostWorkspaceFolder(parentDir, workspace, (path) => {
      if (owned.has(path)) return false;
      if (path === own && pathEntryExists(path)) {
        ensureOwnerOnlyRealDirectory(path, `Workspace folder is not a real directory: ${path}`);
        return true;
      }
      if (path !== own && pathEntryExists(path)) return false;
      this.options.beforeFolderCreate?.(path);
      try {
        mkdirSync(path, { mode: 0o700 });
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code === "EEXIST") return false;
        throw error;
      }
      created = true;
      return true;
    });
    const hostMount = isSandbox ? `~/sandbox/${basename(claimedPath)}` : claimedPath;
    return {
      hostMount,
      undo: created
        ? () => {
            try {
              rmdirSync(claimedPath);
            } catch {
              // Not empty or already gone: nothing of ours to remove.
            }
          }
        : undefined,
    };
  }

  /** Resolved folders other workspaces already store. */
  private ownedHostFolders(exceptWorkspaceId: string): Set<string> {
    const owned = new Set<string>();
    for (const { raw } of this.readWorkspaceRecords()) {
      const hostMount = normalizeHostMount(raw.hostMount);
      if (hostMount && raw.id !== exceptWorkspaceId) {
        owned.add(resolveHostPath(hostMount));
      }
    }
    return owned;
  }

  /**
   * The folder old builds created on demand for an empty sandbox workspace
   * (`~/sandbox/<untruncated slug>`), when it is a real directory owned by this user that no
   * other record stores. A symlink, a file or another workspace's folder is never adopted.
   */
  private adoptLegacySandboxFolder(workspace: Pick<Workspace, "id" | "name">): string | undefined {
    const hostMount = legacySandboxHostMount(workspace);
    const path = resolveHostPath(hostMount);
    if (this.ownedHostFolders(workspace.id).has(path)) return undefined;
    try {
      const stat = lstatSync(path);
      if (stat.isSymbolicLink() || !stat.isDirectory()) return undefined;
      const uid = process.getuid?.();
      if (uid === undefined || stat.uid !== uid) return undefined;
      return hostMount;
    } catch {
      return undefined;
    }
  }

  /**
   * Readable workspace records. A record is a JSON object whose non-empty string `id` matches
   * its `<id>.json` filename (the name `getWorkspacePath` gives it); anything else is never read
   * as a workspace and never written. Unreadable or malformed files are passed to `onSkipped`.
   */
  private readWorkspaceRecords(
    onSkipped?: (path: string, reason: string, error?: unknown) => void,
  ): Array<{ path: string; raw: Record<string, unknown> }> {
    const dir = this.configStore.getWorkspacesDir();
    if (!existsSync(dir)) {
      return [];
    }
    const records: Array<{ path: string; raw: Record<string, unknown> }> = [];
    // File order breaks `listWorkspaces` ties between records created in the same millisecond.
    for (const file of readdirSyncSorted(dir)) {
      if (!file.endsWith(".json")) {
        continue;
      }
      const path = join(dir, file);
      let parsed: unknown;
      try {
        parsed = JSON.parse(readFileSync(path, "utf-8"));
      } catch (error) {
        onSkipped?.(path, "parse_failed", error);
        continue;
      }
      if (!isStoredWorkspaceRecord(parsed, file)) {
        onSkipped?.(path, "invalid_workspace_shape");
        continue;
      }
      records.push({ path, raw: parsed });
    }
    return records;
  }

  private readWorkspaceRecord(workspaceId: string): Record<string, unknown> | undefined {
    const path = this.getWorkspacePath(workspaceId);
    try {
      const parsed: unknown = JSON.parse(readFileSync(path, "utf-8"));
      return isStoredWorkspaceRecord(parsed, basename(path)) ? parsed : undefined;
    } catch {
      return undefined;
    }
  }

  /**
   * Gives older records a folder (and `runtime`, "host" when missing). Only the server process
   * calls this, once at startup before it serves, so nothing else is writing these records.
   * Oldest record first (createdAt, then id), so same-named workspaces always split the same way;
   * each record is re-read as it is written; the first failure stops the routine, so no sibling
   * is assigned after a failed one and the plain slug can never go to a younger workspace.
   * `getWorkspace` and `listWorkspaces` never migrate: a record still lacking a folder makes
   * them throw, so an out-of-server reader cannot silently drop or rewrite it.
   */
  migrateMissingHostMounts(): void {
    const records = this.readWorkspaceRecords();
    const pending = records
      .filter(({ raw }) => needsHostMountFill(raw))
      .sort(
        (a, b) =>
          Number(a.raw.createdAt ?? 0) - Number(b.raw.createdAt ?? 0) ||
          String(a.raw.id).localeCompare(String(b.raw.id)),
      );
    for (const { path } of pending) {
      try {
        this.fillMissingFields(path);
      } catch (error) {
        throw new Error(
          `Workspace host-folder migration failed for ${path}: ${safeErrorMessage(error)}`,
          { cause: error },
        );
      }
    }
    for (const { path, raw } of records) {
      try {
        this.ensureDefaultSandboxFolder(raw);
      } catch (error) {
        // Best-effort repair: one folder that cannot be made must never stop the server.
        log.error("workspace_store.sandbox_folder_migration.failed", {
          workspaceFilePath: path,
          error: safeErrorMessage(error),
        });
      }
    }
  }

  /** True when a sandbox record stores one of the default `~/sandbox/...` folder forms. */
  private isDefaultSandboxHostMount(
    hostMount: string,
    workspace: Pick<Workspace, "id" | "name">,
  ): boolean {
    const stored = resolveHostPath(hostMount);
    const slug = defaultHostFolderSlug(workspace);
    return [
      legacySandboxHostMount(workspace),
      `~/sandbox/${slug}`,
      `~/sandbox/${slug}-${workspace.id}`,
    ].some((candidate) => resolveHostPath(candidate) === stored);
  }

  /**
   * Startup repair for empty sandbox workspaces created on builds that stored a default folder
   * but never made it: create the missing default folder owner-only, one level under ~/sandbox.
   * The parent is made the same way the create path makes it (following a user symlink and never
   * changing an existing parent's mode); only the leaf is created exclusively and checked, and
   * only a leaf created here gets 0700.
   */
  private ensureDefaultSandboxFolder(raw: Record<string, unknown>): void {
    if (raw.runtime !== "sandbox") return;
    const hostMount = normalizeHostMount(raw.hostMount);
    if (!hostMount) return;
    const workspace = {
      id: String(raw.id),
      name: typeof raw.name === "string" ? raw.name : "",
    };
    if (!this.isDefaultSandboxHostMount(hostMount, workspace)) return;
    const folder = resolveHostPath(hostMount);
    const parent = resolveHostPath("~/sandbox");
    mkdirSync(parent, { recursive: true, mode: 0o700 });
    let created = false;
    try {
      mkdirSync(folder, { mode: 0o700 });
      created = true;
    } catch (error) {
      if ((error as NodeJS.ErrnoException | undefined)?.code !== "EEXIST") throw error;
    }
    const stat = lstatSync(folder);
    if (stat.isSymbolicLink() || !stat.isDirectory()) {
      throw new Error(`Workspace folder is not a real directory: ${folder}`);
    }
    if (created) chmodSync(folder, 0o700);
  }

  private fillMissingFields(path: string): void {
    let undo: (() => void) | undefined;
    try {
      replaceWorkspaceMigrationFile(
        path,
        (original) => {
          // Decided from the bytes about to be replaced, not from an earlier read.
          const parsed: unknown = JSON.parse(original.toString("utf-8"));
          if (!isStoredWorkspaceRecord(parsed, basename(path)) || !needsHostMountFill(parsed)) {
            return undefined;
          }
          const runtime = isRuntimeMode(parsed.runtime) ? parsed.runtime : "host";
          const workspace = {
            id: String(parsed.id),
            name: typeof parsed.name === "string" ? parsed.name : "",
            runtime,
          };
          const filled: Record<string, unknown> = { runtime };
          if (!normalizeHostMount(parsed.hostMount)) {
            const legacy =
              runtime === "sandbox" ? this.adoptLegacySandboxFolder(workspace) : undefined;
            if (legacy) {
              filled.hostMount = legacy;
            } else {
              const folder = this.chooseHostMount(undefined, workspace);
              undo = folder.undo;
              filled.hostMount = folder.hostMount;
            }
          }
          return Buffer.from(JSON.stringify({ ...parsed, ...filled }, null, 2));
        },
        this.options.faultInjector,
        "host-folder",
      );
    } catch (error) {
      undo?.();
      throw error;
    }
  }

  getWorkspace(workspaceId: string): Workspace | undefined {
    const raw = this.readWorkspaceRecord(workspaceId);
    return raw ? this.sanitizeWorkspace(raw) : undefined;
  }

  listWorkspaces(): Workspace[] {
    const records = this.readWorkspaceRecords((path, reason, error) => {
      log.error("workspace_store.workspace_file_parse.failed", {
        workspaceFilePath: path,
        reason,
        ...(error === undefined ? {} : { error: safeErrorMessage(error) }),
      });
    });
    return records
      .map(({ raw }) => this.sanitizeWorkspace(raw))
      .sort((a, b) => a.createdAt - b.createdAt);
  }

  updateWorkspace(workspaceId: string, updates: UpdateWorkspaceRequest): Workspace | undefined {
    validateWorkspaceWrite(updates, "update");
    const workspace = this.getWorkspace(workspaceId);
    if (!workspace) {
      return undefined;
    }
    const previousRuntime = workspace.runtime;

    if (updates.name !== undefined) workspace.name = updates.name;
    if (updates.description !== undefined)
      workspace.description = normalizeOptionalString(updates.description);
    if (updates.icon !== undefined) workspace.icon = this.validateWorkspaceIcon(updates.icon);
    if (updates.systemPrompt !== undefined)
      workspace.systemPrompt = normalizeOptionalString(updates.systemPrompt);
    if (updates.systemPromptMode !== undefined)
      workspace.systemPromptMode = normalizeSystemPromptMode(updates.systemPromptMode);
    if (updates.tools !== undefined) workspace.tools = normalizeTools(updates.tools);
    if (updates.gitStatusEnabled !== undefined)
      workspace.gitStatusEnabled = updates.gitStatusEnabled;
    if (updates.runtime !== undefined) workspace.runtime = updates.runtime;
    // Last, so clearing the folder picks the default for the runtime and name just applied.
    let undo: (() => void) | undefined;
    if (updates.hostMount !== undefined) {
      const folder = this.chooseHostMount(updates.hostMount, workspace, workspace.hostMount);
      workspace.hostMount = folder.hostMount;
      undo = folder.undo;
    }
    if (updates.sandboxConfig !== undefined)
      workspace.sandboxConfig = keepHostExtensions(
        parseSandboxConfig(updates.sandboxConfig, "update"),
        updates.sandboxConfig,
        workspace.sandboxConfig,
      );

    workspace.updatedAt = Date.now();

    try {
      // Judge the folder that will be saved, when this update sets it or switches runtime. An
      // unrelated edit of a record an older Oppi stored at home is not blocked.
      if (updates.hostMount !== undefined || workspace.runtime !== previousRuntime) {
        assertHostFolderDoesNotClaimHome(workspace.hostMount);
      }
      return this.saveWorkspace(workspace);
    } catch (error) {
      undo?.();
      throw error;
    }
  }

  private validateWorkspaceIcon(value: unknown): Workspace["icon"] {
    if (value === undefined) return DEFAULT_ICON_CHOICE;
    return validateIconChoice(value, { assetKind: this.iconAssetKind });
  }

  /** Rewrites historical icon values in workspace files. False when a file could not be rewritten. */
  migrateStoredIconChoices(): boolean {
    const dir = this.configStore.getWorkspacesDir();
    if (!existsSync(dir)) return true;
    let complete = true;
    for (const file of readdirSync(dir)) {
      if (!file.endsWith(".json")) continue;
      const path = join(dir, file);
      try {
        const raw = JSON.parse(readFileSync(path, "utf8")) as unknown;
        if (!isStoredWorkspaceRecord(raw, file)) {
          log.error("workspace_store.icon_migration.invalid_workspace_shape", {
            workspaceFilePath: path,
            topLevelType: workspaceTopLevelType(raw),
          });
          continue;
        }
        const migratedIcon = migrateIconChoice(raw.icon);
        if (JSON.stringify(raw.icon) === JSON.stringify(migratedIcon)) continue;
        replaceWorkspaceMigrationFile(
          path,
          () => Buffer.from(JSON.stringify({ ...raw, icon: migratedIcon }, null, 2)),
          this.options.faultInjector,
          "icon",
        );
      } catch (err: unknown) {
        complete = false;
        log.error("workspace_store.icon_migration.failed", {
          workspaceFilePath: path,
          error: safeErrorMessage(err),
        });
      }
    }
    return complete;
  }

  deleteWorkspace(workspaceId: string): boolean {
    const path = this.getWorkspacePath(workspaceId);
    if (!existsSync(path)) {
      return false;
    }

    rmSync(path);
    return true;
  }
}

function isRuntimeMode(value: unknown): value is Workspace["runtime"] {
  return value === "host" || value === "sandbox";
}

/**
 * A workspace rooted at home, or above it, would claim every terminal and imported session under
 * home through longest-prefix cwd matching. That matching ignores runtime, so sandbox workspaces
 * follow the same rule.
 */
function assertHostFolderDoesNotClaimHome(hostMount: string | undefined): void {
  if (hostMount && hostFolderClaimsHome(hostMount)) {
    throw new Error(
      `Host working directory cannot be your home folder or a folder above it (${resolveHostPath(hostMount)}): it would claim every session under home. Choose a project folder, or clear Host Working Directory to let Oppi create one.`,
    );
  }
}

function needsHostMountFill(raw: Record<string, unknown>): boolean {
  return !normalizeHostMount(raw.hostMount) || !isRuntimeMode(raw.runtime);
}

/** A stored record is a JSON object whose non-empty string id matches its `<id>.json` name. */
function isStoredWorkspaceRecord(
  value: unknown,
  file: string,
): value is Record<string, unknown> & { id: string } {
  return (
    isRecord(value) &&
    typeof value.id === "string" &&
    value.id.length > 0 &&
    file === `${value.id}.json`
  );
}

/** True for anything at the path, including a symlink (dangling or not). */
function pathEntryExists(path: string): boolean {
  try {
    lstatSync(path);
    return true;
  } catch {
    return false;
  }
}

function workspaceTopLevelType(value: unknown): string {
  if (value === null) return "null";
  if (Array.isArray(value)) return "array";
  return typeof value;
}

/**
 * Atomically replaces a record with the bytes `build` makes from what is on disk right now;
 * `build` returning undefined leaves the record untouched. `label` names the migration in a
 * failed-rollback error.
 */
function replaceWorkspaceMigrationFile(
  path: string,
  build: (original: Buffer) => Buffer | undefined,
  faultInjector: ((phase: AtomicWriteStep) => void) | undefined,
  label: string,
): void {
  const original = readFileSync(path);
  const bytes = build(original);
  if (!bytes) return;
  let renamed = false;

  try {
    // Durable: a migration that a crash half-applies must leave the old record or the new one.
    writeFileAtomic(path, bytes, {
      durable: true,
      onStep: (step) => {
        renamed ||= step === "after_rename";
        faultInjector?.(step);
      },
    });
  } catch (error) {
    if (renamed) {
      try {
        // Durable: the rollback has to outlast the crash the migration was recovering from.
        writeFileAtomic(path, original, { durable: true });
      } catch (rollbackError) {
        throw new AggregateError(
          [error, rollbackError],
          `Workspace ${label} migration failed and its original could not be restored`,
          { cause: rollbackError },
        );
      }
    }
    throw error;
  }
}
