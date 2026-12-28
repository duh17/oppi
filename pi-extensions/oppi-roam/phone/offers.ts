// What the app's "+" offers in a chat beside its own: the canvas (`canvas/`), and things other plugins find there or make
// (`docs/plugins.md`, "Offer something in a chat"). Each opens as its own page of Roam's in the app, so without those pages
// there is nothing to offer.

import { BACKGROUND_CONTEXT, checkValue, type ComposeContext, type Ctx, type Host, obj, type PiRoamPrincipal, type RegistryTable, str, ThingsList, until, withAbortSignal, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import type { HttpRequest } from "@earendil-works/pi-roam/v1/server";
import { type JsonRecord, KeyedMutex } from "../core/oppi.js";
import { oppiMobile } from "../plugin.ts";
import { ID, named } from "./items.ts";
import { thingLink } from "./link-to.ts";
import { parseChatId, sessionAt } from "./session.ts";

const Named = obj({
  /** Of its plugin's own, as `acme.recipes.shopping`. */
  id: str({ pattern: "^[a-z0-9][a-z0-9.-]{0,99}$" }),
  title: str({ min: 1, max: 60 }),
  /** An SF Symbol's name. */
  symbol: str({ min: 1, max: 100 }),
  /** The kind of the things it opens. Nobody who may neither make one in the chat nor see one there is offered it. */
  kind: str({ min: 1, max: 200 }),
});
export type ChatOffer = {
  readonly id: string;
  readonly title: string;
  readonly symbol: string;
  readonly kind: string;
  /** Finds its thing in chat `session` or makes it, as the person whose phone it is (`ctx`). One call at a time for a chat. */
  readonly open: (session: string, ctx: Ctx) => Promise<{ readonly thing: string }>;
};
/** The offers by id. Any plugin may contribute an array of them; the first by plugin name keeps an id. */
export const ChatOffers = oppiMobile.registry<readonly ChatOffer[], ReadonlyMap<string, ChatOffer>>("chat-offers", { version: 1 });

/** Composes `ChatOffers`: values come unchecked from other plugins, and a wrong one takes only itself away. */
export function composeOffers(table: RegistryTable<readonly ChatOffer[]>, { report }: ComposeContext): ReadonlyMap<string, ChatOffer> {
  const offers = new Map<string, ChatOffer>();
  for (const { plugin, value } of table.flatMap(({ plugin, value }) => (Array.isArray(value) ? value : [value]).map((each: ChatOffer) => ({ plugin, value: each })))) {
    let wrong: string | undefined;
    try {
      const { id, title, symbol, kind, open } = value;
      wrong = checkValue(Named, { id, title, symbol, kind }) ?? (typeof open === "function" ? undefined : "it has no `open`") ?? (offers.has(id) ? "there is one of this id" : undefined);
      if (wrong === undefined) offers.set(id, { id, title, symbol, kind, open });
    } catch {
      wrong = "reading it throws";
    }
    if (wrong !== undefined) report({ message: `what it offers in chats is no offer: ${wrong}`, plugins: [plugin] });
  }
  return offers;
}

/** Those of `offers` for the person in chat `id`; throws for a chat they may not read. */
async function offeredIn(id: string, offers: Iterable<ChatOffer>, ctx: Ctx): Promise<ChatOffer[]> {
  const chat = await sessionAt(ctx, id);
  const makes: readonly string[] = chat.makes?.value ?? [];
  const isThere = async (kind: string) => {
    const { list } = await ctx.get(ThingsList, { workspace: id as WorkspaceId, kind: kind as never, from: "here" });
    return (await until(list, () => true, ctx)).rows.some(({ letIn, hidden }) => letIn && !hidden);
  };
  const all = [...offers];
  const theirs = await Promise.all(all.map(({ kind }) => makes.includes(kind) || isThere(kind)));
  return all.filter((_, index) => theirs[index]);
}

/** How long a plugin may take to find or make its thing. */
const LONGEST_MS = 15_000;

/** `pages`: whether the app shows Roam's own pages. */
export function offerRoutes({ offers, pages, server, host }: { offers: () => ReadonlyMap<string, ChatOffer>; pages: () => boolean; server: () => string | undefined; host: Pick<Host<PiRoamPrincipal>, "root"> }) {
  const opening = new KeyedMutex();
  const chatOf = ({ params }: HttpRequest) => parseChatId(params.session ?? "").session;
  return {
    "GET /sessions/:session/offers": async (request: HttpRequest, ctx: Ctx): Promise<JsonRecord> => {
      const found = await offeredIn(chatOf(request), pages() ? offers().values() : [], ctx);
      return { offers: found.map(({ id, title, symbol }) => ({ id, title, symbol })) };
    },
    "POST /sessions/:session/offers/:offer": async (request: HttpRequest, ctx: Ctx): Promise<JsonRecord | undefined> => {
      const session = chatOf(request);
      const asked = pages() ? offers().get(request.params.offer ?? "") : undefined;
      const [offer] = await offeredIn(session, asked ? [asked] : [], ctx);
      if (offer === undefined) return undefined;
      // One after another, whoever asks: the second finds what the first made. It goes on when its phone hangs up, for that
      // phone asks again.
      const thing = await opening.withLock(`${session} ${offer.id}`, async () => {
        const limit = AbortSignal.timeout(LONGEST_MS);
        const late = new Promise<never>((_, reject) => limit.addEventListener("abort", () => reject(new Error("This took too long. Try again.")), { once: true }));
        const work = host.root((own) => offer.open(session, own as Ctx), withAbortSignal(limit, BACKGROUND_CONTEXT), { principal: ctx.principal as PiRoamPrincipal });
        return (await Promise.race([work, late]))?.thing;
      });
      if (typeof thing !== "string" || !ID.test(thing) || !(await named(thing, ctx))) throw new Error(`${offer.title} didn't open. Try again.`);
      return { link: thingLink(thing, server()) };
    },
  };
}
