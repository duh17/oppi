// Whole characters for the phone: half an emoji is no text to Swift, which then drops the whole frame or answer it is in.

/** Finished JSON writes half a character as this escape, and a whole one as itself. */
const HALF = "\\ud";
/** Every escape, so that a backslash of the text's own before "ud83d" is taken for what it is. */
const ESCAPES = /\\(?:ud[89a-f][\da-f]{2}|[^])/g;
/** `value` as JSON, with the replacement character for each half: old output of tools and pages has some. */
export function jsonOf(value: unknown): string {
  const words = JSON.stringify(value);
  return words.includes(HALF) ? words.replace(ESCAPES, (escape) => (escape.length > 2 ? "\ufffd" : escape)) : words;
}
/** `value` itself, or a copy without halves when it has any. */
export function mended<T>(value: T): T {
  const words = jsonOf(value);
  return words.includes("\ufffd") ? (JSON.parse(words) as T) : value;
}

const characters = new Intl.Segmenter("en", { granularity: "grapheme" });
/** Where each whole character of `text` begins, and its end. For short texts. */
export const edgesOf = (text: string): readonly number[] => [...Array.from(characters.segment(text), ({ index }) => index), text.length];
/** The start of `text`, at most `max` long. */
export const cut = (text: string, max: number): string => (text.length <= max ? text : text.slice(0, edgesOf(text.slice(0, max)).at(-2)));
