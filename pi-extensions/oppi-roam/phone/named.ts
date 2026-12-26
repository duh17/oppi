// What a path written in a chat names (`GET /workspaces/:workspace/named-path`): asked only when the person taps one. In
// Pi Roam's order (its `plugins/files/file-path.ts`), so a tap here and a press on its page open the same: the path where
// the chat works, `~` in that computer's home, then what ends in it below that folder; a full path is never searched.
//
// Inside the chat's folder or its project's, the app opens what it names as any file there. One file outside both is read
// only where a message of the chat names it (`readNamed`), which this plugin looks up itself before it asks the computer:
// never a folder there, a list or a search, and one answer for all that no message names, whether it is there or not.

import { setImmediate } from "node:timers/promises";
import { awaitWithContext, type Ctx, fileUrlPath, isFullPath, lastName, parentPath, pathBelow, pathParts, resolvedPath, until, withAbortSignal, type WorkspaceId, withTicks } from "@earendil-works/pi-roam/v1";
import type { FileEntry } from "@earendil-works/pi-roam/v1/files";
import { type HttpRequest, type HttpResponse, Marked } from "@earendil-works/pi-roam/v1/server";
import type { Entry, JsonRecord } from "../core/oppi.js";
import { BrowseFailure, CREDENTIAL_REFUSED, currentFile, failureResponse, type FileReadLimiter, type LocalMachine, messageKeyOf, type OpenedRoot, openRoot, resolveProjectRoot, resolveSessionRoot, resolveTarget } from "./browse.ts";
import { hasHomeCredentialName } from "./credentials.ts";
import { saidFrom } from "./entries.ts";
import { refused } from "./follow.ts";
import { READ } from "./history.ts";
import { allowed, openSession, parseChatId, sessionAt } from "./session.ts";

/** The longest path there is, as Pi Roam's mentions have it. */
const PATH_MAX = 4096;
/** The most `Files.search` takes. */
const QUERY_MAX = 200;
/** How far back a chat is looked through for the message that names a file. */
const ENTRIES_MAX = 2000;
/** The longest message a name is looked for in: Marked takes a time that grows with the square of some texts. */
const TEXT_MAX = 16 * 1024;
/** The largest file read from outside the folders: as large as one the phone may attach. */
export const NAMED_MAX = 100 * 1024 * 1024;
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

/** Whether `text` names file `path` in backticks, as `place` places what is written there. */
export function namesPath(text: string, path: string, place: (written: string) => string | undefined): boolean {
  // All of Pi Roam waits while one is parsed, and most messages can't name it.
  if (text.length > TEXT_MAX || !text.includes("`") || !(text.includes(lastName(path)) || text.includes("file://"))) return false;
  try {
    return codeSpans(text).some((code) => {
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
  async names(read: Page, path: string, place: (written: string) => string | undefined, ms: number): Promise<boolean> {
    const end = Date.now() + ms;
    const name = lastName(path);
    const isIn = async (texts: readonly string[], from: number): Promise<boolean | undefined> => {
      for (let at = from; at < texts.length; at += 1) {
        const text = texts[at]!;
        const mayBe = text.includes(name) || text.includes("file://");
        if (mayBe || at % READ === 0) await nextTurn();
        if (Date.now() > end) return undefined;
        if (mayBe && namesPath(text, path, place)) return true;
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

/** Whether a message of chat `chat`, which this person must be allowed to read, names `path`. */
async function chatNames(ctx: Ctx, chat: string, path: string, place: (written: string) => string | undefined): Promise<boolean> {
  const read = allowed(withTicks((await openSession(ctx, chat)).feed, "read"), "read it");
  const key = `${chat}\n${path}`;
  if (known.has(key)) return true;
  if (!(await saidOf(chat).names((bounds) => read.entries(bounds, ctx), path, place, ANSWER_MS))) return false;
  for (const oldest of known) if (known.size >= KNOWN_MAX) known.delete(oldest);
  known.add(key);
  return true;
}

const homeOf = async ({ files }: OpenedRoot, ctx: Ctx): Promise<string> => {
  const read = await until(files.home, () => true, ctx);
  if (read.kind === "found") return read.home;
  throw new BrowseFailure(503, "This computer isn't reachable right now.");
};

/** Whether a file outside the folders has a name that is only ordinary in a project (`tokens.json`), as written or where it leads. */
const secretOutside = (path: string, { path: real }: FileEntry) => hasHomeCredentialName(path) || hasHomeCredentialName(real);

/** Opens file `path`, full, outside chat `chat`'s folders, to read: only where a message of the chat names it. */
async function openNamed(ctx: Ctx, chat: string, path: string, local: LocalMachine) {
  const refuse = () => new BrowseFailure(403, NOT_NAMED);
  if (path.length > PATH_MAX || resolvedPath(path, "") !== path) throw refuse();
  const root = await resolveSessionRoot(ctx, chat);
  const work = await openRoot(ctx, root, local);
  let folder: string;
  let name: string;
  try {
    const home = await homeOf(work, ctx);
    // Before the computer is asked: a refusal must not tell whether there is such a file.
    if (!(await chatNames(ctx, chat, path, (written) => placedPath(home, root.folder, written)))) throw refuse();
    if (work.isRefused(path)) throw new BrowseFailure(403, CREDENTIAL_REFUSED, "credential_file");
    const info = await work.files.info({ path }, ctx);
    if (info.kind !== "file") throw refuse();
    if (secretOutside(path, info)) throw new BrowseFailure(403, CREDENTIAL_REFUSED, "credential_file");
    if (info.size > NAMED_MAX) throw new BrowseFailure(413, "This file is over 100 MB, so it opens only on your computer.");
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
/** `outside`: it is there, but outside the folders and not to be opened here. `partial`: the search was cut short. */
type Answer = { readonly matches: readonly Named[]; readonly outside?: true; readonly partial?: true };
const NOTHING: Answer = { matches: [] };
const OUTSIDE: Answer = { matches: [], outside: true };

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

async function namedBy(ctx: Ctx, place: WorkspaceId, chat: string | undefined, written: string, local: LocalMachine): Promise<Answer> {
  const root = chat ? await resolveSessionRoot(ctx, chat) : await resolveProjectRoot(ctx, place);
  const opened = await openRoot(ctx, root, local);
  try {
    const home = await homeOf(opened, ctx);
    const full = placedPath(home, root.folder, written);
    if (full === undefined) return NOTHING;
    if (opened.isRefused(full)) throw new BrowseFailure(403, CREDENTIAL_REFUSED, "credential_file");
    const isNamed = async () => chat !== undefined && (await chatNames(ctx, chat, full, (each) => placedPath(home, root.folder, each)));
    const isInChat = [root.folder, opened.placedRoot].some((folder) => pathBelow(folder, full) !== undefined);
    let project: ReturnType<typeof projectFolder> | undefined;
    const inProject = async (path: string) => {
      const folder = chat && (await (project ??= projectFolder(ctx, chat, root.machine, local)));
      return folder ? pathBelow(folder, path) : undefined;
    };
    // Before the computer is asked: no answer may tell whether there is something nobody named.
    if (!isInChat && !(await inProject(full)) && !(await isNamed())) return OUTSIDE;
    const miss = async () => (isFullPath(written) || FROM_HOME.test(written) ? NOTHING : await endingIn(opened, root.kind, written, home, ctx));
    let info: FileEntry;
    try {
      info = await opened.files.info({ path: full }, ctx);
    } catch (error) {
      const key = messageKeyOf(error);
      if (key === "unreachable") throw error;
      if (key === "notFound" || key === "notFolder" || !(await isNamed())) return await miss();
      if (key === "outsideFolders") return OUTSIDE;
      throw error;
    }
    const kind = kindOf(info);
    const within = pathBelow(opened.placedRoot, info.path);
    const ofProject = within ? undefined : await inProject(info.path);
    // A link in the folders that leads out of them: that something is there says only what a message names.
    if (!within && !ofProject && !(await isNamed())) return await miss();
    if (opened.isRefused(info.path)) throw new BrowseFailure(403, CREDENTIAL_REFUSED, "credential_file");
    if (within) return { matches: [{ origin: root.kind, path: within.join("/"), kind }] };
    if (ofProject) return { matches: [{ origin: "workspace", path: ofProject.join("/"), kind }] };
    if (kind !== "file") return OUTSIDE;
    if (secretOutside(full, info)) throw new BrowseFailure(403, CREDENTIAL_REFUSED, "credential_file");
    return { matches: [{ origin: "session", path: full, kind }] };
  } finally {
    opened.release();
  }
}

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

/** `GET /workspaces/:workspace/named-path?path=&sessionId=`: `Answer`, as the person. Without a chat, a path is one of the project's document. */
export async function namedPath(request: HttpRequest, ctx: Ctx, place: WorkspaceId, local: LocalMachine): Promise<HttpResponse> {
  try {
    const written = request.query.get("path") ?? "";
    if (written === "" || written.length > PATH_MAX || written.includes("\0")) throw new BrowseFailure(400, "path parameter required");
    return { kind: "json", value: (await inTime(namedBy(ctx, place, request.query.get("sessionId") || undefined, written, local), ANSWER_MS, ctx)) as never };
  } catch (error) {
    return failureResponse(error);
  }
}
