// Links to what this Pi has: where a thing lives, asked by its id before anything of it shows, and Roam's own addresses
// ("Copy link") as links of the app. Whatever isn't there, isn't the person's to see or is no such address gets one answer.

import { type Ctx, isChordError, Locate, NOT_ASKED, TargetNames, until, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import type { HttpRequest, HttpResponse } from "@earendil-works/pi-roam/v1/server";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import type { JsonRecord } from "../core/oppi.js";
import { BASE, oppiMobile } from "../plugin.ts";
import { isGone, refused } from "./follow.ts";
import { ID, type Kinds, named, wordOf } from "./items.ts";
import { chatLink, placeLink, thingLink } from "./link-to.ts";
import { placesNow } from "./places.ts";
import { openSession } from "./session.ts";
import { type Chip, chipOf, requireReadable } from "./things.ts";

/** This Pi's fingerprint, which the links this plugin writes name; undefined while its identity can't be read. */
export const Fingerprint = oppiMobile.registry<string | undefined, string | undefined>("fingerprint", { version: 1 });

export const NOT_THERE = "This isn't there, or you can't see it.";
const ADDRESS_MAX = 4096;

/**
 * This Pi's web origins, as `URL.origin` writes them: the `saved` address phones come by, and where Roam itself listens,
 * by both names it answers to on its own computer.
 */
export function originsOf(saved: string | undefined, port: number | undefined): string[] {
  const roam = port === undefined ? [] : [`http://localhost:${port}`, `http://127.0.0.1:${port}`];
  return [...(saved === undefined ? [] : [saved]), ...roam].map((each) => new URL(each).origin);
}

type Target = { readonly thing: string } | { readonly place: string };
/** What stands in an address where an id would, and is none. */
const WORDS: ReadonlySet<string> = new Set(["t", "p", "g", "settings"]);

/**
 * What Roam's address `text` names under one of `origins`: `/w/<path…>[/t/<thing>]` or `/at/w/<place>[/t/<thing>]`. What
 * says how it shows (`/-/…`, the query, the fragment) is dropped; anything else is none (Roam's `docs/page.md`, "The
 * address and links").
 */
export function targetIn(text: string, origins: readonly string[]): Target | undefined {
  // Before `URL` tidies it: nobody's name before the host, no backslash and no blank that it would take for something else.
  if (text.length > ADDRESS_MAX || !/^https?:\/\/[^/?#@\\\s]+\/[^\\\s]*$/i.test(text)) return undefined;
  const url = URL.parse(text);
  if (url === null || !origins.includes(url.origin)) return undefined;
  const steps = url.pathname.slice(1).split("/");
  const arrives = steps[0] === "at";
  if (arrives) steps.shift();
  if (steps.shift() !== "w") return undefined;
  const shown = steps.indexOf("-");
  const ids = shown < 0 ? steps : steps.slice(0, shown);
  const thing = ids.at(-2) === "t" ? ids.splice(-2)[1] : undefined;
  const place = ids.at(-1);
  if (place === undefined || (arrives && ids.length > 1)) return undefined;
  if (![...ids, ...(thing === undefined ? [] : [thing])].every((id) => ID.test(id) && !WORDS.has(id))) return undefined;
  return thing === undefined ? { place } : { thing };
}

/** The app's link to `target`, which the person may see now; undefined for any other. By its id alone, so it finds what was moved. */
async function linkTo(target: Target, server: string | undefined, ctx: Ctx): Promise<string | undefined> {
  if ("thing" in target) return (await named(target.thing, ctx)) && thingLink(target.thing, server);
  const { workspaces } = await ctx.get(TargetNames, { workspaces: target.place, things: "", at: "" as WorkspaceId });
  const [row] = (await until(workspaces, () => true, ctx)).rows;
  // One they only pass through opens nowhere in Roam either.
  if (!row?.present) return undefined;
  return row.kind === SessionWorkspace.name ? chatLink(target.place, server) : placeLink(target.place, server);
}

/** Thing `id` as the app hears of it first: its kind in a word, and the chat and the place whose locks hold it. Never its name. */
export async function thingHome(id: string, kinds: Kinds, ctx: Ctx): Promise<JsonRecord | undefined> {
  const row = (await named(id, ctx))?.row;
  if (row === undefined) return undefined;
  const { located } = await ctx.get(Locate, { ...NOT_ASKED, workspace: row.workspace, thing: row.thing });
  const now = await until(located, () => true, ctx);
  if (now.kind !== "ready") return undefined;
  const chat = now.path.findIndex(({ kind }) => kind === SessionWorkspace.name);
  const place = (chat < 0 ? now.path : now.path.slice(0, chat)).at(-1)?.workspace;
  const listed = place !== undefined && (await placesNow(ctx)).has(place);
  return { id, type: wordOf(row.kind, kinds), home: { session: now.path[chat]?.workspace ?? null, workspace: listed ? place : null } };
}

/**
 * Thing `id` as a chip for a message to chat `chat`, else to the one it lives in; throws in words when that chat's agents
 * can't read it. In neither chat, that is known once it is sent.
 */
async function chipFor(id: string, chat: string | null, things: Kinds, server: () => string | undefined, ctx: Ctx): Promise<{ readonly chip: Chip } | undefined> {
  const row = (await named(id, ctx))?.row;
  if (row === undefined) return undefined;
  const to = chat ?? ((await thingHome(id, things, ctx))?.home as { readonly session: string | null } | undefined)?.session;
  if (to) await requireReadable(await openSession(ctx, to), [row], things, ctx);
  return { chip: chipOf(row.kind, id, row.name || wordOf(row.kind, things), { ...things, server }) };
}

type Answer = (request: HttpRequest, ctx: Ctx) => Promise<JsonRecord | undefined>;
const orNotThere =
  (answer: Answer) =>
  async (request: HttpRequest, ctx: Ctx): Promise<HttpResponse | JsonRecord> => {
    const value = await answer(request, ctx).catch((error: unknown) => {
      if (isGone(error) || refused(error) || isChordError(error, "invalid") || isChordError(error, "gone")) return undefined;
      throw error;
    });
    return value ?? { kind: "json", status: 404, value: { error: NOT_THERE } };
  };

export const linkRoutes = (kinds: Kinds, origins: () => readonly string[], server: () => string | undefined) => ({
  // All that is below, so that no id has another answer.
  "GET /things/*": orNotThere((request, ctx) => thingHome(request.path.slice(`${BASE}/things/`.length), kinds, ctx)),
  "GET /things/:thing/mention": orNotThere((request, ctx) => chipFor(request.params.thing ?? "", request.query.get("session"), kinds, server, ctx)),
  "POST /links/resolve": orNotThere(async (request, ctx) => {
    const { url } = ((await request.json()) ?? {}) as { url?: unknown };
    const target = typeof url === "string" ? targetIn(url, origins()) : undefined;
    const link = target && (await linkTo(target, server(), ctx));
    return link === undefined ? undefined : { link };
  }),
});
