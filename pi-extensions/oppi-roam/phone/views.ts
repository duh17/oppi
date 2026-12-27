// Views: pages in Oppi's page vocabulary (`server/src/shared/types/screens.ts`, `protocol/screens.json`) that this plugin and
// others put in places of the app, all by one registry (`Views` in `../contract.ts`; docs/plugins.md, "Add a view to the app"). What
// another plugin gives comes unchecked: a wrong view takes only itself away. `view-pages.ts` runs their pages.

import { type ComposeContext, type Ctx, type NativeWatchable, type RegistryTable, reportError } from "@earendil-works/pi-roam/v1";
import type { ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { EXTENSION_UI_SURFACE_ICON_NAMES, type JsonRecord } from "../core/oppi.js";
import type { View, ViewPlace } from "../contract.ts";
import { unseenInName } from "../inbox/seen.ts";
import { Audience, KEPT_MS } from "./audience.ts";
import type { Page } from "./follow.ts";

/** What an app says it draws (`draws` of a page's watch, `PageDraws` in Oppi's `types/screens.ts`): cards, with what goes with them. */
export const DRAWS_CARDS = "cards";

/** The chat index entry the app watches in `session:<id>` to list live chat views. */
export const CHAT_INDEX_ID = "oppi.chat";
/** The entry the app watches while its sidebar shows, for what stands beside the rows there. */
export const SIDEBAR_INDEX_ID = "oppi.sidebar";
/** What an app says it draws of the chat index: pills. A list of chats watches it too, for each row on the screen, and draws none. */
export const DRAWS_PILLS = "pills";

/** A tap on a page: the `action` its row or button names. The phone's word: a part checks every value itself. */
export type Act = {
  readonly page: string;
  readonly action: string;
  /** The row, while the page still has it. */
  readonly row?: string;
  /** The row as the phone named it, also one its page lost meanwhile: for a part that can say what became of it. */
  readonly tapped?: string;
  readonly values: JsonRecord;
  /** The session id when the page is scoped to `session:<id>`. */
  readonly session?: string;
  /** What the app says its person allowed, unread: for a part whose taps give a model somebody's words or picks. */
  readonly sharing?: unknown;
};
/** What the app does next: says `message`, goes to `nav` (`{ kind: "pop" }`, `{ kind: "push", page }`). */
export type Acted = { readonly message?: string; readonly nav?: JsonRecord };

/** What only this plugin's own views have, beside the public form. Their pages are sent as they are. */
export type Own = {
  /** Runs a tap as the signed-in person; what it throws is shown in its words. A pull to refresh never gets here: a page is live. */
  readonly act?: (act: Act, ctx: Ctx) => Promise<Acted | undefined>;
  /** Its counts stand on the chat's row in lists of chats too. */
  readonly inLists?: true;
};
/** Also of another copy of this plugin's code, as while it is loaded anew. Another plugin's that says so is left out (`viewsNow`). */
const OWN = Symbol.for("oppi.mobile.own-view");
export const ours = (view: View, more: Own = {}): View => Object.assign(view, { [OWN]: more });
/** A `page` that finds `find`'s by its name; `chat` is the id the app has for it. */
export const paged =
  (find: (name: string, chat: string | undefined, draws: readonly string[]) => Page | undefined): View["page"] =>
  async ({ page, session, conversation, draws }, tell, ctx) =>
    find(page, session && conversation ? `${session}.${conversation}` : session, draws)?.(ctx, tell as (value: JsonRecord) => void, 0);

/** A view as it was when it was checked. */
export type Checked = Pick<View, "id" | "title" | "icon" | "page" | "live" | "isFor"> & {
  readonly order: number;
  readonly size: NonNullable<View["size"]>;
  readonly places: ReadonlySet<ViewPlace>;
  readonly own?: Own;
};
export type Given = { readonly plugin: string; readonly view: Checked };

/** The places other plugins' views can stand in. */
const PLACES: ReadonlySet<unknown> = new Set<ViewPlace>(["chat.menu", "chat.pill", "sidebar", "project", "settings"]);
const ICONS: ReadonlySet<unknown> = new Set(EXTENSION_UI_SURFACE_ICON_NAMES);
const SIZES: ReadonlySet<unknown> = new Set(["narrow", "regular", "wide"]);
/** A name as Pi Roam's plugins have one, but none of this plugin's own: those are its parts' and the app's. */
const ID = /^(?!oppi(?:\.|$))[a-z][a-z0-9-]*(?:\.[a-z0-9-]+)*$/;
const TITLE_MAX = 40;
const ORDER = 100;
/** The views one plugin may have. */
const VIEWS_MAX = 8;

type Read = { readonly view: Checked; readonly wrong?: undefined; /** Places this Pi doesn't know. */ readonly unknown: readonly string[] } | { readonly wrong: string };

/** Reads each of the fields there are once, and nothing else; then checks what it read. */
function read(given: object): Read {
  const more = (given as { readonly [OWN]?: Own })[OWN];
  const { id, title, icon, order = ORDER, size = "regular", places: named, page, live, isFor } = given as View;
  if (!Array.isArray(named)) return { wrong: `${quotedId(id)}names no places` };
  const all = [...(named as readonly ViewPlace[])];
  const view = { id, title, icon, order, size, page, ...(live === undefined ? {} : { live }), ...(isFor === undefined ? {} : { isFor }) };
  if (more) return { view: { ...view, places: new Set(all), own: more }, unknown: [] };
  const wrong = (words: string): Read => ({ wrong: `${quotedId(id)}${words}` });
  if (typeof id !== "string" || id.length > 200 || !ID.test(id)) return wrong("needs an id that begins with its plugin's name, such as acme.recipes, and not with oppi.");
  if (typeof title !== "string" || title.trim() === "" || title.length > TITLE_MAX || unseenInName(title) !== undefined)
    return wrong(`needs a title of one line, at most ${TITLE_MAX} characters, and none that can't be seen`);
  if (!ICONS.has(icon)) return wrong(`has the icon ${JSON.stringify(icon)}, which the app doesn't know`);
  if (!Number.isFinite(order)) return wrong("has an order that is no number");
  if (!SIZES.has(size)) return wrong("has a size other than narrow, regular or wide");
  if (typeof page !== "function") return wrong("has no page function");
  if (live !== undefined && typeof live !== "function") return wrong("has a live that is no function");
  if (isFor !== undefined && typeof isFor !== "function") return wrong("has an isFor that is no function");
  const places = new Set(all.filter((each) => PLACES.has(each)));
  if (places.size === 0) return wrong(`names no place there is: ${[...PLACES].join(", ")}`);
  return { view: { ...view, places }, unknown: all.filter((each) => !PLACES.has(each)).map(String) };
}
const quotedId = (id: unknown) => (typeof id === "string" ? `${JSON.stringify(id.slice(0, 200))} ` : "");

/** What was read of each object, for as long as it is contributed: an open page goes on while other views change. */
const known = new WeakMap<object, Read>();
function readOnce(given: unknown): Read {
  if (typeof given !== "object" || given === null) return { wrong: "is no object" };
  let found = known.get(given);
  if (found === undefined) {
    try {
      found = read(given);
    } catch {
      found = { wrong: "can't be read" };
    }
    known.set(given, found);
  }
  return found;
}

/** Composes `Views`: each plugin's, in its order. */
export function composeViews(table: RegistryTable<View | readonly View[]>, { report }: ComposeContext): readonly Given[] {
  const views: Given[] = [];
  for (const { plugin, value } of table) {
    const refuse = (message: string) => report({ message, plugins: [plugin] });
    let given: readonly unknown[];
    try {
      given = Array.isArray(value) ? value.slice(0, VIEWS_MAX + 1) : [value];
    } catch {
      refuse("its views can't be read");
      continue;
    }
    if (given.length > VIEWS_MAX) refuse(`it has more than ${VIEWS_MAX} views: the others are left out`);
    const ids = new Set<string>();
    for (const each of given.slice(0, VIEWS_MAX)) {
      const found = readOnce(each);
      if (found.wrong !== undefined) refuse(`its view ${found.wrong}`);
      else if (ids.has(found.view.id)) refuse(`its view ${JSON.stringify(found.view.id)} is given twice`);
      else {
        ids.add(found.view.id);
        views.push({ plugin, view: found.view });
        if (found.unknown.length > 0) refuse(`its view ${JSON.stringify(found.view.id)} names places this Pi doesn't know: ${found.unknown.slice(0, 5).join(", ").slice(0, 200)}`);
      }
    }
  }
  return views;
}

/** The views there are now, by id. It is told of when they change, and when one is for somebody it wasn't for, or the reverse. */
export type ViewsNow = NativeWatchable<ReadonlyMap<string, Checked>> & Pick<Audience, "has" | "hasNow"> & { /** How often what is open asks again whom a view is for. */ readonly askedEvery: number };
/** This plugin's name. */
const PLUGIN = "oppi.mobile";
/** Those whose id is told in the log once. */
const refused = new WeakSet<Checked>();
/** `changed`: a view is for somebody it wasn't for, or the reverse. `given` without a view whose id isn't its plugin's: a plugin is known here by its folder, and `runtime` knows its name. */
export function viewsNow(given: NativeWatchable<unknown>, runtime: { readonly value: ServerRuntime }, changed: () => void = () => {}, kept = KEPT_MS): ViewsNow {
  const followers = new Set<() => void>();
  const audience = new Audience(() => runtime.value.host, () => {
    for (const tell of followers) tell();
    changed();
  }, kept);
  const views: ViewsNow = {
    askedEvery: kept,
    has: (view, ctx) => audience.has(view, ctx),
    hasNow: (view, ctx) => audience.hasNow(view, ctx),
    get value() {
      const found = new Map<string, Checked>();
      const { all } = runtime.value.plugins.rows();
      for (const { plugin, view } of given.value as readonly Given[]) {
        const name = all.find((row) => row.plugin === plugin && row.switch !== null)?.manifest?.name;
        const isIts = view.own ? name === PLUGIN : name !== undefined && (view.id === name || view.id.startsWith(`${name}.`));
        if (isIts && !found.has(view.id)) found.set(view.id, view);
        else if (!refused.has(view)) {
          refused.add(view);
          reportError("oppi.mobile", new Error(`The view ${JSON.stringify(view.id)} of ${name ?? plugin} ${isIts ? "is another plugin's too" : "needs an id that begins with that plugin's name"}. It is left out.`));
        }
      }
      return found;
    },
    watch: async (ctx) => {
      const watch = await given.watch(ctx);
      let tell = () => {};
      void watch.closed.then(() => followers.delete(tell));
      return {
        get value() {
          return views.value;
        },
        start: (listener) => {
          tell = () => void listener({ kind: "value", value: views.value }, ctx);
          followers.add(tell);
          watch.start(async (call, context) => listener(call.kind === "failed" ? call : { kind: "value", value: views.value }, context));
        },
        stop: () => {
          followers.delete(tell);
          return watch.stop();
        },
        closed: watch.closed,
      };
    },
  };
  return views;
}

export const isInChat = ({ places }: Pick<Checked, "places">) => places.has("chat.menu") || places.has("chat.pill");
export const byOrder = (a: Pick<Checked, "order" | "id">, b: Pick<Checked, "order" | "id">) => a.order - b.order || a.id.localeCompare(b.id);

/** Those of `views` that `ctx`'s person has. */
export async function viewsFor(views: ViewsNow, all: Iterable<Checked>, ctx: Ctx): Promise<Checked[]> {
  return (await Promise.all([...all].map(async (view) => ((await views.has(view, ctx)) ? [view] : [])))).flat();
}

/** One person's views as `/server/info` lists them. */
export const listed = (all: readonly Checked[]) => {
  const views = [...all].sort(byOrder);
  const pills = views.filter(({ places }) => places.has("chat.pill"));
  const row = ({ id, title, icon, order }: Checked) => ({ id, title, icon, order });
  return {
    capability: views.length ? { screens: { v: 1, entries: [...(pills.length ? [CHAT_INDEX_ID] : []), ...views.map(({ id }) => id)] } } : {},
    sidebar: views.flatMap((view) => [
      ...(view.places.has("sidebar") ? [{ ...row(view), scopes: ["server"], at: "sidebar", ...(view.live ? { live: true as const } : {}) }] : []),
      // The app reads a settings row from the same list, and one from before `at` knows it by `settings`.
      ...(view.places.has("settings") ? [{ ...row(view), scopes: ["server"], at: "settings", settings: {} }] : []),
    ]),
    chat: views.filter(isInChat).map((view) => ({
      ...row(view),
      scopes: ["session"],
      at: "chat",
      // A pill of our own opens above the composer; others beside the chat, where there is room.
      opens: view.own ? "drawer" : "pane",
      size: view.size,
      ...(view.own?.inLists ? { inLists: true as const } : {}),
      ...(view.places.has("chat.menu") ? { inMenu: true as const } : {}),
      // A plugin's titles may be a message's words: behind the chat's lock its page goes whole.
      ...(view.own ? {} : { lockedWhole: true as const }),
    })),
  };
};
