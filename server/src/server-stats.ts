/**
 * Aggregation logic for GET /server/stats, and the same aggregation as built-in plugins reach it
 * (`oppiHost().usage()`, the Usage document's `usage/*` sources).
 *
 * Pure functions — no side effects — so we can unit-test without HTTP.
 */
import { round2 } from "./shared/metric-utils.js";
import type { Session, Workspace } from "./types.js";
import { resolveCacheWriteForModelBreakdown } from "./token-usage.js";

// ─── Response types ───

export interface StatsMemory {
  heapUsed: number;
  heapTotal: number;
  rss: number;
  external: number;
}

export interface StatsActiveSession {
  id: string;
  status: string;
  model?: string;
  cost: number;
  name?: string;
  firstMessage?: string;
  workspaceName?: string;
  thinkingLevel?: string;
  contextTokens?: number;
  contextWindow?: number;
  createdAt: number;
}

export interface StatsDailyModelEntry {
  sessions: number;
  cost: number;
  tokens: number;
}

export interface StatsDailyEntry {
  date: string; // "YYYY-MM-DD"
  sessions: number;
  cost: number;
  tokens: number;
  byModel: Record<string, StatsDailyModelEntry>;
}

export interface StatsModelBreakdown {
  model: string;
  sessions: number;
  cost: number;
  tokens: number;
  inputTokens: number;
  cacheRead: number;
  /** null when the provider has no cache-write concept/counter (e.g. xAI Grok). */
  cacheWrite: number | null;
  share: number; // 0–1 fraction of total cost
}

export interface StatsWorkspaceBreakdown {
  id: string;
  name: string;
  sessions: number;
  cost: number;
}

export interface StatsTotals {
  sessions: number;
  cost: number;
  tokens: number;
}

// ─── Daily detail types ───

export interface StatsDailyHourlyEntry {
  hour: number; // 0-23
  sessions: number;
  cost: number;
  tokens: number;
  byModel: Record<string, StatsDailyModelEntry>;
}

export interface StatsDailySession {
  id: string;
  name?: string;
  model?: string;
  cost: number;
  tokens: number;
  createdAt: number;
  workspaceName?: string;
  status: string;
}

export interface DailyDetailResult {
  date: string;
  totals: StatsTotals;
  hourly: StatsDailyHourlyEntry[];
  sessions: StatsDailySession[];
}

// ─── Helpers ───

const VALID_RANGES = new Set([7, 30, 90, 365]);

/** Range in days; `all` is every stored session (infinite days). */
export function parseRange(raw: string | null): number {
  if (!raw) return 7;
  if (raw === "all") return Number.POSITIVE_INFINITY;
  const n = Number(raw);
  return VALID_RANGES.has(n) ? n : 7;
}

/**
 * Convert epoch-ms to "YYYY-MM-DD" in the client's local timezone.
 *
 * `tzOffsetMin` = minutes to add to UTC to get local time
 * (matches iOS `TimeZone.current.secondsFromGMT() / 60`).
 * e.g. PDT (UTC-7) → -420.
 */
function toDateString(ts: number, tzOffsetMin: number = 0): string {
  const d = new Date(ts + tzOffsetMin * 60_000);
  const y = d.getUTCFullYear();
  const m = String(d.getUTCMonth() + 1).padStart(2, "0");
  const day = String(d.getUTCDate()).padStart(2, "0");
  return `${y}-${m}-${day}`;
}

/**
 * Parse the `tz` query parameter (minutes offset from UTC).
 * Clamps to ±840 (UTC-14 … UTC+14). Defaults to 0 (UTC).
 */
export function parseTzOffset(raw: string | null): number {
  if (!raw) return 0;
  const n = Number(raw);
  if (!Number.isFinite(n)) return 0;
  return Math.max(-840, Math.min(840, Math.round(n)));
}

function sessionTokens(s: Session): number {
  return (
    (s.tokens?.input ?? 0) +
    (s.tokens?.output ?? 0) +
    (s.tokens?.cacheRead ?? 0) +
    (s.tokens?.cacheWrite ?? 0)
  );
}

// ─── Memory ───

/**
 * Bun's JSC engine reports unreliable heapTotal via process.memoryUsage() —
 * heapUsed can exceed heapTotal, producing nonsensical utilization fractions.
 * When running under Bun, use bun:jsc heapStats() for accurate JSC heap
 * metrics (heapSize → heapUsed, heapCapacity → heapTotal).
 */
export function getMemoryStats(): StatsMemory {
  const mem = process.memoryUsage();
  let heapUsed = mem.heapUsed;
  let heapTotal = mem.heapTotal;

  if (typeof (globalThis as Record<string, unknown>).Bun !== "undefined") {
    try {
      // eslint-disable-next-line @typescript-eslint/no-require-imports
      const jsc = require("bun:jsc") as { heapStats(): { heapSize: number; heapCapacity: number } };
      const stats = jsc.heapStats();
      heapUsed = stats.heapSize;
      heapTotal = stats.heapCapacity;
    } catch {
      // Fallback: clamp to prevent heapUsed > heapTotal
      if (heapUsed > heapTotal) heapTotal = heapUsed;
    }
  }

  return {
    heapUsed: round2(heapUsed / 1024 / 1024),
    heapTotal: round2(heapTotal / 1024 / 1024),
    rss: round2(mem.rss / 1024 / 1024),
    external: round2(mem.external / 1024 / 1024),
  };
}

// ─── Active sessions ───

/**
 * Return sessions that are genuinely active.
 *
 * A session is active only if it has a non-terminal disk status AND is
 * present in the in-memory `activeSessionIds` set. Sessions that crashed
 * mid-startup (status "starting" on disk but not in memory) are zombies
 * and excluded.
 */
export function getActiveSessions(
  sessions: Session[],
  activeSessionIds?: Set<string>,
): StatsActiveSession[] {
  return sessions
    .filter((s) => {
      if (s.status === "stopped" || s.status === "error") return false;
      // If we have in-memory state, cross-reference — disk-only zombies are excluded
      if (activeSessionIds && !activeSessionIds.has(s.id)) return false;
      return true;
    })
    .map((s) => ({
      id: s.id,
      status: s.status,
      model: s.model,
      cost: round2(s.cost),
      name: s.name,
      firstMessage: s.firstMessage,
      workspaceName: s.workspaceName,
      thinkingLevel: s.thinkingLevel,
      contextTokens: s.contextTokens,
      contextWindow: s.contextWindow,
      createdAt: s.createdAt,
    }));
}

// ─── Aggregation (pure) ───

export interface AggregateInput {
  sessions: Session[];
  workspaces: Workspace[];
  rangeDays: number;
  now?: number; // injectable for testing
  tzOffsetMin?: number; // client timezone offset in minutes (default 0 = UTC)
}

export interface AggregateResult {
  daily: StatsDailyEntry[];
  modelBreakdown: StatsModelBreakdown[];
  workspaceBreakdown: StatsWorkspaceBreakdown[];
  totals: StatsTotals;
}

/** The sessions created in the last `rangeDays` before `now` (`Infinity`: every one). */
function createdWithin(sessions: Session[], rangeDays: number, now: number): Session[] {
  const cutoff = now - rangeDays * 24 * 60 * 60 * 1000;
  return sessions.filter((s) => s.createdAt >= cutoff);
}

export function aggregateStats(input: AggregateInput): AggregateResult {
  const now = input.now ?? Date.now();
  const tzOffsetMin = input.tzOffsetMin ?? 0;

  const inRange = createdWithin(input.sessions, input.rangeDays, now);

  // Build workspace name map
  const wsNames = new Map<string, string>();
  for (const w of input.workspaces) {
    wsNames.set(w.id, w.name);
  }

  // ─── Daily ───
  const dailyMap = new Map<
    string,
    { sessions: number; cost: number; tokens: number; byModel: Map<string, StatsDailyModelEntry> }
  >();

  // ─── Model ───
  const modelMap = new Map<
    string,
    {
      sessions: number;
      cost: number;
      tokens: number;
      inputTokens: number;
      cacheRead: number;
      cacheWrite: number;
      /** false when every session resolved cacheWrite as unsupported. */
      cacheWriteApplicable: boolean;
    }
  >();

  // ─── Workspace ───
  const wsMap = new Map<string, { sessions: number; cost: number }>();

  // ─── Totals ───
  let totalSessions = 0;
  let totalCost = 0;
  let totalTokens = 0;

  for (const s of inRange) {
    const date = toDateString(s.createdAt, tzOffsetMin);
    const model = s.model ?? "unknown";
    const cost = s.cost ?? 0;
    const tokens = sessionTokens(s);

    totalSessions++;
    totalCost += cost;
    totalTokens += tokens;

    // Daily
    let day = dailyMap.get(date);
    if (!day) {
      day = { sessions: 0, cost: 0, tokens: 0, byModel: new Map() };
      dailyMap.set(date, day);
    }
    day.sessions++;
    day.cost += cost;
    day.tokens += tokens;

    let dayModel = day.byModel.get(model);
    if (!dayModel) {
      dayModel = { sessions: 0, cost: 0, tokens: 0 };
      day.byModel.set(model, dayModel);
    }
    dayModel.sessions++;
    dayModel.cost += cost;
    dayModel.tokens += tokens;

    // Model
    let m = modelMap.get(model);
    if (!m) {
      m = {
        sessions: 0,
        cost: 0,
        tokens: 0,
        inputTokens: 0,
        cacheRead: 0,
        cacheWrite: 0,
        cacheWriteApplicable: false,
      };
      modelMap.set(model, m);
    }
    m.sessions++;
    m.cost += cost;
    m.tokens += tokens;
    m.inputTokens += s.tokens?.input ?? 0;
    m.cacheRead += s.tokens?.cacheRead ?? 0;
    const resolvedCacheWrite = resolveCacheWriteForModelBreakdown(s.model, s.tokens);
    if (resolvedCacheWrite.source !== "unsupported" && resolvedCacheWrite.value !== null) {
      m.cacheWriteApplicable = true;
      m.cacheWrite += resolvedCacheWrite.value;
    }

    // Workspace
    const wsId = s.workspaceId ?? "unknown";
    let ws = wsMap.get(wsId);
    if (!ws) {
      ws = { sessions: 0, cost: 0 };
      wsMap.set(wsId, ws);
    }
    ws.sessions++;
    ws.cost += cost;
  }

  // ─── Format daily (sorted ascending) ───
  const daily: StatsDailyEntry[] = [...dailyMap.entries()]
    .sort(([a], [b]) => a.localeCompare(b))
    .map(([date, d]) => ({
      date,
      sessions: d.sessions,
      cost: round2(d.cost),
      tokens: d.tokens,
      byModel: Object.fromEntries(
        [...d.byModel.entries()].map(([model, entry]) => [
          model,
          { sessions: entry.sessions, cost: round2(entry.cost), tokens: entry.tokens },
        ]),
      ),
    }));

  // ─── Format model breakdown (sorted by cost desc) ───
  const modelBreakdown: StatsModelBreakdown[] = [...modelMap.entries()]
    .sort(([, a], [, b]) => b.cost - a.cost)
    .map(([model, m]) => ({
      model,
      sessions: m.sessions,
      cost: round2(m.cost),
      tokens: m.tokens,
      inputTokens: m.inputTokens,
      cacheRead: m.cacheRead,
      cacheWrite: m.cacheWriteApplicable ? m.cacheWrite : null,
      share: totalCost > 0 ? round2(m.cost / totalCost) : 0,
    }));

  // ─── Format workspace breakdown (sorted by cost desc) ───
  const workspaceBreakdown: StatsWorkspaceBreakdown[] = [...wsMap.entries()]
    .sort(([, a], [, b]) => b.cost - a.cost)
    .map(([id, w]) => ({
      id,
      name: wsNames.get(id) ?? id,
      sessions: w.sessions,
      cost: round2(w.cost),
    }));

  return {
    daily,
    modelBreakdown,
    workspaceBreakdown,
    totals: {
      sessions: totalSessions,
      cost: round2(totalCost),
      tokens: totalTokens,
    },
  };
}

// ─── Daily detail aggregation ───

export function aggregateDailyDetail(
  sessions: Session[],
  date: string,
  tzOffsetMin: number = 0,
): DailyDetailResult {
  // Compute day boundaries in UTC for the given local date.
  // Local midnight = UTC midnight - tzOffsetMin.
  const baseUTC = new Date(date + "T00:00:00.000Z").getTime();
  const dayStart = baseUTC - tzOffsetMin * 60_000;
  const dayEnd = dayStart + 24 * 60 * 60 * 1000 - 1;

  const inDay = sessions.filter((s) => s.createdAt >= dayStart && s.createdAt <= dayEnd);

  // Hourly buckets
  const hourlyMap = new Map<
    number,
    { sessions: number; cost: number; tokens: number; byModel: Map<string, StatsDailyModelEntry> }
  >();

  let totalSessions = 0;
  let totalCost = 0;
  let totalTokens = 0;

  for (const s of inDay) {
    // Shift to local time, then extract hour via UTC methods
    const hour = new Date(s.createdAt + tzOffsetMin * 60_000).getUTCHours();
    const model = s.model ?? "unknown";
    const cost = s.cost ?? 0;
    const tokens = sessionTokens(s);

    totalSessions++;
    totalCost += cost;
    totalTokens += tokens;

    let bucket = hourlyMap.get(hour);
    if (!bucket) {
      bucket = { sessions: 0, cost: 0, tokens: 0, byModel: new Map() };
      hourlyMap.set(hour, bucket);
    }
    bucket.sessions++;
    bucket.cost += cost;
    bucket.tokens += tokens;

    let modelEntry = bucket.byModel.get(model);
    if (!modelEntry) {
      modelEntry = { sessions: 0, cost: 0, tokens: 0 };
      bucket.byModel.set(model, modelEntry);
    }
    modelEntry.sessions++;
    modelEntry.cost += cost;
    modelEntry.tokens += tokens;
  }

  // Sparse hourly array sorted by hour
  const hourly: StatsDailyHourlyEntry[] = [...hourlyMap.entries()]
    .sort(([a], [b]) => a - b)
    .map(([hour, h]) => ({
      hour,
      sessions: h.sessions,
      cost: round2(h.cost),
      tokens: h.tokens,
      byModel: Object.fromEntries(
        [...h.byModel.entries()].map(([model, entry]) => [
          model,
          { sessions: entry.sessions, cost: round2(entry.cost), tokens: entry.tokens },
        ]),
      ),
    }));

  const sessionList = sessionsByCreation(inDay);

  return {
    date,
    totals: {
      sessions: totalSessions,
      cost: round2(totalCost),
      tokens: totalTokens,
    },
    hourly,
    sessions: sessionList,
  };
}

/** Sessions oldest first, as a day's detail lists them. */
function sessionsByCreation(sessions: Session[]): StatsDailySession[] {
  return sessions
    .slice()
    .sort((a, b) => a.createdAt - b.createdAt)
    .map((s) => ({
      id: s.id,
      name: s.name,
      model: s.model,
      cost: round2(s.cost ?? 0),
      tokens: sessionTokens(s),
      createdAt: s.createdAt,
      workspaceName: s.workspaceName,
      status: s.status,
    }));
}

// ─── Usage for plugins ───

/** What a plugin's filter reads of a stored session: the keys a Usage read narrows by. */
export interface UsageSessionKey {
  readonly model?: string;
  readonly workspaceId?: string;
  /** Its workspace's name now; absent once the workspace is gone. */
  readonly workspaceName?: string;
}

/** The sessions a Usage read counts: those `keep` keeps, or every one without it. */
interface UsageFilter {
  readonly keep?: (session: UsageSessionKey) => boolean;
}

/**
 * The server's token and cost usage as built-in plugins reach it (`oppiHost().usage()`): what
 * `GET /server/stats` and `GET /server/stats/daily/{date}` aggregate, over the sessions a filter
 * keeps. A session counts once, on the local day it was created, `tzOffsetMin` from UTC as the
 * routes read `tz`.
 */
export interface OppiUsageHost {
  /** The days, models, workspaces and totals of the last `rangeDays` (`Infinity`: every session). */
  stats(
    query: UsageFilter & { readonly rangeDays: number; readonly tzOffsetMin: number },
  ): AggregateResult;
  /** One local day (`YYYY-MM-DD`): its hours and its sessions. */
  day(
    query: UsageFilter & { readonly date: string; readonly tzOffsetMin: number },
  ): DailyDetailResult;
  /** The sessions of the last `rangeDays` (`Infinity`: every one), oldest first, as `day` lists them. */
  sessions(query: UsageFilter & { readonly rangeDays: number }): StatsDailySession[];
}

/** The running server's usage for plugins; one process-wide slot like the Server Metrics one. */
let usageServed: OppiUsageHost | undefined;

export function usageForPlugins(): OppiUsageHost | undefined {
  return usageServed;
}

/** Serves the sessions and workspaces `store` lists, which the stats routes read, to plugins. */
export function serveUsageToPlugins(store: {
  listSessions(): Session[];
  listWorkspaces(): Workspace[];
}): void {
  const kept = ({ keep }: UsageFilter): Session[] => {
    const sessions = store.listSessions();
    return keep ? sessions.filter((session) => keep(session)) : sessions;
  };
  usageServed = {
    stats: (query) =>
      aggregateStats({
        sessions: kept(query),
        workspaces: store.listWorkspaces(),
        rangeDays: query.rangeDays,
        tzOffsetMin: query.tzOffsetMin,
      }),
    day: (query) => aggregateDailyDetail(kept(query), query.date, query.tzOffsetMin),
    sessions: (query) =>
      sessionsByCreation(createdWithin(kept(query), query.rangeDays, Date.now())),
  };
}
