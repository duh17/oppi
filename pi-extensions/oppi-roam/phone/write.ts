// Changing a text of a project's folder from the phone, and adding a file to it: as the signed-in person, on the computer
// the folder is on, within the bounds and the credential rule reading has (`browse.ts`). One writer at a time per folder:
// a disk may take two spellings for one name, and only the disk knows.
//
// A text is replaced on the computer itself, for a person with Use there by Roam's own rule, as anyone with Use could in
// a terminal: a file apart takes its rights, then its text, and its place, if the version still fits. Roam's upload would
// leave the file with the rights of a new one. What remains: a change between that last look and the rename is lost, and
// access lists and extended attributes are, as with the editor of Oppi's own server.
//
// A file is added through the upload address Roam's `Files` signs for exactly that name. Roam lands it whole, over
// whatever has the name, and takes no condition. So the name is checked once all the bytes are on their way, before the
// body ends, which is what makes Roam put the file in its place. What remains: a file that somebody on that computer
// makes under this name after that, while Roam flushes the new one to the disk, is lost. When something clears Roam's
// temp file away meanwhile, Roam begins it again in the middle: the size tells, once it has landed.

import {
  appendedPath,
  BACKGROUND_CONTEXT,
  type Ctx,
  parentPath,
  type PiRoamPrincipal,
  reportError,
  uuidv7,
  type WorkspaceId,
} from "@earendil-works/pi-roam/v1";
import { callerOfPrincipal, type ExecutionEnv, type HttpRequest, type HttpResponse } from "@earendil-works/pi-roam/v1/server";
import { type MachineHost, reachMachine } from "@earendil-works/pi-roam/v1/server/environments";
import { placeReachNow } from "@earendil-works/pi-roam/v1/server/files";
import { fileType, isPlainText, type JsonRecord, KeyedMutex, MAX_WORKSPACE_FILE_EDIT_BYTES, workspaceFileEtag } from "../core/oppi.js";
import {
  BrowseFailure,
  type Computers,
  editableText,
  failureResponse,
  fileStream,
  type LocalMachine,
  type OpenedRoot,
  openRoot,
  parseCurrentQuery,
  parseSafeRelativePath,
  phoneKeyOf,
  resolveProjectRoot,
  resolveTarget,
  textsHeld,
} from "./browse.ts";
import { holdsKey, KEY_START } from "./credentials.ts";
import { attachmentRef, sendBytes, TOO_LARGE, UPLOAD_MAX } from "./files.ts";

/** What the app goes by to offer either. */
export const WRITING = {
  workspaceFileEditing: { version: 1, maxBytes: MAX_WORKSPACE_FILE_EDIT_BYTES },
  workspaceFileAdding: { version: 1, maxBytes: UPLOAD_MAX },
};

const ENDED = "You can no longer change files here. Nothing was saved.";
const NOT_TAKEN = "The computer didn't take the file. Its folder may be gone or closed to changes. Nothing was saved.";
const CHANGED = "This file changed on the computer since you opened it. Nothing was saved.";
const NOT_OURS = "This file belongs to another account or group on the computer, so it can only be changed there. Nothing was saved.";
const CREDENTIAL = "This file holds credentials, so it can't be saved from here.";
/** Names tried for a file whose own is taken. */
const NAMES_TRIED = 99;

const writing = new KeyedMutex();
const lockOf = (opened: OpenedRoot, folder: string) => `${opened.root.machine}\0${folder}`;

/** Refuses a person who hasn't Use, now, of the computer `opened` is on. */
async function mayUse({ things }: Computers, { root: { workspace, machine } }: OpenedRoot, ctx: Ctx): Promise<void> {
  const reach = await placeReachNow(things, { workspace, machine }, callerOfPrincipal(ctx.principal as PiRoamPrincipal), ctx as Ctx<PiRoamPrincipal>);
  if (reach.kind !== "use") throw new BrowseFailure(403, ENDED);
}

/** The computer `opened` is on, for a person who has Use there. */
async function computerOf(host: Computers, opened: OpenedRoot, ctx: Ctx): Promise<MachineHost> {
  await mayUse(host, opened, ctx);
  const computer = await reachMachine(host.things, host.machines(), opened.root.workspace, opened.root.machine, ctx);
  if (computer === undefined) throw new BrowseFailure(503, "This computer isn't reachable right now.");
  return computer;
}

/** What `command` prints there, run without a shell; undefined when it fails. */
async function printed(env: ExecutionEnv, command: readonly string[], ctx: Ctx): Promise<string | undefined> {
  let out = "";
  const ran = await env.exec(command, { timeout: 15, onOutput: (text, _context, { stream }) => void (stream === "stdout" && (out += text)) }, ctx);
  return ran.ok && ran.value.exitCode === 0 ? out.trim() : undefined;
}

/** File `path`'s mode, owner and group, asked as Linux's `stat` takes it, then as the Mac's does. */
async function rightsOf(env: ExecutionEnv, path: string, ctx: Ctx) {
  const said = (await printed(env, ["stat", "-c", "%a %u %g", path], ctx)) ?? (await printed(env, ["stat", "-f", "%Lp %u %g", path], ctx)) ?? "";
  const [, mode, owner, group] = /^([0-7]{1,4}) (\d+) (\d+)$/.exec(said) ?? [];
  if (mode === undefined || group === undefined) throw new BrowseFailure(409, "This computer doesn't say who may read this file. Nothing was saved.");
  return { mode: Number.parseInt(mode, 8) & 0o777, owner, group };
}

/**
 * Replaces file `path` with `bytes`, keeping its mode, owner and group, if `check` still passes when they are on the disk
 * beside it. Until then they lie in a folder only the computer's own account may enter: whoever opened the file before it
 * had its rights could read on in it.
 */
async function replace({ env, platform }: MachineHost, path: string, bytes: Uint8Array, check: () => Promise<void>, ctx: Ctx): Promise<void> {
  const done = ({ ok }: { readonly ok: boolean }) => {
    if (!ok) throw new BrowseFailure(409, NOT_TAKEN);
  };
  const run = async (...command: string[]) => ({ ok: (await printed(env, command, ctx)) !== undefined });
  const folder = parentPath(path) ?? "";
  const apart = appendedPath(folder, `.oppi-edit-${uuidv7()}`) ?? "";
  const next = appendedPath(apart, "text") ?? "";
  // A file on Windows has its folder's rights.
  const rights = platform === "windows" ? undefined : await rightsOf(env, path, ctx);
  /** Whether both files have the rights the old one had at first. */
  const kept = async () => {
    if (rights === undefined) return;
    const [old, now] = [await rightsOf(env, path, ctx), await rightsOf(env, next, ctx)];
    if (old.mode !== rights.mode || old.owner !== rights.owner || old.group !== rights.group) throw new BrowseFailure(412, CHANGED);
    if (now.owner !== rights.owner || now.group !== rights.group) throw new BrowseFailure(409, NOT_OURS);
    done({ ok: now.mode === rights.mode });
  };
  try {
    done(rights === undefined ? await env.createDir(apart, { recursive: false }, ctx) : await run("mkdir", "-m", "700", apart));
    done(await env.writeFile(next, new Uint8Array(), ctx));
    if (rights !== undefined) {
      // What it can't give it finds in `kept`. The group first: the mode is what counts then.
      if ((await rightsOf(env, next, ctx)).group !== rights.group) await run("chgrp", rights.group, next);
      // The owner writes the text, whatever the old file allowed.
      done(await run("chmod", (rights.mode | 0o600).toString(8), next));
    }
    done(await env.appendFile(next, bytes, ctx));
    done(await env.flushFile(next, ctx));
    if (rights !== undefined && (rights.mode & 0o600) !== 0o600) done(await run("chmod", rights.mode.toString(8), next));
    const whole = await env.fileInfo(next, ctx);
    done({ ok: whole.ok && whole.value.size === bytes.length });
    await kept();
    await check();
    done(await env.renameFile(next, path, ctx));
  } finally {
    const cleared = await env.remove(apart, { recursive: true, force: true }, BACKGROUND_CONTEXT);
    if (!cleared.ok) reportError(`oppi.mobile: ${apart} was not removed`, cleared.error, BACKGROUND_CONTEXT);
  }
  await env.flushDir(folder, BACKGROUND_CONTEXT);
}

/** Lands `body` as file `name` in placed folder `folder`, if `check` still passes once all of it is on its way. */
async function land(
  opened: OpenedRoot,
  { folder, name }: { readonly folder: string; readonly name: string },
  body: AsyncIterable<Uint8Array>,
  check: () => Promise<void>,
  { port, signedIn }: Computers,
  ctx: Ctx,
): Promise<void> {
  const { url } = await opened.files.upload({ folder, name }, ctx);
  /** Resolves with the file this writer's, its check passed; the file stays so until Roam has answered. */
  const turn = () =>
    new Promise<void>((go, stop) => {
      writing
        .withLock(lockOf(opened, folder), async () => {
          await check();
          if (!(await signedIn(ctx))) throw new BrowseFailure(403, ENDED);
          go();
          await sent.catch(() => {});
        })
        .catch(stop);
    });
  const checked = async function* () {
    yield* body;
    await turn();
  };
  const sent = sendBytes(url, port(), checked());
  const landed = await sent;
  if (landed.ok) return;
  if (landed.status === 401 || landed.status === 403) throw new BrowseFailure(403, ENDED);
  throw new BrowseFailure(409, NOT_TAKEN);
}

/** Runs `work` in project `place`'s folder. */
async function inProject<T>(ctx: Ctx, place: WorkspaceId, local: LocalMachine, work: (opened: OpenedRoot) => Promise<T>): Promise<T> {
  const opened = await openRoot(ctx, await resolveProjectRoot(ctx, place), local);
  try {
    return await work(opened);
  } finally {
    opened.release();
  }
}

/** The text a request carries, whole. */
async function textOf(request: HttpRequest): Promise<Uint8Array> {
  const chunks: Uint8Array[] = [];
  let size = 0;
  try {
    // Too much is read to its end but not kept: an answer in the middle cuts the line, and the phone never reads why.
    for await (const chunk of request.body(UPLOAD_MAX)) {
      size += chunk.byteLength;
      if (size <= MAX_WORKSPACE_FILE_EDIT_BYTES) chunks.push(chunk);
    }
  } catch {
    throw new BrowseFailure(400, "The text didn't arrive whole. Nothing was saved.");
  }
  if (size > MAX_WORKSPACE_FILE_EDIT_BYTES) throw new BrowseFailure(413, "This text is larger than 1 MB, the most that can be changed here.");
  const bytes = Buffer.concat(chunks);
  if (!isPlainText(bytes)) throw new BrowseFailure(415, "Only plain text can be saved here.");
  if (holdsKey(bytes, bytes.length)) throw new BrowseFailure(403, CREDENTIAL, "credential_file");
  return bytes;
}

/** `PUT /files/current?origin=workspace`: replaces a text, if it is still the version `If-Match` names. */
export async function saveText(request: HttpRequest, ctx: Ctx, host: Computers): Promise<HttpResponse> {
  let letGo = () => {};
  try {
    const asked = parseCurrentQuery(request);
    if (!asked.ok) return asked.response;
    if (asked.origin !== "workspace") throw new BrowseFailure(403, "Open this file from its project to change it.");
    const held = request.headers.get("if-match")?.trim();
    if (!held) throw new BrowseFailure(428, "Open this file again before you change it.");
    letGo = await textsHeld.acquire(phoneKeyOf(ctx), ctx.abortSignal);
    const bytes = await textOf(request);
    return await inProject(ctx, asked.workspaceId, host.local(), async (opened) => {
      const { info } = await resolveTarget(opened, asked.path, "file", ctx);
      const unchanged = async () => {
        if (!(await host.signedIn(ctx))) throw new BrowseFailure(403, ENDED);
        await mayUse(host, opened, ctx);
        const now = await resolveTarget(opened, asked.path, "file", ctx);
        const text = await editableText(opened, now, await fileStream(opened, now.info, { mime: "", port: host.port() }, ctx), ctx);
        if (text === undefined) throw new BrowseFailure(409, "This file can't be changed from here now. Nothing was saved.");
        if (text.etag !== held || now.info.path !== info.path)
          throw new BrowseFailure(412, CHANGED);
      };
      await writing.withLock(lockOf(opened, parentPath(info.path) ?? ""), async () =>
        replace(await computerOf(host, opened, ctx), info.path, bytes, unchanged, ctx),
      );
      const mtimeMs = await opened.files.info({ path: info.path }, ctx).then(
        ({ modified }) => modified,
        () => Date.now(),
      );
      return { kind: "json", value: { etag: workspaceFileEtag(bytes), size: bytes.length, mtimeMs } };
    });
  } catch (error) {
    return failureResponse(error, "The file couldn't be saved right now.");
  } finally {
    letGo();
  }
}

type Added = { readonly path: string; readonly name: string; readonly size: number };

/** What a request says of a file to add: its folder in the project, its name and its size. */
function addedOf(path: unknown, name: unknown, size: unknown): Added {
  const folder = parseSafeRelativePath(String(path ?? ""), { allowEmpty: true, allowRootSlash: true, allowTrailingSlash: true });
  if (!folder.ok) throw new BrowseFailure(folder.status, folder.error);
  if (typeof name !== "string" || Buffer.byteLength(name) > 255 || name.includes("/") || !parseSafeRelativePath(name, { allowEmpty: false }).ok)
    throw new BrowseFailure(400, "A file can't have this name here.");
  if (typeof size !== "number" || !Number.isInteger(size) || size < 0) throw new BrowseFailure(400, "Invalid file size.");
  if (size > UPLOAD_MAX) throw new BrowseFailure(413, TOO_LARGE);
  return { path: folder.normalized, name, size };
}

/** The placed folder `added` goes to. Refused when its name says credentials. */
async function folderFor(opened: OpenedRoot, added: Added, ctx: Ctx): Promise<string> {
  const { lexicalPath, info } = await resolveTarget(opened, added.path, "directory", ctx);
  if ([lexicalPath, info.path].some((folder) => opened.isRefused(appendedPath(folder, added.name) ?? folder)))
    throw new BrowseFailure(403, CREDENTIAL, "credential_file");
  return info.path;
}

/** `name`, or when something in `folder` has it, the first free of "name 2", "name 3". A link counts, wherever it leads. */
async function freeName(opened: OpenedRoot, folder: string, name: string, ctx: Ctx): Promise<string> {
  const dot = name.lastIndexOf(".");
  const stem = dot > 0 ? name.slice(0, dot) : name;
  for (let count = 1; count <= NAMES_TRIED; count += 1) {
    const each = count === 1 ? name : `${stem} ${count}${name.slice(stem.length)}`;
    if ((await opened.files.entry({ folder, name: each }, ctx)).kind === "absent") return each;
  }
  throw new BrowseFailure(409, `This folder has too many files named “${name}”. Give yours another name.`, "name_taken");
}

/**
 * `POST /workspaces/:workspace/attachments`: where to send a file for a project's folder. A name that is taken gets a
 * free one and a `question`, which the app asks before it sends. Nothing is kept here: the address says it all.
 */
export async function prepareAdd(request: HttpRequest, ctx: Ctx, place: WorkspaceId, local: LocalMachine): Promise<HttpResponse> {
  const body = ((await request.json()) ?? {}) as JsonRecord;
  try {
    const added = addedOf(body.path, body.name, body.sizeBytes);
    const name = await inProject(ctx, place, local, async (opened) => freeName(opened, await folderFor(opened, added, ctx), added.name, ctx));
    const where = new URLSearchParams({ path: added.path, name, size: String(added.size) });
    return {
      kind: "json",
      status: 201,
      value: {
        contentUrl: `/workspaces/${encodeURIComponent(request.params.workspace ?? "")}/attachments/content?${where}`,
        name,
        ...(name === added.name ? {} : { question: `“${added.name}” is already in this folder. Add yours as “${name}”?` }),
      },
    };
  } catch (error) {
    return failureResponse(error, "The file couldn't be added right now.");
  }
}

/** `PUT /workspaces/:workspace/attachments/content`: the bytes, at the address `prepareAdd` answered. Never over a file. */
export async function addFile(request: HttpRequest, ctx: Ctx, place: WorkspaceId, host: Computers): Promise<HttpResponse> {
  try {
    const { query } = request;
    const added = addedOf(query.get("path"), query.get("name"), Number(query.get("size") ?? Number.NaN));
    const { name, size } = added;
    return await inProject(ctx, place, host.local(), async (opened) => {
      const folder = await folderFor(opened, added, ctx);
      const incomplete = () => new BrowseFailure(400, "The file didn't arrive whole. Nothing was added.");
      let start: Uint8Array = new Uint8Array(0);
      const body = async function* () {
        let came = 0;
        try {
          for await (const chunk of request.body(size)) {
            came += chunk.byteLength;
            if (start.length < KEY_START) start = Buffer.concat([start, chunk.subarray(0, KEY_START)]);
            yield chunk;
          }
        } catch {
          throw incomplete();
        }
        if (came !== size) throw incomplete();
        if (holdsKey(start, size)) throw new BrowseFailure(403, CREDENTIAL, "credential_file");
      };
      const stillFree = async () => {
        if ((await folderFor(opened, added, ctx)) !== folder) throw new BrowseFailure(409, "This folder changed meanwhile. Nothing was added.");
        if ((await opened.files.entry({ folder, name }, ctx)).kind !== "absent")
          throw new BrowseFailure(409, `A file named “${name}” came into this folder meanwhile. Nothing was added.`, "name_taken");
      };
      await land(opened, { folder, name }, body(), stillFree, host, ctx);
      const landed = await opened.files.entry({ folder, name }, ctx).catch(() => undefined);
      // Left there: nothing tells for certain that it is ours.
      if (landed?.kind !== "present" || landed.entry.size !== size)
        throw new BrowseFailure(409, `“${name}” didn't arrive whole: something changed it in its folder meanwhile. Look at it on the computer, then add it again.`);
      const workspacePath = added.path === "" ? name : `${added.path}/${name}`;
      return { kind: "json", value: { attachment: { ...attachmentRef(workspacePath, name, fileType(name), size), workspacePath } as never } };
    });
  } catch (error) {
    return failureResponse(error, "The file couldn't be added right now.");
  }
}
