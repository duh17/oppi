// What a person writes with on the phone: the prompt templates and skills behind "/", the files behind "@", and a
// message's parts as Roam's own composer sends them. Everything as the person; where they have no right, there is
// nothing to offer.

import { createHash } from "node:crypto";
import { setImmediate } from "node:timers/promises";
import {
  appendedPath,
  BACKGROUND_CONTEXT,
  type Ctx,
  idOf,
  pathBelow,
  ThingsList,
  until,
  type WorkspaceId,
  withTicks,
} from "@earendil-works/pi-roam/v1";
import type { MachineId } from "@earendil-works/pi-roam/v1/environments";
import { type MentionPart, Mentions } from "@earendil-works/pi-roam/v1/mentions";
import { SkillsKind, TemplatesKind } from "@earendil-works/pi-roam/v1/prompt";
import type { HttpRequest, HttpResponse } from "@earendil-works/pi-roam/v1/server";
import { reachMachine } from "@earendil-works/pi-roam/v1/server/environments";
import type { SendPart } from "@earendil-works/pi-roam/v1/sessions";
import { type JsonRecord, type PromptContextItem, SEARCH_IGNORE_DIRS, SEARCH_ROOT_IGNORE_DIRS } from "../core/oppi.js";
import { type Computers, failureResponse, type LocalMachine, type OpenedRoot, openRoot, parseSafeRelativePath, resolveProjectRoot, resolveSessionRoot, resolveTarget, workplaceOf } from "./browse.ts";
import { commentParts, FILE_MENTION, pickedFiles, SKILL_MENTION } from "./carried.ts";
import type { Comments } from "./comments.ts";
import { type Folder, imageTypeOf } from "./entries.ts";
import { refused } from "./follow.ts";
import { isCommand, isSkillCommand, offered, skillsAt, templatesAt } from "./found.ts";
import { type OpenSession, parseChatId, sessionAt } from "./session.ts";

/** What `work` gives within `ms`, else what `late` does: a computer that is off answers late or never. */
const within = <T>(ms: number, work: Promise<T>, late: () => T): Promise<T> =>
  Promise.race([work, new Promise<void>((resolve) => void setTimeout(resolve, ms).unref()).then(late)]);

const COMMANDS_MS = 5000;

/** What a look holds, let go when it is done. */
type Held = { release(): void };
/** A skill chat `chat` can use behind "/": its name, what it does, and the switch it comes by. */
type SkillUse = { readonly name: string; readonly description: string; readonly source: "user" | "project" };
/** A prompt template behind "/": its name, what it does, what it takes, and the switch it comes by. */
type TemplateUse = { readonly name: string; readonly description: string; readonly argumentHint?: string; readonly source: "user" | "project" };
type Where = { readonly workspace: WorkspaceId; readonly machine: MachineId; readonly folder: string };

/**
 * What chat `chat` offers behind "/", as Roam's own composer finds them: the prompt templates of the folder it works in
 * and of that computer, which Roam's worker fills in at every send that begins with their name, then the skills its agent
 * can use, as `skill:<name>`. Both as the place's switches leave them on.
 */
export const slashCommands = (ctx: Ctx, chat: string): Promise<JsonRecord[]> => commandsOf(ctx, chat);
const unsaid = (): never => {
  throw new Error("Pi Roam doesn't say which prompt templates there are.");
};

const templateCommands = (templates: readonly TemplateUse[]) =>
  templates.map(({ name, description, argumentHint, source }) => ({ name, description: [argumentHint, description].filter(Boolean).join(" · "), source: "prompt", location: source }));
// A skill goes behind "/" as an Oppi server lists one: `skill:<name>`, with the source the app draws its icon by and where
// it comes from.
const skillCommands = (skills: readonly SkillUse[]) => skills.map(({ name, description, source }) => ({ name: `skill:${name}`, description, source: "skill", location: source }));

async function commandsOf(ctx: Ctx, chat: string): Promise<JsonRecord[]> {
  const started = Date.now();
  const { session: workspace, at } = await within(COMMANDS_MS, workplaceOf(ctx, chat), unsaid);
  if (at === null) return [];
  const where = { workspace, machine: at.machine, folder: at.folder };
  const left = Math.max(0, COMMANDS_MS - (Date.now() - started));
  // Side by side, each on its own: one that fails or comes late leaves the other. Each lets go of what it holds itself,
  // also when it comes in after the wait.
  const [templates, skills] = await Promise.allSettled([
    within(left, templatesAtWork(ctx, where), (): readonly TemplateUse[] => []),
    within(left, skillsAtWork(ctx, where), (): readonly SkillUse[] => []),
  ]);
  if (templates.status === "rejected") {
    if (skills.status === "rejected") throw templates.reason;
    return skillCommands(skills.value);
  }
  const prompts = templateCommands(templates.value);
  if (skills.status === "rejected") return prompts;
  // A template's row stays over a skill's row of the same name: Roam fills the template in when it is sent.
  const taken = new Set(prompts.map(({ name }) => name));
  return [...prompts, ...skillCommands(skills.value).filter(({ name }) => !taken.has(name))];
}

/**
 * The prompt templates at `where` that the templates thing in effect leaves on, each whose name "/" can name, as Roam
 * finds them on that computer. Nothing where the person may not look there.
 */
async function templatesAtWork(ctx: Ctx, where: Where): Promise<readonly TemplateUse[]> {
  const held: Held[] = [];
  const hold = <T extends Held>(reference: T): T => {
    held.push(reference);
    return reference;
  };
  try {
    const { list: things } = hold(await ctx.get(ThingsList, { workspace: where.workspace, kind: TemplatesKind.name, from: "" }));
    const row = (await until(things, () => true, ctx)).rows.findLast(({ hidden }) => !hidden);
    const thing = row && idOf(TemplatesKind, row);
    const switches = thing && withTicks(hold(await ctx.get(TemplatesKind.contract, { workspace: where.workspace, thing })), "read");
    if (!switches) return [];
    const on = { user: await until(switches.user, () => true, ctx), project: await until(switches.project, () => true, ctx) };
    const list = hold((await templatesAt(ctx, where)) ?? unsaid());
    const looked = await list.read(ctx);
    if (looked.kind !== "found") throw new Error("The computer this chat works on can't be reached now.");
    // The project's come first, and the first of a name counts.
    return offered(looked.templates.filter(({ name }) => isCommand(name)), on).offered;
  } catch (error) {
    if (refused(error)) return [];
    throw error;
  } finally {
    for (const reference of held) reference.release();
  }
}

/**
 * The skills at `where` that the skills thing in effect leaves on, each whose name "/" can offer, as Roam finds them on
 * that computer. Nothing where Roam doesn't serve the list, or the person may not look at it.
 */
async function skillsAtWork(ctx: Ctx, where: Where): Promise<readonly SkillUse[]> {
  const held: Held[] = [];
  const hold = <T extends Held>(reference: T): T => {
    held.push(reference);
    return reference;
  };
  try {
    const { list: things } = hold(await ctx.get(ThingsList, { workspace: where.workspace, kind: SkillsKind.name, from: "" }));
    const row = (await until(things, () => true, ctx)).rows.findLast(({ hidden }) => !hidden);
    const thing = row && idOf(SkillsKind, row);
    const switches = thing && withTicks(hold(await ctx.get(SkillsKind.contract, { workspace: where.workspace, thing })), "read");
    if (!switches) return [];
    const on = { user: await until(switches.user, () => true, ctx), project: await until(switches.project, () => true, ctx) };
    const look = await skillsAt(ctx, where);
    if (look === undefined) return [];
    const list = hold(look);
    const looked = await list.read(ctx);
    if (looked.kind !== "found") throw new Error("The computer this chat works on can't be reached now.");
    return offered(looked.skills.filter(({ name }) => isSkillCommand(name)), on).offered;
  } catch (error) {
    if (refused(error)) return [];
    throw error;
  } finally {
    for (const reference of held) reference.release();
  }
}

/**
 * The skills chat `chat` can use now, given `ms` to answer: empty where there are none, or none came in time (a computer
 * that is off answers late or never). The message goes as it was written then.
 */
async function skillsOf(ctx: Ctx, chat: string, ms: number): Promise<readonly SkillUse[]> {
  const work = (async () => {
    const { session: workspace, at } = await workplaceOf(ctx, chat);
    return at === null ? [] : skillsAtWork(ctx, { workspace, machine: at.machine, folder: at.folder });
  })().catch((): readonly SkillUse[] => []);
  return within(ms, work, (): readonly SkillUse[] => []);
}

/** The prompt templates chat `chat` can use now, given `ms` to answer: empty where there are none, or none came in time. */
async function templatesOf(ctx: Ctx, chat: string, ms: number): Promise<readonly TemplateUse[]> {
  const work = (async () => {
    const { session: workspace, at } = await workplaceOf(ctx, chat);
    return at === null ? [] : templatesAtWork(ctx, { workspace, machine: at.machine, folder: at.folder });
  })().catch((): readonly TemplateUse[] => []);
  return within(ms, work, (): readonly TemplateUse[] => []);
}

/** Bounds of one listing, as Oppi's server has them. */
const PATHS = { exclude: [...SEARCH_IGNORE_DIRS], maxEntries: 50_000, timeoutMs: 10_000 };
/** How old a list may be, as Oppi's server has it. */
const LIST_MS = 30_000;
const LISTS_MAX = 20;
/** Names looked at before others get their turn. */
const BATCH = 1000;
type FileList = { readonly value: { paths: string[]; truncated: boolean }; readonly etag: string };
/** The newest list of each folder, by its computer: whoever may open the folder may see all of it. */
const lists = new Map<string, { readonly until: number; readonly list: Promise<FileList> }>();

/** The files below `opened`'s folder, listed by its computer in one go, as it does for Roam's own `Files`. */
async function listFiles({ root, placedRoot, isRefused }: OpenedRoot, { things, machines }: Computers): Promise<FileList> {
  // Not in the scope of whoever asks first: others wait for the same list.
  const machine = await reachMachine(things, machines(), root.workspace, root.machine, BACKGROUND_CONTEXT);
  const listed = await machine?.env.listFiles?.(placedRoot, PATHS, BACKGROUND_CONTEXT);
  if (!listed?.ok) throw new Error("This computer can't list its files.");
  const listing = listed.value;
  const paths: string[] = [];
  for (const [index, { path, kind }] of listing.entries.entries()) {
    if (index % BATCH === BATCH - 1) await setImmediate();
    if (kind !== "file" || path.endsWith(".DS_Store") || SEARCH_ROOT_IGNORE_DIRS.has(path.split("/", 1)[0] ?? "")) continue;
    if (!isRefused(appendedPath(placedRoot, path) ?? "")) paths.push(path);
  }
  const value = { paths, truncated: listing.truncated };
  return { value, etag: `"paths-${createHash("sha256").update(JSON.stringify(value)).digest("base64url")}"` };
}

function listOnce(opened: OpenedRoot, computers: Computers): Promise<FileList> {
  const now = Date.now();
  const key = `${opened.root.machine}\n${opened.placedRoot}`;
  const known = lists.get(key);
  if (known !== undefined && known.until > now) return known.list;
  const made = { until: now + LIST_MS, list: listFiles(opened, computers) };
  lists.delete(key);
  lists.set(key, made);
  for (const oldest of lists.keys()) if (lists.size > LISTS_MAX) lists.delete(oldest);
  made.list.catch(() => {
    if (lists.get(key) === made) lists.delete(key);
  });
  return made.list;
}

/**
 * `GET /workspaces/:workspace/paths`: the files the app finds "@" and its file search among, those of the folder chat
 * `?sessionId=` works in or else the project's own. The folder is opened as the person each time, before and after.
 */
export async function filePaths(request: HttpRequest, ctx: Ctx, place: WorkspaceId, computers: Computers): Promise<HttpResponse> {
  try {
    const chat = request.query.get("sessionId");
    const root = chat ? await resolveSessionRoot(ctx, chat) : await resolveProjectRoot(ctx, place);
    const opened = await openRoot(ctx, root, computers.local());
    try {
      const home = await until(opened.files.home, () => true, ctx);
      // Everything on a computer, or all a person has there, is no project: walking it takes minutes and opens what macOS guards.
      if (home.kind !== "found" || pathBelow(opened.placedRoot, home.home) !== undefined) return { kind: "json", value: { paths: [], truncated: true } };
      const { value, etag } = await listOnce(opened, computers);
      // The right to it may be gone meanwhile, or its name lead elsewhere.
      if ((await opened.files.folder({ path: root.folder }, ctx)) !== opened.placedRoot) throw new Error("The folder changed while it was listed.");
      const headers = { ETag: etag, "Cache-Control": "private, no-cache" };
      return request.headers.get("if-none-match") === etag ? { kind: "error", status: 304, headers } : { kind: "json", value, headers };
    } finally {
      opened.release();
    }
  } catch (error) {
    return failureResponse(error);
  }
}

/** How long a send may look around, for its files and all: the app waits 4 seconds for a sign that its message came. */
const FIND_MS = 2000;
/** Files one message looks for, picked and typed each: Roam's agent is given the first 20 a message mentions. */
const FILES_MAX = 20;
/** What ends a sentence, not a path. */
const ENDS = ".,;:!?)]}'\"";

/** The paths typed after "@" in `text`, and where each begins with its "@"; pictures left out. */
export function typedPaths(text: string): { readonly path: string; readonly at: number }[] {
  const typed: { path: string; at: number }[] = [];
  for (let at = text.indexOf("@"); at >= 0 && typed.length < FILES_MAX; at = text.indexOf("@", at + 1)) {
    if (at > 0 && text[at - 1]!.trim() !== "") continue;
    let end = at + 1;
    while (end < text.length && text[end] !== "@" && text[end]!.trim() !== "") end += 1;
    while (end > at + 1 && ENDS.includes(text[end - 1]!)) end -= 1;
    const path = text.slice(at + 1, end);
    // The chat shows a mentioned picture in place of its words, so a picture's path in a sentence stays words.
    if (path !== "" && imageTypeOf(path) === undefined) typed.push({ path, at });
  }
  return typed;
}

/** Where the paths a person writes to chat `chat` are looked for: where it works, then its project's own folder. */
const rootsOf = (ctx: Ctx, chat: string) => [
  () => resolveSessionRoot(ctx, chat),
  async () => {
    const session = await sessionAt(ctx, parseChatId(chat).session);
    try {
      return await resolveProjectRoot(ctx, session.info.value.parent as WorkspaceId);
    } finally {
      session.release();
    }
  },
];

/** The folders of `rootsOf` there are, for this person; it asks no computer. */
export const chatFolders = async (ctx: Ctx, chat: string): Promise<Folder[]> =>
  (await Promise.allSettled(rootsOf(ctx, chat).map((root) => root()))).flatMap((root) => (root.status === "fulfilled" ? [root.value] : []));

/** The files and folders (with a slash at the end) `paths` name where chat `chat` works, else in its project's own folder. */
async function findFiles(ctx: Ctx, chat: string, paths: readonly string[], local: LocalMachine, ms: number): Promise<ReadonlyMap<string, MentionPart>> {
  const found = new Map<string, MentionPart>();
  const roots = rootsOf(ctx, chat);
  const look = async (rootOf: (typeof roots)[number]) => {
    const left = [...new Set(paths)].filter((path) => !found.has(path));
    if (left.length === 0) return;
    try {
      const root = await rootOf();
      const opened = await openRoot(ctx, root, local);
      try {
        await Promise.all(
          left.map(async (path) => {
            const relative = parseSafeRelativePath(path, { allowEmpty: false, allowTrailingSlash: true });
            if (!relative.ok) return;
            const target = await resolveTarget(opened, relative.normalized, path.endsWith("/") ? "directory" : "file", ctx).catch(() => undefined);
            if (target) found.set(path, { kind: "mention", type: FILE_MENTION as never, subject: { machine: root.machine, path: target.lexicalPath }, label: path });
          }),
        );
      } finally {
        opened.release();
      }
    } catch {
      // No folder, no right to it, or its computer is off: the message goes as it was written.
    }
  };
  // A copy: what is found later comes too late.
  return within(ms, look(roots[0]!).then(() => look(roots[1]!)).then(() => found), () => new Map(found));
}

/** What Roam gives the agent of one mention at most, and of a message's first 20 together. */
const MENTION = { lines: 2000, bytes: 50 * 1024, all: 200 * 1024, read: 20 };

/**
 * Whether the comments of a message can go in their mention alone, after `before` others and with `mentions` in all: the
 * session's worker has to know it, and Roam cuts what is long and leaves out what comes late.
 */
async function fitsApart(ctx: Ctx, { session, conversation }: OpenSession, mention: MentionPart & { readonly subject: Comments }, before: number, mentions: number): Promise<boolean> {
  const { text } = mention.subject;
  const share = Math.min(MENTION.bytes, Math.floor(MENTION.all / Math.min(MENTION.read, mentions)));
  // The mention's own line counts too.
  if (before >= MENTION.read || Buffer.byteLength(text) > share - 1024 || text.split("\n").length > MENTION.lines) return false;
  const worker = await ctx.get(Mentions, { session, conversation });
  try {
    const [found] = (await withTicks(worker, "send")?.check({ mentions: [{ type: mention.type, subject: mention.subject }] }, ctx)) ?? [];
    return found === "readable";
  } finally {
    worker.release();
  }
}

/** The skill command `text` begins with, `/skill:<name>`: the skill's name, and where its words begin. */
function typedSkillIn(text: string): { readonly name: string; readonly end: number } | undefined {
  const command = /^\/skill:([^\s]+)/.exec(text);
  return command !== null && isSkillCommand(command[1]!) ? { name: command[1]!, end: command[0].length } : undefined;
}

/**
 * What the app sends to a chat, as the parts of a Roam message: its words with the paths in them as mentions, the things
 * sent with it, the comments, the uploads, then the files picked with "@". The words come first: "/" counts only there.
 * A message that begins with a skill's command goes as Roam's own mention of that skill, then the words after it; a name
 * no skill of the chat's has stays words. Call it for someone who may send there.
 */
export async function messageParts(
  ctx: Ctx,
  open: OpenSession,
  { message, things = [], comments = [], uploads }: { readonly message: string; readonly things?: readonly MentionPart[]; readonly comments?: readonly PromptContextItem[] | undefined; readonly uploads: readonly MentionPart[] },
  local: LocalMachine,
): Promise<SendPart[]> {
  const end = Date.now() + FIND_MS;
  const left = () => Math.max(0, end - Date.now());
  const picked = pickedFiles(message);
  const typed = typedPaths(picked.text);
  // More than the agent is given stay paths, which it can read itself.
  const few = picked.files.length <= FILES_MAX;
  const wanted = [...(few ? picked.files : []), ...typed.map(({ path }) => path)];
  // The skill's and template's looks run beside the files', within the one time a send has.
  const command = typedSkillIn(message);
  const skills = command ? skillsOf(ctx, open.id, left()) : undefined;
  const templates = command ? templatesOf(ctx, open.id, left()) : undefined;
  const found = wanted.length > 0 ? await findFiles(ctx, open.id, wanted, local, left()) : new Map<string, MentionPart>();
  // One that isn't there leaves the list as the app wrote it: half of it would read as all.
  const files = few && picked.files.every((path) => found.has(path)) ? picked.files.map((path) => found.get(path)!) : undefined;
  const words = files ? picked.text : message;
  const isTemplate = command && templates && (await templates).some(({ name }) => name === `skill:${command.name}`);
  const skill = command && skills && !isTemplate && (await skills).some(({ name }) => name === command.name) ? command : undefined;
  const parts: SendPart[] = [];
  let from = 0;
  if (skill !== undefined) {
    parts.push({ kind: "mention", type: SKILL_MENTION as never, subject: { name: skill.name }, label: skill.name });
    from = skill.end;
  }
  for (const { path, at } of typed) {
    if (at < from) continue;
    const mention = found.get(path);
    if (mention === undefined) continue;
    parts.push(words.slice(from, at), mention);
    from = at + 1 + path.length;
  }
  parts.push(words.slice(from));
  for (const [index, thing] of things.entries()) parts.push(index > 0 || words.trim() ? " " : "", thing);
  if (comments.length > 0) {
    const before = parts.filter((part) => typeof part !== "string").length;
    // What follows a template's name goes through Roam as its arguments, which loses lines and quotation marks. A skill's
    // mention comes first instead, so its words are no arguments.
    let [mention, text] = commentParts(comments, words.startsWith("/") && skill === undefined);
    const fits = async () => fitsApart(ctx, open, mention, before, before + 1 + uploads.length + (files?.length ?? 0)).catch(() => false);
    if (mention.subject.apart && !(await within(left(), fits(), () => false))) [mention, text] = commentParts(comments, false);
    parts.push(words.trim() || things.length > 0 ? "\n\n" : "", mention, text);
  }
  const isPicture = ({ label }: MentionPart) => imageTypeOf(label) !== undefined;
  // Each mention's words need a space before them, as Roam's composer puts one.
  for (const mention of [...uploads, ...(files ?? []).filter(isPicture)]) parts.push(" ", mention);
  for (const [index, mention] of (files ?? []).filter((file) => !isPicture(file)).entries()) parts.push(index > 0 ? "\n" : parts.some(Boolean) ? "\n\n" : "", mention);
  return parts.filter((part) => part !== "");
}
