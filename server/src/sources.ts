import { defineRegistry } from "@earendil-works/chord";
import type { Schema, Static } from "@earendil-works/pi-schema";
import { isRecord } from "./shared/json-shape.js";
import type { DataSourceKind } from "./types/sources.js";

/**
 * Data sources for live documents, the author's side (`oppi/v1`): a plugin contributes a named,
 * read-only, parameterised read whose answer is rows (served as CSV), one GeoJSON document, or
 * one audio track (a file on the server, which the app plays in byte ranges). A document names it
 * by a data path, `datasource:metrics/series.csv?range=7d`; the server checks the path's
 * parameters against `params` before `read` runs, then bounds, caches and serves the answer
 * (`source-reads.ts`). Core does no time arithmetic: `timeWindow` is a library a data source
 * calls.
 *
 * ```ts
 * const cpu = defineDataSource({
 *   name: "metrics/cpu",
 *   description: "Host CPU, one row per bucket.",
 *   params: obj({ range: opt(oneOf(["1h", "24h"], { default: "24h" })) }),
 *   columns: { t: "Bucket start, UTC ISO time", host_cpu: "Mean, %" },
 *   async read({ range }) { return { rows: [...], maxAge: 30 }; },
 * });
 * export default definePlugin({
 *   extension: defineExtension({ name: "my-metrics" }),
 *   dataSources: [cpu],
 * });
 * ```
 *
 * The plugin's extension is its data sources' switch: a disabled extension's data sources answer
 * `unknown_data_source`, and a `defineFacet` plugin that contributes data sources without an
 * extension fails to load.
 * Public guide: linked from `docs/oppi-server.md`.
 * @public
 */

/** `<source>/<dataset>`: lowercase, a letter first; the dataset may hold `_`. */
export const SOURCE_NAME_PATTERN = "^[a-z][a-z0-9-]{0,31}/[a-z][a-z0-9_-]{0,63}$";
/** A parameter's name, which is also the control that feeds it. */
export const SOURCE_PARAM_PATTERN = "^[a-z][a-z0-9_]{0,31}$";
/** A column's name: the CSV header and a chart's `field`. */
export const SOURCE_COLUMN_PATTERN = "^[A-Za-z_][A-Za-z0-9_]{0,63}$";

/** What core enforces on every read. */
export const SOURCE_LIMITS = {
  /** Characters in one parameter value. */
  valueChars: 256,
  /** Bytes of a request's path and query. */
  pathBytes: 2048,
  /** Rows in one answer. */
  rows: 10_000,
  /** Bytes of one answer, CSV or GeoJSON. */
  bytes: 2 * 1024 * 1024,
  /** A read's time limit when the source sets none, and the most it may set. */
  timeoutMs: 5_000,
  maxTimeoutMs: 30_000,
  /** Answers kept for their `maxAge`, across every source: at most this many, and these bytes. */
  cachedAnswers: 64,
  cachedBytes: 16 * 1024 * 1024,
  /**
   * Reads running at once, of one source and of all of them. A read counts until its `read`
   * settles, so one that ran past its time limit and ignored the abort still holds its place.
   */
  readsPerSource: 4,
  reads: 16,
  /** The longest `maxAge` served, in seconds: HTTP's own ceiling for `max-age` (RFC 9111). */
  maxAgeSeconds: 2_147_483_648,
} as const;

/** Duration units `timeWindow` reads: minutes, hours, days, weeks, months (30 d), years (365 d). */
export const DURATION_UNITS_MS: Readonly<Record<string, number>> = {
  m: 60_000,
  h: 3_600_000,
  d: 86_400_000,
  w: 7 * 86_400_000,
  mo: 30 * 86_400_000,
  y: 365 * 86_400_000,
};

/** One CSV cell; `null` (or a missing key) is an empty cell, a gap in a chart. */
export type DataSourceCell = string | number | boolean | null;
export type DataSourceRow = Readonly<Record<string, DataSourceCell | undefined>>;

/**
 * The track an `audio` data source answers: which file on the server plays, and the words Now
 * Playing shows over the file's own tags. The path never leaves the server: a device gets the
 * bytes in ranges under the file's version, its type, and the label.
 * @public
 */
export interface DataSourceTrack {
  /** An absolute path to a file of an audio type the server serves (`.mp3`, `.m4a`, `.wav`, …). */
  readonly file: string;
  readonly title?: string;
  readonly artist?: string;
  readonly album?: string;
}

/**
 * What a read answers. `maxAge` (seconds) is how long the answer stays fresh; for a track it is
 * how long the answer (which file) stands, and the bytes are kept by the file's own version.
 */
export type DataSourceAnswer =
  | { readonly rows: readonly DataSourceRow[]; readonly maxAge?: number }
  | { readonly geojson: object; readonly maxAge?: number }
  | { readonly audio: DataSourceTrack; readonly maxAge?: number };

export interface DataSourceReadContext {
  /** Aborted when the read runs past its time limit. */
  readonly signal: AbortSignal;
}

/** A source as `defineDataSource` returns it and `DataSources` holds it. */
export interface DataSourceDefinition<Params = Record<string, unknown>> {
  readonly name: string;
  readonly description: string;
  readonly kind: DataSourceKind;
  /** An `obj()` of scalars and lists of scalars, each optional unless the source cannot read without it. */
  readonly params: Schema<Params>;
  /** Column name → what it holds; the CSV header in this order. Empty for `geojson` and `audio`. */
  readonly columns: Readonly<Record<string, string>>;
  readonly timeoutMs: number;
  read(params: Params, context: DataSourceReadContext): Promise<DataSourceAnswer>;
}

/**
 * A read's refusal in words for the person reading the document: "Sampling is off. Turn it on
 * in Server Settings." Its message reaches the device; any other throw reaches it only as "did
 * not answer", with the detail in the server log.
 * @public
 */
export class DataSourceError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "DataSourceError";
  }
}

/**
 * Declares a source. Throws when the declaration breaks a rule, which is the plugin's load error.
 * @public
 */
export function defineDataSource<S extends Schema<Record<string, unknown>>>(source: {
  readonly name: string;
  readonly description: string;
  readonly kind?: DataSourceKind;
  readonly params: S;
  readonly columns?: Readonly<Record<string, string>>;
  readonly timeoutMs?: number;
  read(params: Static<S>, context: DataSourceReadContext): Promise<DataSourceAnswer>;
}): DataSourceDefinition<Static<S>> {
  const definition = {
    name: source.name,
    description: source.description,
    kind: source.kind ?? "rows",
    params: source.params as Schema<Static<S>>,
    columns: Object.freeze({ ...(source.columns ?? {}) }),
    timeoutMs: source.timeoutMs ?? SOURCE_LIMITS.timeoutMs,
    read: source.read,
  };
  const problem = sourceProblem(definition);
  if (problem) throw new Error(`Data source ${JSON.stringify(source.name)}: ${problem}`);
  return Object.freeze(definition);
}

/** Why `value` is not a source core can serve, or undefined. */
export function sourceProblem(value: unknown): string | undefined {
  if (!isRecord(value)) return "not an object";
  if (typeof value.name !== "string" || !new RegExp(SOURCE_NAME_PATTERN).test(value.name))
    return `its name must match ${SOURCE_NAME_PATTERN} (<source>/<dataset>)`;
  if (typeof value.description !== "string" || !value.description.trim())
    return "it has no description";
  if (value.kind !== "rows" && value.kind !== "geojson" && value.kind !== "audio")
    return "its kind must be rows, geojson or audio";
  if (typeof value.read !== "function") return "it has no read function";
  const timeout = value.timeoutMs;
  if (
    typeof timeout !== "number" ||
    !Number.isInteger(timeout) ||
    timeout < 1 ||
    timeout > SOURCE_LIMITS.maxTimeoutMs
  )
    return `its timeoutMs must be a whole number from 1 to ${SOURCE_LIMITS.maxTimeoutMs}`;
  const paramsProblem = paramsSchemaProblem(value.params);
  if (paramsProblem) return paramsProblem;
  const columns = value.columns;
  if (!isRecord(columns)) return "its columns must be an object";
  const names = Object.keys(columns);
  if (value.kind !== "rows") {
    if (names.length > 0)
      return `${value.kind === "audio" ? "an audio" : "a geojson"} data source has no columns`;
  } else {
    if (names.length === 0) return "it declares no columns";
    const pattern = new RegExp(SOURCE_COLUMN_PATTERN);
    for (const name of names) {
      if (!pattern.test(name)) return `column ${JSON.stringify(name)} must match ${pattern.source}`;
      if (typeof columns[name] !== "string") return `column ${JSON.stringify(name)} has no words`;
    }
  }
  return undefined;
}

/**
 * Params are flat strings on the wire: an object schema that rejects undeclared names, whose
 * properties are scalars, a choice of scalars, or a list of either (comma-separated).
 */
function paramsSchemaProblem(schema: unknown): string | undefined {
  if (!isRecord(schema) || schema.type !== "object" || !isRecord(schema.properties))
    return "its params must be an obj() schema";
  if (schema.additionalProperties !== false)
    return "its params must reject names they do not declare (no { open: true })";
  const pattern = new RegExp(SOURCE_PARAM_PATTERN);
  for (const [name, property] of Object.entries(schema.properties)) {
    if (!pattern.test(name)) return `param ${JSON.stringify(name)} must match ${pattern.source}`;
    const item = isRecord(property) && property.type === "array" ? property.items : property;
    if (!isScalarSchema(item))
      return `param "${name}" must be a string, number, integer, boolean, oneOf(), or a list of one`;
  }
  return undefined;
}

const SCALAR_TYPES = new Set(["string", "number", "integer", "boolean"]);

function isScalarSchema(schema: unknown): boolean {
  if (!isRecord(schema)) return false;
  if (Array.isArray(schema.enum))
    return schema.enum.every((value) => value === null || typeof value !== "object");
  return typeof schema.type === "string" && SCALAR_TYPES.has(schema.type);
}

/**
 * Oppi's registry of sources. A plugin, built-in or the owner's, contributes its sources as one
 * list (Chord takes one contribution per registry from a facet); the plugin host composes them
 * by name (first in install order wins) and keeps each with its extension's name.
 */
export const DataSources = defineRegistry<readonly DataSourceDefinition[], readonly HostedSource[]>(
  "oppi.sources",
  { version: 1 },
);

/** A composed source: its definition and the extension whose switch it follows. */
export interface HostedSource {
  readonly definition: DataSourceDefinition;
  readonly extension: string;
}

/**
 * The loaded plugins' sources, enabled or not: the plugin host sets it after its first load. One
 * process-wide slot like the screens one, outside `oppi/v1`.
 */
let loaded: (() => readonly HostedSource[]) | undefined;

export function serveSources(sources: () => readonly HostedSource[]): void {
  loaded = sources;
}

/** The loaded sources whose extension `enabled` says is on; a disabled one's are unknown to reads. */
export function enabledSources(enabled: (extension: string) => boolean): HostedSource[] {
  return (loaded?.() ?? []).filter((source) => enabled(source.extension));
}

/** A duration as written: `<n>` and a unit. A document's range and period controls offer these. */
export const DURATION_PATTERN = "^([1-9][0-9]{0,5})(mo|m|h|d|w|y)$";

/** A duration in milliseconds: `<n>` and a unit (`m h d w mo y`), or undefined when it is not one. */
function parseDuration(text: string): number | undefined {
  const match = new RegExp(DURATION_PATTERN).exec(text);
  if (!match) return undefined;
  return Number(match[1]) * (DURATION_UNITS_MS[match[2] as string] as number);
}

/** The window `timeWindow` gives a source to read, all in epoch milliseconds. */
export interface TimeWindow {
  /** The first period's start, on a period boundary. */
  readonly from: number;
  /** The end: now, or now less `shift`. */
  readonly to: number;
  readonly periodMs: number;
  /** How much earlier than now the window is; add it to a row's time to lay it over now. */
  readonly shiftMs: number;
}

/**
 * Turns a document's `range`, `period` and `shift` (as written: `24h`, `auto`, `7d`) into the
 * window a source reads. `auto` (or no period) is the shortest of `periods` that keeps the range
 * within `points` rows, else the longest; `all` is `maxRange`. Months are 30 days, years 365.
 * Throws `DataSourceError` for a value it cannot read, a range past `maxRange`, a period outside
 * `periods`, or one that makes more rows than core serves.
 * @public
 */
export function timeWindow(
  params: { readonly range?: unknown; readonly period?: unknown; readonly shift?: unknown },
  options: {
    readonly periods: readonly string[];
    readonly points: number;
    readonly maxRange?: string;
    /** Now, for a test; `Date.now()` otherwise. */
    readonly now?: number;
  },
): TimeWindow {
  const maxRangeMs = options.maxRange === undefined ? undefined : parseDuration(options.maxRange);
  if (options.maxRange !== undefined && maxRangeMs === undefined)
    throw new Error(`timeWindow: maxRange ${JSON.stringify(options.maxRange)} is not a duration`);
  const periods = options.periods.map((period) => {
    const ms = parseDuration(period);
    if (ms === undefined)
      throw new Error(`timeWindow: period ${JSON.stringify(period)} is not a duration`);
    return { period, ms };
  });
  if (periods.length === 0) throw new Error("timeWindow: periods is empty");
  periods.sort((a, b) => a.ms - b.ms);

  const range = params.range;
  if (typeof range !== "string") throw new DataSourceError("range is missing: write range=24h");
  let rangeMs: number;
  if (range === "all") {
    if (maxRangeMs === undefined) throw new DataSourceError("range all is not offered here");
    rangeMs = maxRangeMs;
  } else {
    const parsed = parseDuration(range);
    if (parsed === undefined)
      throw new DataSourceError(`range ${range} is not a duration: write 1h, 24h, 7d, 3mo or 1y`);
    if (maxRangeMs !== undefined && parsed > maxRangeMs)
      throw new DataSourceError(`range ${range}: at most ${options.maxRange}`);
    rangeMs = parsed;
  }

  const period = params.period;
  let chosen: { period: string; ms: number };
  if (period === undefined || period === "auto") {
    const longest = periods[periods.length - 1] as { period: string; ms: number };
    chosen = periods.find((entry) => rangeMs / entry.ms <= options.points) ?? longest;
  } else {
    const named = periods.find((entry) => entry.period === period);
    if (!named)
      throw new DataSourceError(
        `period ${String(period)}: choose auto, ${listWords(periods.map((entry) => entry.period))}`,
      );
    chosen = named;
  }
  const periodMs = chosen.ms;
  // Also for `auto`: when no period keeps the range within `points`, the longest may still make
  // more rows than core serves.
  const rows = Math.ceil(rangeMs / periodMs);
  if (rows > SOURCE_LIMITS.rows)
    throw new DataSourceError(
      `period ${chosen.period} over ${range} is ${rows.toLocaleString("en-US")} rows (limit ${SOURCE_LIMITS.rows.toLocaleString("en-US")}); choose a longer period`,
    );

  let shiftMs = 0;
  if (params.shift !== undefined) {
    const parsed = typeof params.shift === "string" ? parseDuration(params.shift) : undefined;
    if (parsed === undefined)
      throw new DataSourceError(`shift ${String(params.shift)} is not a duration: write 1d or 7d`);
    shiftMs = parsed;
  }

  const to = (options.now ?? Date.now()) - shiftMs;
  const from = Math.floor((to - rangeMs) / periodMs) * periodMs;
  return { from, to, periodMs, shiftMs };
}

/** `a, b or c`. */
export function listWords(words: readonly string[]): string {
  if (words.length <= 1) return words.join("");
  return `${words.slice(0, -1).join(", ")} or ${words.at(-1)}`;
}
