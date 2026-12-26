import { open, opendir, realpath, stat } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";

import { resolveContainedPath } from "./directory-listing.js";
import { isRecord } from "./shared/json-shape.js";
import { workspaceMountRoot } from "./session-work-root.js";
import { PinsError, validatePinRoute } from "./shared/pin-route.js";
import { PinsStore, validatePinLabel, type PinOrderEntry } from "./storage/pins-store.js";
import type { Storage } from "./storage.js";
import type {
  Pin,
  PinAddResponse,
  PinRoute,
  PinStatus,
  PinsResponse,
  PinWithStatus,
} from "./types.js";

/**
 * The server's pins (`<dataDir>/settings/pins.json`), which `GET|POST|PUT /pins` and plugins
 * (`oppiHost().pins()`) read and change: one list, each read with what is at each
 * target now (`PinStatus`), every change told once to `changed` (the `pins_changed` app event)
 * and to each `watch` listener.
 *
 * A pin grants nothing: it is a pane route the app opens as it opens that route's link, through the
 * same routes and locks. Adding a pin checks what the server can: a session (or a thread's or
 * panel's session) exists; a folder or file in the home folder or a workspace's main checkout opens
 * the way the File Browser would open it; a workspace exists; a live stream is defined. A web
 * page, a worktree's file, and a session copy's file are kept as they are. Git and commit routes
 * are refused. A folder is pinned once by its real path (`realFolder`): pinning it again by another
 * route answers the saved pin, and a list read with two pins of one folder keeps the first
 * (`list`). Routes are stored as posted.
 */
export interface PinsServiceOptions {
  readonly storage: Pick<Storage, "getDataDir" | "getWorkspace" | "getSession">;
  /** Whether a live stream of that name is defined; without it every stream pin reads missing. */
  readonly liveStreams?: { has(name: string): boolean };
  readonly homeDir?: string;
  /** How long one target's check may take before it reads `unknown`. */
  readonly statusTimeoutMs?: number;
  /** After each change, with its revision: the server sends `pins_changed`. */
  readonly changed?: (revision: number) => void;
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
 * `ids` in their new order, each in the place one of them held in `pins`: the other pins keep
 * theirs. An id `pins` does not hold, or one listed twice after its first, is left out.
 */
export function arrangedPins(pins: readonly Pin[], ids: readonly string[]): Pin[] {
  const held = new Set(pins.map((pin) => pin.id));
  const order = [...new Set(ids)].filter((id) => held.has(id));
  const listed = new Set(order);
  const byId = new Map(pins.map((pin) => [pin.id, pin]));
  let next = 0;
  return pins.map((pin) => (listed.has(pin.id) ? (byId.get(order[next++] as string) as Pin) : pin));
}

export class PinsService {
  private readonly store: PinsStore;
  private readonly timeoutMs: number;
  private readonly listeners = new Set<(revision: number) => void>();

  constructor(private readonly options: PinsServiceOptions) {
    this.store = new PinsStore(options.storage.getDataDir());
    this.timeoutMs = options.statusTimeoutMs ?? 500;
  }

  /** Calls `listener` after each change, with its revision; returns its stop. */
  watch(listener: (revision: number) => void): () => void {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  }

  /**
   * The list with statuses, a later folder pin with an earlier one's real path dropped (the first
   * keeps its route, label and place). A merge is saved once, as a change; a list without one is
   * never written, and one that changed meanwhile is left for the next read.
   */
  async list(): Promise<PinsResponse> {
    const list = this.store.list();
    const checked = await Promise.all(
      list.pins.map(async (pin) => {
        const [status, real] = await Promise.all([
          this.bounded(this.check(pin.target), "unknown" as PinStatus),
          this.realFolder(pin.target),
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
    const result = this.store.replace(
      list.revision,
      kept.map(({ pin }) => pin),
    );
    if (!result) return this.withStatus(this.store.list());
    this.tell(result.revision);
    return { revision: result.revision, pins };
  }

  /** `POST /pins`: a new pin last, or the saved pin of the same place. */
  async add(body: unknown): Promise<PinAddResponse> {
    if (!isRecord(body) || Object.keys(body).some((key) => key !== "target" && key !== "label")) {
      throw new PinsError(400, "Expected target and an optional label");
    }
    const target = validatePinRoute(body.target);
    const label = validatePinLabel(body.label);
    const list = this.store.list();
    // A folder already pinned by another route answers that pin.
    const [status, real, saved] = await Promise.all([
      this.check(target),
      this.realFolder(target),
      target.kind === "files"
        ? Promise.all(list.pins.map((pin) => this.realFolder(pin.target)))
        : ([] as (string | undefined)[]),
    ]);
    if (status !== "ok") throw new PinsError(404, notFound(target, status));
    const same = real === undefined ? undefined : list.pins[saved.indexOf(real)];
    if (same) {
      // Answer the list as it is now; a pin removed meanwhile is added again below.
      const fresh = this.store.list();
      if (fresh.pins.some((pin) => pin.id === same.id)) {
        return { ...(await this.withStatus(fresh)), pinId: same.id };
      }
    }
    const result = this.store.add(target, label);
    if (result.changed) this.tell(result.revision);
    return { ...(await this.withStatus(result)), pinId: result.pin.id };
  }

  /**
   * `PUT /pins`: the pins in `entries`' order with their labels, the rest removed; `conflict` with
   * the list as it is when it moved past `baseRevision`.
   */
  async put(
    baseRevision: number,
    entries: PinOrderEntry[],
  ): Promise<PinsResponse | { conflict: PinsResponse }> {
    const result = this.store.reorder(baseRevision, entries);
    if ("conflict" in result) return { conflict: await this.withStatus(this.store.list()) };
    if (result.changed) this.tell(result.revision);
    return this.withStatus(result);
  }

  /** The pins `ids` names in that order, in the places they held; every other pin keeps its own. */
  async arrange(ids: readonly string[]): Promise<PinsResponse> {
    return this.change((pins) => arrangedPins(pins, ids));
  }

  /** Unpins `id`; a pin already gone changes nothing. */
  async remove(id: string): Promise<PinsResponse> {
    return this.change((pins) => pins.filter((pin) => pin.id !== id));
  }

  /** Names pin `id` `label`; an empty or absent label shows the target's own name again. */
  async rename(id: string, label: string | undefined): Promise<PinsResponse> {
    const cleaned = validatePinLabel(label);
    return this.change((pins) => {
      if (!pins.some((pin) => pin.id === id)) throw new PinsError(404, "Pin not found");
      return pins.map((pin) => {
        if (pin.id !== id) return pin;
        const { label: _old, ...rest } = pin;
        return cleaned === undefined ? rest : { ...rest, label: cleaned };
      });
    });
  }

  /** The workspace and the session `route` names, by id. */
  private named(route: PinRoute): { workspaceId?: string | null; sessionId?: string | null } {
    const workspaceId =
      route.kind === "sessions" || route.kind === "panel"
        ? route.workspace
        : (route.kind === "files" && !("origin" in route)) ||
            (route.kind === "file" && route.origin === "workspace")
          ? route.workspace
          : null;
    const sessionId =
      route.kind === "session" || route.kind === "thread"
        ? route.id
        : route.kind === "panel" || route.kind === "read"
          ? route.session
          : route.kind === "file" && route.origin === "session"
            ? route.session
            : null;
    return { workspaceId, sessionId };
  }

  /** The chat and the project a pin's target is in, whose locks on a device hold it; undefined for neither. */
  home(route: PinRoute): { workspace?: string; session?: string } | undefined {
    const { workspaceId, sessionId } = this.named(route);
    const workspace =
      workspaceId ??
      (sessionId ? this.options.storage.getSession(sessionId)?.workspaceId : undefined);
    if (!workspace && !sessionId) return undefined;
    return {
      ...(workspace ? { workspace } : {}),
      ...(sessionId ? { session: sessionId } : {}),
    };
  }

  /**
   * The name a pin's target has on this server: its workspace's and its session's, where the route
   * names one that is there.
   */
  names(route: PinRoute): { workspace?: string; session?: string } {
    const { workspaceId, sessionId } = this.named(route);
    const workspace = workspaceId
      ? this.options.storage.getWorkspace(workspaceId)?.name
      : undefined;
    const session = sessionId ? this.options.storage.getSession(sessionId)?.name : undefined;
    return { ...(workspace ? { workspace } : {}), ...(session ? { session } : {}) };
  }

  /** Writes `edit` of the list as it is now, in one step: no other change interleaves. */
  private async change(edit: (pins: Pin[]) => Pin[]): Promise<PinsResponse> {
    const list = this.store.list();
    const entries = edit([...list.pins]).map((pin): PinOrderEntry =>
      pin.label === undefined ? { id: pin.id } : { id: pin.id, label: pin.label },
    );
    const result = this.store.reorder(list.revision, entries);
    // The store reads and writes synchronously, so nothing moves between the read and the write.
    if ("conflict" in result) throw new PinsError(409, "Pins changed");
    if (result.changed) this.tell(result.revision);
    return this.withStatus(result);
  }

  private tell(revision: number): void {
    this.options.changed?.(revision);
    for (const listener of this.listeners) {
      try {
        listener(revision);
      } catch {
        // A listener's failure is its own; the change is stored.
      }
    }
  }

  private workspaceStatus(id: string | null): PinStatus {
    return id === null || this.options.storage.getWorkspace(id) ? "ok" : "workspaceMissing";
  }

  private sessionStatus(id: string): PinStatus {
    return this.options.storage.getSession(id) ? "ok" : "missing";
  }

  /** A home path or a path in a workspace's main checkout on disk, or why it has no place. */
  private locate(at: { home: string } | { workspace: string; path: string }): Located {
    if ("home" in at) {
      const home = this.options.homeDir ?? homedir();
      return { kind: "path", path: at.home === "~" ? home : join(home, at.home.slice(2)) };
    }
    const workspace = this.options.storage.getWorkspace(at.workspace);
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

  /** `promise`'s value, or `fallback` once the timeout passes first, so a slow disk never hangs. */
  private async bounded<T>(promise: Promise<T>, fallback: T): Promise<T> {
    let timer: ReturnType<typeof setTimeout> | undefined;
    const timeout = new Promise<T>((resolve) => {
      timer = setTimeout(() => resolve(fallback), this.timeoutMs);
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
  private async realFolder(route: PinRoute): Promise<string | undefined> {
    if (route.kind !== "files") return undefined;
    const located = this.locate(
      "origin" in route
        ? { home: route.path ?? "~" }
        : { workspace: route.workspace, path: route.path ?? "" },
    );
    if (located.kind !== "path" || located.confineTo) return undefined;
    return this.bounded(
      realpath(located.path).catch(() => undefined),
      undefined,
    );
  }

  /** What is at a pin's route now, where the server can tell; `ok` where it does not check. */
  private async check(route: PinRoute): Promise<PinStatus> {
    switch (route.kind) {
      case "sessions":
        return this.workspaceStatus(route.workspace);
      case "session":
      case "thread":
        return this.sessionStatus(route.id);
      case "panel":
        return route.session === null
          ? this.workspaceStatus(route.workspace)
          : this.sessionStatus(route.session);
      case "read":
        return this.sessionStatus(route.session);
      case "file":
        if (route.origin === "host") return probe(this.locate({ home: route.path }), false);
        if (route.origin === "session") return this.sessionStatus(route.session);
        // A worktree comes and goes with its work; only the main checkout is probed.
        if (route.worktree !== null) return this.workspaceStatus(route.workspace);
        return probe(this.locate({ workspace: route.workspace, path: route.path }), false);
      case "files": {
        const at =
          "origin" in route
            ? { home: route.path ?? "~" }
            : { workspace: route.workspace, path: route.path ?? "" };
        return probe(this.locate(at), true);
      }
      case "browser":
        return "ok";
      case "stream":
        // Defined is enough: whether it is live is the app's to read (`GET /media/v1/streams`).
        return this.options.liveStreams?.has(route.name) ? "ok" : "missing";
      case "thing":
        // Only a host with places has any (`validatePinRoute` refuses it here).
        return "missing";
    }
  }

  /** Each pin with its status, checked in parallel; a slow check reads `unknown`. */
  private async withStatus(list: { revision: number; pins: Pin[] }): Promise<PinsResponse> {
    const pins = await Promise.all(
      list.pins.map(async (pin): Promise<PinWithStatus> => ({
        ...pin,
        status: await this.bounded(this.check(pin.target), "unknown"),
      })),
    );
    return { revision: list.revision, pins };
  }
}

/** A pin as `oppiHost().pins()` lists it: what `GET /pins` answers, and the names it shows. */
export interface OppiListedPin extends PinWithStatus {
  /** The names of the workspace and the session its route names, where they are there. */
  readonly names: { readonly workspace?: string; readonly session?: string };
  /** Their ids, for a row's `home`; absent where the route is in neither. */
  readonly home?: { readonly workspace?: string; readonly session?: string };
}

/**
 * `oppiHost().pins()`: the server's pins, the one flat list `GET|POST|PUT /pins` and `oppi pin`
 * change, for a plugin's tools, hooks or page of them. A pin is a pane route; what a plugin keeps
 * about its pins is its own, by pin id.
 */
export interface OppiPinsHost {
  /** The pins in their order, each with what is at its target now (`status`). */
  list(): Promise<{ readonly revision: number; readonly pins: readonly OppiListedPin[] }>;
  /**
   * Adds `target`, the way `POST /pins` does for `oppi pin add`: the same route validation and
   * the same check of what is there. Answers the saved pin, or the pin already saved for that
   * folder. `label` names it instead of its target's own name; absent or empty leaves it out.
   */
  add(target: PinRoute, options?: { readonly label?: string }): Promise<OppiListedPin>;
  /**
   * Puts the pins `ids` names in that order, in the places they held: every other pin keeps its
   * own. An id the list does not hold is left out.
   */
  reorder(ids: readonly string[]): Promise<void>;
  /** Unpins `id`; one already gone changes nothing. */
  remove(id: string): Promise<void>;
  /** Names pin `id` `label`; empty or absent shows its target's own name again. */
  rename(id: string, label: string | undefined): Promise<void>;
  /** Calls `listener` after each change to the list, from anywhere; returns its stop. */
  watch(listener: () => void): () => void;
}

/** `service` as built-ins reach it: frozen, so plugin code cannot replace what it calls. */
export function pinsHost(service: PinsService): OppiPinsHost {
  const about = (target: PinRoute): Pick<OppiListedPin, "names" | "home"> => {
    const home = service.home(target);
    return { names: service.names(target), ...(home ? { home } : {}) };
  };
  return Object.freeze<OppiPinsHost>({
    list: async () => {
      const { revision, pins } = await service.list();
      return { revision, pins: pins.map((pin) => ({ ...pin, ...about(pin.target) })) };
    },
    add: async (target, options) => {
      // `options` is spread as given, under the target: POST /pins refuses any key but `label`.
      const { pinId, pins } = await service.add({ ...options, target });
      const pin = pins.find((entry) => entry.id === pinId);
      if (!pin) throw new Error("The pin was not saved");
      return { ...pin, ...about(pin.target) };
    },
    reorder: async (ids) => void (await service.arrange([...ids])),
    remove: async (id) => void (await service.remove(id)),
    rename: async (id, label) => void (await service.rename(id, label)),
    watch: (listener) => service.watch(() => listener()),
  });
}

/** The running server's pins, for plugins; one process-wide slot like the Usage one. */
let served: OppiPinsHost | undefined;

export function pinsForPlugins(): OppiPinsHost | undefined {
  return served;
}

/** Serves `host` to plugins (`oppiHost().pins()`). */
export function servePinsToPlugins(host: OppiPinsHost): void {
  served = host;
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
