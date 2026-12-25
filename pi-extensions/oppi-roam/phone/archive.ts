// The Archive on the phone, and a project's name: rows at the end of a place's page and the two pages they open, which
// act as the signed-in person. An archived chat opens to read for whom `archived/rights.ts` lets; all have Restore.

import { ArchivedList, ArchivedPlace, type ArchivedRow, type Ctx, foldName, isChordError, Workspace, type WorkspaceId, withTicks, wordsOf } from "@earendil-works/pi-roam/v1";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { owns } from "../archived/rights.ts";
import type { JsonRecord } from "../core/oppi.js";
import { oppiMobile } from "../plugin.ts";
import { Gone, keep, type Page, refused } from "./follow.ts";
import type { Act, Acted } from "./part-pages.ts";
import { chatLink } from "./link-to.ts";
import { allowed } from "./session.ts";

/** Rows on a page. */
const PART = 50;

/** For a place the person isn't let in to, or that is archived: its page closes. */
const gone = (error: unknown): never => {
  throw refused(error) || isChordError(error, "invalid") ? new Gone() : error;
};
const placeAt = (ctx: Ctx, place: string) => ctx.get(Workspace, { workspace: place as WorkspaceId }).catch(gone);

/**
 * What is archived anywhere below `place`, the newest first, followed. All of it: Roam reads it whole for a person once,
 * whatever they are shown and on however many phones, and has no list of one kind; its pages cost next to nothing.
 */
export async function archivedIn(ctx: Ctx, place: string) {
  const held = await ctx.get(ArchivedList, { workspace: place as WorkspaceId, screen: oppiMobile.id("app") }).catch(gone);
  (await held.list.watch(ctx)).start(async () => {});
  while (held.list.value.moreAfter) await held.more(ctx);
  return held.list;
}

/** What the person may do to place `id` itself, by the place above it; nothing to Global. */
async function changes(ctx: Ctx, id: string) {
  const at = await placeAt(ctx, id);
  const { parent, name } = at.info.value;
  if (!parent) return { at, name };
  return { at, name, rename: withTicks(at, "rename"), above: withTicks(await placeAt(ctx, parent), "move") };
}

/** The last rows of place `id`'s page, and what they change with. */
export async function openFoot(ctx: Ctx, id: string) {
  const list = await archivedIn(ctx, id);
  return {
    list,
    rows: async (): Promise<JsonRecord[]> => {
      const { rows } = list.value;
      const { rename, above } = await changes(ctx, id);
      const may = [...(rename ? ["Rename"] : []), ...(above ? ["Archive"] : [])].join(" or ").toLowerCase();
      return [
        ...(rows.length ? [{ kind: "item", id: "archive", title: "Archive", subtitle: `${rows.length} archived`, symbol: "archivebox", push: `${id}/archive` }] : []),
        ...(may ? [{ kind: "item", id: "manage", title: `${may.charAt(0).toUpperCase()}${may.slice(1)}`, symbol: "pencil", push: `${id}/manage` }] : []),
      ];
    },
  };
}

const isChat = ({ kind }: ArchivedRow) => kind === SessionWorkspace.name;
const titleOf = (row: ArchivedRow) => row.name.trim() || (isChat(row) ? "New session" : "Untitled");
/** A search as the last step of its page's name. */
const stepOf = (query: string) => Buffer.from(query).toString("base64url");
/** The rows whose name has every word of `query`, also inside a word: Chinese has none between its characters. */
const named = (rows: readonly ArchivedRow[], query: string) => {
  const words = wordsOf(query);
  return rows.filter((row) => {
    const name = foldName(titleOf(row));
    return words.every((word) => name.includes(word));
  });
};

/** What is archived below place `id`, from row `from` on; `query`: only what is called so. */
const archivePage =
  (id: string, from: number, server: string | undefined, query?: string): Page =>
  async (ctx, tell) => {
    const [list, opens] = await Promise.all([archivedIn(ctx, id), owns(ctx)]);
    await keep([list], ctx, async () => {
      const rows = query === undefined ? list.value.rows : named(list.value.rows, query);
      const shown = rows.slice(from, from + PART);
      const parents = new Map(
        await Promise.all(
          [...new Set(shown.map(({ parent }) => parent))].map(async (parent) => {
            const at = await placeAt(ctx, parent);
            return [parent as string, { name: at.info.value.parent ? at.info.value.name : "Global", may: withTicks(at, "move") !== undefined }] as const;
          }),
        ),
      );
      const end = from + PART;
      const none = query === undefined ? { title: "Nothing archived.", message: "Archived chats and projects show up here." } : { title: "Nothing found.", message: `Nothing in the Archive is called “${query}”.` };
      return {
        title: query === undefined ? "Archive" : `“${query}”`,
        ...(rows.length ? { note: query === undefined ? opens ? "An archived chat opens to read. Restore it to go on in it." : "Archived chats and projects can't be opened. Restore one to use it again." : `${rows.length} found in the Archive.` } : { state: { kind: "empty", ...none } }),
        ...(rows.length && query === undefined ? { bar: [{ id: "find", title: "Search", symbol: "magnifyingglass", push: `${id}/archive/find` }] } : {}),
        sections: [
          {
            id: "archive",
            rows: shown.map((row) => ({
              kind: "item",
              id: row.workspace,
              title: titleOf(row),
              subtitle: `${isChat(row) ? "Chat" : "Project"} in ${parents.get(row.parent)?.name}`,
              symbol: isChat(row) ? "bubble.left" : "folder",
              at: row.archivedAt,
              ...(isChat(row) && opens ? { link: chatLink(row.workspace, server) } : {}),
              // The app lists nothing archived, so only this says whose lock on a phone holds it.
              home: isChat(row) ? { session: row.workspace, workspace: row.parent } : { workspace: row.workspace },
              ...(parents.get(row.parent)?.may ? { action: { id: "restore", title: "Restore" } } : {}),
            })),
            ...([...parents.values()].every(({ may }) => may) ? {} : { footer: "Your role doesn't let you restore those without a button." }),
            ...(rows.length > end ? { more: { title: "Load more", page: [id, "archive", end, ...(query === undefined ? [] : [stepOf(query)])].join("/") } } : {}),
          },
        ],
      };
    }, tell);
  };

/** The name to look for in the Archive below place `id`: the app's own search field finds only what a page has loaded. */
const findPage =
  (id: string): Page =>
  async (ctx, tell) => {
    const opens = await owns(ctx);
    await keep([(await placeAt(ctx, id)).info], ctx, () => ({
      title: "Search the Archive",
      sections: [{ id: "find", rows: [{ kind: "field", id: "name", placeholder: "Name of a chat or project" }], footer: opens ? "By name. The search in All Sessions also finds what was said in archived chats." : "By name only: what was said in an archived chat can't be read until it is restored." }],
      submit: { title: "Search", action: "find", requires: ["name"] },
    }), tell);
  };

/** A project's name to change, and its way into the Archive. */
const managePage =
  (id: string): Page =>
  async (ctx, tell) => {
    await keep([(await placeAt(ctx, id)).info], ctx, async () => {
      const { name, rename, above } = await changes(ctx, id);
      if (!rename && !above) throw new Gone();
      return {
        title: name,
        sections: [
          ...(rename ? [{ id: "name", header: "Name", rows: [{ kind: "field", id: "name", value: name }] }] : []),
          ...(above
            ? [
                {
                  id: "archive",
                  footer: "Everything in it goes along, and work there stops. It comes back whole by Restore, in the Archive of the place it is in.",
                  rows: [
                    { kind: "button", id: "archive", title: "Archive", role: "destructive", action: "archive", confirm: { title: `Archive “${name}”?`, message: "Its chats and projects go along. Work there stops.", button: "Archive" } },
                  ],
                },
              ]
            : []),
        ],
        ...(rename ? { submit: { title: "Rename", action: "rename", requires: ["name"] } } : {}),
      };
    }, tell);
  };

/** The longest name looked for: every archived name is compared with it on the server's own thread. */
const QUERY_MAX = 200;

/** The page of `oppi.place.page` that `name` is, when it is one of these. `server`: this Pi's fingerprint, for its links. */
export function archiveScreen(name: string, server?: string): Page | undefined {
  const [id = "", part, from, query, more] = name.split("/");
  if (part === "manage") return from === undefined ? managePage(id) : undefined;
  if (part !== "archive" || more !== undefined) return undefined;
  if (from === "find") return query === undefined ? findPage(id) : undefined;
  const looked = query === undefined ? undefined : Buffer.from(query, "base64url").toString();
  if (looked !== undefined && looked.length > QUERY_MAX) return undefined;
  return /^\d+$/.test(from ?? "0") ? archivePage(id, Number(from ?? 0), server, looked) : undefined;
}

async function restore(ctx: Ctx, workspace: string): Promise<void> {
  const { parent } = await ctx.get(ArchivedPlace, { workspace: workspace as WorkspaceId }).catch((error: unknown) => {
    throw refused(error) || isChordError(error, "invalid") || isChordError(error, "gone") ? new Error("This is not in the Archive any more.") : error;
  });
  await allowed(withTicks(await placeAt(ctx, parent.value), "move"), "restore it").archiveWorkspace({ workspace: workspace as WorkspaceId, archived: false }, ctx);
}

/** What a tap on page `name` runs; undefined for one that is only to read. */
export function archiveAct(name: string): ((act: Act, ctx: Ctx) => Promise<Acted | undefined>) | undefined {
  const [id = "", part] = name.split("/");
  if (part !== "archive" && part !== "manage") return undefined;
  return async ({ action, row = "", values }, ctx) => {
    if (part === "archive" && action === "restore") return void (await restore(ctx, row));
    if (part === "archive" && action === "find") {
      const query = String(values.name ?? "").trim();
      if (query.length > QUERY_MAX) throw new Error(`Write at most ${QUERY_MAX} characters.`);
      if (wordsOf(query).length === 0) throw new Error("Write a word or a number to look for.");
      return { nav: { kind: "push", page: `${id}/archive/0/${stepOf(query)}` } };
    }
    if (part !== "manage") throw new Error("There is no such button.");
    const { rename, above } = await changes(ctx, id);
    if (action === "rename") {
      const name = String(values.name ?? "").trim();
      if (!name) throw new Error("A project needs a name.");
      await allowed(rename, "rename it").setName({ name }, ctx);
    } else if (action === "archive") await allowed(above, "archive it").archiveWorkspace({ workspace: id as WorkspaceId, archived: true }, ctx);
    else throw new Error("There is no such button.");
    return { nav: { kind: "pop" } };
  };
}
