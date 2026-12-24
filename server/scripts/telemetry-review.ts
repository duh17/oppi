#!/usr/bin/env bun

/**
 * Oppi telemetry review — reads v2 telemetry event files (`app-events-*.jsonl`,
 * `server-events-*.jsonl`), computes percentiles per event field, flags SLO
 * violations, and provides dictation-focused, model-routing, and HTTP views.
 *
 * Units, groups, and SLOs come from the telemetry catalog
 * (`server/src/telemetry/catalog.ts`). Each event field is one series named
 * `<event>.<field>` (`app.session_load.duration_ms`). An SLO with a `where`
 * filter keeps only matching events in that field's series. SLO status is per
 * device family (server series once): devices are never pooled into one verdict.
 * Foreground minutes for per-minute SLOs come from the catalog's foreground clock.
 * Ingest stores every refused upload event as `server.telemetry_dropped` with the
 * client's build and device; a device whose events for an SLO were dropped in the
 * window reads `missing` there, not ok, and the drops are listed by event, reason,
 * build, and device.
 *
 * `--models` is read-only operational telemetry: success is not accepted-task
 * correctness. `--http` breaks `server.http_request` down by method and path
 * pattern. Missing provider/model or runtime stays in an explicit untagged bucket.
 */

import { existsSync, mkdirSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";

import { isRecord } from "../src/shared/json-shape.ts";
import {
  EVENT_DEFS,
  FOREGROUND_CLOCK,
  fieldSpec,
  type EventDef,
  type SloSpec,
} from "../src/telemetry/catalog.ts";
import { GROUPS } from "../src/telemetry/groups.ts";
import { tagsMatch } from "../src/telemetry/validate.ts";
import { buildLabel } from "./build-label.ts";
import { deviceFamily, parseDeviceFamily, type DeviceFamily } from "./device-family.ts";

type SloKind = "tm99" | "p1" | "per_minute" | "share";

interface SloThreshold {
  kind: SloKind;
  /** Pass at or below it; `p1` passes at or above it. */
  limit: number;
  /** `per_minute` and `share` count values above this. */
  over?: number;
  label: string;
  group: string;
  short: string;
  /** Unit of the SLO value: the field's unit, `per_min`, or `share`. */
  displayUnit: string;
  /** Matching samples are judged in a scope `<device> <as>` against `limit`. */
  split?: SloSpec["split"];
}

/** One stored v2 event inside the review window. */
export interface LoadedRecord {
  ts: number;
  name: string;
  fields: Record<string, number>;
  tags: Record<string, string>;
  sessionId?: string;
  buildNumber?: string;
  appVersion?: string;
  /** Git commit of the app build (`client.gitCommit`). */
  gitCommit?: string;
  /** A Debug-configuration build (`client.debugBuild`). */
  debugBuild?: boolean;
  /** One app launch (`client.bootId`); a new value on every process start. */
  bootId?: string;
  /** iPhone, iPad, Mac, or Other for client events; absent on server events. */
  device?: DeviceFamily;
}

/** One field value of one event: a point in the `<event>.<field>` series. */
interface LoadedSample {
  ts: number;
  metric: string;
  value: number;
  unit: string;
  tags?: Record<string, string>;
  bootId?: string;
  device?: DeviceFamily;
}

interface MetricBucket {
  vals: number[];
  unit: string;
}

interface MetricStats {
  count: number;
  tm99: number;
  p50: number;
  p95: number;
  p99: number;
  max: number;
}

/**
 * One device's verdict on one SLO; `device` is `server` for server series. `missing`: the
 * device's events for the SLO were dropped at ingest (`dropped` of them), so a passing value
 * cannot be trusted; an over value stays `over`. `value` is null when nothing was left to judge.
 */
interface SloDeviceResult extends MetricStats {
  device: string;
  value: number | null;
  status: "pass" | "over" | "missing";
  /** A split scope's own limit (`<device> <as>`); absent where the SLO's limit applies. */
  limit?: number;
  dropped?: number;
}

interface MetricResult extends MetricStats {
  unit: string;
  slo: { kind: SloKind; limit: number; over?: number; unit: string } | null;
  group: string;
  /** Worst device verdict (over, then missing); `no_data` when no device could be judged. */
  status: "pass" | "over" | "missing" | "no_slo" | "no_data";
  /** Per-device verdicts of an SLO series. */
  devices: SloDeviceResult[];
}

interface BuildInfo {
  version: string;
  samples: number;
  firstSeen: number;
  lastSeen: number;
}

/** Upload events ingest refused, summed per event, reason, build, and device. */
export interface DropRow {
  event: string;
  reason: string;
  /** `build@commit` (`buildLabel`). */
  build: string;
  device: string;
  count: number;
}

interface LoadResult {
  values: Record<string, MetricBucket>;
  byBuild: Record<string, Record<string, MetricBucket>>;
  buildSummary: Record<string, BuildInfo>;
  samples: LoadedSample[];
  records: LoadedRecord[];
  /** `server.telemetry_dropped` records, kept out of `records` and the series. */
  drops: DropRow[];
  /** Foreground minutes per device family, from the catalog's foreground clock. */
  foregroundMinutes: Record<string, number>;
  /** Events read inside the window. */
  totalSamples: number;
  filesRead: number;
}

interface DictationErrorSummary {
  attempts: number;
  errors: number;
  setupErrors: number;
  captureErrors: number;
  errorRate: number | null;
}

interface BreakdownEntry {
  sampleCount: number;
  metrics: Record<string, MetricResult>;
  dictationErrors?: DictationErrorSummary;
}

interface BreakdownSection {
  tag: string;
  values: Record<string, BreakdownEntry>;
}

interface ReviewSummary {
  days: number;
  totalSamples: number;
  filesRead: number;
  violations: number;
  sloMetricCount: number;
  /**
   * Counts per (SLO, device); `missing` is an SLO no device could be judged on, or a
   * device whose events for it were dropped.
   */
  groups: Record<string, { pass: number; over: number; missing: number }>;
  statusBasis: "slo_per_device";
  /** Client events per device family (`--device` narrows them to one). */
  devices: Record<string, number>;
  /** The builds (`build@commit`) each device's verdicts were judged on. */
  deviceBuilds: Record<string, string[]>;
  /** The release candidate commit when `--commit` narrowed client events to it. */
  commit?: string;
}

interface DictationConfigSummary {
  sttProvider: string;
  sttModel: string;
  sttEndpoint: string;
  llmCorrectionEnabled: boolean;
  llmModel: string;
}

interface DictationAssetModelSummary {
  sessions: number;
  totalDurationMs: number;
  totalStorageBytes: number;
  llmCorrectedSessions: number;
}

interface DictationAssetSummary {
  sessions: number;
  totalDurationMs: number;
  totalStorageBytes: number;
  formats: Record<string, number>;
  languages: Record<string, number>;
  models: Record<string, DictationAssetModelSummary>;
}

interface ReviewOutput {
  summary: ReviewSummary;
  metrics: Record<string, MetricResult>;
  builds: Record<string, BuildInfo & { metrics: Record<string, MetricStats & { unit: string }> }>;
  breakdowns: BreakdownSection[];
  /** Refused upload events in the window, largest first. */
  drops: DropRow[];
  dictationAssets: DictationAssetSummary | null;
  dictationConfig: DictationConfigSummary | null;
  fetchedAt: string;
}

interface LatencySummary {
  count: number;
  p50: number;
  p95: number;
}

export interface ModelReviewRow {
  provider: string | null;
  model: string | null;
  samples: number;
  turns: number;
  untagged: boolean;
  ttft: LatencySummary;
  turnDuration: LatencySummary;
  toolDuration: LatencySummary;
  toolCalls: number;
  observedToolResults: number;
  toolCallFrequency: number;
  turnErrorRate: number;
  toolErrorRate: number;
  inputTokens: number;
  outputTokens: number;
  costUsd: number;
  totalCostPerToolStartUsd: number | null;
  totalOutputTokensPerToolStart: number | null;
}

export interface ModelToolReviewRow {
  provider: string | null;
  model: string | null;
  tool: string;
  calls: number;
  frequency: number;
  duration: LatencySummary;
  errors: number;
  errorRate: number;
  untagged: boolean;
}

export interface RuntimeReviewRow {
  runtime: string | null;
  untagged: boolean;
  samples: number;
  turns: number;
  ttft: LatencySummary;
  turnErrorRate: number;
  toolErrorRate: number;
  costUsd: number;
}

export interface ModelsReviewOutput {
  days: number;
  untaggedSamples: number;
  untaggedRuntimeSamples: number;
  note: string;
  models: ModelReviewRow[];
  modelTools: ModelToolReviewRow[];
  runtimes: RuntimeReviewRow[];
}

const MODELS_REVIEW_NOTE =
  "Operational success is not accepted-task correctness. These rows measure observed routing latency and mechanical tool/turn outcomes, not whether the agent completed the user's task.";

const MODEL_REVIEW_EVENTS = new Set([
  "server.turn",
  "server.turn_ttft",
  "server.turn_usage",
  "server.tool_call",
]);

const EVENT_FILE_PREFIXES = ["app-events-", "server-events-"];

/** Ingest's record of refused upload events; it carries the uploading client. */
const DROP_EVENT = "server.telemetry_dropped";

/** `<event>.<field>`. */
export function seriesName(event: string, field: string): string {
  return `${event}.${field}`;
}

function eventDef(name: string): EventDef | undefined {
  return Object.hasOwn(EVENT_DEFS, name) ? EVENT_DEFS[name] : undefined;
}

/** `<event>.<field>` → its event's catalog entry and field. */
function seriesSource(series: string): { event: string; def: EventDef; field: string } | undefined {
  const dot = series.lastIndexOf(".");
  if (dot < 0) return undefined;
  const event = series.slice(0, dot);
  const def = eventDef(event);
  return def ? { event, def, field: series.slice(dot + 1) } : undefined;
}

function sloRule(
  slo: SloSpec,
  fieldUnit: string,
): Pick<SloThreshold, "kind" | "limit" | "over" | "displayUnit"> {
  if ("tm99" in slo) return { kind: "tm99", limit: slo.tm99, displayUnit: fieldUnit };
  if ("p1" in slo) return { kind: "p1", limit: slo.p1, displayUnit: fieldUnit };
  if ("perMinute" in slo) {
    return { kind: "per_minute", limit: slo.perMinute, over: slo.over, displayUnit: "per_min" };
  }
  return { kind: "share", limit: slo.share, over: slo.over, displayUnit: "share" };
}

/** Release SLOs from the catalog, keyed by series, judged per device. */
export const SLO_THRESHOLDS: Record<string, SloThreshold> = Object.fromEntries(
  Object.entries(EVENT_DEFS).flatMap(([event, def]) =>
    (def.slo ?? []).map((slo) => [
      seriesName(event, slo.field),
      {
        ...sloRule(slo, fieldSpec(def.fields[slo.field]!).unit),
        label: slo.label,
        group: GROUPS[def.group].label,
        short: slo.label,
        ...(slo.split ? { split: slo.split } : {}),
      } satisfies SloThreshold,
    ]),
  ),
);

function foregroundMinutesOf(samples: Record<string, number>): Record<string, number> {
  return Object.fromEntries(
    Object.entries(samples).map(([scope, count]) => [
      scope,
      (count * FOREGROUND_CLOCK.seconds) / 60,
    ]),
  );
}

/** The scope a sample's SLO verdict belongs to: its device family, or `server`. */
function sloScope(metric: string, device: DeviceFamily | undefined): string {
  if (metric.startsWith("server.")) return "server";
  return device ?? "unknown";
}

/** The SLO's statistic over sorted values; undefined when it cannot be judged. */
export function sloValue(
  slo: SloThreshold,
  sorted: number[],
  foregroundMinutes: number | undefined,
): number | undefined {
  if (slo.kind === "tm99") return sorted.length > 0 ? trimmedMean99(sorted) : undefined;
  if (slo.kind === "p1") return sorted.length > 0 ? percentile(sorted, 1) : undefined;
  const above = sorted.length - sorted.filter((value) => value <= slo.over!).length;
  if (slo.kind === "share") return sorted.length > 0 ? above / sorted.length : undefined;
  return foregroundMinutes ? above / foregroundMinutes : undefined;
}

function sloPasses(slo: SloThreshold, value: number, limit: number): boolean {
  return slo.kind === "p1" ? value >= limit : value <= limit;
}

/** A split scope's own limit, or undefined where the SLO's limit applies. */
function splitLimit(slo: SloThreshold, scope: string): number | undefined {
  return slo.split && scope.endsWith(` ${slo.split.as}`) ? slo.split.limit : undefined;
}

const DICTATION_COMPARE_METRICS = [
  "app.dictation_setup.total_ms",
  "app.dictation_first_result.duration_ms",
  "app.dictation_end.finalize_ms",
  "app.dictation_end.preview_final_delta_ratio",
  "server.dictation_finalize.stt_ms",
  "server.dictation_finalize.stt_audio_ratio",
] as const;

const DICTATION_BREAKDOWN_METRICS = new Set<string>([
  ...DICTATION_COMPARE_METRICS,
  "server.dictation_finalize.finalize_ms",
]);

function isDictationMetric(metric: string): boolean {
  const group = seriesSource(metric)?.def.group;
  return group === "dictation_ux" || group === "dictation_backend";
}

function shouldIncludeMetric(metric: string, dictationOnly: boolean): boolean {
  return dictationOnly ? isDictationMetric(metric) : true;
}

function pushValue(
  values: Record<string, MetricBucket>,
  metric: string,
  value: number,
  unit: string,
): void {
  if (!values[metric]) values[metric] = { vals: [], unit };
  values[metric].vals.push(value);
}

/** A v2 record of a catalog event, or undefined for anything else. */
function parseRecord(line: string): LoadedRecord | undefined {
  let raw: unknown;
  try {
    raw = JSON.parse(line);
  } catch {
    return undefined;
  }
  if (!isRecord(raw) || raw.v !== 2 || typeof raw.name !== "string") return undefined;
  if (typeof raw.ts !== "number" || !isRecord(raw.fields)) return undefined;
  if (!eventDef(raw.name)) return undefined;
  const fields: Record<string, number> = {};
  for (const [key, value] of Object.entries(raw.fields)) {
    if (typeof value === "number" && Number.isFinite(value)) fields[key] = value;
  }
  const tags: Record<string, string> = {};
  for (const [key, value] of Object.entries(isRecord(raw.tags) ? raw.tags : {})) {
    if (typeof value === "string") tags[key] = value;
  }
  const client = isRecord(raw.client) ? raw.client : undefined;
  const device = client ? deviceFamily(client) : undefined;
  return {
    ts: raw.ts,
    name: raw.name,
    fields,
    tags,
    ...(typeof raw.sessionId === "string" ? { sessionId: raw.sessionId } : {}),
    ...(typeof client?.buildNumber === "string" ? { buildNumber: client.buildNumber } : {}),
    ...(typeof client?.appVersion === "string" ? { appVersion: client.appVersion } : {}),
    ...(typeof client?.gitCommit === "string" ? { gitCommit: client.gitCommit } : {}),
    ...(client?.debugBuild === true ? { debugBuild: true } : {}),
    ...(typeof client?.bootId === "string" ? { bootId: client.bootId } : {}),
    ...(device ? { device } : {}),
  };
}

/**
 * Whether a client build is the release candidate `commit` (7 to 40 hex digits): one
 * names a prefix of the other. A `-dirty` build is never the candidate.
 */
export function isCommit(gitCommit: string | undefined, commit: string): boolean {
  if (!gitCommit || gitCommit.endsWith("-dirty")) return false;
  const [a, b] = [gitCommit.toLowerCase(), commit.toLowerCase()];
  return a.startsWith(b) || b.startsWith(a);
}

/**
 * Load every catalog event of the last `daysBack` days and split it into field
 * series. With `device`, client events from other device families are skipped;
 * with `commit`, client events from other builds are (a device still on an older
 * build cannot fail a release it is not running). Server events stay.
 */
export function loadSamples(
  telemetryDir: string,
  daysBack: number,
  device?: DeviceFamily,
  commit?: string,
): LoadResult {
  const cutoffMs = Date.now() - daysBack * 24 * 60 * 60 * 1_000;
  const values: Record<string, MetricBucket> = {};
  const byBuild: Record<string, Record<string, MetricBucket>> = {};
  const buildSummary: Record<string, BuildInfo> = {};
  const samples: LoadedSample[] = [];
  const records: LoadedRecord[] = [];
  const drops = new Map<string, DropRow>();
  const foregroundSamples: Record<string, number> = {};
  let filesRead = 0;

  let files: string[] = [];
  try {
    files = readdirSync(telemetryDir)
      .filter(
        (file) =>
          EVENT_FILE_PREFIXES.some((prefix) => file.startsWith(prefix)) && file.endsWith(".jsonl"),
      )
      .sort();
  } catch {
    return {
      values,
      byBuild,
      buildSummary,
      samples,
      records,
      drops: [],
      foregroundMinutes: {},
      totalSamples: 0,
      filesRead: 0,
    };
  }

  for (const file of files) {
    const text = readFileSync(join(telemetryDir, file), "utf8");
    filesRead += 1;
    for (const line of text.split("\n")) {
      if (!line.trim()) continue;
      const record = parseRecord(line);
      if (!record || record.ts < cutoffMs) continue;
      if (device && record.device && record.device !== device) continue;
      // A drop record is a client event's stand-in: the commit filter applies to it too.
      const fromClient = record.name.startsWith("app.") || record.name === DROP_EVENT;
      if (commit && fromClient && !isCommit(record.gitCommit, commit)) continue;
      if (record.name === DROP_EVENT) {
        const row: Omit<DropRow, "count"> = {
          event: record.tags.dropped_event ?? "unknown",
          reason: record.tags.drop_reason ?? "unknown",
          build: buildLabel(record),
          device: record.device ?? "unknown",
        };
        const key = [row.event, row.reason, row.build, row.device].join("\u0000");
        const existing = drops.get(key);
        if (existing) existing.count += record.fields.count ?? 0;
        else drops.set(key, { ...row, count: record.fields.count ?? 0 });
        continue;
      }
      records.push(record);
      if (record.name === FOREGROUND_CLOCK.event) {
        const scope = sloScope(record.name, record.device);
        foregroundSamples[scope] = (foregroundSamples[scope] ?? 0) + 1;
      }
      const def = eventDef(record.name)!;
      // Every local install shares one build number, so builds are keyed build@commit (+ debug).
      const build = record.buildNumber ? buildLabel(record) : undefined;
      if (build) {
        if (!buildSummary[build]) {
          buildSummary[build] = {
            version: record.appVersion ?? "?",
            samples: 0,
            firstSeen: record.ts,
            lastSeen: record.ts,
          };
        }
        buildSummary[build].samples += 1;
        buildSummary[build].firstSeen = Math.min(buildSummary[build].firstSeen, record.ts);
        buildSummary[build].lastSeen = Math.max(buildSummary[build].lastSeen, record.ts);
      }

      for (const [field, value] of Object.entries(record.fields)) {
        const fieldDef = def.fields[field];
        if (!fieldDef) continue;
        const slo = def.slo?.find((candidate) => candidate.field === field);
        if (slo && !tagsMatch(slo.where, record.tags)) continue;
        const metric = seriesName(record.name, field);
        const unit = fieldSpec(fieldDef).unit;
        pushValue(values, metric, value, unit);
        samples.push({
          ts: record.ts,
          metric,
          value,
          unit,
          tags: record.tags,
          ...(record.bootId ? { bootId: record.bootId } : {}),
          ...(record.device ? { device: record.device } : {}),
        });
        if (build) {
          if (!byBuild[build]) byBuild[build] = {};
          pushValue(byBuild[build], metric, value, unit);
        }
      }
    }
  }

  return {
    values,
    byBuild,
    buildSummary,
    samples,
    records,
    drops: [...drops.values()].sort((a, b) => b.count - a.count),
    foregroundMinutes: foregroundMinutesOf(foregroundSamples),
    totalSamples: records.length,
    filesRead,
  };
}

function walkJsonFiles(dir: string): string[] {
  const out: string[] = [];
  if (!existsSync(dir)) return out;
  const stack = [dir];
  while (stack.length > 0) {
    const current = stack.pop()!;
    for (const entry of readdirSync(current, { withFileTypes: true })) {
      const full = join(current, entry.name);
      if (entry.isDirectory()) {
        stack.push(full);
      } else if (
        entry.isFile() &&
        entry.name.endsWith(".json") &&
        entry.name !== "dictionary.json"
      ) {
        out.push(full);
      }
    }
  }
  return out.sort();
}

function loadDictationAssetSummary(
  dataDir: string,
  daysBack: number,
): DictationAssetSummary | null {
  const dictationDir = join(dataDir, "dictation");
  const cutoffMs = Date.now() - daysBack * 24 * 60 * 60 * 1_000;
  const summary: DictationAssetSummary = {
    sessions: 0,
    totalDurationMs: 0,
    totalStorageBytes: 0,
    formats: {},
    languages: {},
    models: {},
  };

  for (const file of walkJsonFiles(dictationDir)) {
    let meta: {
      startedAt?: string;
      durationMs?: number;
      language?: string;
      model?: string;
      timing?: { llmCorrectionMs?: number };
    };
    try {
      meta = JSON.parse(readFileSync(file, "utf8"));
    } catch {
      continue;
    }

    const startedMs = meta.startedAt ? Date.parse(meta.startedAt) : NaN;
    if (!Number.isFinite(startedMs) || startedMs < cutoffMs) continue;

    const base = file.replace(/\.json$/, "");
    const audioPath = existsSync(`${base}.flac`)
      ? `${base}.flac`
      : existsSync(`${base}.wav`)
        ? `${base}.wav`
        : null;
    const format = audioPath?.endsWith(".flac")
      ? "flac"
      : audioPath?.endsWith(".wav")
        ? "wav"
        : "missing";
    const storageBytes = audioPath ? statSync(audioPath).size : 0;
    const model = meta.model ?? "unknown";
    const language = meta.language ?? "unknown";

    summary.sessions += 1;
    summary.totalDurationMs += Math.max(0, meta.durationMs ?? 0);
    summary.totalStorageBytes += storageBytes;
    summary.formats[format] = (summary.formats[format] ?? 0) + 1;
    summary.languages[language] = (summary.languages[language] ?? 0) + 1;
    if (!summary.models[model]) {
      summary.models[model] = {
        sessions: 0,
        totalDurationMs: 0,
        totalStorageBytes: 0,
        llmCorrectedSessions: 0,
      };
    }
    summary.models[model].sessions += 1;
    summary.models[model].totalDurationMs += Math.max(0, meta.durationMs ?? 0);
    summary.models[model].totalStorageBytes += storageBytes;
    if ((meta.timing?.llmCorrectionMs ?? 0) > 0) summary.models[model].llmCorrectedSessions += 1;
  }

  return summary.sessions > 0 ? summary : null;
}

function loadDictationConfigSummary(dataDir: string): DictationConfigSummary | null {
  const configPath = join(dataDir, "config.json");
  if (!existsSync(configPath)) return null;
  try {
    const raw = JSON.parse(readFileSync(configPath, "utf8")) as { asr?: Record<string, unknown> };
    const asr = raw.asr;
    if (!asr || typeof asr !== "object") return null;
    return {
      sttProvider: typeof asr.sttProvider === "string" ? asr.sttProvider : "mlx-server",
      sttModel: typeof asr.sttModel === "string" ? asr.sttModel : "unknown",
      sttEndpoint: typeof asr.sttEndpoint === "string" ? asr.sttEndpoint : "unknown",
      llmCorrectionEnabled: asr.llmCorrectionEnabled === true,
      llmModel: typeof asr.llmModel === "string" ? asr.llmModel : "unknown",
    };
  } catch {
    return null;
  }
}

export function percentile(sorted: number[], p: number): number {
  if (sorted.length === 0) return 0;
  const idx = Math.min(Math.floor((sorted.length * p) / 100), sorted.length - 1);
  return sorted[idx];
}

export function trimmedMean99(sorted: number[]): number {
  if (sorted.length === 0) return 0;
  const cutIdx = Math.max(1, Math.floor(sorted.length * 0.99));
  let sum = 0;
  for (let i = 0; i < cutIdx; i++) sum += sorted[i];
  return sum / cutIdx;
}

export function computeStats(vals: number[]): MetricStats {
  const sorted = [...vals].sort((a, b) => a - b);
  return {
    count: sorted.length,
    tm99: trimmedMean99(sorted),
    p50: percentile(sorted, 50),
    p95: percentile(sorted, 95),
    p99: percentile(sorted, 99),
    max: sorted[sorted.length - 1] ?? 0,
  };
}

/** Nearest-rank percentile using ceil(p/100 * n). Better small-n p50 than floor. */
function routingPercentile(sorted: number[], p: number): number {
  if (sorted.length === 0) return 0;
  const idx = Math.max(0, Math.ceil((sorted.length * p) / 100) - 1);
  return sorted[Math.min(idx, sorted.length - 1)];
}

function latencySummary(vals: number[]): LatencySummary {
  if (vals.length === 0) return { count: 0, p50: 0, p95: 0 };
  const sorted = [...vals].sort((a, b) => a - b);
  return {
    count: sorted.length,
    p50: routingPercentile(sorted, 50),
    p95: routingPercentile(sorted, 95),
  };
}

function ratio(numerator: number, denominator: number): number {
  if (denominator <= 0) return 0;
  return numerator / denominator;
}

function modelRoutingKey(provider: string | null, model: string | null): string {
  if (!provider || !model) return "untagged";
  return `${provider}\0${model}`;
}

function runtimeIdentity(tags: Record<string, string> | undefined): {
  runtime: string | null;
  untagged: boolean;
  key: string;
} {
  const runtime = tags?.runtime?.trim() || null;
  if (!runtime) return { runtime: null, untagged: true, key: "untagged" };
  return { runtime, untagged: false, key: runtime };
}

interface RuntimeAccumulator {
  runtime: string | null;
  untagged: boolean;
  samples: number;
  ttft: number[];
  turnDuration: number[];
  turnErrors: number;
  toolResults: number;
  toolErrors: number;
  costMicrodollars: number;
}

function emptyRuntimeAccumulator(identity: ReturnType<typeof runtimeIdentity>): RuntimeAccumulator {
  return {
    runtime: identity.runtime,
    untagged: identity.untagged,
    samples: 0,
    ttft: [],
    turnDuration: [],
    turnErrors: 0,
    toolResults: 0,
    toolErrors: 0,
    costMicrodollars: 0,
  };
}

function routingIdentity(tags: Record<string, string> | undefined): {
  provider: string | null;
  model: string | null;
  untagged: boolean;
  key: string;
} {
  const provider = tags?.provider?.trim() || null;
  const model = tags?.model?.trim() || null;
  if (!provider || !model) {
    return { provider: null, model: null, untagged: true, key: modelRoutingKey(null, null) };
  }
  return { provider, model, untagged: false, key: modelRoutingKey(provider, model) };
}

interface ModelAccumulator {
  provider: string | null;
  model: string | null;
  untagged: boolean;
  samples: number;
  ttft: number[];
  turnDuration: number[];
  toolDuration: number[];
  turnErrors: number;
  turnToolCalls: number;
  toolResults: number;
  toolErrors: number;
  inputTokens: number;
  outputTokens: number;
  costMicrodollars: number;
}

interface ModelToolAccumulator {
  provider: string | null;
  model: string | null;
  tool: string;
  untagged: boolean;
  duration: number[];
  calls: number;
  errors: number;
}

function emptyModelAccumulator(identity: ReturnType<typeof routingIdentity>): ModelAccumulator {
  return {
    provider: identity.provider,
    model: identity.model,
    untagged: identity.untagged,
    samples: 0,
    ttft: [],
    turnDuration: [],
    toolDuration: [],
    turnErrors: 0,
    turnToolCalls: 0,
    toolResults: 0,
    toolErrors: 0,
    inputTokens: 0,
    outputTokens: 0,
    costMicrodollars: 0,
  };
}

export function reviewModels(data: LoadResult, options: { days: number }): ModelsReviewOutput {
  const models = new Map<string, ModelAccumulator>();
  const modelTools = new Map<string, ModelToolAccumulator>();
  const runtimes = new Map<string, RuntimeAccumulator>();
  let untaggedSamples = 0;
  let untaggedRuntimeSamples = 0;

  for (const record of data.records) {
    if (!MODEL_REVIEW_EVENTS.has(record.name)) continue;
    const { fields, tags } = record;
    const identity = routingIdentity(tags);
    if (identity.untagged) untaggedSamples += 1;
    const runtime = runtimeIdentity(tags);
    if (runtime.untagged) untaggedRuntimeSamples += 1;
    const runtimeRow = runtimes.get(runtime.key) ?? emptyRuntimeAccumulator(runtime);
    const modelRow = models.get(identity.key) ?? emptyModelAccumulator(identity);
    runtimeRow.samples += 1;
    modelRow.samples += 1;

    switch (record.name) {
      case "server.turn_ttft":
        if (fields.duration_ms !== undefined) {
          runtimeRow.ttft.push(fields.duration_ms);
          modelRow.ttft.push(fields.duration_ms);
        }
        break;
      case "server.turn": {
        if (fields.duration_ms !== undefined) {
          runtimeRow.turnDuration.push(fields.duration_ms);
          modelRow.turnDuration.push(fields.duration_ms);
        }
        modelRow.turnToolCalls += Math.max(0, fields.tool_calls ?? 0);
        if (tags.status === "error") {
          runtimeRow.turnErrors += 1;
          modelRow.turnErrors += 1;
        }
        break;
      }
      case "server.turn_usage": {
        const cost = Math.max(0, fields.cost_usd_micros ?? 0);
        runtimeRow.costMicrodollars += cost;
        modelRow.costMicrodollars += cost;
        modelRow.inputTokens += Math.max(0, fields.input_tokens ?? 0);
        modelRow.outputTokens += Math.max(0, fields.output_tokens ?? 0);
        break;
      }
      case "server.tool_call": {
        const failed = tags.status === "error";
        runtimeRow.toolResults += 1;
        modelRow.toolResults += 1;
        if (failed) {
          runtimeRow.toolErrors += 1;
          modelRow.toolErrors += 1;
        }
        if (fields.duration_ms !== undefined) modelRow.toolDuration.push(fields.duration_ms);

        const tool = tags.tool?.trim() || "unknown";
        const toolKey = `${identity.key}\0${tool}`;
        const toolRow =
          modelTools.get(toolKey) ??
          ({
            provider: identity.provider,
            model: identity.model,
            tool,
            untagged: identity.untagged,
            duration: [],
            calls: 0,
            errors: 0,
          } satisfies ModelToolAccumulator);
        if (fields.duration_ms !== undefined) toolRow.duration.push(fields.duration_ms);
        toolRow.calls += 1;
        if (failed) toolRow.errors += 1;
        modelTools.set(toolKey, toolRow);
        break;
      }
    }
    runtimes.set(runtime.key, runtimeRow);
    models.set(identity.key, modelRow);
  }

  const modelRows = [...models.values()]
    .map((row) => {
      const turns = row.turnDuration.length;
      return {
        provider: row.provider,
        model: row.model,
        samples: row.samples,
        turns,
        untagged: row.untagged,
        ttft: latencySummary(row.ttft),
        turnDuration: latencySummary(row.turnDuration),
        toolDuration: latencySummary(row.toolDuration),
        toolCalls: row.turnToolCalls,
        observedToolResults: row.toolResults,
        toolCallFrequency: ratio(row.turnToolCalls, turns),
        turnErrorRate: ratio(row.turnErrors, turns),
        toolErrorRate: ratio(row.toolErrors, row.toolResults),
        inputTokens: row.inputTokens,
        outputTokens: row.outputTokens,
        costUsd: row.costMicrodollars / 1_000_000,
        totalCostPerToolStartUsd:
          row.turnToolCalls > 0 ? row.costMicrodollars / 1_000_000 / row.turnToolCalls : null,
        totalOutputTokensPerToolStart:
          row.turnToolCalls > 0 ? row.outputTokens / row.turnToolCalls : null,
      } satisfies ModelReviewRow;
    })
    .sort((a, b) => {
      if (a.untagged !== b.untagged) return a.untagged ? 1 : -1;
      return b.samples - a.samples;
    });

  const turnsByModel = new Map(
    modelRows.map((row) => [modelRoutingKey(row.provider, row.model), row.turns]),
  );

  const modelToolRows = [...modelTools.values()]
    .map((row) => {
      const turns = turnsByModel.get(modelRoutingKey(row.provider, row.model)) ?? 0;
      return {
        provider: row.provider,
        model: row.model,
        tool: row.tool,
        calls: row.calls,
        frequency: ratio(row.calls, turns),
        duration: latencySummary(row.duration),
        errors: row.errors,
        errorRate: ratio(row.errors, row.calls),
        untagged: row.untagged,
      } satisfies ModelToolReviewRow;
    })
    .sort((a, b) => {
      if (a.untagged !== b.untagged) return a.untagged ? 1 : -1;
      return b.calls - a.calls || a.tool.localeCompare(b.tool);
    });

  const runtimeRows = [...runtimes.values()]
    .map((row) => {
      const turns = row.turnDuration.length;
      return {
        runtime: row.runtime,
        untagged: row.untagged,
        samples: row.samples,
        turns,
        ttft: latencySummary(row.ttft),
        turnErrorRate: ratio(row.turnErrors, turns),
        toolErrorRate: ratio(row.toolErrors, row.toolResults),
        costUsd: row.costMicrodollars / 1_000_000,
      } satisfies RuntimeReviewRow;
    })
    .sort((a, b) => {
      if (a.untagged !== b.untagged) return a.untagged ? 1 : -1;
      return b.costUsd - a.costUsd || b.samples - a.samples;
    });

  return {
    days: options.days,
    untaggedSamples,
    untaggedRuntimeSamples,
    note: MODELS_REVIEW_NOTE,
    models: modelRows,
    modelTools: modelToolRows,
    runtimes: runtimeRows,
  };
}

function formatModelLabel(provider: string | null, model: string | null): string {
  if (!provider || !model) return "untagged";
  return `${provider}/${model}`;
}

function formatUsd(value: number | null): string {
  if (value == null) return "—";
  if (value < 0.01) return `$${value.toFixed(4)}`;
  return `$${value.toFixed(2)}`;
}

export function formatModelsReview(
  result: ModelsReviewOutput,
  options: { noColor?: boolean } = {},
): string {
  const c = makeColors(!options.noColor);
  const lines: string[] = [];
  lines.push(`${c.bold}Model routing telemetry${c.reset} ${c.dim}${result.days}d${c.reset}`);
  lines.push(`  ${c.dim}${result.note}${c.reset}`);
  lines.push(
    `  Historical untagged samples: ${result.untaggedSamples} (pre-tag or missing provider/model)`,
  );
  lines.push(
    `  Historical untagged runtime samples: ${result.untaggedRuntimeSamples} (pre-tag or missing runtime)`,
  );
  lines.push("");
  lines.push(`${c.bold}${c.cyan}By runtime${c.reset}`);
  lines.push(
    `  ${"Runtime".padEnd(12)} ${"samples".padStart(7)} ${"turns".padStart(6)} ${"ttft p50/p95".padStart(16)} ${"cost".padStart(10)} ${"turn err".padStart(8)} ${"tool err".padStart(8)}`,
  );
  if (result.runtimes.length === 0) {
    lines.push(`  ${c.dim}no routing samples${c.reset}`);
  } else {
    for (const row of result.runtimes) {
      const label = row.runtime ?? "untagged";
      const ttft =
        row.ttft.count > 0
          ? `${fmtValue(row.ttft.p50, "ms")}/${fmtValue(row.ttft.p95, "ms")}`
          : "—";
      lines.push(
        `  ${label.slice(0, 12).padEnd(12)} ${String(row.samples).padStart(7)} ${String(row.turns).padStart(6)} ${ttft.padStart(16)} ${formatUsd(row.costUsd).padStart(10)} ${fmtPercent(row.turnErrorRate).padStart(8)} ${fmtPercent(row.toolErrorRate).padStart(8)}`,
      );
    }
  }
  lines.push("");
  lines.push(`${c.bold}${c.cyan}By model${c.reset}`);
  lines.push(
    `  ${"Model".padEnd(32)} ${"turns".padStart(6)} ${"ttft p50/p95".padStart(16)} ${"turn p50/p95".padStart(16)} ${"tool p50/p95".padStart(16)} ${"calls".padStart(6)} ${"freq".padStart(6)} ${"Total$/call".padStart(10)} ${"TotalOut/call".padStart(13)} ${"turn err".padStart(8)} ${"tool err".padStart(8)}`,
  );
  for (const row of result.models) {
    const label = formatModelLabel(row.provider, row.model);
    const ttft =
      row.ttft.count > 0 ? `${fmtValue(row.ttft.p50, "ms")}/${fmtValue(row.ttft.p95, "ms")}` : "—";
    const turn =
      row.turnDuration.count > 0
        ? `${fmtValue(row.turnDuration.p50, "ms")}/${fmtValue(row.turnDuration.p95, "ms")}`
        : "—";
    const tool =
      row.toolDuration.count > 0
        ? `${fmtValue(row.toolDuration.p50, "ms")}/${fmtValue(row.toolDuration.p95, "ms")}`
        : "—";
    lines.push(
      `  ${label.slice(0, 32).padEnd(32)} ${String(row.turns).padStart(6)} ${ttft.padStart(16)} ${turn.padStart(16)} ${tool.padStart(16)} ${String(row.toolCalls).padStart(6)} ${row.toolCallFrequency.toFixed(2).padStart(6)} ${formatUsd(row.totalCostPerToolStartUsd).padStart(10)} ${(row.totalOutputTokensPerToolStart == null ? "—" : fmtValue(row.totalOutputTokensPerToolStart, "count")).padStart(13)} ${fmtPercent(row.turnErrorRate).padStart(8)} ${fmtPercent(row.toolErrorRate).padStart(8)}`,
    );
  }
  lines.push("");
  lines.push(`${c.bold}${c.cyan}By model + tool${c.reset}`);
  lines.push(
    `  ${"Model".padEnd(28)} ${"Tool".padEnd(16)} ${"calls".padStart(6)} ${"freq".padStart(6)} ${"p50".padStart(8)} ${"p95".padStart(8)} ${"errors".padStart(7)} ${"err%".padStart(7)}`,
  );
  for (const row of result.modelTools) {
    const label = formatModelLabel(row.provider, row.model);
    const p50 = row.duration.count > 0 ? fmtValue(row.duration.p50, "ms") : "—";
    const p95 = row.duration.count > 0 ? fmtValue(row.duration.p95, "ms") : "—";
    lines.push(
      `  ${label.slice(0, 28).padEnd(28)} ${row.tool.slice(0, 16).padEnd(16)} ${String(row.calls).padStart(6)} ${row.frequency.toFixed(2).padStart(6)} ${p50.padStart(8)} ${p95.padStart(8)} ${String(row.errors).padStart(7)} ${fmtPercent(row.errorRate).padStart(7)}`,
    );
  }
  return lines.join("\n");
}

export const HTTP_REVIEW_NOTE =
  "server.http_request rows are raw events, not aggregated buckets. Fast successful routine routes are omitted, so the count is not request volume. A streamed response (response_body=streamed: spoken audio, a piped file) counts its first_byte_ms, the wait, not how long it streamed. error_rate is the share of requests with status_code >= 400. Response-byte p50/p90 use the same nearest-rank percentile as latency; max is the largest response; WebSocket upgrades and unmeasurable bodies carry no bytes.";

export interface HttpRouteReviewRow {
  method: string;
  pathPattern: string;
  samples: number;
  p50: number | null;
  p90: number | null;
  p99: number | null;
  errors: number;
  errorRate: number;
  byteSamples: number;
  bytesP50: number | null;
  bytesP90: number | null;
  bytesMax: number | null;
}

export interface HttpReviewOutput {
  days: number;
  samples: number;
  note: string;
  routes: HttpRouteReviewRow[];
}

function httpStatusCode(tags: Record<string, string> | undefined): number {
  const raw = tags?.status_code;
  if (!raw) return 0;
  const parsed = Number.parseInt(raw, 10);
  return Number.isFinite(parsed) ? parsed : 0;
}

function nullablePercentile(sorted: number[], p: number): number | null {
  if (sorted.length === 0) return null;
  return routingPercentile(sorted, p);
}

export function reviewHttp(data: LoadResult, options: { days: number }): HttpReviewOutput {
  const byRoute = new Map<
    string,
    { method: string; pathPattern: string; latency: number[]; errors: number; bytes: number[] }
  >();

  for (const record of data.records) {
    if (record.name !== "server.http_request") continue;
    const method = record.tags.method?.trim() || "?";
    const pathPattern = record.tags.path_pattern?.trim() || "?";
    const key = `${method}\0${pathPattern}`;
    let row = byRoute.get(key);
    if (!row) {
      row = { method, pathPattern, latency: [], errors: 0, bytes: [] };
      byRoute.set(key, row);
    }
    // A streamed response lasts as long as it streams; its wait is the first byte.
    const duration =
      record.tags.response_body === "streamed"
        ? record.fields.first_byte_ms
        : record.fields.duration_ms;
    if (duration !== undefined) {
      row.latency.push(duration);
      if (httpStatusCode(record.tags) >= 400) row.errors += 1;
    }
    const bytes = record.fields.response_bytes;
    if (bytes !== undefined) row.bytes.push(bytes);
  }

  const routes = [...byRoute.values()]
    .map((row) => {
      const latency = [...row.latency].sort((a, b) => a - b);
      const bytes = [...row.bytes].sort((a, b) => a - b);
      return {
        method: row.method,
        pathPattern: row.pathPattern,
        samples: latency.length,
        p50: nullablePercentile(latency, 50),
        p90: nullablePercentile(latency, 90),
        p99: nullablePercentile(latency, 99),
        errors: row.errors,
        errorRate: ratio(row.errors, latency.length),
        byteSamples: bytes.length,
        bytesP50: nullablePercentile(bytes, 50),
        bytesP90: nullablePercentile(bytes, 90),
        bytesMax: bytes.length > 0 ? bytes[bytes.length - 1] : null,
      } satisfies HttpRouteReviewRow;
    })
    .sort(
      (a, b) =>
        b.samples - a.samples ||
        b.byteSamples - a.byteSamples ||
        (b.p99 ?? -1) - (a.p99 ?? -1) ||
        a.pathPattern.localeCompare(b.pathPattern),
    );

  return {
    days: options.days,
    samples: routes.reduce((sum, row) => sum + row.samples, 0),
    note: HTTP_REVIEW_NOTE,
    routes,
  };
}

export function formatHttpReview(
  result: HttpReviewOutput,
  options: { noColor?: boolean } = {},
): string {
  const c = makeColors(!options.noColor);
  const lines: string[] = [];
  lines.push(
    `${c.bold}HTTP routes${c.reset} ${c.dim}${result.days}d  ${result.samples.toLocaleString()} raw samples  ${result.routes.length} routes${c.reset}`,
  );
  lines.push(`  ${c.dim}${result.note}${c.reset}`);
  lines.push("");
  lines.push(
    `  ${"Method".padEnd(6)} ${"Path".padEnd(68)} ${"n".padStart(7)} ${"p50".padStart(8)} ${"p90".padStart(8)} ${"p99".padStart(8)} ${"err%".padStart(7)} ${"b_n".padStart(7)} ${"b_p50".padStart(8)} ${"b_p90".padStart(8)} ${"b_max".padStart(8)}`,
  );
  if (result.routes.length === 0) {
    lines.push(`  ${c.dim}no server.http_request events${c.reset}`);
    return lines.join("\n");
  }
  for (const row of result.routes) {
    const err = row.samples > 0 ? fmtPercent(row.errorRate) : "—";
    lines.push(
      `  ${row.method.slice(0, 6).padEnd(6)} ${row.pathPattern.slice(0, 68).padEnd(68)} ${String(row.samples).padStart(7)} ${fmtOptional(row.p50, "ms").padStart(8)} ${fmtOptional(row.p90, "ms").padStart(8)} ${fmtOptional(row.p99, "ms").padStart(8)} ${err.padStart(7)} ${String(row.byteSamples).padStart(7)} ${fmtOptional(row.bytesP50, "bytes").padStart(8)} ${fmtOptional(row.bytesP90, "bytes").padStart(8)} ${fmtOptional(row.bytesMax, "bytes").padStart(8)}`,
    );
  }
  return lines.join("\n");
}

/** Catalog group of a series, labeled "(no SLO)" when the series is not gated. */
function seriesGroup(metric: string, gated: boolean): string {
  const source = seriesSource(metric);
  const label = source ? GROUPS[source.def.group].label : "Other";
  return gated ? label : `${label} (no SLO)`;
}

/**
 * Pooled stats of one series and, for an SLO series, one verdict per scope in
 * `byScope` (device family or `server`). `foregroundMinutes` holds every scope a
 * per-minute SLO is judged on, so a device with no slow updates passes at zero,
 * unless `droppedByDevice` says ingest refused that device's events of the series'
 * event: then zero (or any passing value) proves nothing and the verdict is `missing`.
 */
function buildMetricResult(
  metric: string,
  vals: number[],
  unit: string,
  byScope: Record<string, number[]>,
  foregroundMinutes: Record<string, number>,
  droppedByDevice: Record<string, number>,
): MetricResult {
  const stats = computeStats(vals);
  const slo = SLO_THRESHOLDS[metric];
  const devices: SloDeviceResult[] = [];
  if (slo) {
    const scopes = new Set([...Object.keys(byScope), ...Object.keys(droppedByDevice)]);
    if (slo.kind === "per_minute") {
      for (const scope of Object.keys(foregroundMinutes)) scopes.add(scope);
    }
    for (const scope of [...scopes].sort()) {
      const sorted = [...(byScope[scope] ?? [])].sort((a, b) => a - b);
      const value = sloValue(slo, sorted, foregroundMinutes[scope]);
      // A split scope (`iPad bluetooth`) shares its device's drops.
      const dropped = droppedByDevice[scope.split(" ", 1)[0]!];
      if (value === undefined && !dropped) continue;
      const limit = splitLimit(slo, scope);
      const over = value !== undefined && !sloPasses(slo, value, limit ?? slo.limit);
      devices.push({
        ...computeStats(sorted),
        device: scope,
        value: value ?? null,
        status: over ? "over" : dropped ? "missing" : "pass",
        ...(limit === undefined ? {} : { limit }),
        ...(dropped ? { dropped } : {}),
      });
    }
  }
  return {
    ...stats,
    unit,
    slo: slo
      ? {
          kind: slo.kind,
          limit: slo.limit,
          ...(slo.over === undefined ? {} : { over: slo.over }),
          unit: slo.displayUnit,
        }
      : null,
    group: seriesGroup(metric, slo !== undefined),
    status: !slo
      ? "no_slo"
      : devices.length === 0
        ? "no_data"
        : devices.some((row) => row.status === "over")
          ? "over"
          : devices.some((row) => row.status === "missing")
            ? "missing"
            : "pass",
    devices,
  };
}

/**
 * Each series' values split by SLO scope (device family, or `server`); an SLO's `split`
 * samples go to `<device> <as>`.
 */
function valuesByScope(samples: LoadedSample[]): Record<string, Record<string, number[]>> {
  const out: Record<string, Record<string, number[]>> = {};
  for (const sample of samples) {
    if (!SLO_THRESHOLDS[sample.metric]) continue;
    const device = sloScope(sample.metric, sample.device);
    const split = SLO_THRESHOLDS[sample.metric]?.split;
    const scope =
      split && tagsMatch(split.where, sample.tags ?? {}) ? `${device} ${split.as}` : device;
    ((out[sample.metric] ??= {})[scope] ??= []).push(sample.value);
  }
  return out;
}

/**
 * The value of a `--by` key. `boot` and `device` are not event tags: they are
 * the app launch (`client.bootId`) and the device family the event came from.
 */
function breakdownValue(
  key: string,
  tags: Record<string, string> | undefined,
  source: { bootId?: string; device?: DeviceFamily },
): string | undefined {
  if (key === "boot") return source.bootId;
  if (key === "device") return source.device;
  return tags?.[key];
}

function buildBreakdowns(
  data: LoadResult,
  byTags: string[],
  dictationOnly: boolean,
): BreakdownSection[] {
  const sections: BreakdownSection[] = [];

  for (const tag of byTags) {
    const buckets: Record<string, Record<string, MetricBucket>> = {};
    const bucketSamples: Record<string, LoadedSample[]> = {};
    const dictationErrorsByValue: Record<string, Omit<DictationErrorSummary, "errorRate">> = {};
    const errorSummaryFor = (tagValue: string): Omit<DictationErrorSummary, "errorRate"> => {
      dictationErrorsByValue[tagValue] ??= {
        attempts: 0,
        errors: 0,
        setupErrors: 0,
        captureErrors: 0,
      };
      return dictationErrorsByValue[tagValue];
    };
    let sawAny = false;

    for (const sample of data.samples) {
      if (!shouldIncludeMetric(sample.metric, dictationOnly)) continue;
      if (dictationOnly && !DICTATION_BREAKDOWN_METRICS.has(sample.metric)) continue;
      const tagValue = breakdownValue(tag, sample.tags, sample);
      if (!tagValue) continue;
      sawAny = true;
      if (!buckets[tagValue]) buckets[tagValue] = {};
      pushValue(buckets[tagValue], sample.metric, sample.value, sample.unit);
      (bucketSamples[tagValue] ??= []).push(sample);
    }

    // An attempt is a setup that finished (ok or error); cancelled setups are not attempts.
    for (const record of data.records) {
      const tagValue = breakdownValue(tag, record.tags, record);
      if (!tagValue) continue;
      if (record.name === "app.dictation_setup") {
        if (record.tags.status === "cancelled") continue;
        sawAny = true;
        const summary = errorSummaryFor(tagValue);
        summary.attempts += 1;
        if (record.tags.status === "error") {
          summary.errors += 1;
          summary.setupErrors += 1;
        }
      } else if (record.name === "app.dictation_capture_error") {
        sawAny = true;
        const summary = errorSummaryFor(tagValue);
        summary.errors += 1;
        summary.captureErrors += 1;
      }
    }

    if (!sawAny) continue;

    const values: Record<string, BreakdownEntry> = {};
    for (const tagValue of Object.keys(dictationErrorsByValue)) buckets[tagValue] ??= {};
    for (const [tagValue, metrics] of Object.entries(buckets)) {
      const metricResults: Record<string, MetricResult> = {};
      const scoped = valuesByScope(bucketSamples[tagValue] ?? []);
      let sampleCount = 0;
      for (const [metric, bucket] of Object.entries(metrics)) {
        // A tag bucket has no foreground clock of its own: per-minute SLOs read no_data.
        metricResults[metric] = buildMetricResult(
          metric,
          bucket.vals,
          bucket.unit,
          scoped[metric] ?? {},
          {},
          {},
        );
        sampleCount += bucket.vals.length;
      }
      const errorSummary = dictationErrorsByValue[tagValue];
      values[tagValue] = {
        sampleCount,
        metrics: metricResults,
        dictationErrors:
          errorSummary && (errorSummary.attempts > 0 || errorSummary.errors > 0)
            ? {
                ...errorSummary,
                errorRate:
                  errorSummary.attempts > 0 ? errorSummary.errors / errorSummary.attempts : null,
              }
            : undefined,
      };
    }

    sections.push({
      tag,
      values: Object.fromEntries(
        Object.entries(values).sort(
          (a, b) =>
            (b[1].dictationErrors?.attempts ?? b[1].sampleCount) -
            (a[1].dictationErrors?.attempts ?? a[1].sampleCount),
        ),
      ),
    });
  }

  return sections;
}

export function review(
  data: LoadResult,
  options: {
    days: number;
    dataDir: string;
    dictationOnly: boolean;
    byTags: string[];
    commit?: string;
  },
): ReviewOutput {
  const metrics: Record<string, MetricResult> = {};
  const scoped = valuesByScope(data.samples);
  const sloMetrics = Object.keys(SLO_THRESHOLDS);
  // Dropped client events per event and device; only app events have a device scope.
  const droppedByEvent: Record<string, Record<string, number>> = {};
  for (const drop of data.drops) {
    if (!drop.event.startsWith("app.")) continue;
    const byDevice = (droppedByEvent[drop.event] ??= {});
    byDevice[drop.device] = (byDevice[drop.device] ?? 0) + drop.count;
  }

  for (const metric of new Set([...Object.keys(data.values), ...sloMetrics])) {
    if (!shouldIncludeMetric(metric, options.dictationOnly)) continue;
    const bucket = data.values[metric];
    const unit = bucket?.unit ?? SLO_THRESHOLDS[metric]?.displayUnit ?? "count";
    const result = buildMetricResult(
      metric,
      bucket?.vals ?? [],
      unit,
      scoped[metric] ?? {},
      data.foregroundMinutes,
      droppedByEvent[seriesSource(metric)?.event ?? ""] ?? {},
    );
    // An SLO series with no events and no verdict is simply absent from the window.
    if (bucket || result.devices.length > 0) metrics[metric] = result;
  }

  const builds: ReviewOutput["builds"] = {};
  for (const [build, buildMetrics] of Object.entries(data.byBuild)) {
    builds[build] = { ...data.buildSummary[build], metrics: {} };
    for (const [metric, bucket] of Object.entries(buildMetrics)) {
      if (!shouldIncludeMetric(metric, options.dictationOnly)) continue;
      builds[build].metrics[metric] = { ...computeStats(bucket.vals), unit: bucket.unit };
    }
  }

  const devices: Record<string, number> = {};
  const labelsByDevice: Record<string, Set<string>> = {};
  for (const record of data.records) {
    if (!record.device) continue;
    devices[record.device] = (devices[record.device] ?? 0) + 1;
    (labelsByDevice[record.device] ??= new Set()).add(buildLabel(record));
  }
  const deviceBuilds = Object.fromEntries(
    Object.entries(labelsByDevice).map(([device, labels]) => [device, [...labels].sort()]),
  );

  let violations = 0;
  const groups: Record<string, { pass: number; over: number; missing: number }> = {};
  for (const [metric, slo] of Object.entries(SLO_THRESHOLDS)) {
    if (!shouldIncludeMetric(metric, options.dictationOnly)) continue;
    const counts = (groups[slo.group] ??= { pass: 0, over: 0, missing: 0 });
    const rows = metrics[metric]?.devices ?? [];
    if (rows.length === 0) counts.missing += 1;
    for (const row of rows) {
      if (row.status === "over") {
        counts.over += 1;
        violations += 1;
      } else if (row.status === "missing") counts.missing += 1;
      else counts.pass += 1;
    }
  }

  return {
    summary: {
      days: options.days,
      totalSamples: data.totalSamples,
      filesRead: data.filesRead,
      violations,
      sloMetricCount: Object.entries(SLO_THRESHOLDS).filter(([metric]) =>
        shouldIncludeMetric(metric, options.dictationOnly),
      ).length,
      groups,
      statusBasis: "slo_per_device",
      devices,
      deviceBuilds,
      ...(options.commit ? { commit: options.commit } : {}),
    },
    metrics,
    builds,
    breakdowns: buildBreakdowns(data, options.byTags, options.dictationOnly),
    drops: data.drops,
    dictationAssets: options.dictationOnly
      ? loadDictationAssetSummary(options.dataDir, options.days)
      : null,
    dictationConfig: options.dictationOnly ? loadDictationConfigSummary(options.dataDir) : null,
    fetchedAt: new Date().toISOString(),
  };
}

export interface TrendBucket {
  startTs: number;
  endTs: number;
  label: string;
  /** `slo` is the SLO statistic over the bucket, devices pooled (the trend line only). */
  metrics: Record<string, MetricStats & { unit: string; slo?: number }>;
}

const DAY_MS = 24 * 60 * 60 * 1_000;

function defaultTrendBucketCount(days: number): number {
  return Math.min(24, Math.max(6, days * 4));
}

function formatTrendLabel(ts: number, spanMs: number): string {
  const date = new Date(ts);
  const month = date.getMonth() + 1;
  const day = date.getDate();
  if (spanMs >= DAY_MS) return `${month}/${day}`;
  const hour = String(date.getHours()).padStart(2, "0");
  return `${month}/${day} ${hour}:00`;
}

export function buildTrendBuckets(
  data: LoadResult,
  metricNames: string[],
  options: { days: number; bucketCount?: number; dictationOnly: boolean; endTs?: number },
): TrendBucket[] {
  const metricSet = new Set(
    metricNames.filter((metric) => shouldIncludeMetric(metric, options.dictationOnly)),
  );
  if (metricSet.size === 0) return [];

  const endTs = options.endTs ?? Date.now();
  const startTs = endTs - options.days * DAY_MS;
  const bucketCount = Math.max(1, options.bucketCount ?? defaultTrendBucketCount(options.days));
  const spanMs = Math.max(1, Math.ceil((endTs - startTs) / bucketCount));
  const buckets = Array.from({ length: bucketCount }, (_, index) => ({
    startTs: startTs + index * spanMs,
    endTs: index === bucketCount - 1 ? endTs : startTs + (index + 1) * spanMs,
    values: {} as Record<string, MetricBucket>,
    foregroundSamples: 0,
  }));
  const bucketIndexOf = (ts: number): number =>
    Math.min(bucketCount - 1, Math.max(0, Math.floor((ts - startTs) / spanMs)));

  for (const record of data.records) {
    if (record.name !== FOREGROUND_CLOCK.event || record.ts < startTs || record.ts > endTs)
      continue;
    buckets[bucketIndexOf(record.ts)]!.foregroundSamples += 1;
  }

  for (const sample of data.samples) {
    if (sample.ts < startTs || sample.ts > endTs) continue;
    if (!metricSet.has(sample.metric)) continue;
    const bucket = buckets[bucketIndexOf(sample.ts)]!;
    pushValue(bucket.values, sample.metric, sample.value, sample.unit);
  }

  return buckets.map((bucket) => ({
    startTs: bucket.startTs,
    endTs: bucket.endTs,
    label: formatTrendLabel(bucket.startTs, spanMs),
    metrics: Object.fromEntries(
      Object.entries(bucket.values).map(([metric, metricBucket]) => {
        const slo = SLO_THRESHOLDS[metric];
        const sorted = [...metricBucket.vals].sort((a, b) => a - b);
        const minutes = (bucket.foregroundSamples * FOREGROUND_CLOCK.seconds) / 60;
        const value = slo ? sloValue(slo, sorted, minutes) : undefined;
        return [
          metric,
          {
            ...computeStats(metricBucket.vals),
            unit: metricBucket.unit,
            ...(value === undefined ? {} : { slo: value }),
          },
        ];
      }),
    ),
  }));
}

function escapeXml(value: string): string {
  return value
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&#39;");
}

function truncateLabel(value: string, maxChars: number): string {
  return value.length > maxChars ? `${value.slice(0, Math.max(1, maxChars - 1))}…` : value;
}

function seriesPath(
  values: Array<number | null>,
  x: number,
  y: number,
  width: number,
  height: number,
  maxValue: number,
): string {
  if (values.length === 0 || maxValue <= 0) return "";
  const step = values.length > 1 ? width / (values.length - 1) : 0;
  let path = "";
  let drawing = false;

  for (let index = 0; index < values.length; index += 1) {
    const value = values[index];
    if (value == null || !Number.isFinite(value)) {
      drawing = false;
      continue;
    }
    const px = x + step * index;
    const py = y + height - (value / maxValue) * height;
    path += `${drawing ? "L" : "M"}${px.toFixed(1)},${py.toFixed(1)} `;
    drawing = true;
  }

  return path.trim();
}

function lastDefinedValue(values: Array<number | null>): number | null {
  for (let index = values.length - 1; index >= 0; index -= 1) {
    const value = values[index];
    if (value != null && Number.isFinite(value)) return value;
  }
  return null;
}

function statusPalette(status: MetricResult["status"]): {
  fill: string;
  stroke: string;
  text: string;
  line: string;
} {
  if (status === "over") {
    return {
      fill: "#fff1f2",
      stroke: "#f43f5e",
      text: "#9f1239",
      line: "#e11d48",
    };
  }
  if (status === "missing") {
    return {
      fill: "#fffbeb",
      stroke: "#f59e0b",
      text: "#92400e",
      line: "#d97706",
    };
  }
  if (status === "pass") {
    return {
      fill: "#f0fdf4",
      stroke: "#22c55e",
      text: "#166534",
      line: "#2563eb",
    };
  }
  return {
    fill: "#f8fafc",
    stroke: "#94a3b8",
    text: "#334155",
    line: "#475569",
  };
}

export function buildTelemetryTrendSvg(
  result: ReviewOutput,
  trendBuckets: TrendBucket[],
  options: { dictationOnly: boolean; title?: string; subtitle?: string },
): string {
  const width = 1240;
  const margin = 36;
  const columnGap = 20;
  const rowGap = 16;
  const columns = 2;
  const cardHeight = 128;
  const innerWidth = width - margin * 2;
  const cardWidth = (innerWidth - columnGap * (columns - 1)) / columns;

  const groupNames: string[] = [];
  const metricsByGroup: Record<string, string[]> = {};
  for (const [metric, slo] of visibleSloEntries(options.dictationOnly)) {
    const metricResult = result.metrics[metric];
    if (!metricResult || metricResult.devices.length === 0) continue;
    if (!metricsByGroup[slo.group]) {
      metricsByGroup[slo.group] = [];
      groupNames.push(slo.group);
    }
    metricsByGroup[slo.group].push(metric);
  }

  for (const groupName of groupNames) {
    metricsByGroup[groupName].sort((left, right) => {
      const leftResult = result.metrics[left];
      const rightResult = result.metrics[right];
      if (leftResult.status !== rightResult.status) {
        return leftResult.status === "over" ? -1 : 1;
      }
      return SLO_THRESHOLDS[left].label.localeCompare(SLO_THRESHOLDS[right].label);
    });
  }

  const chipSpecs = Object.entries(result.summary.groups).map(([groupName, counts]) => ({
    groupName,
    text: `${groupName} ${counts.pass}/${counts.over}/${counts.missing}`,
    over: counts.over > 0,
  }));

  const topBlockHeight = 110 + Math.max(0, Math.ceil(chipSpecs.length / 4) - 1) * 28;
  let totalHeight = margin + topBlockHeight;
  for (const groupName of groupNames) {
    const metricCount = metricsByGroup[groupName]?.length ?? 0;
    const rows = Math.ceil(metricCount / columns);
    totalHeight += 28 + rows * cardHeight + Math.max(0, rows - 1) * rowGap + 18;
  }
  totalHeight += margin;

  const pieces: string[] = [
    `<svg xmlns="http://www.w3.org/2000/svg" width="${width}" height="${totalHeight}" viewBox="0 0 ${width} ${totalHeight}" role="img" aria-label="${escapeXml(options.title ?? "Oppi telemetry trend review")}">`,
    `<style>
      .bg { fill: #ffffff; }
      .title { font: 700 28px -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif; fill: #0f172a; }
      .subtitle { font: 500 14px -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif; fill: #475569; }
      .section { font: 700 18px -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif; fill: #0f172a; }
      .section-meta { font: 500 12px -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif; fill: #64748b; }
      .chip { font: 600 12px -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif; }
      .metric-title { font: 700 15px -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif; fill: #0f172a; }
      .metric-meta { font: 500 12px -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif; fill: #475569; }
      .status { font: 700 12px -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif; }
      .axis { font: 500 11px -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif; fill: #64748b; }
      .threshold { stroke: #f59e0b; stroke-width: 1.5; stroke-dasharray: 4 4; }
      .grid { stroke: #e2e8f0; stroke-width: 1; }
      .spark { fill: none; stroke-width: 2.5; stroke-linecap: round; stroke-linejoin: round; }
    </style>`,
    `<rect class="bg" x="0" y="0" width="${width}" height="${totalHeight}" rx="24" />`,
  ];

  const title = options.title ?? "Oppi Telemetry Trend Review";
  const subtitle =
    options.subtitle ??
    `Last ${result.summary.days}d · ${result.summary.totalSamples.toLocaleString()} samples · ${result.summary.violations} metric(s) over SLO · fetched ${result.fetchedAt}`;
  pieces.push(`<text class="title" x="${margin}" y="${margin + 8}">${escapeXml(title)}</text>`);
  pieces.push(
    `<text class="subtitle" x="${margin}" y="${margin + 34}">${escapeXml(subtitle)}</text>`,
  );
  pieces.push(
    `<text class="subtitle" x="${margin}" y="${margin + 56}">Status is the worst device's SLO verdict. Each sparkline shows the SLO statistic per bucket, devices pooled.</text>`,
  );

  let chipX = margin;
  let chipY = margin + 78;
  for (const chip of chipSpecs) {
    const chipWidth = Math.max(150, 28 + chip.text.length * 7.1);
    if (chipX + chipWidth > width - margin) {
      chipX = margin;
      chipY += 28;
    }
    pieces.push(
      `<rect x="${chipX}" y="${chipY - 15}" width="${chipWidth}" height="24" rx="12" fill="${chip.over ? "#fff1f2" : "#f8fafc"}" stroke="${chip.over ? "#f43f5e" : "#cbd5e1"}" />`,
    );
    pieces.push(
      `<text class="chip" x="${chipX + 12}" y="${chipY + 1}" fill="${chip.over ? "#9f1239" : "#334155"}">${escapeXml(chip.text)}</text>`,
    );
    chipX += chipWidth + 10;
  }

  let y = margin + topBlockHeight;
  const startLabel = trendBuckets[0]?.label ?? "start";
  const endLabel = trendBuckets[trendBuckets.length - 1]?.label ?? "now";

  for (const groupName of groupNames) {
    const metrics = metricsByGroup[groupName] ?? [];
    if (metrics.length === 0) continue;
    const counts = result.summary.groups[groupName];
    pieces.push(`<text class="section" x="${margin}" y="${y}">${escapeXml(groupName)}</text>`);
    pieces.push(
      `<text class="section-meta" x="${margin + 170}" y="${y}">${escapeXml(`${counts.pass} pass · ${counts.over} over · ${counts.missing} missing`)}</text>`,
    );
    y += 16;

    for (let index = 0; index < metrics.length; index += 1) {
      const metric = metrics[index];
      const cardRow = Math.floor(index / columns);
      const cardCol = index % columns;
      const cardX = margin + cardCol * (cardWidth + columnGap);
      const cardY = y + 12 + cardRow * (cardHeight + rowGap);
      const metricResult = result.metrics[metric];
      const palette = statusPalette(metricResult.status);
      const slo = SLO_THRESHOLDS[metric];
      const titleText = truncateLabel(slo.label, 40);
      const chartX = cardX + 16;
      const chartY = cardY + 60;
      const chartWidth = cardWidth - 32;
      const chartHeight = 34;
      const series = trendBuckets.map((bucket) => bucket.metrics[metric]?.slo ?? null);
      const latestValue = lastDefinedValue(series);
      const maxSeriesValue = series.reduce((max, value) => {
        if (value == null || !Number.isFinite(value)) return max;
        return Math.max(max, value);
      }, 0);
      const unit = slo.displayUnit;
      const deviceValues = metricResult.devices.flatMap((row) =>
        row.value === null ? [] : [row.value],
      );
      const chartMax = Math.max(1e-9, maxSeriesValue, ...deviceValues, slo.limit);
      const thresholdY = chartY + chartHeight - (slo.limit / chartMax) * chartHeight;
      const verdicts = metricResult.devices
        .map(
          (row) =>
            `${row.device} ${fmtOptional(row.value, unit)}${row.limit === undefined ? "" : ` (${fmtLimit(rowSlo(slo, row))})`}${row.dropped ? ` (${row.dropped} dropped)` : ""}`,
        )
        .join(" · ");
      const sparkPathData = seriesPath(series, chartX, chartY, chartWidth, chartHeight, chartMax);

      pieces.push(
        `<rect x="${cardX}" y="${cardY}" width="${cardWidth}" height="${cardHeight}" rx="16" fill="${palette.fill}" stroke="${palette.stroke}" stroke-width="1.5" />`,
      );
      pieces.push(
        `<text class="metric-title" x="${cardX + 16}" y="${cardY + 22}">${escapeXml(titleText)}</text>`,
      );
      pieces.push(
        `<text class="metric-meta" x="${cardX + 16}" y="${cardY + 40}">${escapeXml(verdicts)} / slo ${escapeXml(fmtLimit(slo))}</text>`,
      );
      pieces.push(
        `<text class="status" x="${cardX + cardWidth - 16}" y="${cardY + 22}" text-anchor="end" fill="${palette.text}">${metricResult.status === "over" ? "OVER" : metricResult.status === "missing" ? "MISSING" : "OK"}</text>`,
      );
      pieces.push(
        `<text class="metric-meta" x="${cardX + cardWidth - 16}" y="${cardY + 40}" text-anchor="end">${metricResult.count.toLocaleString()} samples</text>`,
      );
      pieces.push(
        `<line class="grid" x1="${chartX}" y1="${chartY + chartHeight}" x2="${chartX + chartWidth}" y2="${chartY + chartHeight}" />`,
      );
      pieces.push(
        `<line class="threshold" x1="${chartX}" y1="${thresholdY.toFixed(1)}" x2="${chartX + chartWidth}" y2="${thresholdY.toFixed(1)}" />`,
      );
      pieces.push(
        `<text class="axis" x="${chartX + chartWidth}" y="${(thresholdY - 4).toFixed(1)}" text-anchor="end">SLO ${escapeXml(fmtLimit(slo))}</text>`,
      );
      if (sparkPathData) {
        pieces.push(`<path class="spark" d="${sparkPathData}" stroke="${palette.line}" />`);
      }
      if (latestValue != null) {
        const step = series.length > 1 ? chartWidth / (series.length - 1) : 0;
        const latestIndex = series.reduce(
          (found, value, index) => (value != null ? index : found),
          0,
        );
        const latestX = chartX + step * latestIndex;
        const latestY = chartY + chartHeight - (latestValue / chartMax) * chartHeight;
        pieces.push(
          `<circle cx="${latestX.toFixed(1)}" cy="${latestY.toFixed(1)}" r="4" fill="${palette.line}" stroke="#ffffff" stroke-width="1.5" />`,
        );
      }
      pieces.push(
        `<text class="axis" x="${chartX}" y="${cardY + 112}">${escapeXml(startLabel)}</text>`,
      );
      pieces.push(
        `<text class="axis" x="${chartX + chartWidth}" y="${cardY + 112}" text-anchor="end">${escapeXml(endLabel)}</text>`,
      );
      pieces.push(
        `<text class="axis" x="${cardX + cardWidth - 16}" y="${cardY + 58}" text-anchor="end">latest ${escapeXml(latestValue == null ? "—" : fmtValue(latestValue, unit))}</text>`,
      );
    }

    const rows = Math.ceil(metrics.length / columns);
    y += 12 + rows * cardHeight + Math.max(0, rows - 1) * rowGap + 18;
  }

  pieces.push(`</svg>`);
  return pieces.join("\n");
}

function writeSvgReport(svgPath: string, svg: string): string {
  const resolvedPath = resolve(svgPath);
  mkdirSync(dirname(resolvedPath), { recursive: true });
  writeFileSync(resolvedPath, svg, "utf8");
  return resolvedPath;
}

function fmtOptional(value: number | null, unit: string): string {
  return value == null ? "—" : fmtValue(value, unit);
}

export function fmtValue(n: number, unit: string = "ms"): string {
  if (unit === "per_min") return `${n.toFixed(2)}/min`;
  if (unit === "share") return `${(n * 100).toFixed(2)}%`;
  if (unit === "ms") {
    if (n >= 10_000) return `${(n / 1_000).toFixed(1)}s`;
    if (n >= 1_000) return `${(n / 1_000).toFixed(2)}s`;
    if (n >= 100) return `${Math.round(n)}ms`;
    if (n >= 10) return `${n.toFixed(1)}ms`;
    return `${n.toFixed(0)}ms`;
  }
  if (unit === "ratio") return n.toFixed(2);
  if (unit === "mb") {
    if (n >= 1_024) return `${(n / 1_024).toFixed(1)}GB`;
    return `${Math.round(n)}MB`;
  }
  if (unit === "pct") return `${n.toFixed(1)}%`;
  if (unit === "bytes") {
    if (n >= 1_000_000_000) return `${(n / 1_000_000_000).toFixed(2)}GB`;
    if (n >= 1_000_000) return `${(n / 1_000_000).toFixed(1)}MB`;
    if (n >= 1_000) return `${(n / 1_000).toFixed(1)}KB`;
    return `${Math.round(n)}B`;
  }
  if (n >= 1_000_000) return `${(n / 1_000_000).toFixed(1)}M`;
  if (n >= 1_000) return `${(n / 1_000).toFixed(1)}K`;
  return Number.isInteger(n) ? `${n}` : n.toFixed(1);
}

/** An SLO's limit as people read it: `≤ 2.00/min (> 8.3 ms)`, `≥ 100MB`. */
function fmtLimit(slo: SloThreshold): string {
  const limit = `${slo.kind === "p1" ? "≥" : "≤"} ${fmtValue(slo.limit, slo.displayUnit)}`;
  return slo.over === undefined ? limit : `${limit} (> ${slo.over})`;
}

/** The SLO as a verdict row was judged: a split scope carries its own limit. */
function rowSlo(slo: SloThreshold, row: SloDeviceResult): SloThreshold {
  return row.limit === undefined ? slo : { ...slo, limit: row.limit };
}

/** The verdict column's width: device names, and split scopes such as `iPhone bluetooth`. */
function scopeWidth(result: ReviewOutput): number {
  return Math.max(
    6,
    ...Object.values(result.metrics).flatMap((r) => r.devices.map((row) => row.device.length)),
  );
}

function fmtStorage(n: number): string {
  return fmtValue(n, "bytes");
}

function visibleSloEntries(dictationOnly: boolean): Array<[string, SloThreshold]> {
  return Object.entries(SLO_THRESHOLDS).filter(([metric]) =>
    shouldIncludeMetric(metric, dictationOnly),
  );
}

function makeColors(enabled: boolean) {
  return {
    reset: enabled ? "\x1b[0m" : "",
    bold: enabled ? "\x1b[1m" : "",
    dim: enabled ? "\x1b[2m" : "",
    red: enabled ? "\x1b[31m" : "",
    green: enabled ? "\x1b[32m" : "",
    yellow: enabled ? "\x1b[33m" : "",
    cyan: enabled ? "\x1b[36m" : "",
  };
}

/** Catalog group notes, keyed by group label and its "(no SLO)" variant. */
const GROUP_NOTES: Record<string, string> = Object.fromEntries(
  Object.values(GROUPS).flatMap((group) => [
    [group.label, group.note],
    [`${group.label} (no SLO)`, group.note],
  ]),
);

function printGroupNote(groupName: string, c: ReturnType<typeof makeColors>): void {
  const note = GROUP_NOTES[groupName];
  if (note) console.log(`  ${c.dim}${note}${c.reset}`);
}

function printConfigSummary(
  config: DictationConfigSummary,
  c: ReturnType<typeof makeColors>,
): void {
  console.log(`${c.bold}${c.cyan}Dictation Config${c.reset}`);
  console.log(`  provider             ${config.sttProvider}`);
  console.log(`  stt model            ${config.sttModel}`);
  console.log(`  stt endpoint         ${config.sttEndpoint}`);
  console.log(`  llm correction       ${config.llmCorrectionEnabled ? "on" : "off"}`);
  console.log(`  llm model            ${config.llmModel}`);
  console.log();
}

function printDictationAssets(
  summary: DictationAssetSummary,
  c: ReturnType<typeof makeColors>,
): void {
  console.log(`${c.bold}${c.cyan}Persisted Dictation Audio${c.reset}`);
  console.log(`  sessions             ${summary.sessions}`);
  console.log(`  audio duration       ${fmtValue(summary.totalDurationMs, "ms")}`);
  console.log(`  storage              ${fmtStorage(summary.totalStorageBytes)}`);
  console.log(
    `  formats              ${Object.entries(summary.formats)
      .map(([k, v]) => `${k}:${v}`)
      .join("  ")}`,
  );
  console.log(
    `  languages            ${
      Object.entries(summary.languages)
        .sort((a, b) => b[1] - a[1])
        .slice(0, 6)
        .map(([k, v]) => `${k}:${v}`)
        .join("  ") || "none"
    }`,
  );
  console.log();

  console.log(`${c.bold}${c.cyan}Persisted Audio by Model${c.reset}`);
  console.log(
    `  ${"Model".padEnd(42)} ${"Sess".padStart(6)} ${"Audio".padStart(10)} ${"Storage".padStart(10)} ${"LLM".padStart(6)}`,
  );
  for (const [model, item] of Object.entries(summary.models).sort(
    (a, b) => b[1].sessions - a[1].sessions,
  )) {
    console.log(
      `  ${model.padEnd(42)} ${String(item.sessions).padStart(6)} ${fmtValue(item.totalDurationMs, "ms").padStart(10)} ${fmtStorage(item.totalStorageBytes).padStart(10)} ${String(item.llmCorrectedSessions).padStart(6)}`,
    );
  }
  console.log();
}

function fmtPercent(ratio: number | null): string {
  if (ratio == null || !Number.isFinite(ratio)) return "—";
  return `${(ratio * 100).toFixed(1)}%`;
}

function fmtDictationErrorSummary(summary?: DictationErrorSummary): string {
  if (!summary || summary.attempts === 0) return "—";
  return `${summary.errors}/${fmtPercent(summary.errorRate)}`;
}

function printBreakdowns(result: ReviewOutput, c: ReturnType<typeof makeColors>): void {
  for (const section of result.breakdowns) {
    console.log(`${c.bold}${c.cyan}Breakdown by ${section.tag}${c.reset}`);
    console.log(
      `  ${"Value".padEnd(32)} ${"Attempts".padStart(8)} ${"setup p95".padStart(10)} ${"first p95".padStart(10)} ${"final p95".padStart(10)} ${"delta p95".padStart(10)} ${"stt p95".padStart(10)} ${"errors".padStart(12)}`,
    );
    for (const [tagValue, entry] of Object.entries(section.values)) {
      const setup = entry.metrics["app.dictation_setup.total_ms"];
      const first = entry.metrics["app.dictation_first_result.duration_ms"];
      const final = entry.metrics["app.dictation_end.finalize_ms"];
      const delta = entry.metrics["app.dictation_end.preview_final_delta_ratio"];
      const stt = entry.metrics["server.dictation_finalize.stt_ms"];
      const attempts =
        entry.dictationErrors?.attempts ??
        setup?.count ??
        stt?.count ??
        first?.count ??
        entry.sampleCount;
      const errorSummary = fmtDictationErrorSummary(entry.dictationErrors);
      console.log(
        `  ${tagValue.slice(0, 32).padEnd(32)} ${String(attempts).padStart(8)} ${setup ? fmtValue(setup.p95, setup.unit).padStart(10) : "—".padStart(10)} ${first ? fmtValue(first.p95, first.unit).padStart(10) : "—".padStart(10)} ${final ? fmtValue(final.p95, final.unit).padStart(10) : "—".padStart(10)} ${delta ? fmtValue(delta.p95, delta.unit).padStart(10) : "—".padStart(10)} ${stt ? fmtValue(stt.p95, stt.unit).padStart(10) : "—".padStart(10)} ${errorSummary.padStart(12)}`,
      );
    }
    console.log();
  }
}

/** `judged builds: iPhone 57@abc…, iPad 57@abc…`, and the release candidate when narrowed. */
function formatJudgedBuilds(summary: ReviewSummary): string {
  const builds = Object.entries(summary.deviceBuilds)
    .map(([device, labels]) => `${device} ${labels.join(" ")}`)
    .join(", ");
  const scope = summary.commit ? ` (release candidate ${summary.commit} only)` : "";
  return `judged builds${scope}: ${builds || "none"}`;
}

/** Refused upload events by event, reason, build, and device; nothing when there were none. */
function printDrops(drops: DropRow[], c: ReturnType<typeof makeColors>): void {
  if (drops.length === 0) return;
  const total = drops.reduce((sum, row) => sum + row.count, 0);
  console.log(`${c.bold}${c.yellow}Dropped upload events${c.reset} ${c.dim}(${total})${c.reset}`);
  console.log(
    `  ${c.dim}${"Event".padEnd(40)} ${"Reason".padEnd(20)} ${"Device".padEnd(8)} ${"Count".padStart(8)}  Build${c.reset}`,
  );
  for (const row of drops) {
    console.log(
      `  ${row.event.padEnd(40)} ${row.reason.padEnd(20)} ${row.device.padEnd(8)} ${row.count.toLocaleString().padStart(8)}  ${row.build}`,
    );
  }
  console.log();
}

/** A verdict's status word: missing names the drops that left it unjudgeable. */
function fmtStatus(row: SloDeviceResult, c: ReturnType<typeof makeColors>, wide: boolean): string {
  if (row.status === "over") return `${c.red}${wide ? "- " : ""}OVER${c.reset}`;
  if (row.status === "missing") {
    return `${c.yellow}${wide ? "? " : ""}missing (${row.dropped} dropped)${c.reset}`;
  }
  return `${c.green}${wide ? "+ " : ""}ok${c.reset}`;
}

/** Device verdicts left unjudgeable because ingest dropped their events. */
function missingVerdicts(result: ReviewOutput): number {
  return Object.values(result.metrics)
    .flatMap((r) => r.devices)
    .filter((row) => row.status === "missing").length;
}

function formatDevices(devices: Record<string, number>): string {
  const entries = Object.entries(devices).sort((a, b) => b[1] - a[1]);
  if (entries.length === 0) return "none";
  return entries.map(([device, count]) => `${device} ${count.toLocaleString()}`).join(", ");
}

function printNarrow(result: ReviewOutput, args: ParsedArgs): void {
  const c = makeColors(!args.noColor);
  const { summary } = result;
  const samplesStr =
    summary.totalSamples >= 1_000_000
      ? `${(summary.totalSamples / 1_000_000).toFixed(1)}M`
      : summary.totalSamples >= 1_000
        ? `${(summary.totalSamples / 1_000).toFixed(0)}K`
        : String(summary.totalSamples);
  const missing = missingVerdicts(result);
  const overStr = `${summary.violations > 0 ? c.red : ""}${summary.violations} over${c.reset}`;
  const violStr =
    missing > 0
      ? `${overStr}, ${c.yellow}${missing} missing (dropped)${c.reset}`
      : summary.violations > 0
        ? overStr
        : `${c.green}all ok${c.reset}`;
  const title = args.dictation ? "Dictation Telemetry" : "Telemetry";
  console.log(
    `${c.bold}${title}${c.reset} ${c.dim}${summary.days}d ${samplesStr} samples  status:${summary.statusBasis}${c.reset}  ${violStr}`,
  );
  console.log(`${c.dim}devices: ${formatDevices(summary.devices)}${c.reset}`);
  console.log(`${c.dim}${formatJudgedBuilds(summary)}${c.reset}`);
  console.log();

  if (args.dictation && result.dictationConfig) printConfigSummary(result.dictationConfig, c);

  const groups: Record<string, string[]> = {};
  for (const [metric, slo] of visibleSloEntries(args.dictation)) {
    if (!groups[slo.group]) groups[slo.group] = [];
    groups[slo.group].push(metric);
  }

  const NAME_W = 26;
  const DEVICE_W = scopeWidth(result);
  const VAL_W = 9;

  for (const [groupName, metrics] of Object.entries(groups)) {
    console.log(`${c.bold}${c.cyan}${groupName}${c.reset}`);
    printGroupNote(groupName, c);
    for (const metric of metrics) {
      const slo = SLO_THRESHOLDS[metric];
      const rows = result.metrics[metric]?.devices ?? [];
      const name = slo.short.slice(0, NAME_W);
      if (rows.length === 0) {
        console.log(`  ${name.padEnd(NAME_W)} ${c.dim}no data${c.reset}`);
        continue;
      }
      rows.forEach((row, index) => {
        const over = row.status === "over";
        const label = (index === 0 ? name : "").padEnd(NAME_W);
        const value = fmtOptional(row.value, slo.displayUnit).padStart(VAL_W);
        console.log(
          `  ${label} ${row.device.padEnd(DEVICE_W)} ${over ? c.red : ""}${value}${c.reset} ${fmtLimit(rowSlo(slo, row))}  ${fmtStatus(row, c, false)}`,
        );
      });
    }
    console.log();
  }

  printDrops(result.drops, c);

  if (args.dictation && result.breakdowns.length > 0) printBreakdowns(result, c);
  if (args.dictation && result.dictationAssets) printDictationAssets(result.dictationAssets, c);
}

function printWide(result: ReviewOutput, args: ParsedArgs): void {
  const c = makeColors(!args.noColor);
  const fields =
    args.fields ?? new Set(["count", "tm99", "p50", "p95", "p99", "max", "slo", "status"]);
  const deviceWidth = scopeWidth(result);
  const title = args.dictation ? "Oppi Dictation Telemetry Review" : "Oppi Telemetry Review";

  console.error();
  console.error(
    `${c.bold}${title}${c.reset}  ${c.dim}(last ${result.summary.days}d, ${result.summary.totalSamples.toLocaleString()} samples, ${result.summary.filesRead} files, status uses ${result.summary.statusBasis})${c.reset}`,
  );
  console.error(
    `${c.dim}  client events by device: ${formatDevices(result.summary.devices)}\n  ${formatJudgedBuilds(result.summary)}${c.reset}`,
  );
  console.error();

  if (args.dictation && result.dictationConfig) printConfigSummary(result.dictationConfig, c);

  const groups: Record<string, string[]> = {};
  for (const [metric, slo] of visibleSloEntries(args.dictation)) {
    if (!groups[slo.group]) groups[slo.group] = [];
    groups[slo.group].push(metric);
  }

  for (const [groupName, metrics] of Object.entries(groups)) {
    console.log(`${c.bold}${c.cyan}${groupName}${c.reset}`);
    printGroupNote(groupName, c);
    const cols: string[] = [`  ${"Metric".padEnd(48)}`, "Device".padEnd(deviceWidth)];
    if (fields.has("count")) cols.push("Count".padStart(8));
    if (fields.has("tm99")) cols.push("tm99".padStart(8));
    if (fields.has("p50")) cols.push("p50".padStart(8));
    if (fields.has("p95")) cols.push("p95".padStart(8));
    if (fields.has("p99")) cols.push("p99".padStart(8));
    if (fields.has("max")) cols.push("max".padStart(8));
    if (fields.has("slo")) cols.push("Value".padStart(10), "SLO");
    if (fields.has("status")) cols.push("Status");
    console.log(`${c.dim}${cols.join(" ")}${c.reset}`);

    for (const metric of metrics) {
      const slo = SLO_THRESHOLDS[metric];
      const r = result.metrics[metric];
      if (!r || r.devices.length === 0) {
        console.log(`  ${metric.padEnd(48)} ${c.dim}no data${c.reset}`);
        continue;
      }
      for (const row of r.devices) {
        const over = row.status === "over";
        const vals: string[] = [`  ${metric.padEnd(48)}`, row.device.padEnd(deviceWidth)];
        if (fields.has("count")) vals.push(row.count.toLocaleString().padStart(8));
        if (fields.has("tm99")) vals.push(fmtValue(row.tm99, r.unit).padStart(8));
        if (fields.has("p50")) vals.push(fmtValue(row.p50, r.unit).padStart(8));
        if (fields.has("p95")) vals.push(fmtValue(row.p95, r.unit).padStart(8));
        if (fields.has("p99")) vals.push(fmtValue(row.p99, r.unit).padStart(8));
        if (fields.has("max")) vals.push(fmtValue(row.max, r.unit).padStart(8));
        if (fields.has("slo")) {
          vals.push(
            (over ? c.red : "") + fmtOptional(row.value, slo.displayUnit).padStart(10) + c.reset,
            fmtLimit(rowSlo(slo, row)),
          );
        }
        if (fields.has("status")) {
          vals.push(fmtStatus(row, c, true));
        }
        console.log(vals.join(" "));
      }
    }
    console.log();
  }

  const informational = Object.entries(result.metrics)
    .filter(([, r]) => r.status === "no_slo")
    .sort(([, a], [, b]) => b.count - a.count);
  if (informational.length > 0) {
    const grouped = new Map<string, Array<[string, MetricResult]>>();
    for (const entry of informational) {
      const groupName = entry[1].group;
      const entries = grouped.get(groupName) ?? [];
      entries.push(entry);
      grouped.set(groupName, entries);
    }

    for (const [groupName, entries] of grouped) {
      console.log(`${c.bold}${c.cyan}${groupName}${c.reset}`);
      printGroupNote(groupName, c);
      for (const [metric, r] of entries) {
        console.log(
          `  ${metric.padEnd(48)} ${String(r.count).padStart(8)} ${fmtValue(r.p50, r.unit).padStart(10)} ${fmtValue(r.p95, r.unit).padStart(10)} ${fmtValue(r.max, r.unit).padStart(10)}`,
        );
      }
      console.log();
    }
  }

  printDrops(result.drops, c);
  if (args.dictation && result.breakdowns.length > 0) printBreakdowns(result, c);
  if (args.dictation && result.dictationAssets) printDictationAssets(result.dictationAssets, c);

  if (result.summary.violations > 0)
    console.error(
      `${c.yellow}${result.summary.violations} SLO verdict(s) over threshold (per device)${c.reset}`,
    );
  else console.error(`${c.green}All metrics within SLO thresholds${c.reset}`);
  const missing = missingVerdicts(result);
  if (missing > 0) {
    console.error(
      `${c.yellow}${missing} SLO verdict(s) missing: ingest dropped their device's events${c.reset}`,
    );
  }
}

function printCompact(result: ReviewOutput, args: ParsedArgs): void {
  const fields = args.fields ?? new Set(["p95", "slo", "status"]);
  const metrics: Record<string, Record<string, number | string | null>> = {};
  for (const [metric, r] of Object.entries(result.metrics)) {
    if (r.status === "no_slo") continue;
    const entry: Record<string, number | string | null> = {};
    if (fields.has("count")) entry.n = r.count;
    if (fields.has("tm99")) entry.tm99 = r.tm99;
    if (fields.has("p50")) entry.p50 = r.p50;
    if (fields.has("p95")) entry.p95 = r.p95;
    if (fields.has("p99")) entry.p99 = r.p99;
    if (fields.has("max")) entry.max = r.max;
    if (fields.has("slo")) entry.slo = r.slo?.limit ?? null;
    if (fields.has("status")) entry.s = r.status;
    for (const row of r.devices) {
      entry[`v.${row.device}`] = row.value;
      // A split scope's own limit; `slo` is the limit of every other row.
      if (row.limit !== undefined) entry[`l.${row.device}`] = row.limit;
    }
    metrics[metric] = entry;
  }
  console.log(
    JSON.stringify({
      s: result.summary,
      m: metrics,
      b: result.breakdowns,
      d: result.drops,
      a: result.dictationAssets,
      c: result.dictationConfig,
    }),
  );
}

function printHuman(result: ReviewOutput, args: ParsedArgs): void {
  if (args.wide) printWide(result, args);
  else printNarrow(result, args);
}

function exitGate(result: ReviewOutput, gateMode: boolean): void {
  if (gateMode && result.summary.violations > 0) process.exit(1);
}

interface ParsedArgs {
  dataDir: string | undefined;
  days: number;
  json: boolean;
  compact: boolean;
  wide: boolean;
  gate: boolean;
  noColor: boolean;
  help: boolean;
  dictation: boolean;
  models: boolean;
  http: boolean;
  fields: Set<string> | null;
  byTags: string[];
  svgOut: string | undefined;
  device: DeviceFamily | undefined;
  commit: string | undefined;
}

export function parseArgs(argv: string[]): ParsedArgs {
  const result: ParsedArgs = {
    dataDir: undefined,
    days: 7,
    json: false,
    compact: false,
    wide: false,
    gate: false,
    noColor: false,
    help: false,
    dictation: false,
    models: false,
    http: false,
    fields: null,
    byTags: [],
    svgOut: undefined,
    device: undefined,
    commit: undefined,
  };

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    switch (arg) {
      case "--data-dir":
        result.dataDir = argv[++i];
        break;
      case "--days":
        result.days = Math.max(1, parseInt(argv[++i] ?? "7", 10) || 7);
        break;
      case "--json":
        result.json = true;
        break;
      case "--compact":
        result.compact = true;
        break;
      case "--svg-out":
        result.svgOut = argv[++i];
        break;
      case "--wide":
        result.wide = true;
        break;
      case "--gate":
        result.gate = true;
        break;
      case "--no-color":
        result.noColor = true;
        break;
      case "--dictation":
        result.dictation = true;
        break;
      case "--models":
        result.models = true;
        break;
      case "--http":
        result.http = true;
        break;
      case "--by": {
        const raw = argv[++i] ?? "";
        result.byTags.push(
          ...raw
            .split(",")
            .map((s) => s.trim())
            .filter(Boolean),
        );
        break;
      }
      case "--fields": {
        const raw = argv[++i] ?? "";
        result.fields = new Set(
          raw
            .split(",")
            .map((s) => s.trim())
            .filter(Boolean),
        );
        break;
      }
      case "--device":
        result.device = parseDeviceFamily(argv[++i] ?? "", arg);
        break;
      case "--commit": {
        const commit = (argv[++i] ?? "").trim().toLowerCase();
        if (!/^[0-9a-f]{7,40}$/.test(commit))
          throw new Error("--commit takes a git commit (7-40 hex)");
        result.commit = commit;
        break;
      }
      case "--help":
      case "-h":
        result.help = true;
        break;
    }
  }

  // A release gate judges the build being released: a device still on an older
  // build must not fail it.
  if (result.gate && !result.commit) {
    throw new Error("--gate needs --commit <release candidate commit>");
  }
  result.byTags = [...new Set(result.byTags)];
  if (result.dictation && result.byTags.length === 0) {
    result.byTags = ["voice_engine", "trigger", "stt_provider", "stt_model"];
  }
  return result;
}

function printHelp(): void {
  console.error(`Oppi Telemetry Review

Phone-friendly by default. Use --wide for full tables.

  bun server/scripts/telemetry-review.ts
  bun server/scripts/telemetry-review.ts --wide
  bun server/scripts/telemetry-review.ts --days 1
  bun server/scripts/telemetry-review.ts --dictation --wide
  bun server/scripts/telemetry-review.ts --dictation --by voice_engine,trigger,stt_provider,stt_model
  bun server/scripts/telemetry-review.ts --models
  bun server/scripts/telemetry-review.ts --models --json
  bun server/scripts/telemetry-review.ts --http --days 1

Options:
  --data-dir <path>     Oppi data dir (default: ~/.config/oppi)
  --days <n>            Days of data (default: 7)
  --wide                Full table with all columns
  --dictation           Dictation-focused dashboard (UX + backend + assets)
                        Defaults to --by voice_engine,trigger,stt_provider,stt_model
  --models              Read-only routing review by exact provider/model, runtime, and tool.
                        Missing provider/model or runtime stays in an explicit untagged
                        bucket. Operational success is not accepted-task correctness.
  --http                Per-route server.http_request table: duration p50/p90/p99, event
                        count, status_code>=400 rate, and response_bytes p50/p90/max.
                        Nearest-rank percentiles. Raw events; fast successful routine
                        routes are omitted.
  --by <tags>           Breakdown tags (comma-separated). Example: voice_engine,stt_model
                        'boot' breaks down by app launch (client bootId), to tell a leak
                        from workload; 'device' by device family (iPhone, iPad, Mac). Breakdowns print only with --dictation; otherwise
                        read them from --json or --compact. Build rows are keyed build@commit.
  --device <family>     Only client events from iphone, ipad, or mac; server events stay
  --json                Machine-readable JSON
  --compact             Minimal JSON for agents
  --svg-out <path>      Write an app-viewable SVG trend dashboard to a file
  --fields <list>       Columns: p50,p95,p99,max,count,slo,status,tm99
  --commit <sha>        Judge only client events from this build (the release candidate);
                        server events stay
  --gate                Exit non-zero when any device misses an SLO; needs --commit
  --no-color            Disable ANSI colors
  --help                Show this help
`);
}

function main(): void {
  let args: ParsedArgs;
  try {
    args = parseArgs(process.argv.slice(2));
  } catch (err) {
    console.error(err instanceof Error ? err.message : String(err));
    process.exit(2);
  }
  if (args.help) {
    printHelp();
    process.exit(0);
  }

  const dataDir = resolve(
    args.dataDir ?? process.env.OPPI_DATA_DIR ?? join(homedir(), ".config", "oppi"),
  );
  const telemetryDir = join(dataDir, "diagnostics", "telemetry");
  const data = loadSamples(telemetryDir, args.days, args.device, args.commit);

  if (data.totalSamples === 0 && data.drops.length === 0) {
    const err = {
      error: "no_data",
      message: `No telemetry data found at ${telemetryDir}`,
      hint: "Check that the app is sending telemetry events and the data dir is correct. Try: --data-dir ~/.config/oppi",
      exit_code: 1,
    };
    if (args.json || args.compact) console.log(JSON.stringify(err));
    else {
      console.error(err.message);
      console.error(`  hint: ${err.hint}`);
    }
    process.exit(1);
  }

  if (args.models) {
    const modelsResult = reviewModels(data, { days: args.days });
    if (args.json || args.compact) {
      console.log(JSON.stringify(modelsResult, null, args.compact ? 0 : 2));
    } else {
      console.log(formatModelsReview(modelsResult, { noColor: args.noColor }));
    }
    return;
  }

  if (args.http) {
    const httpResult = reviewHttp(data, { days: args.days });
    if (args.json || args.compact) {
      console.log(JSON.stringify(httpResult, null, args.compact ? 0 : 2));
    } else {
      console.log(formatHttpReview(httpResult, { noColor: args.noColor }));
    }
    return;
  }

  const result = review(data, {
    days: args.days,
    dataDir,
    dictationOnly: args.dictation,
    byTags: args.byTags,
    ...(args.commit ? { commit: args.commit } : {}),
  });

  let writtenSvgPath: string | null = null;
  if (args.svgOut) {
    const svgMetrics = visibleSloEntries(args.dictation)
      .map(([metric]) => metric)
      .filter((metric) => (result.metrics[metric]?.devices.length ?? 0) > 0);
    const trendBuckets = buildTrendBuckets(data, svgMetrics, {
      days: args.days,
      dictationOnly: args.dictation,
    });
    const svg = buildTelemetryTrendSvg(result, trendBuckets, {
      dictationOnly: args.dictation,
      title: args.dictation
        ? "Oppi Dictation Telemetry Trend Review"
        : "Oppi Telemetry Trend Review",
    });
    writtenSvgPath = writeSvgReport(args.svgOut, svg);
  }

  if (args.compact) {
    printCompact(result, args);
    if (writtenSvgPath) console.error(`SVG report: ${writtenSvgPath}`);
    exitGate(result, args.gate);
    return;
  }
  if (args.json) {
    console.log(JSON.stringify(result, null, 2));
    if (writtenSvgPath) console.error(`SVG report: ${writtenSvgPath}`);
    exitGate(result, args.gate);
    return;
  }

  printHuman(result, args);
  if (writtenSvgPath) {
    console.log();
    console.log(`SVG report: ${writtenSvgPath}`);
  }
  exitGate(result, args.gate);
}

if (import.meta.main) {
  main();
}
