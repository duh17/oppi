// What a person reads before they decide on an agent's proposal. It begins with our own words, and names that somebody else
// gave stand behind a label. The agent's words come last, whole, each line with words marked, and nothing in them is invisible.

import { NO_TIME } from "@earendil-works/pi-roam/v1";
import type { Fact, Parts, Proposed, Verbatim } from "./asks-store.ts";
import { type Definition, type ScheduleAgent, SHOWN_NAME, type Trigger } from "./contract.ts";
import { messages } from "./messages.ts";
import { next } from "./times.ts";
import { dated, inZone, often, ownZone } from "./words.ts";

/** The longest question Roam takes. */
export const QUESTION_MAX = 4_000;

/** Characters that show nothing by themselves, where they belong to what is seen: parts of an emoji, and the joiners that Arabic and Indic writing needs. */
const BELONGS =
  /\p{RGI_Emoji}|(?<=\p{Emoji})[\uFE0E\uFE0F]|(?<=[\p{Extended_Pictographic}\p{Emoji_Modifier}]\uFE0F?)\u200D(?=\p{Extended_Pictographic})|(?<=[0-9#*]\uFE0F?)\u20E3|(?<=[[\p{scx=Arab}\p{scx=Syrc}\p{scx=Deva}\p{scx=Beng}\p{scx=Guru}\p{scx=Gujr}\p{scx=Orya}\p{scx=Taml}\p{scx=Telu}\p{scx=Knda}\p{scx=Mlym}\p{scx=Sinh}]&&[\p{L}\p{M}]])[\u200C\u200D]/gv;
/** What shows nothing, moves what stands around it, or encloses it; last, the blanks that Unicode has no property for. */
const UNSEEN = /[[\p{C}\p{Zl}\p{Zp}\p{Default_Ignorable_Code_Point}\p{Me}\u2800\uFFFC\u{13441}\u{13442}\u{16FE4}\u{1D159}]--[\n\t]]/v;
/**
 * More marks on one letter than any writing puts there, which cover the lines around it: three that go with any letter,
 * or three times the same. Burmese, Tibetan and pointed Hebrew do have three and four of their own.
 */
const HEAPED = /[\p{Mn}&&\p{Script=Inherited}]{3}|\p{Mn}{5}|(\p{Mn})\1\1/v;
/** Whether `mark` is drawn across its letter: combining class 1, which Unicode's order puts before a mark of class 6. */
const strikes = (mark: string) => `\u{16FF0}${mark}`.normalize("NFD").startsWith(mark);
/** Lines left empty, a deep indentation, and wide spaces or many of them, which push what comes after them out of sight or onto a row of its own. */
const GAP = /\n(?:[^\S\n]*\n){3,}|^(?: {0,3}\t| {4}){9,}|^(?=[ \t]*[^\S\n \t])[^\S\n]{3,}|(?<=\S)[^\S\n]{3,}/mv;

/** What of `text` a person wouldn't see, or would be led past, in words for the agent; undefined when they see all of it. */
export function unseenIn(text: string): string | undefined {
  // As it is drawn: a letter and its marks may be one character.
  const plain = text.replace(BELONGS, "x").normalize("NFC");
  const found = UNSEEN.exec(plain)?.[0] ?? plain.match(/\p{Mn}/gv)?.find(strikes);
  if (found !== undefined) return `the character U+${found.codePointAt(0)!.toString(16).toUpperCase().padStart(4, "0")}, which a person can't see or which covers what they read`;
  if (HEAPED.test(plain)) return "too many marks on one letter, which cover what is around it";
  return GAP.test(text) ? "a long gap (at most two spaces in a row within a line, 35 before it, and two empty lines), which hides what comes after it" : undefined;
}

const HIDDEN = new RegExp(`(?:${BELONGS.source})|(${UNSEEN.source})`, "gv");
/** A name somebody else gave, on one line, with nothing unseen, and no longer than `most`; "" when nothing is left. */
export function seenOf(name: string, most = SHOWN_NAME): string {
  const seen = name
    .replace(/\s/gu, " ")
    .replace(HIDDEN, (each, hidden?: string) => (hidden === undefined ? each : ""))
    .replace(/\p{Mn}+/gv, (marks) => (HEAPED.test(marks) || [...marks].some(strikes) ? "" : marks))
    .replace(/ +/g, " ")
    .trim();
  return seen.length > most ? `${[...seen].slice(0, most - 1).join("")}…` : seen;
}
export const oneLine = (name: string, most?: number): string => seenOf(name, most) || "Unnamed";

/** When it runs, in words, with the time zone. */
export const whenOf = (trigger: Trigger, now: number) => often(trigger, now, messages.in(undefined), "en", null);
/** Whether its times are shown in another time zone than its own. An interval is in none. */
const elsewhere = ({ type, timeZone }: Trigger) => type !== "every" && timeZone !== ownZone();
/** `at`, a time of `trigger`, in the question's words: in this Pi's own time, and it says so where the schedule has another. */
export const timeOf = (at: number, trigger: Trigger, now: number) => {
  const t = messages.in(undefined);
  return elsewhere(trigger) ? t("inZone", dated(at, now), t("yourTime")) : dated(at, now);
};

export type Now = { readonly name: string; readonly definition: Definition };
export type Asking = {
  /** The session whose agent proposes it; undefined once it is gone. */
  readonly session: string | undefined;
  readonly project: string;
  readonly proposed: Proposed;
  /** The schedule as it is; undefined for a new one. */
  readonly was: Now | undefined;
  /** Why it is asked again. */
  readonly again?: string;
  readonly now: number;
};

/** How much of a name stands in quotes: any agent may give its schedule or session another. */
const HEADLINE_NAME = 40;
/** What reads as a closing quote: a double one of any writing, or two single ones, commas or accents. */
const QUOTES = /["“”„‟«»″‶‴⁗ʺ˝ˮ״〃〝〞〟＂❝❞❠⹂🙶🙷🙸¨˵˶ᐦ]|['‘’‚‛‹›`´′‵ʹʻʼʽʾʿˈˊˋ՚՝׳＇❛❜❟,¸،，､΄ʹ᾽᾿`´῾Ꞌꞌߴߵ]{2,}/gu;
/** The most of somebody else's words that is shown on one line: of a reason, as a model's provider may have written it. */
const WORDS_MAX = 600;
/** A name behind our own words, or other words not ours, in quotes that nothing in them can close. */
export const quoted = (words: string, most = HEADLINE_NAME) => `“${oneLine(oneLine(words, WORDS_MAX).replace(QUOTES, "’"), most)}”`;
/** The name as a fact, where the headline doesn't show all of it as it is. */
const wholeName = (label: string, name: string): Fact[] => (quoted(name) === `“${oneLine(name)}”` ? [] : [{ label, value: oneLine(name) }]);

/** Its lines as they are drawn: a person's own prompt may break them with other characters. */
const linesOf = (prompt: string) => prompt.split(/\r\n|[\n\r\v\f\x1C-\x1E\x85\u2028\u2029]/);

/** What differs between two texts, in words, and the first line with words that does, from 1. */
export function changeOf(before: readonly string[], after: readonly string[]): { readonly words: string; readonly from: number } {
  // The most lines that both have in the same order.
  let kept = new Array<number>(before.length + 1).fill(0);
  const added: number[] = [];
  for (const [index, line] of after.entries()) {
    const next = [0];
    before.forEach((old, at) => next.push(old === line ? kept[at]! + 1 : Math.max(kept[at + 1]!, next[at]!)));
    if (next.at(-1) === kept.at(-1) && line.trim()) added.push(index);
    kept = next;
  }
  const same = kept.at(-1)!;
  const [changed, gone] = [after.length - same, before.length - after.length];
  const removed = gone > 0 ? `${gone} removed` : "";
  const first = after.findIndex((line, at) => line !== before[at]);
  // Empty lines show nothing of what comes after them.
  const from = after[first]?.trim() ? first : (added.find((at) => at > first) ?? first);
  return { words: [changed > 0 || !removed ? `${changed} of ${after.length === 1 ? "1 line" : `${after.length} lines`} changed` : "", removed].filter(Boolean).join(", "), from: from < 0 ? after.length : from + 1 };
}

/** The saved agent a run starts as, undefined for none, and its model. Somebody else gave the names. */
const runsOf = (agent: ScheduleAgent | null | undefined, model: string): { readonly as?: string; readonly model: string } =>
  agent ? { as: `${quoted(agent.name, SHOWN_NAME)}, a saved agent, with its own role text and tools on top of what you read here`, model: `${model}, from ${oneLine(agent.provider.name)}` } : { model };

export function proposalParts({ session, project, proposed, was, again, now }: Asking): Parts {
  const t = messages.in(undefined);
  const when = (trigger: Trigger) => (trigger.type === "at" ? t("onceAt", timeOf(trigger.at, trigger, now)) : often(trigger, now, t, "en"));
  const trigger = (proposed.trigger ?? was?.definition.trigger)!;
  const prompt = (proposed.prompt ?? was?.definition.prompt)!;
  const name = proposed.name ?? was!.name;
  const place = { label: "Project", value: oneLine(project) };
  const same = was ? { same: true as const } : {};
  const has = was?.definition;
  const current = runsOf(has?.agent, has?.agent ? "Its own" : has?.model ? oneLine(has.model.model) : "The project's own");
  const then = proposed.agent && runsOf(proposed.agent, oneLine(proposed.agentModel ?? "Its own"));
  const runs: Fact[] = then
    ? [{ label: "Runs as", value: then.as!, ...(was ? { was: current.as ?? "No saved agent" } : {}) }, { label: "Model", value: then.model, ...(was ? { was: current.model } : {}) }]
    : [...(current.as ? [{ label: "Runs as", value: current.as, ...same }] : []), { label: "Model", value: current.model, ...same }];
  const asked = { label: "Asked by session", value: session === undefined ? "One that is gone" : quoted(session) };
  const lines = linesOf(prompt);
  const told = (who: string): Verbatim => ({ label: `What each run is told, ${who}`, lines });
  const notes = [`An agent proposes it. It runs with your rights. ${was ? "Nothing changes" : "Nothing runs"} without your yes.`, ...(again ? [again] : [])];
  if (was === undefined)
    return {
      headline: `New schedule: ${quoted(name)}?`, notes,
      facts: [...wholeName("Name", name), { label: "When", value: when(trigger) }, ...nextOf(trigger, now), place, ...runs, asked],
      verbatim: [told("written by the agent")],
    };
  const { definition } = was;
  const paused = definition.status === "paused" ? "None, as it stays paused" : undefined;
  const retimed = JSON.stringify(trigger) !== JSON.stringify(definition.trigger);
  const before = linesOf(definition.prompt);
  const change = prompt === definition.prompt ? undefined : changeOf(before, lines);
  return {
    headline: `Change the schedule ${quoted(was.name)}?`, notes,
    facts: [
      ...(name === was.name ? wholeName("Name", name) : [{ label: "Name", was: oneLine(was.name), value: oneLine(name) }]),
      ...(then ? runs : []),
      ...(retimed
        ? [{ label: "When", was: when(definition.trigger), value: when(trigger) }, ...(paused ? [{ label: "Next run", value: paused }] : nextOf(trigger, now))]
        : [
            { label: "When", value: when(trigger), same: true as const },
            { label: "Next run", value: paused ?? (definition.next === NO_TIME ? "None" : timeOf(definition.next, trigger, now)), same: true as const },
          ]),
      ...(change ? [{ label: "Text", value: change.words }] : []),
      { ...place, same: true }, ...(then ? [] : runs), asked,
    ],
    verbatim: change ? [{ label: "What each run is told now", lines: before, from: Math.min(change.from, before.length) }, { ...told("written by the agent"), from: change.from }] : [told("the same as now")],
  };
}

/** The first runs of new times; of a single one, `When` says it. Several, as not every cron expression can be put in words. */
function nextOf(trigger: Trigger, now: number): Fact[] {
  if (trigger.type === "at") return [];
  if (trigger.type === "every") return [{ label: "Next run", value: "That long after your yes" }];
  const times: string[] = [];
  for (let at = next(trigger, now, now); at !== undefined && times.length < 3; at = next(trigger, at, now)) times.push(dated(at, now));
  // The hour stands once where all have the same. A line breaks between two, never in one.
  const hour = times[0]?.slice(times[0].lastIndexOf(", ")) ?? "";
  const alike = times.every((time) => time.endsWith(hour));
  const value = times.map((time, at) => (at > 0 && alike ? time.slice(0, -hour.length) : time).replaceAll(" ", "\u00A0")).join("\u00A0· ");
  return [{ label: "Next runs", value: elsewhere(trigger) ? `${value} (this Pi's time)` : value }];
}

/** The longest name Roam takes. */
const NAME_MAX = 200;
const ended = (text: string) => (/[.!?…]$/.test(text) ? text : `${text}.`);
/**
 * The question about a run that failed, or was skipped: only what happened, as the phone's list shows no more than two
 * lines of it; and `why`, all of which stands below it: `reason`, in our words, then `due`, "Was due Tue, Dec 22, 7:45 PM".
 * Each may be "". What somebody else wrote comes last there, behind a label and in quotes: `theirs`, a reason, and a
 * name the question cuts. All on one line: an alert and a list of answered questions show only the first.
 */
export const failureWords = ({ skipped, reason, theirs, name, due }: { readonly skipped: boolean; readonly reason: string; readonly theirs: string; readonly name: string; readonly due: string }) => {
  const ours = [reason && oneLine(reason, WORDS_MAX), due].filter(Boolean).map(ended).join(" ");
  const more = [...(theirs ? [`Reason: ${quoted(theirs, WORDS_MAX)}`] : []), ...(quoted(name) === quoted(name, NAME_MAX) ? [] : [`Schedule: ${quoted(name, NAME_MAX)}`])];
  return {
    question: `The schedule ${quoted(name)} ${skipped ? "was skipped" : "failed"}.`,
    why: [ours || "From Schedules", ...more].join(" "),
  };
};

/** The parts as Roam's question has them, which is plain text. */
export function plainText({ headline, notes: [note, ...more], facts, verbatim }: Parts): string {
  const same = facts.filter((fact) => fact.same);
  return [
    [headline, note],
    ...more.map((each) => [each]),
    ...facts.flatMap((fact) =>
      !fact.same ? [[fact.label, ...(fact.was === undefined ? [fact.value] : [`Now: ${fact.was}`, `Then: ${fact.value}`])]]
      : fact === same[0] ? [["Stays the same", ...same.map(({ label, value }) => `${label}: ${value}`)]]
      : []),
    ...verbatim.map(({ label, lines }, at) => {
      const [mark, end] = at === verbatim.length - 1 ? ["│", ", to the end"] : ["┆", ""];
      return [`${label} (${lines.length === 1 ? "1 line" : `${lines.length} lines`}${end}):`, ...lines.map((line) => line.trim() && `${mark} ${line}`)];
    }),
  ].map((block) => block.join("\n")).join("\n\n");
}
