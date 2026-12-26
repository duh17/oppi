// How Pi Roam 1.12 keeps Chinese, Japanese and Korean words in its search index (`plugins/search/message-query.ts`), which no
// contract has: SQLite takes a run of such letters for one word, so each is stored as a word of its own, by marks nobody
// sees. What is looked for is split the same way, to the letter, and the marks are taken out of what is shown.

/** With both widths of the Japanese long vowel mark, which belong to no script. */
const CJK = /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}\u30fc\uff70]/u;
/** Between two such letters: it ends a word and is none. */
const BREAK = "\u001f";
/** Where something stood between them, as a comma: a word, so that no phrase goes over it unseen. */
const GAP = "\ue000gap\ue000";
const BESIDE = new RegExp(`(?<=${CJK.source})(?=[\\p{L}\\p{N}])|(?<=[\\p{L}\\p{N}\\p{M}])(?=${CJK.source})`, "gu");
const BEFORE_GAP = new RegExp(`(?<=${CJK.source})(?=\\p{M}*[^\\p{L}\\p{N}\\p{M}][^\\p{L}\\p{N}]*${CJK.source})`, "gu");

/** `text` as the index has it. */
export const split = (text: string): string => (CJK.test(text) ? text.replace(BEFORE_GAP, BREAK + GAP).replace(BESIDE, BREAK) : text);
/** `text` of the index as it was said. */
export const joined = (text: string): string => text.replaceAll(GAP, "").replaceAll(BREAK, "");
/** The same in SQL. */
export const joinedSql = (sql: string): string => `replace(replace(${sql}, '${GAP}', ''), '${BREAK}', '')`;

/** `text` of the index, or a term split as it is, without accents or not: its words, in parts with a gap between each two. */
export const partsOf = (text: string): readonly (readonly string[])[] => text.split(GAP).map((part) => part.match(/[\p{L}\p{N}]+/gu) ?? []);
/** What stands between two parts of a phrase in the index, and between two words of one part, as a pattern. */
export const GAP_BETWEEN = `[^\\p{L}\\p{N}\\ue000]*${GAP}[^\\p{L}\\p{N}\\ue000]{1,20}`;
export const WORD_BETWEEN = "[^\\p{L}\\p{N}\\ue000]{1,20}";

const WORD = new RegExp(`${CJK.source}\\p{M}*|(?:(?!${CJK.source})[\\p{L}\\p{N}\\p{M}])+`, "gu");
/** The words of `text`, each such letter one, and where they are. `gap`: something stands between two such letters, this one and that before. */
export function wordsIn(text: string): { readonly word: string; readonly index: number; readonly gap: boolean }[] {
  let end = -1;
  return [...text.matchAll(WORD)].map(({ 0: word, index }, at, all) => {
    const gap = at > 0 && index > end && CJK.test(word) && CJK.test(all[at - 1]![0]);
    end = index + word.length;
    return { word, index, gap };
  });
}
