// A plugin's question in its parts, as its plugin gives them (`askers.ts`), on the page that answers it: facts as rows, and
// somebody else's words in a card of their own, plain and folded. The question itself is Roam's, and one text there.

import { arr, bool, checkValue, int, obj, opt, type Static, str } from "@earendil-works/pi-roam/v1";
import type { JsonRecord } from "../core/oppi.js";

/**
 * `notes`: what to know first, a line each. A fact's `was` is what it is until a yes; one that is `same` stays as it is.
 * `verbatim`: words that aren't the plugin's, whole; its label says whose they are. `from`: the line, from 1, that is to be
 * seen before a fold hides it, as the first one that changes.
 */
const Parts = obj({
  headline: str(),
  notes: arr(str()),
  facts: arr(obj({ label: str(), value: str(), was: opt(str()), same: opt(bool()) })),
  verbatim: arr(obj({ label: str(), lines: arr(str()), from: opt(int()) })),
});
export type Parts = Static<typeof Parts>;

/** `parts` where they are the parts of `question`, which other devices show: it has all their words. */
export function partsOf(question: string, parts: unknown): Parts | undefined {
  if (checkValue(Parts, parts) !== undefined) return undefined;
  const { headline, notes, facts, verbatim } = parts as Parts;
  const words = [...notes, ...facts.flatMap(({ label, value, was = "" }) => [label, value, was]), ...verbatim.flatMap(({ label, lines }) => [label, ...lines])];
  return question.startsWith(headline) && words.every((each) => question.includes(each.trim())) ? (parts as Parts) : undefined;
}

/** How many rows of a phone show before a fold, and about how many letters one takes. */
const SHOWN = 6;
const ROW = 40;
const rowsOf = (lines: readonly string[]) => lines.reduce((rows, line) => rows + Math.max(1, Math.ceil(line.length / ROW)), 0);
/** After how many of `lines` to fold: at the end of one, and not for a little more. */
function foldOf(lines: readonly string[]): number {
  if (rowsOf(lines) <= SHOWN * 1.5) return lines.length;
  let at = 1;
  while (rowsOf(lines.slice(0, at + 1)) <= SHOWN) at += 1;
  return at;
}

const wordsRow = (id: string, lines: readonly string[]): JsonRecord => ({ kind: "text", id, text: lines.join("\n").replace(/^(?:[^\S\n]*\n)+|\s+$/g, ""), selectable: true });
/** Somebody's words in a card: the first of them and the rest behind a fold, or, where `from` lies in that rest, the lines from there and all of them behind it. */
function verbatimSections({ label, lines, from = 1 }: Parts["verbatim"][number], id: string): JsonRecord[] {
  const fold = foldOf(lines);
  const title = `Show all ${lines.length} lines`;
  if (from > fold && from <= lines.length) {
    const some = lines.slice(from - 1);
    return [
      { id, header: `${label}, from line ${from}`, card: true, rows: [wordsRow(`${id}.from`, some.slice(0, foldOf(some)))] },
      { id: `${id}.all`, header: "All of it", card: true, rows: [wordsRow(`${id}.0`, lines)], more: { after: 0, title } },
    ];
  }
  const rows = [lines.slice(0, fold), lines.slice(fold)].map((some, part) => wordsRow(`${id}.${part}`, some)).filter(({ text }) => text !== "");
  return [{ id, header: label, card: true, rows, ...(rows.length > 1 ? { more: { after: 1, title } } : {}) }];
}

/** The page's sections under `head`, the headline's own row. */
export function partSections({ facts, verbatim }: Parts, head: JsonRecord): JsonRecord[] {
  const same = facts.filter((fact) => fact.same);
  return [
    { id: "question", card: true, rows: [head] },
    { id: "facts", rows: facts.flatMap(({ label, value, was, same }, at) => (same ? [] : [{ kind: "value", id: `fact${at}`, label, value }, ...(was === undefined ? [] : [{ kind: "value", id: `fact${at}.was`, label: "Until now", value: was }])])) },
    { id: "same", header: "Stays the same", rows: same.length ? [{ kind: "text", id: "same", text: same.map(({ label, value }) => `${label}: ${value}`).join("\n"), style: "footnote", tone: "secondary" }] : [] },
    ...verbatim.flatMap((each, at) => verbatimSections(each, `verbatim${at}`)),
  ].filter(({ rows }) => (rows as readonly JsonRecord[]).length > 0);
}
