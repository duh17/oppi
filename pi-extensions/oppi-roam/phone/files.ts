// Pictures and files between the app and Roam, through Roam's own file routes: the server moves the bytes over loopback
// with the one-use addresses `Files` answers the signed-in person, so Roam's checks and its uploads folder apply.

import { randomBytes } from "node:crypto";
import { type Ctx, idOf, ThingsList, until, type WorkspaceId, withTicks } from "@earendil-works/pi-roam/v1";
import { Machine, type MachineId, ThisDevice } from "@earendil-works/pi-roam/v1/environments";
import { Files } from "@earendil-works/pi-roam/v1/files";
import { inputMentions } from "@earendil-works/pi-roam/v1/harness";
import type { MentionPart } from "@earendil-works/pi-roam/v1/mentions";
import type { HttpRequest, HttpResponse } from "@earendil-works/pi-roam/v1/server";
import { inChat } from "../archived/chat.ts";
import { ask } from "../archived/reader.ts";
import type { Entry, JsonRecord } from "../core/oppi.js";
import { messageKeyOf, streamDownload, workplaceOf } from "./browse.ts";
import { type AttachmentTarget, attachmentTarget, FILE_MENTION, type FileSubject, imageTypeOf } from "./entries.ts";
import { isGone } from "./follow.ts";
import { allowed, openSession, parseChatId, sessionAt } from "./session.ts";

export type AttachmentRef = { readonly id: string; readonly name: string };
type Upload = {
  readonly session: string;
  readonly workspace: WorkspaceId;
  readonly name: string;
  readonly mimeType: string;
  readonly expectedSize?: number;
  readonly restageKey?: string;
  until: number;
  subject?: FileSubject;
};

/** How long an upload waits to be sent. */
const UPLOAD_MS = 60 * 60_000;
/** The largest file a phone sends: a photo or a short clip, not a movie. */
export const UPLOAD_MAX = 100 * 1024 * 1024;
export const TOO_LARGE = "This file is larger than 100 MB.";
/** Pending uploads kept in memory at once. */
const UPLOADS_MAX = 500;
const uploads = new Map<string, Upload>();

function pruneUploads(now: number): void {
  for (const [id, upload] of uploads) if (upload.until < now) uploads.delete(id);
  while (uploads.size >= UPLOADS_MAX) {
    const oldest = uploads.keys().next().value;
    if (oldest === undefined) break;
    uploads.delete(oldest);
  }
}

export async function createUpload(session: string, body: JsonRecord, ctx: Ctx): Promise<JsonRecord> {
  const target = parseChatId(session);
  await (target.kind === "subagent" ? openSession(ctx, session) : sessionAt(ctx, session));
  const now = Date.now();
  pruneUploads(now);
  const expectedSize = body.sizeBytes === null || body.sizeBytes === "" ? undefined : body.sizeBytes;
  if (expectedSize !== undefined) {
    if (typeof expectedSize !== "number" || !Number.isInteger(expectedSize) || expectedSize < 0) throw new Error("Invalid file size.");
    if (expectedSize > UPLOAD_MAX) throw new Error(TOO_LARGE);
  }
  const id = `up_${randomBytes(16).toString("hex")}`;
  const name = String(body.name ?? "file").replaceAll(/[/\\\0]/g, "_") || "file";
  const expiresAt = now + UPLOAD_MS;
  uploads.set(id, {
    session,
    workspace: target.session as WorkspaceId,
    name,
    mimeType: String(body.mimeType ?? "application/octet-stream"),
    ...(expectedSize !== undefined ? { expectedSize } : {}),
    until: expiresAt,
  });
  return { uploadId: id, contentUrl: `/attachments/${id}/content`, expiresAt };
}

/**
 * Re-stages an already-landed Roam file mention as an upload ref bound to `session`, keeping the machine it is on so
 * a restored draft re-sends it to that same machine. When `key` is given, listing the same item and file again reuses
 * its live `rs_...` id instead of piling up entries.
 */
export function restageUpload(
  session: string,
  name: string,
  subject: FileSubject,
  mimeType?: string,
  key?: string,
): JsonRecord {
  const target = parseChatId(session);
  const now = Date.now();
  const resolvedMime = mimeType ?? imageTypeOf(name) ?? "application/octet-stream";
  if (key !== undefined) {
    for (const [existingId, upload] of uploads) {
      if (
        upload.until >= now &&
        upload.session === session &&
        upload.restageKey === key &&
        upload.subject?.machine === subject.machine &&
        upload.subject?.path === subject.path
      ) {
        upload.until = now + UPLOAD_MS;
        return {
          type: "attachment",
          id: existingId,
          source: "upload",
          name: upload.name,
          mimeType: upload.mimeType,
          sizeBytes: 0,
          kind: upload.mimeType.startsWith("image/") ? "image" : "unknown",
        };
      }
    }
  }
  pruneUploads(now);
  const id = `rs_${randomBytes(16).toString("hex")}`;
  uploads.set(id, {
    session,
    workspace: target.session as WorkspaceId,
    name,
    mimeType: resolvedMime,
    ...(key !== undefined ? { restageKey: key } : {}),
    until: now + UPLOAD_MS,
    subject,
  });
  return {
    type: "attachment",
    id,
    source: "upload",
    name,
    mimeType: resolvedMime,
    sizeBytes: 0,
    kind: resolvedMime.startsWith("image/") ? "image" : "unknown",
  };
}

/**
 * The machine a file for chat `chatId` goes to, as Roam's composer has it: where that conversation works, else This
 * device. One that can't be reached is refused, never replaced by another: the agent would look for the file there.
 */
async function machineFor(ctx: Ctx, chatId: string, workspace: WorkspaceId): Promise<MachineId> {
  const { at } = await workplaceOf(ctx, chatId);
  if (at !== null) return at.machine;
  const devices = await ctx.get(ThingsList, { workspace, kind: ThisDevice.name, from: "" });
  try {
    const device = (await until(devices.list, () => true, ctx)).rows.at(-1);
    const machine = device && idOf(Machine, device);
    if (!machine) throw new Error("This session has no computer for files.");
    return machine;
  } finally {
    devices.release();
  }
}

/**
 * Sends `chunks` to Roam's one-use upload address `url`. Roam lands them whole once they end; when `chunks` throws, it
 * lands nothing, and this throws the same.
 */
export async function sendBytes(url: string, port: number, chunks: AsyncIterable<Uint8Array>): Promise<Response> {
  const iterator = chunks[Symbol.asyncIterator]();
  let failure: { readonly error: unknown } | undefined;
  const body = new ReadableStream<Uint8Array>({
    async pull(controller) {
      try {
        const next = await iterator.next();
        if (next.done) return controller.close();
        controller.enqueue(next.value);
      } catch (error) {
        failure = { error };
        controller.error(error);
      }
    },
    async cancel() {
      await iterator.return?.();
    },
  });
  const init = { method: "PUT", body, duplex: "half" } as RequestInit;
  const landed = await fetch(new URL(url, `http://127.0.0.1:${port}`), init).catch((error: unknown) => {
    throw failure === undefined ? error : failure.error;
  });
  if (failure !== undefined) throw failure.error;
  return landed;
}

/** What the app keeps of a file it sent. */
export const attachmentRef = (id: string, name: string, mimeType: string, sizeBytes: number): JsonRecord => ({
  type: "attachment",
  id,
  source: "upload",
  name,
  mimeType,
  sizeBytes,
  kind: mimeType.startsWith("image/") ? "image" : "unknown",
});

/**
 * Lands an upload's bytes in the session's uploads folder on its machine, if the phone is still `signedIn` when they all
 * came: Roam asks that only as a request starts. Answers what a message refers to.
 */
export async function receiveUpload(request: HttpRequest, port: number, ctx: Ctx, signedIn: (ctx: Ctx) => Promise<boolean>): Promise<JsonRecord> {
  const upload = uploads.get(request.params.attachment ?? "");
  if (upload === undefined || upload.session !== request.params.session) throw new Error("This upload is gone. Attach the file again.");
  const workspace = upload.workspace;
  const machine = await machineFor(ctx, upload.session, workspace);
  const files = await ctx.get(Files, { workspace, machine });
  const slot = await files.attach({ name: upload.name }, ctx).catch((error: unknown) => {
    if (messageKeyOf(error) === "unreachable") throw new Error("The computer this chat works on can't be reached now. The file wasn't sent.");
    throw error;
  });
  const headerRaw = request.headers?.get("content-length");
  const headerSize = headerRaw !== null && headerRaw !== undefined && /^\d+$/.test(headerRaw.trim()) ? Number(headerRaw.trim()) : undefined;
  if (headerSize !== undefined && headerSize > UPLOAD_MAX) throw new Error(TOO_LARGE);
  if (upload.expectedSize !== undefined && headerSize !== undefined && headerSize !== upload.expectedSize)
    throw new Error("The upload was cut short. Attach the file again.");
  let sizeBytes = 0;
  const chunks = async function* () {
    try {
      for await (const chunk of request.body(UPLOAD_MAX)) {
        sizeBytes += chunk.byteLength;
        yield chunk;
      }
    } catch (error) {
      throw new Error(`The upload was cut short: ${error instanceof Error ? error.message : String(error)}`);
    }
    if (!(await signedIn(ctx))) throw new Error("This phone is no longer paired. The file wasn't sent.");
  };
  const landed = await sendBytes(slot.url, port, chunks());
  const expected = upload.expectedSize ?? headerSize;
  if (expected !== undefined && sizeBytes !== expected) throw new Error("The upload was cut short. Attach the file again.");
  if (!landed.ok) throw new Error(`Pi Roam didn't take the file (${landed.status}).`);
  upload.subject = { machine, path: slot.path };
  return { attachment: attachmentRef(request.params.attachment ?? "", upload.name, upload.mimeType, sizeBytes) };
}

/** The mentions a message carries for the uploads it refers to, bound to `session`. Call `consumeUploads` once accepted. */
export function mentionsOf(session: string, attachments: readonly AttachmentRef[]): MentionPart[] {
  const now = Date.now();
  return attachments.map(({ id }) => {
    const upload = uploads.get(id);
    if (upload?.subject === undefined || upload.session !== session || upload.until < now) {
      if (upload !== undefined && upload.until < now) uploads.delete(id);
      throw new Error(
        id.startsWith("rs_")
          ? "An attachment is no longer available. Attach it again."
          : "An attachment didn't finish uploading. Attach it again.",
      );
    }
    return { kind: "mention", type: FILE_MENTION as never, subject: upload.subject, label: upload.name };
  });
}

/** Releases uploads after the message carrying them has been accepted. */
export function consumeUploads(attachments: readonly AttachmentRef[]): void {
  for (const { id } of attachments) uploads.delete(id);
}

/** An attachment's bytes, as the person may read them: an image in the conversation, or a file their message mentions. */
export async function attachmentContent(request: HttpRequest, port: number, ctx: Ctx): Promise<HttpResponse | undefined> {
  const target = attachmentTarget(request.params.attachment ?? "");
  if (target === undefined) return undefined;
  const id = request.params.session ?? "";
  const open = await openSession(ctx, id).catch((error: unknown) => {
    if (!isGone(error)) throw error;
    return undefined;
  });
  if (open === undefined) return archivedContent(request, id, target, port, ctx);
  const { session, feed } = open;
  const read = allowed(withTicks(feed, "read"), "read it");
  const at = target.entry as never;
  const [entry] = (await read.entries({ minEntry: at, maxEntry: at, limit: 1 }, ctx)).items as Entry[];
  if (entry === undefined) return undefined;
  if (target.kind === "image") {
    const content = entry.model?.[target.message]?.content as readonly JsonRecord[] | undefined;
    const bytes = await read.image({ kind: "entry", entry: at, message: target.message, part: target.part }, ctx);
    return bytesAnswer(String(content?.[target.part]?.mimeType ?? "image/png"), bytes);
  }
  return mentioned(request, entry, target.index, session, port, ctx);
}

/** The same of an archived chat. A file it mentions is read from the place a restore brings it back to. */
async function archivedContent(request: HttpRequest, id: string, target: AttachmentTarget, port: number, ctx: Ctx): Promise<HttpResponse | undefined> {
  if (target.kind === "image") {
    const { entry, message, part } = target;
    const picture = await inChat(ctx, id, ({ session, conversation }) => ask("picture", { session, conversation, entry, message, part }, ctx));
    return picture && bytesAnswer(picture.mimeType, picture.bytes);
  }
  const { entries, parent } = await inChat(ctx, id, async ({ session, conversation, parent }) => ({ ...(await ask("page", { session, conversation, before: target.entry + 1, limit: 1, bytes: UPLOAD_MAX }, ctx)), parent }));
  const [entry] = entries as readonly Entry[];
  return entry?.id === target.entry ? mentioned(request, entry, target.index, parent as WorkspaceId, port, ctx) : undefined;
}

/** The file mention `index` of `entry` names, as the person may read it at `workspace`. */
async function mentioned(request: HttpRequest, entry: Entry, index: number, workspace: WorkspaceId, port: number, ctx: Ctx): Promise<HttpResponse | undefined> {
  const mention = inputMentions(entry)[index];
  if (mention?.type !== FILE_MENTION) return undefined;
  const { machine, path } = mention.subject as FileSubject;
  const files = await ctx.get(Files, { workspace, machine: machine as never });
  try {
    const info = await files.info({ path }, ctx);
    if (info.kind !== "file") return undefined;
    const mime = imageTypeOf(mention.label) ?? "application/octet-stream";
    const headers = { "Cache-Control": "private, max-age=31536000, immutable" };
    if (request.method === "HEAD" || info.size === 0) {
      return streamDownload({ size: info.size, mime, headers, port });
    }
    const { url } = await files.download({ path: info.path, lasts: "hour" }, ctx);
    return streamDownload({ url, size: info.size, mime, headers, port });
  } finally {
    files.release();
  }
}

export function bytesAnswer(mime: string, bytes: Uint8Array): HttpResponse {
  return {
    kind: "bytes",
    mime,
    size: bytes.length,
    inline: true,
    ranges: true,
    read: async (offset, length) => bytes.subarray(offset, offset + length),
    headers: { "Cache-Control": "private, max-age=31536000, immutable" },
  };
}
