/**
 * Joins transcript pieces the way the language writes them.
 *
 * Speech backends return one piece per segment or utterance. English pieces join with a
 * space; Chinese and Japanese write no space between words, so a space at a join where
 * both sides are Han, kana, or CJK punctuation would land in the composer as
 * "你好 世界". A Han/Latin boundary keeps its space ("用 Python 写"), and Korean, which
 * spaces its words, joins like English.
 */

/** Han ideographs, kana, CJK symbols and punctuation, and full-width forms. */
const UNSPACED =
  /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\u3000-\u303F\uFF00-\uFFEF\u30FC]/u;

function firstChar(text: string): string {
  for (const char of text) return char;
  return "";
}

function lastChar(text: string): string {
  const chars = [...text];
  return chars[chars.length - 1] ?? "";
}

/** The separator between `before` and `after`: empty where both sides write no spaces. */
export function transcriptSeparator(before: string, after: string): string {
  if (!before || !after) return "";
  return UNSPACED.test(lastChar(before)) && UNSPACED.test(firstChar(after)) ? "" : " ";
}

/** Joins two pieces, trimmed, with the separator their scripts call for. */
export function joinTranscriptPieces(before: string, after: string): string {
  const a = before.trim();
  const b = after.trim();
  if (!a) return b;
  if (!b) return a;
  return `${a}${transcriptSeparator(a, b)}${b}`;
}

/** Joins pieces in order, skipping empty ones. */
export function joinTranscript(pieces: readonly string[]): string {
  let text = "";
  for (const piece of pieces) text = joinTranscriptPieces(text, piece);
  return text;
}

/**
 * The text with case, punctuation, and spacing removed, for telling whether two
 * renderings of the same speech agree ("Hello, world." and "hello world").
 */
export function normalizedTranscript(text: string): string {
  return text.toLowerCase().replace(/[\p{P}\p{S}\s]+/gu, "");
}
