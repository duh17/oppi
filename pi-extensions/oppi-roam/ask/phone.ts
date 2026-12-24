// A question as the app's own Ask card (`extension_ui_request`, method `ask`), and the card's answer back: for our kind
// and for Roam's own question. The app draws a card's `question`, `context` and an option's `detail` as Markdown.

import { checkValue, type RequestView } from "@earendil-works/pi-roam/v1";
import { Marked } from "@earendil-works/pi-roam/v1/server";
import type { JsonRecord } from "../core/oppi.js";
import { aboutFile, Ask, type AskAnswer, type AskFile, type AskInput, HEADLINE_MAX, kindOf, nameOf, type OneAnswer } from "./contract.ts";
import { plain, READING, readsAsWritten, safeMarkdown, surplusRow, wordsIn } from "./markdown.ts";

/** What `view` asks when it is of our kind; undefined for any other. */
export const askOf = ({ type, input }: RequestView): AskInput | undefined => (type === Ask.name && checkValue(Ask.input, input) === undefined ? (input as unknown as AskInput) : undefined);

/** A first step no file of a session has: what follows names an option's file by its question (`askedFile`). */
export const ASKED_FOLDER = ".oppi-asked";

const marked = new Marked(READING);
/** An agent's context, for a screen that opens (`files`) or can't open the session's files. */
export const contextMarkdown = (text: string, files: boolean): string => safeMarkdown(marked.lexer(text), { files });
const isPlain = (text: string) => readsAsWritten(marked.Lexer.lexInline(text, marked.defaults), text);

/** Why `input` can't be asked so, in words for the agent: something in it nobody would see as it is written. */
export function wordsTrouble({ questions }: AskInput): string | undefined {
  for (const { headline, context } of questions) {
    if (!isPlain(headline)) return `The headline ${JSON.stringify(headline)} is plain text: leave its Markdown out.`;
    const row = context && surplusRow(marked.lexer(context));
    if (row) return `This row of the table in the context of ${JSON.stringify(headline)} has more cells than the table's head, and the last would not show: ${row}`;
  }
  return undefined;
}

/** What makes a line more than words: a fence, a quote, a list, a heading, a table, a rule or HTML. */
const OPENS_BLOCK = /^(?:```|~~~|:::|\$\$|---|\*\*\*|[>#|<]|[-*+]\s|\d+[.)]\s|(?:[-*_]\s*){3,}$)/;
/** Roam's question has one text: its first line leads when it is a short one of words and more follows. It stays as it is. */
function split(text: string): { question: string; rest?: string } {
  const all = text.trim();
  const end = all.indexOf("\n");
  const first = all.slice(0, end).trim();
  return end < 0 || !leads(first) ? { question: all } : { question: first, rest: all.slice(end).trim() };
}
const leads = (line: string) => line.length <= HEADLINE_MAX && !OPENS_BLOCK.test(line);

/** Roam's question for a title, which has no Markdown, and what comes under it. */
export function titleOf(text: string): { readonly title: string; readonly rest?: string } {
  const { question, ...rest } = split(text);
  return { title: wordsIn(marked.Lexer.lexInline(question, marked.defaults), question), ...rest };
}
/** Whether an agent's question has a first line, or is one, that can stand as a headline without its Markdown. */
export function hasHeadline(text: string): boolean {
  const { question } = split(text);
  return !question.includes("\n") && leads(question);
}
/** Row `id` of a page with an agent's text: formatted, or as it was written where a table's last cells would not show. */
export function textRow(id: string, text: string): JsonRecord {
  const tokens = marked.lexer(text);
  return surplusRow(tokens) ? { kind: "text", id, text, selectable: true } : { kind: "markdown", id, markdown: safeMarkdown(tokens, { files: false }) };
}
/** What a page asks, as one document: `headline` (Markdown), and `text` under it. */
export function headed(id: string, headline: string, text = ""): JsonRecord[] {
  const { markdown, ...row } = textRow(id, text);
  const first = `<strong>${headline}</strong>`;
  return markdown === undefined ? [{ kind: "markdown", id: `${id}headline`, markdown: first }, row] : [{ ...row, markdown: [first, markdown].filter(Boolean).join("\n\n") }];
}
/** Roam's question on a page of its own. */
export function questionRows(text: string): JsonRecord[] {
  const { question, rest } = split(text);
  return !question.includes("\n") && leads(question) ? headed("question", contextMarkdown(question, false), rest) : [textRow("question", question)];
}

const idOf = (at: number) => `q${at}`;

/** The card of Roam's own question, asked at `at`. */
export function questionCard({ question: text, choices = [] }: { readonly question: string; readonly choices?: readonly string[] }, why: string, at?: number): JsonRecord {
  const { question, rest = "" } = split(text);
  const context = [rest, why.trim()].filter(Boolean).join("\n\n");
  return {
    method: "ask",
    allowCustom: choices.length === 0,
    questions: [{ id: idOf(0), question, ...(context ? { context } : {}), options: choices.map((label) => ({ value: label, label })), ...(at === undefined ? {} : { at }) }],
  };
}

/** An option's own page: its picture, or a link that opens the file in the app's viewer. */
function pageOf(label: string, file: AskFile, path: string): string {
  return kindOf(file) === "Picture" ? `![${plain(label)}](${path})` : `[Open ${plain(nameOf(file))}](${path})\n\n${plain(aboutFile(file))}`;
}

/** An address of `ASKED_FOLDER` in a Markdown link. */
const addressOf = (...steps: (string | number)[]) => [ASKED_FOLDER, ...steps].map((step) => encodeURIComponent(step).replace(/[()]/g, (mark) => `%${mark.charCodeAt(0).toString(16)}`)).join("/");

/** File `file` of option `option` as the app reads and names it. */
export const cardFile = (request: string, question: number, option: number, file: AskFile): JsonRecord => ({
  kind: kindOf(file).toLowerCase(),
  name: nameOf(file),
  size: file.size,
  path: [ASKED_FOLDER, request, question, option, nameOf(file)].join("/"),
});

/** The same file for a page (`ScreenArtifact`): read by its path from the chat's folder. */
export function optionArtifact(request: string, question: number, option: number, file: AskFile, session: string): JsonRecord {
  const { path, ...rest } = cardFile(request, question, option, file);
  return { file: path, session, ...rest };
}

/** The card of request `request` of our kind, asked at `at`; `trouble`: why the answer sent last wasn't taken. */
export const askCard = (request: string, { questions }: AskInput, { at, trouble }: { readonly at?: number; readonly trouble?: string } = {}): JsonRecord => ({
  method: "ask",
  allowCustom: true,
  questions: questions.map(({ headline, context, options, several }, place) => ({
    id: idOf(place),
    // The app says it as it is in an alert and to VoiceOver, and draws it as Markdown on the card.
    question: isPlain(headline) && !OPENS_BLOCK.test(headline.trim()) ? headline : plain(headline),
    ...contextOf(trouble && options.some(({ file }) => file) ? `<strong>${plain(trouble)}</strong>` : "", context?.trim() ? contextMarkdown(context, true) : ""),
    ...(several ? { multiSelect: true } : {}),
    options: options.map(({ label, why, recommended, file }, index) => {
      const description = optionWords({ why, recommended, file });
      return {
        value: label,
        label,
        // All in one line, and a page of its own for the file: for an app that reads none of the fields below.
        ...(description ? { description } : {}),
        ...(file ? { detail: pageOf(label, file, addressOf(request, place, index, nameOf(file))) } : {}),
        ...(recommended || file ? { why: why ?? "" } : {}),
        ...(recommended ? { recommended } : {}),
        ...(file ? { file: cardFile(request, place, index, file) } : {}),
      };
    }),
    ...(at === undefined ? {} : { at }),
  })),
});
const contextOf = (...parts: readonly string[]) => {
  const context = parts.filter(Boolean).join("\n\n");
  return context ? { context } : {};
};
/** What stands under an option: "Recommended · Reads best when small". */
export function optionWords({ why, recommended, file }: Pick<AskInput["questions"][number]["options"][number], "why" | "recommended" | "file">): string {
  return [recommended && "Recommended", why, file && kindOf(file) !== "Picture" && `${nameOf(file)} · ${aboutFile(file)}`].filter(Boolean).join(" · ");
}

/** What the card's `value` says for each question's id: an option's value, several, words, or picks with a remark. */
function said(value: string): JsonRecord {
  try {
    const answers: unknown = JSON.parse(value);
    if (typeof answers === "object" && answers !== null) return answers as JsonRecord;
  } catch {
    // Refused below, in words.
  }
  throw new Error("The answer can't be read.");
}

/** The answer to Roam's own question; undefined when the card was sent with none. */
export function questionAnswer(value: string): string | undefined {
  const text = said(value)[idOf(0)];
  return typeof text === "string" ? text : undefined;
}

/** The answer to a question of our kind; undefined when the card was sent with none. */
export function askAnswer({ questions }: AskInput, value: string): AskAnswer | undefined {
  const all = said(value);
  if (Object.keys(all).length === 0) return undefined;
  return {
    answers: questions.map(({ options }, at): OneAnswer => {
      const answer = all[idOf(at)];
      const offered = options.map(({ label }) => label);
      // The app sends several in the order of the alphabet: here in that of the question.
      const inOrder = (picks: readonly unknown[]) => picks.map(String).sort((a, b) => offered.indexOf(a) - offered.indexOf(b));
      if (Array.isArray(answer)) return { picked: inOrder(answer) };
      // Picks with a remark (`capabilities.askAnswers`).
      if (typeof answer === "object" && answer !== null) {
        const { picked, remark } = answer as JsonRecord;
        const words = String(remark ?? "").trim();
        return { picked: inOrder(Array.isArray(picked) ? picked : []), ...(words ? { remark: words } : {}) };
      }
      if (typeof answer !== "string" || answer.trim() === "") return { picked: [] };
      return offered.includes(answer) ? { picked: [answer] } : { picked: [], remark: answer.trim() };
    }),
  };
}
