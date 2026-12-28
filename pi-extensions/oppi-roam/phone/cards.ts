// What a chat holds that is nobody's typed words, as the app's cards: an answer that failed, a settled question, a
// plugin's news, comments sent from a page. Their stored messages are written for the agent, often as data; shown as they
// are, they would read as the person's own. Another agent's or a plugin's message has a card of its own (`senders.ts`).

import type { RequestView } from "@earendil-works/pi-roam/v1";
import { drawnInput, inputAuthor, saidParts } from "@earendil-works/pi-roam/v1/harness";
import { type ChatData, ChatEntry } from "@earendil-works/pi-roam/v1/sessions";
import { type AskAnswer, type AskInput, answerWords } from "../ask/contract.ts";
import { askOf, cardFile } from "../ask/phone.ts";
import type { Entry, JsonRecord } from "../core/oppi.js";
import { headlineOf, isGrant } from "../inbox/grants.ts";
import { ELSEWHERE, questionOf } from "../inbox/requests.ts";

export type Card = { readonly title: string; readonly body?: string; readonly status?: string; readonly accent?: "error"; readonly answers?: readonly JsonRecord[]; readonly actions?: readonly JsonRecord[]; readonly at: number };
/** What a request was about, by its id; undefined when it can't be read. */
export type About = (request: string) => RequestView | undefined;

const record = (value: unknown) => (typeof value === "object" && value !== null ? (value as JsonRecord) : {});
const words = (value: unknown) => (typeof value === "string" ? value.trim() : "");
const textOf = (parts: unknown) =>
  typeof parts === "string" ? parts : Array.isArray(parts) ? (parts as JsonRecord[]).flatMap(({ type, text }) => (type === "text" ? [String(text)] : [])).join("\n\n") : "";
const messageOf = (entry: Entry) => entry.model?.[0];
const timeOf = (entry: Entry) => Number(messageOf(entry)?.timestamp ?? 0) || 0;

/** Roam's words for an answer that failed (`plugins/transcript/messages.ts`), a retried one too. */
export const ANSWER_FAILED = "The answer failed";
/** Why answer `entry` failed, in its provider's words; undefined for any other entry. */
export function failedAnswer(entry: Entry | undefined): string | undefined {
  const message = entry && messageOf(entry);
  return message?.role === "assistant" && message.stopReason === "error" ? words(message.errorMessage) || "Its provider didn't say why." : undefined;
}
/** Whether an answer has anything to show: a card in its place would hide it. */
const hasContent = (entry: Entry) =>
  ((messageOf(entry)?.content ?? []) as JsonRecord[]).some(({ type, text, thinking }) => type === "toolCall" || words(text) !== "" || words(thinking) !== "");

const QUESTION = { resolved: "Question answered", declined: "Question declined", expired: "Question expired", closed: "Question closed" } as const;
const REQUEST = { resolved: "Request resolved", declined: "Declined", expired: "Expired", closed: "Closed" } as const;
const settlementOf = (status: unknown): keyof typeof QUESTION => (typeof status === "string" && Object.hasOwn(QUESTION, status) ? (status as keyof typeof QUESTION) : "closed");
/** Who settled it, where the reader is told. */
function byWhom({ outcome, youAnswered }: RequestView): string | undefined {
  if (outcome?.kind !== "resolved") return undefined;
  const name = outcome.answers?.[0]?.name;
  return youAnswered ? "You answered" : name ? `${name} answered` : undefined;
}

export const ASKED = "pi.things.request";
/** The request an entry stands for or tells the end of; the entry itself has only what the agent needs. */
export const requestOf = ({ kind, data }: Entry): string | undefined =>
  kind === ASKED || kind === "pi.things.reply" || kind === "pi.things.request-status" ? words(record(data).request) || undefined : undefined;

/** What was answered to `ask`, for an app that draws an answered question; the card's `body` says the same. */
const answersOf = (request: string, { questions }: AskInput, { answers }: AskAnswer): JsonRecord[] =>
  questions.map(({ headline, options }, at) => {
    const { picked, remark } = answers[at]!;
    const option = picked.length === 1 ? options.findIndex(({ label }) => label === picked[0]) : -1;
    const file = options[option]?.file;
    return { ...(questions.length > 1 ? { question: headline } : {}), picked, ...(remark ? { remark } : {}), ...(file ? { file: cardFile(request, at, option, file) } : {}) };
  });

/**
 * The request asked in `entry`, as it stands now: what a yes may be given to on the phone has its button, by which the app
 * opens the same page as in the Inbox. A question has a card of its own while it waits (`inbox/asks.ts`), and its reply after.
 */
function asked(entry: Entry, about: About): Card | undefined {
  const view = about(requestOf(entry) ?? "");
  if (view === undefined || questionOf(view) || askOf(view)) return undefined;
  const { outcome, why, request, raisedAt } = view;
  const waits = outcome === null && view.canAnswer && !view.youAnswered;
  const grants = isGrant(view);
  const status = waits ? "Waiting for you" : outcome === null ? "Waiting for others" : outcome.kind === "resolved" ? (grants ? "Approved" : "Resolved") : outcome.kind === "closed" && outcome.why === "withdrawn" ? "Withdrawn" : REQUEST[outcome.kind];
  const body = [why, waits && !grants ? ELSEWHERE : ""].filter(Boolean).join("\n\n");
  return { title: headlineOf(view, waits), status, ...(body ? { body } : {}), ...(waits && grants ? { actions: [{ id: request, title: "Review Request", kind: "reviewRequest" }] } : {}), at: raisedAt };
}

/** Whether the request `entry` tells of stands in its chat as such a card. */
export const hasCard = (entry: Entry, about: About): boolean => asked(entry, about) !== undefined;

function settled(entry: Entry, about: About): Omit<Card, "at"> {
  const { request, status, answer } = record(entry.data);
  const view = about(String(request));
  const end = settlementOf(status);
  const ask = view && askOf(view);
  if (view && ask) {
    // Its notice says only that it is settled: the answer is read with the question.
    const answer = view.outcome?.kind === "resolved" ? (view.outcome.result as AskAnswer | undefined) : undefined;
    return { title: view.description, status: byWhom(view) ?? QUESTION[end], ...(answer ? { body: answerWords(ask, answer), answers: answersOf(view.request, ask, answer) } : {}) };
  }
  if (entry.kind === "pi.things.request-status") return view ? { title: view.description, status: REQUEST[end] } : { title: REQUEST[end] };
  const { question: asked, choices } = record(view?.input);
  const question = words(asked);
  const said = end === "resolved" ? words(record(answer).text) : "";
  return { title: question || QUESTION[end], ...(question ? { status: (view && byWhom(view)) ?? QUESTION[end] } : {}), ...(said ? { body: said, ...(question ? { answers: [Array.isArray(choices) && choices.includes(said) ? { picked: [said] } : { picked: [], remark: said }] } : {}) } : {}) };
}

function elevationEnded(data: unknown): string {
  const { place, why, by } = record(data);
  if (why === "expired") return `The agent's Admin at ${place} ended: its time ran out`;
  if (why === "removed") return `The agent's Admin at ${place} ended: the place was deleted`;
  return by ? `${by} took back the agent's Admin at ${place}` : `The agent's Admin at ${place} was taken back`;
}

/**
 * What a person sent from a page of a plugin's (comments on a document or a review, a part of a board), by what its data
 * holds under the usual names; the model's text of it when it has none of them.
 */
function sentFrom(data: unknown, text: string): string {
  const { comments, note } = record(data);
  const lines = (Array.isArray(comments) ? comments : []).map((each) => {
    const { path, line, quote, text, body } = record(each);
    const where = path ? [`${path}${line ? `:${line}` : ""}`] : [];
    const quoted = words(Array.isArray(quote) ? quote.join("\n") : quote);
    return [...where, ...(quoted ? [`“${quoted}”`] : []), words(text) || words(body)].join("\n");
  });
  return [...lines, words(note)].filter(Boolean).join("\n\n") || text;
}

const SPACE = " \t\r\n";
function isJson(text: string): boolean {
  try {
    JSON.parse(text);
    return true;
  } catch {
    return false;
  }
}
/** Words may have a few braces of their own before the data; more, or larger data, is shown as it is. Any plugin's text comes here. */
const DATA_TRIES = 8;
const DATA_MAX = 200_000;
/** `text` without the data it ends with, an object or a list of them, which a plugin writes for the agent after its words. */
export function withoutData(text: string): string {
  const whole = text.trimEnd();
  if (!whole.endsWith("}") && !whole.endsWith("]")) return text;
  /** The end of what stands before `end` but for `these`. */
  const before = (end: number, these: string) => {
    let at = end;
    while (at > 0 && these.includes(whole[at - 1]!)) at -= 1;
    return at;
  };
  let brace = whole.indexOf("{", Math.max(0, whole.length - DATA_MAX));
  for (let tries = 0; brace >= 0 && tries < DATA_TRIES; tries += 1) {
    const list = before(brace, SPACE);
    const start = whole[list - 1] === "[" ? list - 1 : brace;
    if (isJson(whole.slice(start))) return whole.slice(0, before(start, `${SPACE}:`));
    brace = whole.indexOf("{", brace + 1);
  }
  return text;
}

/** What the sender of input `entry` said, without Roam's sender block. */
export function wordsIn(entry: Entry): string {
  const content = messageOf(entry)?.content;
  return textOf(Array.isArray(content) ? saidParts(content as JsonRecord[], entry) : content).trim();
}

/** What a plugin said for no person: the plugin and the name it signs with as Roam stored them, its words, and those shown. */
export type PluginWords = { readonly plugin: string; readonly name: string; readonly words: string; readonly text: string };
/** Undefined for any other entry, and for a plugin's without words, which is a card with its name alone (`cardOf`). */
export function saidByPlugin(entry: Entry): PluginWords | undefined {
  const author = inputAuthor(entry);
  if (author?.kind !== "plugin") return undefined;
  const drawn = drawnInput(entry);
  const said = wordsIn(entry);
  const text = drawn === undefined ? withoutData(said) : sentFrom(drawn.data, withoutData(said));
  return text === "" ? undefined : { plugin: author.plugin, name: (drawn && words(record(drawn.data).name)) || author.name, words: said, text };
}

/** Entry `entry` as a card; undefined for one that is a message or a step, or shows nothing. */
export function cardOf(entry: Entry, about: About): Card | undefined {
  const at = timeOf(entry);
  const failure = failedAnswer(entry);
  if (failure !== undefined) return hasContent(entry) ? undefined : { title: ANSWER_FAILED, body: failure, accent: "error", at };
  if (entry.kind === ASKED) return asked(entry, about);
  if (requestOf(entry) !== undefined) return { ...settled(entry, about), at };
  if (entry.kind === "pi.things.elevation-ended") return { title: elevationEnded(entry.data), at };
  if (entry.kind === ChatEntry.kind) {
    // Between people, not to the agent: it has no message of the agent's.
    const { author, said, sentAt } = entry.data as ChatData;
    return { title: author.name, status: "Chat", body: said, at: sentAt };
  }
  const content = messageOf(entry)?.content;
  const author = inputAuthor(entry);
  const drawn = drawnInput(entry);
  if (author !== undefined && (author.kind !== "person" || drawn !== undefined)) {
    const text = wordsIn(entry);
    if (drawn !== undefined) {
      const name = words(record(drawn.data).name);
      return { title: name || author.name, ...(name ? { status: author.name } : {}), body: sentFrom(drawn.data, withoutData(text)), at };
    }
    return { title: author.name, body: withoutData(text), at };
  }
  if (author !== undefined || messageOf(entry)?.role !== "user" || entry.head !== undefined) return undefined;
  // No input of a person's: Durable's own is what a hook has the agent go on with, any other a plugin's. As Roam names them.
  const text = textOf(content).trim();
  return entry.kind === "pi.user" ? { title: "Agent", body: text, at } : { title: "Someone", body: withoutData(text), at };
}
