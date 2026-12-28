// A Roam conversation's entries as Oppi's projection reads them. Both are Durable's `EntryRecord`; what differs is
// Roam's own input entry (who sent it, what they said, what they mentioned) and its images, which come as references.

import { appendedPath, BACKGROUND_CONTEXT, reportError } from "@earendil-works/pi-roam/v1";
import { INPUT_ENTRY, inputAuthor, inputMentions, saidParts } from "@earendil-works/pi-roam/v1/harness";
import { type About, ANSWER_FAILED, cardOf, failedAnswer, hasCard } from "./cards.ts";
import { FILE_MENTION, isPath, type Placed, type Said, SKILL_MENTION, takeComments, takePickedFiles, withPickedFiles } from "./carried.ts";
import { isSkillCommand } from "./found.ts";
import type { SenderNames } from "./plugin-senders.ts";
import { NO_ONE_KNOWN, type OwnAgents, sentByAgent, sentByPlugin } from "./senders.ts";
import type { ChatApps } from "../mcp-apps/server.ts";
import { type ChatThings, mentionedThings, sentThing } from "./things.ts";
import { type Entry, type EntryView, fileType, type JsonRecord, type MobileRendererRegistry, projectEntry, PROMPT_CONTEXT_MAX_TEXT, type PromptContextItem, renderToolCall, userInputEntry, withPromptContext } from "../core/oppi.js";

export { FILE_MENTION };
/** The subject a mention of Roam's file type stores. */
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
  return label.slice(Math.max(label.lastIndexOf("/"), label.lastIndexOf("\\")) + 1) || label;
}

/** A folder on a computer that a message's paths are looked for in. */
export type Folder = { readonly machine: string; readonly folder: string };

/**
 * The files the app carries beside the text of `said`, taken out of it: every picture, and the uploads at its end. A path
 * within it is the person's words and stays (`isPath`), as does whatever else is mentioned.
 */
function splitFiles<M extends Placed & { readonly index: number }>(said: Said<M>): { readonly text: string; readonly files: readonly ExtractedFileMention[]; readonly left: readonly M[] } {
  let { text } = said;
  let tailEnd = text.length;
  const files: ExtractedFileMention[] = [];
  const left: M[] = [];
  // From the last, so earlier positions stay right.
  for (const mention of said.mentions.toReversed()) {
    const { type, label, at, end, index } = mention;
    const picture = type === FILE_MENTION ? imageTypeOf(label) : undefined;
    const isTrailing = said.text.slice(end, tailEnd).trim() === "";
    const subject = fileSubjectOf(mention.subject);
    if (subject === undefined || (picture === undefined && (type !== FILE_MENTION || !isTrailing || isPath(mention)))) {
      left.unshift(mention);
      continue;
    }
    text = text.slice(0, at) + text.slice(end);
    if (isTrailing) tailEnd = at;
    files.unshift({ index, label, mimeType: picture ?? "application/octet-stream", image: picture !== undefined, subject });
  }
  return { text, files, left };
}

/** What a person said, as the app has it. */
export type PersonSaid = {
  /** With every mention's words, and those that stand in one alone. */
  readonly raw: string;
  /** Without what is carried apart, and with the files picked behind "@" as the app names them. */
  readonly text: string;
  readonly files: readonly ExtractedFileMention[];
  readonly comments: readonly PromptContextItem[];
  /** Whether the phone can take it back into its composer and send the same again. */
  readonly lossless: boolean;
};

/**
 * Splits `rawText` and its `mentions` into the words, and what the app carries apart: the pictures and uploads among them,
 * the files picked behind "@", and the comments. `folders`: where a path in the words is looked for when the phone sends
 * them again. `whole` finishes a text.
 */
export function splitFileMentions(
  rawText: string,
  mentions: readonly Placed[],
  folders: readonly Folder[] = [],
  whole: (text: string) => string = (text) => text.trim(),
): PersonSaid {
  // Numbered first: an attachment's id names its mention by its place among all. A skill mention goes as the command it
  // was typed as, before anything else reads the words, so that the raw text too reads as the person wrote it.
  const numbered = mentions.map((mention, index) => ({ ...mention, index }));
  const typed = typedSkills({ text: rawText, mentions: numbered.toSorted((one, other) => one.at - other.at) });
  const { said, comments, unshown, alone, astray } = takeComments(typed);
  const { said: own, files: picked, mentions: pickedMentions } = takePickedFiles(said, (name) => imageTypeOf(name) !== undefined);
  const { text, files, left } = splitFiles(own);
  const found = ({ type, subject, label }: Placed) => {
    const file = type === FILE_MENTION ? fileSubjectOf(subject) : undefined;
    const relative = label.endsWith("/") ? label.slice(0, -1) : label;
    return file !== undefined && folders.some(({ machine, folder }) => machine === file.machine && appendedPath(folder, relative) === file.path);
  };
  const joined = (words: string, more: readonly string[]) => [whole(words), ...more].filter(Boolean).join("\n\n");
  return {
    raw: joined(typed.text, alone),
    text: withPickedFiles(joined(text, unshown), picked),
    files,
    comments,
    lossless: !astray && unshown.length === 0 && [...left, ...pickedMentions].every(found),
  };
}

/** The name of the skill `mention` is, when it is one that `/skill:<name>` sends: the name the mention holds, as its words. */
function skillNameIn({ type, subject, label }: Pick<Placed, "type" | "subject" | "label">): string | undefined {
  const name = (subject as { readonly name?: unknown } | null)?.name;
  return type === SKILL_MENTION && typeof name === "string" && name === label && isSkillCommand(name) ? name : undefined;
}

/**
 * `said` with its one skill mention written as the command the person typed, `/skill:<name>`, when it alone begins the
 * text and whitespace or the end follows it; the text, and the other mentions each where it stands now. Any other skill
 * mention stays words: the phone's composer only sends a command it has as the message's first word, and with one skill
 * mention behind it, it sends the same again.
 */
function typedSkills<M extends Placed>({ text, mentions }: Said<M>): Said<M> {
  const skills = mentions.filter((mention) => mention.type === SKILL_MENTION);
  const only = skills.length === 1 ? skills[0] : undefined;
  const name = only && skillNameIn(only);
  const there = only !== undefined && name !== undefined && only.at === 0 && text.slice(only.at, only.end) === `@${only.label}`;
  const after = only ? text.slice(only.end) : "";
  if (only === undefined || name === undefined || !there || (after !== "" && !/^\s/.test(after))) return { text, mentions };
  const command = `/skill:${name}`;
  const shift = command.length - (only.end - only.at);
  return {
    text: command + after,
    mentions: mentions.filter((mention) => mention !== only).map((mention) => (mention.at >= only.end ? { ...mention, at: mention.at + shift, end: mention.end + shift } : mention)),
  };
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
 * What a person typed in input `entry`, whose message has `content` (`splitFileMentions`). The phone can't send again a
 * message that holds a picture itself, whose bytes no upload has.
 */
export function saidFrom(content: unknown, entry: QueuedOrEntry | undefined, folders?: readonly Folder[]): PersonSaid {
  const parts = Array.isArray(content) ? saidParts(content as JsonRecord[], entry) : [];
  // Mentions are at places of the first text; a moved message can have more.
  const typed = parts.find(({ type }) => type === "text");
  const others = parts.filter((part) => part !== typed);
  const whole = (text: string) =>
    [withoutHeldFiles(text, others), ...others.flatMap((part) => (part.type === "text" ? [String(part.text)] : []))]
      .map((each) => each.trim())
      .filter(Boolean)
      .join("\n\n");
  const said = splitFileMentions(String(typed?.text ?? ""), inputMentions(entry), folders, whole);
  return { ...said, lossless: said.lossless && !others.some(({ type }) => type === "image") };
}

/**
 * A person's input as the app shows it: the text they typed, the files after it, the pictures it holds, then those it
 * mentions, the things it mentions, whose words stay in the text, and their comments as cards.
 */
function personEntry(entry: Entry, session: string, things?: ChatThings): Entry {
  const message = entry.model?.[0] ?? {};
  const { text, files, comments } = saidFrom(message.content, entry);
  // Before the parts are chosen: a picture is read by its place in the whole message.
  const parts = withAttachments(message.content, session, entry.id, 0);
  const held = Array.isArray(parts) ? saidParts(parts as JsonRecord[], entry).filter(({ type }) => type === "image") : [];
  const pictures = files.flatMap((file) =>
    file.image ? [imageBlock(session, attachmentId({ kind: "mention", entry: entry.id, index: file.index }), file.mimeType, { fileName: file.label })] : [],
  );
  const attached = files.flatMap((file) => (file.image ? [] : [`- ${fileNameOf(file.label)}: ${file.label}`]));
  const mentioned = things ? mentionedThings(entry, things).map((thing) => ({ type: "thing", thing })) : [];
  // The app's card has no place for what locates a passage further, which the agent read too: it goes with the quote, or
  // into the text where a quote gets too long for the app.
  const loose: string[] = [];
  const cards = comments.map(({ anchor, ...item }) => {
    if (!anchor?.trim()) return item;
    const quote = [item.quote, anchor].filter(Boolean).join("\n");
    if (quote.length <= PROMPT_CONTEXT_MAX_TEXT) return { ...item, quote };
    loose.push(anchor);
    return item;
  });
  const body = [text, ...loose, attached.length ? [FILES, ...attached].join("\n") : ""].filter(Boolean).join("\n\n");
  const shown = cards.length > 0 ? withPromptContext(body, cards) : { text: body, textOffset: 0 };
  return {
    id: entry.id,
    ...(cards.length > 0 ? userInputEntry(shown.textOffset, cards) : { kind: "pi.user" }),
    model: [{ role: "user", timestamp: message.timestamp, content: [{ type: "text", text: shown.text }, ...held, ...pictures, ...mentioned] }],
  };
}

/** A failed answer's words after what it had already said: the app shows an entry as a card or as its content, never both. */
const quoted = (failure: string) => `\n\n${[`**${ANSWER_FAILED}**`, "", ...failure.split("\n")].map((line) => `> ${line}`).join("\n")}`;

/** Committed entry `entry` as the app shows it. `about`: what the requests entries tell of were about; `own`: the session's agents; `names`: who plugins say their messages are from; `things`: what a thing it is about is drawn by; `apps`: the views of the calls in it. */
export function entryView(entry: Entry, session: string, renderers: MobileRendererRegistry, about: About = () => undefined, own: OwnAgents = NO_ONE_KNOWN, names?: SenderNames, things?: ChatThings, apps?: Pick<ChatApps, "of">): EntryView {
  const call = (name: string, args: unknown) => renderToolCall(renderers, name, args);
  const tools = { call, committedCall: () => undefined };
  const sent = sentByAgent(entry, session, own) ?? sentByPlugin(entry, session, names);
  if (sent !== undefined) return projectEntry(sent, renderers, tools);
  // The request's own card in this chat says the same.
  if (entry.kind === "pi.things.request-status" && hasCard(entry, about)) return { id: entry.id, kind: entry.kind, hidden: true };
  const card = cardOf(entry, about);
  if (card !== undefined) {
    const thing = things && sentThing(entry, things);
    return { id: entry.id, kind: entry.kind, inputCard: true, card: { kind: "custom", ...card, ...(thing ? { thing } : {}) } };
  }
  if (inputAuthor(entry) !== undefined) return projectEntry(personEntry(entry, session, things), renderers, tools);
  const failure = failedAnswer(entry);
  const model = entry.model?.map((message, index) => {
    const shown = withAttachments(message.content, session, entry.id, index);
    const content = failure !== undefined && index === 0 && Array.isArray(shown) ? [...shown, { type: "text", text: quoted(failure) }] : shown;
    if (content === message.content || message.role !== "toolResult") return { ...message, content };
    const media = (content as JsonRecord[]).flatMap((block) => (block.attachment ? [block.attachment] : []));
    return { ...message, content, details: { ...((message.details as JsonRecord | undefined) ?? {}), ...(media.length ? { media } : {}) } };
  });
  const view = projectEntry(model ? { ...entry, model } : entry, renderers, tools);
  const shown = apps?.of(entry) ?? [];
  return shown.length === 0 ? view : { ...view, toolResult: { ...(view.toolResult as JsonRecord | undefined), apps: shown } };
}

/** The entries that couldn't be drawn and were told of, the newest of them. */
const told = new Set<string>();
const TOLD_MAX = 1000;

/**
 * `entryView`, or the entry's plain words where that fails: other plugins and other people write what entries hold, and
 * one that can't be drawn must not keep the chat from opening.
 */
export function shownEntry(entry: Entry, session: string, renderers: MobileRendererRegistry, about?: About, own?: OwnAgents, names?: SenderNames, things?: ChatThings, apps?: Pick<ChatApps, "of">): EntryView {
  try {
    return entryView(entry, session, renderers, about, own, names, things, apps);
  } catch (error) {
    const key = `${session} ${entry.id}`;
    if (!told.has(key)) {
      if (told.size >= TOLD_MAX) told.clear();
      told.add(key);
      reportError(`oppi.mobile: drawing entry ${entry.id} of session ${session}`, error, BACKGROUND_CONTEXT);
    }
    const [message] = entry.model ?? [];
    const content = message?.content;
    // An input begins with Roam's own line of who sent it.
    const words = Array.isArray(content) ? content.slice(entry.kind === INPUT_ENTRY ? 1 : 0).flatMap((block) => (block?.type === "text" ? [String(block.text)] : [])).join("\n\n") : String(content ?? "");
    const card = { kind: "custom", title: "This part can't be shown as usual", body: words, at: Number(message?.timestamp ?? 0) || 0 };
    return { id: entry.id, kind: entry.kind, inputCard: true, card };
  }
}
