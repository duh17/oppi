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
 *   bun scripts/vega-lite/check-view.ts --sources [--json]   what the running server offers
 *
 * Live sources: a `source:` data path (`source:metrics/series.csv?range=7d`, in `data.url` or an
 * embed) is a read the running Oppi server answers. The checker asks it, as the `oppi` CLI does
 * (`sources.ts`), reads each path, and reports the server's own words for a bad name or parameter
 * with the source's description (parameters, their values, columns); a chart field that is not a
 * column of its source is invalid too. A server it cannot reach leaves the paths unchecked, a
 * warning.
 *
 * A live document's `controls` (YAML front matter; `controls.ts`) are checked by the app's rules
 * and listed with what each opens at; the server is asked with those defaults, as the app sends
 * them. A control the app would leave out fails the check; one no source of the page takes, and a
 * key a control does not read, are warnings. `::: {.stats}` around a table draws its rows as
 * stats. A chart whose spec says `"usermeta": {"live": true}`, and an embedded table or map
 * inside `::: {.live}`, asks again as its answer ages; `"usermeta": {"headline": {url, key}}`
 * titles a chart with a stats row's value, and its table is checked like the chart's data.
 *
 * Paths resolve like the app resolves them. A `data.url`, a Markdown embed `![](laps.csv)` and a
 * wiki embed starting `./` or `../` read from the document's folder, or `--root` (the workspace
 * root, for chat Markdown and stdin); any other wiki embed `![[laps.csv]]` reads from `--root`,
 * else the document's git checkout, and from the note's folder when the root has no such file. Files are only measured: size, row count, and valid JSON.
 *
 * Verdicts per block:
 *   ok      — the app draws it natively (warnings name styling it ignores)
 *   vega    — valid Vega-Lite outside the subset: the app draws it through the Vega engine,
 *             static, with a tap readout (`outside` says why it is not native)
 *   card    — the app shows its card: data off the device, or over a load or row cap
 *   invalid — broken for every renderer: bad JSON, a spec Vega-Lite rejects, a param the block
 *             does not define, a missing file
 *
 * Exits 1 when any block is a card or invalid.
 *
 * The reasons it prints are the app's: the data ones come from the shared `reasons` templates in
 * `protocol/vega-lite-subset.json` (Apple `VegaLiteReason` prints the same text), and the rest
 * keep the app's wording after the location, so an agent fixes exactly what the card would say.
 *
 * A block reads its data from a file (`data.url`) or inline `values`. A spec that names its data
 * (`"data": {"name": ...}`) has none to read and is invalid, as the app's card says. A fence reads
 * only its language: a word after it (`src=laps.csv`, `id=laps`) is unknown and ignored, a warning.
 *
 * Embedded files: `![[laps.csv]]` or `![](route.geojson)` shows a csv or tsv file as a table and a
 * geojson or topojson file as a map. Each is checked like a `data.url` (missing, too large, off
 * the device, a map that is not JSON) and reported as a block. A bare wiki path in a note reads
 * from the workspace root, while a chart's `data.url` reads from the note's folder, so a wiki
 * embed is read from the note's folder when the root has no such file, and `pathWarnings` names
 * every bare wiki embed or link a note should write as `./…`.
 *
 * Linked blocks: blocks link through shared column names (`links.ts`), which it lists as groups
 * and warns about when one column holds numbers in one block and text in another. An embedded
 * table or map, a ```csv or ```tsv fence sharing a column with a chart, and a map fence each take
 * part and are reported as a block.
 *
 * Layouts: a top-level `::: {layout-ncol=N}` … `:::` div lays its cells (each block, a heading
 * joining the block after it, a nested div as one) in N columns, which stack on a screen too
 * narrow for N columns of 280 pt. It lists each layout and warns about one that never closes, a
 * `layout-ncol` that is not a column count, and one inside another div (its blocks draw plainly).
 */
import { existsSync, readFileSync, statSync } from "node:fs";
import { dirname, isAbsolute, join, resolve } from "node:path";
import { createContext, runInContext } from "node:vm";

import { checkControlsAgainst, controlDefaults, readControls } from "./controls.ts";
import { analyzeLinks, type LinkGroup } from "./links.ts";
import {
  answerMessage,
  askServer,
  describeSourceLines,
  isSourcePath,
  loadLiveDocuments,
  sourceRequest,
  type SourceProbe,
} from "./sources.ts";

/** What a spec's `usermeta` may say to Oppi (`protocol/live-documents.json`). */
const documentMarks = loadLiveDocuments().document;

export type Verdict = "ok" | "vega" | "card" | "invalid";

export interface BlockResult {
  line: number;
  /** A linked block's language (`csv`, `geojson`); absent for a vega-lite block. */
  fence?: string;
  /** An embedded file's target as written (`laps.csv` for `![[laps.csv]]`). */
  embed?: string;
  verdict: Verdict;
  errors: string[];
  /** Why the native renderer does not draw it: the Vega engine does. */
  outside: string[];
  /** Why the app shows the card instead of a chart. */
  card: string[];
  warnings: string[];
  /** The description of each source an error names: its parameters, their values, its columns. */
  describe?: string[];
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
  /** Fence languages and embedded file extensions that draw as linked tables and maps. */
  linkedLanguages: string[];
  /** Reason templates the app's cards print; `{url}`, `{file}`, `{size}`, `{cap}`, `{type}`, `{rows}`. */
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
  /** The whole info string as written (`csv title=x`). */
  info: string;
  body: string;
  line: number;
}

/** A fence's opening: its character and length, and the rest of its line. */
const FENCE = /^ {0,3}(`{3,}|~{3,})[ \t]*(.*)$/;

function fencedBlocks(text: string): Block[] {
  const lines = text.split("\n");
  const blocks: Block[] = [];
  for (let index = 0; index < lines.length; index++) {
    const match = FENCE.exec(lines[index] ?? "");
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
 * The words of a fence's info string after its language: the app reads none of them
 * (`MarkdownFence.language`), so each is unknown, `src=laps.csv` and `id=laps` included.
 */
export function unknownFenceWords(info: string): string[] {
  return info.split(/\s+/).slice(1).filter((word) => word !== "");
}

const unknownWordsWarning = (words: string[]): string =>
  `unknown fence ${words.length === 1 ? "word" : "words"} ${words.map((word) => `\`${word}\``).join(", ")}: the app reads only the language and ignores ${words.length === 1 ? "it" : "them"}`;

/** A bare wiki path a note writes: it reads from the workspace root, not the note's folder. */
export interface PathWarning {
  line: number;
  /** As written: `![[data/x.csv]]` for an embed, `[[data/x.csv]]` for a link. */
  written: string;
  message: string;
}

/** A file a document embeds to show it in place: `![[laps.csv]]`, `![](route.geojson)`. */
export interface Embed {
  line: number;
  /** The target as written, without a `|label`. */
  target: string;
  /** `![[x]]`, which reads from the workspace root unless it starts `./` or `../`. */
  wiki: boolean;
  /** Its extension, one of the subset's `linkedLanguages`. */
  kind: string;
}

/**
 * The embeds of a document that draw as tables and maps, outside code fences and code spans.
 * Images, audio, video and 3D models embed too, but the app checks those, not this script.
 */
export function dataEmbeds(text: string, subset: Subset): Embed[] {
  const embeds: Embed[] = [];
  const lines = text.split("\n");
  let fence: string | undefined;
  for (let index = 0; index < lines.length; index++) {
    const line = lines[index] ?? "";
    if (fence) {
      if (closesFence(fence, line)) fence = undefined;
      continue;
    }
    fence = codeFenceOpening(line);
    if (fence) continue;
    const prose = line.replace(/(`+)[^`]*?\1/g, "");
    const found: { target: string; wiki: boolean }[] = [];
    for (const match of prose.matchAll(/!\[\[([^\]|]+)(?:\|[^\]]*)?\]\]/g))
      found.push({ target: (match[1] ?? "").trim(), wiki: true });
    for (const match of prose.matchAll(/!\[[^\]]*\]\((<[^>]+>|[^)\s]+)[^)]*\)/g))
      found.push({ target: (match[1] ?? "").replace(/^<(.*)>$/, "$1"), wiki: false });
    for (const { target, wiki } of found) {
      const path = target.replace(/[#?].*$/, "");
      const kind = path.split(".").pop()?.toLowerCase() ?? "";
      if (path.includes(".") && subset.linkedLanguages.includes(kind))
        embeds.push({ line: index + 1, target, wiki, kind });
    }
  }
  return embeds;
}

/**
 * The wiki embeds and links of a document that read from the workspace root: a path written bare
 * (`data/x.csv`), so not `/…`, `~/…`, `./…`, `../…`, `#heading` or a URL. Outside code fences and
 * code spans, as `dataEmbeds` reads them.
 */
export function bareWikiPaths(text: string): { line: number; path: string; written: string }[] {
  const paths: { line: number; path: string; written: string }[] = [];
  const lines = text.split("\n");
  let fence: string | undefined;
  for (let index = 0; index < lines.length; index++) {
    const line = lines[index] ?? "";
    if (fence) {
      if (closesFence(fence, line)) fence = undefined;
      continue;
    }
    fence = codeFenceOpening(line);
    if (fence) continue;
    const prose = line.replace(/(`+)[^`]*?\1/g, "");
    for (const match of prose.matchAll(/(!?)\[\[([^\]|]+)(?:\|[^\]]*)?\]\]/g)) {
      const target = (match[2] ?? "").trim();
      const path = target.replace(/[#?].*$/, "").trim();
      if (!readsFromWorkspaceRoot(path)) continue;
      paths.push({ line: index + 1, path, written: `${match[1] ?? ""}[[${target}]]` });
    }
  }
  return paths;
}

/** Whether a wiki path reads from the workspace root (`data/x.csv`) rather than a folder it names. */
const readsFromWorkspaceRoot = (path: string): boolean =>
  path !== "" &&
  !path.startsWith("#") &&
  !path.startsWith("/") &&
  !path.startsWith("~/") &&
  !path.startsWith("./") &&
  !path.startsWith("../") &&
  // `~user` is no local path, and `file:`, `oppi:` and `https:` are not wiki paths at all.
  !/^[~a-z][^/]*:/i.test(path);

/** A `layout-ncol` div: where it opens, its columns, and its cells (both 0 when it does not lay out). */
export interface LayoutResult {
  line: number;
  columns: number;
  cells: number;
  warnings: string[];
}

/** Whether `line` closes a code fence that opened with `fence`. */
const closesFence = (fence: string, line: string): boolean =>
  new RegExp(`^\\s*\\${fence[0]}{${fence.length},}\\s*$`).test(line);

/** The fence `line` opens a code block with, if it opens one. */
function codeFenceOpening(line: string): string | undefined {
  const match = FENCE.exec(line);
  // A backtick fence's info string cannot hold a backtick (CommonMark), so that line is prose.
  if (!match || (match[1]?.[0] === "`" && (match[2] ?? "").includes("`"))) return undefined;
  return match[1];
}

/**
 * A `:::` line as the app's `MarkdownDivFence` reads it: an opening fence's attributes (one `{…}`
 * group or one bare word, optionally followed by more colons), `""` for a closing fence, or
 * undefined for any other line.
 */
function divFence(line: string): string | undefined {
  const match = /^ {0,3}:{3,}(.*)$/.exec(line);
  if (!match) return undefined;
  const rest = (match[1] ?? "").trim();
  if (rest === "") return "";
  const body = rest.replace(/:+$/, "").trim();
  if (body.startsWith("{")) return /^\{[^{}]*\}$/.test(body) ? body : undefined;
  return /^[^\s{}:]+$/.test(body) ? body : undefined;
}

/** `layout-ncol` among braced attributes: its value as written (unquoted), or undefined. */
function layoutColumnsValue(attributes: string): string | undefined {
  if (!attributes.startsWith("{")) return undefined;
  for (const token of attributes.slice(1, -1).split(/\s+/))
    if (token.startsWith("layout-ncol="))
      return token.slice("layout-ncol=".length).replace(/^(["'])(.*)\1$/, "$2");
  return undefined;
}

/**
 * The document's `layout-ncol` divs, as the app lays them out (`FlatSegment`): a top-level one puts
 * its cells in N columns. A cell is a block (text up to a blank line, a heading, a code fence), a
 * heading joins the block after it, and a div inside is one cell. A `:::` in a code fence is code.
 */
export function layoutDivs(text: string): LayoutResult[] {
  const lines = text.split("\n");
  // Each code fence's last line, by its first; and each div fence line outside them.
  const codeEnd = new Map<number, number>();
  const divs = new Map<number, string>();
  for (let index = 0; index < lines.length; index++) {
    const fence = codeFenceOpening(lines[index] ?? "");
    if (fence) {
      let end = index + 1;
      while (end < lines.length && !closesFence(fence, lines[end] ?? "")) end++;
      codeEnd.set(index, Math.min(end, lines.length - 1));
      index = end;
      continue;
    }
    const attributes = divFence(lines[index] ?? "");
    if (attributes !== undefined) divs.set(index, attributes);
  }
  // Each div's closing line: the innermost open div takes a closing fence; one never closed runs to the end.
  const closeOf = new Map<number, number>();
  const unclosed: number[] = [];
  for (const [index, attributes] of divs) {
    if (attributes !== "") unclosed.push(index);
    else if (unclosed.length > 0) closeOf.set(unclosed.pop() ?? 0, index);
  }
  for (const index of unclosed) closeOf.set(index, lines.length);

  const cellCount = (start: number, end: number): number => {
    let count = 0;
    let headings = false;
    let paragraph = false;
    const block = (): void => {
      count += 1;
      headings = false;
    };
    for (let index = start; index < end; index++) {
      const line = lines[index] ?? "";
      const code = codeEnd.get(index);
      if (code !== undefined) {
        block();
        paragraph = false;
        index = code;
        continue;
      }
      const attributes = divs.get(index);
      if (attributes !== undefined) {
        paragraph = false;
        if (attributes !== "") {
          block();
          index = closeOf.get(index) ?? end;
        }
        continue;
      }
      if (line.trim() === "") {
        paragraph = false;
      } else if (/^ {0,3}#{1,6}(\s|$)/.test(line)) {
        paragraph = false;
        headings = true;
      } else if (!paragraph) {
        block();
        paragraph = true;
      }
    }
    return count + (headings ? 1 : 0);
  };

  const results: LayoutResult[] = [];
  const open: number[] = [];
  for (const [index, attributes] of divs) {
    if (attributes === "") {
      open.pop();
      continue;
    }
    const value = layoutColumnsValue(attributes);
    if (value !== undefined) {
      const columns = Number(value);
      const close = closeOf.get(index) ?? lines.length;
      const valid = Number.isInteger(columns) && columns > 0;
      const lays = valid && open.length === 0;
      const warnings: string[] = [];
      if (!valid) warnings.push(`layout-ncol=${value} is not a column count: the div's blocks draw plainly`);
      else if (!lays)
        warnings.push(`it sits inside the div at L${(open[0] ?? 0) + 1}: only a top-level div lays out, so its blocks draw plainly`);
      else if (close >= lines.length)
        warnings.push("it never closes, so its cells run to the end of the document: end it with a `:::` line");
      results.push({
        line: index + 1,
        columns: lays ? columns : 0,
        cells: lays ? cellCount(index + 1, close) : 0,
        warnings,
      });
    }
    open.push(index);
  }
  return results;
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
 * What the app says about a data file a block reads (`data.url`, or an embedded table or map): a
 * card for data off the device or over a cap, an error for a file that is not there or a map that
 * is not JSON, else its row count.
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

/** What the server said about one `source:` path, as a block reports it. */
interface SourceCheck {
  error?: string;
  warning?: string;
  rows?: number;
  /** The source's name and columns, once it answered. */
  source?: { name: string; columns: string[] };
  /** The source's description, or what the server offers, after an error. */
  describe?: string[];
}

function checkSourcePath(url: string, sources: SourceProbe | undefined): SourceCheck {
  const answer = sources?.answers.get(url);
  if (!sources || sources.unavailable || !answer)
    return { warning: `${url} is not checked: ${sources?.unavailable ?? "the server was not asked"}` };
  const { name } = sourceRequest(url);
  const description = sources.catalog.find((source) => source.name === name);
  if (answer.status !== 200)
    return {
      error: answerMessage(answer),
      describe: description
        ? describeSourceLines(description)
        : [
            sources.catalog.length > 0
              ? `the server offers: ${sources.catalog.map((source) => source.name).join(", ")}`
              : "the server offers no sources (an extension that adds them may be off: oppi extensions list)",
          ],
    };
  const map = description?.kind === "geojson";
  const columns = description
    ? Object.keys(description.columns)
    : (answer.body.split("\n")[0] ?? "").split(",");
  return { rows: countRows(answer.body, map ? "json" : "csv"), source: { name, columns } };
}

/**
 * The fields a view's transforms add (every `as`, and the outputs `fold`, `density` and
 * `quantile` name by default), or undefined when a transform adds fields no spec names
 * (`pivot`, `lookup`, `flatten`): those views are not checked against columns.
 */
function transformOutputs(transforms: Json): Set<string> | undefined {
  const names = new Set<string>();
  const collect = (value: Json): void => {
    if (Array.isArray(value)) return value.forEach(collect);
    if (!isObject(value)) return;
    for (const [key, item] of Object.entries(value)) {
      if (key === "as") {
        for (const name of Array.isArray(item) ? item : [item])
          if (typeof name === "string") names.add(name);
      } else collect(item);
    }
  };
  for (const transform of list(transforms)) {
    if (!isObject(transform)) continue;
    if (["pivot", "lookup", "flatten"].some((key) => transform[key] !== undefined)) return undefined;
    if (transform.fold !== undefined && transform.as === undefined) ["key", "value"].forEach((n) => names.add(n));
    if (transform.density !== undefined && transform.as === undefined) ["value", "density"].forEach((n) => names.add(n));
    if (transform.quantile !== undefined && transform.as === undefined) ["prob", "value"].forEach((n) => names.add(n));
    collect(transform);
  }
  return names;
}

/** Where a view's fields come from: its source's columns and what its transforms add. */
type FieldScope = { source?: { name: string; columns: string[] }; derived?: Set<string> };

/**
 * A csv, tsv or map fence that links, or one whose info string holds words after its language;
 * undefined for any other.
 */
function checkDataBlock(block: Block, subset: Subset, linked: ReadonlySet<number>): BlockResult | undefined {
  if (!subset.linkedLanguages.includes(block.lang)) return undefined;
  const words = unknownFenceWords(block.info);
  if (words.length === 0 && !linked.has(block.line)) return undefined;
  const result: BlockResult = {
    line: block.line,
    fence: block.lang,
    verdict: "ok",
    errors: [],
    outside: [],
    card: [],
    warnings: words.length > 0 ? [unknownWordsWarning(words)] : [],
  };
  return finish(result);
}

/** An embedded table or map: its file, checked as the app reads it. */
function checkEmbed(
  embed: Embed,
  subset: Subset,
  files: FileProbe,
  resolvePath: (path: string) => string,
  /** Whether the path was read from the workspace root, then the note's folder (`bareWikiPaths`). */
  readsTwoPlaces = false,
  sources?: SourceProbe,
): BlockResult {
  const result: BlockResult = {
    line: embed.line,
    fence: embed.kind,
    embed: embed.target,
    verdict: "ok",
    errors: [],
    outside: [],
    card: [],
    warnings: [],
  };
  const isMap = embed.kind === "geojson" || embed.kind === "topojson";
  if (isSourcePath(embed.target)) {
    const source = checkSourcePath(embed.target, sources);
    if (source.error) result.errors.push(source.error);
    if (source.warning) result.warnings.push(source.warning);
    if (source.describe) result.describe = source.describe;
    return finish(result);
  }
  if (/^[a-z][a-z0-9+.-]+:/i.test(embed.target) && !embed.target.startsWith("file:")) {
    // The app never reads an embed off the device: it shows the text as written.
    result.errors.push(reason(subset, "notLocalFile", { url: embed.target }));
    return finish(result);
  }
  // A bare wiki embed is read from the workspace root, then once from the note's folder.
  const file = checkFile(embed.target, isMap ? "json" : "csv", subset, files, resolvePath);
  if (file.error)
    result.errors.push(
      readsTwoPlaces
        ? `${file.error}: not beside this note, nor at the workspace root`
        : file.error,
    );
  if (file.card) result.card.push(file.card);
  if (isMap && !file.error && !file.card) {
    try {
      JSON.parse(files.read(resolvePath(embed.target)));
    } catch {
      result.errors.push(`${embed.target.split("/").pop()} is not valid JSON: the map shows that instead`);
    }
  }
  return finish(result);
}

function countRows(text: string, kind: "csv" | "json"): number {
  if (kind === "json") {
    // A map is one document of features, not rows; one that is not JSON is checked apart.
    try {
      const parsed = JSON.parse(text) as Json;
      return Array.isArray(parsed) ? parsed.length : 0;
    } catch {
      return 0;
    }
  }
  return Math.max(
    0,
    text.split(/\r?\n/).filter((line) => line.trim()).length - 1,
  );
}

/** The params a spec defines, in any of its views: the only ones its conditions and filters read. */
function specParams(spec: Json): Set<string> {
  const names = new Set<string>();
  const visit = (value: Json): void => {
    if (!isObject(value)) return;
    for (const item of list(value.params))
      if (isObject(item) && typeof item.name === "string") names.add(item.name);
    for (const key of ["layer", "concat", "hconcat", "vconcat"])
      list(value[key]).forEach(visit);
    visit(value.spec);
  };
  visit(spec);
  return names;
}

function checkBlock(
  block: Block,
  subset: Subset,
  files: FileProbe,
  resolvePath: (path: string) => string,
  sources?: SourceProbe,
): BlockResult {
  const words = unknownFenceWords(block.info);
  const result: BlockResult = {
    line: block.line,
    verdict: "ok",
    errors: [],
    outside: [],
    card: [],
    warnings: words.length > 0 ? [unknownWordsWarning(words)] : [],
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

  const params = specParams(spec);
  /** Vega-Lite's own named data: a `name` the spec's `datasets` hold is data (the engine draws it). */
  const datasets: JsonObject = isObject(spec.datasets) ? spec.datasets : {};
  const expression = (text: Json, where: string): void => {
    if (typeof text === "string")
      for (const issue of expressionIssues(text, subset, params))
        outside(`${where}: ${issue}`);
  };
  const param = (name: Json, where: string): void => {
    if (typeof name === "string" && !params.has(name))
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
  /** Each source path's answer, by the data object that names it, for its views' fields. */
  const sourceOf = new Map<object, { name: string; columns: string[] }>();
  const described = new Set<string>();
  const data = (value: Json, where: string): void => {
    if (!isObject(value) || checkedData.has(value)) return;
    checkedData.add(value);
    if (typeof value.url === "string" && isSourcePath(value.url)) {
      const source = checkSourcePath(value.url, sources);
      rows += source.rows ?? 0;
      if (source.error) error(`${where}: ${source.error}`);
      if (source.warning) warn(`${where}: ${source.warning}`);
      if (source.source) sourceOf.set(value, source.source);
      if (source.describe && !described.has(value.url)) {
        described.add(value.url);
        (result.describe ??= []).push(...source.describe);
      }
    } else if (typeof value.url === "string") {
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
    } else if (typeof value.name === "string" && Array.isArray(datasets[value.name])) {
      rows += (datasets[value.name] as Json[]).length;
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
  /**
   * What Oppi reads from the spec's `usermeta`: the live mark and the headline. A value of the
   * wrong shape is not read; any other key is the author's own.
   */
  const usermeta = (value: Json, where: string): void => {
    if (!isObject(value)) return;
    const live = value[documentMarks.live.key];
    if (live !== undefined && typeof live !== "boolean")
      warn(`${where}.${documentMarks.live.key}: not true or false, so the app does not read it`);
    const headline = value[documentMarks.headline.key];
    if (headline === undefined) return;
    const at = `${where}.${documentMarks.headline.key}`;
    if (!isObject(headline) || documentMarks.headline.keys.some((key) => typeof headline[key] !== "string"))
      return warn(
        `${at}: needs ${documentMarks.headline.keys.map((key) => `\`${key}\``).join(" and ")} as text, so the app does not read it`,
      );
    // The headline's table is one more file of the chart: a read that fails is the chart's card.
    data({ url: headline.url }, at);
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
  /** A field that is not a column of its view's source, nor made by a transform: invalid. */
  const columnField = (def: Json, where: string, scope: FieldScope): void => {
    if (Array.isArray(def)) return def.forEach((item, index) => columnField(item, `${where}[${index}]`, scope));
    const source = scope.source;
    if (!isObject(def) || !source || !scope.derived || typeof def.field !== "string") return;
    // A nested or escaped field (`a.b`, `a[0]`) is a path into a value, not a column name.
    if (/[.[\\]/.test(def.field) || source.columns.includes(def.field) || scope.derived.has(def.field)) return;
    const shown = source.columns.length > 6 ? `${source.columns.slice(0, 6).join(", ")}, …` : source.columns.join(", ");
    error(`${where}.field: "${def.field}" is not a column of ${source.name} (${shown})`);
    const description = sources?.catalog.find((entry) => entry.name === source.name);
    if (description && !described.has(source.name)) {
      described.add(source.name);
      (result.describe ??= []).push(...describeSourceLines(description));
    }
  };
  const view = (
    value: JsonObject,
    where: string,
    isTop: boolean,
    inherited: FieldScope = { derived: new Set() },
  ): void => {
    const encoding = isObject(value.encoding) ? value.encoding : {};
    const composes =
      COMPOUND_KEYS.some((key) => value[key] !== undefined) ||
      FACET_CHANNELS.some((key) => encoding[key] !== undefined);
    for (const key of Object.keys(value)) {
      if (isTop && key === documentMarks.live.usermetaKey) {
        usermeta(value[key], `${where}.${key}`);
      } else if (ignored.has(key)) {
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
    // A view reads its own data, else its parent's; its transforms add to the fields it has.
    const added = transformOutputs(value.transform);
    const scope: FieldScope = {
      source: isObject(value.data) ? sourceOf.get(value.data) : inherited.source,
      ...(added && inherited.derived ? { derived: new Set([...inherited.derived, ...added]) } : {}),
    };
    const viewParams = list(value.params).filter(isObject);
    if (viewParams.length > 0 && list(value.layer).length > 0) {
      error(
        `[layer parent] param ${viewParams.map((item) => `'${String(item.name)}'`).join(", ")} sits on a layer parent; Vega-Lite copies it into every layer (Duplicate signal name). Put it on the one layer that takes the tap or scrub`,
      );
    }
    for (const item of viewParams) {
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
        columnField(def, `${where}.encoding.${channel}`, scope);
      }
    }
    const compound = COMPOUND_KEYS.some((key) => value[key] !== undefined);
    if (value.mark === undefined && list(value.layer).length === 0 && !compound)
      error(`${where}: a chart needs a mark or a layer`);
    // Layers stay at this view's level; a facet's, repeat's or concat's views are one deeper.
    list(value.layer).forEach((layer, index) => {
      if (isObject(layer)) view(layer, `${where}.layer[${index}]`, false, scope);
    });
    if (isObject(value.facet)) {
      const facet = value.facet;
      if (facet.field !== undefined) facetField(facet, `${where}.facet`);
      else
        for (const key of ["row", "column"])
          facetField(facet[key], `${where}.facet.${key}`);
    }
    if (isObject(value.spec)) view(value.spec, `${where}.spec`, false, scope);
    for (const key of ["concat", "hconcat", "vconcat"])
      list(value[key]).forEach((child, index) => {
        if (isObject(child)) view(child, `${where}.${key}[${index}]`, false, scope);
      });
  };
  view(spec, "spec", true);
  nestedData(spec, "spec");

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

/**
 * Checks every ```vega-lite block of `text`, every embedded table or map, and every csv, tsv or
 * map fence that links or carries unknown words. `resolvePath` resolves a path from the document's
 * folder (a `data.url`, `![](x)`, a wiki embed starting `./` or `../`); `resolveWikiPath` resolves
 * any other wiki embed (`![[x]]`) from the workspace root, and defaults to `resolvePath`.
 */
export function checkView(
  text: string,
  subset: Subset,
  files: FileProbe,
  resolvePath: (path: string) => string,
  resolveWikiPath: (path: string) => string = resolvePath,
  sources?: SourceProbe,
): BlockResult[] {
  return checkViewWithLinks(text, subset, files, resolvePath, resolveWikiPath, sources).blocks;
}

/** `checkView`, with the document's link groups (`links.ts`), whose warnings it adds to its blocks, its layouts, and the wiki paths a note writes bare. */
export function checkViewWithLinks(
  text: string,
  subset: Subset,
  files: FileProbe,
  resolvePath: (path: string) => string,
  resolveWikiPath: (path: string) => string = resolvePath,
  /** What the running server answered for the document's `source:` paths (`sourcePaths`). */
  sources?: SourceProbe,
): { blocks: BlockResult[]; links: LinkGroup[]; layouts: LayoutResult[]; pathWarnings: PathWarning[] } {
  const all = fencedBlocks(text);
  const blocks = all.filter((block) =>
    ["vega-lite", "vegalite", "vl"].includes(block.lang),
  );
  // An embed's path as the app reads it: a wiki one from the workspace root, unless it starts `./` or `../`;
  // a bare wiki one the root has no such file for is read from the note's folder, as the app reads it.
  const embeds = dataEmbeds(text, subset).map((embed) => {
    const bareWiki = embed.wiki && !/^\.\.?\//.test(embed.target);
    const fromNote = resolvePath(embed.target);
    const readsTwoPlaces = bareWiki && fromNote !== resolveWikiPath(embed.target);
    return {
      embed,
      readsTwoPlaces,
      resolve: (path: string): string => {
        const first = bareWiki ? resolveWikiPath(path) : resolvePath(path);
        return !readsTwoPlaces || files.size(first) !== undefined ? first : resolvePath(path);
      },
    };
  });
  // A note outside the workspace root reads a bare wiki path from two places: the app tries the
  // note's folder after the root, so the checker names the ambiguity and reads both.
  const pathWarnings: PathWarning[] = [];
  for (const bare of bareWikiPaths(text)) {
    if (resolvePath(bare.path) === resolveWikiPath(bare.path)) continue;
    pathWarnings.push({
      line: bare.line,
      written: bare.written,
      message: `${bare.written} reads from the workspace root, not this note's folder: write \`./${bare.path}\``,
    });
  }
  const readFile = (url: string, resolve: (path: string) => string): string | undefined => {
    // A source's rows link like a file's.
    if (isSourcePath(url)) {
      const answer = sources?.answers.get(url);
      return answer?.status === 200 ? answer.body : undefined;
    }
    if (/^[a-z][a-z0-9+.-]+:/i.test(url) && !url.startsWith("file:")) return undefined;
    const path = resolve(url);
    return files.size(path) === undefined ? undefined : files.read(path);
  };
  const report = analyzeLinks(
    [
      ...all,
      ...embeds.flatMap(({ embed, resolve }) => {
        const body = readFile(embed.target, resolve);
        return body === undefined
          ? []
          : [{ lang: embed.kind, body, line: embed.line, name: embed.target.split("/").pop(), embedded: true }];
      }),
    ],
    (url) => readFile(url, resolvePath),
    subset.linkedLanguages,
  );
  const linked = new Set(report.linked);
  const results = [
    ...blocks.map((block) => checkBlock(block, subset, files, resolvePath, sources)),
    ...all.flatMap((block) => checkDataBlock(block, subset, linked) ?? []),
    ...embeds.map(({ embed, resolve, readsTwoPlaces }) =>
      checkEmbed(embed, subset, files, resolve, readsTwoPlaces, sources),
    ),
  ].sort((a, b) => a.line - b.line);
  for (const warning of report.warnings)
    results
      .find((item) => item.line === warning.line)
      ?.warnings.push(`[link] ${warning.message}`);
  return { blocks: results, links: report.groups, layouts: layoutDivs(text), pathWarnings };
}

/** Every `source:` path a document reads: a chart's `data.url` at any depth, and its embeds. */
export function sourcePaths(text: string, subset: Subset): string[] {
  const paths = new Set<string>();
  const visit = (value: Json): void => {
    if (Array.isArray(value)) return value.forEach(visit);
    if (!isObject(value)) return;
    if (typeof value.url === "string" && isSourcePath(value.url)) paths.add(value.url);
    Object.values(value).forEach(visit);
  };
  for (const block of fencedBlocks(text)) {
    if (!["vega-lite", "vegalite", "vl"].includes(block.lang)) continue;
    try {
      visit(JSON.parse(block.body) as Json);
    } catch {
      // Invalid JSON is the block's own error.
    }
  }
  for (const embed of dataEmbeds(text, subset)) if (isSourcePath(embed.target)) paths.add(embed.target);
  return [...paths];
}

export const diskProbe: FileProbe = {
  size: (path) =>
    existsSync(path) && statSync(path).isFile()
      ? statSync(path).size
      : undefined,
  read: (path) => readFileSync(path, "utf8"),
};

/** The git checkout `dir` is in, for a wiki embed's workspace root; undefined outside one. */
function checkoutRoot(dir: string): string | undefined {
  const result = Bun.spawnSync(["git", "-C", dir, "rev-parse", "--show-toplevel"], { stderr: "ignore" });
  const root = result.stdout.toString().trim();
  return result.exitCode === 0 && root ? root : undefined;
}

async function main(args: string[]): Promise<number> {
  const json = args.includes("--json");
  if (args.includes("--sources")) {
    // Discovery: what the running server offers, described as an error describes one.
    const probe = await askServer([]);
    if (probe.unavailable) {
      console.error(`check-view --sources: ${probe.unavailable}`);
      return 1;
    }
    if (json) console.log(JSON.stringify({ sources: probe.catalog }, null, 1));
    else if (probe.catalog.length === 0)
      console.log("The server offers no sources. An extension that adds them may be off: oppi extensions list");
    else for (const source of probe.catalog) console.log(describeSourceLines(source).join("\n"));
    return 0;
  }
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
      "usage: bun scripts/vega-lite/check-view.ts <file.view.md | -> [--root <dir>] [--json]\n       bun scripts/vega-lite/check-view.ts --sources [--json]",
    );
    return 2;
  }
  const text =
    target === "-" ? readFileSync(0, "utf8") : readFileSync(target, "utf8");
  const folder = target === "-" ? process.cwd() : dirname(resolve(target));
  const base = resolve(root ?? folder);
  const workspace = resolve(root ?? checkoutRoot(folder) ?? folder);
  const from =
    (dir: string) =>
    (path: string): string =>
      isAbsolute(path)
        ? path
        : path.startsWith("~/")
          ? join(process.env.HOME ?? "", path.slice(2))
          : resolve(dir, path);
  const subset = loadSubset();
  // A live document's controls (YAML front matter): each one's default travels with every read.
  const controls = readControls(text);
  const froms = (controls?.controls ?? []).flatMap((control) => (control.from ? [control.from] : []));
  // The running server answers `source:` paths; it is asked only when the document has one.
  const paths = [...new Set([...sourcePaths(text, subset), ...froms])];
  const sources = paths.length > 0 ? await askServer(paths, controlDefaults(controls)) : undefined;
  if (controls && sources && !sources.unavailable) {
    checkControlsAgainst(
      controls,
      paths.map((path) => sourceRequest(path).name),
      sources.catalog,
      (path) => (isSourcePath(path) ? sourceRequest(path).name : undefined),
    );
    // A picker's options are a read like any other: the server's words for a bad one.
    for (const control of controls.controls) {
      const answer = control.from ? sources.answers.get(control.from) : undefined;
      if (answer && answer.status !== 200)
        controls.errors.push(`control "${control.name}": from ${control.from}: ${answerMessage(answer)}`);
    }
  }
  const { blocks: results, links, layouts, pathWarnings } = checkViewWithLinks(
    text,
    subset,
    diskProbe,
    from(base),
    from(workspace),
    sources,
  );
  if (json) {
    console.log(
      JSON.stringify(
        { file: target, blocks: results, links, layouts, pathWarnings, ...(controls ? { controls } : {}) },
        null,
        1,
      ),
    );
  } else {
    const count = (verdict: Verdict): number =>
      results.filter((result) => result.verdict === verdict).length;
    const linked = results.filter((result) => result.fence).length;
    console.log(
      `${target}: ${results.length - linked} vega-lite blocks${linked > 0 ? ` and ${linked} linked` : ""} · ${count("ok")} ok · ${count("vega")} draw via Vega · ${count("card")} card · ${count("invalid")} invalid`,
    );
    for (const result of results) {
      const label = result.embed !== undefined ? `![[${result.embed}]]` : result.fence;
      console.log(
        `  L${result.line}${label ? ` (${label})` : ""}: ${result.verdict === "vega" ? "draws via Vega" : result.verdict}`,
      );
      for (const message of result.errors) console.log(`    ✗ ${message}`);
      for (const message of result.card) console.log(`    ⊘ ${message}`);
      // Why it is not native: it still draws, through the engine.
      for (const message of result.outside) console.log(`    → ${message}`);
      for (const message of result.warnings) console.log(`    · ${message}`);
      for (const line of result.describe ?? []) console.log(`      ${line}`);
    }
    // The document's bar: each control's choices and what it opens at.
    if (controls) {
      console.log("  controls:");
      for (const control of controls.controls)
        console.log(
          `    ${control.name}: ${control.type}, opens at ${control.default ?? "nothing"}${control.from ? `, options from ${control.from}` : ` of ${control.options.join(", ")}`}`,
        );
      for (const message of controls.errors) console.log(`    ✗ ${message}`);
      for (const message of controls.warnings) console.log(`    · ${message}`);
    }
    // Blocks link through a column they share: a chart's x or category, or an id-like column.
    if (links.length > 0) console.log("  links:");
    for (const group of links)
      console.log(`    ${group.column}: ${group.members.join(", ")}`);
    // Side by side where each column has 280 pt, else stacked.
    if (layouts.length > 0) console.log("  layouts:");
    for (const layout of layouts) {
      console.log(
        layout.columns > 0
          ? `    L${layout.line}: ${layout.cells} ${layout.cells === 1 ? "cell" : "cells"} in ${layout.columns} ${layout.columns === 1 ? "column" : "columns"} (stacked where a column would be under 280 pt)`
          : `    L${layout.line}: draws plainly`,
      );
      for (const message of layout.warnings) console.log(`      · ${message}`);
    }
    // A bare wiki path reads from the workspace root, not the note's folder the writer may mean.
    if (pathWarnings.length > 0) console.log("  paths:");
    for (const warning of pathWarnings) console.log(`    L${warning.line}: ${warning.message}`);
  }
  return results.every(
    (result) => result.verdict === "ok" || result.verdict === "vega",
  ) && (controls?.errors.length ?? 0) === 0
    ? 0
    : 1;
}

if (import.meta.main) process.exit(await main(process.argv.slice(2)));
