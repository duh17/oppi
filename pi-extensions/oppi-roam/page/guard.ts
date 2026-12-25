// The one guard of a thing's page in the app. The app looks at its locks before it opens a place; so the page it opened shows
// the things of that place alone, and hands everything else back to it, unseen. Closed by default, in two halves:
//
// - No address: every move of the document is judged as it begins, whoever makes it (a link, a form, a plugin's `navigate`,
//   Roam's own redirect, the host bridge), and one that leads elsewhere is cancelled. Roam cancels no move of its page itself,
//   for its own ways back must land; those are left alone here too, and none leads out, for no such entry is ever made.
// - No picture: the document is hidden from its first line on (`HEAD_SCRIPT`) until the page draws such a thing (`web.tsx`).
//
// What it holds is the web view's, not the document's: a link that loads the page anew finds it still held. The app opens
// another place in another web view.

import { navigate, redirect } from "@earendil-works/pi-roam/v1/web";
import { HELD, ThingPage } from "./contract.ts";
import { appChannel } from "./host.ts";
import { named, SETTINGS, shows, thingAddress } from "./where.ts";

/** `here`: the things known to live in `place`: the one the app opened, and those the server said so of. `last`: the one that shows. */
type Held = { readonly place: string; readonly here: readonly string[]; readonly last: string };
/**
 * What the page was led to and doesn't show. `place`: the app's to open. `thing`: the server says where it lives. `up`: Roam went
 * on from the thing that shows, to where it was moved or up to `place`, as from one that is gone; but a link to its own project
 * from an open sheet looks the same. `nowhere`: nothing the app has.
 */
export type Wanted =
  | { readonly kind: "place"; readonly place: string }
  | { readonly kind: "thing"; readonly thing: string; readonly piece: readonly string[] }
  | { readonly kind: "up"; readonly thing: string; readonly place: string | undefined }
  | { readonly kind: "nowhere" };

let held: Held | undefined;
/** Whether this is the app's page. Never in a browser, nor in an app of Roam's own. */
export const isGuarded = (): boolean => held !== undefined;
export const isHere = (workspace: string, thing: string): boolean => held?.place === workspace && held.here.includes(thing);
export const openedPlace = (): string | undefined => held?.place;

const keep = (now: Held) => {
  held = now;
  sessionStorage.setItem(HELD, JSON.stringify(now));
};
const isShown = (address: string) => held !== undefined && shows(address, held.place, held.here);
const ofPage = (address: string) => URL.canParse(address, location.href) && new URL(address, location.href).origin === location.origin;

let drawn = false;
/** Shows the document while its address and what it draws are both of here, else hides all of it, what lies over the page too. */
const paint = (): void => {
  const { style } = document.documentElement;
  if (drawn && isShown(location.href)) style.removeProperty("display");
  else style.setProperty("display", "none", "important");
};
/** Whether the page draws a thing of here, or that there is none. */
export const draws = (ours: boolean): void => {
  drawn = ours;
  paint();
};

let queue: readonly Wanted[] = [];
const waiting = new Set<() => void>();
const tell = (now: readonly Wanted[]) => {
  queue = now;
  for (const each of waiting) each();
};
export const wanted = {
  now: () => queue,
  watch: (listener: () => void) => {
    waiting.add(listener);
    return () => void waiting.delete(listener);
  },
  done: (each: Wanted) => tell(queue.filter((other) => other !== each)),
};

/** Shows thing `thing`, which lives in the page's place. */
export function open(thing: string, piece: readonly string[]): void {
  if (held === undefined) return;
  if (!held.here.includes(thing)) keep({ ...held, here: [...held.here, thing] });
  navigate(thingAddress(held.place, thing, piece));
}

/** Says that the thing that showed isn't here any more: by the address that Roam goes on from no further. */
export const leaveIt = (): void => void (held && redirect(thingAddress(held.place, held.last)));

/** What `address`, which the page doesn't show, asks for. `instead`: written in place of where the page is, not a step from it. */
function wantedAt(address: string, instead: boolean, { last }: Held): Wanted {
  const to = named(address);
  if (to === undefined || to.thing === "other" || (to.thing === last && to.query.has("modal"))) return { kind: "nowhere" };
  const inPage = instead && !to.at && to.query.get("app") === ThingPage;
  if (to.thing === undefined) return inPage ? { kind: "up", thing: last, place: to.workspace } : { kind: "place", place: to.workspace };
  return inPage && to.thing === last ? { kind: "up", thing: last, place: undefined } : { kind: "thing", thing: to.thing, piece: to.settings ? [SETTINGS] : to.piece };
}
/** Hands on what `address` asks for. */
function refuse(address: string, instead: boolean): void {
  if (held === undefined) return;
  const to = wantedAt(address, instead, held);
  // Outside the move being judged. Each part of Roam's page that reads the address may make the same one: once is enough.
  queueMicrotask(() => queue.some((each) => JSON.stringify(each) === JSON.stringify(to)) || tell([...queue, to]));
}
/** The page is where it shows nothing: back to what showed last. */
function landed(): void {
  refuse(location.href, false);
  queueMicrotask(leaveIt);
}

/** Ends the guard that runs, which code of an older version of the plugin's may have started in this document. */
const GUARD = Symbol.for("oppi.mobile.page");
/** Takes the page if the app opened it, or had: from then on it is guarded for good. */
export function guard(): void {
  if (appChannel() === undefined) return;
  const kept = sessionStorage.getItem(HELD);
  const first = named(location.href);
  if (kept !== null) held = JSON.parse(kept) as Held;
  else if (first?.thing !== undefined && first.thing !== "other" && first.query.get("app") === ThingPage) keep({ place: first.workspace, here: [first.thing], last: first.thing });
  // An address of this page that shows nothing.
  else return void document.documentElement.style.removeProperty("display");
  paint();

  document.documentElement.dataset.oppiPage = "";
  // Newer code of the plugin's takes over from older, without a moment between.
  const running = globalThis as { [GUARD]?: () => void };
  running[GUARD]?.();
  const stop = new AbortController();
  const on = { signal: stop.signal, capture: true };
  navigation.addEventListener(
    "navigate",
    (event) => {
      const { url } = event.destination;
      if (event.navigationType === "traverse" || event.downloadRequest !== null || !ofPage(url) || isShown(url)) return;
      event.preventDefault();
      refuse(url, event.navigationType === "replace");
    },
    on,
  );
  navigation.addEventListener(
    "currententrychange",
    () => {
      const thing = named(location.href)?.thing;
      if (isShown(location.href) && thing !== undefined) keep({ ...held!, last: thing });
      else landed();
      paint();
    },
    on,
  );
  // Another window is this web view again, with a new document: for a file of Roam's, one without a guard.
  const elsewhere = (address: string) => {
    const { href, pathname, search } = new URL(address, location.href);
    if (isShown(href)) navigate(pathname + search);
    else refuse(href, false);
  };
  addEventListener(
    "click",
    (event) => {
      const link = event.composedPath().find((each) => each instanceof HTMLAnchorElement);
      if (link === undefined || held === undefined || link.hasAttribute("download") || !ofPage(link.href)) return;
      const here = ["", "_self"].includes(link.target.toLowerCase()) && !event.metaKey && !event.ctrlKey && !event.shiftKey;
      const nowhere = !isShown(link.href) && wantedAt(link.href, false, held).kind === "nowhere";
      if (here && !nowhere) return;
      event.preventDefault();
      // A sheet would close at it, for nothing.
      if (nowhere) event.stopImmediatePropagation();
      elsewhere(link.href);
    },
    on,
  );
  const openWindow = window.open;
  window.open = (url, ...rest) => {
    if (url === undefined || !ofPage(String(url))) return openWindow.call(window, url, ...rest);
    elsewhere(String(url));
    return null;
  };
  // Roam's command menu is there for a page a command of the thing's answers. The way up from that is a search over all of Roam.
  addEventListener(
    "keydown",
    (event) => {
      const field = event.target;
      if (event.key !== "Backspace" || !(field instanceof HTMLInputElement) || field.value !== "") return;
      const menu = field.closest("[data-command-menu]");
      if (menu === null || menu.querySelector('[data-command-chip="own"]') !== null) return;
      event.preventDefault();
      event.stopImmediatePropagation();
    },
    on,
  );
  running[GUARD] = () => {
    stop.abort();
    window.open = openWindow;
  };
  if (!isShown(location.href)) landed();
}
