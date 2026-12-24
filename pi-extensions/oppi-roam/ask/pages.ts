// An agent's question on the phone's Inbox, in Oppi's page vocabulary. A pick of two or three is answered by a tap: in the
// list when all of it fits there, else on its page. For any other a tap on its page marks and Send sends. What a page can't
// show (pictures, files) is on the card in the chat, a link away.

import type { JsonRecord } from "../core/oppi.js";
import { aboutFile, type AskAnswer, type AskInput, type AskOption, type AskQuestion, isAnswered, nameOf } from "./contract.ts";
import { plain } from "./markdown.ts";
import { headed, optionWords, textRow } from "./phone.ts";

const SHORT_CONTEXT = 200;
/** The app cuts an item's title after two lines on a phone; a Chinese character is as wide as two letters. */
const SHORT_HEADLINE = 45;
const SHORT_OPTIONS = 3;

/** Whether a question's headline and what comes under it are read whole in the list. */
export const fitsList = (headline: string, context = ""): boolean =>
  headline.replace(/[\u2e80-\uffff]/g, "xx").length <= SHORT_HEADLINE && context.length <= SHORT_CONTEXT && !/^\s*(?:\||```)/m.test(context);

/** The one question of `ask` when a tap can answer it: a pick of two or three, none with a file. */
const tapOf = ({ questions: [one, ...more] }: AskInput) =>
  one && !more.length && !one.several && one.options.length > 1 && one.options.length <= SHORT_OPTIONS && !one.options.some(({ file }) => file) ? one : undefined;

const note = (id: string, text: string): JsonRecord => ({ kind: "text", id, text, style: "footnote", tone: "secondary" });
const OWN_WORDS = "Answer in your own words…";
/** The part of a page's name that has the form also where a tap can answer. */
export const FORM = "form";
type Id = (what: string | number) => string;

/** A button for each option, its reason under it, then the way to the form `page` names. */
const buttons = (options: readonly AskOption[], id: Id, page: string): JsonRecord[] => [
  ...options.flatMap((option, at) => {
    const words = optionWords(option);
    return [{ kind: "button", id: id(at), title: option.label, action: "answer" }, ...(words ? [note(id(`why${at}`), words)] : [])];
  }),
  { kind: "item", id: id("more"), title: OWN_WORDS, push: `${page}:${FORM}` },
];

/** What opens the page of a question the list has no room for. */
function opensWith({ questions }: AskInput): string {
  const [{ options, several }] = questions as [AskQuestion];
  if (questions.length > 1) return `Answer ${questions.length} questions…`;
  if (options.length === 0) return "Write an answer…";
  return options.length === 1 ? "Read and answer…" : `Choose ${several ? "from" : "one of"} ${options.length}…`;
}

/** The rows under the question's own in the list. `id` makes a row's id, `page` is the question's own page. */
export function listRows(ask: AskInput, id: Id, page: string): JsonRecord[] {
  const one = tapOf(ask);
  if (!one || !fitsList(one.headline, one.context)) return [{ kind: "item", id: id("more"), title: opensWith(ask), push: page }];
  return [...(one.context?.trim() ? [textRow(id("context"), one.context)] : []), ...buttons(one.options, id, page)];
}

/** The answer a tap on the option at `at` gives. */
export function tapped(ask: AskInput, at: number): AskAnswer {
  const label = tapOf(ask)?.options[at]?.label;
  if (label === undefined) throw new Error("There is no such answer.");
  return { answers: [{ picked: [label] }] };
}

/** The empty choice of a question that takes one option: without it the app marks the first as picked. */
const NONE = "";
/** The rows that answer question `at`: a switch for each option where several may be picked, else all of them to read and one choice. */
function answerRows({ options, several }: AskQuestion, at: number, chat: JsonRecord, alone: boolean): JsonRecord[] {
  const rows = options.flatMap((option, index): JsonRecord[] => {
    const { label, file } = option;
    const words = optionWords({ ...option, file: undefined });
    return [
      several ? { kind: "toggle", id: `q${at}o${index}`, label, value: false } : { kind: "text", id: `q${at}o${index}`, text: label },
      ...(words ? [note(`q${at}w${index}`, words)] : []),
      ...(file ? [{ kind: "item", id: `q${at}f${index}`, title: nameOf(file), subtitle: `${aboutFile(file)}${chat.link ? " · See it in the chat" : ""}`, symbol: "doc", ...chat }] : []),
    ];
  });
  if (several || options.length === 0) return rows;
  const choices = options.map((option, index) => ({ value: String(index), title: option.label, footer: [option.label, optionWords({ ...option, file: undefined })].filter(Boolean).join(" · ") }));
  return [...rows, { kind: "choice", id: `q${at}pick`, label: "Your pick", value: NONE, options: [{ value: NONE, title: alone ? "None" : "Skip" }, ...choices] }];
}

/**
 * A question's own page, without its title and Decline. `header` says who asks, `chat` opens the session, `id` makes a
 * button's id. One that a tap can answer has buttons; its form is on page `page`:`FORM`, as a tap would lose typed words.
 */
export function askPage(ask: AskInput, header: string, chat: JsonRecord, id: Id, page: string, form: boolean): { sections: JsonRecord[]; submit?: JsonRecord } {
  const { questions } = ask;
  const alone = questions.length === 1;
  const asked = ({ headline, context }: AskQuestion, at: number): JsonRecord => ({
    id: `q${at}`,
    header: [...(alone ? [] : [`${at + 1} of ${questions.length}`]), ...(at === 0 ? [header] : [])].join(" · "),
    rows: headed(`q${at}question`, plain(headline), context),
  });
  const one = form ? undefined : tapOf(ask);
  if (one) return { sections: [asked(one, 0), { id: "answers", header: "Your answer", rows: buttons(one.options, id, page) }] };
  return {
    sections: questions.flatMap((question, at) => {
      const { options, several } = question;
      const footer = several ? `Pick any number.${alone ? "" : " Leave it empty to skip it."}` : options.length === 0 && !alone ? "Leave it empty to skip it." : "";
      return [
        asked(question, at),
        {
          id: `q${at}answer`,
          header: "Your answer",
          rows: [...answerRows(question, at, chat, alone), { kind: "field", id: `q${at}words`, placeholder: options.length ? "A remark, or your own answer" : "Your answer", input: "multiline" }],
          ...(footer ? { footer } : {}),
        },
      ];
    }),
    submit: { title: "Send answer", action: "submit", ...(alone && questions[0]!.options.length === 0 ? { requires: ["q0words"] } : {}) },
  };
}

/** What the page's draft answers; throws, in words the app shows, when it is none. */
export function drafted({ questions }: AskInput, values: JsonRecord): AskAnswer {
  const answers = questions.map(({ options, several }, at) => {
    const pick = values[`q${at}pick`];
    const picked = options.flatMap(({ label }, index) => ((several ? values[`q${at}o${index}`] === true : pick === String(index)) ? [label] : []));
    const remark = String(values[`q${at}words`] ?? "").trim();
    return { picked, ...(remark ? { remark } : {}) };
  });
  if (!answers.some(isAnswered)) throw new Error("Pick an answer or write one, or decline.");
  return { answers };
}
