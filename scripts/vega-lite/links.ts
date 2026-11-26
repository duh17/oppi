/**
 * The link check of `check-view.ts`: which blocks of one document share each selection param, and
 * whether they will link in the app. A param name is document-wide, so blocks link when they use
 * the same name over the same field (view grammar §3):
 *
 * - two ```vega-lite blocks that define one name with a different type (point, interval) or other
 *   fields (for an `encodings: ["x"]` scrub, the x field) do not link: an error naming both;
 * - a block that defines or reads a param, or a ```csv / ```geojson that joins it with `select=`,
 *   whose rows lack the selection's field never reacts: a warning ("won't follow 'scrub': no
 *   column 'km'"). Chart rows are the data's columns after the transforms resolved here (calculate,
 *   fold, aggregate, joinaggregate, window, timeUnit, bin, regression, loess); after any other
 *   transform, the source columns. A csv table's are its header; a map's, its features'
 *   `properties` and `coordinateProperties` keys. A chart needs every field of a point; a table
 *   or map reacts to the fields it has, so it needs one of them.
 * - every group prints as one line: "scrub (km): Pace, HR, geojson L13, laps.csv".
 */

type Json = unknown;
type JsonObject = Record<string, unknown>;

const isObject = (value: Json): value is JsonObject =>
  typeof value === "object" && value !== null && !Array.isArray(value);
const list = (value: Json): Json[] => (Array.isArray(value) ? value : []);
const strings = (value: Json): string[] =>
  (typeof value === "string" ? [value] : list(value)).filter(
    (item): item is string => typeof item === "string",
  );

/** One fenced block as `check-view.ts` reads it. */
export interface LinkBlock {
  lang: string;
  body: string;
  line: number;
  attributes: Map<string, string>;
}

export interface LinkGroup {
  param: string;
  fields: string[];
  /** Each block that defines, reads or joins the param, by name, in document order. */
  members: string[];
}

export interface LinkIssue {
  line: number;
  severity: "error" | "warning";
  message: string;
}

interface Definition {
  type: string;
  fields: string[];
}

/** What one block brings to the link check. */
interface Member {
  line: number;
  name: string;
  /** Params the block defines, with their resolved shape (vega-lite only). */
  defines: Map<string, Definition>;
  /** Params it reads or joins. */
  uses: Set<string>;
  /** Its rows' columns; undefined when they cannot be read. */
  columns: Set<string> | undefined;
  /** A chart needs every field of a selection; a table or a map, one. */
  needsEvery: boolean;
}

/** The fields a point selection projects onto when it names neither fields nor encodings (the app's `projected`). */
const DEFAULT_CHANNELS = ["x", "y", "color", "xOffset", "yOffset"];

/** A data file's or inline rows' columns, before any transform. */
function sourceColumns(
  data: Json,
  named: (name: string) => string | undefined,
  readFile: (url: string) => string | undefined,
): Set<string> | undefined {
  if (!isObject(data)) return undefined;
  if (Array.isArray(data.values)) {
    const keys = new Set<string>();
    for (const row of data.values)
      if (isObject(row)) for (const key of Object.keys(row)) keys.add(key);
    return keys;
  }
  if (typeof data.name === "string") {
    const text = named(data.name);
    return text === undefined ? undefined : headerColumns(text, "csv");
  }
  if (typeof data.url === "string") {
    const text = readFile(data.url);
    if (text === undefined) return undefined;
    const type =
      isObject(data.format) && typeof data.format.type === "string"
        ? data.format.type
        : undefined;
    if (
      type === "json" ||
      (!type && data.url.toLowerCase().endsWith(".json"))
    ) {
      try {
        const rows = JSON.parse(text) as Json;
        const keys = new Set<string>();
        for (const row of list(rows).slice(0, 50))
          if (isObject(row)) for (const key of Object.keys(row)) keys.add(key);
        return keys;
      } catch {
        return undefined;
      }
    }
    return headerColumns(
      text,
      type === "tsv" || data.url.toLowerCase().endsWith(".tsv") ? "tsv" : "csv",
    );
  }
  return undefined;
}

/** The header row of CSV or TSV text. */
export function headerColumns(text: string, lang: string): Set<string> {
  const header =
    text
      .replace(/^\uFEFF/, "")
      .split(/\r?\n/)
      .find((line) => line.trim()) ?? "";
  return new Set(
    header
      .split(lang === "tsv" ? "\t" : ",")
      .map((cell) => cell.trim().replace(/^"(.*)"$/, "$1")),
  );
}

/** The columns after `transforms`; a transform this check does not model leaves the source columns. */
function transformed(source: Set<string>, transforms: Json[]): Set<string> {
  let columns = new Set(source);
  for (const transform of transforms) {
    if (!isObject(transform)) continue;
    const as = (value: Json): string[] => strings(value);
    const ops = (key: string): string[] =>
      list(transform[key]).flatMap((op) => (isObject(op) ? as(op.as) : []));
    if ("filter" in transform) continue;
    if ("calculate" in transform || "timeUnit" in transform) {
      for (const name of as(transform.as)) columns.add(name);
    } else if ("fold" in transform) {
      for (const name of transform.as === undefined
        ? ["key", "value"]
        : as(transform.as))
        columns.add(name);
    } else if ("bin" in transform) {
      const names = as(transform.as);
      for (const name of names) columns.add(name);
      if (names.length === 1) columns.add(`${names[0]}_end`);
    } else if ("aggregate" in transform) {
      columns = new Set([...strings(transform.groupby), ...ops("aggregate")]);
    } else if ("joinaggregate" in transform || "window" in transform) {
      for (const name of [...ops("joinaggregate"), ...ops("window")])
        columns.add(name);
    } else if ("regression" in transform || "loess" in transform) {
      columns = new Set([
        ...strings(transform.groupby),
        ...strings(transform.on),
        ...strings(transform.regression ?? transform.loess),
      ]);
    } else {
      return new Set(source);
    }
  }
  return columns;
}

/** A ```vega-lite block's params, the params it reads, and its rows' columns over all its views. */
function vegaLiteMember(
  block: LinkBlock,
  named: (name: string) => string | undefined,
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
    defines: new Map(),
    uses: new Set(
      [...block.body.matchAll(/"param"\s*:\s*"([^"]+)"/g)].map(
        (match) => match[1] ?? "",
      ),
    ),
    columns: undefined,
    needsEvery: true,
  };
  const visit = (
    view: JsonObject,
    parentEncoding: JsonObject,
    parentColumns: Set<string> | undefined,
  ): void => {
    const source =
      view.data === undefined
        ? parentColumns
        : sourceColumns(view.data, named, readFile);
    const columns = source && transformed(source, list(view.transform));
    if (columns)
      member.columns = new Set([...(member.columns ?? []), ...columns]);
    const encoding = {
      ...parentEncoding,
      ...(isObject(view.encoding) ? view.encoding : {}),
    };
    const fieldOf = (channel: string): string | undefined => {
      const def = encoding[channel];
      return isObject(def) && typeof def.field === "string"
        ? def.field
        : undefined;
    };
    for (const param of list(view.params)) {
      if (
        !isObject(param) ||
        typeof param.name !== "string" ||
        param.select === undefined
      )
        continue;
      const select = isObject(param.select)
        ? param.select
        : { type: param.select };
      const own = strings(select.fields);
      const channels = strings(select.encodings);
      const fields =
        own.length > 0
          ? own
          : (channels.length > 0 ? channels : DEFAULT_CHANNELS).flatMap(
              (channel) => fieldOf(channel) ?? [],
            );
      member.defines.set(param.name, {
        type: String(select.type),
        fields: [...new Set(fields)],
      });
      member.uses.add(param.name);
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

/** A ```csv or ```geojson block that joins params with `select=`. */
function joinedMember(
  block: LinkBlock,
  readFile: (url: string) => string | undefined,
): Member | undefined {
  const select = block.attributes.get("select");
  if (!select) return undefined;
  const src = block.attributes.get("src");
  let columns: Set<string> | undefined;
  let name: string;
  if (block.lang === "geojson") {
    name = `geojson L${block.line}`;
    try {
      columns = new Set();
      const visit = (node: Json): void => {
        if (!isObject(node)) return;
        for (const feature of list(node.features)) visit(feature);
        if (node.type !== "Feature" || !isObject(node.properties)) return;
        for (const [key, value] of Object.entries(node.properties)) {
          if (key === "coordinateProperties" && isObject(value))
            for (const field of Object.keys(value)) columns?.add(field);
          else columns?.add(key);
        }
      };
      visit(JSON.parse(block.body) as Json);
    } catch {
      columns = undefined;
    }
  } else {
    name = src ? (src.split("/").pop() ?? src) : `${block.lang} L${block.line}`;
    const text = src ? readFile(src) : block.body;
    columns = text === undefined ? undefined : headerColumns(text, block.lang);
  }
  return {
    line: block.line,
    name,
    defines: new Map(),
    uses: new Set(select.split(",").filter(Boolean)),
    columns,
    needsEvery: false,
  };
}

const describe = (definition: Definition): string =>
  `${definition.type === "interval" ? "an" : "a"} ${definition.type} on ${definition.fields.length > 0 ? definition.fields.join(", ") : "no field"}`;

/**
 * The document's link groups and what keeps blocks from linking. `blocks` are the closed
 * top-level fences; `named` reads a ```csv id=NAME fence's text; `readFile` a data file's text
 * by the path the block wrote (undefined when it is not there).
 */
export function analyzeLinks(
  blocks: LinkBlock[],
  named: (name: string) => string | undefined,
  readFile: (url: string) => string | undefined,
  linkedLanguages: string[],
): { groups: LinkGroup[]; issues: LinkIssue[] } {
  const members = blocks.flatMap((block) => {
    if (["vega-lite", "vegalite", "vl"].includes(block.lang))
      return vegaLiteMember(block, named, readFile) ?? [];
    if (linkedLanguages.includes(block.lang))
      return joinedMember(block, readFile) ?? [];
    return [];
  });
  const issues: LinkIssue[] = [];
  const groups: LinkGroup[] = [];
  const names = [...new Set(members.flatMap((member) => [...member.uses]))];
  for (const param of names) {
    const definers = members.filter((member) => member.defines.has(param));
    const first = definers[0];
    // A name no block defines is reported elsewhere (unknown param, undefined select=).
    if (!first) continue;
    const shape = first.defines.get(param) as Definition;
    for (const other of definers.slice(1)) {
      const theirs = other.defines.get(param) as Definition;
      const same =
        theirs.type === shape.type &&
        theirs.fields.length === shape.fields.length &&
        theirs.fields.every((field) => shape.fields.includes(field));
      if (!same)
        issues.push({
          line: other.line,
          severity: "error",
          message: `param '${param}' is ${describe(theirs)} in ${other.name} (L${other.line}) but ${describe(shape)} in ${first.name} (L${first.line}): same name, different shape, so they won't link`,
        });
    }
    const users = members.filter((member) => member.uses.has(param));
    for (const member of users) {
      if (!member.columns || shape.fields.length === 0) continue;
      const missing = shape.fields.filter(
        (field) => !member.columns?.has(field),
      );
      const dead = member.needsEvery
        ? missing.length > 0
        : missing.length === shape.fields.length;
      if (dead)
        issues.push({
          line: member.line,
          severity: "warning",
          message: `won't follow '${param}': no column '${missing[0]}'`,
        });
    }
    groups.push({
      param,
      fields: shape.fields,
      members: users.map((member) => member.name),
    });
  }
  return { groups, issues };
}
