// What a page of another plugin's may hold in version 1 of `Views` (docs/plugins.md, "Add a view to the app"): what is named here,
// and nothing else. The rest is left out, so what the app learns to draw or do later opens in no plugin's page by itself.

import { decodePaneLink, type JsonRecord, pinLinkProblem } from "../core/oppi.js";

const ENTRY = ["title", "symbol", "push", "present", "inline", "children"];
const FIELDS = {
  page: ["title", "note", "noteCount", "state", "search", "switcher", "bar", "sections"],
  state: ["kind", "title", "message"],
  search: ["prompt"],
  switcher: ["id", "options", "selected"],
  option: ["id", "title", "page"],
  "bar item": ["id", "title", "symbol", "as", "push", "present", "disabled"],
  section: ["id", "header", "footer", "rows", "collapsed", "more", "layout", "card", "menu"],
  more: ["after", "title", "page"],
  "menu entry": ENTRY,
  status: ["text", "symbol", "tone"],
  from: ["title", "symbol", "place"],
  home: ["session", "workspace"],
  artifact: ["file", "session", "name", "size", "kind", "rev"],
  count: ["id", "title", "value", "tone", "rows", "push"],
} as const;
const ROW = ["kind", "id", "fallback"];
/** The kinds of rows, each with its fields. */
const ROWS: Readonly<Record<string, readonly string[]>> = {
  item: [
    ...ROW, "title", "titleFromLink", "gone", "subtitle", "symbol", "status", "push", "url", "link", "place", "placeItem", "at", "since", "progress",
    "menu", "detail", "state", "from", "home", "artifacts",
  ],
  value: [...ROW, "label", "value", "mono"],
  text: [...ROW, "text", "style", "mono", "tone", "selectable"],
  button: [...ROW, "title", "as", "symbol", "url", "disabled"],
  markdown: [...ROW, "markdown"],
  counts: [...ROW, "counts", "closed"],
};
/** Where a link may lead: to something that shows, never to what pairs a device or asks for a yes. */
const ROUTES: ReadonlySet<string> = new Set(["session", "sessions", "thread", "file", "files", "git", "commit", "panel", "thing", "browser"]);

const isObject = (value: unknown): value is JsonRecord => typeof value === "object" && value !== null && !Array.isArray(value);

function linkProblem(link: string): string | undefined {
  const found = decodePaneLink(link);
  if (found === undefined || !found.ok || !ROUTES.has(found.link.route.kind)) return "a link the app doesn't open from here";
  const { route } = found.link;
  return "origin" in route && route.origin === "host" ? "a link to a file by its path on the computer alone" : undefined;
}
/** A tile reads its link for a preview as it shows: what a pin may name, a thing, and a file a chat names by its full path. */
function tileLinkProblem(link: string): string | undefined {
  const found = decodePaneLink(link);
  const route = found?.ok && found.link.server === null ? found.link.route : undefined;
  if (route?.kind === "thing" || (route?.kind === "file" && route.origin === "session" && route.path?.startsWith("/"))) return undefined;
  const problem = pinLinkProblem(link);
  return problem && `a tile's ${problem}`;
}

/** The longest Markdown of one row: as much as a page may have in all. Nothing here reads it: it is words, and the app asks at a tap as for any link in a chat. */
const MARKDOWN_MAX = 64 * 1024;

/** `page`, as JSON has it, with only what version 1 takes. `left`: what was left out, in words, each once. */
export function version1(page: unknown): { readonly page: unknown; readonly left: readonly string[] } {
  const left = new Set<string>();
  /** The fields of `value` that `fields` names; what is no object stays for the check after this to refuse. */
  const only = (value: unknown, what: string, fields: readonly string[], each: Readonly<Record<string, (value: unknown) => unknown>> = {}): unknown => {
    if (!isObject(value)) return value;
    const kept: JsonRecord = {};
    for (const [name, field] of Object.entries(value)) {
      const now = !fields.includes(name) ? void left.add(`${name.slice(0, 40)} of a ${what}`) : Object.hasOwn(each, name) ? each[name]!(field) : field;
      if (now !== undefined) kept[name] = now;
    }
    return kept;
  };
  const of = (what: keyof typeof FIELDS, each?: Readonly<Record<string, (value: unknown) => unknown>>) => (value: unknown) => only(value, what, FIELDS[what], each);
  /** What `keep` gives of each; one it gives nothing of goes. */
  const list = (keep: (value: unknown) => unknown) => (value: unknown) => (Array.isArray(value) ? value.map(keep).filter((each) => each !== undefined) : value);
  const without = (words: string) => void left.add(words);

  const menu = (value: unknown): unknown => {
    const entries = list((entry) => {
      if (isObject(entry) && entry.children === undefined && entry.push === undefined && entry.present === undefined) return without("a menu entry with an action");
      const kept = of("menu entry", { children: menu })(entry);
      return isObject(entry) && entry.children !== undefined && (kept as JsonRecord).children === undefined ? undefined : kept;
    })(value);
    return Array.isArray(entries) && entries.length === 0 ? undefined : entries;
  };
  const link = (isTile: boolean) => (value: unknown) => {
    const problem = typeof value === "string" ? (linkProblem(value) ?? (isTile ? tileLinkProblem(value) : undefined)) : undefined;
    return problem ? without(problem) : value;
  };
  const artifacts = (value: unknown): unknown => {
    const kept = list((each) => (isObject(each) && each.session === undefined ? without("a preview of a file by its path on the computer alone") : of("artifact")(each)))(value);
    return Array.isArray(kept) && kept.length === 0 ? undefined : kept;
  };
  const row = (isTile: boolean) => (value: unknown): unknown => {
    if (!isObject(value) || typeof value.kind !== "string") return value;
    const { kind } = value;
    if (!Object.hasOwn(ROWS, kind)) return without(`a ${kind.slice(0, 40)} row`);
    if (kind === "button" && value.url === undefined) return without("a button with an action");
    if (kind === "markdown" && typeof value.markdown === "string" && value.markdown.length > MARKDOWN_MAX) return without("a markdown row over 64 KB");
    return only(value, `${kind} row`, ROWS[kind]!, {
      status: of("status"),
      from: of("from"),
      home: of("home"),
      menu,
      link: link(isTile),
      detail: list(row(false)),
      artifacts,
      counts: list(of("count", { rows: list(row(false)) })),
    });
  };
  const section = (value: unknown) => of("section", { rows: list(row(isObject(value) && value.layout === "tiles")), more: of("more"), menu })(value);
  const bar = (value: unknown) => (isObject(value) && value.action !== undefined ? without("a bar item with an action") : of("bar item")(value));
  const kept = of("page", { state: of("state"), search: of("search"), switcher: of("switcher", { options: list(of("option")) }), bar: list(bar), sections: list(section) })(page);
  return { page: kept, left: [...left] };
}
