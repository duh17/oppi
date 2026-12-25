// The addresses of Roam's page, read exactly as its own router reads them (`routeOf` in its `route.ts`, which no plugin gets):
// each step decoded, empty ones dropped. What the guard (`guard.ts`) lets through is judged by this reading alone.

import { ThingPage } from "./contract.ts";

/** What an address names. `face`: which app or view draws it, `settings` for the settings of it. */
export type Named = {
  /** An arrival address (`/at/…`), which Roam replaces by the full one. */
  readonly at: boolean;
  readonly workspace: string;
  /** Undefined for the place itself. `other`: a person or a group in it. */
  readonly thing: string | "other" | undefined;
  readonly settings: boolean;
  readonly piece: readonly string[];
  readonly query: URLSearchParams;
};

/** Undefined for an address of Roam's that names no place (home, the plugins' page), and for one it doesn't read. */
export function named(address: string): Named | undefined {
  const { pathname, search } = new URL(address, "http://page");
  // As Roam does: a path that begins with two slashes names another host.
  const url = new URL(pathname + search, "http://page");
  let steps: string[];
  try {
    steps = url.pathname.split("/").filter((step) => step !== "").map(decodeURIComponent);
  } catch {
    return undefined;
  }
  const at = steps[0] === "at";
  if (at) steps.shift();
  if (steps.shift() !== "w") return undefined;
  const end = steps.findIndex((step) => ["t", "p", "g", "settings", "-"].includes(step));
  const workspace = (end < 0 ? steps : steps.slice(0, end)).at(-1);
  if (workspace === undefined) return undefined;
  let rest = end < 0 ? [] : steps.slice(end);
  let thing: Named["thing"];
  if (["t", "p", "g"].includes(rest[0] ?? "")) {
    thing = rest[0] === "t" ? rest[1] : "other";
    if (rest[1] === undefined) return undefined;
    rest = rest.slice(2);
  }
  const settings = rest[0] === "settings";
  if (settings) rest = rest.slice(1);
  if (rest.length > 0 && rest[0] !== "-") return undefined;
  return { at, workspace, thing, settings, piece: rest.slice(1), query: url.searchParams };
}

/** The step of a thing's address in this page that shows its settings. */
export const SETTINGS = "~settings";

/** The address of thing `thing` in this page, at `piece` of its view. */
export const thingAddress = (workspace: string, thing: string, piece: readonly string[] = []): string =>
  `/at/w/${encodeURIComponent(workspace)}/t/${encodeURIComponent(thing)}${piece.length > 0 ? `/-/${piece.map(encodeURIComponent).join("/")}` : ""}?app=${ThingPage}`;

/** Whether `address` shows one of the things `here`, of place `place`, in this page, and nothing over it. */
export function shows(address: string, place: string, here: readonly string[]): boolean {
  const to = named(address);
  if (to?.workspace !== place || to.thing === undefined || !here.includes(to.thing)) return false;
  if (["view", "modal"].some((name) => to.query.has(name))) return false;
  // `from`: a link made in this page, before Roam wrote the page's app into it.
  return to.settings ? to.at && to.query.get("from") === ThingPage : to.query.get("app") === ThingPage || (to.at && to.query.get("from") === ThingPage);
}
