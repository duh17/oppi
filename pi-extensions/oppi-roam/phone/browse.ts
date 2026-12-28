// Reads files of a Pi Roam project or session, served in Oppi's shapes: directory listings with paging,
// ranged file streaming, timed-text sidecars, media info, and the version of a text the app may change (`write.ts`
// changes it). Every call runs as the signed-in person through Roam's own objects (`Workspace`, `ThingsList`,
// `SessionDefaultsKind`, `AgentKind`, `Files`, `FolderListing`), never as the server and never touching the disk
// directly. Confinement is enforced by this plugin in addition to Roam's rights, because a person with `use` on a
// machine reaches the whole computer through Roam.

import {
  appendedPath,
  type Ctx,
  idOf,
  isChordError,
  isFullPath,
  lastName,
  parentPath,
  pathBelow,
  type Reference,
  sessionOf,
  ThingsList,
  until,
  uuidv7,
  Workspace,
  type WorkspaceId,
  withTicks,
} from "@earendil-works/pi-roam/v1";
import type { MachineId } from "@earendil-works/pi-roam/v1/environments";
import { Files, type FileEntry as RoamFileEntry, FolderListing, type FolderRead } from "@earendil-works/pi-roam/v1/files";
import type { ConversationKey } from "@earendil-works/pi-roam/v1/harness";
import type { HttpRequest, HttpResponse, Things } from "@earendil-works/pi-roam/v1/server";
import type { MachineKeep } from "@earendil-works/pi-roam/v1/server/environments";
import { AgentKind, SessionDefaultsKind, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import {
  compareDirEntryNames,
  fileType,
  isPlainText,
  type JsonRecord,
  MAX_WORKSPACE_FILE_EDIT_BYTES,
  workspaceFileEtag,
} from "../core/oppi.js";
import { holdsKey, isCredentialPath, KEY_FILE_MAX, KEY_START, type ProtectedRoots } from "./credentials.ts";
import { isGone, refused } from "./follow.ts";
import { parseChatId, sessionAt } from "./session.ts";

/** Entries in one page of a directory listing (matches Roam's `FILES_PAGE`). */
export const BROWSE_PAGE_SIZE = 200;
/** Upper bound on entries read from a single folder listing so a huge folder can't exhaust memory. */
const MAX_LISTING_ROWS = 20_000;
/** Symlinks resolved in parallel while filling a listing page. */
const SYMLINK_BATCH = 32;
/** Maximum simultaneous file downloads per paired phone. */
export const MAX_PARALLEL_FILE_READS = 8;

export const CREDENTIAL_REFUSED = "This file holds credentials, so it isn't shown here.";
export const NO_FOLDER_CODE = "no_folder";
const TIMED_TEXT_EXTENSIONS = "vtt|srt|ass|ssa|lrc";
const ALLOWED_CURRENT_QUERY_KEYS = new Set(["origin", "workspaceId", "worktreeId", "sessionId", "path"]);

/** Local machine paths from `ServerRuntime`, used only to anchor Oppi's credential rule. */
export type LocalMachine = { readonly home: string; readonly dataDir: string; readonly stateDir?: string };

/** What Roam's server gives the parts that work on a computer themselves: files, "@" and Git. One for all of them. */
export type Computers = {
  readonly things: Reference<typeof Things>;
  readonly machines: () => MachineKeep;
  readonly local: () => LocalMachine;
  /** The port Roam listens on. */
  readonly port: () => number;
  /** Whether the sign-in a request came with still is one: Roam asks that only as a request starts. */
  readonly signedIn: (ctx: Ctx) => Promise<boolean>;
};

/** Caps simultaneous 256 KiB file-read pieces per phone; waiters queue in FIFO order and leave if aborted. */
export class FileReadLimiter {
  readonly #limit: number;
  readonly #active = new Map<string, number>();
  readonly #waiters = new Map<string, Array<{ readonly grant: () => void; readonly cancel: () => void }>>();

  constructor(limit = MAX_PARALLEL_FILE_READS) {
    this.#limit = limit;
  }

  async acquire(key: string, signal?: AbortSignal): Promise<() => void> {
    if (signal?.aborted) throw signal.reason ?? new Error("Aborted");
    const current = this.#active.get(key) ?? 0;
    if (current < this.#limit) {
      this.#active.set(key, current + 1);
      return this.#makeRelease(key);
    }
    await new Promise<void>((resolve, reject) => {
      let queue = this.#waiters.get(key);
      if (!queue) {
        queue = [];
        this.#waiters.set(key, queue);
      }
      const entry = {
        grant: () => {
          signal?.removeEventListener("abort", entry.cancel);
          resolve();
        },
        cancel: () => {
          const q = this.#waiters.get(key);
          if (q) {
            const idx = q.indexOf(entry);
            if (idx !== -1) q.splice(idx, 1);
            if (q.length === 0) this.#waiters.delete(key);
          }
          reject(signal?.reason ?? new Error("Aborted"));
        },
      };
      queue.push(entry);
      signal?.addEventListener("abort", entry.cancel, { once: true });
    });
    return this.#makeRelease(key);
  }

  #makeRelease(key: string): () => void {
    let released = false;
    return () => {
      if (released) return;
      released = true;
      const queue = this.#waiters.get(key);
      const next = queue?.shift();
      if (next !== undefined) {
        if (queue!.length === 0) this.#waiters.delete(key);
        next.grant();
        return;
      }
      const count = (this.#active.get(key) ?? 1) - 1;
      if (count <= 0) this.#active.delete(key);
      else this.#active.set(key, count);
    };
  }
}

export function phoneKeyOf(ctx: Ctx): string {
  const principal = ctx.principal as { signIn?: string; person?: string } | undefined;
  return principal?.signIn ?? principal?.person ?? "anonymous";
}

/** Whole texts held for one phone at once, read or on their way to be saved; more wait their turn. */
export const textsHeld = new FileReadLimiter();

type ResolvedRoot = {
  readonly kind: "workspace" | "session";
  readonly workspace: WorkspaceId;
  readonly machine: MachineId;
  readonly folder: string;
};

export class BrowseFailure extends Error {
  readonly status: number;
  readonly code?: string;
  constructor(status: number, message: string, code?: string) {
    super(message);
    this.status = status;
    this.code = code;
  }
}

export const errorResponse = (status: number, error: string, code?: string): HttpResponse => ({
  kind: "json",
  status,
  value: (code ? { error, code } : { error }) as never,
});

/** `error` in words; `otherwise` when nothing better is known. */
export const failureResponse = (error: unknown, otherwise = "Couldn't read files right now."): HttpResponse => {
  if (error instanceof BrowseFailure) return errorResponse(error.status, error.message, error.code);
  if (isGone(error)) return errorResponse(404, "Not found");
  const key = messageKeyOf(error);
  if (key === "unreachable") return errorResponse(503, "This computer isn't reachable right now.");
  if (key === "outsideFolders" || refused(error)) return errorResponse(403, "You don't have permission to view files here.");
  if (key === "notFound" || key === "notFolder" || key === "notFile") return errorResponse(404, "Not found");
  return errorResponse(503, otherwise);
};

/** The key of the words Roam refused with, if it gave some. */
export function messageKeyOf(error: unknown): string | undefined {
  if (!isChordError(error)) return undefined;
  return (error.details as { message?: { key?: string } } | undefined)?.message?.key;
}

function readFailureToError(failure: Extract<FolderRead, { kind: "failed" }>, isRoot: boolean): BrowseFailure {
  const key = failure.message?.key;
  if (key === "unreachable") return new BrowseFailure(503, "This computer isn't reachable right now.");
  if (key === "outsideFolders") return new BrowseFailure(403, "You don't have permission to view files here.");
  if (key === "notFound" || key === "notFolder")
    return isRoot
      ? new BrowseFailure(404, "This folder is no longer on the computer.", NO_FOLDER_CODE)
      : new BrowseFailure(404, "Folder not found.");
  return new BrowseFailure(503, "Couldn't read this folder right now.");
}

function mapRoamError(error: unknown, role: "root" | "dir" | "file"): BrowseFailure {
  if (error instanceof BrowseFailure) return error;
  const key = messageKeyOf(error);
  if (key === "unreachable") return new BrowseFailure(503, "This computer isn't reachable right now.");
  if (key === "outsideFolders" || (isChordError(error, "forbidden") && key !== "catchingUp"))
    return new BrowseFailure(403, "You don't have permission to view files here.");
  if (key === "notFound" || key === "notFolder" || key === "notFile") {
    if (role === "root") return new BrowseFailure(404, "This folder is no longer on the computer.", NO_FOLDER_CODE);
    return new BrowseFailure(404, role === "dir" ? "Folder not found." : "File not found.");
  }
  return new BrowseFailure(503, "Couldn't reach this folder right now.");
}

/**
 * Validates and normalizes a relative path inside a root. Refuses absolute paths, `..`, `.`,
 * NUL bytes, backslashes, `file:` URLs, Windows drive prefixes, and empty interior segments.
 * Plain filenames containing `~` or `%` (such as `~$b.txt`, `50%2etxt`, `%e9.txt`) are allowed
 * because Roam joins them as literal names and the resolved-path check keeps them inside the root.
 */
export function parseSafeRelativePath(
  raw: string,
  options: { readonly allowEmpty: boolean; readonly allowRootSlash?: boolean; readonly allowTrailingSlash?: boolean },
): { readonly ok: true; readonly normalized: string } | { readonly ok: false; readonly status: 400 | 403; readonly error: string } {
  if (raw === "" || (options.allowRootSlash && raw === "/")) {
    return options.allowEmpty
      ? { ok: true, normalized: "" }
      : { ok: false, status: 400, error: "path parameter required" };
  }
  const reject = () => ({ ok: false as const, status: 403 as const, error: "That path is outside this folder." });
  if (raw.includes("\0") || raw.includes("\\")) return reject();
  if (raw.startsWith("/") || /^[A-Za-z]:/.test(raw) || /^file:/i.test(raw)) return reject();
  const trimmed = options.allowTrailingSlash && raw.endsWith("/") ? raw.slice(0, -1) : raw;
  if (trimmed === "") return options.allowEmpty && Boolean(options.allowRootSlash) ? { ok: true, normalized: "" } : reject();
  for (const seg of trimmed.split("/")) {
    if (seg === "" || seg === "." || seg === "..") return reject();
  }
  return { ok: true, normalized: trimmed };
}

/**
 * Streams a Roam `Files.download` URL as a range-capable `HttpResponse` without buffering the whole file.
 * Chord pulls at most 256 KiB per `read` call and aborts `readCtx.abortSignal` when the phone disconnects.
 */
export function streamDownload(options: {
  readonly url?: string;
  readonly size: number;
  readonly mime: string;
  readonly headers?: Readonly<Record<string, string>>;
  readonly port: number;
  readonly acquireSlot?: (signal?: AbortSignal) => Promise<() => void>;
  readonly afterPiece?: (readCtx: Ctx) => Promise<void>;
}): Extract<HttpResponse, { kind: "bytes" }> {
  const { url, size, mime, headers, port, acquireSlot, afterPiece } = options;
  return {
    kind: "bytes",
    mime,
    size,
    inline: true,
    ranges: true,
    ...(headers ? { headers } : {}),
    read: async (offset, length, readCtx) => {
      if (url === undefined || length <= 0) return new Uint8Array(0);
      const signal = readCtx.abortSignal;
      if (signal?.aborted) throw signal.reason ?? new Error("Aborted");
      const releaseSlot = acquireSlot ? await acquireSlot(signal) : undefined;
      try {
        if (signal?.aborted) throw signal.reason ?? new Error("Aborted");
        const end = offset + length - 1;
        const answer = await fetch(new URL(url, `http://127.0.0.1:${port}`), {
          headers: { Range: `bytes=${offset}-${end}` },
          ...(signal ? { signal } : {}),
        });
        if (answer.body === null || (answer.status !== 206 && !(answer.status === 200 && offset === 0 && length === size))) {
          await answer.body?.cancel().catch(() => {});
          throw new Error(`Upstream file read failed (${answer.status}).`);
        }
        const reader = answer.body.getReader();
        const cancel = () => void reader.cancel().catch(() => {});
        signal?.addEventListener("abort", cancel, { once: true });
        let result: Uint8Array;
        try {
          const buffer = new Uint8Array(length);
          let written = 0;
          for (;;) {
            if (signal?.aborted) throw signal.reason ?? new Error("Aborted");
            const { done, value } = await reader.read();
            if (done) break;
            if (value.byteLength === 0) continue;
            const remaining = length - written;
            if (value.byteLength > remaining) {
              buffer.set(value.subarray(0, remaining), written);
              written += remaining;
              await reader.cancel().catch(() => {});
              break;
            }
            buffer.set(value, written);
            written += value.byteLength;
            if (written >= length) {
              await reader.cancel().catch(() => {});
              break;
            }
          }
          result = written === length ? buffer : buffer.subarray(0, written);
        } finally {
          signal?.removeEventListener("abort", cancel);
          reader.releaseLock();
        }
        if (afterPiece !== undefined) {
          if (signal?.aborted) throw signal.reason ?? new Error("Aborted");
          await afterPiece(readCtx);
        }
        return result;
      } finally {
        releaseSlot?.();
      }
    },
  };
}

/** Resolves a project's own folder as the signed-in person (never `asServer`). */
export async function resolveProjectRoot(ctx: Ctx, placeId: WorkspaceId): Promise<ResolvedRoot> {
  const held = await ctx.get(Workspace, { workspace: placeId }).catch((error) => {
    if (refused(error) || isChordError(error, "invalid") || isChordError(error, "gone"))
      throw new BrowseFailure(404, "Not found");
    throw error;
  });
  try {
    if (held.info.value.kind === SessionWorkspace.name) throw new BrowseFailure(404, "Not found");
  } finally {
    held.release();
  }
  const things = await ctx.get(ThingsList, { workspace: placeId, kind: SessionDefaultsKind.name, from: "here" });
  let row;
  try {
    [row] = (await until(things.list, () => true, ctx)).rows;
  } finally {
    things.release();
  }
  const thing = row && idOf(SessionDefaultsKind, row);
  if (!thing) throw new BrowseFailure(404, "This project doesn't have a folder yet.", NO_FOLDER_CODE);
  const ref = await ctx.get(SessionDefaultsKind.contract, { workspace: placeId, thing });
  try {
    const readable = withTicks(ref, "read");
    if (readable === undefined) throw new BrowseFailure(403, "You don't have permission to view files here.");
    const defaults = await until(readable.defaults, () => true, ctx);
    if (defaults.location?.kind !== "folder")
      throw new BrowseFailure(404, "This project doesn't have a folder yet.", NO_FOLDER_CODE);
    return {
      kind: "workspace",
      workspace: placeId,
      machine: defaults.location.location.machine,
      folder: defaults.location.location.folder,
    };
  } finally {
    ref.release();
  }
}

/**
 * The machine and folder where a session (or subagent `<session>.<conversation>`) works now, as the signed-in person;
 * null while none is chosen. `mainToo`: the id may also name the session's main conversation by its key.
 */
export async function workplaceOf(ctx: Ctx, chatId: string, { mainToo = false } = {}) {
  const target = parseChatId(chatId);
  const held = await sessionAt(ctx, target.session);
  held.release();
  const session = sessionOf(target.session as WorkspaceId);
  const things = await ctx.get(ThingsList, { workspace: session, kind: AgentKind.name, from: "" });
  let thing;
  try {
    const [row] = (await until(things.list, (list) => list.rows.length > 0, ctx)).rows;
    thing = row && idOf(AgentKind, row);
  } finally {
    things.release();
  }
  if (!thing) throw new BrowseFailure(404, "This session doesn't have a folder yet.", NO_FOLDER_CODE);
  const agent = await ctx.get(AgentKind.contract, { workspace: session, thing });
  try {
    const [settings, own, main] = await Promise.all([
      until(agent.settings, () => true, ctx),
      until(agent.location, () => true, ctx),
      until(agent.main, (key) => key !== null, ctx),
    ]);
    if (main === null) throw new BrowseFailure(404, "This session doesn't have a folder yet.", NO_FOLDER_CODE);
    if (target.kind === "subagent" && !(mainToo && target.conversation === main)) {
      if (target.conversation === main) throw new BrowseFailure(404, "Not found");
      const setting = settings.rows.find((each) => each.conversation === target.conversation && each.name !== undefined);
      if (setting?.name === undefined) throw new BrowseFailure(404, "Not found");
    }
    const ownOf = (key: ConversationKey) => settings.rows.find((row) => row.conversation === key)?.location;
    const mainOwn = ownOf(main);
    const sessionLoc = mainOwn === undefined ? own : mainOwn;
    const keyOwn = target.kind === "subagent" ? ownOf(target.conversation) : undefined;
    return { session, at: keyOwn === undefined ? sessionLoc : keyOwn };
  } finally {
    agent.release();
  }
}

/** Resolves a session's (or subagent's) current working folder as the signed-in person. */
export async function resolveSessionRoot(ctx: Ctx, chatId: string): Promise<ResolvedRoot> {
  const { session, at } = await workplaceOf(ctx, chatId);
  if (at === null) throw new BrowseFailure(404, "This session doesn't have a folder yet.", NO_FOLDER_CODE);
  return { kind: "session", workspace: session, machine: at.machine, folder: at.folder };
}

export type OpenedFiles = {
  readonly root: ResolvedRoot;
  readonly files: Reference<typeof Files>;
  readonly isRefused: (absolutePath: string) => boolean;
  readonly release: () => void;
};
export type OpenedRoot = OpenedFiles & { readonly placedRoot: string };

/** Opens `Files` for `root` and places its root folder through Roam. */
export async function openRoot(ctx: Ctx, root: ResolvedRoot, local: LocalMachine): Promise<OpenedRoot> {
  const opened = await openFiles(ctx, root, local);
  try {
    return { ...opened, placedRoot: await placeRoot(opened, ctx) };
  } catch (error) {
    opened.release();
    throw error;
  }
}

/** Where the root folder of `opened` really is. */
export async function placeRoot({ root, files, isRefused }: OpenedFiles, ctx: Ctx): Promise<string> {
  const placedRoot = await files.folder({ path: root.folder }, ctx).catch((error) => {
    throw mapRoamError(error, "root");
  });
  if (isRefused(placedRoot)) throw new BrowseFailure(403, CREDENTIAL_REFUSED, "credential_file");
  return placedRoot;
}

/** Opens `Files` for `root`, whose folder may be gone, and anchors Oppi's credential/protected-folder rule. */
export async function openFiles(ctx: Ctx, root: ResolvedRoot, local: LocalMachine): Promise<OpenedFiles> {
  let files: Reference<typeof Files>;
  try {
    files = await ctx.get(Files, { workspace: root.workspace, machine: root.machine });
  } catch (error) {
    throw mapRoamError(error, "root");
  }
  try {
    const homeRead = await until(files.home, () => true, ctx);
    if (homeRead.kind === "failed") {
      throw readFailureToError(homeRead, true);
    }
    const isLocal = homeRead.home === local.home;
    const scratchDataDir =
      lastName(homeRead.scratch).toLowerCase() === "scratch" ? parentPath(homeRead.scratch) : undefined;
    const roamDataDirs = [
      ...(isLocal ? [local.dataDir] : []),
      ...(scratchDataDir && parentPath(scratchDataDir) !== scratchDataDir ? [scratchDataDir] : []),
    ];
    const credentialDirs =
      isLocal && local.stateDir && local.stateDir !== local.dataDir ? [local.stateDir] : [];
    const protectedRoots: ProtectedRoots = {
      home: homeRead.home,
      dataDir: appendedPath(homeRead.home, ".config/oppi") ?? null,
      agentDir: appendedPath(homeRead.home, ".pi/agent") ?? null,
      credentialDirs,
      roamDataDirs,
    };
    const isRefused = (absolutePath: string): boolean => isCredentialPath(absolutePath, protectedRoots);
    return { root, files, isRefused, release: () => files.release() };
  } catch (error) {
    files.release();
    throw error;
  }
}

/** Resolves a relative path inside `opened`, verifying confinement and credential rules before AND after symlinks. */
export async function resolveTarget(
  opened: OpenedRoot,
  relativePath: string,
  expectKind: "file" | "directory",
  ctx: Ctx,
): Promise<{ readonly lexicalPath: string; readonly info: RoamFileEntry }> {
  const lexicalPath = relativePath === "" ? opened.placedRoot : appendedPath(opened.placedRoot, relativePath);
  if (lexicalPath === undefined || pathBelow(opened.placedRoot, lexicalPath) === undefined) {
    throw new BrowseFailure(403, "That path is outside this folder.");
  }
  if (opened.isRefused(lexicalPath)) {
    throw new BrowseFailure(403, CREDENTIAL_REFUSED, "credential_file");
  }
  const info = await opened.files.info({ path: lexicalPath }, ctx).catch((error) => {
    throw mapRoamError(error, expectKind === "directory" ? (relativePath === "" ? "root" : "dir") : "file");
  });
  if (pathBelow(opened.placedRoot, info.path) === undefined) {
    throw new BrowseFailure(403, "That path is outside this folder.");
  }
  if (opened.isRefused(info.path)) {
    throw new BrowseFailure(403, CREDENTIAL_REFUSED, "credential_file");
  }
  if (info.kind !== expectKind) {
    throw new BrowseFailure(404, expectKind === "directory" ? "Folder not found." : "File not found.");
  }
  return { lexicalPath, info };
}

/** `GET /workspaces/:workspace/contents` and `GET /workspaces/:workspace/contents/*`. */
export async function listContents(
  request: HttpRequest,
  ctx: Ctx,
  placeId: WorkspaceId,
  local: LocalMachine,
  maxListingRows = MAX_LISTING_ROWS,
): Promise<HttpResponse> {
  try {
    const worktreeId = request.query.get("worktreeId")?.trim();
    if (worktreeId && worktreeId !== "main") return errorResponse(404, "Worktree not found");
    const sessionId = request.query.get("sessionId")?.trim();
    const rawPath = request.params["*"] ?? "";
    const parsed = parseSafeRelativePath(rawPath, { allowEmpty: true, allowRootSlash: true, allowTrailingSlash: true });
    if (!parsed.ok) return errorResponse(parsed.status, parsed.error);

    const root = sessionId ? await resolveSessionRoot(ctx, sessionId) : await resolveProjectRoot(ctx, placeId);
    const opened = await openRoot(ctx, root, local);
    try {
      const { info } = await resolveTarget(opened, parsed.normalized, "directory", ctx);
      const listing = await ctx
        .get(FolderListing, {
          workspace: root.workspace,
          machine: root.machine,
          path: info.path,
          folders: false,
          hidden: true,
          screen: `oppi.browse.${uuidv7()}`,
        })
        .catch((error) => {
          throw mapRoamError(error, parsed.normalized === "" ? "root" : "dir");
        });

      let rows: readonly RoamFileEntry[];
      let capped = false;
      try {
        const entriesWatch = await listing.entries.watch(ctx);
        const statusWatch = await listing.status.watch(ctx);
        entriesWatch.start(async () => {});
        statusWatch.start(async () => {});
        try {
          const status = await until(listing.status, (s) => s.kind !== "reading", ctx);
          if (status.kind === "failed") throw readFailureToError(status, parsed.normalized === "");
          while (listing.entries.value.moreAfter && listing.entries.value.rows.length < maxListingRows) {
            await listing.more({}, ctx);
          }
          rows = [...listing.entries.value.rows];
          capped = Boolean(listing.entries.value.moreAfter);
        } finally {
          await Promise.all([entriesWatch.stop(), statusWatch.stop()]);
        }
      } finally {
        listing.release();
      }

      // Refuse if the directory was swapped to a symlink outside `info.path` between `resolveTarget` and listing.
      for (const row of rows) {
        if (parentPath(row.path) !== info.path || pathBelow(opened.placedRoot, row.path) === undefined) {
          throw new BrowseFailure(403, "That path is outside this folder.");
        }
      }
      const afterDir = await opened.files.info({ path: info.path }, ctx).catch((error) => {
        throw mapRoamError(error, parsed.normalized === "" ? "root" : "dir");
      });
      if (
        afterDir.kind !== "directory" ||
        afterDir.path !== info.path ||
        pathBelow(opened.placedRoot, afterDir.path) === undefined ||
        opened.isRefused(afterDir.path)
      ) {
        throw new BrowseFailure(403, "That path is outside this folder.");
      }

      const sorted = [...rows].sort((a, b) => compareDirEntryNames(a.name, b.name));
      const after = request.query.get("after") || undefined;
      let start = 0;
      if (after !== undefined) {
        let high = sorted.length;
        while (start < high) {
          const mid = (start + high) >>> 1;
          if (compareDirEntryNames(sorted[mid]!.name, after) <= 0) start = mid + 1;
          else high = mid;
        }
      }

      const mapEntry = async (row: RoamFileEntry): Promise<JsonRecord | null> => {
        const entryRel = parsed.normalized ? `${parsed.normalized}/${row.name}` : row.name;
        if (!parseSafeRelativePath(entryRel, { allowEmpty: false }).ok) return null;
        if (opened.isRefused(row.path)) return null;
        if (row.kind === "symlink") {
          try {
            const target = await opened.files.info({ path: row.path }, ctx);
            if (pathBelow(opened.placedRoot, target.path) === undefined || opened.isRefused(target.path)) return null;
            return { name: row.name, type: target.kind, size: target.size, modifiedAt: target.modified };
          } catch {
            return null;
          }
        }
        return { name: row.name, type: row.kind, size: row.size, modifiedAt: row.modified };
      };

      const entries: JsonRecord[] = [];
      let index = start;
      while (entries.length < BROWSE_PAGE_SIZE && index < sorted.length) {
        const batch = sorted.slice(index, index + Math.min(SYMLINK_BATCH, BROWSE_PAGE_SIZE - entries.length));
        index += batch.length;
        for (const mapped of await Promise.all(batch.map(mapEntry))) {
          if (mapped !== null) entries.push(mapped);
        }
      }

      const next = index < sorted.length && index > 0 ? sorted[index - 1]!.name : null;
      return {
        kind: "json",
        status: 200,
        value: { path: rawPath || "/", entries, truncated: next !== null || capped, next } as never,
      };
    } finally {
      opened.release();
    }
  } catch (error) {
    return failureResponse(error);
  }
}

type ParsedCurrentQuery =
  | { readonly ok: true; readonly origin: "workspace"; readonly workspaceId: WorkspaceId; readonly path: string }
  | { readonly ok: true; readonly origin: "session"; readonly sessionId: string; readonly path: string }
  | { readonly ok: false; readonly response: HttpResponse };

/** `fullToo`: a file may have a full path, which stays as it is. */
export function parseCurrentQuery(request: HttpRequest, fullToo = false): ParsedCurrentQuery {
  const params = request.query;
  for (const key of new Set(params.keys())) {
    if (key === "pageRoot") {
      return { ok: false, response: errorResponse(403, "Outside the page's folder", "page_folder") };
    }
    if (!ALLOWED_CURRENT_QUERY_KEYS.has(key) || params.getAll(key).length !== 1) {
      return { ok: false, response: errorResponse(400, `Invalid query parameter: ${key}`) };
    }
  }
  const rawPath = params.get("path") ?? "";
  if (!rawPath) return { ok: false, response: errorResponse(400, "path parameter required") };

  const origin = params.get("origin");
  const workspaceId = params.get("workspaceId");
  const worktreeId = params.get("worktreeId");
  const sessionId = params.get("sessionId");

  if (origin === "host") {
    return { ok: false, response: errorResponse(403, "Pi Roam doesn't serve computer-wide files here.") };
  }
  if (origin !== "workspace" && origin !== "session") {
    return { ok: false, response: errorResponse(400, "Invalid origin") };
  }
  const parsed =
    fullToo && isFullPath(rawPath) ? { ok: true as const, normalized: rawPath } : parseSafeRelativePath(rawPath, { allowEmpty: false });
  if (!parsed.ok) return { ok: false, response: errorResponse(parsed.status, parsed.error) };

  if (origin === "workspace") {
    if (!workspaceId || sessionId !== null) return { ok: false, response: errorResponse(400, "Conflicting origin parameters") };
    const trimmedWorktree = worktreeId?.trim();
    if (trimmedWorktree && trimmedWorktree !== "main") return { ok: false, response: errorResponse(404, "Worktree not found") };
    return { ok: true, origin: "workspace", workspaceId: workspaceId as WorkspaceId, path: parsed.normalized };
  }
  if (!sessionId || workspaceId !== null || worktreeId !== null) {
    return { ok: false, response: errorResponse(400, "Conflicting origin parameters") };
  }
  return { ok: true, origin: "session", sessionId, path: parsed.normalized };
}

/** Opens a file outside the folders of chat or project `id`, or refuses (`named.ts`, `skill-files.ts`). */
type OpenOutside = (ctx: Ctx, id: string, path: string, local: LocalMachine) => Promise<{ readonly opened: OpenedRoot; readonly lexicalPath: string; readonly info: RoamFileEntry }>;

async function resolveCurrent(
  request: HttpRequest,
  ctx: Ctx,
  local: LocalMachine,
  outside?: OpenOutside,
): Promise<
  | { readonly ok: true; readonly opened: OpenedRoot; readonly lexicalPath: string; readonly info: RoamFileEntry }
  | { readonly ok: false; readonly response: HttpResponse }
> {
  const parsed = parseCurrentQuery(request, outside !== undefined);
  if (!parsed.ok) return parsed;
  if (outside && isFullPath(parsed.path)) return { ok: true, ...(await outside(ctx, parsed.origin === "session" ? parsed.sessionId : parsed.workspaceId, parsed.path, local)) };
  const root =
    parsed.origin === "workspace"
      ? await resolveProjectRoot(ctx, parsed.workspaceId)
      : await resolveSessionRoot(ctx, parsed.sessionId);
  const opened = await openRoot(ctx, root, local);
  try {
    const { lexicalPath, info } = await resolveTarget(opened, parsed.path, "file", ctx);
    return { ok: true, opened, lexicalPath, info };
  } catch (error) {
    opened.release();
    throw error;
  }
}

/**
 * File `info` of `opened`, each piece checked after it is read: a file (or parent folder) swapped for an outside symlink
 * mid-transfer cannot stream outside bytes. What remains possible without an open-descriptor read from Roam: a symlink
 * swapped in and swapped back within one piece, or an in-place edit mixing bytes from before and after the edit.
 */
export async function fileStream(
  opened: OpenedRoot,
  info: RoamFileEntry,
  options: { readonly mime: string; readonly headers?: Readonly<Record<string, string>>; readonly port: number; readonly limiter?: FileReadLimiter },
  ctx: Ctx,
) {
  const { mime, headers, port, limiter } = options;
  const { url } = await opened.files.download({ path: info.path, lasts: "hour" }, ctx).catch((error) => {
    throw mapRoamError(error, "file");
  });
  const phoneKey = phoneKeyOf(ctx);
  return streamDownload({
    url,
    size: info.size,
    mime,
    ...(headers ? { headers } : {}),
    port,
    ...(limiter ? { acquireSlot: (signal) => limiter.acquire(phoneKey, signal) } : {}),
    afterPiece: async (readCtx) => {
      const after = await opened.files.info({ path: info.path }, readCtx);
      if (
        after.kind !== "file" ||
        after.path !== info.path ||
        pathBelow(opened.placedRoot, after.path) === undefined ||
        opened.isRefused(after.path)
      ) {
        throw new Error("File changed during read.");
      }
    },
  });
}

/** Whether a file of this name and size can be a text the app changes. */
const canBeText = (name: string, size: number): boolean => size <= MAX_WORKSPACE_FILE_EDIT_BYTES && /^(?:text\/|application\/json)/.test(fileType(name));

/**
 * The whole text of a project's file and its version, when the app may change it: a text by its name and its bytes,
 * small enough, no key, and no link, which a save would replace. `file` streams `info`.
 */
export async function editableText(
  opened: OpenedRoot,
  { lexicalPath, info }: { readonly lexicalPath: string; readonly info: RoamFileEntry },
  file: ReturnType<typeof streamDownload>,
  ctx: Ctx,
): Promise<{ readonly bytes: Uint8Array; readonly etag: string } | undefined> {
  const name = lastName(lexicalPath);
  if (!canBeText(name, info.size)) return undefined;
  const folder = parentPath(lexicalPath);
  if (folder === undefined) return undefined;
  const found = await opened.files.entry({ folder, name }, ctx);
  if (found.kind !== "present" || found.entry.kind !== "file") return undefined;
  // One byte more than it had: a file that grew meanwhile must not pass for its own beginning.
  const bytes = info.size === 0 ? new Uint8Array(0) : await file.read(0, info.size + 1, ctx);
  return bytes.length === info.size && isPlainText(bytes) && !holdsKey(bytes, bytes.length) ? { bytes, etag: workspaceFileEtag(bytes) } : undefined;
}

/**
 * `editableText` of a session's file that its project has too, and the query that names it there: the app changes a file
 * opened from a chat as the project's (`X-Oppi-Edit-Origin`). Undefined when the two work in different folders.
 */
async function projectText(
  opened: OpenedRoot,
  info: RoamFileEntry,
  file: ReturnType<typeof streamDownload>,
  ctx: Ctx,
  local: LocalMachine,
): Promise<{ readonly bytes: Uint8Array; readonly etag: string; readonly origin: string } | undefined> {
  const session = await sessionAt(ctx, opened.root.workspace);
  const workspaceId = session.info.value.parent as WorkspaceId;
  session.release();
  const root = await resolveProjectRoot(ctx, workspaceId);
  if (root.machine !== opened.root.machine) return undefined;
  const project = await openRoot(ctx, root, local);
  try {
    const names = pathBelow(project.placedRoot, info.path);
    const text = names && (await editableText(project, { lexicalPath: info.path, info }, file, ctx));
    return text && { ...text, origin: new URLSearchParams({ origin: "workspace", workspaceId, path: names.join("/") }).toString() };
  } finally {
    project.release();
  }
}

/** `GET` and `HEAD` `/files/current` for `origin=workspace` and `origin=session`. `outside` opens a full path. */
export async function currentFile(
  request: HttpRequest,
  port: number,
  ctx: Ctx,
  local: LocalMachine,
  limiter?: FileReadLimiter,
  outside?: OpenOutside,
): Promise<HttpResponse> {
  try {
    const resolved = await resolveCurrent(request, ctx, local, outside);
    if (!resolved.ok) return resolved.response;
    const { opened, lexicalPath, info } = resolved;
    let releasedOpened = false;
    const releaseOpened = () => {
      if (releasedOpened) return;
      releasedOpened = true;
      opened.release();
    };
    try {
      const mime = fileType(lastName(lexicalPath) || info.name);
      // A file that changes: caches must not store stale bytes.
      const headers = { "Cache-Control": "private, no-store" };
      if (request.method === "HEAD") {
        releaseOpened();
        return streamDownload({ size: info.size, mime, headers, port });
      }
      const file = await fileStream(opened, info, { mime, headers, port, ...(limiter ? { limiter } : {}) }, ctx);
      if (ctx.abortSignal?.aborted) {
        releaseOpened();
        throw ctx.abortSignal.reason ?? new Error("Aborted");
      }
      ctx.abortSignal?.addEventListener("abort", releaseOpened, { once: true });
      let text: { readonly bytes: Uint8Array; readonly etag: string; readonly origin?: string } | undefined;
      let letGo = () => {};
      const ofProject = opened.root.kind === "workspace";
      const wanted = ofProject || request.headers.get("x-oppi-edit-resolve") === "1";
      if (wanted && !request.headers.has("range") && canBeText(lastName(info.path), info.size)) {
        letGo = await textsHeld.acquire(phoneKeyOf(ctx), ctx.abortSignal);
        ctx.abortSignal?.addEventListener("abort", letGo, { once: true });
        try {
          // A chat's file is read without it: the session may have no project folder, or one the person may not see.
          text = ofProject ? await editableText(opened, resolved, file, ctx) : await projectText(opened, info, file, ctx, local).catch(() => undefined);
        } finally {
          if (!text?.bytes.length) letGo();
        }
      }
      // One outside the folders is opened before the answer begins: a computer that holds it back can still be named.
      const start = text?.bytes ?? (info.size <= KEY_FILE_MAX || outside ? await file.read(0, Math.min(info.size, KEY_START), ctx) : new Uint8Array(0));
      if (holdsKey(start, info.size)) throw new BrowseFailure(403, CREDENTIAL_REFUSED, "credential_file");
      if (text === undefined) return file;
      releaseOpened();
      // The bytes the version names, not a second read of the file.
      const { bytes, etag, origin } = text;
      return {
        ...file,
        headers: { ...headers, ETag: etag, ...(origin ? { "X-Oppi-Edit-Origin": origin } : {}) },
        read: async (offset, length) => {
          if (offset + length >= bytes.length) letGo();
          return bytes.subarray(offset, offset + length);
        },
      };
    } catch (error) {
      releaseOpened();
      throw error;
    }
  } catch (error) {
    return failureResponse(error);
  }
}

/** The first `maxBytes` of a file a `/files/current` request names, and its size; null where there is none. */
export async function readWorkingFile(
  query: Record<string, string>,
  maxBytes: number,
  port: number,
  ctx: Ctx,
  local: LocalMachine,
): Promise<{ readonly bytes: Buffer; readonly size: number } | null> {
  // A part of the file, not a text to edit: that is held for the phone until it is read to its end.
  const headers = new Headers({ range: "bytes=0-" });
  const file = await currentFile({ method: "GET", query: new URLSearchParams(query), headers } as HttpRequest, port, ctx, local);
  if (file.kind === "bytes") {
    const size = file.size ?? 0;
    return { bytes: Buffer.from(await file.read(0, Math.min(size, maxBytes), ctx)), size };
  }
  const { status = 500, value } = file as unknown as { status?: number; value: { error: string; code?: string } };
  if (status === 404) return null;
  throw new BrowseFailure(status, value.error, value.code);
}

const escapeRegExp = (value: string) => value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

/** `GET /files/current/sidecars`: same-stem `.vtt/.srt/.ass/.ssa/.lrc` files beside the requested media file. */
export async function currentFileSidecars(
  request: HttpRequest,
  ctx: Ctx,
  local: LocalMachine,
): Promise<HttpResponse> {
  try {
    const resolved = await resolveCurrent(request, ctx, local);
    if (!resolved.ok) return resolved.response;
    const { opened, lexicalPath } = resolved;
    try {
      const dir = parentPath(lexicalPath);
      const name = lastName(lexicalPath);
      const dot = name.lastIndexOf(".");
      const stem = dot > 0 ? name.slice(0, dot) : name;
      if (!dir || !stem) return { kind: "json", status: 200, value: { names: [], truncated: false } as never };
      const pattern = new RegExp(
        `^${escapeRegExp(stem)}(?:\\.[A-Za-z][A-Za-z0-9-]*)?\\.(?:${TIMED_TEXT_EXTENSIONS})$`,
        "i",
      );
      const completed = await opened.files.complete({ folder: dir, prefix: stem }, ctx).catch(() => ({
        entries: [],
        partial: false,
      }));
      const names: string[] = [];
      for (const entry of completed.entries) {
        if (entry.kind !== "file" || !pattern.test(entry.name)) continue;
        const entryLexical = appendedPath(dir, entry.name);
        if (!entryLexical || pathBelow(opened.placedRoot, entryLexical) === undefined || opened.isRefused(entryLexical))
          continue;
        if (entry.placed && (pathBelow(opened.placedRoot, entry.placed) === undefined || opened.isRefused(entry.placed)))
          continue;
        names.push(entry.name);
      }
      names.sort();
      return { kind: "json", status: 200, value: { names, truncated: completed.partial } as never };
    } finally {
      opened.release();
    }
  } catch (error) {
    return failureResponse(error);
  }
}

/** `GET /files/current/media-info`: confirms the file is accessible and returns empty metadata (degrades cleanly). */
export async function currentFileMediaInfo(
  request: HttpRequest,
  ctx: Ctx,
  local: LocalMachine,
): Promise<HttpResponse> {
  try {
    const resolved = await resolveCurrent(request, ctx, local);
    if (!resolved.ok) return resolved.response;
    resolved.opened.release();
    return { kind: "json", status: 200, value: {} as never };
  } catch (error) {
    return failureResponse(error);
  }
}
