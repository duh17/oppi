// What a phone's message carries beside its words, in Roam's text and back out of it: comments on passages, and the files
// picked with "@". Everything read here is somebody's text, a million characters of it or more: plain string calls, once
// through.

import type { SentMention } from "@earendil-works/pi-roam/v1/harness";
import { type MentionPart, mentionPart } from "@earendil-works/pi-roam/v1/mentions";
import { type PromptContextItem, promptContextPlace, readPromptContext } from "../core/oppi.js";
import { type Comments, CommentsMention } from "./comments.ts";

/** Roam's file mention type. */
export const FILE_MENTION = "pi.files.file";

/** Roam's skill mention type: a skill, by its name where the conversation works (`pi.prompt.skill`). */
export const SKILL_MENTION = "pi.prompt.skill";

/** Comments as a person would write them under a message: where, the passage quoted, then what they say of it. */
export function commentsText(items: readonly PromptContextItem[]): string {
  // Every line that is not the person's own is quoted: none can pass for their words.
  const quoted = (text = "") => (text.trim() ? text.split(/\r\n|\r|\n/).map((line) => (line ? `> ${line}` : ">")) : []);
  return items
    .map(({ quote, anchor, note, ...item }) => {
      const link = item.url && (item.path || item.label) ? ` ${item.url}` : "";
      const passage = [quoted(quote), quoted(anchor)].filter((lines) => lines.length > 0);
      return [`On ${promptContextPlace(item)}${link}:`, ...passage.flatMap((lines, index) => (index > 0 ? [">", ...lines] : lines)), ...(note?.trim() ? ["", note] : [])].join("\n");
    })
    .join("\n\n");
}

/** The parts of a message that say `items`: Roam's page draws lines after `>` as quotes. `apart`: only in the mention. */
export function commentParts(items: readonly PromptContextItem[], apart: boolean): readonly [MentionPart & { readonly subject: Comments }, string] {
  const text = commentsText(items);
  const label = items.length === 1 ? "1 comment" : `${items.length} comments`;
  const subject: Comments = { items, text, ...(apart ? { apart } : {}) };
  return [mentionPart(CommentsMention, subject as never, label) as never, apart ? "" : `\n\n${text}`];
}

export type Placed = Pick<SentMention, "type" | "subject" | "label" | "at" | "end" | "outcome">;
export type Said<M extends Placed = Placed> = { readonly text: string; readonly mentions: readonly M[] };

/** `said` without its text from `at` to `end` and the mentions there. */
function without<M extends Placed>({ text, mentions }: Said<M>, at: number, end: number): Said<M> {
  const moved = mentions.flatMap((mention) =>
    mention.at < at ? [mention] : mention.at < end ? [] : [{ ...mention, at: mention.at - (end - at), end: mention.end - (end - at) }],
  );
  return { text: text.slice(0, at) + text.slice(end), mentions: moved };
}

/** What a comments mention holds, when its data is sound and says what its text says; anyone who may send can write one. */
function commentsIn(subject: unknown): { readonly items: readonly PromptContextItem[]; readonly text: string; readonly apart: boolean } | undefined {
  try {
    const { items: given, text, apart } = subject as Comments;
    const items = readPromptContext(given);
    return items !== undefined && commentsText(items) === text ? { items, text, apart: apart === true } : undefined;
  } catch {
    return undefined;
  }
}

/**
 * The comments `said` carries, taken out of its text. What the phone shows, cards and text together, holds every word the
 * agent read: comments stay text when their data isn't sound, when their text was changed on the computer since, or when
 * anything else is mentioned within it. `unshown`: the words an agent got from a mention alone that make no card;
 * `alone`: all words that stand in a mention alone. `astray`: a mention was not where it says; its words stay words.
 */
export function takeComments<M extends Placed>({ text, mentions }: Said<M>): { readonly said: Said<M>; readonly comments: readonly PromptContextItem[]; readonly unshown: readonly string[]; readonly alone: readonly string[]; readonly astray: boolean } {
  const comments: PromptContextItem[] = [];
  const unshown: string[] = [];
  const alone: string[] = [];
  let before = 0;
  const placed = mentions
    .toSorted((one, other) => one.at - other.at)
    .filter(({ at, end, label }) => {
      const there = at >= before && text.slice(at, end) === `@${label}`;
      if (there) before = end;
      return there;
    });
  let left: Said<M> = { text, mentions: placed };
  /** Where the mention after this one begins. From the last, so the earlier positions stay right. */
  let next = text.length;
  for (const mention of [...mentions.filter((each) => !placed.includes(each)), ...placed.toReversed()]) {
    const { type, subject, at, end, outcome } = mention;
    const isPlaced = placed.includes(mention);
    if (type === CommentsMention.name) {
      const held = commentsIn(subject);
      const whole = held && !held.apart ? `\n\n${held.text}` : "";
      const given = apartText(subject);
      if (given !== undefined) alone.unshift(given);
      if (held && isPlaced && end + whole.length <= next && text.startsWith(whole, end) && (given === undefined || outcome === "expanded")) {
        left = without(left, at, end + whole.length);
        comments.unshift(...held.items);
      } else if (given !== undefined && (outcome === "expanded" || outcome === "cut")) unshown.unshift(given);
    }
    if (isPlaced) next = at;
  }
  return { said: left, comments, unshown, alone, astray: placed.length < mentions.length };
}

/** The text a comments mention gives the agent itself, sound or not; undefined when the message has it. */
function apartText(subject: unknown): string | undefined {
  const { text, apart } = (subject ?? {}) as Partial<Comments>;
  return apart === true && typeof text === "string" ? text : undefined;
}

/** Whether a file mention's words are its path, not the name of an upload: said again, they may find the file. */
export function isPath({ type, subject, label }: Pick<Placed, "type" | "subject" | "label">): boolean {
  const path = (subject as { readonly path?: unknown } | null)?.path;
  // Windows spells it with the other slash.
  const plain = (each: string) => each.replaceAll("\\", "/");
  return type === FILE_MENTION && typeof path === "string" && plain(path).endsWith(`/${plain(label.endsWith("/") ? label.slice(0, -1) : label)}`);
}

/** How the app names the files picked with "@": this line at the end of its text, then a line for each. */
const FILES = "Referenced workspace files:";

/** The app's message in its words and the files it picked. */
export function pickedFiles(message: string): { readonly text: string; readonly files: readonly string[] } {
  const none = { text: message, files: [] };
  const end = message.trimEnd().length;
  const files: string[] = [];
  /** The line that ends at `to`, and where it starts. */
  const lineTo = (to: number) => {
    const from = message.lastIndexOf("\n", to - 1) + 1;
    return { from, line: message.slice(from, to) };
  };
  for (let to = end; to > 0; ) {
    const { from, line } = lineTo(to);
    if (line.startsWith("- ")) files.push(line.slice(2).trim());
    else {
      if (line !== FILES || files.length === 0) return none;
      if (from === 0) return { text: "", files: files.reverse() };
      const above = lineTo(from - 1);
      return above.line.trim() === "" ? { text: message.slice(0, Math.max(0, above.from - 1)), files: files.reverse() } : none;
    }
    to = from - 1;
  }
  return none;
}

/** `text` with `files` named as the app names them, which shows them below the message. */
export const withPickedFiles = (text: string, files: readonly string[]): string =>
  files.length === 0 ? text : [...(text ? [text, ""] : []), FILES, ...files.map((file) => `- ${file}`)].join("\n");

/**
 * The files `said` mentions by their paths in a last paragraph of their own, one a line, taken out of its text. Not when
 * one is a picture (`isPicture`), which the chat shows.
 */
export function takePickedFiles<M extends Placed>(
  said: Said<M>,
  isPicture: (name: string) => boolean,
): { readonly said: Said<M>; readonly files: readonly string[]; readonly mentions: readonly M[] } {
  const { text, mentions } = said;
  const gap = text.lastIndexOf("\n\n");
  const at = gap < 0 ? 0 : gap + 2;
  const last = mentions.filter((mention) => mention.at >= at);
  const files = last.map(({ label }) => label);
  const picked = last.every((mention) => isPath(mention) && !isPicture(mention.label)) && text.slice(at).trimEnd() === files.map((file) => `@${file}`).join("\n");
  return files.length > 0 && picked ? { said: without(said, Math.max(0, gap), text.length), files, mentions: last } : { said, files: [], mentions: [] };
}
