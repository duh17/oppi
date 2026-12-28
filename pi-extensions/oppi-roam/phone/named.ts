// What a path written in a chat names: one that the person taps (`GET /workspaces/:workspace/named-path`), and many at once,
// so that the app marks only those that name something (`POST /workspaces/:workspace/named-paths`). In Pi Roam's order (its
// `plugins/files/file-path.ts`), so a tap here and a press on its page open the same: the path where the chat works, `~` in
// that computer's home, then in the folders its answer names near it, then what ends in it below the chat's folder; a full
// path is never searched.
//
// Inside the chat's folder or its project's, the app opens what it names as any file there. A file outside both is one
// file to read (`readNamed`), never a folder there, a list or a search. Whoever has Use on the computer opens any by its
// full path, as on Pi Roam's page; Pi Roam is asked for that each time (`hasUse`). Where macOS might ask, only once they
// tapped its path in the chat: the app also reads by itself, such as a picture for its tile. Anybody else, and they without
// that tap, only one that a message of the chat names, which this plugin looks up itself before it asks the computer: all
// that no message names gets one answer, whether it is there or not.

import { setImmediate } from "node:timers/promises";
import { awaitWithContext, type Ctx, fileUrlPath, isFullPath, lastName, parentPath, pathBelow, pathParts, resolvedPath, until, withAbortSignal, type WorkspaceId, withTicks } from "@earendil-works/pi-roam/v1";
import type { FileEntry } from "@earendil-works/pi-roam/v1/files";
import { type HttpRequest, type HttpResponse, Marked } from "@earendil-works/pi-roam/v1/server";
import type { Entry, JsonRecord } from "../core/oppi.js";
import { BrowseFailure, CREDENTIAL_REFUSED, currentFile, failureResponse, type FileReadLimiter, type LocalMachine, messageKeyOf, NO_FOLDER_CODE, type OpenedFiles, openFiles, type OpenedRoot, openRoot, phoneKeyOf, placeRoot, resolveProjectRoot, resolveSessionRoot, resolveTarget } from "./browse.ts";
import { hasHomeCredentialName } from "./credentials.ts";
import { saidFrom } from "./entries.ts";
import { refused } from "./follow.ts";
import { READ } from "./history.ts";
import { allowed, openSession, parseChatId, sessionAt } from "./session.ts";

/** The longest path there is, as Pi Roam's mentions have it. */
export const PATH_MAX = 4096;
/** The most `Files.search` takes. */
const QUERY_MAX = 200;
/** How far back a chat is looked through for the message that names a file. */
const ENTRIES_MAX = 2000;
/** The longest message a name is looked for in: Marked takes a time that grows with the square of some texts. */
const TEXT_MAX = 16 * 1024;
/** The largest file read from outside the folders: as large as one the phone may attach. */
export const NAMED_MAX = 100 * 1024 * 1024;
export const TOO_BIG = "This file is over 100 MB, so it opens only on your computer.";
/** How long the computer may take: the app gives a request up after 15 seconds, and then has no words. */
const ANSWER_MS = 8000;
export const NO_ANSWER = "Your computer didn't answer in time. macOS may be asking there whether Pi may open this folder: answer that, then try again.";
export const NOT_NAMED = "This file is on your computer, outside this chat's folders.";

const FROM_HOME = /^~(?:[\\/]|$)/;
/** Path `written` full, as Pi Roam's coding tools place it; undefined for another person's home. */
export function placedPath(home: string, folder: string, written: string): string | undefined {
  if (FROM_HOME.test(written)) return resolvedPath(home, written.slice(2));
  return written.startsWith("~") ? undefined : resolvedPath(folder, written);
}

/** The line after a path: `:12`, `:12-20`, `#L12`. */
const LINE = /(?::\d+(?:[:-]\d+)?|#L\d+(?:-L?\d+)?)$/;
const marked = new Marked({ gfm: true });

/** The code spans of Markdown `text` that can be links of their own, as the app's parser and Pi Roam's page find them. */
export function codeSpans(text: string): string[] {
  const spans: string[] = [];
  const read = (tokens: unknown): void => {
    if (!Array.isArray(tokens)) return;
    for (const token of tokens as (JsonRecord | JsonRecord[])[]) {
      if (Array.isArray(token)) read(token);
      else if (token.type === "codespan") spans.push(String(token.text));
      else if (token.type !== "link") for (const inner of [token.tokens, token.items, token.header, token.rows]) read(inner);
    }
  };
  read(marked.lexer(text));
  return spans;
}

/** Code span `code` as the path it is written as, its line and `file://` left out; undefined for one with a blank, which is none. */
export function writtenPath(code: string): string | undefined {
  if (/\s/.test(code)) return undefined;
  const written = code.replace(LINE, "");
  if (!written.startsWith("file://")) return written;
  const address = URL.parse(written);
  if (address === null || !["", "localhost"].includes(address.host)) return undefined;
  try {
    return fileUrlPath(address);
  } catch {
    return undefined;
  }
}

/** The same without a parser, in one pass over `text`: also those in a block of code or a link, and none in two backticks. */
export const quickSpans = (text: string): string[] => Array.from(text.matchAll(/`([^`\n]+)`/g), ({ 1: code = "" }) => code);

/** Whether `text` names file `path` in backticks, as `place` places what is written there. `spans`: how its code spans are read. */
export function namesPath(text: string, path: string, place: (written: string) => string | undefined, spans = codeSpans): boolean {
  // All of Pi Roam waits while one is parsed, and most messages can't name it.
  if (text.length > TEXT_MAX || !text.includes("`") || !(text.includes(lastName(path)) || text.includes("file://"))) return false;
  try {
    return spans(text).some((code) => {
      const written = writtenPath(code);
      return written !== undefined && place(written) === path;
    });
  } catch {
    // Nested deeper than Marked goes.
    return false;
  }
}

/** The words of `entry` the chat shows as said: a person's or another agent's message, or an answer. No tool's output, no file a message brought. */
function saidIn(entry: Entry): string[] {
  if (entry.kind === "pi.harness.input") return [saidFrom(entry.model?.[0]?.content, entry).text];
  return (entry.model ?? []).flatMap(({ role, content }) =>
    role === "assistant" && Array.isArray(content) ? (content as JsonRecord[]).flatMap(({ type, text }) => (type === "text" ? [String(text)] : [])) : [],
  );
}

type Bounds = { readonly order: "ascending"; readonly minEntry: never; readonly limit: number } | { readonly order: "descending"; readonly maxEntry?: never; readonly limit: number };
type Page = (bounds: Bounds) => Promise<{ readonly items: readonly unknown[]; readonly more: boolean }>;

/** The turn asked for last, by any search: one message is looked into at a time, and all else in Pi Roam runs before the next. */
let turn: Promise<unknown> = Promise.resolve();
const nextTurn = () => (turn = turn.then(() => setImmediate()));

/** What the newest messages of a chat say, as far as it was read: a page full of files asks for each, and it is read once. */
export class Said {
  /** Texts that can name a file: from the first one read backwards, and those that came since. */
  readonly #older: string[] = [];
  readonly #newer: string[] = [];
  #newest: number | undefined;
  #before: number | undefined;
  #seen = 0;
  #more = true;
  #reading: Promise<void> = Promise.resolve();

  /** Reads by `read`, once those before are done, each of which may fail for itself. */
  #next(read: () => Promise<void>): Promise<void> {
    return (this.#reading = this.#reading.catch(() => {}).then(read));
  }

  #back = async (read: Page): Promise<void> => {
    const page = await read({ order: "descending", limit: READ, ...(this.#before === undefined ? {} : { maxEntry: (this.#before - 1) as never }) });
    const entries = page.items as Entry[];
    this.#older.push(...entries.flatMap(mayName));
    this.#newest ??= Math.max(0, ...entries.map(({ id }) => id));
    this.#before = Math.min(...entries.map(({ id }) => id));
    this.#seen += READ;
    this.#more = page.more && entries.length > 0 && this.#before > 1 && this.#seen < ENTRIES_MAX;
  };

  #on = async (read: Page): Promise<void> => {
    for (let more = this.#newest !== undefined; more; ) {
      const page = await read({ order: "ascending", minEntry: (this.#newest! + 1) as never, limit: READ });
      const entries = page.items as Entry[];
      this.#newer.push(...entries.flatMap(mayName));
      this.#newest = Math.max(this.#newest!, ...entries.map(({ id }) => id));
      more = page.more && entries.length > 0;
    }
  };

  /** Whether one of them names `path`; false after `ms`, when nobody waits for it any more. */
  async names(read: Page, path: string, place: (written: string) => string | undefined, ms: number, spans = codeSpans): Promise<boolean> {
    const end = Date.now() + ms;
    const name = lastName(path);
    const isIn = async (texts: readonly string[], from: number): Promise<boolean | undefined> => {
      for (let at = from; at < texts.length; at += 1) {
        const text = texts[at]!;
        const mayBe = text.includes(name) || text.includes("file://");
        if (mayBe || at % READ === 0) await nextTurn();
        if (Date.now() > end) return undefined;
        if (mayBe && namesPath(text, path, place, spans)) return true;
      }
      return false;
    };
    await this.#next(() => this.#on(read));
    const since = await isIn(this.#newer, 0);
    if (since !== false) return since ?? false;
    for (let from = 0; ; ) {
      const to = this.#older.length;
      const found = await isIn(this.#older, from);
      if (found !== false) return found ?? false;
      from = to;
      // Another search may have read on meanwhile.
      if (this.#older.length === to) {
        if (!this.#more || Date.now() > end) return false;
        await this.#next(async () => {
          if (this.#older.length === to && this.#more) await this.#back(read);
        });
      }
    }
  }
}
const mayName = (entry: Entry): string[] => saidIn(entry).filter((text) => text.length <= TEXT_MAX && text.includes("`"));

/** By chat, for a while after it was asked last. Never who may read the chat. */
const said = new Map<string, { readonly said: Said; timer?: NodeJS.Timeout }>();
const SAID_MS = 30_000;
const CHATS_MAX = 4;
function saidOf(chat: string): Said {
  const kept = said.get(chat) ?? { said: new Said() };
  clearTimeout(kept.timer);
  said.delete(chat);
  for (const [oldest, { timer }] of said)
    if (said.size >= CHATS_MAX) {
      clearTimeout(timer);
      said.delete(oldest);
    }
  said.set(chat, kept);
  kept.timer = setTimeout(() => said.delete(chat), SAID_MS).unref();
  return kept.said;
}

/** What was found named, by chat and path: it stays so, and the app reads a clip piece by piece. Never who may read the chat. */
const known = new Set<string>();
const KNOWN_MAX = 200;
function remember(paths: Set<string>, key: string): void {
  for (const oldest of paths) if (paths.size >= KNOWN_MAX) paths.delete(oldest);
  paths.add(key);
}
/** What a person with Use tapped outside the folders, by phone, chat and path: nothing in the read that follows says so. */
const tapped = new Set<string>();
const tapOf = (ctx: Ctx, chat: string, path: string) => `${phoneKeyOf(ctx)}\n${chat}\n${path}`;

/**
 * Whether a message of chat `chat`, which this person must be allowed to read, names `path`. `isQuick`: for what nobody
 * tapped, which must cost next to nothing whatever the messages hold. It opens no file.
 */
async function chatNames(ctx: Ctx, chat: string, path: string, place: (written: string) => string | undefined, isQuick = false): Promise<boolean> {
  const read = allowed(withTicks((await openSession(ctx, chat)).feed, "read"), "read it");
  const key = `${chat}\n${isQuick}\n${path}`;
  if (known.has(key)) return true;
  if (!(await saidOf(chat).names((bounds) => read.entries(bounds, ctx), path, place, ANSWER_MS, isQuick ? quickSpans : codeSpans))) return false;
  remember(known, key);
  return true;
}

const homeOf = async ({ files }: OpenedFiles, ctx: Ctx): Promise<string> => {
  const read = await until(files.home, () => true, ctx);
  if (read.kind === "found") return read.home;
  throw new BrowseFailure(503, "This computer isn't reachable right now.");
};

/** Whether the person has Use on the computer now, where the chat is: then Pi Roam opens every file there for them. */
const hasUse = async ({ files }: OpenedFiles, ctx: Ctx): Promise<boolean> => (await until(files.access, () => true, ctx)).kind === "use";

/** Where the folder of `opened` really is, or the refusal when it is gone, as a removed worktree: files outside it still open. */
const placedOrGone = (opened: OpenedFiles, ctx: Ctx): Promise<string | BrowseFailure> =>
  placeRoot(opened, ctx).catch((error: unknown) => {
    if (error instanceof BrowseFailure && error.code === NO_FOLDER_CODE) return error;
    throw error;
  });

/** Whether a file outside the folders has a name that is only ordinary in a project (`tokens.json`), as written or where it leads. */
const secretOutside = (path: string, { path: real }: FileEntry) => hasHomeCredentialName(path) || hasHomeCredentialName(real);

/** Opens file `path`, full, outside chat `chat`'s folders, to read: for a person without Use only where a message of the chat names it. */
async function openNamed(ctx: Ctx, chat: string, path: string, local: LocalMachine) {
  const refuse = () => new BrowseFailure(403, NOT_NAMED);
  if (path.length > PATH_MAX || resolvedPath(path, "") !== path) throw refuse();
  const root = await resolveSessionRoot(ctx, chat);
  const work = await openFiles(ctx, root, local);
  let folder: string;
  let name: string;
  try {
    const [home, placedRoot] = await Promise.all([homeOf(work, ctx), placedOrGone(work, ctx)]);
    const own = [root.folder, placedRoot].filter((each) => typeof each === "string");
    const isOpen = (await hasUse(work, ctx)) ? (at: string) => tapped.has(tapOf(ctx, chat, path)) || !isGuarded(home, own, at) : () => false;
    const isNamed = () => chatNames(ctx, chat, path, (written) => placedPath(home, root.folder, written));
    // Before the computer is asked: a refusal must not tell whether there is such a file.
    if (!isOpen(path) && !(await isNamed())) throw refuse();
    if (work.isRefused(path)) throw new BrowseFailure(403, CREDENTIAL_REFUSED, "credential_file");
    const info = await work.files.info({ path }, ctx);
    if (info.kind !== "file" || (!isOpen(info.path) && !(await isNamed()))) throw refuse();
    if (secretOutside(path, info)) throw new BrowseFailure(403, CREDENTIAL_REFUSED, "credential_file");
    if (info.size > NAMED_MAX) throw new BrowseFailure(413, TOO_BIG);
    // Where it really is: from here on the rules for a file in a folder hold, credentials and links that move included.
    folder = parentPath(info.path) ?? "";
    name = lastName(info.path);
  } finally {
    work.release();
  }
  const opened = await openRoot(ctx, { ...root, folder }, local);
  try {
    return { opened, ...(await resolveTarget(opened, name, "file", ctx)) };
  } catch (error) {
    opened.release();
    throw error;
  }
}

/** What a tap found: a file or folder in one of the two folders, or with a full `path` one file outside them, to be read as the chat's. */
type Named = { readonly origin: "session" | "workspace"; readonly path: string; readonly kind: "file" | "directory" };
/** `outside`: it is there, but outside the folders and not to be opened here. `partial`: the search was cut short. `unseen`: only a tap looks there. */
type Answer = { readonly matches: readonly Named[]; readonly outside?: true; readonly partial?: true; readonly unseen?: true };
const NOTHING: Answer = { matches: [] };
const OUTSIDE: Answer = { matches: [], outside: true };
const UNSEEN: Answer = { matches: [], unseen: true };

/** What macOS asks about before Pi may read it, in the home folder. */
const GUARDED = ["Documents", "Desktop", "Downloads", "Pictures", "Library/Mobile Documents", "Library/CloudStorage", "Library/Containers", "Library/Group Containers"];
/** Other disks, and macOS's other names for every place. */
const ELSEWHERE = /^\/(?:volumes|system\/volumes|\.nofollow|\.resolve|\.vol)(?:\/|$)/;
/**
 * Whether full path `path`, outside the chat's `folders`, is where looking may bring up macOS's question on the computer,
 * or wake another disk: only a tap does that. Also below a folder that holds such a place, as the home folder does.
 */
export function isGuarded(home: string, folders: readonly string[], path: string): boolean {
  const plain = (each: string) => each.normalize("NFC").toLowerCase();
  const isIn = (folder: string, each: string) => each === folder || each.startsWith(`${folder}/`);
  const asked = plain(path);
  const own = folders.map(plain).filter((folder) => isIn(folder, asked));
  if (ELSEWHERE.test(asked)) return !own.some((folder) => ELSEWHERE.test(folder));
  const place = GUARDED.map((name) => plain(`${home}/${name}`)).find((each) => isIn(each, asked));
  return place !== undefined && !own.some((folder) => isIn(place, folder));
}

const kindOf = ({ kind }: FileEntry): Named["kind"] => (kind === "directory" ? "directory" : "file");
const endsIn = (names: readonly string[], tail: readonly string[]) => tail.length > 0 && tail.length <= names.length && tail.every((name, at) => names[names.length - tail.length + at] === name);

/** What below `opened` ends in the relative path `written`, as the person may open it: Pi Roam's own search, as its page asks it. */
async function endingIn(opened: OpenedRoot, origin: Named["origin"], written: string, home: string, ctx: Ctx): Promise<Answer> {
  const { files, placedRoot } = opened;
  // As for "@": a whole computer, or all a person has there, isn't searched.
  if (pathBelow(placedRoot, home) !== undefined) return { ...NOTHING, partial: true };
  const below = pathParts(placedRoot)?.names.length ?? 0;
  const wanted = pathParts(placedRoot, written)?.names.slice(below) ?? [];
  if (wanted.length === 0) return NOTHING;
  const found = await files.search({ folder: placedRoot, query: written.replace(/[\\/]+$/, "").slice(0, QUERY_MAX) }, ctx);
  const ending = found.files.filter(({ path, kind }) => (kind === "directory" || !/[\\/]$/.test(written)) && endsIn(pathParts(placedRoot, path)?.names.slice(below) ?? [], wanted));
  const matches = await Promise.all(
    ending.map(async ({ path, kind }): Promise<Named[]> => {
      // One that leads out of the folder, holds credentials or went meanwhile isn't offered.
      const there = await resolveTarget(opened, path, kind, ctx).catch(() => undefined);
      return there ? [{ origin, path, kind }] : [];
    }),
  );
  return { matches: matches.flat(), ...(found.partial ? { partial: true } : {}) };
}

/** A path as written, and the folders its answer names near it, nearest first: the agent named a folder once, then its files by name alone. */
export type Asked = { readonly path: string; readonly folders: readonly string[]; /** An answer of the chat, which is being sent, names it. */ readonly isNamed?: true };
/** The most folders one path is tried in, as Pi Roam's page has it. */
export const NEAR_MAX = 3;

/**
 * Runs `work` with what says what a path names where chat `chat` works, or without one in project `place`. The folder,
 * the home and the project are looked up once for all it asks, and each path is searched for once. `isTapped`: a person
 * asks for this one path; else nothing is read that takes long, and nowhere it might be noticed on the computer.
 */
async function naming<T>(ctx: Ctx, place: WorkspaceId | undefined, chat: string | undefined, local: LocalMachine, isTapped: boolean, work: (names: (asked: Asked) => Promise<Answer>) => Promise<T>): Promise<T> {
  const root = chat ? await resolveSessionRoot(ctx, chat) : await resolveProjectRoot(ctx, place as WorkspaceId);
  const opened = await openFiles(ctx, root, local);
  try {
    const [home, placedRoot] = await Promise.all([homeOf(opened, ctx), placedOrGone(opened, ctx)]);
    const own = [root.folder, placedRoot].filter((each) => typeof each === "string");
    const placed = (written: string) => placedPath(home, root.folder, written);
    let project: ReturnType<typeof projectFolder> | undefined;
    const projectNow = async () => (chat ? await (project ??= projectFolder(ctx, chat, root.machine, local)) : undefined);
    const inProject = async (path: string) => {
      const folder = await projectNow();
      return folder ? pathBelow(folder, path) : undefined;
    };
    let use: Promise<boolean> | undefined;
    /** What is at `full`; undefined where nothing is, as far as this person may know. `how`: put together from a folder named near it, or named by the message itself. */
    const at = async (full: string, how?: "near" | "named"): Promise<Answer | undefined> => {
      if (opened.isRefused(full)) throw new BrowseFailure(403, CREDENTIAL_REFUSED, "credential_file");
      const mayOpen = async () => chat !== undefined && (how === "named" || (await (use ??= hasUse(opened, ctx))) || (await chatNames(ctx, chat, full, placed, !isTapped)));
      const isInChat = own.some((folder) => pathBelow(folder, full) !== undefined);
      // Before the computer is asked: no answer may tell who has no Use whether there is something nobody named.
      const isOutside = !isInChat && !(await inProject(full));
      if (!isTapped) {
        if (isOutside && how === "near") return OUTSIDE;
        const folders = [...own, isInChat ? undefined : await projectNow()].filter((folder) => folder !== undefined);
        if (isGuarded(home, folders, full)) return how === "near" ? OUTSIDE : UNSEEN;
      }
      if (isOutside && !(await mayOpen())) return OUTSIDE;
      let info: FileEntry;
      try {
        info = await opened.files.info({ path: full }, ctx);
      } catch (error) {
        const key = messageKeyOf(error);
        if (key === "unreachable") throw error;
        if (key === "notFound" || key === "notFolder" || !(await mayOpen())) return undefined;
        if (key === "outsideFolders") return OUTSIDE;
        throw error;
      }
      const kind = kindOf(info);
      const within = typeof placedRoot === "string" ? pathBelow(placedRoot, info.path) : undefined;
      const ofProject = within ? undefined : await inProject(info.path);
      // A link in the folders that leads out of them: that something is there is said only to who may open it.
      if (!within && !ofProject && !(await mayOpen())) return undefined;
      if (opened.isRefused(info.path)) throw new BrowseFailure(403, CREDENTIAL_REFUSED, "credential_file");
      if (within) return { matches: [{ origin: root.kind, path: within.join("/"), kind }] };
      if (ofProject) return { matches: [{ origin: "workspace", path: ofProject.join("/"), kind }] };
      if (kind !== "file") return OUTSIDE;
      if (secretOutside(full, info)) throw new BrowseFailure(403, CREDENTIAL_REFUSED, "credential_file");
      if (isTapped && chat !== undefined && (await use)) remember(tapped, tapOf(ctx, chat, full));
      return { matches: [{ origin: "session", path: full, kind }] };
    };
    const searches = new Map<string, Promise<Answer>>();
    return await work(async ({ path: written, folders, isNamed }) => {
      const full = placed(written);
      if (full === undefined) return NOTHING;
      const isFull = isFullPath(written) || FROM_HOME.test(written);
      if (typeof placedRoot !== "string" && (!isFull || pathBelow(root.folder, full))) {
        if (isTapped) throw placedRoot;
        return NOTHING;
      }
      const there = await at(full, isNamed && "named");
      if (there?.matches.length) return there;
      if (isFull || typeof placedRoot !== "string") return there ?? NOTHING;
      const bases = folders.slice(0, NEAR_MAX).map(placed);
      const near = await Promise.all(
        [...new Set(bases.map((base) => base && placedPath(home, base, written)))].map((each) => (each === undefined || each === full ? undefined : at(each, "near").catch(notRefused))),
      );
      const found = near.find((answer) => answer?.matches.length) ?? there;
      if (found) return found;
      const search = searches.get(written) ?? endingIn({ ...opened, placedRoot }, root.kind, written, home, ctx);
      searches.set(written, search);
      return search;
    });
  } finally {
    opened.release();
  }
}
/** A file nobody asked for by its place isn't refused, it isn't offered. */
const notRefused = (error: unknown): undefined => {
  if (!(error instanceof BrowseFailure && error.status === 403)) throw error;
};

/** Where the folder of chat `chat`'s project really is; undefined when that is another computer than `machine`, or none this person may open. */
async function projectFolder(ctx: Ctx, chat: string, machine: string, local: LocalMachine): Promise<string | undefined> {
  const session = await sessionAt(ctx, parseChatId(chat).session);
  const parent = session.info.value.parent as WorkspaceId;
  session.release();
  try {
    const root = await resolveProjectRoot(ctx, parent);
    if (root.machine !== machine) return undefined;
    const project = await openRoot(ctx, root, local);
    project.release();
    return project.placedRoot;
  } catch (error) {
    if (error instanceof BrowseFailure || refused(error)) return undefined;
    throw error;
  }
}

/** What `work` gives, or words once it takes longer than `ms`: macOS holds a read in a folder it guards until somebody answers it. */
async function inTime<T>(work: Promise<T>, ms: number, ctx: Ctx): Promise<T> {
  // It may still fail once nobody waits.
  work.catch(() => {});
  const limited = withAbortSignal(AbortSignal.timeout(ms), ctx);
  try {
    return await awaitWithContext(work, limited);
  } catch (error) {
    ctx.abortSignal?.throwIfAborted();
    throw limited.abortSignal?.aborted ? new BrowseFailure(503, NO_ANSWER) : error;
  }
}

/** `GET` and `HEAD` `/files/current` of a file outside a chat's folders (`openNamed`), which has a full path; undefined for any other. */
export async function readNamed(request: HttpRequest, port: number, ctx: Ctx, local: LocalMachine, limiter?: FileReadLimiter, ms = ANSWER_MS): Promise<HttpResponse | undefined> {
  if (request.query.get("origin") !== "session" || !isFullPath(request.query.get("path") ?? "")) return undefined;
  try {
    return await inTime(currentFile(request, port, ctx, local, limiter, openNamed), ms, ctx);
  } catch (error) {
    return failureResponse(error);
  }
}

const isPath = (written: unknown): written is string => typeof written === "string" && written !== "" && written.length <= PATH_MAX && !written.includes("\0");

/**
 * `GET /workspaces/:workspace/named-path?path=&near=&sessionId=`: `Answer`, as the person. Without a chat, a path is one of
 * the project's document. `near`: each a folder named near it.
 */
export async function namedPath(request: HttpRequest, ctx: Ctx, place: WorkspaceId, local: LocalMachine): Promise<HttpResponse> {
  try {
    const path = request.query.get("path");
    if (!isPath(path)) throw new BrowseFailure(400, "path parameter required");
    const asked = { path, folders: request.query.getAll("near").filter(isPath) };
    return { kind: "json", value: (await inTime(naming(ctx, place, request.query.get("sessionId") || undefined, local, true, (names) => names(asked)), ANSWER_MS, ctx)) as never };
  } catch (error) {
    return failureResponse(error);
  }
}

/** The most paths one request asks for. */
export const MANY_MAX = 200;
/** How long it looks: whoever reads the chat waits for nothing, but the computer shouldn't work on for nobody. */
const MANY_MS = 5000;
/** How many paths it looks for at once: 73 of a chat took a median of 53 ms so and 90 by four, and Pi Roam's loop no longer. */
const AT_ONCE = 16;
/** `none`: nothing the person may open here, whatever the reason. `unseen`: only a tap looks there (`isGuarded`). `unknown`: not looked for to the end, so ask again. */
export type Kind = Named["kind"] | "none" | "unseen" | "unknown";

/**
 * `POST /workspaces/:workspace/named-paths` with `{ sessionId?, paths: [{ path, near? }] }`: whether each names something, by
 * the rule of `namedPath`, as `{ kinds }` in the order asked. For an app that marks only what is there.
 */
export async function namedPaths(request: HttpRequest, ctx: Ctx, place: WorkspaceId, local: LocalMachine, ms = MANY_MS): Promise<HttpResponse> {
  try {
    const { sessionId, paths } = ((await request.json()) ?? {}) as JsonRecord;
    const isAsked = (each: JsonRecord | null) => isPath(each?.path) && (each.near === undefined || (Array.isArray(each.near) && each.near.every(isPath)));
    if (!Array.isArray(paths) || paths.length > MANY_MAX || !paths.every(isAsked)) throw new BrowseFailure(400, `paths: at most ${MANY_MAX}, each with its path`);
    const asked = (paths as { path: string; near?: string[] }[]).map(({ path, near = [] }) => ({ path, folders: near }));
    const kinds = asked.map((): Kind => "unknown");
    await lookFor(ctx, place, typeof sessionId === "string" && sessionId ? sessionId : undefined, asked, kinds, local, ms);
    return { kind: "json", value: { kinds: [...kinds] } as never };
  } catch (error) {
    return failureResponse(error);
  }
}
/** Puts what each of `asked` names in `kinds`, by the rule of `namedPath` and in their order, for `ms` at most. */
export async function lookFor(ctx: Ctx, place: WorkspaceId | undefined, chat: string | undefined, asked: readonly Asked[], kinds: Kind[], local: LocalMachine, ms: number): Promise<void> {
  const looked = naming(ctx, place, chat, local, false, async (names) => {
    const end = Date.now() + ms;
    const left = asked.entries();
    const look = async () => {
      for (const [index, each] of left) {
        if (Date.now() > end) return;
        kinds[index] = await names(each).then(kindIn, failedKind);
      }
    };
    await Promise.all(Array.from({ length: AT_ONCE }, look));
  });
  // A folder that can't be opened at all is said as for one path.
  await inTime(looked, ms, ctx).catch((error: unknown) => {
    if (!(error instanceof BrowseFailure && error.message === NO_ANSWER)) throw error;
  });
}
const kindIn = ({ matches: [first], unseen }: Answer): Kind => first?.kind ?? (unseen ? "unseen" : "none");
const failedKind = (error: unknown): Kind => (error instanceof BrowseFailure && error.status === 403 ? "none" : "unknown");
