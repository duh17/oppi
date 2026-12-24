import { createHash } from "node:crypto";
import { existsSync, mkdirSync } from "node:fs";
import { join, resolve } from "node:path";

import { validateCronExpression, validateScheduleTimeZone } from "./agent-schedule-cron.js";
import type { ThinkingLevel } from "./agent-launch-service.js";
import { generateId } from "./shared/id.js";
import { openDatabase, type SqliteDatabase } from "./sqlite-compat.js";
import { runSessionStateDeadSchemaCleanup } from "./storage/session-state-cleanup-migration.js";
import { isThinkingLevel } from "./shared/thinking-levels.js";
import { isRecord } from "./shared/json-shape.js";
import type { SessionEngine } from "./types.js";

export const SCHEDULE_IDEMPOTENCY_CONFLICT_CODE = "SCHEDULE_IDEMPOTENCY_CONFLICT";
export const SCHEDULE_VERSION_CONFLICT_CODE = "SCHEDULE_VERSION_CONFLICT";

/** A create key that already created a Schedule from a different definition. */
export class ScheduleIdempotencyConflictError extends Error {
  readonly code = SCHEDULE_IDEMPOTENCY_CONFLICT_CODE;

  constructor(readonly scheduleId: string) {
    super(`Idempotency key already created Schedule ${scheduleId} from a different definition`);
    this.name = "ScheduleIdempotencyConflictError";
  }
}

/** An update conditioned on a version the Schedule no longer has. */
export class ScheduleVersionConflictError extends Error {
  readonly code = SCHEDULE_VERSION_CONFLICT_CODE;

  constructor(
    readonly expectedVersion: number,
    readonly currentVersion: number,
  ) {
    super(`Schedule version conflict: expected ${expectedVersion}, current ${currentVersion}`);
    this.name = "ScheduleVersionConflictError";
  }
}

export type AgentScheduleStatus = "active" | "paused" | "archived";

/** The one due slot of an `at` trigger. */
export function atSlotKey(at: number): string {
  return `at:${at}`;
}
export type AgentScheduleRunStatus = "pending" | "claimed" | "running" | "completed" | "failed";
export type AgentScheduleRunKind = "due" | "manual";

export type AgentScheduleTrigger =
  | { type: "at"; at: number; timeZone: string }
  | { type: "every"; intervalMs: number; timeZone: string }
  | { type: "cron"; expression: string; timeZone: string };

export type AgentScheduleAction =
  | {
      type: "new_session";
      workspaceId: string;
      prompt: string;
      agentId?: string;
      model?: string;
      thinkingLevel?: ThinkingLevel;
      worktreeId?: string;
      name?: string;
      /** The engine each run starts on; omitted is the server's default (`defaultSessionEngine`). */
      engine?: SessionEngine;
    }
  | {
      type: "existing_session";
      workspaceId: string;
      sessionId: string;
      prompt: string;
      streamingBehavior?: "steer" | "followUp";
    };

export type AgentScheduleActionPatch = {
  type?: AgentScheduleAction["type"];
  workspaceId?: string;
  prompt?: string;
  agentId?: string | null;
  model?: string | null;
  thinkingLevel?: ThinkingLevel | null;
  worktreeId?: string | null;
  name?: string | null;
  engine?: SessionEngine | null;
  sessionId?: string;
  streamingBehavior?: "steer" | "followUp" | null;
};

export interface AgentSchedule {
  id: string;
  name: string;
  status: AgentScheduleStatus;
  trigger: AgentScheduleTrigger;
  action: AgentScheduleAction;
  /**
   * The definition's version, bumped only when the definition changes (like an Agent's).
   * A PATCH may condition on it; pausing, resuming, archiving, and restoring leave it
   * alone, so they never conflict an editor that is open.
   */
  version: number;
  createdAt: number;
  updatedAt: number;
  archivedAt?: number;
}

export interface AgentScheduleRun {
  id: string;
  scheduleId: string;
  kind: AgentScheduleRunKind;
  slotKey: string;
  idempotencyKey: string;
  status: AgentScheduleRunStatus;
  actionSnapshot: AgentScheduleAction;
  createdAt: number;
  updatedAt: number;
  claimedAt?: number;
  leaseOwner?: string;
  leaseExpiresAt?: number;
  startedAt?: number;
  completedAt?: number;
  error?: string;
  result?: unknown;
}

export interface AgentScheduleActionSummary {
  type: AgentScheduleAction["type"];
  workspaceId: string;
  sessionId?: string;
  agentId?: string;
  promptChars: number;
}

export interface AgentScheduleSummary {
  id: string;
  name: string;
  status: AgentScheduleStatus;
  trigger: AgentScheduleTrigger;
  action: AgentScheduleActionSummary;
  version: number;
  createdAt: number;
  updatedAt: number;
  archivedAt?: number;
}

export interface AgentScheduleRunSummary {
  id: string;
  scheduleId: string;
  kind: AgentScheduleRunKind;
  slotKey: string;
  idempotencyKey: string;
  status: AgentScheduleRunStatus;
  action: AgentScheduleActionSummary;
  createdAt: number;
  updatedAt: number;
  claimedAt?: number;
  leaseOwner?: string;
  leaseExpiresAt?: number;
  startedAt?: number;
  completedAt?: number;
  sessionId?: string;
  promptDispatch?: "delivered" | "not_sent";
  error?: string;
  /** With `failed`: left out on purpose (`ScheduleCalendarRun.skipped`). */
  skipped?: true;
}

export interface CreateAgentScheduleRequest {
  name: string;
  trigger: AgentScheduleTrigger;
  action: AgentScheduleAction;
}

export interface AgentScheduleClaimOptions {
  now: number;
  ownerId: string;
  leaseMs: number;
  limit: number;
  runIds?: readonly string[];
  kinds?: readonly AgentScheduleRunKind[];
}

export interface AgentScheduleListRunOptions {
  limit?: number;
  order?: "asc" | "desc";
}

export interface NewSessionDispatchInput {
  run: AgentScheduleRun;
  schedule: AgentSchedule;
  action: Extract<AgentScheduleAction, { type: "new_session" }>;
}

export interface ExistingSessionDispatchInput {
  run: AgentScheduleRun;
  schedule: AgentSchedule;
  action: Extract<AgentScheduleAction, { type: "existing_session" }>;
}

export interface AgentScheduleDispatchHooks {
  /** This hook is the integration point for AgentLaunchService without importing launch flow code here. */
  launchNewSession(input: NewSessionDispatchInput): Promise<unknown>;
  /** Existing-session input must use run.idempotencyKey as the request/client idempotency key. */
  sendExistingSessionInput(input: ExistingSessionDispatchInput): Promise<unknown>;
}

export interface AgentScheduleDispatchOptions {
  leaseOwner: string;
  now?: number;
}

interface ScheduleRow {
  id: string;
  name: string;
  status: AgentScheduleStatus;
  trigger_json: string;
  action_json: string;
  version: number;
  created_at: number;
  updated_at: number;
  archived_at: number | null;
}

interface RunRow {
  id: string;
  schedule_id: string;
  kind: AgentScheduleRunKind;
  slot_key: string;
  idempotency_key: string;
  status: AgentScheduleRunStatus;
  action_snapshot_json: string;
  created_at: number;
  updated_at: number;
  claimed_at: number | null;
  lease_owner: string | null;
  lease_expires_at: number | null;
  started_at: number | null;
  completed_at: number | null;
  error: string | null;
  result_json: string | null;
}

export class AgentScheduleStore {
  private readonly db: SqliteDatabase;

  constructor(dataDir: string, dbPath?: string) {
    if (!existsSync(dataDir)) {
      mkdirSync(dataDir, { recursive: true, mode: 0o700 });
    }
    const resolvedDataDir = resolve(dataDir);
    const resolvedDbPath = resolve(dbPath ?? join(dataDir, "session-state.db"));
    this.db = openDatabase(resolvedDbPath, { wal: true, mode: 0o600, timedAs: "session_state" });
    this.ensureSchema();
    runSessionStateDeadSchemaCleanup(this.db, resolvedDataDir);
  }

  close(): void {
    this.db.close();
  }

  /**
   * Create once per key, like `AgentDefinitionStore.createAgentOnce`: the key row commits with the
   * Schedule, a replay returns the Schedule the key already created (as it is now) and creates
   * nothing, and the same key with another definition is a conflict.
   */
  createScheduleOnce(
    input: unknown,
    idempotencyKey: string,
    now = Date.now(),
  ): { schedule: AgentSchedule; replayed: boolean } {
    const request = validateCreateAgentScheduleRequest(input);
    const fingerprint = createHash("sha256").update(JSON.stringify(request)).digest("hex");
    const existing = this.db
      .prepare(
        "SELECT schedule_id, fingerprint FROM agent_schedule_create_requests WHERE idempotency_key = ?",
      )
      .get(idempotencyKey) as { schedule_id: string; fingerprint: string } | undefined;
    if (existing) {
      const schedule = this.getSchedule(existing.schedule_id);
      if (!schedule)
        throw new Error(`Schedule ${existing.schedule_id} for this idempotency key is missing`);
      if (existing.fingerprint !== fingerprint)
        throw new ScheduleIdempotencyConflictError(schedule.id);
      return { schedule, replayed: true };
    }
    return {
      schedule: this.createSchedule(input, now, (id) => {
        this.db
          .prepare(
            `INSERT INTO agent_schedule_create_requests (idempotency_key, schedule_id, fingerprint)
             VALUES (?, ?, ?)`,
          )
          .run(idempotencyKey, id, fingerprint);
      }),
      replayed: false,
    };
  }

  createSchedule(
    input: unknown,
    now = Date.now(),
    /** Runs inside the creating transaction. */
    onCreated?: (scheduleId: string) => void,
  ): AgentSchedule {
    const request = validateCreateAgentScheduleRequest(input);
    const schedule: AgentSchedule = {
      id: generateId(8),
      name: validateName(request.name),
      status: "active",
      trigger: validateTrigger(request.trigger),
      action: validateAction(request.action),
      version: 0,
      createdAt: now,
      updatedAt: now,
    };
    this.db.transaction(() => {
      this.db
        .prepare(
          `INSERT INTO agent_schedules (id, name, status, trigger_json, action_json, version, created_at, updated_at)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
        )
        .run(
          schedule.id,
          schedule.name,
          schedule.status,
          JSON.stringify(schedule.trigger),
          JSON.stringify(schedule.action),
          schedule.version,
          schedule.createdAt,
          schedule.updatedAt,
        );
      onCreated?.(schedule.id);
    })();
    return schedule;
  }

  /**
   * Writes an update and bumps the version. `expectedVersion` makes it a compare-and-swap:
   * a version the Schedule no longer has throws `ScheduleVersionConflictError` and writes
   * nothing, so two editors cannot silently overwrite each other.
   */
  updateSchedule(
    scheduleId: string,
    input: unknown,
    now = Date.now(),
    expectedVersion?: number,
  ): AgentSchedule | undefined {
    const current = this.getSchedule(scheduleId);
    if (!current || current.status === "archived") return undefined;
    if (expectedVersion !== undefined && current.version !== expectedVersion) {
      throw new ScheduleVersionConflictError(expectedVersion, current.version);
    }
    const updates = validateAgentScheduleUpdate(input);

    const next: AgentSchedule = {
      ...current,
      ...(updates.name !== undefined ? { name: validateName(updates.name) } : {}),
      ...(updates.trigger !== undefined ? { trigger: validateTrigger(updates.trigger) } : {}),
      ...(updates.action !== undefined ? { action: validateActionShape(updates.action) } : {}),
      updatedAt: now,
    };
    const result = this.db
      .prepare(
        `UPDATE agent_schedules
         SET name = ?, trigger_json = ?, action_json = ?, version = version + 1, updated_at = ?
         WHERE id = ? AND status <> 'archived' AND version = ?`,
      )
      .run(
        next.name,
        JSON.stringify(next.trigger),
        JSON.stringify(next.action),
        now,
        scheduleId,
        current.version,
      ) as { changes?: number };
    if (result.changes !== 1) {
      const latest = this.getSchedule(scheduleId);
      if (!latest || latest.status === "archived") return undefined;
      // Another writer bumped it between the read and the write.
      throw new ScheduleVersionConflictError(expectedVersion ?? current.version, latest.version);
    }
    return this.getSchedule(scheduleId);
  }

  pauseSchedule(scheduleId: string, now = Date.now()): AgentSchedule | undefined {
    return this.setScheduleStatus(scheduleId, "paused", now);
  }

  resumeSchedule(scheduleId: string, now = Date.now()): AgentSchedule | undefined {
    return this.setScheduleStatus(scheduleId, "active", now);
  }

  archiveSchedule(scheduleId: string, now = Date.now()): AgentSchedule | undefined {
    const current = this.getSchedule(scheduleId);
    if (!current) return undefined;
    this.db
      .prepare(
        `UPDATE agent_schedules
         SET status = 'archived', updated_at = ?, archived_at = ?
         WHERE id = ?`,
      )
      .run(now, now, scheduleId);
    return this.getSchedule(scheduleId);
  }

  restoreSchedule(scheduleId: string, now = Date.now()): AgentSchedule | undefined {
    this.db
      .prepare(
        `UPDATE agent_schedules
         SET status = 'active', updated_at = ?, archived_at = NULL
         WHERE id = ? AND status = 'archived'`,
      )
      .run(now, scheduleId);
    return this.getSchedule(scheduleId);
  }

  getSchedule(scheduleId: string): AgentSchedule | undefined {
    const row = this.db.prepare("SELECT * FROM agent_schedules WHERE id = ?").get(scheduleId) as
      ScheduleRow | undefined;
    return row ? scheduleFromRow(row) : undefined;
  }

  listSchedules(): AgentSchedule[] {
    return (
      this.db
        .prepare("SELECT * FROM agent_schedules ORDER BY created_at, id")
        .all() as ScheduleRow[]
    ).map(scheduleFromRow);
  }

  listScheduleSummaries(): AgentScheduleSummary[] {
    return this.listSchedules().map(scheduleSummary);
  }

  getScheduleSummary(scheduleId: string): AgentScheduleSummary | undefined {
    const schedule = this.getSchedule(scheduleId);
    return schedule ? scheduleSummary(schedule) : undefined;
  }

  createManualRun(scheduleId: string, requestId: string, now = Date.now()): AgentScheduleRun {
    const cleanRequestId = validateKeyPart(requestId, "requestId");
    return this.createRun({
      scheduleId,
      kind: "manual",
      slotKey: `manual:${cleanRequestId}`,
      idempotencyKey: `schedule:${scheduleId}:manual:${cleanRequestId}`,
      now,
    });
  }

  createDueRun(scheduleId: string, slotKey: string, now = Date.now()): AgentScheduleRun {
    const cleanSlotKey = validateKeyPart(slotKey, "slotKey");
    return this.createRun({
      scheduleId,
      kind: "due",
      slotKey: cleanSlotKey,
      idempotencyKey: `schedule:${scheduleId}:slot:${cleanSlotKey}`,
      now,
    });
  }

  getRun(runId: string): AgentScheduleRun | undefined {
    const row = this.db.prepare("SELECT * FROM agent_schedule_runs WHERE id = ?").get(runId) as
      RunRow | undefined;
    return row ? runFromRow(row) : undefined;
  }

  listRuns(scheduleId: string, options: AgentScheduleListRunOptions = {}): AgentScheduleRun[] {
    const limit = validateListLimit(options.limit);
    const direction = options.order === "desc" ? "DESC" : "ASC";
    const sql = `SELECT * FROM agent_schedule_runs
      WHERE schedule_id = ? ORDER BY created_at ${direction}, id ${direction}`;
    const rows = (
      limit === undefined
        ? this.db.prepare(sql).all(scheduleId)
        : this.db.prepare(`${sql} LIMIT ?`).all(scheduleId, limit)
    ) as RunRow[];
    return rows.map(runFromRow);
  }

  /** Every schedule's runs created in `[from, to)`, oldest first. */
  listRunsCreatedBetween(from: number, to: number): AgentScheduleRun[] {
    return (
      this.db
        .prepare(
          `SELECT * FROM agent_schedule_runs
           WHERE created_at >= ? AND created_at < ? ORDER BY created_at, id`,
        )
        .all(from, to) as RunRow[]
    ).map(runFromRow);
  }

  listRunSummaries(
    scheduleId: string,
    options: AgentScheduleListRunOptions = {},
  ): AgentScheduleRunSummary[] {
    return this.listRuns(scheduleId, options).map(runSummary);
  }

  claimReadyRuns(options: AgentScheduleClaimOptions): AgentScheduleRun[] {
    if (options.leaseMs <= 0 || options.limit <= 0) return [];
    const runIds = options.runIds?.filter((id) => id.trim().length > 0);
    const kinds = options.kinds?.filter((kind) => kind.trim().length > 0);
    const idClause = runIds?.length ? ` AND id IN (${runIds.map(() => "?").join(",")})` : "";
    const kindClause = kinds?.length ? ` AND kind IN (${kinds.map(() => "?").join(",")})` : "";
    const candidates = this.db
      .prepare(
        `SELECT * FROM agent_schedule_runs
         WHERE status IN ('pending', 'claimed', 'running')
           AND (lease_expires_at IS NULL OR lease_expires_at <= ?)
           ${idClause}
           ${kindClause}
         ORDER BY created_at, id
         LIMIT ?`,
      )
      .all(options.now, ...(runIds ?? []), ...(kinds ?? []), options.limit) as RunRow[];

    const claimed: AgentScheduleRun[] = [];
    for (const row of candidates) {
      this.db
        .prepare(
          `UPDATE agent_schedule_runs
           SET status = 'claimed', claimed_at = ?, lease_owner = ?, lease_expires_at = ?, updated_at = ?
           WHERE id = ?
             AND status IN ('pending', 'claimed', 'running')
             AND (lease_expires_at IS NULL OR lease_expires_at <= ?)
             ${kindClause}`,
        )
        .run(
          options.now,
          options.ownerId,
          options.now + options.leaseMs,
          options.now,
          row.id,
          options.now,
          ...(kinds ?? []),
        );
      const run = this.getRun(row.id);
      if (
        run?.leaseOwner === options.ownerId &&
        run.leaseExpiresAt === options.now + options.leaseMs
      ) {
        claimed.push(run);
      }
    }
    return claimed;
  }

  async dispatchClaimedRun(
    runId: string,
    hooks: AgentScheduleDispatchHooks,
    options: AgentScheduleDispatchOptions,
  ): Promise<AgentScheduleRun> {
    const now = options.now ?? Date.now();
    const run = this.getRun(runId);
    if (!run) throw new Error(`Schedule run not found: ${runId}`);
    if (run.status !== "claimed") throw new Error(`Schedule run is not claimed: ${runId}`);
    if (run.leaseOwner !== options.leaseOwner) {
      throw new Error(`Schedule run lease is not held by ${options.leaseOwner}: ${runId}`);
    }
    if (run.leaseExpiresAt !== undefined && run.leaseExpiresAt <= now) {
      throw new Error(`Schedule run lease expired: ${runId}`);
    }
    const schedule = this.getSchedule(run.scheduleId);
    if (!schedule) throw new Error(`Schedule not found: ${run.scheduleId}`);

    const started = this.db
      .prepare(
        `UPDATE agent_schedule_runs
         SET status = 'running', started_at = ?, updated_at = ?
         WHERE id = ? AND status = 'claimed' AND lease_owner = ?
           AND (lease_expires_at IS NULL OR lease_expires_at > ?)`,
      )
      .run(now, now, run.id, options.leaseOwner, now) as { changes?: number };
    if (started.changes !== undefined && started.changes !== 1) {
      throw new Error(`Schedule run lease is not held: ${runId}`);
    }

    try {
      const action = run.actionSnapshot;
      const result =
        action.type === "new_session"
          ? await hooks.launchNewSession({ run, schedule, action })
          : await hooks.sendExistingSessionInput({ run, schedule, action });
      this.db.transaction(() => {
        const completed = this.db
          .prepare(
            `UPDATE agent_schedule_runs
             SET status = 'completed', completed_at = ?, updated_at = ?, result_json = ?
             WHERE id = ? AND status = 'running' AND lease_owner = ?
               AND (lease_expires_at IS NULL OR lease_expires_at > ?)`,
          )
          .run(now, now, JSON.stringify(result ?? null), run.id, options.leaseOwner, now) as {
          changes?: number;
        };
        if (completed.changes !== undefined && completed.changes !== 1) {
          throw new Error(`Schedule run lease was lost: ${run.id}`);
        }
        this.archiveIfOneTimeSlotDelivered(run, now);
      })();
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      const failed = this.db
        .prepare(
          `UPDATE agent_schedule_runs
           SET status = 'failed', completed_at = ?, updated_at = ?, error = ?
           WHERE id = ? AND status = 'running' AND lease_owner = ?
             AND (lease_expires_at IS NULL OR lease_expires_at > ?)`,
        )
        .run(now, now, message, run.id, options.leaseOwner, now) as { changes?: number };
      if (
        failed.changes !== undefined &&
        failed.changes !== 1 &&
        !message.startsWith("Schedule run lease was lost:")
      ) {
        throw new Error(`Schedule run lease was lost: ${run.id}`, { cause: error });
      }
      throw error;
    }

    const completed = this.getRun(run.id);
    if (!completed) throw new Error(`Schedule run disappeared: ${run.id}`);
    return completed;
  }

  /**
   * A one-time schedule is done once its due slot completes, so it leaves Active for Archived,
   * where it stays recoverable. Restoring it never reruns that slot: the slot's run already
   * exists under its idempotency key. A failed slot keeps the schedule active so the failure stays
   * visible; a manual run, or a slot whose time was edited away while it ran, archives nothing.
   */
  private archiveIfOneTimeSlotDelivered(run: AgentScheduleRun, now: number): void {
    if (run.kind !== "due") return;
    const schedule = this.getSchedule(run.scheduleId);
    if (schedule?.trigger.type !== "at" || atSlotKey(schedule.trigger.at) !== run.slotKey) return;
    this.db
      .prepare(
        `UPDATE agent_schedules
         SET status = 'archived', updated_at = ?, archived_at = ?
         WHERE id = ? AND status <> 'archived'`,
      )
      .run(now, now, schedule.id);
  }

  private createRun(input: {
    scheduleId: string;
    kind: AgentScheduleRunKind;
    slotKey: string;
    idempotencyKey: string;
    now: number;
  }): AgentScheduleRun {
    const schedule = this.getSchedule(input.scheduleId);
    if (!schedule) throw new Error(`Schedule not found: ${input.scheduleId}`);
    if (schedule.status === "archived") throw new Error(`Schedule archived: ${input.scheduleId}`);
    this.db
      .prepare(
        `INSERT OR IGNORE INTO agent_schedule_runs (
           id, schedule_id, kind, slot_key, idempotency_key, status,
           action_snapshot_json, created_at, updated_at
         ) VALUES (?, ?, ?, ?, ?, 'pending', ?, ?, ?)`,
      )
      .run(
        generateId(8),
        schedule.id,
        input.kind,
        input.slotKey,
        input.idempotencyKey,
        JSON.stringify(schedule.action),
        input.now,
        input.now,
      );

    const row = this.db
      .prepare("SELECT * FROM agent_schedule_runs WHERE idempotency_key = ?")
      .get(input.idempotencyKey) as RunRow | undefined;
    if (!row) throw new Error(`Schedule run was not created: ${input.idempotencyKey}`);
    return runFromRow(row);
  }

  private setScheduleStatus(
    scheduleId: string,
    status: Exclude<AgentScheduleStatus, "archived">,
    now: number,
  ): AgentSchedule | undefined {
    this.db
      .prepare(
        `UPDATE agent_schedules
         SET status = ?, updated_at = ?
         WHERE id = ? AND status <> 'archived'`,
      )
      .run(status, now, scheduleId);
    return this.getSchedule(scheduleId);
  }

  private ensureSchema(): void {
    this.db.exec(`
      CREATE TABLE IF NOT EXISTS agent_schedules (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        status TEXT NOT NULL,
        trigger_json TEXT NOT NULL,
        action_json TEXT NOT NULL,
        version INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL,
        archived_at INTEGER
      );

      CREATE TABLE IF NOT EXISTS agent_schedule_create_requests (
        idempotency_key TEXT PRIMARY KEY,
        schedule_id TEXT NOT NULL,
        fingerprint TEXT NOT NULL
      );

      CREATE TABLE IF NOT EXISTS agent_schedule_runs (
        id TEXT PRIMARY KEY,
        schedule_id TEXT NOT NULL,
        kind TEXT NOT NULL,
        slot_key TEXT NOT NULL,
        idempotency_key TEXT NOT NULL,
        status TEXT NOT NULL,
        action_snapshot_json TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL,
        claimed_at INTEGER,
        lease_owner TEXT,
        lease_expires_at INTEGER,
        started_at INTEGER,
        completed_at INTEGER,
        error TEXT,
        result_json TEXT,
        FOREIGN KEY (schedule_id) REFERENCES agent_schedules(id) ON DELETE CASCADE,
        UNIQUE(schedule_id, slot_key),
        UNIQUE(idempotency_key)
      );

      CREATE INDEX IF NOT EXISTS agent_schedule_runs_claim_idx
        ON agent_schedule_runs(status, lease_expires_at, created_at);
      CREATE INDEX IF NOT EXISTS agent_schedule_runs_schedule_idx
        ON agent_schedule_runs(schedule_id, created_at);
      CREATE INDEX IF NOT EXISTS agent_schedule_runs_created_idx
        ON agent_schedule_runs(created_at);
    `);
    // A database created before versions: every Schedule starts at 0.
    const columns = this.db.prepare("PRAGMA table_info(agent_schedules)").all() as Array<{
      name: string;
    }>;
    if (!columns.some((column) => column.name === "version")) {
      this.db.exec("ALTER TABLE agent_schedules ADD COLUMN version INTEGER NOT NULL DEFAULT 0");
    }
  }
}

function scheduleFromRow(row: ScheduleRow): AgentSchedule {
  return {
    id: row.id,
    name: row.name,
    status: row.status,
    trigger: parseJson<AgentScheduleTrigger>(row.trigger_json),
    action: dropRemovedActionFields(parseJson<AgentScheduleAction>(row.action_json)),
    version: row.version,
    createdAt: row.created_at,
    updatedAt: row.updated_at,
    ...(row.archived_at === null ? {} : { archivedAt: row.archived_at }),
  };
}

function runFromRow(row: RunRow): AgentScheduleRun {
  return {
    id: row.id,
    scheduleId: row.schedule_id,
    kind: row.kind,
    slotKey: row.slot_key,
    idempotencyKey: row.idempotency_key,
    status: row.status,
    actionSnapshot: dropRemovedActionFields(
      parseJson<AgentScheduleAction>(row.action_snapshot_json),
    ),
    createdAt: row.created_at,
    updatedAt: row.updated_at,
    ...(row.claimed_at === null ? {} : { claimedAt: row.claimed_at }),
    ...(row.lease_owner === null ? {} : { leaseOwner: row.lease_owner }),
    ...(row.lease_expires_at === null ? {} : { leaseExpiresAt: row.lease_expires_at }),
    ...(row.started_at === null ? {} : { startedAt: row.started_at }),
    ...(row.completed_at === null ? {} : { completedAt: row.completed_at }),
    ...(row.error === null ? {} : { error: row.error }),
    ...(row.result_json === null ? {} : { result: parseJson<unknown>(row.result_json) }),
  };
}

function scheduleSummary(schedule: AgentSchedule): AgentScheduleSummary {
  return {
    id: schedule.id,
    name: schedule.name,
    status: schedule.status,
    trigger: schedule.trigger,
    action: actionSummary(schedule.action),
    version: schedule.version,
    createdAt: schedule.createdAt,
    updatedAt: schedule.updatedAt,
    ...(schedule.archivedAt === undefined ? {} : { archivedAt: schedule.archivedAt }),
  };
}

export function runSummary(run: AgentScheduleRun): AgentScheduleRunSummary {
  return {
    id: run.id,
    scheduleId: run.scheduleId,
    kind: run.kind,
    slotKey: run.slotKey,
    idempotencyKey: run.idempotencyKey,
    status: run.status,
    action: actionSummary(run.actionSnapshot),
    createdAt: run.createdAt,
    updatedAt: run.updatedAt,
    ...(run.claimedAt === undefined ? {} : { claimedAt: run.claimedAt }),
    ...(run.leaseOwner === undefined ? {} : { leaseOwner: run.leaseOwner }),
    ...(run.leaseExpiresAt === undefined ? {} : { leaseExpiresAt: run.leaseExpiresAt }),
    ...(run.startedAt === undefined ? {} : { startedAt: run.startedAt }),
    ...(run.completedAt === undefined ? {} : { completedAt: run.completedAt }),
    ...runResultSummary(run.result),
    ...(run.error === undefined ? {} : { error: run.error }),
  };
}

function runResultSummary(result: unknown): {
  sessionId?: string;
  promptDispatch?: "delivered" | "not_sent";
} {
  if (!result || typeof result !== "object") return {};
  const record = result as { sessionId?: unknown; promptDispatch?: unknown };
  return {
    ...(typeof record.sessionId === "string" ? { sessionId: record.sessionId } : {}),
    ...(record.promptDispatch === "delivered" || record.promptDispatch === "not_sent"
      ? { promptDispatch: record.promptDispatch }
      : {}),
  };
}

export function actionSummary(action: AgentScheduleAction): AgentScheduleActionSummary {
  return {
    type: action.type,
    workspaceId: action.workspaceId,
    ...(action.type === "existing_session" ? { sessionId: action.sessionId } : {}),
    ...(action.type === "new_session" && action.agentId ? { agentId: action.agentId } : {}),
    promptChars: action.prompt.length,
  };
}

function validateName(name: string): string {
  if (typeof name !== "string") throw new Error("Schedule name must be a string");
  const value = name.trim();
  if (value.length === 0) throw new Error("Schedule name is required");
  return value;
}

function validateTrigger(trigger: AgentScheduleTrigger): AgentScheduleTrigger {
  const timeZone = validateScheduleTimeZone(trigger.timeZone);
  if (trigger.type === "at") {
    if (!Number.isFinite(trigger.at)) throw new Error("Schedule at trigger requires a timestamp");
    return { type: "at", at: trigger.at, timeZone };
  }
  if (trigger.type === "every") {
    if (!Number.isFinite(trigger.intervalMs) || trigger.intervalMs <= 0) {
      throw new Error("Schedule every trigger requires a positive intervalMs");
    }
    return { type: "every", intervalMs: trigger.intervalMs, timeZone };
  }
  const expression = validateCronExpression(trigger.expression);
  return { type: "cron", expression, timeZone };
}

function validateAction(action: AgentScheduleAction): AgentScheduleAction {
  const cleanAction = dropRemovedActionFields(action);
  const workspaceId = cleanAction.workspaceId.trim();
  if (!workspaceId) throw new Error("Schedule action workspaceId is required");
  if (!cleanAction.prompt.trim()) throw new Error("Schedule action prompt is required");
  if (cleanAction.type === "new_session") {
    const agentId = cleanAction.agentId?.trim();
    const model = cleanAction.model?.trim();
    if (cleanAction.model !== undefined && !model) {
      throw new Error("Schedule action model cannot be empty");
    }
    if (cleanAction.thinkingLevel !== undefined && !isThinkingLevel(cleanAction.thinkingLevel)) {
      throw new Error("Schedule action thinkingLevel is invalid");
    }
    const next: AgentScheduleAction = { ...cleanAction, workspaceId };
    if (agentId) next.agentId = agentId;
    else delete next.agentId;
    if (model) next.model = model;
    return next;
  }
  if (!cleanAction.sessionId.trim()) {
    throw new Error("Existing-session schedule action sessionId is required");
  }
  return { ...cleanAction, workspaceId, sessionId: cleanAction.sessionId.trim() };
}

export function validateCreateAgentScheduleRequest(input: unknown): CreateAgentScheduleRequest {
  if (!isRecord(input)) throw new Error("Schedule definition must be an object");
  assertAllowedKeys(input, new Set(["name", "trigger", "action"]), "Schedule definition");
  return {
    name: validateName(input.name as string),
    trigger: validateTriggerShape(input.trigger),
    action: validateActionShape(input.action),
  };
}

export function validateAgentScheduleUpdate(
  input: unknown,
): Partial<Omit<CreateAgentScheduleRequest, "action"> & { action: AgentScheduleActionPatch }> {
  if (!isRecord(input)) throw new Error("Schedule update must be an object");
  assertAllowedKeys(input, new Set(["name", "trigger", "action"]), "Schedule update");
  if (Object.keys(input).length === 0) {
    throw new Error("Schedule update must include at least one field");
  }
  return {
    ...(input.name !== undefined ? { name: validateName(input.name as string) } : {}),
    ...(input.trigger !== undefined ? { trigger: validateTriggerShape(input.trigger) } : {}),
    ...(input.action !== undefined ? { action: validateActionPatch(input.action) } : {}),
  };
}

export function mergeScheduleActionPatch(
  current: AgentScheduleAction,
  patch: AgentScheduleActionPatch,
): AgentScheduleAction {
  const changingType = patch.type !== undefined && patch.type !== current.type;
  const merged: Record<string, unknown> = changingType ? { ...patch } : { ...current, ...patch };
  for (const [key, value] of Object.entries(merged)) {
    if (value === null) delete merged[key];
  }
  return validateActionShape(merged);
}

function validateActionPatch(input: unknown): AgentScheduleActionPatch {
  if (!isRecord(input)) throw new Error("Schedule action must be an object");
  assertAllowedKeys(
    input,
    new Set([
      "type",
      "workspaceId",
      "prompt",
      "agentId",
      "model",
      "thinkingLevel",
      "worktreeId",
      "name",
      "engine",
      "sessionId",
      "streamingBehavior",
    ]),
    "Schedule action",
  );
  if (input.engine !== undefined && input.engine !== null && !isSessionEngine(input.engine)) {
    throw new Error('Schedule action engine must be "classic", "durable", or null');
  }
  if (
    input.type !== undefined &&
    input.type !== "new_session" &&
    input.type !== "existing_session"
  ) {
    throw new Error("Schedule action type must be new_session or existing_session");
  }
  for (const key of ["workspaceId", "prompt", "sessionId"] as const) {
    if (input[key] !== undefined && typeof input[key] !== "string") {
      throw new Error(`Schedule action ${key} must be a string`);
    }
  }
  for (const key of ["agentId", "model", "worktreeId", "name"] as const) {
    if (input[key] !== undefined && input[key] !== null && typeof input[key] !== "string") {
      throw new Error(`Schedule action ${key} must be a string or null`);
    }
  }
  if (
    input.thinkingLevel !== undefined &&
    input.thinkingLevel !== null &&
    !isThinkingLevel(input.thinkingLevel as string)
  ) {
    throw new Error("Schedule action thinkingLevel is invalid");
  }
  if (
    input.streamingBehavior !== undefined &&
    input.streamingBehavior !== null &&
    input.streamingBehavior !== "steer" &&
    input.streamingBehavior !== "followUp"
  ) {
    throw new Error("Schedule action streamingBehavior must be steer, followUp, or null");
  }
  return input as AgentScheduleActionPatch;
}

function validateTriggerShape(input: unknown): AgentScheduleTrigger {
  if (!isRecord(input)) throw new Error("Schedule trigger must be an object");
  if (input.type === "at") {
    assertAllowedKeys(input, new Set(["type", "at", "timeZone"]), "Schedule trigger");
    validateRequiredString(input.timeZone, "Schedule trigger timeZone");
    return validateTrigger(input as unknown as AgentScheduleTrigger);
  }
  if (input.type === "every") {
    assertAllowedKeys(input, new Set(["type", "intervalMs", "timeZone"]), "Schedule trigger");
    validateRequiredString(input.timeZone, "Schedule trigger timeZone");
    return validateTrigger(input as unknown as AgentScheduleTrigger);
  }
  if (input.type === "cron") {
    assertAllowedKeys(input, new Set(["type", "expression", "timeZone"]), "Schedule trigger");
    validateRequiredString(input.expression, "Schedule cron trigger expression");
    validateRequiredString(input.timeZone, "Schedule trigger timeZone");
    return validateTrigger(input as unknown as AgentScheduleTrigger);
  }
  throw new Error("Schedule trigger type must be at, every, or cron");
}

function isSessionEngine(value: unknown): value is SessionEngine {
  return value === "classic" || value === "durable";
}

function validateActionShape(input: unknown): AgentScheduleAction {
  if (!isRecord(input)) throw new Error("Schedule action must be an object");
  if (input.type === "new_session") {
    assertAllowedKeys(
      input,
      new Set([
        "type",
        "workspaceId",
        "prompt",
        "agentId",
        "model",
        "thinkingLevel",
        "worktreeId",
        "name",
        "engine",
      ]),
      "Schedule action",
    );
    validateRequiredString(input.workspaceId, "Schedule action workspaceId");
    validateRequiredString(input.prompt, "Schedule action prompt");
    for (const key of ["agentId", "model", "worktreeId", "name"] as const) {
      validateOptionalString(input[key], `Schedule action ${key}`);
    }
    if (input.engine !== undefined && !isSessionEngine(input.engine)) {
      throw new Error('Schedule action engine must be "classic" or "durable"');
    }
    if (input.thinkingLevel !== undefined && !isThinkingLevel(input.thinkingLevel as string)) {
      throw new Error("Schedule action thinkingLevel is invalid");
    }
    return validateAction(input as unknown as AgentScheduleAction);
  }
  if (input.type === "existing_session") {
    assertAllowedKeys(
      input,
      new Set(["type", "workspaceId", "sessionId", "prompt", "streamingBehavior"]),
      "Schedule action",
    );
    validateRequiredString(input.workspaceId, "Schedule action workspaceId");
    validateRequiredString(input.sessionId, "Existing-session schedule action sessionId");
    validateRequiredString(input.prompt, "Schedule action prompt");
    if (
      input.streamingBehavior !== undefined &&
      input.streamingBehavior !== "steer" &&
      input.streamingBehavior !== "followUp"
    ) {
      throw new Error("Schedule action streamingBehavior must be steer or followUp");
    }
    return validateAction(input as unknown as AgentScheduleAction);
  }
  throw new Error("Schedule action type must be new_session or existing_session");
}

function validateRequiredString(value: unknown, label: string): void {
  if (typeof value !== "string") throw new Error(`${label} must be a string`);
  if (!value.trim()) throw new Error(`${label} is required`);
}

function validateOptionalString(value: unknown, label: string): void {
  if (value !== undefined && typeof value !== "string") {
    throw new Error(`${label} must be a string`);
  }
}

function assertAllowedKeys(
  input: Record<string, unknown>,
  allowed: ReadonlySet<string>,
  label: string,
): void {
  for (const key of Object.keys(input)) {
    if (!allowed.has(key)) throw new Error(`${label} has unexpected field: ${key}`);
  }
}

function dropRemovedActionFields(action: AgentScheduleAction): AgentScheduleAction {
  const actionRecord = { ...(action as AgentScheduleAction & { approvalRefs?: unknown }) };
  delete actionRecord.approvalRefs;
  return actionRecord;
}

function validateKeyPart(value: string, label: string): string {
  const clean = value.trim();
  if (!clean) throw new Error(`${label} is required`);
  return clean;
}

function validateListLimit(limit: number | undefined): number | undefined {
  if (limit === undefined) return undefined;
  if (!Number.isSafeInteger(limit) || limit < 1) {
    throw new Error("Run history limit must be a positive integer");
  }
  return limit;
}

function parseJson<T>(raw: string): T {
  return JSON.parse(raw) as T;
}
