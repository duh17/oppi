import { open, opendir, realpath, stat } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";

import { isRecord } from "../json-shape.js";
import { resolveContainedPath } from "../directory-listing.js";
import { isRevision } from "../settings/revision.js";
import { validateSetting } from "../settings/registry.js";
import { workspaceMountRoot } from "../session-work-root.js";
import { PinsError, PinsStore, validatePinLabel, validatePinRoute } from "../storage/pins-store.js";
import type {
  Pin,
  PinAddResponse,
  PinRoute,
  PinStatus,
  PinsResponse,
  PinWithStatus,
} from "../types.js";
import { answerStatusError } from "./http.js";
import type { RouteContext, RouteDispatcher, RouteHelpers } from "./types.js";

export interface PinRouteOptions {
  homeDir?: string;
  /** How long one target's check may take before it reads `unknown`. */
  statusTimeoutMs?: number;
}

/** Where a folder or file lives on disk, or why it has no place. */
type Located =
  | { kind: "path"; path: string; confineTo?: string }
  | { kind: "workspaceMissing" }
  | { kind: "missing" };

function errorCode(error: unknown): string | undefined {
  return isRecord(error) && typeof error.code === "string" ? error.code : undefined;
}

/**
 * Throws EACCES or EPERM unless `path` reads: a folder yields its first entry, a file opens.
 * Opening alone is not enough: Bun's `opendir` defers the open to the first read, so a
 * locked folder would pass there and fail on Node.
 */
async function canRead(path: string, folder: boolean): Promise<void> {
  if (folder) {
    const dir = await opendir(path);
    try {
      await dir.read();
    } finally {
      await dir.close();
    }
  } else {
    await (await open(path, "r")).close();
  }
}

/**
 * What is at `path` now, read the way the File Browser reads it: symlinks are followed (only a
 * sandbox root confines them), a folder must list and a file must read. A file where the pin
 * names a folder, or the other way round, is `missing`.
 */
async function probe(located: Located, folder: boolean): Promise<PinStatus> {
  if (located.kind !== "path") return located.kind;
  try {
    // A sandbox root confines symlinks as its file routes do.
    if (
      located.confineTo &&
      !(await resolveContainedPath(located.confineTo, located.path, { confineSymlinks: true }))
    ) {
      return "missing";
    }
    const info = await stat(located.path);
    if (folder ? !info.isDirectory() : !info.isFile()) return "missing";
    await canRead(located.path, folder);
    return "ok";
  } catch (error) {
    const code = errorCode(error);
    return code === "EACCES" || code === "EPERM" ? "unreadable" : "missing";
  }
}

/**
 * `GET /pins`, `POST /pins`, `PUT /pins`. A pin grants nothing: it is a pane route the app opens
 * as it opens that route's link, through the same routes and locks. Adding a pin checks what the
 * server can: a session (or a thread's or panel's session) exists; a folder or file in the home
 * folder or a workspace's main checkout opens the way the File Browser would open it; a workspace
 * exists; a live stream is defined. A web page, a worktree's file, and a session copy's file are
 * kept as they are. Git and commit routes are refused. A folder is pinned once by its real path
 * (`realFolder`): pinning it again by another route answers the saved pin, and a list read with
 * two pins of one folder keeps the first (`current`). Routes are stored as posted. Changes send
 * `pins_changed`.
 */
export function createPinRoutes(
  ctx: RouteContext,
  helpers: RouteHelpers,
  options: PinRouteOptions = {},
): RouteDispatcher {
  const timeoutMs = options.statusTimeoutMs ?? 500;

  const workspaceStatus = (id: string | null): PinStatus =>
    id === null || ctx.storage.getWorkspace(id) ? "ok" : "workspaceMissing";
  const sessionStatus = (id: string): PinStatus => (ctx.storage.getSession(id) ? "ok" : "missing");

  /** A home path or a path in a workspace's main checkout on disk, or why it has no place. */
  function locate(at: { home: string } | { workspace: string; path: string }): Located {
    if ("home" in at) {
      const home = options.homeDir ?? homedir();
      return { kind: "path", path: at.home === "~" ? home : join(home, at.home.slice(2)) };
    }
    const workspace = ctx.storage.getWorkspace(at.workspace);
    if (!workspace) return { kind: "workspaceMissing" };
    let root: string;
    try {
      root = workspaceMountRoot(workspace, { create: false });
    } catch {
      return { kind: "missing" };
    }
    const path = at.path ? join(root, at.path) : root;
    return { kind: "path", path, ...(workspace.runtime === "sandbox" ? { confineTo: root } : {}) };
  }

  /** `promise`'s value, or `fallback` once `timeoutMs` passes first, so a slow disk never hangs. */
  async function bounded<T>(promise: Promise<T>, fallback: T): Promise<T> {
    let timer: ReturnType<typeof setTimeout> | undefined;
    const timeout = new Promise<T>((resolve) => {
      timer = setTimeout(() => resolve(fallback), timeoutMs);
    });
    try {
      return await Promise.race([promise, timeout]);
    } finally {
      clearTimeout(timer);
    }
  }

  /**
   * A folder pin's real path (symlinks followed), which says when two folder routes are one
   * folder. Undefined for any other pin, a sandbox workspace's folder (its root confines links),
   * and a folder whose real path fails or doesn't resolve in time: such a pin merges with none.
   */
  async function realFolder(route: PinRoute): Promise<string | undefined> {
    if (route.kind !== "files") return undefined;
    const located = locate(
      "origin" in route
        ? { home: route.path ?? "~" }
        : { workspace: route.workspace, path: route.path ?? "" },
    );
    if (located.kind !== "path" || located.confineTo) return undefined;
    return bounded(
      realpath(located.path).catch(() => undefined),
      undefined,
    );
  }

  /**
   * The list with statuses, a later folder pin with an earlier one's real path dropped (the first
   * keeps its route, label and place). A merge is saved once, with a new revision and
   * `pins_changed`; a list without one is never written, and one that changed meanwhile is left
   * for the next read.
   */
  async function current(store: PinsStore): Promise<PinsResponse> {
    const list = store.list();
    const checked = await Promise.all(
      list.pins.map(async (pin) => {
        const [status, real] = await Promise.all([
          bounded(check(pin.target), "unknown" as PinStatus),
          realFolder(pin.target),
        ]);
        return { pin, status, real };
      }),
    );
    const seen = new Set<string>();
    const kept = checked.filter(({ real }) => {
      if (real === undefined) return true;
      if (seen.has(real)) return false;
      seen.add(real);
      return true;
    });
    const pins = kept.map(({ pin, status }): PinWithStatus => ({ ...pin, status }));
    if (kept.length === checked.length) return { revision: list.revision, pins };
    const result = store.replace(
      list.revision,
      kept.map(({ pin }) => pin),
    );
    if (!result) return withStatus(store.list());
    ctx.appEvents?.emitPinsChanged(result.revision);
    return { revision: result.revision, pins };
  }

  /** What is at a pin's route now, where the server can tell; `ok` where it does not check. */
  async function check(route: PinRoute): Promise<PinStatus> {
    switch (route.kind) {
      case "sessions":
        return workspaceStatus(route.workspace);
      case "session":
      case "thread":
        return sessionStatus(route.id);
      case "panel":
        return route.session === null
          ? workspaceStatus(route.workspace)
          : sessionStatus(route.session);
      case "read":
        return sessionStatus(route.session);
      case "file":
        if (route.origin === "host") return probe(locate({ home: route.path }), false);
        if (route.origin === "session") return sessionStatus(route.session);
        // A worktree comes and goes with its work; only the main checkout is probed.
        if (route.worktree !== null) return workspaceStatus(route.workspace);
        return probe(locate({ workspace: route.workspace, path: route.path }), false);
      case "files": {
        const at =
          "origin" in route
            ? { home: route.path ?? "~" }
            : { workspace: route.workspace, path: route.path ?? "" };
        return probe(locate(at), true);
      }
      case "browser":
        return "ok";
      case "stream":
        // Defined is enough: whether it is live is the app's to read (`GET /media/v1/streams`).
        return ctx.liveStreams?.has(route.name) ? "ok" : "missing";
    }
  }

  /** Each pin with its status, checked in parallel; a slow check reads `unknown`. */
  async function withStatus(list: { revision: number; pins: Pin[] }): Promise<PinsResponse> {
    const pins = await Promise.all(
      list.pins.map(async (pin): Promise<PinWithStatus> => ({
        ...pin,
        status: await bounded(check(pin.target), "unknown"),
      })),
    );
    return { revision: list.revision, pins };
  }

  /** Why a route that is not there can't be pinned. */
  function notFound(route: PinRoute, status: PinStatus): string {
    if (status === "workspaceMissing") return "Workspace not found";
    switch (route.kind) {
      case "session":
      case "thread":
      case "panel":
      case "read":
        return "Session not found";
      case "file":
        return route.origin === "session" ? "Session not found" : "Nothing to pin at that path";
      case "stream":
        return `No stream named ${route.name}`;
      default:
        return "Nothing to pin at that path";
    }
  }

  async function add(store: PinsStore, body: unknown): Promise<PinAddResponse> {
    if (!isRecord(body) || Object.keys(body).some((key) => key !== "target" && key !== "label")) {
      throw new PinsError(400, "Expected target and an optional label");
    }
    const target = validatePinRoute(body.target);
    const label = validatePinLabel(body.label);
    const list = store.list();
    // A folder already pinned by another route answers that pin.
    const [status, real, saved] = await Promise.all([
      check(target),
      realFolder(target),
      target.kind === "files"
        ? Promise.all(list.pins.map((pin) => realFolder(pin.target)))
        : ([] as (string | undefined)[]),
    ]);
    if (status !== "ok") throw new PinsError(404, notFound(target, status));
    const same = real === undefined ? undefined : list.pins[saved.indexOf(real)];
    if (same) {
      // Answer the list as it is now; a pin removed meanwhile is added again below.
      const fresh = store.list();
      if (fresh.pins.some((pin) => pin.id === same.id)) {
        return { ...(await withStatus(fresh)), pinId: same.id };
      }
    }
    const result = store.add(target, label);
    if (result.changed) ctx.appEvents?.emitPinsChanged(result.revision);
    return { ...(await withStatus(result)), pinId: result.pin.id };
  }

  return async ({ method, path, req, res }) => {
    if (path !== "/pins") return false;
    const store = new PinsStore(ctx.storage.getDataDir());
    try {
      if (method === "GET") {
        helpers.json(res, await current(store));
      } else if (method === "POST") {
        helpers.json(
          res,
          await add(store, await helpers.parseBody<unknown>(req, { maxBytes: 4096 })),
        );
      } else if (method === "PUT") {
        const body = await helpers.parseBody<unknown>(req, { maxBytes: 16_384 });
        if (
          !isRecord(body) ||
          Object.keys(body).length !== 2 ||
          !isRevision(body.baseRevision) ||
          !("pins" in body)
        ) {
          throw new PinsError(400, "Expected baseRevision and pins");
        }
        const entries = validateSetting("pins", body.pins);
        const result = store.reorder(body.baseRevision, entries);
        if ("conflict" in result) {
          const current = await withStatus(store.list());
          helpers.json(res, { error: "Pins changed", code: "revision_conflict", current }, 409);
          return true;
        }
        if (result.changed) ctx.appEvents?.emitPinsChanged(result.revision);
        helpers.json(res, await withStatus(result));
      } else {
        return false;
      }
    } catch (error) {
      if (!answerStatusError(helpers, res, error)) {
        helpers.error(res, 400, error instanceof Error ? error.message : "Invalid pins request");
      }
    }
    return true;
  };
}
