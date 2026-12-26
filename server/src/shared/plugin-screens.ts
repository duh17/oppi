import { EXTENSION_UI_SURFACE_ICON_NAMES } from "./extension-surface-icons.js";
import { validateIconChoice } from "./icon-choice.js";
import { decodePaneLink, pinLinkProblem } from "./pane-link.js";
import type {
  ScreenMenuEntry,
  ScreenPage,
  ScreenRow,
  ScreenRowKind,
  ScreenSection,
  ScreenSessionMark,
  ScreenSummary,
} from "./types/screens.js";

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
/** An item's swipe actions: as many as a phone's row shows in one swipe. */
export const SCREEN_ITEM_MAX_ACTIONS = 3;
/** An item's previews (`artifacts`). */
export const SCREEN_ITEM_MAX_ARTIFACTS = 6;
/** The buttons that float over a page's end, a form's submit included. */
export const SCREEN_FOOT_MAX = 2;
/** A `counts` row's counts, and the rows one shows in place before **Show all**. */
export const SCREEN_COUNTS_MAX = 5;
export const SCREEN_COUNT_MAX_ROWS = 8;
/** A menu's entries, its submenus' included, and how deep its submenus nest. */
export const SCREEN_MENU_MAX_ENTRIES = 64;
const MENU_MAX_DEPTH = 3;
/** A switcher's options: a segmented control up to five, a pull-down menu past that. */
export const SCREEN_SWITCHER_MAX_OPTIONS = 24;

/** A page id the stream accepts: a path of at most `SCREEN_PAGE_MAX_DEPTH` non-empty segments. */
export function screenPageIdProblem(page: string): string | undefined {
  const segments = page.split("/");
  if (segments.length > SCREEN_PAGE_MAX_DEPTH) return "the page is too deep";
  if (segments.some((segment) => segment.length === 0 || segment.length > 128))
    return "the page id has an empty or long segment";
  return undefined;
}

/**
 * The page as the stream sends it: checked against the vocabulary (`ROW_KINDS`, their fields,
 * ids unique in the page, an item's detail rows included), each row of a kind that `sendsFloor`
 * and has no `fallback` given its text floor, then budgeted as sent, floors and the author's
 * fallbacks included. A page that fails is refused whole with the reason, never repaired.
 *
 * `tileLinkProblem` says why a tile's link is none this host's app can open, by default the pin rules.
 */
export function screenPageToSend(
  value: unknown,
  tileLinkProblem: (link: string) => string | undefined = pinLinkProblem,
): { page: ScreenPage; problem?: undefined } | { problem: string } {
  const problem = checkScreenVocabulary(value, tileLinkProblem);
  if (problem) return { problem };
  const page = value as unknown as ScreenPage;
  const sent: ScreenPage = {
    ...page,
    sections: page.sections.map((section) => ({ ...section, rows: section.rows.map(withFloor) })),
  };
  const budget = budgetProblem(sent);
  return budget ? { problem: budget } : { page: sent };
}

/** The row with the floor its kind sends, when it has no `fallback`; an item's detail rows too. */
function withFloor(row: ScreenRow): ScreenRow {
  const floored =
    row.fallback === undefined && ROW_KINDS[row.kind].sendsFloor
      ? { ...row, fallback: screenRowFloor(row) }
      : row;
  return floored.kind === "item" && floored.detail
    ? { ...floored, detail: floored.detail.map(withFloor) }
    : floored;
}

function budgetProblem(value: unknown): string | undefined {
  const bytes = Buffer.byteLength(JSON.stringify(value));
  return bytes > SCREEN_PAGE_MAX_BYTES
    ? `the page is ${bytes} bytes; the budget is ${SCREEN_PAGE_MAX_BYTES}`
    : undefined;
}

function checkScreenVocabulary(
  value: unknown,
  tileLinkProblem: (link: string) => string | undefined,
): string | undefined {
  if (!isObject(value)) return "the page is not an object";
  if (typeof value.title !== "string") return "the page has no title";
  if (value.fallback !== undefined && !isString(value.fallback))
    return "the page's fallback is not text";
  if (value.note !== undefined && !isText(value.note)) return "the page's note is not text";
  if (value.noteCount !== undefined && !isCount(value.noteCount))
    return "the page's noteCount is not a number of things";
  if (value.summary !== undefined && !isSummary(value.summary))
    return "the page's summary needs a title, and its other fields as an item has them";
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
      if (item.as !== undefined && !isText(item.as)) return "a bar item's as is not a word";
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
  if (value.switcher !== undefined) {
    const problem = switcherProblem(value.switcher);
    if (problem) return problem;
  }
  if (value.edit !== undefined) {
    const edit = value.edit as Record<string, unknown>;
    if (!isObject(edit) || !isText(edit.action)) return "edit needs an action";
  }
  if (value.submit !== undefined) {
    const submit = value.submit as Record<string, unknown>;
    if (!isObject(submit) || !isText(submit.title) || !isText(submit.action))
      return "submit needs a title and an action";
    if (submit.symbol !== undefined && !isIcon(submit.symbol))
      return `submit's symbol ${JSON.stringify(submit.symbol)} is not allowed`;
    for (const name of ["requires", "requiresAny"]) {
      const ids = submit[name];
      if (ids !== undefined && (!Array.isArray(ids) || !ids.every(isText)))
        return `submit's ${name} must list field ids`;
    }
  }
  if (!Array.isArray(value.sections)) return "the page has no sections";
  const reorderable = value.sections.some(
    (section) => isObject(section) && section.reorderable === true,
  );
  if (value.edit !== undefined && !reorderable) return "edit needs a reorderable section";
  for (const section of value.sections) {
    if (!isObject(section)) return "a section is not an object";
    const problem = unique(section.id, "section");
    if (problem) return problem;
    const collection = collectionProblem(section, value.edit !== undefined, tileLinkProblem);
    if (collection) return collection;
    if (!Array.isArray(section.rows)) return `section ${section.id as string} has no rows`;
    // Rows inside a row count toward its section's budget: the app draws them in it.
    const count = section.rows.reduce<number>((n, row) => n + 1 + innerRows(row).length, 0);
    if (count > SCREEN_SECTION_MAX_ROWS)
      return `section ${section.id as string} has ${count} rows; the budget is ${SCREEN_SECTION_MAX_ROWS}`;
    if (section.namesHost !== undefined && !isBool(section.namesHost))
      return "a section's namesHost must be true or false";
    if (section.collapsed !== undefined && !isBool(section.collapsed))
      return "a section's collapsed must be true or false";
    if (section.more !== undefined) {
      const more = section.more as Record<string, unknown>;
      if (!isObject(more) || !isText(more.title)) return "a section's more needs a title";
      if (more.after === undefined && more.page === undefined)
        return "a section's more needs a count of rows to show first, or the page the next are on";
      if (more.after !== undefined && !(Number.isInteger(more.after) && (more.after as number) > 0))
        return "a section's more shows a count of rows first";
      const next = more.page;
      if (next !== undefined && (typeof next !== "string" || screenPageIdProblem(next)))
        return "a section's more names a page id";
    }
    if (section.when !== undefined) {
      const when = section.when as Record<string, unknown>;
      if (!isObject(when) || !isText(when.field) || typeof when.is !== "string")
        return "a section's when needs a field and a value";
    }
    for (const row of section.rows) {
      const rowProblem = checkRow(row, unique, false);
      if (rowProblem) return rowProblem;
    }
    if (section.card !== undefined) {
      if (section.card !== true || section.layout !== undefined || section.rows.length === 0)
        return `section ${JSON.stringify(section.id)} is a card only with rows and without a layout`;
    }
  }
  return footProblem(value);
}

/** Why the page's `foot` is wrong, or undefined: it names buttons of the page, each once. */
function footProblem({ foot, sections, submit }: Record<string, unknown>): string | undefined {
  if (foot === undefined) return undefined;
  if (!Array.isArray(foot) || foot.length + (submit === undefined ? 0 : 1) > SCREEN_FOOT_MAX)
    return `the foot holds at most ${SCREEN_FOOT_MAX} buttons, the submit among them`;
  const buttons = new Set(
    (sections as { rows: Record<string, unknown>[] }[])
      .flatMap(({ rows }) => rows)
      .filter(({ kind }) => kind === "button")
      .map((row) => row.id),
  );
  if (new Set(foot).size !== foot.length || !foot.every((each) => buttons.has(each)))
    return "the foot names something other than buttons of the page, each once";
  return undefined;
}

/** The rows inside `row`, wellformed or not: an item's detail, or those of a `counts` row's counts. */
function innerRows(row: unknown): unknown[] {
  if (!isObject(row)) return [];
  if (Array.isArray(row.detail)) return row.detail;
  if (row.kind !== "counts" || !Array.isArray(row.counts)) return [];
  return row.counts.flatMap((count) =>
    isObject(count) && Array.isArray(count.rows) ? count.rows : [],
  );
}

/** A row's fields, as a kind's check reads them before the row is known to be well formed. */
interface RowFields {
  need(field: string, test: (value: unknown) => boolean): string | undefined;
  optional(field: string, test: (value: unknown) => boolean): string | undefined;
  /**
   * An optional list of rows inside this one (`field`'s, or `inner`), each checked as a row of the
   * page (its id unique among the page's rows). One level only: a row inside another carries no rows of its own.
   */
  rows(field: string, inner?: unknown): string | undefined;
  readonly row: Record<string, unknown>;
}

/** Records a row id, or says why it cannot be one: missing, or already used in the page. */
type UniqueId = (id: unknown, what: string) => string | undefined;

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

const SESSION_MARKS: Readonly<Record<ScreenSessionMark, string>> = {
  needs_you: "Needs you",
  failed: "Failed",
  working: "Working",
  unread: "Unread",
};

// All but `session` predate the text floor, so every app that reads a `fallback` already draws
// them, and their floors are computed only on demand (`screenPageText`). A new field on one of them
// (an item's `since`) needs no floor of its own: an older app draws the row without it.
const ROW_KINDS: RowKinds = {
  item: {
    check: ({ need, optional, rows, row }) =>
      need("title", isText) ??
      optional("titleFromLink", isBool) ??
      optional("gone", isBool) ??
      optional("subtitle", isString) ??
      optional("symbol", isIcon) ??
      optional("icon", isIconChoice) ??
      optional("push", isText) ??
      optional("url", isUrl) ??
      optional("file", isHostPath) ??
      optional("link", isOppiLink) ??
      optional("place", isText) ??
      optional("placeItem", isText) ??
      ([row.push, row.url, row.file, row.link, row.place].filter((target) => target !== undefined)
        .length > 1
        ? "an item opens one of push, url, file, link or place"
        : undefined) ??
      (row.placeItem !== undefined && row.place === undefined
        ? "an item's placeItem needs its place"
        : undefined) ??
      optional("status", isStatus) ??
      optional("at", isEpoch) ??
      (row.at !== undefined && row.since !== undefined
        ? "an item has one of at or since"
        : undefined) ??
      optional("since", isEpoch) ??
      optional("progress", isFraction) ??
      optional("action", isItemAction) ??
      optional(
        "actions",
        (actions) =>
          Array.isArray(actions) &&
          actions.length > 0 &&
          actions.length <= SCREEN_ITEM_MAX_ACTIONS &&
          actions.every(isItemAction),
      ) ??
      itemActionValuesProblem(row) ??
      (row.menu === undefined ? undefined : menuProblem(row.menu, "an item's menu")) ??
      optional("tallies", isTallies) ??
      optional("state", isText) ??
      optional("from", isFrom) ??
      optional("home", isHome) ??
      optional(
        "artifacts",
        (artifacts) =>
          Array.isArray(artifacts) &&
          artifacts.length > 0 &&
          artifacts.length <= SCREEN_ITEM_MAX_ARTIFACTS &&
          artifacts.every(isArtifact),
      ) ??
      rows("detail"),
    // One line: the title, the subtitle's lines, the status's word, how far it is.
    floor: (row) =>
      [
        row.title,
        ...(row.subtitle?.split("\n") ?? []),
        row.status?.text,
        row.progress === undefined ? undefined : percent(row.progress),
      ]
        .filter((part): part is string => Boolean(part?.trim()))
        .join(" · "),
  },
  counts: {
    check: ({ need, row, rows }) =>
      need(
        "counts",
        (counts) =>
          Array.isArray(counts) &&
          counts.length > 0 &&
          counts.length <= SCREEN_COUNTS_MAX &&
          counts.every(isTally) &&
          counts.every(({ id }) => isText(id)) &&
          new Set(counts.map(({ id }) => id)).size === counts.length,
      ) ?? countsProblem(row, rows),
    floor: (row) =>
      row.counts
        .filter(({ value }) => value > 0)
        .map(({ title, value }) => `${value} ${title.toLowerCase()}`)
        .join(", "),
    sendsFloor: true,
  },
  session: {
    check: ({ need, optional, row }) =>
      need("title", isText) ??
      need("at", isEpoch) ??
      optional("mark", (mark) => Object.hasOwn(SESSION_MARKS, mark as string)) ??
      optional("reason", isText) ??
      (row.reason !== undefined && row.mark !== "failed"
        ? "a session's reason says why it failed"
        : undefined) ??
      optional("place", isText),
    floor: (row) =>
      [row.title, row.mark && SESSION_MARKS[row.mark], row.reason].filter(Boolean).join(" · "),
    sendsFloor: true,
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
      optional("selectable", isBool) ??
      optional("approval", isText),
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
    check: ({ need, optional, row }) =>
      need("label", isText) ??
      need("value", row.several === undefined ? isString : isTexts) ??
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
              (option.footer === undefined || isString(option.footer)) &&
              (option.why === undefined || isString(option.why)) &&
              (option.recommended === undefined || option.recommended === true) &&
              (option.file === undefined || isArtifact(option.file)),
          ),
      ) ??
      optional("open", isTrue) ??
      optional("several", isTrue) ??
      severalProblem(row) ??
      optional("action", isText) ??
      optional("disabled", isBool),
    // The chosen options by their titles, as the app shows them.
    floor: (row) => {
      const picked = [row.value].flat();
      const title = (value: string): string =>
        row.options.find((option) => option.value === value)?.title ?? value;
      return `${row.label}: ${picked.map(title).join(", ")}`;
    },
  },
  button: {
    check: ({ need, optional, row }) =>
      need("title", isText) ??
      optional("as", isText) ??
      optional("symbol", isIcon) ??
      optional("undo", isTrue) ??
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

/** Why a choice of several is wrong, or undefined: it needs `open`, and lists options that are there. */
function severalProblem({
  several,
  open,
  value,
  options,
}: Record<string, unknown>): string | undefined {
  if (several === undefined) return undefined;
  if (open !== true) return "a choice of several needs open";
  const values = (options as { value: string }[]).map((option) => option.value);
  if (values.includes("") || new Set(values).size !== values.length)
    return "a choice of several gives each option a value of its own";
  return (value as string[]).every((each) => values.includes(each))
    ? undefined
    : "a choice of several has picked an option it does not have";
}

/** Why the insides of a `counts` row's counts are wrong, or undefined. */
function countsProblem(row: Record<string, unknown>, rows: RowFields["rows"]): string | undefined {
  const ids = new Set<string>();
  for (const { id, rows: inner, push } of row.counts as Record<string, unknown>[]) {
    const name = `count ${JSON.stringify(id)}`;
    if (inner === undefined && push === undefined) return `${name} needs rows or a page to open`;
    if (push !== undefined && (typeof push !== "string" || screenPageIdProblem(push)))
      return `${name}'s push names no page`;
    const problem = rows("rows", inner);
    if (problem) return problem;
    const items = (inner ?? []) as Record<string, unknown>[];
    if (items.length > SCREEN_COUNT_MAX_ROWS)
      return `${name} shows ${items.length} rows; at most ${SCREEN_COUNT_MAX_ROWS} stand in place`;
    if (!items.every((item) => item.kind === "item")) return `${name} holds rows other than items`;
    for (const item of items) ids.add(item.id as string);
  }
  const { closed } = row;
  if (closed === undefined) return undefined;
  if (!Array.isArray(closed) || !closed.every((id) => ids.has(id as string)))
    return "a counts row's closed names a row that is in none of its counts";
  return undefined;
}

/**
 * Why a section's collection fields are wrong, or undefined: a `layout`, a header `menu` (only on
 * a section with a layout and a header), and `reorderable` (only items, only with the page's
 * `edit`). A tile draws its item's link as a pin's preview, which the app reads as it shows, so a
 * tiles section's links follow the pin rules (`pinLinkProblem`), or those of the host that asks.
 */
function collectionProblem(
  section: Record<string, unknown>,
  edits: boolean,
  tileLinkProblem: (link: string) => string | undefined,
): string | undefined {
  const id = JSON.stringify(section.id);
  const { layout, menu, reorderable } = section;
  if (layout !== undefined && layout !== "rows" && layout !== "tiles")
    return `section ${id}'s layout is neither rows nor tiles`;
  if (menu !== undefined) {
    if (layout === undefined || !isText(section.header))
      return `section ${id}'s menu needs a layout and a header`;
    const problem = menuProblem(menu, `section ${id}'s menu`);
    if (problem) return problem;
  }
  if (reorderable !== undefined && !isBool(reorderable))
    return `section ${id}'s reorderable must be true or false`;
  if (reorderable === true && !edits) return `section ${id} is reorderable on a page without edit`;
  const rows = Array.isArray(section.rows) ? section.rows : [];
  const items = rows.every((row) => isObject(row) && row.kind === "item");
  if (layout === "tiles" && !items) return `tiles section ${id} holds rows other than items`;
  if (reorderable === true && !items)
    return `reorderable section ${id} holds rows other than items`;
  // Edit's order goes to this page, which does not have the next page's items.
  if (reorderable === true && isObject(section.more) && section.more.page !== undefined)
    return `reorderable section ${id} goes on on another page`;
  if (layout === "tiles")
    for (const row of rows as Record<string, unknown>[]) {
      const problem = typeof row.link === "string" ? tileLinkProblem(row.link) : undefined;
      if (problem) return `tile ${JSON.stringify(row.id)} ${problem}`;
    }
  return undefined;
}

/** Why `value` is not a menu, or undefined: entries, each an action, a page or a group of them. */
function menuProblem(value: unknown, what: string): string | undefined {
  let count = 0;
  const check = (entries: unknown, depth: number): string | undefined => {
    if (!Array.isArray(entries) || entries.length === 0) return `${what} has no entries`;
    if (depth > MENU_MAX_DEPTH) return `${what} nests deeper than ${MENU_MAX_DEPTH}`;
    for (const entry of entries) {
      count += 1;
      if (count > SCREEN_MENU_MAX_ENTRIES)
        return `${what} has more than ${SCREEN_MENU_MAX_ENTRIES} entries`;
      if (!isObject(entry)) return `${what} has an entry that is not an object`;
      if (entry.symbol !== undefined && !isIcon(entry.symbol))
        return `${what}'s symbol ${JSON.stringify(entry.symbol)} is not allowed`;
      if (entry.children !== undefined) {
        if (entry.inline !== undefined && !isBool(entry.inline))
          return `${what}'s inline must be true or false`;
        if (entry.title === undefined ? entry.inline !== true : !isText(entry.title))
          return `${what} has a submenu without a title`;
        const problem = check(entry.children, depth + 1);
        if (problem) return problem;
      } else if (entry.id !== undefined) {
        if (!isItemAction(entry) || (entry.checked !== undefined && !isBool(entry.checked)))
          return `${what} has an action entry that is wrong`;
      } else if (
        !isText(entry.title) ||
        [entry.push, entry.present].filter((page) => page !== undefined).length !== 1 ||
        ![entry.push, entry.present].every((page) => page === undefined || isText(page))
      )
        return `${what} has an entry that is not an action, a page or a submenu`;
    }
    return undefined;
  };
  return check(value, 1);
}

/** Why `value` is not a switcher, or undefined. */
function switcherProblem(value: unknown): string | undefined {
  if (!isObject(value) || !isText(value.id)) return "the switcher has no id";
  const { options } = value;
  if (!Array.isArray(options) || options.length < 2 || options.length > SCREEN_SWITCHER_MAX_OPTIONS)
    return `the switcher needs 2 to ${SCREEN_SWITCHER_MAX_OPTIONS} options`;
  const ids = new Set<string>();
  for (const option of options) {
    if (!isObject(option) || !isText(option.id) || !isText(option.title))
      return "a switcher option needs an id and a title";
    if (ids.has(option.id)) return `switcher option ${JSON.stringify(option.id)} is used twice`;
    ids.add(option.id);
    const page =
      typeof option.page === "string" ? screenPageIdProblem(option.page) : "it has no page";
    if (page) return `switcher option ${JSON.stringify(option.id)}: ${page}`;
  }
  if (!isText(value.selected) || !ids.has(value.selected))
    return "the switcher's selected names none of its options";
  return undefined;
}

function checkRow(row: unknown, unique: UniqueId, nested: boolean): string | undefined {
  if (!isObject(row)) return "a row is not an object";
  const kind = row.kind;
  if (typeof kind !== "string" || !Object.hasOwn(ROW_KINDS, kind))
    return `row kind ${JSON.stringify(kind)} is not one this server knows`;
  const fields: RowFields = {
    row,
    need: (field, test) =>
      test(row[field]) ? undefined : `a ${kind} row's ${field} is missing or wrong`,
    optional: (field, test) =>
      row[field] === undefined || test(row[field])
        ? undefined
        : `a ${kind} row's ${field} is wrong`,
    rows: (field, inner = row[field]) => {
      if (inner === undefined) return undefined;
      if (nested) return `a ${field} row carries no ${field} of its own`;
      if (!Array.isArray(inner)) return `a ${kind} row's ${field} is not a list of rows`;
      for (const child of inner) {
        const problem = checkRow(child, unique, true);
        if (problem) return problem;
      }
      return undefined;
    },
  };
  const switches = row.kind === "choice" && row.several === true ? row.options : [];
  return (
    ROW_KINDS[kind as ScreenRowKind].check(fields) ??
    fields.optional("fallback", isString) ??
    unique(row.id, "row") ??
    // Each option of a choice of several is a switch, by its value.
    (switches as { value: string }[]).map(({ value }) => unique(value, "row")).find(Boolean)
  );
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
 * The page as plain text: the author's `fallback` when it wrote one; else the title, the note, the
 * state's words, then each section the page shows (a form's `when` read from its rows' own
 * values) as its header, its rows' `fallback` or computed floors, and its footer. `oppi view show`
 * prints it.
 */
export function screenPageText(page: ScreenPage): string {
  if (page.fallback !== undefined) return page.fallback;
  const blocks: string[] = [
    lines([
      page.title,
      page.note,
      page.summary && summaryText(page.summary),
      // The switcher's options, the page's own checked.
      page.switcher?.options
        .map((option) =>
          option.id === page.switcher?.selected ? `✓ ${option.title}` : option.title,
        )
        .join(" · "),
    ]),
  ];
  if (page.state) blocks.push(lines([page.state.title, page.state.message]) || page.state.kind);
  const values = new Map<string, string>();
  for (const row of page.sections.flatMap((section) => section.rows))
    if ((row.kind === "choice" || row.kind === "field") && typeof row.value === "string")
      values.set(row.id, row.value);
  for (const section of page.sections) {
    if (section.when && values.get(section.when.field) !== section.when.is) continue;
    blocks.push(
      lines([
        sectionHeading(section),
        section.menu && `⋯ ${menuText(section.menu)}`,
        ...section.rows.flatMap((row) => [
          rowText(row),
          // The rows inside it under it, indented: the text has no disclosure to fold them.
          ...(innerRows(row) as ScreenRow[]).map((inner) => indent(rowText(inner))),
        ]),
        section.footer,
      ]),
    );
  }
  return lines(blocks.filter(Boolean), "\n\n");
}

const rowText = (row: ScreenRow): string => row.fallback ?? screenRowFloor(row);

/** A section's header, with how it draws its items and whether Edit moves them: `Agents [tiles]`. */
function sectionHeading(section: ScreenSection): string | undefined {
  const traits = [section.layout, section.reorderable ? "reorderable" : undefined].filter(Boolean);
  const marks = traits.length > 0 ? `[${traits.join(", ")}]` : undefined;
  return [section.header, marks].filter(Boolean).join(" ") || undefined;
}

/** A menu on one line: `Rename… · Layout ▸ (✓ Cards · Rows) · Delete`. */
function menuText(entries: readonly ScreenMenuEntry[]): string {
  return entries
    .map((entry) => {
      if ("children" in entry) {
        const children = menuText(entry.children);
        return entry.inline ? children : `${entry.title} ▸ (${children})`;
      }
      return "checked" in entry && entry.checked ? `✓ ${entry.title}` : entry.title;
    })
    .join(" · ");
}
const indent = (text: string): string => text.replace(/^(?=.)/gm, "  ");

/** The summary as one line, as an item's floor reads. */
function summaryText(summary: ScreenSummary): string {
  return [
    summary.title,
    summary.subtitle,
    summary.status?.text,
    ...(summary.tallies ?? []).map(({ title, value }) => `${value} ${title.toLowerCase()}`),
    summary.progress === undefined ? undefined : percent(summary.progress),
  ]
    .filter((part): part is string => Boolean(part?.trim()))
    .join(" · ");
}

const percent = (fraction: number): string => `${Math.round(fraction * 100)}%`;

const lines = (parts: readonly (string | undefined)[], separator = "\n"): string =>
  parts.filter((part): part is string => Boolean(part)).join(separator);

const TONES = new Set(["secondary", "accent", "success", "warning", "danger"]);
const ICONS = new Set<string>(EXTENSION_UI_SURFACE_ICON_NAMES);
const isObject = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value);
const isString = (value: unknown): value is string => typeof value === "string";
const isText = (value: unknown): value is string => typeof value === "string" && value.length > 0;
const isBool = (value: unknown): value is boolean => typeof value === "boolean";
const isTexts = (value: unknown): boolean => Array.isArray(value) && value.every(isText);
const isTrue = (value: unknown): boolean => value === true;
const isCount = (value: unknown): boolean => Number.isInteger(value) && (value as number) >= 0;
const isTone = (value: unknown): boolean => TONES.has(value as string);
const isIcon = (value: unknown): boolean => ICONS.has(value as string);
/** An icon the person chose, as a saved Agent's is stored: `validateIconChoice` accepts it. */
const isIconChoice = (value: unknown): boolean => {
  try {
    validateIconChoice(value);
    return true;
  } catch {
    return false;
  }
};
const isHostPath = (value: unknown): boolean =>
  typeof value === "string" && value.startsWith("/") && !value.includes("\0");
const isFrom = (from: unknown): boolean =>
  isObject(from) &&
  isText(from.title) &&
  (from.symbol === undefined || isIcon(from.symbol)) &&
  (from.place === undefined || isText(from.place)) &&
  (from.placeIcon === undefined || isIconChoice(from.placeIcon));
const isHome = (home: unknown): boolean =>
  isObject(home) &&
  (home.session === undefined || isText(home.session)) &&
  (home.workspace === undefined || isText(home.workspace));
/** A path of the host's, or with `session` one that stays in that chat's folder. */
const isArtifact = (artifact: unknown): boolean =>
  isObject(artifact) &&
  isText(artifact.name) &&
  (artifact.session === undefined
    ? isHostPath(artifact.file)
    : isText(artifact.session) && isPathBelow(artifact.file)) &&
  (artifact.size === undefined || isCount(artifact.size)) &&
  (artifact.kind === undefined || isText(artifact.kind)) &&
  (artifact.rev === undefined || isString(artifact.rev));
const isPathBelow = (value: unknown): boolean =>
  isText(value) &&
  !/^~|[\0\\]/.test(value) &&
  value.split("/").every((step) => step !== "" && step !== "." && step !== "..");
const isStatus = (status: unknown): boolean =>
  isObject(status) &&
  isText(status.text) &&
  (status.symbol === undefined || isIcon(status.symbol)) &&
  (status.tone === undefined || isTone(status.tone));
const isTally = (tally: unknown): boolean =>
  isObject(tally) &&
  isText(tally.title) &&
  isCount(tally.value) &&
  (tally.tone === undefined || isTone(tally.tone));
const isTallies = (tallies: unknown): boolean =>
  Array.isArray(tallies) && tallies.length <= SCREEN_COUNTS_MAX && tallies.every(isTally);
const isEpoch = (value: unknown): boolean =>
  typeof value === "number" && Number.isFinite(value) && value >= 0;
const isFraction = (value: unknown): boolean =>
  typeof value === "number" && Number.isFinite(value) && value >= 0 && value <= 1;
const isConfirm = (confirm: unknown): boolean =>
  isObject(confirm) &&
  isText(confirm.title) &&
  isText(confirm.button) &&
  (confirm.message === undefined || isString(confirm.message));
/** An item's button: the action it runs, its title, and the values the server sends with it. */
const isItemAction = (action: unknown): boolean =>
  isObject(action) &&
  isText(action.id) &&
  isText(action.title) &&
  (action.as === undefined || isText(action.as)) &&
  (action.undo === undefined || action.undo === true) &&
  (action.values === undefined ||
    (isObject(action.values) &&
      Object.values(action.values).every((value) => isString(value) || isBool(value)))) &&
  (action.symbol === undefined || isIcon(action.symbol)) &&
  (action.role === undefined || action.role === "destructive") &&
  (action.confirm === undefined || isConfirm(action.confirm)) &&
  (action.disabled === undefined || isBool(action.disabled)) &&
  (action.fullSwipe === undefined || action.fullSwipe === false);
/**
 * Within an item, an action id names one set of values: the server finds the values an `act`
 * runs with by the row and the action alone.
 */
function itemActionValuesProblem(row: Record<string, unknown>): string | undefined {
  const named = new Map<string, string>();
  for (const action of [row.action, ...((row.actions as unknown[] | undefined) ?? [])]) {
    if (!isObject(action)) continue;
    const id = action.id as string;
    const values = JSON.stringify(
      Object.entries((action.values as Record<string, unknown> | undefined) ?? {}).sort(
        ([a], [b]) => (a < b ? -1 : a > b ? 1 : 0),
      ),
    );
    if ((named.get(id) ?? values) !== values)
      return `an item names action ${JSON.stringify(id)} twice with different values`;
    named.set(id, values);
  }
  return undefined;
}
const isSummary = (summary: unknown): boolean =>
  isObject(summary) &&
  isText(summary.title) &&
  (summary.subtitle === undefined || isString(summary.subtitle)) &&
  (summary.symbol === undefined || isIcon(summary.symbol)) &&
  (summary.status === undefined || isStatus(summary.status)) &&
  (summary.since === undefined || isEpoch(summary.since)) &&
  (summary.tallies === undefined || isTallies(summary.tallies)) &&
  (summary.progress === undefined || isFraction(summary.progress));
/**
 * An `oppi:` link for the app's link router: a pane link must follow its rules; any other `oppi:`
 * route (`oppi://pins`) is the router's to open or refuse.
 */
const isOppiLink = (value: unknown): boolean =>
  typeof value === "string" && /^oppi:/i.test(value) && decodePaneLink(value)?.ok !== false;
const isUrl = (value: unknown): boolean => {
  if (typeof value !== "string") return false;
  try {
    return ["https:", "http:"].includes(new URL(value).protocol);
  } catch {
    return false;
  }
};
