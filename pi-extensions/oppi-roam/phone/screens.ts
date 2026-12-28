// `WS /screens/stream`, Oppi's socket for pages its host draws, answered with Roam's places and items (`capabilities.places`).
// Each page is read as the signed-in person in a run of its own, which ends with its watch and starts again when Roam
// lets go of what it holds: a plugin's reload, a new contract, a kind catching up. Values are sent whole: a page is a few
// kilobytes, and a document's content never travels here.

import { type Ctx, type Host, type PiRoamPrincipal, reportError, sleep, withAbortSignal } from "@earendil-works/pi-roam/v1";
import type { HttpRequest, WebSocketHandle } from "@earendil-works/pi-roam/v1/server";
import { AiSharingRequiredError, type JsonRecord, sharingRefusal } from "../core/oppi.js";
import { accessScreen } from "./access.ts";
import { archiveAct, archiveScreen } from "./archive.ts";
import { placeAct, placeScreen } from "./defaults.ts";
import { isGone, type Page } from "./follow.ts";
import { itemPage } from "./items.ts";
import { placePage, treePage } from "./places.ts";
import { settingsScreen, textPage, type Texts } from "./project-settings.ts";
import { renewalOf, sendFrame } from "./socket.ts";
import { followLive, ownPage, viewPage } from "./view-pages.ts";
import { byOrder, CHAT_INDEX_ID, type Checked, DRAWS_PILLS, isInChat, type Own, SIDEBAR_INDEX_ID, viewsFor, type ViewsNow } from "./views.ts";

const VERSION = 1;
/** A long list open to its end is a watch for each part of it. */
const MAX_WATCHES = 64;
/** Between two runs of a page; twice as long after each more that fails once the app heard of it, up to `RARELY_MS`. */
const AGAIN_MS = 250;
const RARELY_MS = 30_000;
/** Runs that told nothing before the app hears of it. */
const FAILED_TRIES = 8;
/** Built-in entries that only ever serve `scope: "server"`. */
const SERVER_ONLY: ReadonlySet<unknown> = new Set(["oppi.places", "oppi.place", "oppi.place.page", "oppi.item", SIDEBAR_INDEX_ID]);

/** What the pages need of the plugin. */
export type Screens = Texts & {
  readonly host: Pick<Host<PiRoamPrincipal>, "root">;
  readonly views: ViewsNow;
  /** This Pi's fingerprint, for its links. */
  readonly server: () => string | undefined;
};

type Resolved = { readonly page: Page; readonly session?: string } | { readonly ended: "gone" | "unsupported" };

/** How long an index waits for what a plugin tells first, so that its rows come at once. */
const FIRST_MS = 1_000;

/**
 * An index the app watches where the rows or pills of views stand: an item for each view of `place` that has something to
 * say, `chat`'s or the sidebar's. `live`: with other plugins'. It goes on while views change, and starts anew with ours.
 */
function indexPage(place: "chat.pill" | "sidebar", chat: string | undefined, live: boolean, screens: Screens): Page {
  const here = () => [...screens.views.value.values()].filter(({ places, own }) => places.has(place) && (own && chat !== undefined ? true : live)).sort(byOrder);
  /** One of ours in a chat says it on its page; in the sidebar all tell it alike. */
  const bySummary = ({ own }: Checked) => own !== undefined && chat !== undefined;
  return async (ctx, tell) => {
    const over = new AbortController();
    const running = AbortSignal.any([over.signal, ...(ctx.abortSignal ? [ctx.abortSignal] : [])]);
    const items = new Map<string, JsonRecord | undefined>();
    const awaited = new Set<string>();
    const others = new Map<string, { readonly view: Checked; readonly end: AbortController }>();
    const itemOf = (view: Checked, more: JsonRecord): JsonRecord => ({
      title: view.title,
      symbol: view.icon,
      ...more,
      kind: "item",
      id: view.id,
      // Without `server`: an app takes such a link for a view of this chat only as long as it names none.
      ...(chat === undefined ? {} : { link: `oppi://panel?session=${encodeURIComponent(chat)}&id=${encodeURIComponent(view.id)}` }),
    });
    const emit = () => {
      if (awaited.size > 0) return;
      tell({ title: chat === undefined ? "Sidebar" : "Chat", sections: [{ id: "views", rows: here().flatMap(({ id }) => items.get(id) ?? []) }] });
    };
    const told = (view: Checked, item: JsonRecord | undefined) => {
      items.set(view.id, item);
      awaited.delete(view.id);
      emit();
    };
    let asking: NodeJS.Timeout | undefined;
    let turn = 0;
    /** Starts what is new and ends what is gone or no more this person's. The item of one that is another stays until that has told. */
    const sync = async () => {
      const mine = (turn += 1);
      const now = await viewsFor(screens.views, here().filter((view) => !bySummary(view)), ctx);
      // Changed again meanwhile.
      if (mine !== turn || running.aborted) return;
      awaited.delete("");
      for (const [id, { view, end }] of others) {
        if (now.includes(view)) continue;
        end.abort();
        others.delete(id);
        awaited.delete(id);
        if (!now.some((each) => each.id === id)) items.delete(id);
      }
      for (const view of now) {
        if (others.has(view.id)) continue;
        const end = new AbortController();
        others.set(view.id, { view, end });
        if (view.live === undefined) {
          items.set(view.id, itemOf(view, {}));
          continue;
        }
        awaited.add(view.id);
        void followLive(view, chat, screens, ctx.principal as PiRoamPrincipal, withAbortSignal(AbortSignal.any([end.signal, running]), ctx), (live) => told(view, live === null ? undefined : itemOf(view, live as JsonRecord)));
      }
      emit();
      setTimeout(() => {
        if (running.aborted || awaited.size === 0) return;
        awaited.clear();
        emit();
      }, FIRST_MS).unref();
    };
    try {
      const left = new Promise<void>((resolve) => running.addEventListener("abort", () => resolve(), { once: true }));
      const mine = here().flatMap((view) => {
        if (!bySummary(view)) return [];
        awaited.add(view.id);
        return [ownPage(view, "list", [], chat)(ctx, ({ summary }) => told(view, summary === undefined ? undefined : itemOf(view, summary as JsonRecord)), 0)];
      });
      const ended = Promise.race([...mine, left]);
      // One may fail while the views are still asked for, or once that failed: unheard, it would end Roam.
      ended.catch(() => {});
      const watch = await screens.views.watch(ctx);
      const trouble = (error: unknown) => {
        if (!running.aborted) reportError("oppi.mobile: an index of views", error, ctx);
      };
      // Until it is known which there are for them.
      awaited.add("");
      watch.start(async () => void sync().catch(trouble));
      void sync().catch(trouble);
      // Whom one is for may be another without a word.
      asking = setInterval(() => here().some(({ own, isFor }) => !own && isFor) && void sync().catch(trouble), screens.views.askedEvery);
      await ended;
    } finally {
      clearInterval(asking);
      over.abort();
    }
  };
}

/** Whether `view` can be opened in `scope`. */
const opensIn = ({ places }: Checked, scope: string): boolean =>
  scope === "server" ? places.has("sidebar") || places.has("settings") : scope.startsWith("workspace:") ? places.has("project") : isInChat({ places });

function resolvePage(frame: JsonRecord, screens: Screens): Resolved {
  const scope = typeof frame.scope === "string" ? frame.scope : "";
  const entryId = String(frame.entry ?? "");
  const page = String(frame.page ?? "");
  const draws: readonly unknown[] = Array.isArray(frame.draws) ? frame.draws : [];
  const isServer = scope === "server";
  const session = scope.startsWith("session:") ? scope.slice("session:".length) : undefined;
  const project = scope.startsWith("workspace:") ? scope.slice("workspace:".length) : undefined;
  if (isServer) {
    if (entryId === "oppi.places") return page === "tree" ? { page: treePage(screens, draws) } : { ended: "gone" };
    if (entryId === "oppi.place") return { page: placePage(page, screens) };
    if (entryId === "oppi.place.page") {
      const found = archiveScreen(page, screens.server()) ?? settingsScreen(page, screens, draws) ?? accessScreen(page) ?? placeScreen(page, screens, draws);
      return found ? { page: found } : { ended: "gone" };
    }
    if (entryId === "oppi.item") return { page: textPage(page, draws, screens) ?? itemPage(page, draws, screens) };
    if (entryId === CHAT_INDEX_ID) return { ended: "unsupported" };
    if (entryId === SIDEBAR_INDEX_ID) return page === "list" ? { page: indexPage("sidebar", undefined, true, screens) } : { ended: "gone" };
  } else if (project === undefined) {
    if (session === undefined) return { ended: "unsupported" };
    if (!session) return { ended: "gone" };
    if (SERVER_ONLY.has(entryId)) return { ended: "unsupported" };
    if (entryId === CHAT_INDEX_ID) {
      return page === "list" ? { page: indexPage("chat.pill", session, draws.includes(DRAWS_PILLS), screens), session } : { ended: "gone" };
    }
  }
  const view = screens.views.value.get(entryId);
  if (view !== undefined && !opensIn(view, scope)) return { ended: "unsupported" };
  const found = viewPage(entryId, page, draws, screens.views, { ...(session === undefined ? {} : { chat: session }), ...(project === undefined ? {} : { project }) });
  return found ? { page: found, ...(session ? { session } : {}) } : { ended: "gone" };
}

type Action = { readonly id: string; readonly values?: JsonRecord };
type Button = {
  readonly kind?: string;
  readonly id: string;
  readonly action?: Action | string;
  readonly actions?: readonly Action[];
  readonly counts?: readonly { readonly rows?: readonly Button[] }[];
};

export async function screensSocket(socket: WebSocketHandle, _request: HttpRequest, ctx: Ctx, screens: Screens): Promise<void> {
  type Watch = AbortController & { readonly entry: string; readonly page: string; readonly session?: string; shown?: JsonRecord };
  const watches = new Map<string, Watch>();
  const send = (frame: JsonRecord) => sendFrame(socket, frame);
  const unwatch = (watch: string) => {
    watches.get(watch)?.abort();
    watches.delete(watch);
  };
  const principal = ctx.principal as PiRoamPrincipal;
  const show = async (watch: string, page: Page, own: Watch) => {
    const { signal } = own;
    const watched = withAbortSignal(signal, ctx);
    // Also the socket's own end, which Roam says before the socket's `close`: from then on everything below rejects at
    // once, so a loop that went on would never let that event, or anything else in Roam, have its turn.
    const over = () => watched.abortSignal?.aborted === true;
    let last = "";
    for (let tries = 0; !over(); tries += 1) {
      const tell = (value: JsonRecord) => {
        tries = -1;
        const words = JSON.stringify(value);
        if (over() || words === last) return;
        last = words;
        own.shown = value;
        send({ type: "value", watch, value });
      };
      try {
        await screens.host.root((own) => page(own, tell, tries), watched, { principal });
      } catch (error) {
        if (over()) return;
        if (isGone(error)) {
          unwatch(watch);
          return send({ type: "ended", watch, reason: "gone" });
        }
        if (tries === FAILED_TRIES) {
          reportError("oppi.mobile: a page", error, ctx);
          send({ type: "failed", watch, message: "Pi Roam can't show this now." });
          // The app shows the failure now, so the same value is news to it.
          last = "";
        }
      }
      const wait = Math.min(RARELY_MS, AGAIN_MS * 2 ** Math.max(0, tries - FAILED_TRIES));
      await sleep(wait, watched).catch(() => {});
    }
  };
  /** Runs a tap on a page the phone has open. */
  const act = async (frame: JsonRecord, open: Watch, run: NonNullable<Own["act"]>): Promise<JsonRecord> => {
    const fields = Array.isArray(frame.values) ? (frame.values as { field: string; value: unknown }[]) : [];
    const typed = Object.fromEntries(fields.map(({ field, value }) => [String(field), value]));
    const action = String(frame.action);
    // A row's button names its values on the page as it was sent; the app sends only the row.
    const rows = ((open.shown?.sections as { rows: Button[] }[] | undefined) ?? []).flatMap((section) =>
      section.rows.flatMap((row) =>
        row.kind === "counts" && Array.isArray(row.counts) ? row.counts.flatMap((count) => count.rows ?? []) : [row],
      ),
    );
    const row = rows.find(({ id }) => id === frame.row);
    const button = [row?.action, ...(row?.actions ?? [])].find((each) => typeof each === "object" && each.id === action);
    const values = { ...typed, ...(typeof button === "object" ? button.values : {}) };
    const tap = {
      page: open.page,
      action,
      ...(open.session ? { session: open.session } : {}),
      ...(row ? { row: row.id } : {}),
      ...(frame.sharing === undefined ? {} : { sharing: frame.sharing }),
      ...(typeof frame.row === "string" ? { tapped: frame.row } : {}),
      values,
    };
    return { ...(await screens.host.root((own) => run(tap, own), ctx, { principal })) };
  };
  const receive = (frame: JsonRecord) => {
    const watch = String(frame.watch);
    if (frame.type === "act") {
      const call = String(frame.call);
      const open = watches.get(watch);
      const run = open?.entry === "oppi.place.page" ? (archiveAct(open.page) ?? placeAct(open.page, screens)) : screens.views.value.get(open?.entry ?? "")?.own?.act;
      // A pull asks to read the source again. A page here is what Roam says now, and tells each change by itself.
      if (open !== undefined && frame.action === "refresh") return send({ type: "result", call, ok: true });
      if (open === undefined || run === undefined) return send({ type: "result", call, ok: false, message: "This page is read-only." });
      return void act(frame, open, run)
        .then((done) => send({ ...done, type: "result", call, ok: true }))
        .catch((error: unknown) => {
          const { error: message, ...required } = error instanceof AiSharingRequiredError ? sharingRefusal(error) : { error: error instanceof Error ? error.message : String(error) };
          send({ type: "result", call, ok: false, message, ...required });
        });
    }
    if (frame.type !== "watch" && frame.type !== "unwatch") return;
    unwatch(watch);
    if (frame.type === "unwatch") return;
    if (frame.v !== VERSION) return send({ type: "ended", watch, reason: "unsupported" });
    const resolved = resolvePage(frame, screens);
    if ("ended" in resolved) return send({ type: "ended", watch, reason: resolved.ended });
    if (watches.size >= MAX_WATCHES) return send({ type: "failed", watch, message: "Too many open screens" });
    const own = Object.assign(new AbortController(), {
      entry: String(frame.entry),
      page: String(frame.page),
      ...(resolved.session ? { session: resolved.session } : {}),
    });
    watches.set(watch, own);
    show(watch, resolved.page, own).catch((error: unknown) => reportError("oppi.mobile: a page", error, ctx));
  };
  socket.on("message", (raw: unknown) => {
    // A closed socket still delivers what its phone sends until the phone answers the close: none of it counts.
    if (socket.readyState !== socket.OPEN || renewalOf(raw) !== undefined) return;
    try {
      receive(JSON.parse(String(raw)) as JsonRecord);
    } catch {
      // No frame of the app's. Thrown on, it would end Roam.
    }
  });
  socket.once("close", () => {
    for (const watch of [...watches.keys()]) unwatch(watch);
  });
}
