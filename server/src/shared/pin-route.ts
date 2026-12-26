import { HttpStatusError } from "./http-status-error.js";
import { isRecord } from "./json-shape.js";

/**
 * What a pin opens: a pane route without its server (the list is the server's). Every field a
 * kind has is present, `null` where the link leaves it out.
 *
 * - `file` and `files` paths are relative to the workspace's checkout (a worktree's when
 *   `worktree` names one), to a session's copy, or, for `origin: "host"`, written `~/…` in the
 *   server's home folder; a `files` path of `null` is the root (the home folder for `host`).
 * - `browser` URLs are http or https, at most 2 KiB, with no user-info, and not loopback.
 * - Git and commit routes are links only; a pin never names them.
 */
export type PinRoute =
  | { kind: "sessions"; workspace: string | null }
  | { kind: "session"; id: string }
  | { kind: "thread"; id: string }
  | {
      kind: "file";
      origin: "workspace";
      workspace: string;
      worktree: string | null;
      path: string;
      line: number | null;
    }
  | { kind: "file"; origin: "host"; path: string; line: number | null }
  | { kind: "file"; origin: "session"; session: string; path: string; line: number | null }
  | { kind: "files"; workspace: string; path: string | null }
  | { kind: "files"; origin: "host"; path: string | null }
  /**
   * A chat's panel or a plugin view: a session's, a workspace's, or with neither the server's.
   * `page` is the view's page, `null` its first. A pin names a session's (`validatePinRoute`).
   */
  | {
      kind: "panel";
      session: string | null;
      workspace: string | null;
      id: string;
      page: string | null;
    }
  /** A session's internal URL in the app's viewer (`proc://bash-3`). */
  | { kind: "read"; session: string; url: string }
  | { kind: "browser"; url: string }
  /** A live stream's viewer (`oppi://stream/<name>`). */
  | { kind: "stream"; name: string }
  /**
   * One thing of a host with places (`oppi://thing/<id>`); an Oppi server has none and refuses it.
   * Such a host names it in `capabilities.pins.targets`, sends it only to an app that asks for
   * `/pins` with `draws=thing`, and never says its name: a `PUT` of any other app leaves it.
   */
  | { kind: "thing"; id: string };

export class PinsError extends HttpStatusError {}

const MAX_PIN_PATH_BYTES = 1024;
const MAX_PIN_NAME_BYTES = 256;
const MAX_PIN_URL_BYTES = 2048;

/** A live stream's name. */
export const LIVE_STREAM_NAME_PATTERN = /^[a-z0-9][a-z0-9-]{0,31}$/;

/**
 * A relative path of plain segments: no `.` or `..`, no empty segment, no controls, at most 1 KiB.
 * A trailing `/` is dropped. This is what keeps a pin inside its root before anything is read.
 */
export function plainRelativePath(path: string): string | null {
  const trimmed = path.endsWith("/") ? path.slice(0, -1) : path;
  if (!trimmed) return "";
  if (Buffer.byteLength(trimmed, "utf8") > MAX_PIN_PATH_BYTES) return null;
  // eslint-disable-next-line no-control-regex
  if (/[\u0000-\u001f\u007f]/.test(trimmed)) return null;
  const segments = trimmed.split("/");
  if (segments.some((segment) => !segment || segment === "." || segment === "..")) return null;
  return trimmed;
}

/** A home path as stored: `~` for the home folder itself, else `~/` and a plain relative path. */
function homePath(path: string): string | null {
  if (path === "~" || path === "~/") return "~";
  const rest = path.startsWith("~/") ? plainRelativePath(path.slice(2)) : null;
  return rest ? `~/${rest}` : null;
}

/** A session, workspace, worktree, or panel id: plain characters, at most 256 bytes. */
function isName(value: unknown): value is string {
  return (
    typeof value === "string" &&
    value.length > 0 &&
    Buffer.byteLength(value, "utf8") <= MAX_PIN_NAME_BYTES &&
    // eslint-disable-next-line no-control-regex
    !/[\u0000-\u001f\u007f]/.test(value)
  );
}

/** An internal URL a viewer pin may name (`proc://bash-3`): a scheme and an id, at most 256 bytes. */
function isInternalURL(value: unknown): value is string {
  return isName(value) && /^[a-z][a-z0-9+.-]*:\/\/\S+$/i.test(value);
}

/** Loopback as a URL parser leaves it: `localhost`, `*.localhost`, 127.0.0.0/8, `[::1]`. */
function isLoopbackHost(hostname: string): boolean {
  const host = hostname.toLowerCase().replace(/\.$/, "");
  if (host === "localhost" || host.endsWith(".localhost")) return true;
  if (/^127\.\d{1,3}\.\d{1,3}\.\d{1,3}$/.test(host)) return true;
  if (host === "[::1]") return true;
  // IPv4-mapped IPv6 of 127.0.0.0/8, which the parser writes in hex: [::ffff:7f00:1].
  return /^\[::ffff:7f[0-9a-f]{2}:[0-9a-f]{1,4}\]$/.test(host);
}

/**
 * A web page a pin may name, by the rules a browser link follows (the app's `PaneWebAddress`):
 * http or https, no user name or password, at most 2 KiB, and not loopback, which is a different
 * machine on each device.
 */
export function isPinnableURL(value: unknown): value is string {
  if (typeof value !== "string" || Buffer.byteLength(value, "utf8") > MAX_PIN_URL_BYTES) {
    return false;
  }
  try {
    const url = new URL(value);
    return (
      (url.protocol === "http:" || url.protocol === "https:") &&
      !url.username &&
      !url.password &&
      !isLoopbackHost(url.hostname)
    );
  } catch {
    return false;
  }
}

/**
 * The route a pin may store, in its one canonical form, or a 400. Every field of the kind must be
 * present (`null` where the link leaves it out) and no other. Paths stay inside their root: a
 * workspace or session path is plain and relative, a home path is `~` or `~/…` (never absolute).
 */
export function validatePinRoute(value: unknown): PinRoute {
  const bad = (what: string): never => {
    throw new PinsError(400, `A ${what}`);
  };
  if (!isRecord(value) || typeof value.kind !== "string") return bad("pin names a pane route");
  const v = value;
  const has = (...keys: string[]): boolean => {
    const own = Object.keys(v);
    return own.length === keys.length + 1 && keys.every((key) => key in v);
  };
  const nullable = (field: unknown): field is string | null => field === null || isName(field);
  const line = (field: unknown): field is number | null =>
    field === null || (Number.isSafeInteger(field) && (field as number) > 0);
  const relative = (field: unknown): string | null =>
    typeof field === "string" && !field.startsWith("~") ? plainRelativePath(field) : null;
  switch (v.kind) {
    case "sessions":
      if (!has("workspace") || !nullable(v.workspace))
        bad("sessions pin names a workspace or null");
      return { kind: "sessions", workspace: v.workspace as string | null };
    case "session":
    case "thread":
      if (!has("id") || !isName(v.id)) bad(`${v.kind} pin names a session id`);
      return { kind: v.kind, id: v.id as string };
    case "file": {
      if (!line(v.line)) bad("file pin's line is a positive number or null");
      const ln = v.line as number | null;
      if (v.origin === "workspace") {
        const path = relative(v.path);
        if (
          !has("origin", "workspace", "worktree", "path", "line") ||
          !isName(v.workspace) ||
          !nullable(v.worktree) ||
          !path
        ) {
          bad("workspace file pin names a path inside the checkout");
        }
        return {
          kind: "file",
          origin: "workspace",
          workspace: v.workspace as string,
          worktree: v.worktree as string | null,
          path: path as string,
          line: ln,
        };
      }
      if (v.origin === "host") {
        const path = typeof v.path === "string" ? homePath(v.path) : null;
        if (!has("origin", "path", "line") || !path || path === "~") {
          bad("Home file pin names a path inside ~/");
        }
        return { kind: "file", origin: "host", path: path as string, line: ln };
      }
      if (v.origin === "session") {
        const path = relative(v.path);
        if (!has("origin", "session", "path", "line") || !isName(v.session) || !path) {
          bad("session file pin names a path inside the session's copy");
        }
        return {
          kind: "file",
          origin: "session",
          session: v.session as string,
          path: path as string,
          line: ln,
        };
      }
      return bad("file pin's origin is workspace, host, or session");
    }
    case "files": {
      if ("origin" in v) {
        const path = v.path === null ? "~" : typeof v.path === "string" ? homePath(v.path) : null;
        if (!has("origin", "path") || v.origin !== "host" || !path) {
          bad("Home folder pin names ~ or a path inside ~/");
        }
        return { kind: "files", origin: "host", path: path === "~" ? null : (path as string) };
      }
      const path = v.path === null ? "" : relative(v.path);
      if (!has("workspace", "path") || !isName(v.workspace) || path === null) {
        bad("workspace folder pin names a path inside the workspace");
      }
      return { kind: "files", workspace: v.workspace as string, path: path || null };
    }
    case "panel": {
      // An app from before view links sends, and a list written then holds, `session` and `id`
      // alone. A pin names a session's panel or view: an app from before view links fails the
      // whole list on a panel pin without one.
      const legacy = has("session", "id");
      if (
        (!legacy && !has("session", "workspace", "id", "page")) ||
        !isName(v.session) ||
        !isName(v.id) ||
        (!legacy && (v.workspace !== null || !nullable(v.page)))
      ) {
        bad("panel pin names a session and a panel or view id");
      }
      return {
        kind: "panel",
        session: v.session as string,
        workspace: null,
        id: v.id as string,
        page: legacy ? null : (v.page as string | null),
      };
    }
    case "read":
      if (!has("session", "url") || !isName(v.session) || !isInternalURL(v.url)) {
        bad("read pin names a session and an internal URL");
      }
      return { kind: "read", session: v.session as string, url: v.url as string };
    case "browser":
      if (!has("url") || !isPinnableURL(v.url)) {
        bad("web page pin names an http or https URL that is not loopback, at most 2 KiB");
      }
      return { kind: "browser", url: v.url as string };
    case "stream":
      if (!has("name") || typeof v.name !== "string" || !LIVE_STREAM_NAME_PATTERN.test(v.name)) {
        bad("live stream pin names a stream: 1–32 lowercase letters, digits and hyphens");
      }
      return { kind: "stream", name: v.name as string };
    default:
      return bad("pin names a pane route");
  }
}
