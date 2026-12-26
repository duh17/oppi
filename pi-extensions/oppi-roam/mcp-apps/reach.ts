// What a view says its page may reach on the internet (`_meta.ui.csp`). The app makes the page's policy from it, and asks the
// person by it, so one entry that isn't plainly a place on the internet refuses the whole page.

import type { JsonRecord } from "../core/oppi.js";
import { isRecord } from "./client.ts";

const REACH_MAX = 30;
const HOST = /^(?=.{1,253}$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$/;
/** Names that lead into somebody's own network (RFC 6761, 6762, 8375, and what routers, companies and Tailscale use). */
const PRIVATE = ["localhost", "localdomain", "local", "internal", "intranet", "private", "corp", "home", "lan", "arpa", "test", "ts.net"];
const isIn = (host: string, zone: string) => host === zone || host.endsWith(`.${zone}`);

/** Why a page may not reach `entry`; undefined when it may. `own`: the names this Pi answers to. `sockets`: `wss:` is one too. */
export function reachProblem(entry: unknown, own: readonly string[], sockets = false): string | undefined {
  const shown = `“${String(entry).slice(0, 100)}”`;
  const [, scheme, wild, host = "", port] = (typeof entry === "string" && /^(https|wss):\/\/(\*\.)?([^/:?#@\s]+)(?::([1-9]\d{0,4}))?$/.exec(entry)) || [];
  if (!HOST.test(host) || Number(port ?? 443) > 65_535 || (scheme === "wss" && !sockets)) return `${shown} is no address of a website`;
  if (PRIVATE.some((zone) => isIn(host, zone))) return `${shown} is a name of a private network`;
  if (own.some((name) => (wild ? isIn(name, host) : name === host))) return `${shown} leads to this Pi`;
  return undefined;
}

/** Why a page with `ui`, the `_meta.ui` of its resource, isn't shown; undefined when it may be. */
export function policyProblem(ui: unknown, own: readonly string[]): string | undefined {
  if (ui === undefined || ui === null) return undefined;
  const csp = isRecord(ui) ? (ui.csp ?? {}) : undefined;
  if (!isRecord(csp)) return "what it says of itself can't be read";
  const listOf = (name: keyof JsonRecord): unknown[] | undefined => (csp[name] === undefined ? [] : Array.isArray(csp[name]) ? (csp[name] as unknown[]) : undefined);
  const [connect, resource, frames, bases] = ["connectDomains", "resourceDomains", "frameDomains", "baseUriDomains"].map(listOf);
  if (!connect || !resource || !frames || !bases) return "what it says of itself can't be read";
  if (frames.length > 0) return "it wants to show other websites in itself";
  if (bases.length > 0) return "it wants its links to start somewhere else";
  if (connect.length + resource.length > REACH_MAX) return `it wants to reach more than ${REACH_MAX} addresses`;
  for (const entry of connect) if (reachProblem(entry, own, true)) return reachProblem(entry, own, true);
  for (const entry of resource) if (reachProblem(entry, own)) return reachProblem(entry, own);
  return undefined;
}
