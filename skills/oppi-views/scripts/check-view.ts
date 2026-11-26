#!/usr/bin/env bun
/**
 * Checks the ```vega-lite blocks of a view document (a `*.view.md`, or Markdown for a chat reply)
 * against the subset the Oppi app draws natively, `protocol/vega-lite-subset.json`. The app's
 * renderer tests read the same table, so a block this script passes is one the app draws.
 *
 *   bun check-view.ts <file.view.md | -> [--root <dir>] [--json]
 *
 * Data paths resolve like the app resolves them: against the document's folder, or `--root`
 * (the workspace root, for chat Markdown and stdin). Files are only measured: size and row count.
 *
 * Verdicts per block:
 *   ok      — the app draws it (warnings name styling it ignores)
 *   outside — valid Vega-Lite the app shows as a "Can't draw natively" card, or a file over its cap
 *   invalid — broken for every renderer: bad JSON, a param read from another block, a missing file
 *
 * Exits 1 when any block is not ok.
 */
import { existsSync, readFileSync, statSync } from "node:fs";
import { dirname, isAbsolute, join, resolve } from "node:path";

export type Verdict = "ok" | "outside" | "invalid";

export interface BlockResult {
  line: number;
  verdict: Verdict;
  errors: string[];
  outside: string[];
  warnings: string[];
}

export interface Subset {
  topLevelKeys: string[];
  ignoredTopLevelKeys: string[];
  marks: string[];
  markProperties: string[];
  channels: string[];
  fieldKeys: string[];
  types: string[];
  aggregates: string[];
  timeUnits: string[];
  scaleTypes: string[];
  scaleKeys: string[];
  axisKeys: string[];
  legendKeys: string[];
  transforms: string[];
  windowOps: string[];
  interpolations: string[];
  expressionFunctions: string[];
  expressionConstants: string[];
  limits: { specBytes: number; inlineRows: number; csvBytes: number; jsonBytes: number; parsedRows: number };
}

/** What the checker may learn about a data file. */
export interface FileProbe {
  /** Byte size, or undefined when there is no such file. */
  size(path: string): number | undefined;
  read(path: string): string;
}

export const SUBSET_PATH = join(import.meta.dir, "..", "..", "..", "protocol", "vega-lite-subset.json");

export function loadSubset(path = SUBSET_PATH): Subset {
  return JSON.parse(readFileSync(path, "utf8")) as Subset;
}

type Json = unknown;
type JsonObject = Record<string, unknown>;

const isObject = (value: Json): value is JsonObject => typeof value === "object" && value !== null && !Array.isArray(value);
const list = (value: Json): Json[] => (Array.isArray(value) ? value : []);
const unknownKeys = (value: Json, allowed: ReadonlySet<string>): string[] =>
  isObject(value) ? Object.keys(value).filter((key) => !allowed.has(key)) : [];

interface Block {
  lang: string;
  body: string;
  line: number;
}

function fencedBlocks(text: string): Block[] {
  const lines = text.split("\n");
  const blocks: Block[] = [];
  for (let index = 0; index < lines.length; index++) {
    const match = /^ {0,3}(`{3,}|~{3,})\s*([^\s`]*)/.exec(lines[index] ?? "");
    if (!match) continue;
    const fence = match[1] ?? "```";
    const closing = new RegExp(`^\\s*\\${fence[0]}{${fence.length},}\\s*$`);
    const start = index;
    const body: string[] = [];
    for (index++; index < lines.length && !closing.test(lines[index] ?? ""); index++) body.push(lines[index] ?? "");
    blocks.push({ lang: (match[2] ?? "").toLowerCase(), body: body.join("\n"), line: start + 1 });
  }
  return blocks;
}

/** Names an expression reads that the app's expression evaluator does not know. */
export function expressionIssues(expression: string, subset: Subset, params: ReadonlySet<string>): string[] {
  const functions = new Set(subset.expressionFunctions);
  const constants = new Set(subset.expressionConstants);
  const issues = new Set<string>();
  const stripped = expression.replace(/'(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*"/g, "''");
  const pattern = /([.$\w]?)\b([A-Za-z_$][\w$]*)\s*(\()?/g;
  for (const match of stripped.matchAll(pattern)) {
    const [, before, id = "", call] = match;
    if (before === ".") continue;
    if (call) {
      if (!functions.has(id)) issues.add(`expression function ${id}() is outside the subset`);
    } else if (!constants.has(id) && !params.has(id)) {
      issues.add(`expression name '${id}' is outside the subset`);
    }
  }
  return [...issues];
}

function fileKind(url: string, format: Json): "csv" | "json" {
  const type = isObject(format) && typeof format.type === "string" ? format.type.toLowerCase() : undefined;
  if (type === "json") return "json";
  if (type) return "csv";
  return url.toLowerCase().endsWith(".json") ? "json" : "csv";
}

function countRows(text: string, kind: "csv" | "json"): number {
  if (kind === "json") {
    const parsed = JSON.parse(text) as Json;
    return Array.isArray(parsed) ? parsed.length : 0;
  }
  return Math.max(0, text.split(/\r?\n/).filter((line) => line.trim()).length - 1);
}

function checkBlock(
  block: Block,
  subset: Subset,
  docParams: ReadonlySet<string>,
  files: FileProbe,
  resolvePath: (path: string) => string,
): BlockResult {
  const result: BlockResult = { line: block.line, verdict: "ok", errors: [], outside: [], warnings: [] };
  const error = (message: string): void => void result.errors.push(message);
  const outside = (message: string): void => void result.outside.push(message);
  const warn = (message: string): void => void result.warnings.push(message);
  const set = (names: string[]): Set<string> => new Set(names);
  const top = set(subset.topLevelKeys);
  const ignored = set(subset.ignoredTopLevelKeys);
  const marks = set(subset.marks);
  const markProperties = set(subset.markProperties);
  const channels = set(subset.channels);
  const fieldKeys = set([...subset.fieldKeys, "bin"]);
  const types = set(subset.types);
  const aggregates = set(subset.aggregates);
  const timeUnits = set([...subset.timeUnits, ...subset.timeUnits.map((unit) => `utc${unit}`)]);
  const scaleTypes = set(subset.scaleTypes);
  const transforms = set(subset.transforms);
  const windowOps = set(subset.windowOps);
  const interpolations = set(subset.interpolations);

  if (block.lang !== "vega-lite") error(`fence language '${block.lang}' (use vega-lite)`);
  if (Buffer.byteLength(block.body) > subset.limits.specBytes) error(`the spec is over ${subset.limits.specBytes} bytes`);
  let spec: Json;
  try {
    spec = JSON.parse(block.body) as Json;
  } catch (parseError: unknown) {
    error(`JSON: ${(parseError as Error).message}`);
    return finish(result);
  }
  if (!isObject(spec)) {
    error("the spec is not a JSON object");
    return finish(result);
  }

  const defined = new Set<string>();
  const expression = (text: Json, where: string): void => {
    if (typeof text === "string") for (const issue of expressionIssues(text, subset, docParams)) outside(`${where}: ${issue}`);
  };
  const param = (name: Json, where: string): void => {
    if (typeof name === "string" && !docParams.has(name)) error(`${where}: unknown param '${name}'`);
  };
  const unit = (value: Json, where: string): void => {
    const name = typeof value === "string" ? value : isObject(value) ? value.unit : undefined;
    if (typeof name !== "string" || !timeUnits.has(name)) outside(`${where}: time unit ${JSON.stringify(name)} is outside the subset`);
  };
  const data = (value: Json, where: string): void => {
    if (!isObject(value)) return;
    if (typeof value.url === "string") {
      const url = value.url;
      if (/^[a-z][a-z0-9+.-]+:/i.test(url) && !url.startsWith("file:")) {
        outside(`${where}: data.url '${url}' is not a local file`);
        return;
      }
      const path = resolvePath(url);
      const size = files.size(path);
      if (size === undefined) {
        error(`${where}: data file not found: ${url}`);
        return;
      }
      const kind = fileKind(url, value.format);
      const cap = kind === "json" ? subset.limits.jsonBytes : subset.limits.csvBytes;
      if (size > cap) {
        outside(`${where}: ${url} is ${(size / 1048576).toFixed(1)} MB (cap ${cap / 1048576} MB for ${kind.toUpperCase()}); the app shows "Too large to draw here". Reduce it first`);
        return;
      }
      try {
        const rows = countRows(files.read(path), kind);
        if (rows > subset.limits.parsedRows) outside(`${where}: ${url} has ${rows} rows (cap ${subset.limits.parsedRows})`);
      } catch (readError: unknown) {
        error(`${where}: cannot read ${url}: ${(readError as Error).message}`);
      }
    } else if (Array.isArray(value.values)) {
      if (value.values.length > subset.limits.inlineRows) outside(`${where}: ${value.values.length} inline rows (cap ${subset.limits.inlineRows}); use a file`);
    } else if (value.name !== undefined) {
      outside(`${where}: named data is outside the subset`);
    } else {
      outside(`${where}: data needs a url or values`);
    }
  };
  const fieldDef = (def: Json, where: string): void => {
    if (Array.isArray(def)) return def.forEach((item, index) => fieldDef(item, `${where}[${index}]`));
    if (!isObject(def)) return;
    for (const key of unknownKeys(def, fieldKeys)) outside(`${where}.${key} is outside the subset`);
    if (def.bin !== undefined && def.bin !== false && def.bin !== null) outside(`${where}.bin is outside the subset`);
    if (def.type !== undefined && !types.has(String(def.type))) outside(`${where}.type '${String(def.type)}' is outside the subset`);
    if (def.aggregate !== undefined && !aggregates.has(String(def.aggregate))) outside(`${where}.aggregate ${JSON.stringify(def.aggregate)} is outside the subset`);
    if (def.timeUnit !== undefined) unit(def.timeUnit, `${where}.timeUnit`);
    if (isObject(def.scale)) {
      for (const key of unknownKeys(def.scale, set(subset.scaleKeys))) warn(`${where}.scale.${key} ignored`);
      if (def.scale.type !== undefined && !scaleTypes.has(String(def.scale.type))) outside(`${where}.scale.type '${String(def.scale.type)}' is outside the subset`);
      if (def.scale.domain !== undefined && !Array.isArray(def.scale.domain)) {
        if (isObject(def.scale.domain) && def.scale.domain.param !== undefined) param(def.scale.domain.param, `${where}.scale.domain`);
        else outside(`${where}.scale.domain ${JSON.stringify(def.scale.domain)} is outside the subset`);
      }
    }
    if (isObject(def.axis)) {
      for (const key of unknownKeys(def.axis, set(subset.axisKeys))) warn(`${where}.axis.${key} ignored`);
      expression(def.axis.labelExpr, `${where}.axis.labelExpr`);
    }
    if (isObject(def.legend)) {
      for (const key of unknownKeys(def.legend, set(subset.legendKeys))) warn(`${where}.legend.${key} ignored`);
      expression(def.legend.labelExpr, `${where}.legend.labelExpr`);
    }
    if (isObject(def.format)) outside(`${where}.format object is outside the subset`);
    if (def.formatType !== undefined && !["number", "time", "utc"].includes(String(def.formatType))) outside(`${where}.formatType '${String(def.formatType)}' is outside the subset`);
    if (def.stack !== undefined && ![true, false, null, "zero"].includes(def.stack as never)) outside(`${where}.stack ${JSON.stringify(def.stack)} is outside the subset`);
    for (const condition of def.condition === undefined ? [] : Array.isArray(def.condition) ? def.condition : [def.condition]) {
      if (!isObject(condition)) continue;
      if (condition.param !== undefined) param(condition.param, `${where}.condition`);
      else if (typeof condition.test === "string") expression(condition.test, `${where}.condition.test`);
      else if (isObject(condition.test) && condition.test.param !== undefined) param(condition.test.param, `${where}.condition.test`);
      else outside(`${where}.condition: only a param or an expression test is drawn`);
    }
  };
  const transform = (value: Json, where: string): void => {
    if (!isObject(value)) return;
    const kind = Object.keys(value).find((key) => !["as", "groupby", "frame", "sort", "ignorePeers", "field"].includes(key));
    if (!kind || !transforms.has(kind)) {
      outside(`${where}: transform '${kind ?? "?"}' is outside the subset`);
      return;
    }
    if (kind === "filter") {
      if (typeof value.filter === "string") expression(value.filter, where);
      else if (isObject(value.filter) && value.filter.param !== undefined) param(value.filter.param, where);
      else if (isObject(value.filter) && value.filter.field === undefined) outside(`${where}: filter and/or/not composition is outside the subset`);
      else if (isObject(value.filter) && value.filter.timeUnit !== undefined) unit(value.filter.timeUnit, where);
    }
    if (kind === "calculate") expression(value.calculate, where);
    if (kind === "window") for (const op of list(value.window)) if (isObject(op) && !windowOps.has(String(op.op))) outside(`${where}: window op '${String(op.op)}' is outside the subset`);
    if (kind === "aggregate") for (const op of list(value.aggregate)) if (isObject(op) && !aggregates.has(String(op.op))) outside(`${where}: aggregate op '${String(op.op)}' is outside the subset`);
    if (kind === "timeUnit") unit(value.timeUnit, where);
  };
  const view = (value: JsonObject, where: string, isTop: boolean): void => {
    for (const key of Object.keys(value)) {
      if (ignored.has(key)) {
        if (isTop) warn(`${where}.${key} ignored (Oppi theme)`);
        else outside(`${where}.${key} inside a layer`);
      } else if (!top.has(key)) outside(`${where}.${key} is outside the subset${["hconcat", "vconcat", "concat", "facet", "repeat"].includes(key) ? "; write one chart per block" : ""}`);
    }
    for (const key of unknownKeys(value.resolve, new Set(["scale", "axis", "legend"]))) outside(`${where}.resolve.${key}`);
    data(value.data, `${where}.data`);
    list(value.transform).forEach((item, index) => transform(item, `${where}.transform[${index}]`));
    const params = list(value.params).filter(isObject);
    if (params.length > 0 && list(value.layer).length > 0) {
      error(`[layer parent] param ${params.map((item) => `'${String(item.name)}'`).join(", ")} sits on a layer parent; Vega-Lite copies it into every layer (Duplicate signal name). Put it on the one layer that takes the tap or scrub`);
    }
    for (const item of params) {
      defined.add(String(item.name));
      if (item.select === undefined) outside(`${where}.params '${String(item.name)}': variable params are outside the subset`);
      if (item.bind !== undefined) outside(`${where}.params '${String(item.name)}': bind is outside the subset`);
      const select = isObject(item.select) ? item.select : { type: item.select };
      if (select.type === "interval" && JSON.stringify(select.encodings) !== '["x"]') outside(`${where}.params '${String(item.name)}': interval only on encodings ["x"]`);
    }
    if (value.mark !== undefined) {
      const mark = typeof value.mark === "string" ? { type: value.mark } : isObject(value.mark) ? value.mark : {};
      if (!marks.has(String(mark.type))) outside(`${where}: mark '${String(mark.type)}' is outside the subset`);
      for (const key of unknownKeys(mark, markProperties)) warn(`${where}.mark.${key} ignored`);
      if (mark.interpolate !== undefined && !interpolations.has(String(mark.interpolate))) outside(`${where}.mark.interpolate '${String(mark.interpolate)}' is outside the subset`);
      const encoding = isObject(value.encoding) ? value.encoding : {};
      for (const [axis, axis2] of [["y", "y2"], ["x", "x2"]] as const) {
        const def = encoding[axis];
        if (mark.type === "bar" && isObject(def) && isObject(def.scale) && def.scale.reverse === true && encoding[axis2] === undefined) {
          warn(`${where}: bars on a reversed ${axis} scale hang from the far edge (the best value draws shortest); give a ${axis2} baseline at the slow end instead`);
        }
      }
    }
    if (isObject(value.encoding)) {
      for (const [channel, def] of Object.entries(value.encoding)) {
        if (!channels.has(channel)) outside(`${where}.encoding.${channel} is outside the subset`);
        else fieldDef(def, `${where}.encoding.${channel}`);
      }
    }
    if (value.mark === undefined && list(value.layer).length === 0) error(`${where}: a chart needs a mark or a layer`);
    list(value.layer).forEach((layer, index) => {
      if (isObject(layer)) view(layer, `${where}.layer[${index}]`, false);
    });
  };
  view(spec, "spec", true);

  // Every block stands alone as Vega-Lite: a param it reads must be defined in it too.
  const read = new Set([...block.body.matchAll(/"param"\s*:\s*"([^"]+)"/g)].map((match) => match[1] ?? ""));
  const foreign = [...read].filter((name) => !defined.has(name) && docParams.has(name));
  if (foreign.length > 0) {
    error(`[standalone] param ${foreign.map((name) => `'${name}'`).join(", ")} is defined only in another block; define it here too (same name and fields) so this block stands alone`);
  }
  return finish(result);
}

function finish(result: BlockResult): BlockResult {
  result.verdict = result.errors.length > 0 ? "invalid" : result.outside.length > 0 ? "outside" : "ok";
  return result;
}

/** Checks every ```vega-lite block of `text`. */
export function checkView(text: string, subset: Subset, files: FileProbe, resolvePath: (path: string) => string): BlockResult[] {
  const blocks = fencedBlocks(text).filter((block) => ["vega-lite", "vegalite", "vl"].includes(block.lang));
  const docParams = new Set<string>();
  for (const block of blocks) {
    try {
      const visit = (value: Json): void => {
        if (!isObject(value)) return;
        for (const item of list(value.params)) if (isObject(item) && typeof item.name === "string") docParams.add(item.name);
        list(value.layer).forEach(visit);
      };
      visit(JSON.parse(block.body) as Json);
    } catch {
      // Reported per block.
    }
  }
  return blocks.map((block) => checkBlock(block, subset, docParams, files, resolvePath));
}

export const diskProbe: FileProbe = {
  size: (path) => (existsSync(path) && statSync(path).isFile() ? statSync(path).size : undefined),
  read: (path) => readFileSync(path, "utf8"),
};

function main(args: string[]): number {
  const json = args.includes("--json");
  const rootIndex = args.indexOf("--root");
  const root = rootIndex >= 0 ? args[rootIndex + 1] : undefined;
  const targets = args.filter((arg, index) => arg !== "--json" && !(rootIndex >= 0 && (index === rootIndex || index === rootIndex + 1)));
  const target = targets[0];
  if (!target || targets.length > 1) {
    console.error("usage: check-view.ts <file.view.md | -> [--root <dir>] [--json]");
    return 2;
  }
  const text = target === "-" ? readFileSync(0, "utf8") : readFileSync(target, "utf8");
  const base = resolve(root ?? (target === "-" ? process.cwd() : dirname(resolve(target))));
  const results = checkView(text, loadSubset(), diskProbe, (path) =>
    isAbsolute(path) ? path : path.startsWith("~/") ? join(process.env.HOME ?? "", path.slice(2)) : resolve(base, path),
  );
  if (json) {
    console.log(JSON.stringify({ file: target, blocks: results }, null, 1));
  } else {
    const count = (verdict: Verdict): number => results.filter((result) => result.verdict === verdict).length;
    console.log(`${target}: ${results.length} vega-lite blocks · ${count("ok")} ok · ${count("outside")} outside · ${count("invalid")} invalid`);
    for (const result of results) {
      console.log(`  L${result.line}: ${result.verdict}`);
      for (const message of result.errors) console.log(`    ✗ ${message}`);
      for (const message of result.outside) console.log(`    ⊘ ${message}`);
      for (const message of result.warnings) console.log(`    · ${message}`);
    }
  }
  return results.every((result) => result.verdict === "ok") ? 0 : 1;
}

if (import.meta.main) process.exit(main(process.argv.slice(2)));
