// A thing that a chat is about: what the app draws for one, as a chip before it is sent and as a card after, and the app's
// chip as Roam's own mention of it, which gives the agent what Roam gives with one (for a board its picture and items).

import type { Ctx, TargetThing } from "@earendil-works/pi-roam/v1";
import { drawnInput, inputMentions } from "@earendil-works/pi-roam/v1/harness";
import { type MentionPart, mentionPart, thingMentionType } from "@earendil-works/pi-roam/v1/mentions";
import type { Entry, JsonRecord } from "../core/oppi.js";
import { attachmentId } from "./entries.ts";
import { ID, type Kinds, named, wordOf } from "./items.ts";
import { thingLink } from "./link-to.ts";
import { agentsRead, type OpenSession } from "./session.ts";
import { cut } from "./text.ts";

export type Chip = { readonly title: string; readonly symbol: string; readonly type: string; readonly link: string };
/** `still`: a picture of the thing as it was then, an attachment of the chat it is in. */
export type ThingCard = Chip & { readonly still?: string };

/** What a chat's things are drawn by. */
export type ChatThings = Kinds & { /** This Pi's fingerprint. */ readonly server: () => string | undefined };

export const chipOf = (kind: string, thing: string, title: string, things: ChatThings): Chip => ({
  title,
  symbol: things.displays.value.get(kind)?.value.symbol ?? "doc",
  type: wordOf(kind, things),
  link: thingLink(thing, things.server()),
});

const record = (value: unknown) => (typeof value === "object" && value !== null ? (value as JsonRecord) : {});
/** Whether a content block is a picture. Roam's feed has those of a mention emptied, each in its place. */
const isPicture = (block: unknown) => record(block).type === "image" || record(record(block).emptied).type === "image";

/** The things a person's message `entry` mentions, each once, in its order. */
export function mentionedThings(entry: Entry, things: ChatThings): readonly ThingCard[] {
  const mentions = inputMentions(entry);
  const content = entry.model?.[0]?.content;
  const blocks = Array.isArray(content) ? content : [];
  // What Roam gave the agent with each stands at the message's end, in their order.
  let at = blocks.length - mentions.reduce((sum, mention) => sum + mention.blocks, 0);
  const cards = new Map<string, ThingCard>();
  for (const { type, subject, label, blocks: count } of mentions) {
    const from = at;
    at += count;
    const { thing } = record(subject);
    if (typeof thing !== "string" || !ID.test(thing) || cards.has(thing)) continue;
    const picture = blocks.findIndex((block, index) => index >= from && index < at && isPicture(block));
    cards.set(thing, { ...chipOf(type, thing, label, things), ...(picture < 0 ? {} : { still: attachmentId({ kind: "image", entry: entry.id, message: 0, part: picture }) }) });
  }
  return [...cards.values()];
}

/**
 * The thing whose page a person sent something from (a part of a board, a widget's answer, comments on a document). Its
 * plugin's entry says which under the last word of its kind's name, as each of Roam's own does.
 */
export function sentThing(entry: Entry, things: ChatThings): ThingCard | undefined {
  const drawn = drawnInput(entry);
  if (drawn === undefined) return undefined;
  const plugin = entry.kind.slice(0, entry.kind.lastIndexOf(".") + 1);
  const { name, ...data } = record(drawn.data);
  for (const kind of things.kinds.value.keys()) {
    const thing = kind.startsWith(plugin) ? data[kind.slice(plugin.length)] : undefined;
    if (typeof thing === "string" && ID.test(thing)) return chipOf(kind, thing, typeof name === "string" && name !== "" ? name : wordOf(kind, things), things);
  }
  return undefined;
}

/** Roam reads the first 20 mentions of a message. */
const MOST = 20;
const LINK = /^oppi:\/\/thing\/([\w-]{1,64})(?:\?server=([^&#]+))?$/;
type Asked = { readonly thing: string; readonly title: string };

/** The things a message's `mentions` name, each a chip as the app was given it. A wrong one throws, or a message would go without what it is about. */
export function askedThings(mentions: unknown, server: string | undefined): readonly Asked[] {
  if (mentions === undefined) return [];
  if (!Array.isArray(mentions)) throw new Error("`mentions` must be a list.");
  if (mentions.length > MOST) throw new Error(`A message can carry ${MOST} things at most.`);
  const asked = new Map<string, Asked>();
  for (const each of mentions) {
    const { link, title } = record(each);
    const [, thing, pi] = LINK.exec(String(link)) ?? [];
    if (thing === undefined) throw new Error("A mention needs the `link` of a thing.");
    const words = typeof title === "string" && title.trim() !== "" ? cut(title.trim(), 100) : "Something";
    if (pi !== undefined && pi !== server) throw new Error(`“${words}” is on another Pi. Take it out of the message to send it.`);
    asked.set(thing, { thing, title: words });
  }
  return [...asked.values()];
}

const mentionOf = ({ kind, workspace, thing, name }: TargetThing, displays: Pick<Kinds, "displays">): MentionPart => mentionPart(thingMentionType({ name: kind }), { workspace, thing }, name || wordOf(kind, displays));

/** Refuses the first of `things` that the agents of chat `open` get nothing of: Roam would send it, and tell them alone. */
export async function requireReadable(open: Pick<OpenSession, "session" | "conversation">, things: readonly TargetThing[], displays: Pick<Kinds, "displays">, ctx: Ctx): Promise<void> {
  const mentions = things.map((row) => mentionOf(row, displays));
  const at = (await agentsRead(open, mentions, ctx)).indexOf(false);
  if (at >= 0) throw new Error(`This chat's agents can't read “${cut(mentions[at]!.label, 100)}”: Pi Roam gives them nothing of its kind, or they have no right to it.`);
}

/** Those things as Roam's mentions, for a message to chat `open`: as they are now, and only while the person may see them and its agents may read them. */
export async function thingMentions(asked: readonly Asked[], open: Pick<OpenSession, "session" | "conversation">, displays: Pick<Kinds, "displays">, ctx: Ctx): Promise<readonly MentionPart[]> {
  if (asked.length === 0) return [];
  const rows = (await Promise.all(asked.map(({ thing }) => named(thing, ctx)))).map((found, index) => {
    if (found === undefined) throw new Error(`“${asked[index]!.title}” isn't there any more, or you can't see it. Take it out of the message to send it.`);
    return found.row;
  });
  await requireReadable(open, rows, displays, ctx);
  return rows.map((row) => mentionOf(row, displays));
}
