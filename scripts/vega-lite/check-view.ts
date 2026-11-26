#!/usr/bin/env bun
/**
 * Checks the ```vega-lite blocks of a view document (a `*.view.md`, or Markdown for a chat reply)
 * against what the Oppi app draws: the subset it draws natively, `protocol/vega-lite-subset.json`,
 * and, for anything else, the official Vega engine it ships (`clients/apple/Oppi/Resources/
 * VegaEngine`), whose own Vega-Lite compiler this script runs on the block. The app's renderer
 * tests read the same table, so a block this script passes is one the app draws.
 * Contributor and agent guidance is `dev/vega-lite-views.md`.
 *
 *   bun scripts/vega-lite/check-view.ts <file.view.md | -> [--root <dir>] [--json]
 *
 * Data paths resolve like the app resolves them: against the document's folder, or `--root`
 * (the workspace root, for chat Markdown and stdin). Files are only measured: size and row count.
 *
 * Verdicts per block:
 *   ok      — the app draws it natively (warnings name styling it ignores)
 *   vega    — valid Vega-Lite outside the subset: the app draws it through the Vega engine,
 *             static, with a tap readout (`outside` says why it is not native)
 *   card    — the app shows its card: data off the device, or over a load or row cap
 *   invalid — broken for every renderer: bad JSON, a spec Vega-Lite rejects, a param read from
 *             another block, a missing file
 *
 * Exits 1 when any block is a card or invalid.
 *
 * The reasons it prints are the app's: the data and named-data ones come from the shared
 * `reasons` templates in `protocol/vega-lite-subset.json` (Apple `VegaLiteReason` prints the same
 * text), and the rest keep the app's wording after the location, so an agent fixes exactly what
 * the card would say.
 *
 * Named inline data: a ```csv id=NAME (or tsv) fence in the same file is the data a block reads
 * with `"data": {"name": "NAME"}`, wherever the two sit. A fence still open at the end of the
 * text, an indented fence, and a name two fences share are not data.
 *
 * Linked blocks: a ```csv or ```tsv fence with `src=FILE` reads its table from that file (checked
 * like a `data.url`), and a csv, tsv or geojson fence with `select=PARAM` (or `select=a,b`) joins
 * selections, which a ```vega-lite block of the same document must define. Each is reported as a
 * block of its own.
 */
import { existsSync, readFileSync, statSync } from "node:fs";
import { dirname, isAbsolute, join, resolve } from "node:path";
import { createContext, runInContext } from "node:vm";

import { analyzeLinks, type LinkGroup } from "./links.ts";

export type Verdict = "ok" | "vega" | "card" | "invalid";

export interface BlockResult {
  line: number;
  /** A linked block's fence language (`csv`, `geojson`); absent for a vega-lite block. */
  fence?: string;
  verdict: Verdict;
  errors: string[];
  /** Why the native renderer does not draw it: the Vega engine does. */
  outside: string[];
  /** Why the app shows the card instead of a chart. */
  card: string[];
  warnings: string[];
}

export interface Subset {
  topLevelKeys: string[];
  ignoredTopLevelKeys: string[];
  marks: string[];
  /** Marks drawn as the layers Vega-Lite expands them into. */
  compositeMarks: string[];
  markProperties: string[];
  errorExtents: string[];
  channels: string[];
  fieldKeys: string[];
  /** Keys of a facet field: `facet`, `row`, `column`. */
  facetFieldKeys: string[];
  binKeys: string[];
  stackOffsets: string[];
  types: string[];
  aggregates: string[];
  timeUnits: string[];
  scaleTypes: string[];
  scaleKeys: string[];
  axisKeys: string[];
  legendKeys: string[];
  transforms: string[];
  regressionMethods: string[];
  windowOps: string[];
  interpolations: string[];
  selectionTypes: string[];
  selectionEncodings: string[];
  selectionEvents: string[];
  selectionBindings: string[];
  expressionFunctions: string[];
  expressionConstants: string[];
  limits: {
    specBytes: number;
    inlineRows: number;
    csvBytes: number;
    jsonBytes: number;
    parsedRows: number;
    /** Rows a chart drawn by the Vega engine may read, all sources together. */
    engineRows: number;
  };
  /** Fences whose `id=NAME` makes their text the file's named data. */
  namedDataFenceLanguages: string[];
  /** Fences whose `src=FILE` reads their table from a file. */
  sourceFenceLanguages: string[];
  /** Fences whose `select=PARAM` joins a selection a vega-lite block defines. */
  linkedFenceLanguages: string[];
  /** Reason templates the app's cards print; `{name}`, `{url}`, `{file}`, `{size}`, `{cap}`, `{type}`, `{rows}`. */
  reasons: Record<string, string>;
}

/** What the checker may learn about a data file. */
export interface FileProbe {
  /** Byte size, or undefined when there is no such file. */
  size(path: string): number | undefined;
  read(path: string): string;
}

export const SUBSET_PATH = join(
  import.meta.dir,
  "..",
  "..",
  "protocol",
  "vega-lite-subset.json",
);

export function loadSubset(path = SUBSET_PATH): Subset {
  return JSON.parse(readFileSync(path, "utf8")) as Subset;
}

const ENGINE_PATH = join(
  import.meta.dir,
  "..",
  "..",
  "clients",
  "apple",
  "Oppi",
  "Resources",
  "VegaEngine",
);

/** The bundled engine's globals: `vega` and `vegaLite`, as the app's context holds them. */
export interface Engine {
  vega: Record<string, any>;
  vegaLite: {
    compile: (spec: unknown, options?: unknown) => { spec: unknown };
  };
}
let engine: Engine | undefined;

/** The Vega and Vega-Lite bundles the app ships, loaded once into their own context. */
export function loadEngine(): Engine {
  if (!engine) {
    const context = createContext({
      structuredClone,
      console: { log() {}, warn() {}, error() {}, info() {}, debug() {} },
      setTimeout,
      clearTimeout,
      setInterval,
      clearInterval,
      performance,
    });
    for (const file of ["vega.min.js", "vega-lite.min.js"])
      runInContext(readFileSync(join(ENGINE_PATH, file), "utf8"), context);
    engine = { vega: context.vega, vegaLite: context.vegaLite } as Engine;
  }
  return engine;
}

/** The app's Vega-Lite compiler run on `spec`: throws its error when it rejects it. */
function compileWithEngine(spec: unknown): void {
  loadEngine().vegaLite.compile(spec, { logger: undefined });
}

/** A reason exactly as the app's fallback card prints it, so a fix here fixes there too. */
export function reason(
  subset: Subset,
  key: keyof Subset["reasons"],
  values: Record<string, string> = {},
): string {
  let text = subset.reasons[key] ?? key;
  for (const [name, value] of Object.entries(values))
    text = text.replaceAll(`{${name}}`, value);
  return text;
}

/** A count in a shared reason: grouped, and the same as the app prints it. */
export function reasonRows(count: number): string {
  return count.toLocaleString("en-US");
}

/** Bytes named the way the app's card names them (`VegaLiteBudget.describeBytes`). */
export function describeBytes(count: number): string {
  if (count >= 1024 * 1024) return `${(count / 1_048_576).toFixed(1)} MB`;
  if (count >= 1024) return `${Math.floor(count / 1024)} KB`;
  return `${count} bytes`;
}

/** Views that hold other views: native at the top level, one level deep. */
const COMPOUND_KEYS = ["hconcat", "vconcat", "concat", "facet", "repeat"];
/** The facet channels, which make a facet of the rest of the view. */
const FACET_CHANNELS = ["row", "column", "facet"];

type Json = unknown;
type JsonObject = Record<string, unknown>;

const isObject = (value: Json): value is JsonObject =>
  typeof value === "object" && value !== null && !Array.isArray(value);
const list = (value: Json): Json[] => (Array.isArray(value) ? value : []);
const unknownKeys = (value: Json, allowed: ReadonlySet<string>): string[] =>
  isObject(value) ? Object.keys(value).filter((key) => !allowed.has(key)) : [];

interface Block {
  lang: string;
  /** The whole info string as written (`csv id=rows`). */
  info: string;
  body: string;
  line: number;
}

/** A ```csv id=NAME fence's text, as the app reads it. */
export interface NamedSource {
  language: string;
  text: string;
}

/** A file's named inline data: first fence per name, plus names two fences share. */
export interface NamedData {
  sources: Map<string, NamedSource>;
  duplicates: Set<string>;
}

function fencedBlocks(text: string): Block[] {
  const lines = text.split("\n");
  const blocks: Block[] = [];
  for (let index = 0; index < lines.length; index++) {
    const match = /^ {0,3}(`{3,}|~{3,})[ \t]*(.*)$/.exec(lines[index] ?? "");
    if (!match) continue;
    const fence = match[1] ?? "```";
    const info = (match[2] ?? "").trim();
    // A backtick fence's info string cannot hold a backtick (CommonMark), so that line is prose.
    if (fence[0] === "`" && info.includes("`")) continue;
    const closing = new RegExp(`^\\s*\\${fence[0]}{${fence.length},}\\s*$`);
    const start = index;
    const body: string[] = [];
    for (
      index++;
      index < lines.length && !closing.test(lines[index] ?? "");
      index++
    )
      body.push(lines[index] ?? "");
    // An unclosed fence is still streaming: its text is not data yet.
    if (index >= lines.length) break;
    blocks.push({
      lang: (info.split(/\s+/)[0] ?? "").toLowerCase(),
      info,
      body: body.join("\n"),
      line: start + 1,
    });
  }
  return blocks;
}

/**
 * A fence's `key=value` attributes after its language, as the app's `MarkdownFenceInfo` reads
 * them: a bare word, an empty key or an empty value is not one, and the first of two keys wins.
 */
export function fenceAttributes(info: string): Map<string, string> {
  const attributes = new Map<string, string>();
  for (const token of info.split(/\s+/).slice(1)) {
    const equals = token.indexOf("=");
    if (equals <= 0 || equals === token.length - 1) continue;
    const key = token.slice(0, equals);
    if (!attributes.has(key)) attributes.set(key, token.slice(equals + 1));
  }
  return attributes;
}

/** The named inline data of a document: `id=NAME` on a csv or tsv fence. */
export function namedData(blocks: Block[], subset: Subset): NamedData {
  const data: NamedData = { sources: new Map(), duplicates: new Set() };
  for (const block of blocks) {
    if (!subset.namedDataFenceLanguages.includes(block.lang)) continue;
    const name = fenceAttributes(block.info).get("id");
    if (!name) continue;
    if (data.sources.has(name)) data.duplicates.add(name);
    else data.sources.set(name, { language: block.lang, text: block.body });
  }
  return data;
}

/** Names an expression reads that the app's expression evaluator does not know. */
export function expressionIssues(
  expression: string,
  subset: Subset,
  params: ReadonlySet<string>,
): string[] {
  const functions = new Set(subset.expressionFunctions);
  const constants = new Set(subset.expressionConstants);
  const issues = new Set<string>();
  const stripped = expression.replace(
    /'(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*"/g,
    "''",
  );
  const pattern = /([.$\w]?)\b([A-Za-z_$][\w$]*)\s*(\()?/g;
  for (const match of stripped.matchAll(pattern)) {
    const [, before, id = "", call] = match;
    if (before === ".") continue;
    if (call) {
      if (!functions.has(id))
        issues.add(`expression function ${id}() is outside the subset`);
    } else if (!constants.has(id) && !params.has(id)) {
      issues.add(`expression name '${id}' is outside the subset`);
    }
  }
  return [...issues];
}

function fileKind(url: string, format: Json): "csv" | "json" {
  const type =
    isObject(format) && typeof format.type === "string"
      ? format.type.toLowerCase()
      : undefined;
  if (type === "json") return "json";
  if (type) return "csv";
  return url.toLowerCase().endsWith(".json") ? "json" : "csv";
}

/**
 * What the app says about a data file a block reads (`data.url` or `src=`): a card for data off the
 * device or over a cap, an error for a file that is not there, else its row count.
 */
function checkFile(
  url: string,
  kind: "csv" | "json",
  subset: Subset,
  files: FileProbe,
  resolvePath: (path: string) => string,
): { card?: string; error?: string; rows?: number } {
  if (/^[a-z][a-z0-9+.-]+:/i.test(url) && !url.startsWith("file:"))
    return { card: reason(subset, "notLocalFile", { url }) };
  const path = resolvePath(url);
  const size = files.size(path);
  const file = url.split("/").pop() ?? url;
  if (size === undefined)
    return { error: reason(subset, "fileUnreadable", { file }) };
  const cap =
    kind === "json" ? subset.limits.jsonBytes : subset.limits.csvBytes;
  if (size > cap) {
    return {
      card: reason(subset, "fileTooLarge", {
        file,
        size: describeBytes(size),
        cap: describeBytes(cap),
        type: kind.toUpperCase(),
      }),
    };
  }
  try {
    const rows = countRows(files.read(path), kind);
    if (rows > subset.limits.parsedRows) {
      return {
        rows,
        card: reason(subset, "fileTooManyRows", {
          file,
          rows: reasonRows(rows),
          cap: reasonRows(subset.limits.parsedRows),
        }),
      };
    }
    return { rows };
  } catch (readError: unknown) {
    return {
      error: `${reason(subset, "fileUnreadable", { file })}: ${(readError as Error).message}`,
    };
  }
}

/** A csv, tsv or geojson fence that reads `src=` or joins `select=`; undefined for any other. */
function checkLinkedBlock(
  block: Block,
  subset: Subset,
  docParams: ReadonlySet<string>,
  files: FileProbe,
  resolvePath: (path: string) => string,
): BlockResult | undefined {
  const attributes = fenceAttributes(block.info);
  const src = subset.sourceFenceLanguages.includes(block.lang)
    ? attributes.get("src")
    : undefined;
  const select = subset.linkedFenceLanguages.includes(block.lang)
    ? attributes.get("select")
    : undefined;
  if (src === undefined && select === undefined) return undefined;
  const result: BlockResult = {
    line: block.line,
    fence: block.lang,
    verdict: "ok",
    errors: [],
    outside: [],
    card: [],
    warnings: [],
  };
  // One param, or a comma-separated list (`select=scrub,lap`).
  for (const name of new Set((select ?? "").split(",").filter(Boolean)))
    if (!docParams.has(name))
      result.errors.push(
        `select=${select}: ${reason(subset, "selectionUndefined", { name })}`,
      );
  if (src !== undefined) {
    if (block.body.trim())
      result.warnings.push(`src=${src}: the fence's own rows are ignored`);
    const file = checkFile(src, "csv", subset, files, resolvePath);
    if (file.error) result.errors.push(`src=${src}: ${file.error}`);
    if (file.card) result.card.push(`src=${src}: ${file.card}`);
  }
  return finish(result);
}

function countRows(text: string, kind: "csv" | "json"): number {
  if (kind === "json") {
    const parsed = JSON.parse(text) as Json;
    return Array.isArray(parsed) ? parsed.length : 0;
  }
  return Math.max(
    0,
    text.split(/\r?\n/).filter((line) => line.trim()).length - 1,
  );
}

function checkBlock(
  block: Block,
  subset: Subset,
  docParams: ReadonlySet<string>,
  files: FileProbe,
  resolvePath: (path: string) => string,
  named: NamedData,
): BlockResult {
  const result: BlockResult = {
    line: block.line,
    verdict: "ok",
    errors: [],
    outside: [],
    card: [],
    warnings: [],
  };
  const error = (message: string): void => void result.errors.push(message);
  const outside = (message: string): void => void result.outside.push(message);
  const card = (message: string): void => void result.card.push(message);
  const warn = (message: string): void => void result.warnings.push(message);
  /** Rows every data source gives, for the Vega engine's cap. */
  let rows = 0;
  const checkedData = new Set<object>();
  const set = (names: string[]): Set<string> => new Set(names);
  const top = set(subset.topLevelKeys);
  const ignored = set(subset.ignoredTopLevelKeys);
  const marks = set(subset.marks);
  const markProperties = set(subset.markProperties);
  const channels = set(subset.channels);
  const fieldKeys = set(subset.fieldKeys);
  const facetFieldKeys = set(subset.facetFieldKeys);
  const binKeys = set(subset.binKeys);
  const types = set(subset.types);
  const aggregates = set(subset.aggregates);
  const timeUnits = set([
    ...subset.timeUnits,
    ...subset.timeUnits.map((unit) => `utc${unit}`),
  ]);
  const scaleTypes = set(subset.scaleTypes);
  const transforms = set(subset.transforms);
  const windowOps = set(subset.windowOps);
  const interpolations = set(subset.interpolations);

  if (block.lang !== "vega-lite")
    error(`fence language '${block.lang}' (use vega-lite)`);
  if (Buffer.byteLength(block.body) > subset.limits.specBytes) {
    error(
      `the spec is ${Math.floor(Buffer.byteLength(block.body) / 1024)} KB (cap ${subset.limits.specBytes / 1024} KB)`,
    );
  }
  let spec: Json;
  try {
    spec = JSON.parse(block.body) as Json;
  } catch (parseError: unknown) {
    error(`${reason(subset, "invalidJSON")}: ${(parseError as Error).message}`);
    return finish(result);
  }
  if (!isObject(spec)) {
    error("the spec is not a JSON object");
    return finish(result);
  }

  const defined = new Set<string>();
  const expression = (text: Json, where: string): void => {
    if (typeof text === "string")
      for (const issue of expressionIssues(text, subset, docParams))
        outside(`${where}: ${issue}`);
  };
  const param = (name: Json, where: string): void => {
    if (typeof name === "string" && !docParams.has(name))
      error(`${where}: unknown param '${name}'`);
  };
  const unit = (value: Json, where: string): void => {
    const name =
      typeof value === "string"
        ? value
        : isObject(value)
          ? value.unit
          : undefined;
    if (typeof name !== "string" || !timeUnits.has(name))
      outside(`${where}: uses time unit \`${String(name)}\``);
  };
  const data = (value: Json, where: string): void => {
    if (!isObject(value) || checkedData.has(value)) return;
    checkedData.add(value);
    if (typeof value.url === "string") {
      const file = checkFile(
        value.url,
        fileKind(value.url, value.format),
        subset,
        files,
        resolvePath,
      );
      rows += file.rows ?? 0;
      if (file.error) error(`${where}: ${file.error}`);
      if (file.card) card(`${where}: ${file.card}`);
    } else if (Array.isArray(value.values)) {
      rows += value.values.length;
      if (value.values.length > subset.limits.inlineRows) {
        outside(
          `${where}: ${reason(subset, "inlineTooManyRows", { rows: reasonRows(value.values.length), cap: reasonRows(subset.limits.inlineRows) })}`,
        );
      }
    } else if (value.name !== undefined) {
      if (typeof value.name !== "string" || !value.name.trim()) {
        error(`${where}: data \`name\` must be text`);
        return;
      }
      const name = value.name;
      if (named.duplicates.has(name)) {
        error(`${where}: ${reason(subset, "namedDataDuplicate", { name })}`);
        return;
      }
      const fence = named.sources.get(name);
      if (!fence) {
        error(`${where}: ${reason(subset, "namedDataMissing", { name })}`);
        return;
      }
      const file = `${name}.${fence.language}`;
      const size = Buffer.byteLength(fence.text);
      if (size > subset.limits.csvBytes) {
        card(
          `${where}: ${reason(subset, "fileTooLarge", { file, size: describeBytes(size), cap: describeBytes(subset.limits.csvBytes), type: fence.language.toUpperCase() })}`,
        );
        return;
      }
      const count = countRows(fence.text, "csv");
      rows += count;
      if (count > subset.limits.parsedRows) {
        card(
          `${where}: ${reason(subset, "fileTooManyRows", { file, rows: reasonRows(count), cap: reasonRows(subset.limits.parsedRows) })}`,
        );
      }
    } else if (
      value.sequence !== undefined ||
      value.graticule !== undefined ||
      value.sphere !== undefined
    ) {
      outside(`${where}: uses a data generator`);
    } else {
      error(`${where}: ${reason(subset, "dataNeedsSource")}`);
    }
  };
  /** Data in views the native walk does not visit: concat, facet and repeat views, lookups. */
  const nestedData = (value: Json, where: string): void => {
    if (Array.isArray(value)) {
      value.forEach((item, index) => nestedData(item, `${where}[${index}]`));
      return;
    }
    if (!isObject(value)) return;
    if (isObject(value.data)) data(value.data, `${where}.data`);
    for (const [key, item] of Object.entries(value))
      if (key !== "data" && key !== "values" && key !== "datasets")
        nestedData(item, `${where}.${key}`);
  };
  /** The app's `bin` reader: `true` or known parameters, never data already binned. */
  const bin = (value: Json, where: string): void => {
    if (value === "binned" || (isObject(value) && value.binned === true))
      outside(`${where}: reads bins the data already holds`);
    for (const key of unknownKeys(value, binKeys))
      outside(`${where}: bins with \`${key}\``);
  };
  const facetField = (def: Json, where: string): void => {
    if (!isObject(def)) return;
    for (const key of unknownKeys(def, facetFieldKeys))
      outside(`${where}.${key}: uses \`${key}\` in a facet`);
    if (def.type !== undefined && !types.has(String(def.type)))
      outside(`${where}.type: uses type \`${String(def.type)}\``);
  };
  const fieldDef = (def: Json, where: string, channel?: string): void => {
    if (Array.isArray(def))
      return def.forEach((item, index) =>
        fieldDef(item, `${where}[${index}]`, channel),
      );
    if (!isObject(def)) return;
    for (const key of unknownKeys(def, fieldKeys))
      outside(`${where}.${key}: uses \`${key}\` in an encoding`);
    if (def.bin !== undefined && def.bin !== false && def.bin !== null) {
      if (channel !== "x" && channel !== "y")
        outside(`${where}.bin: bins the \`${channel ?? "condition"}\` channel`);
      else if (def.type === "nominal" || def.type === "ordinal")
        outside(`${where}.bin: bins a discrete field`);
      else bin(def.bin, `${where}.bin`);
    }
    if (def.type !== undefined && !types.has(String(def.type)))
      outside(`${where}.type: uses type \`${String(def.type)}\``);
    if (def.aggregate !== undefined && !aggregates.has(String(def.aggregate)))
      outside(`${where}.aggregate: uses an aggregate Oppi does not draw`);
    if (def.timeUnit !== undefined) unit(def.timeUnit, `${where}.timeUnit`);
    if (isObject(def.scale)) {
      for (const key of unknownKeys(def.scale, set(subset.scaleKeys)))
        warn(`${where}.scale.${key} ignored`);
      if (
        def.scale.type !== undefined &&
        !scaleTypes.has(String(def.scale.type))
      )
        outside(
          `${where}.scale.type: uses a \`${String(def.scale.type)}\` scale`,
        );
      if (def.scale.domain !== undefined && !Array.isArray(def.scale.domain)) {
        if (isObject(def.scale.domain) && def.scale.domain.param !== undefined)
          param(def.scale.domain.param, `${where}.scale.domain`);
        else
          outside(
            `${where}.scale.domain: uses a scale domain Oppi does not draw`,
          );
      }
    }
    if (isObject(def.axis)) {
      for (const key of unknownKeys(def.axis, set(subset.axisKeys)))
        warn(`${where}.axis.${key} ignored`);
      expression(def.axis.labelExpr, `${where}.axis.labelExpr`);
    }
    if (isObject(def.legend)) {
      for (const key of unknownKeys(def.legend, set(subset.legendKeys)))
        warn(`${where}.legend.${key} ignored`);
      expression(def.legend.labelExpr, `${where}.legend.labelExpr`);
    }
    if (isObject(def.format)) outside(`${where}.format: uses an object format`);
    if (
      def.formatType !== undefined &&
      !["number", "time", "utc"].includes(String(def.formatType))
    )
      outside(`${where}.formatType: uses a custom formatType`);
    if (
      def.stack !== undefined &&
      ![true, false, null, "none", ...subset.stackOffsets].includes(
        def.stack as never,
      )
    )
      outside(`${where}.stack: stacks with \`${String(def.stack)}\``);
    for (const condition of def.condition === undefined
      ? []
      : Array.isArray(def.condition)
        ? def.condition
        : [def.condition]) {
      if (!isObject(condition)) continue;
      if (condition.param !== undefined)
        param(condition.param, `${where}.condition`);
      else if (typeof condition.test === "string")
        expression(condition.test, `${where}.condition.test`);
      else if (isObject(condition.test) && condition.test.param !== undefined)
        param(condition.test.param, `${where}.condition.test`);
      else outside(`${where}.condition: uses a condition Oppi does not draw`);
    }
  };
  const transform = (value: Json, where: string): void => {
    if (!isObject(value)) return;
    const kind = Object.keys(value).find(
      (key) =>
        ![
          "as",
          "groupby",
          "frame",
          "sort",
          "ignorePeers",
          "field",
          "on",
          "method",
          "order",
          "extent",
          "bandwidth",
          "params",
        ].includes(key),
    );
    if (!kind || !transforms.has(kind)) {
      outside(`${where}: uses the \`${kind ?? "?"}\` transform`);
      return;
    }
    if (kind === "filter") {
      if (typeof value.filter === "string") expression(value.filter, where);
      else if (isObject(value.filter) && value.filter.param !== undefined)
        param(value.filter.param, where);
      else if (isObject(value.filter) && value.filter.field === undefined)
        outside(`${where}: combines filter predicates with and/or/not`);
      else if (isObject(value.filter) && value.filter.timeUnit !== undefined)
        unit(value.filter.timeUnit, where);
    }
    if (kind === "calculate") expression(value.calculate, where);
    if (kind === "window")
      for (const op of list(value.window))
        if (isObject(op) && !windowOps.has(String(op.op)))
          outside(`${where}: uses window op \`${String(op.op)}\``);
    if (kind === "aggregate" || kind === "joinaggregate")
      for (const op of list(value[kind]))
        if (isObject(op) && !aggregates.has(String(op.op)))
          outside(`${where}: uses aggregate \`${String(op.op)}\``);
    if (kind === "timeUnit") unit(value.timeUnit, where);
    if (kind === "bin") bin(value.bin, where);
    if (kind === "regression") {
      if (
        value.method !== undefined &&
        !subset.regressionMethods.includes(String(value.method))
      )
        outside(`${where}: fits a \`${String(value.method)}\` regression`);
      if (value.params === true)
        outside(`${where}: outputs regression parameters`);
    }
  };
  /**
   * A view, as the app's parser reads it: `isTop` views may compose others (facet, repeat,
   * concat, or the facet channels), and a composed view's children may not compose again.
   */
  const view = (value: JsonObject, where: string, isTop: boolean): void => {
    const encoding = isObject(value.encoding) ? value.encoding : {};
    const composes =
      COMPOUND_KEYS.some((key) => value[key] !== undefined) ||
      FACET_CHANNELS.some((key) => encoding[key] !== undefined);
    for (const key of Object.keys(value)) {
      if (ignored.has(key)) {
        if (isTop) warn(`${where}.${key} ignored (Oppi theme)`);
        else outside(`${where}.${key} inside a layer`);
      } else if (!top.has(key)) {
        outside(`${where}.${key}: uses \`${key}\``);
      } else if (
        !isTop &&
        [...COMPOUND_KEYS, "spec", "columns"].includes(key)
      ) {
        outside(`${where}.${key}: nests \`${key}\` in a composed view`);
      }
    }
    if (!isTop)
      for (const key of FACET_CHANNELS)
        if (encoding[key] !== undefined)
          outside(
            `${where}.encoding.${key}: nests \`facet\` in a composed view`,
          );
    for (const key of unknownKeys(
      value.resolve,
      new Set(["scale", "axis", "legend"]),
    ))
      outside(`${where}.resolve.${key}: resolves \`${key}\``);
    if (composes && isObject(value.resolve) && isObject(value.resolve.scale)) {
      for (const [channel, mode] of Object.entries(value.resolve.scale))
        if (mode === "independent" && !["x", "y", "x2", "y2"].includes(channel))
          outside(
            `${where}.resolve.scale.${channel}: resolves \`${channel}\` per panel`,
          );
    }
    data(value.data, `${where}.data`);
    list(value.transform).forEach((item, index) =>
      transform(item, `${where}.transform[${index}]`),
    );
    const params = list(value.params).filter(isObject);
    if (params.length > 0 && list(value.layer).length > 0) {
      error(
        `[layer parent] param ${params.map((item) => `'${String(item.name)}'`).join(", ")} sits on a layer parent; Vega-Lite copies it into every layer (Duplicate signal name). Put it on the one layer that takes the tap or scrub`,
      );
    }
    for (const item of params) {
      defined.add(String(item.name));
      const at = `${where}.params '${String(item.name)}'`;
      if (item.select === undefined)
        outside(`${at}: uses a variable param; only selections are drawn`);
      if (
        item.bind !== undefined &&
        !subset.selectionBindings.includes(String(item.bind))
      )
        outside(`${at}: binds a param to a control`);
      if (item.select === undefined) continue;
      // The app's own reasons (VegaLiteSpec's param parser).
      const select = isObject(item.select)
        ? item.select
        : { type: item.select };
      if (!subset.selectionTypes.includes(String(select.type))) {
        error(`${at}: selection type \`${String(select.type)}\``);
        continue;
      }
      for (const encoding of list(select.encodings)) {
        if (!subset.selectionEncodings.includes(String(encoding)))
          outside(`${at}: selects on the \`${String(encoding)}\` encoding`);
      }
      if (select.type === "interval") {
        if (
          JSON.stringify(select.encodings) !== '["x"]' ||
          select.fields !== undefined
        )
          outside(
            `${at}: brushes an interval off x; only \`encodings: ["x"]\` is drawn`,
          );
      } else if (
        select.on !== undefined &&
        !subset.selectionEvents.includes(String(select.on))
      ) {
        outside(
          `${at}: selects on an event Oppi does not draw (${JSON.stringify(select.on)}; use click, or pointermove to scrub)`,
        );
      }
      for (const key of unknownKeys(
        select,
        set(["type", "fields", "encodings", "on", "nearest"]),
      ))
        warn(`${at}: select.${key} ignored`);
    }
    if (value.mark !== undefined) {
      const mark =
        typeof value.mark === "string"
          ? { type: value.mark }
          : isObject(value.mark)
            ? value.mark
            : {};
      if (!marks.has(String(mark.type)))
        outside(`${where}.mark: uses the \`${String(mark.type)}\` mark`);
      if (
        subset.compositeMarks.includes(String(mark.type)) &&
        mark.extent !== undefined &&
        !subset.errorExtents.includes(String(mark.extent))
      )
        error(
          `${where}.mark.extent: ${String(mark.type)} extent \`${String(mark.extent)}\``,
        );
      for (const key of unknownKeys(mark, markProperties))
        warn(`${where}.mark.${key} ignored`);
      if (
        mark.interpolate !== undefined &&
        !interpolations.has(String(mark.interpolate))
      )
        outside(
          `${where}.mark.interpolate: uses interpolate \`${String(mark.interpolate)}\``,
        );
      const encoding = isObject(value.encoding) ? value.encoding : {};
      for (const [axis, axis2] of [
        ["y", "y2"],
        ["x", "x2"],
      ] as const) {
        const def = encoding[axis];
        if (
          mark.type === "bar" &&
          isObject(def) &&
          isObject(def.scale) &&
          def.scale.reverse === true &&
          encoding[axis2] === undefined
        ) {
          warn(
            `${where}: bars on a reversed ${axis} scale hang from the far edge (the best value draws shortest); give a ${axis2} baseline at the slow end instead`,
          );
        }
      }
    }
    if (isObject(value.encoding)) {
      for (const [channel, def] of Object.entries(value.encoding)) {
        if (!channels.has(channel))
          outside(
            `${where}.encoding.${channel}: uses the \`${channel}\` channel`,
          );
        else if (FACET_CHANNELS.includes(channel))
          facetField(def, `${where}.encoding.${channel}`);
        else fieldDef(def, `${where}.encoding.${channel}`, channel);
      }
    }
    const compound = COMPOUND_KEYS.some((key) => value[key] !== undefined);
    if (value.mark === undefined && list(value.layer).length === 0 && !compound)
      error(`${where}: a chart needs a mark or a layer`);
    // Layers stay at this view's level; a facet's, repeat's or concat's views are one deeper.
    list(value.layer).forEach((layer, index) => {
      if (isObject(layer)) view(layer, `${where}.layer[${index}]`, false);
    });
    if (isObject(value.facet)) {
      const facet = value.facet;
      if (facet.field !== undefined) facetField(facet, `${where}.facet`);
      else
        for (const key of ["row", "column"])
          facetField(facet[key], `${where}.facet.${key}`);
    }
    if (isObject(value.spec)) view(value.spec, `${where}.spec`, false);
    for (const key of ["concat", "hconcat", "vconcat"])
      list(value[key]).forEach((child, index) => {
        if (isObject(child)) view(child, `${where}.${key}[${index}]`, false);
      });
  };
  view(spec, "spec", true);
  nestedData(spec, "spec");

  // Every block stands alone as Vega-Lite: a param it reads must be defined in it too.
  const read = new Set(
    [...block.body.matchAll(/"param"\s*:\s*"([^"]+)"/g)].map(
      (match) => match[1] ?? "",
    ),
  );
  const foreign = [...read].filter(
    (name) => !defined.has(name) && docParams.has(name),
  );
  if (foreign.length > 0) {
    error(
      `[standalone] param ${foreign.map((name) => `'${name}'`).join(", ")} is defined only in another block; define it here too (same name and fields) so this block stands alone`,
    );
  }

  // Outside the subset the app's Vega engine draws it, if its compiler takes the spec and the
  // data stays under the engine's row cap.
  if (
    result.outside.length > 0 &&
    result.errors.length === 0 &&
    result.card.length === 0
  ) {
    if (rows > subset.limits.engineRows) {
      card(
        reason(subset, "engineTooManyRows", {
          rows: reasonRows(rows),
          cap: reasonRows(subset.limits.engineRows),
        }),
      );
    } else {
      try {
        compileWithEngine(spec);
      } catch (compileError: unknown) {
        error(
          `Vega-Lite can't compile it: ${(compileError as Error).message ?? String(compileError)}`,
        );
      }
    }
  }
  return finish(result);
}

function finish(result: BlockResult): BlockResult {
  result.verdict =
    result.errors.length > 0
      ? "invalid"
      : result.card.length > 0
        ? "card"
        : result.outside.length > 0
          ? "vega"
          : "ok";
  return result;
}

/** Checks every ```vega-lite block of `text`, and every csv, tsv or geojson block with `src=` or `select=`. */
export function checkView(
  text: string,
  subset: Subset,
  files: FileProbe,
  resolvePath: (path: string) => string,
): BlockResult[] {
  return checkViewWithLinks(text, subset, files, resolvePath).blocks;
}

/** `checkView`, with the document's link groups (`links.ts`), whose issues it adds to its blocks. */
export function checkViewWithLinks(
  text: string,
  subset: Subset,
  files: FileProbe,
  resolvePath: (path: string) => string,
): { blocks: BlockResult[]; links: LinkGroup[] } {
  const all = fencedBlocks(text);
  const blocks = all.filter((block) =>
    ["vega-lite", "vegalite", "vl"].includes(block.lang),
  );
  // Named data is document-scoped and order-independent, so it is read before any block is checked.
  const named = namedData(all, subset);
  const docParams = new Set<string>();
  for (const block of blocks) {
    try {
      const visit = (value: Json): void => {
        if (!isObject(value)) return;
        for (const item of list(value.params))
          if (isObject(item) && typeof item.name === "string")
            docParams.add(item.name);
        // Layers, and the views a facet, repeat or concat holds.
        for (const key of ["layer", "concat", "hconcat", "vconcat"])
          list(value[key]).forEach(visit);
        visit(value.spec);
      };
      visit(JSON.parse(block.body) as Json);
    } catch {
      // Reported per block.
    }
  }
  const linked = all.flatMap(
    (block) =>
      checkLinkedBlock(block, subset, docParams, files, resolvePath) ?? [],
  );
  const results = [
    ...blocks.map((block) =>
      checkBlock(block, subset, docParams, files, resolvePath, named),
    ),
    ...linked,
  ].sort((a, b) => a.line - b.line);
  const { groups, issues } = analyzeLinks(
    all.map((block) => ({ ...block, attributes: fenceAttributes(block.info) })),
    (name) =>
      named.duplicates.has(name) ? undefined : named.sources.get(name)?.text,
    (url) => {
      if (/^[a-z][a-z0-9+.-]+:/i.test(url) && !url.startsWith("file:"))
        return undefined;
      const path = resolvePath(url);
      return files.size(path) === undefined ? undefined : files.read(path);
    },
    subset.linkedFenceLanguages,
  );
  for (const issue of issues) {
    const result = results.find((item) => item.line === issue.line);
    if (!result) continue;
    (issue.severity === "error" ? result.errors : result.warnings).push(
      `[link] ${issue.message}`,
    );
    finish(result);
  }
  return { blocks: results, links: groups };
}

export const diskProbe: FileProbe = {
  size: (path) =>
    existsSync(path) && statSync(path).isFile()
      ? statSync(path).size
      : undefined,
  read: (path) => readFileSync(path, "utf8"),
};

function main(args: string[]): number {
  const json = args.includes("--json");
  const rootIndex = args.indexOf("--root");
  const root = rootIndex >= 0 ? args[rootIndex + 1] : undefined;
  const targets = args.filter(
    (arg, index) =>
      arg !== "--json" &&
      !(rootIndex >= 0 && (index === rootIndex || index === rootIndex + 1)),
  );
  const target = targets[0];
  if (!target || targets.length > 1) {
    console.error(
      "usage: bun scripts/vega-lite/check-view.ts <file.view.md | -> [--root <dir>] [--json]",
    );
    return 2;
  }
  const text =
    target === "-" ? readFileSync(0, "utf8") : readFileSync(target, "utf8");
  const base = resolve(
    root ?? (target === "-" ? process.cwd() : dirname(resolve(target))),
  );
  const { blocks: results, links } = checkViewWithLinks(
    text,
    loadSubset(),
    diskProbe,
    (path) =>
      isAbsolute(path)
        ? path
        : path.startsWith("~/")
          ? join(process.env.HOME ?? "", path.slice(2))
          : resolve(base, path),
  );
  if (json) {
    console.log(
      JSON.stringify({ file: target, blocks: results, links }, null, 1),
    );
  } else {
    const count = (verdict: Verdict): number =>
      results.filter((result) => result.verdict === verdict).length;
    const linked = results.filter((result) => result.fence).length;
    console.log(
      `${target}: ${results.length - linked} vega-lite blocks${linked > 0 ? ` and ${linked} linked` : ""} · ${count("ok")} ok · ${count("vega")} draw via Vega · ${count("card")} card · ${count("invalid")} invalid`,
    );
    for (const result of results) {
      console.log(
        `  L${result.line}${result.fence ? ` (${result.fence})` : ""}: ${result.verdict === "vega" ? "draws via Vega" : result.verdict}`,
      );
      for (const message of result.errors) console.log(`    ✗ ${message}`);
      for (const message of result.card) console.log(`    ⊘ ${message}`);
      // Why it is not native: it still draws, through the engine.
      for (const message of result.outside) console.log(`    → ${message}`);
      for (const message of result.warnings) console.log(`    · ${message}`);
    }
    // Blocks link when they use one param name over the same field.
    if (links.length > 0) console.log("  links:");
    for (const group of links)
      console.log(
        `    ${group.param} (${group.fields.join(", ") || "no field"}): ${group.members.join(", ")}`,
      );
  }
  return results.every(
    (result) => result.verdict === "ok" || result.verdict === "vega",
  )
    ? 0
    : 1;
}

if (import.meta.main) process.exit(main(process.argv.slice(2)));
