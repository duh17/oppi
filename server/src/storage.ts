/**
 * Persistent storage for oppi-server
 *
 * Data directory structure:
 * ~/.config/oppi/
 * ├── config.json        # Server config + auth state
 * ├── session-state.db   # Runtime session state
 * └── workspaces/
 *     └── <workspaceId>.json    # Flat owner layout (single-user mode)
 */

import { dirname } from "node:path";
import { AgentDefinitionStore } from "./agent-definitions.js";
import type { AgentMigrationCatalogs } from "./agent-definition-migration.js";
import type { AgentCapabilityDefaults } from "./agent-capability-defaults-migration.js";
import { iconAssetId } from "./icon-choice.js";
import { AgentScheduleStore } from "./agent-schedules.js";
import { syncProgramStatus } from "./program-status.js";
import { AuthStore, type PairingCodeClaim } from "./storage/auth-store.js";
import {
  DeviceAuthStore,
  type AccessTokenValidation,
  type Challenge,
  type EnrollResult,
  type LocalEnrollResult,
  type PairingTokenConsumption,
  type RefreshResult,
} from "./shared/storage/device-auth.js";
import { ConfigStore, DEFAULT_DATA_DIR } from "./storage/config-store.js";
import type { ConfigValidationResult } from "./storage/config-validation.js";
import type { WorkspaceSessionSummarySnapshot } from "./storage/session-dao.js";
import {
  ICON_ASSET_ORPHAN_GRACE_MS,
  IconAssetStore,
  type IconAssetRecord,
} from "./storage/icon-asset-store.js";
import {
  SessionSqliteStore,
  type HeldInput,
  type RestartResumeEntry,
} from "./storage/session-sqlite-store.js";
import { WorkspaceStore } from "./storage/workspace-store.js";
import { readConfigSetting, type RevisionedEnabled } from "./settings/config-settings.js";
import type {
  CreateWorkspaceRequest,
  DevicePairingInfo,
  DevicePublicKey,
  PairingCodeSlot,
  PairingTokenOrigin,
  PushRegistration,
  ServerConfig,
  Session,
  UpdateWorkspaceRequest,
  Workspace,
} from "./types.js";

export type { ConfigValidationResult };

/** The ledger key of the rewrite that keeps saved Agents as they were when a bare Agent became plain Pi. */
const AGENT_CAPABILITY_DEFAULTS_MIGRATION = "agent_definitions_minimal_defaults";

export class Storage {
  private readonly configStore: ConfigStore;
  private readonly authStore: AuthStore;
  private readonly deviceAuthStore: DeviceAuthStore;
  private readonly sessionStore: SessionSqliteStore;
  private readonly iconAssetStore: IconAssetStore;
  /** The loaded plugins' images: kept like referenced icons (`holdPluginIconAssets`). */
  private pluginIconAssetIds: ReadonlySet<string> = new Set();
  private readonly agentDefinitionStore: AgentDefinitionStore;
  private readonly scheduleStore: AgentScheduleStore;
  private readonly workspaceStore: WorkspaceStore;
  /** Workspace id → name, built on first use and dropped on every workspace write. */
  private workspaceNames: Map<string, string> | undefined;

  /**
   * `migrateWorkspaceFolders` is for the one process that serves this data directory: it gives
   * older workspace records their folder before anything reads them. Other openers (scripts,
   * tests) never migrate; a record that still lacks a folder makes their reads throw.
   */
  constructor(dataDir?: string, options: { migrateWorkspaceFolders?: boolean } = {}) {
    this.configStore = new ConfigStore(dataDir ?? DEFAULT_DATA_DIR);
    this.authStore = new AuthStore(this.configStore);
    this.deviceAuthStore = new DeviceAuthStore(this.configStore);
    this.sessionStore = new SessionSqliteStore(this.configStore.getDataDir());
    this.iconAssetStore = new IconAssetStore(this.configStore.getDataDir());
    this.agentDefinitionStore = new AgentDefinitionStore(
      this.configStore.getDataDir(),
      undefined,
      (assetId) => this.iconAssetStore.kind(assetId),
    );
    this.scheduleStore = new AgentScheduleStore(this.configStore.getDataDir());
    this.workspaceStore = new WorkspaceStore(this.configStore, (assetId) =>
      this.iconAssetStore.kind(assetId),
    );
    // The string-to-object icon change of July 2026, once per data directory.
    this.sessionStore.runMigrationOnceSync("stored_icon_choices_v1", () => {
      this.sessionStore.migrateStoredIconChoices();
      return this.workspaceStore.migrateStoredIconChoices();
    });
    if (options.migrateWorkspaceFolders) {
      this.workspaceStore.migrateMissingHostMounts();
    }
    // Reconcile only after Agent current/version history, workspaces, and
    // immutable session launch snapshots are all available.
    this.cleanupUnreferencedIconAssets(undefined, {
      now: Date.now(),
      graceMs: ICON_ASSET_ORPHAN_GRACE_MS,
    });
  }

  /**
   * Runs `run` once per data directory, recorded in the migration ledger of session-state.db.
   * `run` returns false when it did not finish: that is not recorded, so the next start tries again.
   */
  runMigrationOnceSync(key: string, run: () => boolean): boolean {
    return this.sessionStore.runMigrationOnceSync(key, run);
  }

  /**
   * The one-time Agent v1 → v2 rewrite, over the rows and version history stored now. Runs once
   * per data directory; a row it cannot rewrite stays and refuses to launch by name.
   */
  migrateAgentDefinitions(catalogs: AgentMigrationCatalogs): {
    migrated: number;
    notes: Array<{ id: string; notes: string[] }>;
    backupPath?: string;
  } {
    let result: {
      migrated: number;
      notes: Array<{ id: string; notes: string[] }>;
      backupPath?: string;
    } = { migrated: 0, notes: [] };
    this.runMigrationOnceSync("agent_definitions_v2", () => {
      const { backupPath, ...written } =
        this.agentDefinitionStore.migrateStoredDefinitions(catalogs);
      result = { ...written, backupPath };
      return true;
    });
    return result;
  }

  /**
   * The once-per-data-directory rewrite of `capabilities.core` into `capabilities.tools`, over the
   * rows and version history stored now. `piToolNames` is the live Pi Tools selection resolved
   * against Pi's defaults (`resolvedPiDefaultTools`): an Agent that could not change files gets
   * that selection without the two write tools and the two discovery tools.
   */
  migrateAgentToolSelections(piToolNames: readonly string[]): {
    migrated: number;
    notes: Array<{ id: string; notes: string[] }>;
    backupPath?: string;
  } {
    let result: {
      migrated: number;
      notes: Array<{ id: string; notes: string[] }>;
      backupPath?: string;
    } = { migrated: 0, notes: [] };
    this.runMigrationOnceSync("agent_definitions_pi_tools", () => {
      const { backupPath, ...written } =
        this.agentDefinitionStore.migrateStoredAgentTools(piToolNames);
      result = { ...written, backupPath };
      return true;
    });
    return result;
  }

  /**
   * Once per data directory: writes into every stored Agent what omission gave it before a bare
   * Agent became plain Pi (`agent-capability-defaults-migration.ts`), so none changes.
   */
  get agentCapabilityDefaultsPending(): boolean {
    return !this.sessionStore.hasCompletedMigration(AGENT_CAPABILITY_DEFAULTS_MIGRATION);
  }

  migrateAgentCapabilityDefaults(defaults: AgentCapabilityDefaults): {
    migrated: number;
    notes: Array<{ id: string; notes: string[] }>;
    backupPath?: string;
  } {
    let result: {
      migrated: number;
      notes: Array<{ id: string; notes: string[] }>;
      backupPath?: string;
    } = { migrated: 0, notes: [] };
    this.runMigrationOnceSync(AGENT_CAPABILITY_DEFAULTS_MIGRATION, () => {
      const { backupPath, ...written } =
        this.agentDefinitionStore.migrateStoredCapabilityDefaults(defaults);
      result = { ...written, backupPath };
      return true;
    });
    return result;
  }

  // ─── Config ───

  static getDefaultConfig(dataDir: string = DEFAULT_DATA_DIR): ServerConfig {
    return ConfigStore.getDefaultConfig(dataDir);
  }

  static validateConfig(
    raw: unknown,
    dataDir: string = DEFAULT_DATA_DIR,
    strictUnknown: boolean = true,
  ): ConfigValidationResult {
    return ConfigStore.validateConfig(raw, dataDir, strictUnknown);
  }

  static validateConfigFile(
    configPath: string,
    dataDir: string = dirname(configPath),
    strictUnknown: boolean = true,
  ): ConfigValidationResult {
    return ConfigStore.validateConfigFile(configPath, dataDir, strictUnknown);
  }

  getConfig(): ServerConfig {
    return this.configStore.getConfig();
  }

  describeInvalidTlsConfig(): string | null {
    return this.configStore.describeInvalidTlsConfig();
  }

  getConfigPath(): string {
    return this.configStore.getConfigPath();
  }

  /** Voice settings as saved on disk now; see ConfigStore.readVoiceConfig. */
  readVoiceConfig(): Pick<ServerConfig, "asr" | "tts"> {
    return this.configStore.readVoiceConfig();
  }

  mutateConfig(mutator: (latest: ServerConfig) => Partial<ServerConfig>): ServerConfig {
    return this.configStore.mutate(mutator);
  }

  // ─── Mobile Output Guide settings ───

  getMobileOutputGuideSettings(): RevisionedEnabled {
    return readConfigSetting(this.configStore.getConfig(), "mobileOutputGuide");
  }

  // ─── Pairing / auth / push tokens ───

  hasOwnerToken(): boolean {
    return this.authStore.hasOwnerToken();
  }

  isPaired(): boolean {
    return this.authStore.isPaired();
  }

  getToken(): string | undefined {
    return this.authStore.getToken();
  }

  ensurePaired(): string {
    return this.authStore.ensurePaired();
  }

  rotateToken(): string {
    return this.authStore.rotateToken();
  }

  issuePairingToken(ttlMs?: number, origin?: Omit<PairingTokenOrigin, "ttlMs">): string {
    return this.authStore.issuePairingToken(ttlMs, origin);
  }

  clearPairingToken(): void {
    this.authStore.clearPairingToken();
  }

  setPairingCode(slot: PairingCodeSlot): void {
    this.authStore.setPairingCode(slot);
  }

  clearPairingCode(): boolean {
    return this.authStore.clearPairingCode();
  }

  claimPairingCode(candidate: string): PairingCodeClaim {
    return this.authStore.claimPairingCode(candidate);
  }

  // ─── Device-key auth ───

  enrollViaPairing(
    candidate: string,
    deviceInput: { publicKey: unknown; name?: unknown },
  ): EnrollResult | null {
    return this.deviceAuthStore.enrollViaPairing(candidate, deviceInput);
  }

  consumePairingToken(
    candidate: string,
    admit?: (origin: PairingTokenOrigin, activeDeviceCount: number) => boolean,
    devicePublicKey?: DevicePublicKey,
  ): PairingTokenConsumption {
    return this.deviceAuthStore.consumePairingToken(candidate, admit, devicePublicKey);
  }

  enrollDevice(input: {
    publicKey: DevicePublicKey;
    name: string;
    pairing: DevicePairingInfo;
  }): EnrollResult {
    return this.deviceAuthStore.enrollDevice(input);
  }

  enrollLocalDevice(input: { publicKey: DevicePublicKey; name: string }): LocalEnrollResult {
    return this.deviceAuthStore.enrollLocalDevice(input);
  }

  issueChallenge(deviceId: string): Challenge | null {
    return this.deviceAuthStore.issueChallenge(deviceId);
  }

  refresh(input: { deviceId: string; nonce: string; signature: unknown }): RefreshResult {
    return this.deviceAuthStore.refresh(input);
  }

  validateAccessToken(candidate: string): AccessTokenValidation {
    return this.deviceAuthStore.validateAccessToken(candidate);
  }

  revokeDevice(deviceId: string): { pairingCodeRevoked: boolean } | null {
    return this.deviceAuthStore.revokeDevice(deviceId);
  }

  listDevices(): ReturnType<DeviceAuthStore["listDevices"]> {
    return this.deviceAuthStore.listDevices();
  }

  getOwnerName(): string {
    return this.authStore.getOwnerName();
  }

  getPushRegistrations(): PushRegistration[] {
    return this.authStore.getPushRegistrations();
  }

  setPushRegistration(
    registration: Omit<PushRegistration, "registeredAt">,
  ): PushRegistration | null | false {
    return this.authStore.setPushRegistration(registration);
  }

  removePushRegistration(deviceId: string, sendToken?: string): PushRegistration | null {
    return this.authStore.removePushRegistration(deviceId, sendToken);
  }

  // ─── Sessions ───

  createSession(name?: string, model?: string, options?: { id?: string }): Session {
    return this.sessionStore.createSession(name, model, options);
  }

  /**
   * `Session.workspaceName` is not stored with the session: every session this class hands out
   * or saves gets the current name of its workspace, and none when the workspace is gone.
   * Set in place, like `programStatus` in `saveSession`, so held objects stay current.
   */
  private withWorkspaceName<T extends Session | undefined>(session: T): T {
    if (!session) return session;
    const name = session.workspaceId ? this.workspaceNameOf(session.workspaceId) : undefined;
    if (name === undefined) delete session.workspaceName;
    else session.workspaceName = name;
    return session;
  }

  private withWorkspaceNames(sessions: Session[]): Session[] {
    for (const session of sessions) this.withWorkspaceName(session);
    return sessions;
  }

  private workspaceNameOf(workspaceId: string): string | undefined {
    this.workspaceNames ??= new Map(
      this.workspaceStore.listWorkspaces().map((workspace) => [workspace.id, workspace.name]),
    );
    return this.workspaceNames.get(workspaceId);
  }

  saveSession(session: Session): void {
    // Normalizes stopped and error rows. These lifecycle states have no live run to ask, so
    // program status follows from lifecycle and the stored outcome alone. Deriving it here
    // covers every writer (stop of a disconnected mirror, launch failures) and keeps
    // `working`/`blocked` from outliving the lifecycle. It writes `programStatus` back onto the
    // caller's object, and callers rely on that (the broadcast after a disconnected-mirror stop
    // sends this very object). Live sessions are synced by their runtime before they reach this
    // point. `starting` is excluded on purpose: its row is written before any runtime exists, and
    // storing `working` there would erase the last outcome if the server stops mid-start.
    // Do not add a tenth sync site elsewhere; extend this one.
    if (session.status === "stopped" || session.status === "error") {
      syncProgramStatus({ session });
    }
    this.sessionStore.saveSession(session);
    this.withWorkspaceName(session);
  }

  getSession(sessionId: string): Session | undefined {
    return this.withWorkspaceName(this.sessionStore.getSession(sessionId));
  }

  findSessionByLaunchIdempotencyKey(idempotencyKey: string): Session | undefined {
    return this.withWorkspaceName(
      this.sessionStore.findSessionByLaunchIdempotencyKey(idempotencyKey),
    );
  }

  /** Session bound to a durable store's conversation; an indexed lookup. */
  findSessionByDurableConversation(storeId: string, conversationId: number): Session | undefined {
    return this.withWorkspaceName(
      this.sessionStore.findSessionByDurableConversation(storeId, conversationId),
    );
  }

  /** Sessions bound to a conversation of durable store `storeId`; an indexed lookup. */
  listDurableStoreSessions(storeId: string): Session[] {
    return this.withWorkspaceNames(this.sessionStore.listDurableStoreSessions(storeId));
  }

  /** Whether any session names durable store `storeId`, bound to a conversation yet or not. */
  hasDurableStoreSessions(storeId: string): boolean {
    return this.sessionStore.hasDurableStoreSessions(storeId);
  }

  claimSessionLaunchRecovery(
    session: Session,
    leaseOwner: string,
    nowMs: number,
    leaseTtlMs: number,
  ): Session | undefined {
    return this.withWorkspaceName(
      this.sessionStore.claimSessionLaunchRecovery(session, leaseOwner, nowMs, leaseTtlMs),
    );
  }

  listSessions(): Session[] {
    return this.withWorkspaceNames(this.sessionStore.listSessions());
  }

  /** Sessions launched from `parentSessionId`; an indexed lookup. */
  listChildSessions(parentSessionId: string): Session[] {
    return this.withWorkspaceNames(this.sessionStore.listChildSessions(parentSessionId));
  }

  listAllWorkspaceSessionSnapshots(workspaceId: string, worktreeId?: string): Session[] {
    return this.withWorkspaceNames(
      this.sessionStore.listAllWorkspaceSessionSnapshots(workspaceId, worktreeId),
    );
  }

  listRecentWorkspaceSessionSnapshots(
    workspaceId: string,
    recentDays: number,
    nowMs?: number,
    worktreeId?: string,
  ): Session[] {
    return this.withWorkspaceNames(
      this.sessionStore.listRecentWorkspaceSessionSnapshots(
        workspaceId,
        recentDays,
        nowMs,
        worktreeId,
      ),
    );
  }

  listWorkspaceTimeRangeSessionSnapshots(
    workspaceId: string,
    sinceMs: number,
    untilMs: number,
    worktreeId?: string,
  ): Session[] {
    return this.withWorkspaceNames(
      this.sessionStore.listWorkspaceTimeRangeSessionSnapshots(
        workspaceId,
        sinceMs,
        untilMs,
        worktreeId,
      ),
    );
  }

  listStoppedWorkspaceTimeRangeSessionSnapshots(
    workspaceId: string,
    sinceMs: number,
    untilMs: number,
    worktreeId?: string,
  ): Session[] {
    return this.withWorkspaceNames(
      this.sessionStore.listStoppedWorkspaceTimeRangeSessionSnapshots(
        workspaceId,
        sinceMs,
        untilMs,
        worktreeId,
      ),
    );
  }

  listWorkspaceSessionSummarySnapshots(): WorkspaceSessionSummarySnapshot[] {
    return this.sessionStore.listWorkspaceSessionSummarySnapshots();
  }

  listWorkspaceStoppedActivityTimes(
    workspaceId: string,
    beforeMs: number,
    worktreeId?: string,
  ): number[] {
    return this.sessionStore.listWorkspaceStoppedActivityTimes(workspaceId, beforeMs, worktreeId);
  }

  queueRestartResume(entries: readonly RestartResumeEntry[], recordedAt: number): void {
    this.sessionStore.queueRestartResume(entries, recordedAt);
  }

  listRestartResume(): RestartResumeEntry[] {
    return this.sessionStore.listRestartResume();
  }

  clearRestartResume(sessionId: string): void {
    this.sessionStore.clearRestartResume(sessionId);
  }

  holdInput(input: Omit<HeldInput, "id">): boolean {
    return this.sessionStore.holdInput(input);
  }

  listHeldInputs(sessionId?: string): HeldInput[] {
    return this.sessionStore.listHeldInputs(sessionId);
  }

  deleteHeldInput(id: number): void {
    this.sessionStore.deleteHeldInput(id);
  }

  clearHeldInputs(sessionId: string): number {
    return this.sessionStore.clearHeldInputs(sessionId);
  }

  deleteSession(sessionId: string): boolean {
    const previousAssetId = iconAssetId(this.sessionStore.getSession(sessionId)?.launch?.agentIcon);
    const deleted = this.sessionStore.deleteSession(sessionId);
    if (deleted && previousAssetId) this.cleanupUnreferencedIconAssets(new Set([previousAssetId]));
    return deleted;
  }

  // ─── Workspaces ───

  createWorkspace(req: CreateWorkspaceRequest): Workspace {
    this.workspaceNames = undefined;
    return this.workspaceStore.createWorkspace(req);
  }

  saveWorkspace(workspace: Workspace): void {
    this.workspaceNames = undefined;
    this.workspaceStore.saveWorkspace(workspace);
  }

  getWorkspace(workspaceId: string): Workspace | undefined {
    return this.workspaceStore.getWorkspace(workspaceId);
  }

  listWorkspaces(): Workspace[] {
    return this.workspaceStore.listWorkspaces();
  }

  updateWorkspace(workspaceId: string, updates: UpdateWorkspaceRequest): Workspace | undefined {
    const previousAssetId = iconAssetId(this.workspaceStore.getWorkspace(workspaceId)?.icon);
    this.workspaceNames = undefined;
    const workspace = this.workspaceStore.updateWorkspace(workspaceId, updates);
    if (workspace && previousAssetId) {
      this.cleanupUnreferencedIconAssets(new Set([previousAssetId]));
    }
    return workspace;
  }

  deleteWorkspace(workspaceId: string): boolean {
    const previousAssetId = iconAssetId(this.workspaceStore.getWorkspace(workspaceId)?.icon);
    this.workspaceNames = undefined;
    const deleted = this.workspaceStore.deleteWorkspace(workspaceId);
    if (deleted && previousAssetId) this.cleanupUnreferencedIconAssets(new Set([previousAssetId]));
    return deleted;
  }

  // ─── Agent definitions ───

  getAgentDefinitionStore(): AgentDefinitionStore {
    return this.agentDefinitionStore;
  }

  // ─── Icon assets ───

  getIconAssetStore(): IconAssetStore {
    return this.iconAssetStore;
  }

  putIconAsset(bytes: Buffer): IconAssetRecord {
    // Reclaim only grace-expired abandoned uploads before enforcing the hard
    // quota. Fresh picker drafts retain their full save window.
    this.cleanupUnreferencedIconAssets(undefined, {
      now: Date.now(),
      graceMs: ICON_ASSET_ORPHAN_GRACE_MS,
    });
    return this.iconAssetStore.put(bytes);
  }

  /**
   * Stores the loaded plugins' images and keeps exactly them from cleanup, replacing the set the
   * last call held: an image no loaded plugin ships any more is collected like any unused icon.
   * Throws once every image was tried when one could not be stored (the quota).
   */
  holdPluginIconAssets(images: readonly Buffer[]): void {
    const held = new Set<string>();
    const failures: string[] = [];
    for (const bytes of images) {
      try {
        held.add(this.iconAssetStore.put(bytes, Date.now(), { held: true }).assetId);
      } catch (error) {
        failures.push(error instanceof Error ? error.message : String(error));
      }
    }
    this.pluginIconAssetIds = held;
    if (failures.length > 0) throw new Error(`Plugin images not stored: ${failures.join("; ")}`);
  }

  cleanupUnreferencedIconAssets(
    candidateAssetIds?: ReadonlySet<string>,
    options: { now?: number; graceMs?: number } = {},
  ): string[] {
    const referenced = new Set<string>(this.pluginIconAssetIds);
    const add = (assetId: string | undefined): void => {
      if (assetId) referenced.add(assetId);
    };
    for (const agent of this.agentDefinitionStore.listAgents({ includeArchived: true })) {
      add(iconAssetId(agent.definition.icon));
    }
    for (const version of this.agentDefinitionStore.listAgentVersions()) {
      add(iconAssetId(version.definition.icon));
    }
    for (const workspace of this.workspaceStore.listWorkspaces()) add(iconAssetId(workspace.icon));
    for (const assetId of this.sessionStore.listReferencedIconAssetIds()) add(assetId);

    return this.iconAssetStore.collectUnreferenced(referenced, candidateAssetIds, options)
      .removedAssetIds;
  }

  // ─── Agent schedules ───

  getAgentScheduleStore(): AgentScheduleStore {
    return this.scheduleStore;
  }

  // ─── Helpers ───

  getDataDir(): string {
    return this.configStore.getDataDir();
  }
}
