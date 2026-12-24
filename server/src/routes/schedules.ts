import type { ServerResponse } from "node:http";

import {
  ScheduleCalendarRangeError,
  buildScheduleCalendar,
  parseScheduleCalendarRange,
} from "../agent-schedule-calendar.js";
import { createAgentScheduleDispatchHooks } from "../agent-schedule-dispatch.js";
import {
  SCHEDULE_IDEMPOTENCY_CONFLICT_CODE,
  SCHEDULE_VERSION_CONFLICT_CODE,
  ScheduleIdempotencyConflictError,
  ScheduleVersionConflictError,
  mergeScheduleActionPatch,
  validateAgentScheduleUpdate,
  validateCreateAgentScheduleRequest,
} from "../agent-schedules.js";
import type {
  AgentScheduleRun,
  AgentScheduleStore,
  AgentScheduleSummary,
  CreateAgentScheduleRequest,
} from "../agent-schedules.js";
import { safeErrorMessage } from "../log-utils.js";
import {
  AiSharingRequiredError,
  readAiSharing,
  requireSharing,
  sharingRefusal,
} from "../shared/ai-sharing.js";
import type { AiSharing } from "../shared/types/protocol.js";
import { recordScheduleRun } from "../schedule-run-metrics.js";
import { featureOn } from "../server-features.js";
import { DurableOnlyError } from "../server-profile.js";
import { answerStatusError } from "./http.js";
import type { RouteContext, RouteDispatcher, RouteHelpers } from "./types.js";

const MANUAL_RUN_LEASE_MS = 10 * 60_000;
const MANUAL_RUN_OWNER = "schedule-api-run";

export function createScheduleRoutes(ctx: RouteContext, helpers: RouteHelpers): RouteDispatcher {
  function getSchedules(): AgentScheduleStore {
    return ctx.storage.getAgentScheduleStore();
  }

  async function handleScheduleCollection(
    method: string,
    url: URL,
    req: Parameters<RouteDispatcher>[0]["req"],
    res: ServerResponse,
  ): Promise<boolean> {
    if (method === "GET") {
      const schedules = getSchedules();
      helpers.json(res, {
        schedules: filterScheduleSummaries(schedules.listScheduleSummaries(), url),
      });
      return true;
    }

    if (method === "POST") {
      try {
        const schedules = getSchedules();
        const { definition, idempotencyKey } = splitCreateIdempotencyKey(
          await helpers.parseBody<unknown>(req),
        );
        const body = validateCreateAgentScheduleRequest(definition);
        const normalizedBody = normalizeScheduleRequestTargets(body);
        const now = Date.now();
        if (idempotencyKey === undefined) {
          const schedule = schedules.createSchedule(normalizedBody, now);
          helpers.json(res, { schedule: schedules.getScheduleSummary(schedule.id) }, 201);
        } else {
          const { schedule, replayed } = schedules.createScheduleOnce(
            normalizedBody,
            idempotencyKey,
            now,
          );
          helpers.json(
            res,
            { schedule: schedules.getScheduleSummary(schedule.id) },
            replayed ? 200 : 201,
          );
        }
      } catch (error) {
        if (answerStatusError(helpers, res, error)) return true;
        if (error instanceof ScheduleIdempotencyConflictError) {
          helpers.json(
            res,
            {
              error: error.message,
              code: SCHEDULE_IDEMPOTENCY_CONFLICT_CODE,
              scheduleId: error.scheduleId,
            },
            409,
          );
        } else {
          helpers.error(res, 400, safeErrorMessage(error));
        }
      }
      return true;
    }

    return false;
  }

  async function handleScheduleMember(
    scheduleId: string,
    method: string,
    url: URL,
    req: Parameters<RouteDispatcher>[0]["req"],
    res: ServerResponse,
  ): Promise<boolean> {
    if (method === "GET") {
      const resolved = resolveScheduleSummary(scheduleId, res);
      if (!resolved) return true;
      const schedule = getSchedules().getSchedule(resolved.id);
      if (!schedule) {
        helpers.error(res, 404, "Schedule not found");
        return true;
      }
      helpers.json(res, { schedule });
      return true;
    }

    if (method === "PATCH") {
      try {
        const schedules = getSchedules();
        const expectedVersion = parseExpectedScheduleVersion(url);
        const schedule = resolveScheduleSummary(scheduleId, res);
        if (!schedule) return true;
        const current = schedules.getSchedule(schedule.id);
        if (!current) {
          helpers.error(res, 404, "Schedule not found");
          return true;
        }
        const body = validateAgentScheduleUpdate(await helpers.parseBody<unknown>(req));
        const normalizedBody = {
          ...body,
          ...(body.action
            ? {
                action: normalizeScheduleActionTarget(
                  mergeScheduleActionPatch(current.action, body.action),
                ),
              }
            : {}),
        };
        const now = Date.now();
        const updated = schedules.updateSchedule(schedule.id, normalizedBody, now, expectedVersion);
        if (!updated) {
          helpers.error(res, 404, "Schedule not found");
          return true;
        }
        helpers.json(res, { schedule: schedules.getScheduleSummary(updated.id) });
      } catch (error) {
        if (answerStatusError(helpers, res, error)) return true;
        if (error instanceof ScheduleVersionConflictError) {
          helpers.json(
            res,
            {
              error: error.message,
              code: SCHEDULE_VERSION_CONFLICT_CODE,
              expectedVersion: error.expectedVersion,
              currentVersion: error.currentVersion,
            },
            409,
          );
        } else {
          helpers.error(res, 400, safeErrorMessage(error));
        }
      }
      return true;
    }

    return false;
  }

  function handleScheduleState(
    scheduleId: string,
    action: "pause" | "resume" | "archive" | "restore",
    method: string,
    res: ServerResponse,
  ): boolean {
    if (method !== "POST") return false;
    const schedules = getSchedules();
    const resolved = resolveScheduleSummary(scheduleId, res);
    if (!resolved) return true;
    const schedule =
      action === "pause"
        ? schedules.pauseSchedule(resolved.id)
        : action === "resume"
          ? schedules.resumeSchedule(resolved.id)
          : action === "archive"
            ? schedules.archiveSchedule(resolved.id)
            : schedules.restoreSchedule(resolved.id);
    if (!schedule) {
      helpers.error(res, 404, "Schedule not found");
      return true;
    }
    helpers.json(res, { schedule: schedules.getScheduleSummary(schedule.id) });
    return true;
  }

  async function handleManualRun(
    scheduleId: string,
    method: string,
    req: Parameters<RouteDispatcher>[0]["req"],
    res: ServerResponse,
  ): Promise<boolean> {
    if (method !== "POST") return false;
    // The Schedules switch off pauses every schedule, run by hand included.
    if (!featureOn(ctx.storage.getConfig(), "schedules")) {
      helpers.error(
        res,
        409,
        "The Schedules feature is turned off on this server. Turn it on in Server Settings.",
      );
      return true;
    }
    try {
      const schedules = getSchedules();
      const resolved = resolveScheduleSummary(scheduleId, res);
      if (!resolved) return true;
      const body = await helpers.parseBody<{ requestId?: unknown; sharing?: unknown }>(req);
      if (typeof body.requestId !== "string" || body.requestId.trim().length === 0) {
        helpers.error(res, 400, "requestId is required");
        return true;
      }
      const sharing = readAiSharing(body.sharing);
      const action = sharing ? schedules.getSchedule(resolved.id)?.action : undefined;
      if (action) requireSharing(sharing, await ctx.scheduleRecipient(action));
      const run = schedules.createManualRun(resolved.id, body.requestId);
      const dispatchable = run.status === "pending" || run.status === "claimed";
      const completedRun = dispatchable ? await claimAndDispatchRun(run, sharing) : run;
      helpers.json(
        res,
        { run: summarizeRun(resolved.id, completedRun) },
        run === completedRun ? 200 : 201,
      );
    } catch (error) {
      if (error instanceof AiSharingRequiredError) helpers.json(res, sharingRefusal(error), 409);
      else helpers.error(res, 400, safeErrorMessage(error));
    }
    return true;
  }

  async function claimAndDispatchRun(
    run: AgentScheduleRun,
    sharing: AiSharing | undefined,
  ): Promise<AgentScheduleRun> {
    const schedules = getSchedules();
    const now = Date.now();
    const claimed = schedules.claimReadyRuns({
      now,
      ownerId: MANUAL_RUN_OWNER,
      leaseMs: MANUAL_RUN_LEASE_MS,
      limit: 1,
      runIds: [run.id],
    })[0];
    if (!claimed) {
      return schedules.getRun(run.id) ?? run;
    }
    const startedAt = Date.now();
    try {
      const completed = await schedules.dispatchClaimedRun(
        claimed.id,
        createAgentScheduleDispatchHooks(
          {
            storage: ctx.storage,
            sessions: ctx.sessions,
            ensureSessionContextWindow: ctx.ensureSessionContextWindow,
            appEvents: ctx.appEvents,
          },
          MANUAL_RUN_OWNER,
          sharing,
        ),
        { leaseOwner: MANUAL_RUN_OWNER, now },
      );
      recordScheduleRun(ctx.metrics, {
        startedAt,
        now: Date.now(),
        kind: "manual",
        status: "ok",
      });
      return completed;
    } catch (error) {
      recordScheduleRun(ctx.metrics, {
        startedAt,
        now: Date.now(),
        kind: "manual",
        status: "error",
        error,
      });
      throw error;
    }
  }

  return async ({ method, path, url, req, res }) => {
    if (path === "/schedules") {
      return handleScheduleCollection(method, url, req, res);
    }

    // Before the member route: `calendar` is not a schedule id or name.
    if (path === "/schedules/calendar") {
      if (method !== "GET") return false;
      handleCalendar(url, res);
      return true;
    }

    const member = path.match(/^\/schedules\/([^/]+)$/);
    if (member?.[1]) {
      return handleScheduleMember(decodeURIComponent(member[1]), method, url, req, res);
    }

    const runs = path.match(/^\/schedules\/([^/]+)\/runs$/);
    if (runs?.[1]) {
      if (method !== "GET") return false;
      const schedule = resolveScheduleSummary(decodeURIComponent(runs[1]), res);
      if (!schedule) return true;
      const schedules = getSchedules();
      const limit = parsePositiveIntegerQueryParam(url.searchParams.get("limit"), res);
      if (limit === null) return true;
      const order = parseRunOrderQueryParam(url.searchParams.get("order"), res);
      if (order === null) return true;
      helpers.json(res, {
        runs: schedules.listRunSummaries(schedule.id, {
          ...(limit === undefined ? {} : { limit }),
          ...(order === undefined ? {} : { order }),
        }),
      });
      return true;
    }

    const manualRun = path.match(/^\/schedules\/([^/]+)\/run$/);
    if (manualRun?.[1]) {
      return handleManualRun(decodeURIComponent(manualRun[1]), method, req, res);
    }

    const state = path.match(/^\/schedules\/([^/]+)\/(pause|resume|archive|restore)$/);
    if (state?.[1] && state[2]) {
      return handleScheduleState(
        decodeURIComponent(state[1]),
        state[2] as "pause" | "resume" | "archive" | "restore",
        method,
        res,
      );
    }

    return false;
  };

  function handleCalendar(url: URL, res: ServerResponse): void {
    let range: { from: number; to: number };
    try {
      range = parseScheduleCalendarRange(url);
    } catch (error) {
      if (!(error instanceof ScheduleCalendarRangeError)) throw error;
      helpers.error(res, 400, error.message);
      return;
    }
    const schedules = getSchedules();
    const agents = ctx.storage.getAgentDefinitionStore();
    // Compressed: each run carries its descendants' summaries, dozens for a night's run.
    helpers.json(
      res,
      buildScheduleCalendar(
        {
          listSchedules: () => schedules.listSchedules(),
          listRunsCreatedBetween: (from, to) => schedules.listRunsCreatedBetween(from, to),
          getSession: (sessionId) => ctx.storage.getSession(sessionId),
          listChildSessions: (sessionId) => ctx.storage.listChildSessions(sessionId),
          agentDefaultModel: (agentId) =>
            agents.getAgent(agentId)?.definition.sessionDefaults?.model,
        },
        { ...range, now: Date.now() },
      ),
    );
  }

  function filterScheduleSummaries(
    schedules: AgentScheduleSummary[],
    url: URL,
  ): AgentScheduleSummary[] {
    const workspaceId = url.searchParams.get("workspaceId")?.trim();
    const sessionId = url.searchParams.get("sessionId")?.trim();
    const status = url.searchParams.get("status")?.trim();
    const agentReference = url.searchParams.get("agentId")?.trim();
    const resolvedAgentId = agentReference
      ? ctx.storage.getAgentDefinitionStore().resolveAgent(agentReference)?.id
      : undefined;
    if (agentReference && !resolvedAgentId) return [];
    return schedules.filter((schedule) => {
      if (workspaceId && schedule.action.workspaceId !== workspaceId) return false;
      if (sessionId && schedule.action.sessionId !== sessionId) return false;
      if (resolvedAgentId && schedule.action.agentId !== resolvedAgentId) return false;
      if (status && schedule.status !== status) return false;
      return true;
    });
  }

  function resolveScheduleSummary(
    reference: string,
    res: ServerResponse,
  ): AgentScheduleSummary | null {
    const schedules = getSchedules();
    const direct = schedules.getScheduleSummary(reference);
    if (direct) return direct;

    const matches = schedules
      .listScheduleSummaries()
      .filter((schedule) => schedule.name === reference);
    if (matches.length === 1) return matches[0];
    if (matches.length > 1) {
      helpers.error(res, 409, "Schedule name is ambiguous");
      return null;
    }
    helpers.error(res, 404, "Schedule not found");
    return null;
  }

  function parsePositiveIntegerQueryParam(
    raw: string | null,
    res: ServerResponse,
  ): number | undefined | null {
    if (raw === null) return undefined;
    const value = raw.trim();
    if (!value) return undefined;
    if (!/^[1-9]\d*$/.test(value)) {
      helpers.error(res, 400, "limit must be a positive integer");
      return null;
    }
    const parsed = Number(value);
    if (!Number.isSafeInteger(parsed)) {
      helpers.error(res, 400, "limit must be a positive integer");
      return null;
    }
    return parsed;
  }

  function parseRunOrderQueryParam(
    raw: string | null,
    res: ServerResponse,
  ): "asc" | "desc" | undefined | null {
    if (raw === null || !raw.trim()) return undefined;
    const value = raw.trim();
    if (value === "asc" || value === "desc") return value;
    helpers.error(res, 400, "order must be asc or desc");
    return null;
  }

  function normalizeScheduleRequestTargets(
    request: CreateAgentScheduleRequest,
  ): CreateAgentScheduleRequest {
    return { ...request, action: normalizeScheduleActionTarget(request.action) };
  }

  function normalizeScheduleActionTarget(
    action: CreateAgentScheduleRequest["action"],
  ): CreateAgentScheduleRequest["action"] {
    const workspace = ctx.storage.getWorkspace(action.workspaceId);
    if (!workspace) throw new Error("Workspace not found");
    if (action.type === "new_session") {
      if (action.engine === "classic" && ctx.sessions.durableOnly) {
        throw new DurableOnlyError("classic");
      }
      if (!action.agentId) return action;
      const agent = ctx.storage.getAgentDefinitionStore().resolveAgent(action.agentId);
      if (!agent || agent.status === "archived") throw new Error("Agent not found");
      return { ...action, agentId: agent.id };
    }
    const session = ctx.storage.getSession(action.sessionId);
    if (!session) throw new Error("Session not found");
    if (session.workspaceId !== action.workspaceId) {
      throw new Error("Session does not belong to schedule workspace");
    }
    return action;
  }

  function summarizeRun(scheduleId: string, run: AgentScheduleRun): unknown {
    const schedules = getSchedules();
    return (
      schedules.listRunSummaries(scheduleId).find((candidate) => candidate.id === run.id) ?? run
    );
  }
}

/**
 * `?expectedVersion=` makes a Schedule PATCH a compare-and-swap. A Schedule's
 * version starts at 0, so 0 is a valid expectation. Any other query parameter
 * is a mistake, not something to ignore.
 */
function parseExpectedScheduleVersion(url: URL): number | undefined {
  for (const key of url.searchParams.keys()) {
    if (key !== "expectedVersion") {
      throw new Error(`Unknown Schedule update query parameter: ${key}`);
    }
  }
  const values = url.searchParams.getAll("expectedVersion");
  if (values.length === 0) return undefined;
  if (values.length !== 1) {
    throw new Error("expectedVersion must be specified exactly once");
  }
  const value = values[0] ?? "";
  if (!/^\d+$/.test(value)) {
    throw new Error("expectedVersion must be a non-negative integer");
  }
  const version = Number(value);
  if (!Number.isSafeInteger(version)) {
    throw new Error("expectedVersion must be a safe integer");
  }
  return version;
}

/** `idempotencyKey` is request metadata, not part of the Schedule definition. */
function splitCreateIdempotencyKey(body: unknown): {
  definition: unknown;
  idempotencyKey?: string;
} {
  if (!body || typeof body !== "object" || Array.isArray(body) || !("idempotencyKey" in body)) {
    return { definition: body };
  }
  const { idempotencyKey, ...definition } = body as Record<string, unknown>;
  if (typeof idempotencyKey !== "string" || !idempotencyKey.trim() || idempotencyKey.length > 200) {
    throw new Error("idempotencyKey must be a non-empty string of at most 200 characters");
  }
  return { definition, idempotencyKey: idempotencyKey.trim() };
}
