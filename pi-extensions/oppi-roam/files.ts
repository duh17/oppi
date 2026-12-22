// Pictures and files between the app and Roam, through Roam's own file routes: the server moves the bytes over loopback
// with the one-use addresses `Files` answers the signed-in person, so Roam's checks and its uploads folder apply.

import { randomBytes } from "node:crypto";
import { type Ctx, until, type WorkspaceId, withTicks } from "@earendil-works/pi-roam/v1";
import { Machines } from "@earendil-works/pi-roam/v1/environments";
import { Files } from "@earendil-works/pi-roam/v1/files";
import { inputMentions } from "@earendil-works/pi-roam/v1/harness";
import type { MentionPart } from "@earendil-works/pi-roam/v1/mentions";
import type { HttpRequest, HttpResponse } from "@earendil-works/pi-roam/v1/server";
import type { Entry, JsonRecord } from "./core/oppi.js";
import { attachmentTarget, FILE_MENTION, type FileSubject, imageTypeOf } from "./entries.ts";
import { allowed, openSession } from "./sessions.ts";

export type AttachmentRef = { readonly id: string; readonly name: string };
type Upload = { readonly session: string; readonly name: string; readonly mimeType: string; readonly until: number; subject?: FileSubject };

/** How long an upload waits to be sent. */
const UPLOAD_MS = 60 * 60_000;
/** The largest file a phone sends: a photo or a short clip, not a movie. */
const UPLOAD_MAX = 100 * 1024 * 1024;
const uploads = new Map<string, Upload>();

export function createUpload(session: string, body: JsonRecord): JsonRecord {
  for (const [id, upload] of uploads) if (upload.until < Date.now()) uploads.delete(id);
  if (Number(body.sizeBytes) > UPLOAD_MAX) throw new Error("This file is larger than 100 MB.");
  const id = `up_${randomBytes(16).toString("hex")}`;
  const name = String(body.name ?? "file").replaceAll(/[/\\\0]/g, "_") || "file";
  const expiresAt = Date.now() + UPLOAD_MS;
  uploads.set(id, { session, name, mimeType: String(body.mimeType ?? "application/octet-stream"), until: expiresAt });
  return { uploadId: id, contentUrl: `/attachments/${id}/content`, expiresAt };
}

/** Lands an upload's bytes in the session's uploads folder on its machine; answers what a message refers to. */
export async function receiveUpload(request: HttpRequest, port: number, ctx: Ctx): Promise<JsonRecord> {
  const upload = uploads.get(request.params.attachment ?? "");
  if (upload === undefined || upload.session !== request.params.session) throw new Error("This upload is gone. Attach the file again.");
  const workspace = upload.session as WorkspaceId;
  const machines = await ctx.get(Machines, { workspace });
  const [machine] = (await until(machines.machines, (list) => list.rows.length > 0, ctx)).rows;
  if (machine === undefined) throw new Error("This session has no machine for files.");
  const files = await ctx.get(Files, { workspace, machine: machine.machine });
  const slot = await files.attach({ name: upload.name }, ctx);
  const chunks: Uint8Array[] = [];
  for await (const chunk of request.body(UPLOAD_MAX)) chunks.push(chunk);
  const bytes = Buffer.concat(chunks);
  const landed = await fetch(new URL(slot.url, `http://127.0.0.1:${port}`), { method: "PUT", body: bytes });
  if (!landed.ok) throw new Error(`Pi Roam didn't take the file (${landed.status}).`);
  upload.subject = { machine: machine.machine, path: slot.path };
  return {
    attachment: {
      type: "attachment",
      id: request.params.attachment,
      source: "upload",
      name: upload.name,
      mimeType: upload.mimeType,
      sizeBytes: bytes.length,
      kind: upload.mimeType.startsWith("image/") ? "image" : "unknown",
    },
  };
}

/** The mentions a message carries for the uploads it refers to. */
export function mentionsOf(attachments: readonly AttachmentRef[]): MentionPart[] {
  return attachments.map(({ id }) => {
    const upload = uploads.get(id);
    if (upload?.subject === undefined) throw new Error("An attachment didn't finish uploading. Attach it again.");
    return { kind: "mention", type: FILE_MENTION as never, subject: upload.subject, label: upload.name };
  });
}

/** An attachment's bytes, as the person may read them: an image in the conversation, or a file their message mentions. */
export async function attachmentContent(request: HttpRequest, port: number, ctx: Ctx): Promise<HttpResponse | undefined> {
  const target = attachmentTarget(request.params.attachment ?? "");
  if (target === undefined) return undefined;
  const { session, feed } = await openSession(ctx, request.params.session ?? "");
  const read = allowed(withTicks(feed, "read"), "read it");
  const at = target.entry as never;
  const [entry] = (await read.entries({ minEntry: at, maxEntry: at, limit: 1 }, ctx)).items as Entry[];
  if (entry === undefined) return undefined;
  if (target.kind === "image") {
    const content = entry.model?.[target.message]?.content as readonly JsonRecord[] | undefined;
    const bytes = await read.image({ kind: "entry", entry: at, message: target.message, part: target.part }, ctx);
    return bytesAnswer(String(content?.[target.part]?.mimeType ?? "image/png"), bytes);
  }
  const mention = inputMentions(entry)[target.index];
  if (mention?.type !== FILE_MENTION) return undefined;
  const { machine, path } = mention.subject as FileSubject;
  const files = await ctx.get(Files, { workspace: session, machine: machine as never });
  const { url } = await files.download({ path }, ctx);
  const answer = await fetch(new URL(url, `http://127.0.0.1:${port}`));
  if (!answer.ok) return undefined;
  return bytesAnswer(imageTypeOf(mention.label) ?? "application/octet-stream", new Uint8Array(await answer.arrayBuffer()));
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
