import { defineRegistry } from "@earendil-works/chord";
import type { Schema, Static } from "@earendil-works/pi-schema";
import { isRecord } from "./json-shape.js";
import type { SourceKind } from "./types/sources.js";

/**
 * Live-document sources, the author's side (`oppi/v1`): a plugin contributes a named, read-only,
 * parameterised read whose answer is rows (served as CSV) or one GeoJSON document. A document
 * names it by a data path, `source:metrics/series.csv?range=7d`; the server checks the path's
 * parameters against `params` before `read` runs, then bounds, caches and serves the answer
 * (`source-reads.ts`). Core does no time arithmetic: `timeWindow` is a library a source calls.
 *
 * ```ts
 * const cpu = defineSource({
 *   name: "metrics/cpu",
 *   description: "Host CPU, one row per bucket.",
 *   params: obj({ range: opt(oneOf(["1h", "24h"], { default: "24h" })) }),
 *   columns: { t: "Bucket start, UTC ISO time", host_cpu: "Mean, %" },
 *   async read({ range }) { return { rows: [...], maxAge: 30 }; },
 * });
 * export default defineFacet((_host, self) => {
 *   self.contribute(Extensions, defineExtension({ name: "my-metrics" }));
 *   self.contribute(Sources, [cpu]);
 * });
 * ```
 *
 * A plugin that contributes a source must contribute its extension too: the extension's switch
 * is the source's, and a disabled extension's sources answer `unknown_source`.
 * Public guide: `docs/extensions/sources.md`.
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
  /** Answers kept for their `maxAge`, across every source. */
  cachedAnswers: 64,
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
export type SourceCell = string | number | boolean | null;
export type SourceRow = Readonly<Record<string, SourceCell | undefined>>;

/** What a read answers. `maxAge` (seconds) is how long the answer stays fresh. */
export type SourceAnswer =
  | { readonly rows: readonly SourceRow[]; readonly maxAge?: number }
  | { readonly geojson: object; readonly maxAge?: number };

export interface SourceReadContext {
  /** Aborted when the read runs past its time limit. */
  readonly signal: AbortSignal;
}

/** A source as `defineSource` returns it and `Sources` holds it. */
export interface SourceDefinition<Params = Record<string, unknown>> {
  readonly name: string;
  readonly description: string;
  readonly kind: SourceKind;
  /** An `obj()` of scalars and lists of scalars, each optional unless the source cannot read without it. */
  readonly params: Schema<Params>;
  /** Column name → what it holds; the CSV header in this order. Empty for `geojson`. */
  readonly columns: Readonly<Record<string, string>>;
  readonly timeoutMs: number;
  read(params: Params, context: SourceReadContext): Promise<SourceAnswer>;
}

/**
 * A read's refusal in words for the person reading the document: "Sampling is off. Turn it on
 * in Server Settings." Its message reaches the device; any other throw reaches it only as "did
 * not answer", with the detail in the server log.
 * @public
 */
export class SourceError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "SourceError";
  }
}

/**
 * Declares a source. Throws when the declaration breaks a rule, which is the plugin's load error.
 * @public
 */
export function defineSource<S extends Schema<Record<string, unknown>>>(source: {
  readonly name: string;
  readonly description: string;
  readonly kind?: SourceKind;
  readonly params: S;
  readonly columns?: Readonly<Record<string, string>>;
  readonly timeoutMs?: number;
  read(params: Static<S>, context: SourceReadContext): Promise<SourceAnswer>;
}): SourceDefinition<Static<S>> {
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
  if (problem) throw new Error(`Source ${JSON.stringify(source.name)}: ${problem}`);
  return Object.freeze(definition);
}

/** Why `value` is not a source core can serve, or undefined. */
export function sourceProblem(value: unknown): string | undefined {
  if (!isRecord(value)) return "not an object";
  if (typeof value.name !== "string" || !new RegExp(SOURCE_NAME_PATTERN).test(value.name))
    return `its name must match ${SOURCE_NAME_PATTERN} (<source>/<dataset>)`;
  if (typeof value.description !== "string" || !value.description.trim())
    return "it has no description";
  if (value.kind !== "rows" && value.kind !== "geojson") return "its kind must be rows or geojson";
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
  if (value.kind === "geojson") {
    if (names.length > 0) return "a geojson source has no columns";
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
export const Sources = defineRegistry<readonly SourceDefinition[], readonly HostedSource[]>(
  "oppi.sources",
  { version: 1 },
);

/** A composed source: its definition and the extension whose switch it follows. */
export interface HostedSource {
  readonly definition: SourceDefinition;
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

/** A duration in milliseconds: `<n>` and a unit (`m h d w mo y`), or undefined when it is not one. */
function parseDuration(text: string): number | undefined {
  const match = /^([1-9][0-9]{0,5})(mo|m|h|d|w|y)$/.exec(text);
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
 * Throws `SourceError` for a value it cannot read, a range past `maxRange`, a period outside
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
  if (typeof range !== "string") throw new SourceError("range is missing: write range=24h");
  let rangeMs: number;
  if (range === "all") {
    if (maxRangeMs === undefined) throw new SourceError("range all is not offered here");
    rangeMs = maxRangeMs;
  } else {
    const parsed = parseDuration(range);
    if (parsed === undefined)
      throw new SourceError(`range ${range} is not a duration: write 1h, 24h, 7d, 3mo or 1y`);
    if (maxRangeMs !== undefined && parsed > maxRangeMs)
      throw new SourceError(`range ${range}: at most ${options.maxRange}`);
    rangeMs = parsed;
  }

  const period = params.period;
  let periodMs: number;
  if (period === undefined || period === "auto") {
    const longest = periods[periods.length - 1] as { ms: number };
    periodMs = (periods.find((entry) => rangeMs / entry.ms <= options.points) ?? longest).ms;
  } else {
    const chosen = periods.find((entry) => entry.period === period);
    if (!chosen)
      throw new SourceError(
        `period ${String(period)}: choose auto, ${listWords(periods.map((entry) => entry.period))}`,
      );
    periodMs = chosen.ms;
    const rows = Math.ceil(rangeMs / periodMs);
    if (rows > SOURCE_LIMITS.rows)
      throw new SourceError(
        `period ${chosen.period} over ${range} is ${rows.toLocaleString("en-US")} rows (limit ${SOURCE_LIMITS.rows.toLocaleString("en-US")}); choose a longer period`,
      );
  }

  let shiftMs = 0;
  if (params.shift !== undefined) {
    const parsed = typeof params.shift === "string" ? parseDuration(params.shift) : undefined;
    if (parsed === undefined)
      throw new SourceError(`shift ${String(params.shift)} is not a duration: write 1d or 7d`);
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
