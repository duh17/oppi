/**
 * The link report of `check-view.ts`. Blocks of one document link through shared column names,
 * with no syntax (view grammar §3, the app's `VegaLiteLinking.swift`):
 *
 * - a chart scrub shares its x field, and a chart tap its category fields (a nominal, ordinal or
 *   binned x or y, a colour series, a `detail`); a table row or map feature tap shares the fields
 *   the charts use as categories and any id-like column (`id`, `*_id`, `lap`, `week`, `date`);
 * - every block with a column of that name follows.
 *
 * So the link keys are the charts' x and category fields plus the id-like columns, and each key
 * prints as one group: `date: "Fitness", "HRV", laps.csv`. A key that one block holds as numbers
 * (dates count: the app compares them as numbers) and another as text never matches: a warning on
 * the later block. Kinds come from the rows (the first 50), as the app's `VegaLiteLinkedRows.kind`
 * infers them; a chart whose data cannot be read takes them from the encoding.
 */

type Json = unknown;
type JsonObject = Record<string, unknown>;
type Kind = "number" | "text";
/** A block's columns, each with its kind; undefined when its rows give none. */
type Columns = Map<string, Kind | undefined>;

const isObject = (value: Json): value is JsonObject =>
  typeof value === "object" && value !== null && !Array.isArray(value);
const list = (value: Json): Json[] => (Array.isArray(value) ? value : []);
const strings = (value: Json): string[] =>
  (typeof value === "string" ? [value] : list(value)).filter(
    (item): item is string => typeof item === "string",
  );

/** One fenced block, or an embedded file's text, as `check-view.ts` reads it. */
export interface LinkBlock {
  lang: string;
  body: string;
  line: number;
  /** How the report names the block: an embedded file's name. */
  name?: string;
  /** An embedded table or map (`![[laps.csv]]`), which always takes part. */
  embedded?: boolean;
}

export interface LinkGroup {
  column: string;
  /** Each block with that column, by name, in document order. */
  members: string[];
}

export interface LinkReport {
  groups: LinkGroup[];
  /** The lines of the csv, tsv and map blocks (fences and embeds) that take part. */
  linked: number[];
  warnings: { line: number; message: string }[];
}

/** Columns any block's row or feature tap shares (the app's `VegaLiteLinking.isIDLike`). */
export const isIdLike = (column: string): boolean =>
  /^(id|.+_id|lap|week|date)$/i.test(column);

const kindOf = (value: Json): Kind | undefined => {
  if (value === null || value === undefined || value === "") return undefined;
  if (typeof value === "number") return "number";
  const text = String(value).trim();
  if (text !== "" && Number.isFinite(Number(text))) return "number";
  // The app's date parser reads ISO and slashed dates only.
  return /^\d{4}-\d{1,2}-\d{1,2}([T ]|$)|^\d{1,2}\/\d{1,2}\/\d{2,4}/.test(text)
    ? "number"
    : "text";
};

/** Each column's kind over `rows`: number when every value is one (or a date), else text. */
function columnsOf(rows: JsonObject[]): Columns {
  const columns: Columns = new Map();
  for (const row of rows.slice(0, 50))
    for (const [key, value] of Object.entries(row)) {
      const kind = kindOf(value);
      const known = columns.get(key);
      columns.set(key, known === "text" || kind === undefined ? known : kind);
    }
  return columns;
}

/** CSV or TSV text as rows by header. */
function delimitedRows(text: string, lang: string): JsonObject[] {
  const lines = text
    .replace(/^\uFEFF/, "")
    .split(/\r?\n/)
    .filter((line) => line.trim());
  const split = (line: string): string[] =>
    line
      .split(lang === "tsv" ? "\t" : ",")
      .map((cell) => cell.trim().replace(/^"(.*)"$/, "$1"));
  const header = split(lines[0] ?? "");
  return lines.slice(1, 51).map((line) => {
    const cells = split(line);
    return Object.fromEntries(
      header.map((name, index) => [name, cells[index]]),
    );
  });
}

/** A data source's columns, before any transform; undefined when it cannot be read. */
function sourceColumns(
  data: Json,
  readFile: (url: string) => string | undefined,
): Columns | undefined {
  if (!isObject(data)) return undefined;
  if (Array.isArray(data.values))
    return columnsOf(data.values.filter(isObject));
  const text = typeof data.url === "string" ? readFile(data.url) : undefined;
  if (text === undefined) return undefined;
  const url = typeof data.url === "string" ? data.url.toLowerCase() : "";
  const type = isObject(data.format) ? data.format.type : undefined;
  if (type === "json" || (!type && url.endsWith(".json"))) {
    try {
      return columnsOf(list(JSON.parse(text) as Json).filter(isObject));
    } catch {
      return undefined;
    }
  }
  return columnsOf(
    delimitedRows(text, type === "tsv" || url.endsWith(".tsv") ? "tsv" : "csv"),
  );
}

/** The columns after `transforms`; a transform this check does not model leaves the source columns. */
function transformed(source: Columns, transforms: Json[]): Columns {
  let columns: Columns = new Map(source);
  for (const transform of transforms) {
    if (!isObject(transform) || "filter" in transform) continue;
    const ops = (key: string): string[] =>
      list(transform[key]).flatMap((op) =>
        isObject(op) ? strings(op.as) : [],
      );
    const add = (names: string[], kind?: Kind): void => {
      for (const name of names) columns.set(name, kind);
    };
    const keep = (names: string[]): Columns =>
      new Map(names.map((name) => [name, columns.get(name)]));
    if ("calculate" in transform) add(strings(transform.as));
    else if ("timeUnit" in transform) add(strings(transform.as), "number");
    else if ("fold" in transform)
      add(
        transform.as === undefined ? ["key", "value"] : strings(transform.as),
      );
    else if ("bin" in transform) {
      const names = strings(transform.as);
      add(
        names.length === 1 ? [names[0] ?? "", `${names[0]}_end`] : names,
        "number",
      );
    } else if ("aggregate" in transform) {
      columns = keep(strings(transform.groupby));
      add(ops("aggregate"), "number");
    } else if ("joinaggregate" in transform || "window" in transform)
      add([...ops("joinaggregate"), ...ops("window")], "number");
    else if ("regression" in transform || "loess" in transform) {
      columns = keep(strings(transform.groupby));
      add(
        [
          ...strings(transform.on),
          ...strings(transform.regression ?? transform.loess),
        ],
        "number",
      );
    } else return new Map(source);
  }
  return columns;
}

/** What one block brings: its name, its columns, and (a chart) the keys it shares. */
interface Member {
  line: number;
  name: string;
  columns: Columns;
  /** A chart's encoded fields: a table sharing one of them draws as a table. */
  encoded: Set<string>;
  keys: Set<string>;
}

const CATEGORY_CHANNELS = ["color", "fill", "stroke", "detail"];

/** A ```vega-lite block: its rows' columns over all its views, and its x and category fields. */
function chartMember(
  block: LinkBlock,
  readFile: (url: string) => string | undefined,
): Member | undefined {
  let spec: Json;
  try {
    spec = JSON.parse(block.body) as Json;
  } catch {
    return undefined;
  }
  if (!isObject(spec)) return undefined;
  const title = isObject(spec.title) ? spec.title.text : spec.title;
  const member: Member = {
    line: block.line,
    name:
      typeof title === "string" && title.trim()
        ? `"${title}"`
        : `vega-lite L${block.line}`,
    columns: new Map(),
    encoded: new Set(),
    keys: new Set(),
  };
  const visit = (
    view: JsonObject,
    parentEncoding: JsonObject,
    parent: Columns | undefined,
  ): void => {
    const source =
      view.data === undefined
        ? parent
        : sourceColumns(view.data, readFile);
    const columns = source && transformed(source, list(view.transform));
    for (const [name, kind] of columns ?? []) member.columns.set(name, kind);
    const encoding = {
      ...parentEncoding,
      ...(isObject(view.encoding) ? view.encoding : {}),
    };
    for (const [channel, value] of Object.entries(encoding))
      for (const def of Array.isArray(value) ? value : [value]) {
        if (!isObject(def) || typeof def.field !== "string") continue;
        member.encoded.add(def.field);
        const kind =
          def.type === "quantitative" || def.type === "temporal"
            ? "number"
            : undefined;
        if (
          !member.columns.has(def.field) ||
          member.columns.get(def.field) === undefined
        )
          member.columns.set(def.field, columns?.get(def.field) ?? kind);
        const category =
          def.type === "nominal" ||
          def.type === "ordinal" ||
          (def.bin !== undefined && def.bin !== false);
        if (
          channel === "x" ||
          (category &&
            (channel === "y" || CATEGORY_CHANNELS.includes(channel))) ||
          channel === "detail"
        )
          member.keys.add(def.field);
      }
    for (const layer of list(view.layer))
      if (isObject(layer)) visit(layer, encoding, columns);
    for (const key of ["concat", "hconcat", "vconcat"])
      for (const child of list(view[key]))
        if (isObject(child)) visit(child, {}, columns);
    if (isObject(view.spec)) visit(view.spec, {}, columns);
  };
  visit(spec, {}, undefined);
  return member;
}

/** A csv or tsv table's header, or a map's `properties` and `coordinateProperties`. */
function dataMember(block: LinkBlock): Member {
  const name = block.name ?? `${block.lang} L${block.line}`;
  if (block.lang === "geojson" || block.lang === "topojson") {
    const rows: JsonObject[] = [];
    const visit = (node: Json): void => {
      if (!isObject(node)) return;
      for (const feature of list(node.features)) visit(feature);
      if (node.type !== "Feature" || !isObject(node.properties)) return;
      const { coordinateProperties: vertices, ...properties } = node.properties;
      rows.push(properties);
      if (isObject(vertices))
        for (const [field, values] of Object.entries(vertices))
          rows.push(
            ...list(values)
              .slice(0, 50)
              .map((value) => ({ [field]: value })),
          );
    };
    try {
      visit(JSON.parse(block.body) as Json);
    } catch {
      // A map that is not JSON shows as its card; it links nothing.
    }
    return { line: block.line, name, columns: columnsOf(rows), encoded: new Set(), keys: new Set() };
  }
  return {
    line: block.line,
    name,
    columns: columnsOf(delimitedRows(block.body, block.lang)),
    encoded: new Set(),
    keys: new Set(),
  };
}

/**
 * The document's link groups. `blocks` are the closed top-level fences and the embedded tables and
 * maps (`embedded`, with their files' text); `readFile` reads a chart's data file by the path its
 * `data.url` wrote (undefined when it is not there). An embedded table or map always takes part, a
 * map fence too, and a csv or tsv fence when a chart encodes one of its columns, as the app draws
 * it as a table then.
 */
export function analyzeLinks(
  blocks: LinkBlock[],
  readFile: (url: string) => string | undefined,
  linkedLanguages: string[],
): LinkReport {
  const charts = blocks.flatMap((block) =>
    ["vega-lite", "vegalite", "vl"].includes(block.lang)
      ? (chartMember(block, readFile) ?? [])
      : [],
  );
  const encoded = new Set(charts.flatMap((chart) => [...chart.encoded]));
  const data = blocks.flatMap((block) => {
    if (!linkedLanguages.includes(block.lang)) return [];
    const member = dataMember(block);
    const isTable = block.lang === "csv" || block.lang === "tsv";
    if (
      isTable &&
      !block.embedded &&
      ![...member.columns.keys()].some((column) => encoded.has(column))
    )
      return [];
    return [member];
  });
  const members = [...charts, ...data].sort((a, b) => a.line - b.line);
  const categories = new Set(charts.flatMap((chart) => [...chart.keys]));
  const keys = new Set([
    ...categories,
    ...members.flatMap((member) => [...member.columns.keys()].filter(isIdLike)),
  ]);
  const groups: LinkGroup[] = [];
  const warnings: LinkReport["warnings"] = [];
  for (const column of [...keys].sort()) {
    const having = members.filter((member) => member.columns.has(column));
    if (having.length < 2) continue;
    groups.push({ column, members: having.map((member) => member.name) });
    const first = having.find(
      (member) => member.columns.get(column) !== undefined,
    );
    const kind = first?.columns.get(column);
    for (const member of having) {
      const theirs = member.columns.get(column);
      if (first && theirs && theirs !== kind)
        warnings.push({
          line: member.line,
          message: `'${column}' is ${theirs} here but ${kind} in ${first.name} (L${first.line}): its values never match`,
        });
    }
  }
  return { groups, linked: data.map((member) => member.line), warnings };
}
