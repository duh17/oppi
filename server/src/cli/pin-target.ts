import { statSync } from "node:fs";
import { homedir } from "node:os";
import { join, relative, resolve } from "node:path";

import { decodePaneLink } from "../pane-link.js";
import type { PinRoute } from "../types.js";

/**
 * What `oppi pin add` was given: a route to pin, or a session id (or prefix) to resolve first,
 * with the path it named nothing at.
 */
export type PinTarget = { route: PinRoute } | { session: string; path: string };

/** A session id (a UUID) or a prefix of one long enough to name a session on purpose. */
function looksLikeSessionId(word: string): boolean {
  return /^[0-9a-f-]+$/i.test(word) && word.replace(/-/g, "").length >= 8;
}

function targetError(message: string): Error & { status: number; code: string } {
  return Object.assign(new Error(message), { status: 400, code: "pin_target_invalid" });
}

/**
 * The place `input` names, as a pin stores it. Checks only what decides the route: the server
 * validates the route and checks what is there (`POST /pins`), as it does for the app.
 *
 * - An `oppi://` pane link decodes by the server's `decodePaneLink`, normalized the way the app
 *   pins a link (`PaneRoute.pinTarget`): a file keeps no line, a folder no surrounding slashes.
 * - An `http(s)://` URL is a web page.
 * - A path (absolute, `~`, `.`, containing `/`, or anything that exists from `cwd`) in the home
 *   folder is a Home file or folder, by what is on disk now.
 * - A word of at least 8 hex characters (dashes allowed) is a session id or a unique prefix of
 *   one; any other word fails, so a typo never reads as a session.
 */
export function parsePinTarget(input: string, cwd: string, home = homedir()): PinTarget {
  const target = input.trim();
  if (!target) throw targetError("A pin target is required");
  if (/^oppi:/i.test(target)) return { route: linkRoute(target) };
  if (/^https?:\/\//i.test(target)) return { route: { kind: "browser", url: target } };
  const path =
    target === "~"
      ? home
      : target.startsWith("~/")
        ? join(home, target.slice(2))
        : resolve(cwd, target);
  if (/^[/~.]/.test(target) || target.includes("/") || exists(path)) {
    return { route: homeRoute(path, home) };
  }
  if (!looksLikeSessionId(target)) {
    throw targetError(`Nothing at ${path}, and ${target} is not a session id`);
  }
  return { session: target, path };
}

function exists(path: string): boolean {
  try {
    statSync(path);
    return true;
  } catch {
    return false;
  }
}

/** A Home file or folder pin for an absolute path; a pin names nothing outside the home folder. */
function homeRoute(path: string, home: string): PinRoute {
  const inHome = relative(home, path);
  if (inHome === ".." || inHome.startsWith("../") || inHome.startsWith("/")) {
    throw targetError(
      `${path} is outside the home folder; pin a workspace's file with its oppi://file?workspace=… link`,
    );
  }
  let info;
  try {
    info = statSync(path);
  } catch {
    throw targetError(`Nothing at ${path}`);
  }
  if (info.isDirectory()) {
    return { kind: "files", origin: "host", path: inHome ? `~/${inHome}` : null };
  }
  if (info.isFile()) return { kind: "file", origin: "host", path: `~/${inHome}`, line: null };
  throw targetError(`${path} is neither a file nor a folder`);
}

function linkRoute(link: string): PinRoute {
  const decoded = decodePaneLink(link);
  if (decoded === undefined) throw targetError(`${link} is not an oppi:// pane link`);
  if (!decoded.ok) {
    const { code, detail } = decoded.error;
    throw targetError(`${link} is invalid: ${code}${detail ? ` (${detail})` : ""}`);
  }
  if (decoded.link.server !== null) {
    throw targetError("The link names a server; pins are this server's, pin it without server=");
  }
  const route = decoded.link.route;
  switch (route.kind) {
    case "git":
    case "commit":
      throw targetError("Git and commit links open only; a pin never names them");
    case "thing":
      throw targetError("A thing's link opens only; a pin does not name it yet");
    case "file":
      return { ...route, line: null };
    case "files":
      return { ...route, path: folderPath(route.path) };
    default:
      return route;
  }
}

/** A folder path as a pin stores it: no slashes around it, and the root (null) when nothing is left. */
function folderPath(path: string | null): string | null {
  const trimmed = (path ?? "").replace(/^\/+|\/+$/g, "");
  return trimmed === "" || trimmed === "~" ? null : trimmed;
}
