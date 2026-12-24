// The files a question offers, on Roam's server: read as the person who looks, from where the agent that asked works now,
// and only as long as they are the bytes it asked about. A file is found by its request and its place in it, never by a
// path a phone sends. Oppi's rules about folders and credentials hold as for any file (`browse.ts`).

import { createHash } from "node:crypto";
import type { Ctx, RequestView } from "@earendil-works/pi-roam/v1";
import type { FileEntry } from "@earendil-works/pi-roam/v1/files";
import type { HttpRequest, HttpResponse } from "@earendil-works/pi-roam/v1/server";
import { fileType } from "../core/oppi.js";
import { readRequest } from "../inbox/requests.ts";
import { BrowseFailure, errorResponse, type FileReadLimiter, type LocalMachine, openRoot, phoneKeyOf, resolveTarget, streamDownload, workplaceOf } from "../phone/browse.ts";
import { isPrivateKey } from "../phone/credentials.ts";
import { type AskAnswer, type AskFile, type AskInput, nameOf, pickedFiles } from "./contract.ts";
import { ASKED_FOLDER, askOf } from "./phone.ts";

/** This computer, and where Roam listens on it. */
export type Here = { readonly local: LocalMachine; readonly port: number };

/** Runs `work` with `file` of question `view` found; what it throws has words for the person. */
async function found<T>(view: RequestView, file: AskFile, { local }: Here, ctx: Ctx, work: (opened: Awaited<ReturnType<typeof openRoot>>, info: FileEntry) => Promise<T>): Promise<T> {
  const name = `“${nameOf(file)}”`;
  try {
    const { conversation } = view;
    // Roam doesn't name the session to a person who may not read it.
    if (conversation === undefined) throw new BrowseFailure(403, "Your role in the session that asks doesn't let you see its files.");
    const { session, at } = await workplaceOf(ctx, `${conversation.session}.${conversation.key}`, { mainToo: true });
    if (at === null) throw new BrowseFailure(404, "The session has no folder now.");
    const opened = await openRoot(ctx, { kind: "session", workspace: session, machine: at.machine, folder: at.folder }, local);
    try {
      const { info } = await resolveTarget(opened, file.path, "file", ctx);
      if (info.size !== file.size) throw changed(name);
      return await work(opened, info);
    } finally {
      opened.release();
    }
  } catch (error) {
    if (!(error instanceof BrowseFailure)) throw error;
    if (error.code === CHANGED) throw error;
    throw new BrowseFailure(error.status, error.status === 404 ? `${name} is no longer there.` : `${name} can't be read: ${error.message}`);
  }
}
const CHANGED = "file_changed";
const changed = (name: string) => new BrowseFailure(409, `${name} was changed after the agent asked.`, CHANGED);

/** Reads `file`, telling `take` each piece, and throws unless it is the one asked about. */
const read = (view: RequestView, file: AskFile, here: Here, ctx: Ctx, take: (piece: Uint8Array) => void): Promise<void> =>
  found(view, file, here, ctx, async ({ files }, { path }) => {
    const { url } = await files.download({ path, lasts: "once" }, ctx);
    const answer = await fetch(new URL(url, `http://127.0.0.1:${here.port}`), { signal: ctx.abortSignal ?? null });
    if (!answer.ok || answer.body === null) throw new BrowseFailure(503, "Try again.");
    const hash = createHash("sha256");
    let size = 0;
    for await (const piece of answer.body) {
      size += piece.byteLength;
      if (size > file.size) break;
      hash.update(piece);
      take(piece);
    }
    if (size !== file.size || hash.digest("hex") !== file.sha256) throw changed(`“${nameOf(file)}”`);
  });

/** Why `answer` can't be taken now, in words; undefined when every file it picks is still the one shown. */
export async function filesTrouble(view: RequestView, ask: AskInput, answer: AskAnswer, here: Here, limiter: FileReadLimiter, ctx: Ctx): Promise<string | undefined> {
  const files = pickedFiles(ask, answer);
  if (files.length === 0) return undefined;
  const release = await limiter.acquire(phoneKeyOf(ctx), ctx.abortSignal);
  try {
    for (const file of files) await read(view, file, here, ctx, () => {});
    return undefined;
  } catch (error) {
    if (error instanceof BrowseFailure) return `${error.message} Your answer wasn't sent. Pick another, answer in your own words, or decline and let the agent ask again.`;
    throw error;
  } finally {
    release();
  }
}

/** Question `request` as the person may read it, with what it asks; throws when it is none, or not theirs. */
export async function askedAt(request: string, ctx: Ctx): Promise<{ view: RequestView; ask: AskInput }> {
  const view = await readRequest(request, ctx);
  const ask = view && askOf(view);
  if (!view || !ask) throw new BrowseFailure(404, "This question is gone.");
  return { view, ask };
}

/** Where the page reads the file of an option, or why it can't. */
export async function addressOf(request: string, question: number, option: number, here: Here, ctx: Ctx) {
  try {
    const { view, ask } = await askedAt(request, ctx);
    const file = ask.questions[question]?.options[option]?.file;
    if (file === undefined) throw new BrowseFailure(404, "There is no such file.");
    return await found(view, file, here, ctx, ({ files }, { path }) => files.download({ path, lasts: "once" }, ctx));
  } catch (error) {
    if (error instanceof BrowseFailure) return { trouble: error.message };
    throw error;
  }
}

/** Whether `path` is one a question's card gave the app. */
const isAsked = (path: string) => path.startsWith(`${ASKED_FOLDER}/`);
/** Whether the app asks for a file by such a path; it may look for that in the session or its project. */
export const namesAsked = ({ query }: HttpRequest): boolean => isAsked(query.get("path") ?? "");

/** The file at `path`, as `ctx`'s person may read the question it is of. */
async function askedBy(path: string, ctx: Ctx): Promise<{ view: RequestView; file: AskFile; key: string; name: string }> {
  const [, id = "", question = "", option = "", ...name] = path.split("/");
  const { view, ask } = await askedAt(id, ctx);
  const file = ask.questions[Number(question)]?.options[Number(option)]?.file;
  if (file === undefined) throw new BrowseFailure(404, "Not found");
  return { view, file, key: JSON.stringify([id, question, option]), name: name.join("/") };
}

/** The folder of such a file, which the app looks into before it opens a link: that one file. Undefined for any other folder. */
export async function askedFolder(request: HttpRequest, here: Here, ctx: Ctx): Promise<HttpResponse | undefined> {
  const path = request.params["*"] ?? "";
  if (!isAsked(path)) return undefined;
  try {
    const { view, file, name } = await askedBy(path, ctx);
    if (name !== "") throw new BrowseFailure(404, "Folder not found.");
    const { modified } = await found(view, file, here, ctx, async (_opened, info) => info);
    return { kind: "json", status: 200, value: { path, entries: [{ name: nameOf(file), type: "file", size: file.size, modifiedAt: modified }], truncated: false, next: null } as never };
  } catch (error) {
    if (error instanceof BrowseFailure) return errorResponse(error.status, error.message, error.code);
    throw error;
  }
}

/** How long the file a phone read last is kept: the app asks for a clip piece by piece, each time anew. */
const KEPT_MS = 30_000;
type Checked = { readonly file: string; readonly modified: number; readonly bytes: Uint8Array };
/** What phones read of questions' files: how many at a time, and for each phone the last one, checked. */
export class AskedReads {
  readonly limiter: FileReadLimiter;
  readonly #last = new Map<string, { readonly checked: Checked; readonly timer: NodeJS.Timeout }>();
  constructor(limiter: FileReadLimiter) {
    this.limiter = limiter;
  }
  last(phone: string): Checked | undefined {
    return this.#last.get(phone)?.checked;
  }
  keep(phone: string, checked: Checked): void {
    clearTimeout(this.#last.get(phone)?.timer);
    this.#last.set(phone, { checked, timer: setTimeout(() => this.#last.delete(phone), KEPT_MS).unref() });
  }
}

/**
 * The app's `/files/current` for a file of a question's card: the bytes asked about, whole and checked before the first is
 * sent; undefined when the path names none. The card gives it a path of our own (`ASKED_FOLDER`), so the app needs to know
 * nothing of this.
 */
export async function askedFile(request: HttpRequest, here: Here, reads: AskedReads, ctx: Ctx): Promise<HttpResponse | undefined> {
  if (!namesAsked(request)) return undefined;
  try {
    const { view, file, key, name } = await askedBy(request.query.get("path") ?? "", ctx);
    // What a page asks for beside itself is no file of the question.
    if (name !== nameOf(file)) throw new BrowseFailure(404, "Not found");
    const head = { size: file.size, mime: fileType(nameOf(file)), headers: { "Cache-Control": "private, no-store" } };
    const phone = phoneKeyOf(ctx);
    const release = await reads.limiter.acquire(phone, ctx.abortSignal);
    try {
      // Read as this person each time, also what is kept: they may have lost the right to it.
      const { modified } = await found(view, file, here, ctx, async (_opened, info) => info);
      if (request.method === "HEAD") return streamDownload({ ...head, port: here.port });
      const last = reads.last(phone);
      let bytes = last?.file === key && last.modified === modified ? last.bytes : undefined;
      if (bytes === undefined) {
        const whole = new Uint8Array(file.size);
        let at = 0;
        await read(view, file, here, ctx, (piece) => {
          whole.set(piece, at);
          at += piece.byteLength;
        });
        if (isPrivateKey(whole)) throw new BrowseFailure(403, "This file holds credentials, so it isn't shown here.", "credential_file");
        reads.keep(phone, { file: key, modified, bytes: whole });
        bytes = whole;
      }
      const checked = bytes;
      return { kind: "bytes", ...head, inline: true, ranges: true, read: async (offset, length) => checked.subarray(offset, offset + length) };
    } finally {
      release();
    }
  } catch (error) {
    if (error instanceof BrowseFailure) return errorResponse(error.status, error.message, error.code);
    throw error;
  }
}
