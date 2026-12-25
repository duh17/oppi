// One thing's own Roam page as the app shows it: the app of that name, and what its page asks of the server. Data only: the
// page and the server load it. What page and app say to each other is in `host.ts`.

import { method, nul, obj, Server, str, ThingId, union, WorkspaceId } from "@earendil-works/pi-roam/v1";
import { oppiMobile } from "../plugin.ts";

/** The app that draws one thing alone, which no list of apps offers. */
export const ThingPage = oppiMobile.app("thing");

export const PageLinks = oppiMobile.remote("page-links", {
  version: 1,
  params: {},
  hostAddress: () => Server(),
  admission: obj({}),
  methods: {
    /** The app's own link to a chat or a project its caller may see. */
    place: method(obj({ workspace: WorkspaceId }), str()),
    /** The same to a thing that lives elsewhere than in place `from`; null for one that lives there. */
    thing: method(obj({ thing: ThingId, from: WorkspaceId }), union([str(), nul()])),
  },
});

/** Where the page keeps, for its web view, the place it was opened in (`guard.ts`). */
export const HELD = "oppi.mobile.page";
/**
 * In the head of each of Roam's pages, before anything is drawn: hides the one the app opened, or had, until `guard.ts` shows
 * it. It does nothing where no app is, nor in a web view without the Navigation API: there Roam says that it is too old, and
 * starts no plugin.
 */
export const HEAD_SCRIPT = `(() => {
  try {
    if (!globalThis.webkit?.messageHandlers?.piHost || !("navigation" in window)) return;
    if (sessionStorage.getItem(${JSON.stringify(HELD)}) === null && new URLSearchParams(location.search).get("app") !== ${JSON.stringify(ThingPage)}) return;
    document.documentElement.style.setProperty("display", "none", "important");
  } catch {}
})();`;
