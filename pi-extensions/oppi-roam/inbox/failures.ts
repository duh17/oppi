// A failed session of the person's in the Inbox, on the phone and on Roam's page, beside the alert for it (`due.ts`): from
// when it lasts until the session works again or they opened it.

import { type Ctx, type Host, type NativeWatchable, type PersonId, type PiRoamPrincipal, Request, type RequestId, type SessionId, sleep, withAbortSignal, withTicks, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { raiseAsServer, Things } from "@earendil-works/pi-roam/v1/server";
import { SessionHere, type SessionSummary } from "@earendil-works/pi-roam/v1/sessions";
import { isGone, keep, refused } from "../phone/follow.ts";
import type { PairedPhone } from "../phone/phones.ts";
import { errorOf, openSessions } from "../phone/places.ts";
import { sessionAt } from "../phone/session.ts";
import { cut } from "../phone/text.ts";
import { SessionFailed } from "./failed-request.ts";
import { type atMost, lasting, over, READ_MS } from "./lasting.ts";
import { readRequest } from "./requests.ts";
import { quoted } from "./seen.ts";
import type { AlertStore, Attended } from "./store.ts";
import { lookAt, whoseIs } from "./whose.ts";

type Needs = {
  readonly store: AlertStore;
  readonly host: Pick<Host<PiRoamPrincipal>, "root">;
  readonly phones: NativeWatchable<readonly PairedPhone[] | undefined>;
  readonly changed: NativeWatchable<object> & { set(value: object): void };
  /**
   * `quiet`: how long a session must stay failed. `looking`: how long an open chat must stay so, and a page be away, before
   * either says that the person looks.
   */
  readonly pace: { readonly quiet: number; readonly looking: number };
  /** For what may start sessions' processes: shared with the alerts of failures, so that many at once don't start as many. */
  readonly reading: ReturnType<typeof atMost>;
};

const NAME_MAX = 80;

/** Attends to each session of `person`'s (`ctx`) that fails from the first time on, until `ctx` ends. */
export async function watchFailures(needs: Needs, person: PersonId, ctx: Ctx): Promise<void> {
  const { store, host, changed } = needs;
  const since = store.watchedSince(person);
  const sessions = await openSessions(ctx);
  const running = new Map<string, AbortController>();
  /** Whether `failure` is still how things stand; a session past the newest ones is taken to be. */
  const stands = ({ session, touchedAt }: Attended) => {
    const row = sessions.value.rows.find((each) => each.row === session);
    return row === undefined || (row.touchedAt === touchedAt && (row.summary as SessionSummary | null)?.run === "failed");
  };
  await keep([sessions, changed], ctx, () => {
    const now = sessions.value.rows.flatMap(({ row, touchedAt, summary }): [string, Attended][] => {
      const key = `${person} ${row} ${touchedAt}`;
      return (summary as SessionSummary | null)?.run === "failed" && touchedAt > since && store.attended[key] === undefined ? [[key, { person, session: row, touchedAt, at: Date.now() }]] : [];
    });
    // Those begun before an update or a restart go on.
    const begun = Object.entries(store.attended).filter(([, each]) => each.person === person && !each.over);
    for (const [key, failure] of [...begun, ...now]) {
      if (running.has(key)) continue;
      const stop = new AbortController();
      running.set(key, stop);
      const its = withAbortSignal(stop.signal, ctx) as Ctx;
      void lasting("a failed session", its, async () => {
        await host.root((own) => attend(needs, key, failure, () => stands(failure), own as Ctx), its, { principal: ctx.principal as PiRoamPrincipal });
        stop.abort();
      }).finally(() => running.delete(key));
    }
    return {};
  }, () => {});
}

type Note = (more: Partial<Attended>) => void;

/** Sees one failure through: waits whether it lasts, tells of it, and takes that back once it is over. */
async function attend(needs: Needs, key: string, seen: Attended, stands: () => boolean, ctx: Ctx): Promise<void> {
  const { store, host, pace, reading } = needs;
  let failure = store.attended[key] ?? seen;
  const note: Note = (more) => {
    failure = { ...failure, ...more };
    store.attend(key, failure);
  };
  try {
    if (failure.request === undefined) {
      await sleep(Math.max(0, failure.at + pace.quiet - Date.now()), ctx);
      if (!stands()) return note({ over: true });
      // In a scope of its own: what is read here keeps the session's process running until the scope ends.
      const theirs = await reading(() =>
        host.root((own) => tell(needs, failure, note, stands, own as Ctx), withAbortSignal(AbortSignal.timeout(READ_MS), ctx), { principal: ctx.principal as PiRoamPrincipal }),
      );
      if (!theirs) return note({ over: true });
    }
    await untilSeen(needs, failure, stands, ctx);
    if (failure.request !== undefined) await markSeen(failure.request, ctx);
    note({ over: true });
  } catch (error) {
    if (over(ctx) || (!refused(error) && !isGone(error))) throw error;
    // Archived, deleted, or not theirs to see any more. Roam closes what was asked there.
    note({ over: true });
  }
}

/** Puts `failure` into the Inbox, and notes it; whether the session may be the person's. */
async function tell({ host }: Needs, { person, session, touchedAt }: Attended, note: Note, stands: () => boolean, ctx: Ctx): Promise<boolean> {
  if ((await whoseIs(session, person, host, ctx, await lookAt(session, person, ctx))) === "another's") return false;
  const name = quoted(cut((await sessionAt(ctx, session)).info.value.name, NAME_MAX));
  const error = (await errorOf(session, ctx)) ?? "Its last run failed.";
  if (!stands()) return true;
  // One request for one failure, however often it is raised.
  const { request } = await host.root(async (root) =>
    raiseAsServer(
      await root.get(Things, {}),
      SessionFailed,
      {
        workspace: session as WorkspaceId,
        input: { session: name, error },
        why: "It stays stopped until somebody writes to it.",
        by: { kind: "plugin", plugin: "oppi.mobile" as never, name: "Oppi" },
        to: [person as PersonId],
        key: `failed:${touchedAt}`,
      },
      root,
    ), ctx);
  note({ request });
  return true;
}

/** Waits until `failure` no longer stands or the person opened the session, on a phone or on Roam's page. */
async function untilSeen({ phones, changed, pace }: Needs, { person, session }: Attended, stands: () => boolean, ctx: Ctx): Promise<void> {
  const sessions = await openSessions(ctx);
  const { list: here } = await ctx.get(SessionHere, { session: session as SessionId });
  const chats = () => (phones.value ?? []).filter((phone) => phone.person === person).flatMap(({ open }) => open.filter((socket) => socket.session === session));
  let timer: NodeJS.Timeout | undefined;
  const began = performance.now();
  /** The chats open on phones when this began: a phone in a pocket keeps them a while. */
  let before: ReadonlySet<unknown> | undefined;
  /** Since when no page of theirs shows it; undefined while one does. One left open says nothing, nor one that connects again. */
  let away: number | undefined = began;
  try {
    await keep([sessions, here, phones, changed], ctx, async () => {
      clearTimeout(timer);
      const now = performance.now();
      const open = chats();
      before ??= new Set(open);
      if (!stands() || open.some((chat) => !before!.has(chat))) return undefined;
      if (!here.value.rows.some((each) => each.person === person)) away ??= now;
      else if (away !== undefined && now - away >= pace.looking) return undefined;
      else away = undefined;
      if (open.length === 0) return {};
      const left = began + pace.looking - now;
      if (left <= 0) return (await Promise.all(open.map((chat) => chat.answers()))).includes(true) ? undefined : {};
      timer = setTimeout(() => {
        try {
          changed.set({});
        } catch {
          // This part ended while the timer ran.
        }
      }, left);
      return {};
    }, () => {});
  } finally {
    clearTimeout(timer);
  }
}

/**
 * Marks the entry of a failed session seen, for `ctx`'s person; nothing when it is closed already. Roam lets nobody but
 * the person answer a request, so this plugin does it as them.
 */
export async function markSeen(request: string, ctx: Ctx): Promise<void> {
  const view = await readRequest(request, ctx);
  if (view?.type !== SessionFailed.name || !view.canAnswer || view.youAnswered) return;
  await withTicks(await ctx.get(Request, { request: request as RequestId }), "respond")?.answer({ answer: { done: "Seen" } }, ctx);
}
