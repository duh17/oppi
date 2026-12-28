/**
 * A live document's controls for `check-view.ts`: the `controls` map in a note's YAML front
 * matter, read and checked by the rules the app keeps (`LiveDocumentFrontMatter` in
 * `clients/apple/OppiCore/Charts/LiveDocuments/`, `protocol/live-documents.json`). A control is a
 * default parameter: its value travels with every `datasource:` read of the document as
 * `default.<name>`, and a block's own `?name=value` wins. The checker asks the server with each
 * control's default, so a document is checked as it opens.
 *
 * The app reads the front matter with its tree-sitter YAML grammar and takes only a stated part
 * of YAML for `controls` (the data sources guide linked from `docs/oppi-server.md`, "In a document"); this reader takes the
 * same part from the text, so it refuses what the app refuses and keeps every value as written
 * (`1.0` stays `1.0`). The `yaml` package only says whether the block is YAML at all, as the
 * app's parse does. `protocol/live-documents.json` holds the cases both are tested against
 * (`document.frontMatter.cases`).
 */
import { parse as parseYaml } from "yaml";

import { isRecord } from "../shared/json-shape.js";
import type { SourceDescription } from "../types.js";
import { loadLiveDocuments, readSourcePath } from "./sources.js";

/** One control as the document writes it. */
export interface Control {
  name: string;
  type: "range" | "period" | "pick";
  /** What the document opens at; undefined sends nothing. */
  default?: string;
  options: string[];
  /** A picker whose options are a source's rows. */
  from?: string;
  value?: string;
  title?: string;
  /** A picker's choice that sends nothing, by its label. */
  all?: string;
}

/** What a document's front matter says about its controls. */
export interface ControlsReport {
  /** The line of the front matter's `controls`, for the report. */
  line: number;
  controls: Control[];
  /** A control the app leaves out, and why: the document is then not what its author meant. */
  errors: string[];
  warnings: string[];
}

const document = loadLiveDocuments().document;
const grammar = document.controls;
const paramName = new RegExp(grammar.namePattern);
const duration = new RegExp(grammar.durationPattern);

/**
 * The lines between a first line of `---` and the next line of `---` or `...` (spaces, tabs and
 * a carriage return trimmed), each without its carriage return.
 */
function frontMatter(text: string): string[] | undefined {
  const lines = text.split("\n");
  const marker = (line: string): string => line.replace(/^[ \t\r]+|[ \t\r]+$/g, "");
  if (marker(lines[0] ?? "") !== "---") return undefined;
  const end = lines.findIndex((line, index) => index > 0 && ["---", "..."].includes(marker(line)));
  return end === -1 ? undefined : lines.slice(1, end).map((line) => line.replace(/\r$/, ""));
}

// ---------------------------------------------------------------------------------------------
// The YAML a live document reads
// ---------------------------------------------------------------------------------------------

/** A control's field: text, or a list of text. */
type Field = { text: string } | { list: string[] };
/** What stands after a control's name: its fields, or something that is not a mapping. */
type Entry = { name: string; fields?: [key: string, value: Field][] };

/** The controls are written outside the YAML a live document reads. */
class Outside extends Error {
  constructor(
    readonly line: number,
    words: string,
  ) {
    super(words);
  }
}

/** Characters a plain (unquoted) value never holds: YAML's indicators, so none is ever guessed at. */
const INDICATORS = new Set(":#,[]{}&*!|>'\"%@`");
const isControl = (char: string): boolean =>
  char < " " || (char >= "\u007f" && char <= "\u009f") || "\u2028\u2029\ufeff".includes(char);

const ESCAPES: Record<string, string> = {
  "0": "\0",
  a: "\u0007",
  b: "\b",
  t: "\t",
  n: "\n",
  v: "\u000b",
  f: "\f",
  r: "\r",
  e: "\u001b",
  " ": " ",
  '"': '"',
  "/": "/",
  "\\": "\\",
  N: "\u0085",
  _: "\u00a0",
  L: "\u2028",
  P: "\u2029",
};
const ESCAPED_DIGITS: Record<string, number> = { x: 2, u: 4, U: 8 };

/** The text of a double-quoted value between its quotes, or undefined for an escape YAML has not. */
export function unescapeDoubleQuoted(inner: string): string | undefined {
  let out = "";
  for (let i = 0; i < inner.length; i += 1) {
    const char = inner.charAt(i);
    if (char !== "\\") {
      out += char;
      continue;
    }
    const escape = inner[(i += 1)];
    if (escape === undefined) return undefined;
    const digits = ESCAPED_DIGITS[escape];
    if (digits === undefined) {
      const plain = ESCAPES[escape];
      if (plain === undefined) return undefined;
      out += plain;
      continue;
    }
    const hex = inner.slice(i + 1, i + 1 + digits);
    if (hex.length !== digits || !/^[0-9a-fA-F]+$/.test(hex)) return undefined;
    const code = Number.parseInt(hex, 16);
    if (code > 0x10ffff || (code >= 0xd800 && code <= 0xdfff)) return undefined;
    out += String.fromCodePoint(code);
    i += digits;
  }
  return out;
}

/** One line of the controls, read left to right. */
class Line {
  private at: number;
  constructor(
    private readonly text: string,
    private readonly line: number,
    indent: number,
  ) {
    this.at = indent;
  }

  fail(words: string): never {
    throw new Outside(this.line, words);
  }

  private spaces(): void {
    while (this.text[this.at] === " ") this.at += 1;
  }

  /** Whether a list item's dash starts here. */
  get startsItem(): boolean {
    return this.text[this.at] === "-" && [" ", undefined].includes(this.text[this.at + 1]);
  }

  item(): string {
    this.at += 1;
    this.spaces();
    const text = this.scalar();
    this.end();
    return text;
  }

  /** Nothing more on the line but a comment. */
  get isDone(): boolean {
    this.spaces();
    const char = this.text[this.at];
    return char === undefined || (char === "#" && this.text[this.at - 1] === " ");
  }

  end(): void {
    if (!this.isDone) this.fail("more follows a value on its line");
  }

  /** A key and its colon; a quoted key, or one that is itself a mapping, is not read. */
  key(): string {
    const key = this.plain();
    this.spaces();
    if (this.text[this.at] !== ":") this.fail("a key needs a colon");
    this.at += 1;
    if (![" ", undefined].includes(this.text[this.at])) this.fail("a space follows a key's colon");
    return key;
  }

  private plain(): string {
    const start = this.at;
    const first = this.text[start];
    if (
      first === undefined ||
      first === " " ||
      first === "?" ||
      INDICATORS.has(first) ||
      this.startsItem
    )
      this.fail("plain or quoted text is expected");
    while (this.at < this.text.length) {
      const char = this.text.charAt(this.at);
      if (isControl(char)) this.fail("a control character");
      if (INDICATORS.has(char)) break;
      this.at += 1;
    }
    const stop = this.text[this.at];
    const structural =
      stop === undefined ||
      ":,[]{}".includes(stop) ||
      (stop === "#" && this.text[this.at - 1] === " ");
    if (!structural) this.fail(`quote a value that holds ${stop}`);
    return this.text.slice(start, this.at).trimEnd();
  }

  private quoted(quote: string): string {
    let end = this.at + 1;
    for (;;) {
      const char = this.text[end];
      if (char === undefined) this.fail("a quoted value closes on its line");
      // An escaped character, and a doubled single quote, are the value's own.
      if (quote === '"' && char === "\\") end += 2;
      else if (char !== quote) end += 1;
      else if (quote === "'" && this.text[end + 1] === "'") end += 2;
      else break;
    }
    const inner = this.text.slice(this.at + 1, end);
    this.at = end + 1;
    if (quote === "'") return inner.replaceAll("''", "'");
    return unescapeDoubleQuoted(inner) ?? this.fail("an escape YAML does not have");
  }

  private scalar(): string {
    const char = this.text[this.at];
    return char === '"' || char === "'" ? this.quoted(char) : this.plain();
  }

  private list(): string[] {
    const items: string[] = [];
    this.at += 1;
    for (;;) {
      this.spaces();
      if (this.text[this.at] === "]") break;
      if (this.text[this.at] === undefined) this.fail("a list closes on its line");
      items.push(this.scalar());
      this.spaces();
      if (this.text[this.at] === ",") this.at += 1;
      else if (this.text[this.at] !== "]") this.fail("a list closes on its line");
    }
    this.at += 1;
    return items;
  }

  /** Text, or a `[list, of, text]`. */
  field(): Field {
    this.spaces();
    return this.text[this.at] === "[" ? { list: this.list() } : { text: this.scalar() };
  }

  /** What stands after a control's colon on its line: `{its: fields}`, or text or a list. */
  inline(): Entry["fields"] {
    this.spaces();
    if (this.text[this.at] !== "{") {
      this.field();
      this.end();
      return undefined;
    }
    const fields: NonNullable<Entry["fields"]> = [];
    this.at += 1;
    for (;;) {
      this.spaces();
      if (this.text[this.at] === "}") break;
      if (this.text[this.at] === undefined) this.fail("a mapping closes on its line");
      const key = this.key();
      fields.push([key, this.field()]);
      this.spaces();
      if (this.text[this.at] === ",") this.at += 1;
      else if (this.text[this.at] !== "}") this.fail("a mapping closes on its line");
    }
    this.at += 1;
    this.end();
    return fields;
  }
}

/**
 * Where the `controls` key's entries are: the lines under it, up to the next key of the document.
 * Undefined when no line starts with the key, or more than one does.
 */
function controlsLines(
  yaml: readonly string[],
): { key: number; rest: string; end: number } | undefined {
  const isKey = (line: string): boolean => /^controls *:(?:[ \t]|$)/.test(line);
  const key = yaml.findIndex(isKey);
  if (key === -1 || yaml.filter(isKey).length > 1) return undefined;
  let end = key + 1;
  const at = (index: number): string => yaml[index] ?? "";
  while (end < yaml.length && (at(end).startsWith(" ") || isSkipped(at(end)))) end += 1;
  return { key, rest: at(key).slice(at(key).indexOf(":") + 1), end };
}

/** A blank line or a comment's. */
const isSkipped = (line: string): boolean => /^[ \t]*(?:#.*)?$/.test(line);

/**
 * Each control under `controls`, in order, as its name and fields. Throws `Outside` for anything
 * but: one control per entry, as `{key: value}` on one line or as indented `key: value` lines;
 * values plain or quoted text on one line, or a list of them, `[a, b]` or `- a` lines.
 * `first` is the document line of `yaml[0]`.
 */
function readEntries(yaml: readonly string[], from: number, to: number, first: number): Entry[] {
  const entries: Entry[] = [];
  let indent: number | undefined;
  let block:
    | {
        fields: NonNullable<Entry["fields"]>;
        indent?: number;
        list?: { items: string[]; indent?: number };
      }
    | undefined;
  const closeList = (line: number): void => {
    if (block?.list && block.list.items.length === 0) throw new Outside(line, "a key has no value");
    if (block) block.list = undefined;
  };
  for (let index = from; index < to; index += 1) {
    const text = yaml[index] ?? "";
    const number = first + index;
    if (text.includes("\t")) throw new Outside(number, "a tab");
    if (isSkipped(text)) continue;
    const spaces = text.length - text.trimStart().length;
    indent ??= spaces;
    // Typed, so `line.fail` (`never`) narrows `block` below.
    const line: Line = new Line(text, number, spaces);
    if (spaces === indent) {
      closeList(number);
      const name = line.key();
      if (line.isDone) {
        block = { fields: [] };
        entries.push({ name, fields: block.fields });
      } else {
        block = undefined;
        entries.push({ name, fields: line.inline() });
      }
      continue;
    }
    if (spaces < indent || !block) line.fail("a line that belongs to no control");
    block.indent ??= spaces;
    const list = block.list;
    if (list && line.startsItem && spaces === (list.indent ??= spaces) && spaces >= block.indent) {
      list.items.push(line.item());
      continue;
    }
    if (spaces !== block.indent) line.fail("a line that belongs to no key");
    closeList(number);
    const key = line.key();
    if (line.isDone) {
      block.list = { items: [] };
      block.fields.push([key, { list: block.list.items }]);
    } else {
      block.fields.push([key, line.field()]);
      line.end();
    }
  }
  closeList(first + to);
  // A control with nothing under it has no fields to be a mapping of.
  for (const entry of entries) if (entry.fields?.length === 0) entry.fields = undefined;
  return entries;
}

// ---------------------------------------------------------------------------------------------
// The rules
// ---------------------------------------------------------------------------------------------

/** The document's controls, or undefined when its front matter declares none. */
export function readControls(text: string): ControlsReport | undefined {
  const yaml = frontMatter(text);
  if (yaml === undefined) return undefined;
  const raw = text
    .split("\n")
    .slice(1, yaml.length + 1)
    .map((line) => `${line}\n`)
    .join("");
  // A carriage return alone ends a line in YAML and in no editor: not read.
  if (Buffer.byteLength(raw) > document.frontMatter.maxBytes || /\r(?!\n)/.test(raw))
    return undefined;
  let root: unknown;
  try {
    // A key written twice is YAML the app reads (the first wins); `readEntries` reports it.
    // Quiet: an unresolved `!tag` would print a YAMLWarning; only whether it parses matters here.
    root = parseYaml(raw, { uniqueKeys: false, logLevel: "error" });
  } catch {
    return undefined;
  }
  // One document whose root is a mapping written as lines, with a `controls` key of its own.
  if (typeof root !== "object" || root === null || Array.isArray(root)) return undefined;
  const leads = yaml.find((line) => !isSkipped(line)) ?? "";
  if (!/^[^ \t{[&!]/.test(leads)) return undefined;
  const found = controlsLines(yaml);
  if (!found || !Object.hasOwn(root, grammar.key)) return undefined;
  // The front matter starts on the document's second line.
  const first = 2;
  const report: ControlsReport = {
    line: first + found.key,
    controls: [],
    errors: [],
    warnings: [],
  };
  // What stands on the key's own line decides: a `{mapping}` there is a mapping the app does
  // not read, anything else is no mapping of controls, and nothing means the lines under it.
  const rest = found.rest.replace(/^[ \t]+|[ \t]+$/g, "");
  if (rest.startsWith("{")) {
    report.errors.push(document.frontMatter.problems.inline);
    return report;
  }
  if (rest !== "" && !rest.startsWith("#")) return undefined;
  const value = (root as Record<string, unknown>)[grammar.key];
  if (typeof value !== "object" || value === null || Array.isArray(value)) return undefined;
  // An alias stands for a mapping written elsewhere, which is not followed.
  const under = yaml.slice(found.key + 1, found.end).find((line) => !isSkipped(line)) ?? "";
  if (under.trimStart().startsWith("*")) return undefined;

  let entries: Entry[];
  try {
    if (yaml[found.key]?.includes("\t")) throw new Outside(report.line, "a tab");
    entries = readEntries(yaml, found.key + 1, found.end, first);
  } catch (error) {
    if (!(error instanceof Outside)) throw error;
    report.errors.push(document.frontMatter.problems.outside);
    report.warnings.push(`line ${error.line}: ${error.message}`);
    return report;
  }

  const names = new Set<string>();
  for (const { name, fields } of entries) {
    const problem = (words: string): void => void report.errors.push(`control "${name}": ${words}`);
    if (!paramName.test(name)) {
      problem("a control's name is a lowercase parameter name");
      continue;
    }
    if (names.has(name)) {
      problem(document.frontMatter.problems.twice);
      continue;
    }
    names.add(name);
    if (report.controls.length >= grammar.max) {
      problem(`a document has at most ${grammar.max} controls`);
      continue;
    }
    if (fields === undefined) {
      problem("write {type: range|period|pick, …}");
      continue;
    }
    const repeated = fields.find(
      ([key], index) => fields.findIndex(([other]) => other === key) !== index,
    );
    if (repeated) {
      problem(document.frontMatter.problems.keyTwice.replaceAll("{key}", repeated[0]));
      continue;
    }
    const field = (key: string): Field | undefined => fields.find(([name]) => name === key)?.[1];
    const scalar = (key: string): string | undefined => {
      const value = field(key);
      return value && "text" in value ? value.text : undefined;
    };
    const type = scalar("type");
    if (type !== "range" && type !== "period" && type !== "pick") {
      problem("its type is range, period or pick");
      continue;
    }
    const allowed: readonly string[] = grammar.types[type].keys;
    for (const [key] of fields)
      if (!allowed.includes(key))
        report.warnings.push(
          `control "${name}": "${key}" is not read (a ${type} takes ${allowed.join(", ")})`,
        );
    const written = field("options");
    const options = written && "list" in written ? written.list : [];
    const control: Control = { name, type, options };
    if (type === "pick") {
      const all = scalar("all");
      if (all !== undefined) control.all = all;
      const from = scalar("from");
      if (from !== undefined) {
        const path = readSourcePath(from);
        if ("problem" in path) {
          problem(`from ${path.problem}`);
          continue;
        }
        if (path.extension !== "csv") {
          problem("from must be a table (.csv)");
          continue;
        }
        control.from = from;
        control.value = scalar("value");
        control.title = scalar("title");
      } else if (options.length === 0) {
        problem("a pick needs options or from");
        continue;
      }
    } else {
      const special = type === "range" ? "all" : "auto";
      const bad = options.find((option) => option !== special && !duration.test(option));
      if (bad !== undefined) {
        problem(`option "${bad}" is not a duration (1h, 24h, 7d, 3mo)`);
        continue;
      }
      if (type === "period" && !options.includes("auto")) control.options = ["auto", ...options];
      if (control.options.length === 0) {
        problem("it has no options");
        continue;
      }
    }
    const opens = scalar("default");
    if (opens !== undefined && control.from === undefined && !control.options.includes(opens)) {
      problem(`its default "${opens}" is not one of its options`);
      continue;
    }
    // As the app opens it: the written default, else the first choice (`all` sends nothing).
    const firstChoice =
      control.all === undefined && control.from === undefined ? control.options[0] : undefined;
    control.default = opens ?? firstChoice;
    report.controls.push(control);
  }
  return report;
}

/** The values a document opens at: what every `datasource:` read of it sends as `default.<name>`. */
export function controlDefaults(report: ControlsReport | undefined): Record<string, string> {
  const defaults: Record<string, string> = {};
  for (const control of report?.controls ?? [])
    if (control.default !== undefined) defaults[control.name] = control.default;
  return defaults;
}

/**
 * What only the server's descriptions can say about the controls: a control no source of the
 * page takes feeds nothing, and a picker's `value` and `title` must be columns of its source.
 */
export function checkControlsAgainst(
  report: ControlsReport,
  /** The names of the sources the document reads (`metrics/series`). */
  read: readonly string[],
  catalog: readonly SourceDescription[],
  /** The name a `from` path reads, when it is one. */
  sourceName: (path: string) => string | undefined,
): void {
  const described = catalog.filter((source) => read.includes(source.name));
  for (const control of report.controls) {
    if (
      described.length > 0 &&
      !described.some((source) => {
        const properties = source.params.properties;
        return isRecord(properties) && control.name in properties;
      })
    )
      report.warnings.push(
        `control "${control.name}": no data source on this page takes "${control.name}"`,
      );
    if (control.from === undefined) continue;
    const from = catalog.find((source) => source.name === sourceName(control.from ?? ""));
    if (!from) continue;
    const columns = Object.keys(from.columns);
    for (const [key, column] of [
      ["value", control.value],
      ["title", control.title],
    ] as const)
      if (column !== undefined && !columns.includes(column))
        report.errors.push(
          `control "${control.name}": ${key} "${column}" is not a column of ${from.name} (${columns.join(", ")})`,
        );
  }
}
