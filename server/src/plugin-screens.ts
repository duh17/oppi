import { EXTENSION_UI_SURFACE_ICON_NAMES } from "./extension-surface-icons.js";
import type { ScreenPage, ScreenRow, ScreenRowKind } from "./types/screens.js";

/**
 * The page vocabulary views draw to (`types/screens.ts`), and its checks: `ROW_KINDS`, each kind's
 * check beside its text floor, and `screenPageToSend`, which the stream (`screens-stream.ts`) runs
 * on every value before an app sees it: it checks the page, adds the text floors newer kinds send
 * and budgets the page as sent. `screenPageText` is the page as text, for `oppi view show`. Views
 * themselves, and the object that serves them, are `plugin-views.ts`.
 */

/**
 * The vocabulary version this server draws to (`capabilities.screens.v`). A new row kind is
 * additive and keeps it: an app that predates the kind draws the row's `fallback` text and a
 * footnote to update the app. Only a change an older app would misdraw bumps it, which hides every entry from that app.
 */
export const SCREENS_VERSION = 1;

/** A page's budget, as sent: what `screenPageToSend` refuses, never repairs. */
export const SCREEN_PAGE_MAX_BYTES = 64 * 1024;
export const SCREEN_SECTION_MAX_ROWS = 200;
/** Page ids are paths of at most this many `/` segments: `list`, `server/<name>`. */
export const SCREEN_PAGE_MAX_DEPTH = 3;
const BAR_MAX_ITEMS = 2;

/** A page id the stream accepts: a path of at most `SCREEN_PAGE_MAX_DEPTH` non-empty segments. */
export function screenPageIdProblem(page: string): string | undefined {
  const segments = page.split("/");
  if (segments.length > SCREEN_PAGE_MAX_DEPTH) return "the page is too deep";
  if (segments.some((segment) => segment.length === 0 || segment.length > 128))
    return "the page id has an empty or long segment";
  return undefined;
}

/**
 * The page as the stream sends it: checked against the vocabulary (eight row kinds, their fields,
 * ids unique in the page), each row of a kind that `sendsFloor` and has no `fallback` given its
 * text floor, then budgeted as sent, floors and the author's fallbacks included. A page that
 * fails is refused whole with the reason, never repaired.
 */
export function screenPageToSend(
  value: unknown,
): { page: ScreenPage; problem?: undefined } | { problem: string } {
  const problem = checkScreenVocabulary(value);
  if (problem) return { problem };
  const page = value as unknown as ScreenPage;
  const sent: ScreenPage = {
    ...page,
    sections: page.sections.map((section) => ({
      ...section,
      rows: section.rows.map((row) =>
        row.fallback === undefined && ROW_KINDS[row.kind].sendsFloor
          ? { ...row, fallback: screenRowFloor(row) }
          : row,
      ),
    })),
  };
  const budget = budgetProblem(sent);
  return budget ? { problem: budget } : { page: sent };
}

function budgetProblem(value: unknown): string | undefined {
  const bytes = Buffer.byteLength(JSON.stringify(value));
  return bytes > SCREEN_PAGE_MAX_BYTES
    ? `the page is ${bytes} bytes; the budget is ${SCREEN_PAGE_MAX_BYTES}`
    : undefined;
}

function checkScreenVocabulary(value: unknown): string | undefined {
  if (!isObject(value)) return "the page is not an object";
  if (typeof value.title !== "string") return "the page has no title";
  if (value.fallback !== undefined && !isString(value.fallback))
    return "the page's fallback is not text";
  if (value.state !== undefined) {
    const state = value.state as Record<string, unknown>;
    if (!isObject(state) || !["loading", "empty", "failed"].includes(state.kind as string))
      return "the page state is not loading, empty or failed";
  }
  // Ids are unique per kind in the page: the app keys its list and its identifiers by them.
  const ids = new Map<string, Set<string>>();
  const unique = (id: unknown, what: string): string | undefined => {
    if (!isText(id)) return `a ${what} has no id`;
    const seen = ids.get(what) ?? new Set<string>();
    ids.set(what, seen);
    if (seen.has(id)) return `${what} id ${JSON.stringify(id)} is used twice`;
    seen.add(id);
    return undefined;
  };
  if (value.bar !== undefined) {
    if (!Array.isArray(value.bar) || value.bar.length > BAR_MAX_ITEMS)
      return `the bar holds at most ${BAR_MAX_ITEMS} items`;
    for (const item of value.bar) {
      if (!isObject(item) || !isText(item.title)) return "a bar item has no title";
      if (item.symbol !== undefined && !isIcon(item.symbol))
        return `bar symbol ${JSON.stringify(item.symbol)} is not allowed`;
      if (
        [item.action, item.push, item.present].filter((target) => target !== undefined).length !== 1
      )
        return "a bar item needs one of action, push or present";
      const problem = unique(item.id, "bar item");
      if (problem) return problem;
    }
  }
  if (value.search !== undefined) {
    const search = value.search as Record<string, unknown>;
    if (!isObject(search) || !isText(search.prompt)) return "search needs a prompt";
  }
  if (value.submit !== undefined) {
    const submit = value.submit as Record<string, unknown>;
    if (!isObject(submit) || !isText(submit.title) || !isText(submit.action))
      return "submit needs a title and an action";
    if (
      submit.requires !== undefined &&
      (!Array.isArray(submit.requires) || !submit.requires.every(isText))
    )
      return "submit's requires must list field ids";
  }
  if (!Array.isArray(value.sections)) return "the page has no sections";
  for (const section of value.sections) {
    if (!isObject(section)) return "a section is not an object";
    const problem = unique(section.id, "section");
    if (problem) return problem;
    if (!Array.isArray(section.rows)) return `section ${section.id as string} has no rows`;
    if (section.rows.length > SCREEN_SECTION_MAX_ROWS)
      return `section ${section.id as string} has ${section.rows.length} rows; the budget is ${SCREEN_SECTION_MAX_ROWS}`;
    if (section.namesHost !== undefined && !isBool(section.namesHost))
      return "a section's namesHost must be true or false";
    if (section.when !== undefined) {
      const when = section.when as Record<string, unknown>;
      if (!isObject(when) || !isText(when.field) || typeof when.is !== "string")
        return "a section's when needs a field and a value";
    }
    for (const row of section.rows) {
      const rowProblem = checkRow(row) ?? unique((row as { id?: unknown }).id, "row");
      if (rowProblem) return rowProblem;
    }
  }
  return undefined;
}

/** A row's fields, as a kind's check reads them before the row is known to be well formed. */
interface RowFields {
  need(field: string, test: (value: unknown) => boolean): string | undefined;
  optional(field: string, test: (value: unknown) => boolean): string | undefined;
  readonly row: Record<string, unknown>;
}

/**
 * One row kind of the vocabulary: its check, and its text floor beside it. The floor is the row
 * as plain text, for an app that does not know the kind and for `oppi view show`; it is clipped
 * to `SCREEN_ROW_FLOOR_MAX` characters. A new kind lands with both.
 */
interface RowKind<R extends ScreenRow> {
  check(fields: RowFields): string | undefined;
  floor(row: R): string;
  /**
   * The stream sends the computed floor with every row of this kind that has none. Only a kind
   * added after the text floor sets it: an app that reads `fallback` draws every kind before it.
   */
  readonly sendsFloor?: true;
}

type RowKinds = { readonly [K in ScreenRowKind]: RowKind<Extract<ScreenRow, { kind: K }>> };

/**
 * A computed text floor's bound, in characters, so a floor the stream sends keeps most of the
 * page budget for the rows themselves; the page is still budgeted as sent.
 */
export const SCREEN_ROW_FLOOR_MAX = 300;

// No kind below sets `sendsFloor`: these eight predate the text floor, so every app that reads a
// `fallback` already draws them, and their floors are computed only on demand (`screenPageText`).
const ROW_KINDS: RowKinds = {
  item: {
    check: ({ need, optional, row }) =>
      need("title", isText) ??
      optional("subtitle", isString) ??
      optional("symbol", isIcon) ??
      optional("push", isText) ??
      optional("url", isUrl) ??
      optional("file", isHostPath) ??
      ([row.push, row.url, row.file].filter((target) => target !== undefined).length > 1
        ? "an item opens one of push, url or file"
        : undefined) ??
      optional(
        "status",
        (status) =>
          isObject(status) &&
          isText(status.text) &&
          (status.symbol === undefined || isIcon(status.symbol)) &&
          (status.tone === undefined || isTone(status.tone)),
      ),
    // One line: the title, the subtitle's lines, the status's word.
    floor: (row) =>
      [row.title, ...(row.subtitle?.split("\n") ?? []), row.status?.text]
        .filter((part): part is string => Boolean(part?.trim()))
        .join(" · "),
  },
  value: {
    check: ({ need, optional }) =>
      need("label", isText) ?? need("value", isString) ?? optional("mono", isBool),
    floor: (row) => `${row.label}: ${row.value}`,
  },
  text: {
    check: ({ need, optional }) =>
      need("text", isString) ??
      optional("style", (style) => style === "body" || style === "footnote") ??
      optional("mono", isBool) ??
      optional("tone", isTone) ??
      optional("selectable", isBool),
    floor: (row) => row.text,
  },
  toggle: {
    check: ({ need, optional }) =>
      need("label", isText) ??
      need("value", isBool) ??
      optional("action", isText) ??
      optional("disabled", isBool),
    floor: (row) => `${row.label}: ${row.value ? "On" : "Off"}`,
  },
  choice: {
    check: ({ need, optional }) =>
      need("label", isText) ??
      need("value", isString) ??
      need(
        "options",
        (options) =>
          Array.isArray(options) &&
          options.length > 0 &&
          options.every(
            (option) =>
              isObject(option) &&
              isString(option.value) &&
              isText(option.title) &&
              (option.footer === undefined || isString(option.footer)),
          ),
      ) ??
      optional("action", isText) ??
      optional("disabled", isBool),
    // The chosen option by its title, as the app shows it.
    floor: (row) =>
      `${row.label}: ${row.options.find((option) => option.value === row.value)?.title ?? row.value}`,
  },
  button: {
    check: ({ need, optional, row }) =>
      need("title", isText) ??
      optional("role", (role) => role === "destructive") ??
      optional("action", isText) ??
      optional("url", isUrl) ??
      optional("disabled", isBool) ??
      optional(
        "confirm",
        (confirm) => isObject(confirm) && isText(confirm.title) && isText(confirm.button),
      ) ??
      (row.action === undefined && row.url === undefined
        ? "a button needs an action or a url"
        : undefined),
    floor: (row) => row.title,
  },
  field: {
    check: ({ optional }) =>
      optional("label", isString) ??
      optional("placeholder", isString) ??
      optional("value", isString) ??
      optional("input", (input) =>
        ["text", "secret", "number", "url", "multiline"].includes(input as string),
      ),
    // A secret's value never reaches the text: its label alone.
    floor: (row) => {
      const name = row.label || row.placeholder || "";
      const value = row.input === "secret" ? "" : (row.value ?? "");
      return name && value ? `${name}: ${value}` : name || value;
    },
  },
  markdown: {
    check: ({ need, optional }) =>
      need("markdown", isString) ??
      optional("folder", isHostPath) ??
      optional("rev", isString) ??
      optional("loadsLiveData", isBool),
    // The document's own Markdown, already text, without a live document's front matter.
    floor: (row) => row.markdown.replace(FRONT_MATTER, "").trimStart(),
  },
};

function checkRow(row: unknown): string | undefined {
  if (!isObject(row)) return "a row is not an object";
  const kind = row.kind;
  if (typeof kind !== "string" || !Object.hasOwn(ROW_KINDS, kind))
    return `row kind ${JSON.stringify(kind)} is not one of the eight`;
  const fields: RowFields = {
    row,
    need: (field, test) =>
      test(row[field]) ? undefined : `a ${kind} row's ${field} is missing or wrong`,
    optional: (field, test) =>
      row[field] === undefined || test(row[field])
        ? undefined
        : `a ${kind} row's ${field} is wrong`,
  };
  return ROW_KINDS[kind as ScreenRowKind].check(fields) ?? fields.optional("fallback", isString);
}

/** A leading YAML front-matter block: `---` lines around it, at the very start. */
const FRONT_MATTER = /^---\r?\n[\s\S]*?\r?\n---[ \t]*(?:\r?\n|$)/;

/**
 * A well-formed row's text floor, computed from its kind, plain and clipped; empty for a kind
 * this server does not know.
 */
export function screenRowFloor(row: ScreenRow): string {
  if (!Object.hasOwn(ROW_KINDS, row.kind)) return "";
  const kind = ROW_KINDS[row.kind] as RowKind<ScreenRow>;
  return clip(kind.floor(row), SCREEN_ROW_FLOOR_MAX);
}

/** `text` at most `max` characters, ending "…" when cut; never splits a surrogate pair. */
function clip(text: string, max: number): string {
  if (text.length <= max) return text;
  let end = max - 1;
  const last = text.charCodeAt(end - 1);
  if (last >= 0xd800 && last <= 0xdbff) end -= 1;
  return `${text.slice(0, end).trimEnd()}…`;
}

/**
 * The page as plain text: the author's `fallback` when it wrote one; else the title, the state's
 * words, then each section the page shows (a form's `when` read from its rows' own values) as its
 * header, its rows' `fallback` or computed floors, and its footer. `oppi view show` prints it.
 */
export function screenPageText(page: ScreenPage): string {
  if (page.fallback !== undefined) return page.fallback;
  const blocks: string[] = [page.title];
  if (page.state) blocks.push(lines([page.state.title, page.state.message]) || page.state.kind);
  const values = new Map<string, string>();
  for (const row of page.sections.flatMap((section) => section.rows))
    if ((row.kind === "choice" || row.kind === "field") && row.value !== undefined)
      values.set(row.id, row.value);
  for (const section of page.sections) {
    if (section.when && values.get(section.when.field) !== section.when.is) continue;
    blocks.push(
      lines([
        section.header,
        ...section.rows.map((row) => row.fallback ?? screenRowFloor(row)),
        section.footer,
      ]),
    );
  }
  return lines(blocks.filter(Boolean), "\n\n");
}

const lines = (parts: readonly (string | undefined)[], separator = "\n"): string =>
  parts.filter((part): part is string => Boolean(part)).join(separator);

const TONES = new Set(["secondary", "accent", "success", "warning", "danger"]);
const ICONS = new Set<string>(EXTENSION_UI_SURFACE_ICON_NAMES);
const isObject = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value);
const isString = (value: unknown): value is string => typeof value === "string";
const isText = (value: unknown): value is string => typeof value === "string" && value.length > 0;
const isBool = (value: unknown): value is boolean => typeof value === "boolean";
const isTone = (value: unknown): boolean => TONES.has(value as string);
const isIcon = (value: unknown): boolean => ICONS.has(value as string);
const isHostPath = (value: unknown): boolean =>
  typeof value === "string" && value.startsWith("/") && !value.includes("\0");
const isUrl = (value: unknown): boolean => {
  if (typeof value !== "string") return false;
  try {
    return ["https:", "http:"].includes(new URL(value).protocol);
  } catch {
    return false;
  }
};
