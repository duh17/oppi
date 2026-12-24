const MAX_LINE_LENGTH = 512;

const characters = new Intl.Segmenter("en", { granularity: "grapheme" });

/** `text` cut at a whole character, with an ellipsis, when it is longer than a line may be. */
function capped(text: string): string {
  if (text.length <= MAX_LINE_LENGTH) return text;
  // One more than fits, so the last segment is the only one that may be cut in the middle.
  const whole = Array.from(
    characters.segment(text.slice(0, MAX_LINE_LENGTH)),
    (each) => each.index,
  );
  return `${text.slice(0, whole.at(-1))}…`;
}

/**
 * One display line: control characters (including newlines) become spaces, marks that show nothing
 * but turn or hide the text around them go, then trim and cap. The joiners inside emoji and Indic
 * and Arabic words stay.
 */
export function oneLine(text: string | undefined): string | undefined {
  if (typeof text !== "string") return undefined;
  const line = text
    .replace(/[\u061c\u200b\u200e\u200f\u202a-\u202e\u2060-\u2064\u2066-\u2069\ufeff]+/g, "")
    // eslint-disable-next-line no-control-regex
    .replace(/[\u0000-\u001f\u007f-\u009f\u2028\u2029]+/g, " ")
    .trim();
  return line.length === 0 ? undefined : capped(line);
}

/** The first line of `text` as a display line: what lists and alerts show of an error or a dialog. */
export function firstLine(text: unknown): string | undefined {
  if (typeof text !== "string") return undefined;
  return oneLine(text.split(/\r\n|[\r\n\u2028\u2029]/, 1)[0]);
}

/** How much of an error is looked at: its first line is at its start, and redaction costs by the length. */
const ERROR_START = 4_096;

/** The first line of an error to show a person, with `redact` run over no more than its start. */
export function errorLine(text: unknown, redact: (line: string) => string): string | undefined {
  if (typeof text !== "string") return undefined;
  const [line = ""] = text
    .trimStart()
    .slice(0, ERROR_START)
    .split(/\r\n|[\r\n\u2028\u2029]/, 1);
  return oneLine(redact(line));
}
