// A Roam conversation's entries as Oppi's projection reads them. Both are Durable's `EntryRecord`; what differs is
// Roam's own input entry (who sent it, what they said, what they mentioned) and its images, which come as references.

import { inputAuthor, inputMentions, type SentMention, saidParts } from "@earendil-works/pi-roam/v1/harness";
import { type About, ANSWER_FAILED, cardOf, failedAnswer } from "./cards.ts";
import { type Entry, type EntryView, fileType, type JsonRecord, type MobileRendererRegistry, projectEntry, renderToolCall } from "../core/oppi.js";

/** Roam's file mention type and the subject it stores. */
export const FILE_MENTION = "pi.files.file";
export type FileSubject = { readonly machine: string; readonly path: string };
export type ExtractedFileMention = {
  readonly index: number;
  readonly label: string;
  readonly mimeType: string;
  readonly image: boolean;
  readonly subject: FileSubject;
};

/** Where an attachment id leads: an image of an entry's message, or a file a person's message mentions. */
export type AttachmentTarget =
  | { readonly kind: "image"; readonly entry: number; readonly message: number; readonly part: number }
  | { readonly kind: "mention"; readonly entry: number; readonly index: number };

export function attachmentId(target: AttachmentTarget): string {
  return target.kind === "image"
    ? `e${target.entry}-${target.message}-${target.part}`
    : `m${target.entry}-${target.index}`;
}

export function attachmentTarget(id: string): AttachmentTarget | undefined {
  const image = /^e(\d+)-(\d+)-(\d+)$/.exec(id);
  if (image) return { kind: "image", entry: Number(image[1]), message: Number(image[2]), part: Number(image[3]) };
  const mention = /^m(\d+)-(\d+)$/.exec(id);
  return mention ? { kind: "mention", entry: Number(mention[1]), index: Number(mention[2]) } : undefined;
}

const IMAGE_TYPES: Readonly<Record<string, string>> = {
  png: "image/png",
  jpg: "image/jpeg",
  jpeg: "image/jpeg",
  gif: "image/gif",
  webp: "image/webp",
  heic: "image/heic",
};

/** The image type a file's name says, or undefined for another file. */
export function imageTypeOf(name: string): string | undefined {
  return IMAGE_TYPES[name.slice(name.lastIndexOf(".") + 1).toLowerCase()];
}

/** An image reference as the app reads it. */
function imageBlock(session: string, id: string, mimeType: string, more: JsonRecord = {}): JsonRecord {
  return { type: "image", mimeType, attachment: { kind: "image", id, mimeType, sessionId: session, ...more } };
}

/** `content` with Roam's image references as attachments the app loads from this plugin. */
function withAttachments(content: unknown, session: string, entry: number, message: number): unknown {
  if (!Array.isArray(content)) return content;
  return content.map((block: JsonRecord, part) =>
    block?.type === "image" && block.ref !== undefined
      ? imageBlock(session, attachmentId({ kind: "image", entry, message, part }), String(block.mimeType), {
          ...(typeof block.width === "number" ? { width: block.width } : {}),
          ...(typeof block.height === "number" ? { height: block.height } : {}),
        })
      : block,
  );
}

type QueuedOrEntry = { readonly kind: string; readonly data?: unknown };

function fileSubjectOf(subject: unknown): FileSubject | undefined {
  if (typeof subject !== "object" || subject === null) return undefined;
  const { machine, path } = subject as { machine?: unknown; path?: unknown };
  return typeof machine === "string" && typeof path === "string" ? { machine, path } : undefined;
}

function fileNameOf(label: string): string {
  return label.split(/[\\/]/).at(-1) || label;
}

/**
 * Splits `rawText` and its `mentions` into the plain words and the file attachments the app carries separately:
 * every image file mention (at any position) and every trailing non-image file mention (separated only by
 * whitespace or other extracted file mentions at the end). Inline non-image `@file` mentions stay in the text.
 * `lossless` is true only when every mention in `mentions` was extracted with a file subject, so nothing is lost
 * if the phone takes the message back into its composer.
 */
export function splitFileMentions(
  rawText: string,
  mentions: readonly Pick<SentMention, "type" | "subject" | "label" | "at" | "end">[],
): { readonly text: string; readonly files: readonly ExtractedFileMention[]; readonly lossless: boolean } {
  let text = rawText;
  let tailEnd = rawText.length;
  const extracted: ExtractedFileMention[] = [];
  // From the last, so earlier positions stay right.
  for (let index = mentions.length - 1; index >= 0; index -= 1) {
    const mention = mentions[index]!;
    if (mention.type !== FILE_MENTION) continue;
    const subject = fileSubjectOf(mention.subject);
    const imgMime = imageTypeOf(mention.label);
    const isTrailing = rawText.slice(mention.end, tailEnd).trim() === "";
    if (imgMime === undefined && !isTrailing) continue;
    text = text.slice(0, mention.at) + text.slice(mention.end);
    if (isTrailing) tailEnd = mention.at;
    if (subject !== undefined) {
      extracted.push({
        index,
        label: mention.label,
        mimeType: imgMime ?? "application/octet-stream",
        image: imgMime !== undefined,
        subject,
      });
    }
  }
  extracted.reverse();
  return { text: text.trim(), files: extracted, lossless: extracted.length === mentions.length };
}

/** How an Oppi server ends a message with files (`attachedFilesBlock`): this line, then one for each file, its name and path. */
const FILES = "Attached files:";
/** The file such a line names, which is the last step of its path. By plain comparing: anybody's text comes here, of any length. */
function fileIn(line: string): string | undefined {
  const name = line.slice(line.lastIndexOf("/") + 1);
  return name !== "" && line.startsWith(`- ${name}: `) ? name : undefined;
}
/**
 * `text` without the lines of an Oppi server's that name pictures its message holds itself: the app would show each again,
 * as a file that is gone. That server puts one part after the text for each picture it names, in the same order. Any other
 * text stays as it is.
 */
function withoutHeldFiles(text: string, others: readonly JsonRecord[]): string {
  if (!others.some(({ type }) => type === "image")) return text;
  const lines = text.trimEnd().split("\n");
  const head = lines.lastIndexOf(FILES);
  if (head < 0 || lines[head - 1]?.trim()) return text;
  const left: string[] = [];
  let pictures = 0;
  for (const line of lines.slice(head + 1)) {
    const name = fileIn(line);
    if (name === undefined) return text;
    if (!fileType(name).startsWith("image/") || others[pictures++]?.type !== "image") left.push(line);
  }
  if (pictures !== others.length) return text;
  return [...lines.slice(0, left.length ? head + 1 : head), ...left].join("\n");
}

/**
 * What a person typed in input `entry`, whose message has `content`: `raw` with every mention's words, `text` without
 * those of `files`, which the app shows by themselves. `lossless`: whether the phone can send it again as it was, so
 * every mention is one of `files` and the message holds no picture itself, whose bytes no upload has.
 */
export function saidFrom(content: unknown, entry: QueuedOrEntry | undefined): {
  readonly raw: string;
  readonly text: string;
  readonly files: readonly ExtractedFileMention[];
  readonly lossless: boolean;
} {
  const parts = Array.isArray(content) ? saidParts(content as JsonRecord[], entry) : [];
  // Mentions are at places of the first text; a moved message can have more.
  const typed = parts.find(({ type }) => type === "text");
  const others = parts.filter((part) => part !== typed);
  const whole = (text: string) =>
    [withoutHeldFiles(text, others), ...others.flatMap((part) => (part.type === "text" ? [String(part.text)] : []))]
      .map((each) => each.trim())
      .filter(Boolean)
      .join("\n\n");
  const said = String(typed?.text ?? "");
  const { text, files, lossless } = splitFileMentions(said, inputMentions(entry));
  return { raw: whole(said), text: whole(text), files, lossless: lossless && !others.some(({ type }) => type === "image") };
}

/** The user message the app shows for a person's input: the text they typed, the files after it, the pictures it holds, then those it mentions. */
function personMessage(entry: Entry, session: string): JsonRecord {
  const message = entry.model?.[0] ?? {};
  const { text, files } = saidFrom(message.content, entry);
  // Before the parts are chosen: a picture is read by its place in the whole message.
  const parts = withAttachments(message.content, session, entry.id, 0);
  const held = Array.isArray(parts) ? saidParts(parts as JsonRecord[], entry).filter(({ type }) => type === "image") : [];
  const pictures = files.flatMap((file) =>
    file.image ? [imageBlock(session, attachmentId({ kind: "mention", entry: entry.id, index: file.index }), file.mimeType, { fileName: file.label })] : [],
  );
  const attached = files.flatMap((file) => (file.image ? [] : [`- ${fileNameOf(file.label)}: ${file.label}`]));
  const body = [text, attached.length ? [FILES, ...attached].join("\n") : ""].filter(Boolean).join("\n\n");
  return {
    role: "user",
    timestamp: message.timestamp,
    content: [{ type: "text", text: body }, ...held, ...pictures],
  };
}

/** A failed answer's words after what it had already said: the app shows an entry as a card or as its content, never both. */
const quoted = (failure: string) => `\n\n${[`**${ANSWER_FAILED}**`, "", ...failure.split("\n")].map((line) => `> ${line}`).join("\n")}`;

/** Committed entry `entry` as the app shows it. `about`: what the requests entries tell of were about. */
export function entryView(entry: Entry, session: string, renderers: MobileRendererRegistry, about: About = () => undefined): EntryView {
  const call = (name: string, args: unknown) => renderToolCall(renderers, name, args);
  const tools = { call, committedCall: () => undefined };
  const card = cardOf(entry, about);
  if (card !== undefined) return { id: entry.id, kind: entry.kind, inputCard: true, card: { kind: "custom", ...card } };
  if (inputAuthor(entry) !== undefined) return projectEntry({ id: entry.id, kind: "pi.user", model: [personMessage(entry, session)] }, renderers, tools);
  const failure = failedAnswer(entry);
  const model = entry.model?.map((message, index) => {
    const shown = withAttachments(message.content, session, entry.id, index);
    const content = failure !== undefined && index === 0 && Array.isArray(shown) ? [...shown, { type: "text", text: quoted(failure) }] : shown;
    if (content === message.content || message.role !== "toolResult") return { ...message, content };
    const media = (content as JsonRecord[]).flatMap((block) => (block.attachment ? [block.attachment] : []));
    return { ...message, content, details: { ...((message.details as JsonRecord | undefined) ?? {}), ...(media.length ? { media } : {}) } };
  });
  return projectEntry(model ? { ...entry, model } : entry, renderers, tools);
}
