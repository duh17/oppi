// A part of a chat in plain text, who said what, from the chat's file: for other plugins (`../contract.ts`).

import type { Context } from "@earendil-works/pi-roam/v1";
import { inputAuthor } from "@earendil-works/pi-roam/v1/harness";
import { type ChatData, ChatEntry } from "@earendil-works/pi-roam/v1/sessions";
import type { Part, Stored } from "../archived/files.ts";
import { askLate } from "../archived/reader.ts";
import type { Entry, JsonRecord } from "../core/oppi.js";
import { cardOf, failedAnswer, wordsIn } from "../phone/cards.ts";
import { cut, mended } from "../phone/text.ts";
import { refusal } from "./rights.ts";
import type { Part as Answer, Message, Read } from "../contract.ts";

const COUNT = 20;
/** The most characters of one answer, of one message in it, and of one call's input or output. */
const ALL = 60_000;
const ONE = 20_000;
const CALL = 3_000;
/** Entries of one read of the file and their weight, and how many reads one question takes: a turn can have hundreds without a word. */
const PAGE = 100;
const PAGE_BYTES = 2 * 1024 * 1024;
const PAGES = 10;

const cutTo = (text: string, most: number) => (text.length > most ? `${cut(text, most)}… (cut: ${text.length - most} more characters)` : text);
const timeOf = (entry: Pick<Entry, "model">) => entry.model?.[0]?.timestamp;
const partsOf = (content: unknown) => (typeof content === "string" ? [{ type: "text", text: content }] : Array.isArray(content) ? (content as JsonRecord[]) : []);
const textOf = (content: unknown) => partsOf(content).flatMap(({ type, text }) => (type === "text" ? [String(text)] : type === "image" ? ["[picture]"] : [])).join("\n\n");

/** Names entry `entry` with the time of its message, so that one which has another by now, after a restore, isn't taken for it. */
export const markOf = (entry: number, at: unknown) => `${entry}.${Number(at) || 0}`;
const AGAIN = "This chat has changed since. Read it again without `around` and `cursor`.";

/** What entry `entry` says; undefined for one that says nothing to read. The agent's thinking isn't given. */
function messageOf(entry: Entry, tools: boolean): Message | undefined {
  const [message] = entry.model ?? [];
  const of = (by: string, text: string, at: unknown = message?.timestamp) => (text.trim() === "" ? undefined : { message: markOf(entry.id, timeOf(entry)), by, at: (Number(at) || 0) as Message["at"], text: cutTo(text.trim(), ONE) });
  const author = inputAuthor(entry);
  if (author !== undefined) {
    const by = { person: "", agent: "agent of another session: ", subagent: "subagent: ", conversation: "agent of this session: ", plugin: "plugin: " }[author.kind];
    return of(`${by}${author.name}`, wordsIn(entry));
  }
  if (message?.role === "assistant") {
    const failure = failedAnswer(entry);
    const calls = tools ? partsOf(message.content).flatMap(({ type, name, arguments: args }) => (type === "toolCall" ? [`[calls ${String(name)}: ${cutTo(JSON.stringify(args), CALL)}]`] : [])) : [];
    return of("the chat's agent", [textOf(message.content), ...calls, ...(failure ? [`[the answer failed: ${failure}]`] : [])].filter(Boolean).join("\n\n"));
  }
  if (message?.role === "toolResult") return tools ? of(`tool ${String(message.toolName)}`, cutTo(textOf(message.content), CALL)) : undefined;
  if (entry.kind === ChatEntry.kind) {
    const { author: writer, said, sentAt } = entry.data as ChatData;
    return of(`${writer.name}, to the people in the chat`, said, sentAt);
  }
  const card = cardOf(entry, () => undefined);
  return card && of("Pi Roam", [card.title, card.body].filter(Boolean).join(": "), card.at);
}

type Where = { readonly session: string; readonly conversation: string };
/** `end`: the last entry read, when there is more after it. */
type Some = { readonly messages: readonly Message[]; readonly end: Entry | undefined };

/** Up to `count` messages before entry `from`, or after it, in reading order. */
async function side(back: boolean, where: Where, from: number, count: number, room: number, tools: boolean, ctx: Context): Promise<Some> {
  const messages: Message[] = [];
  let end: Entry | undefined;
  let size = 0;
  const done = (more: boolean): Some => ({ messages: back ? messages.reverse() : messages, end: more ? end : undefined });
  for (let pages = 0; pages < PAGES; pages += 1) {
    const limits = { ...where, limit: PAGE, bytes: PAGE_BYTES };
    const at = end?.id ?? from;
    const part: Part = back ? await askLate("page", { ...limits, before: at }, ctx) : await askLate("next", { ...limits, after: at }, ctx);
    for (const entry of (back ? part.entries.toReversed() : part.entries) as Stored[] as Entry[]) {
      const message = messageOf(entry, tools);
      if (message !== undefined) {
        if (messages.length === count || (messages.length > 0 && size + message.text.length > room)) return done(true);
        size += message.text.length;
        messages.push(message);
      }
      end = entry;
    }
    if (!part.more) return done(false);
  }
  return done(true);
}

/** The entry that `mark` names, still the same one in this very conversation. */
async function entryAt(where: Where, mark: string, ctx: Context): Promise<number> {
  const id = Number(mark.split(".")[0]);
  if (Number.isSafeInteger(id) && id > 0) {
    const [entry] = (await askLate("page", { ...where, before: id + 1, limit: 1, bytes: PAGE_BYTES }, ctx)).entries as Stored[] as Entry[];
    if (entry?.id === id && markOf(id, timeOf(entry)) === mark) return id;
  }
  throw refusal(AGAIN);
}

/** A cursor names its chat, its direction and the last entry read. */
const cursorOf = (chat: string, back: boolean, { id, model }: Entry) => Buffer.from(JSON.stringify([chat, back, markOf(id, timeOf({ model: model ?? [] }))])).toString("base64url");
function openCursor(chat: string, cursor: string): { back: boolean; mark: string } {
  try {
    const [of, back, mark] = JSON.parse(Buffer.from(cursor, "base64url").toString()) as unknown[];
    if (of === chat && typeof back === "boolean" && typeof mark === "string") return { back, mark };
  } catch {
    // None of ours.
  }
  throw refusal(AGAIN);
}

/** The part of a conversation that `asked` is about. */
export async function partOf(where: Where, { chat, around, cursor, last = COUNT, tools = false }: Read, ctx: Context): Promise<Omit<Answer, "chat">> {
  const answer = (older: Some | undefined, newer: Some | undefined) => ({
    messages: mended([...(older?.messages ?? []), ...(newer?.messages ?? [])]),
    ...(older?.end ? { earlier: cursorOf(chat, true, older.end) } : {}),
    ...(newer?.end ? { later: cursorOf(chat, false, newer.end) } : {}),
  });
  if (cursor !== undefined) {
    const { back, mark } = openCursor(chat, cursor);
    const some = await side(back, where, await entryAt(where, mark, ctx), last, ALL, tools, ctx);
    return back ? answer(some, undefined) : answer(undefined, some);
  }
  if (around === undefined) return answer(await side(true, where, Number.MAX_SAFE_INTEGER, last, ALL, tools, ctx), undefined);
  const id = await entryAt(where, around, ctx);
  const half = Math.ceil(last / 2);
  return answer(await side(true, where, id + 1, half, ALL / 2, tools, ctx), await side(false, where, id, half, ALL / 2, tools, ctx));
}
