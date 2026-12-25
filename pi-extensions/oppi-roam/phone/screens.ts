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
import { CHAT_INDEX_ID, type PhoneEntry } from "./part-pages.ts";
import { isGone, type Page } from "./follow.ts";
import { itemPage } from "./items.ts";
import { placePage, treePage } from "./places.ts";
import { settingsScreen, textPage, type Texts } from "./project-settings.ts";
import { renewalOf, sendFrame } from "./socket.ts";

const VERSION = 1;
/** A long list open to its end is a watch for each part of it. */
const MAX_WATCHES = 64;
/** Between two runs of a page; twice as long after each more that fails once the app heard of it, up to `RARELY_MS`. */
const AGAIN_MS = 250;
const RARELY_MS = 30_000;
/** Runs that told nothing before the app hears of it. */
const FAILED_TRIES = 8;
/** Built-in entries that only ever serve `scope: "server"`. */
const SERVER_ONLY: ReadonlySet<unknown> = new Set(["oppi.places", "oppi.place", "oppi.place.page", "oppi.item"]);

/** What the pages need of the plugin. */
export type Screens = Texts & {
  readonly host: Pick<Host<PiRoamPrincipal>, "root">;
  readonly entries: () => readonly PhoneEntry[];
  /** This Pi's fingerprint, for its links. */
  readonly server: () => string | undefined;
};

type Resolved = { readonly page: Page; readonly session?: string } | { readonly ended: "gone" | "unsupported" };

/** The chat index (`oppi.chat`) for `session`: each live chat entry's summary as an item row opening it. */
function chatIndexPage(session: string, entries: readonly PhoneEntry[]): Page {
  const ordered = [...entries].sort((a, b) => a.order - b.order || a.id.localeCompare(b.id));
  return async (ctx, tell, tries) => {
    const items = new Map<string, JsonRecord | undefined>();
    const emit = () => {
      if (items.size < ordered.length) return;
      const rows = ordered.flatMap((entry) => {
        const item = items.get(entry.id);
        return item ? [item] : [];
      });
      tell({ title: "Chat", sections: [{ id: "views", rows }] });
    };
    const runs = ordered.map((entry) => {
      const first = entry.page("list", session);
      if (first === undefined) {
        items.set(entry.id, undefined);
        return Promise.resolve();
      }
      return first(
        ctx,
        (value) => {
          const summary = value.summary as JsonRecord | undefined;
          items.set(
            entry.id,
            summary === undefined
              ? undefined
              : {
                  kind: "item",
                  id: entry.id,
                  title: summary.title ?? entry.title,
                  ...(summary.subtitle !== undefined ? { subtitle: summary.subtitle } : {}),
                  symbol: summary.symbol ?? entry.icon,
                  ...(summary.status !== undefined ? { status: summary.status } : {}),
                  ...(summary.since !== undefined ? { since: summary.since } : {}),
                  ...(summary.progress !== undefined ? { progress: summary.progress } : {}),
                  ...(summary.tallies !== undefined ? { tallies: summary.tallies } : {}),
                  // Without `server`: an app takes such a link for a view of this chat only as long as it names none.
                  link: `oppi://panel?session=${encodeURIComponent(session)}&id=${encodeURIComponent(entry.id)}`,
                },
          );
          emit();
        },
        tries,
      );
    });
    emit();
    await Promise.all(runs);
  };
}

function resolvePage(frame: JsonRecord, screens: Screens): Resolved {
  const scope = typeof frame.scope === "string" ? frame.scope : "";
  const entryId = String(frame.entry ?? "");
  const page = String(frame.page ?? "");
  const draws: readonly unknown[] = Array.isArray(frame.draws) ? frame.draws : [];
  const entries = screens.entries();
  if (scope === "server") {
    if (entryId === "oppi.places") return page === "tree" ? { page: treePage(screens, draws) } : { ended: "gone" };
    if (entryId === "oppi.place") return { page: placePage(page, screens) };
    if (entryId === "oppi.place.page") {
      const found = archiveScreen(page, screens.server()) ?? settingsScreen(page, screens) ?? accessScreen(page) ?? placeScreen(page, screens, draws);
      return found ? { page: found } : { ended: "gone" };
    }
    if (entryId === "oppi.item") return { page: textPage(page, draws, screens) ?? itemPage(page, draws, screens) };
    if (entryId === CHAT_INDEX_ID) return { ended: "unsupported" };
    const entry = entries.find(({ id }) => id === entryId);
    if (entry === undefined) return { ended: "gone" };
    if (entry.at === "chat") return { ended: "unsupported" };
    const found = entry.page(page, undefined, draws);
    return found ? { page: found } : { ended: "gone" };
  }
  if (scope.startsWith("session:")) {
    const session = scope.slice("session:".length);
    if (!session) return { ended: "gone" };
    if (SERVER_ONLY.has(entryId)) return { ended: "unsupported" };
    const chatEntries = entries.filter(({ at }) => at === "chat");
    if (entryId === CHAT_INDEX_ID) {
      if (chatEntries.length === 0 || page !== "list") return { ended: "gone" };
      return { page: chatIndexPage(session, chatEntries), session };
    }
    const entry = entries.find(({ id }) => id === entryId);
    if (entry === undefined) return { ended: "gone" };
    if (entry.at !== "chat") return { ended: "unsupported" };
    const found = entry.page(page, session, draws);
    return found ? { page: found, session } : { ended: "gone" };
  }
  return { ended: "unsupported" };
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
  const act = async (frame: JsonRecord, open: Watch, run: NonNullable<PhoneEntry["act"]>): Promise<JsonRecord> => {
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
      const run = open?.entry === "oppi.place.page" ? (archiveAct(open.page) ?? placeAct(open.page, screens)) : screens.entries().find(({ id }) => id === open?.entry)?.act;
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
