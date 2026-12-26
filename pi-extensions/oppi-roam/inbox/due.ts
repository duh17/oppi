// What a person is to be told of now: requests that wait for them, and their sessions that answered
// or failed. Read from Roam as that person, whole each time: nothing is missed for not having listened, after a restart
// either, and what they answered or read meanwhile is no longer in it.

import { type Ctx, type Host, type PiRoamPrincipal, type SelectionRow } from "@earendil-works/pi-roam/v1";
import { ReadAt, type SessionSummary } from "@earendil-works/pi-roam/v1/sessions";
import { askOf } from "../ask/phone.ts";
import type { DevicePush, PushNotification, SessionPush } from "../core/oppi.js";
import { refused } from "../phone/follow.ts";
import { timeOf } from "../phone/new-devices.ts";
import type { Pairings } from "../phone/phones.ts";
import { errorOf } from "../phone/places.ts";
import { sessionAt } from "../phone/session.ts";
import { SessionFailed } from "./failed-request.ts";
import { askedIn, hidesSession, type Inbox, questionOf, sourceOf, waitingNow, whyOf } from "./requests.ts";
import type { Switch, Wanted } from "./store.ts";
import { lookAt, whoseIs } from "./whose.ts";

export type Due = {
  /** Its own for good: one key is told once. */
  readonly key: string;
  readonly at: number;
  /** The session or project it comes from, which may be private; undefined for a session Roam hides, which counts as one. */
  readonly from: string | undefined;
  /** The session whose open chat shows it; undefined for a request that no chat shows. */
  readonly chat: string | undefined;
  readonly request?: true;
  /** A failed session: many at once are told as one (`Alerts`). */
  readonly failure?: true;
  /**
   * News of the paired devices themselves: no switch turns it off, it goes at once and also to an open app, and its words
   * name a device and a time, nothing private. `about`: the device it tells of, which isn't told itself.
   */
  readonly security?: { readonly about?: string };
  /**
   * What the alert says; undefined when it is nothing for this person after all. In a scope of its own: what it holds of
   * a session keeps that session's worker running until the scope ends.
   */
  words(ctx: Ctx): Promise<Said | undefined>;
};
/**
 * What an alert says. `as`: another key it is told under, for the same news under another key later. A phone told of that
 * already isn't told again.
 */
export type Said = { readonly push: PushNotification; readonly as?: string };

/** Many sessions that failed at about the same time, as one alert: by their number alone. */
export const manyFailed = ({ sessionId, workspaceId }: SessionPush, count: number): PushNotification => ({
  event: "error",
  sessionId,
  ...(workspaceId ? { workspaceId } : {}),
  title: "Failed",
  body: `${count} sessions failed. Your Inbox lists them.`,
});

/** `words` without a word of its session's: only that something needs the person or has ended. */
export function wordless({ event, kind, sessionId, workspaceId }: SessionPush, { request }: Due): PushNotification {
  const [title, body] = request
    ? ["Needs you", "Something is waiting for you."]
    : event === "error"
      ? ["Failed", "A session's last run failed."]
      : ["Answered", "A session has answered."];
  return { event, ...(kind ? { kind } : {}), sessionId, ...(workspaceId ? { workspaceId } : {}), title, body };
}

/** An agent's notice in a private project, without a word of it. */
export const WORDLESS_NOTICE = { title: "Notice", body: "An agent has something for you to read." };

const WORDS_MAX = 200;
/** Fewer characters than this say nothing of a reason. */
const WHY_MIN = 20;
const clip = (words: string, max = WORDS_MAX) => {
  const line = [...words.replaceAll(/\s+/g, " ").trim()];
  return line.length > max ? `${line.slice(0, max - 1).join("")}…` : line.join("");
};
/** `question` and, on a line of its own, as much of `why` as fits after it. */
const withWhy = (question: string, why: string | undefined) => {
  const asked = clip(question);
  const room = WORDS_MAX - [...asked].length - 1;
  return why && room >= WHY_MIN ? `${asked}\n${clip(why, room)}` : asked;
};

/** What every alert of session `id` says of it; undefined when the person can't open it any more. */
export async function about(id: string, ctx: Ctx) {
  try {
    const { name, parent } = (await sessionAt(ctx, id)).info.value;
    return { sessionId: id, subtitle: clip(name), ...(parent ? { workspaceId: parent as string } : {}) };
  } catch (error) {
    if (refused(error)) return undefined;
    throw error;
  }
}

/** How long a session that fails again and again is one piece of news. */
const SPELL_MS = 10 * 60_000;

/** How late a push still says that a device was paired; the app's own page says it longer (`Devices.unseen`). */
const LATE_MS = 7 * 24 * 60 * 60_000;
/** What every paired phone hears of devices: one waits for a yes, one was paired; and one can approve, which it hears itself too, as its key may be a stranger's. */
export function devicesDue({ waiting, paired, approving }: Pairings, now = Date.now()): Due[] {
  const news = (key: string, at: number, push: DevicePush, about?: string): Due => ({ key, at, from: undefined, chat: undefined, security: about ? { about } : {}, words: async () => ({ push }) });
  return [
    ...waiting.map(({ id, deviceName, requestedAt }) =>
      news(`pairing:${id}`, requestedAt, { event: "pairing_approval", approvalId: id, title: "Approve New Device?", body: `${deviceName} wants to pair.` }),
    ),
    ...paired
      .filter(({ at }) => now - at < LATE_MS)
      .map(({ device, name, at }) => news(`paired:${device}`, at, { event: "device_enrolled", deviceId: device, title: "New Device Paired", body: `${name} was paired ${timeOf(at)}.` }, device)),
    ...approving
      .filter(({ at }) => now - at < LATE_MS)
      .map(({ device, name, at }) => news(`approving:${device}:${at}`, at, { event: "device_enrolled", deviceId: device, title: "Approvals Turned On", body: `${name} can approve requests for more rights since ${timeOf(at)}.` })),
  ];
}

type Sources = {
  readonly person: string;
  readonly wants: Partial<Record<Switch, Wanted>>;
  readonly sessions: readonly SelectionRow[];
  readonly host: Pick<Host<PiRoamPrincipal>, "root">;
};

/** The failed sessions `person` wants to hear of, the oldest first. `failedAt`: when the failure of a key was first seen, as Roam keeps no time of one. */
export function failuresDue({ person, wants, sessions, host, failedAt }: Sources & { readonly failedAt: (key: string) => number }): Due[] {
  if (wants.sessions === undefined) return [];
  const { since, working = [] } = wants.sessions;
  const due = sessions.flatMap(({ row, touchedAt, summary }): Due[] => {
    if ((summary as Partial<SessionSummary> | null)?.run !== "failed" || (touchedAt <= since && !working.includes(row))) return [];
    const key = `session:${row}:failed:${touchedAt}`;
    const words = async (ctx: Ctx): Promise<Said | undefined> => {
      const session = await about(row, ctx);
      if (session === undefined) return undefined;
      const look = await lookAt(row, person, ctx);
      if ((await whoseIs(row, person, host, ctx, look)) === "another's") return undefined;
      // Failing again without a whole answer or a message of theirs in between is the same trouble for a while.
      const spell = `session:${row}:failed-since:${look.since}`;
      const as = `${spell}:${Math.max(0, Math.floor((failedAt(key) - failedAt(spell)) / SPELL_MS))}`;
      return { push: { event: "error", title: "Failed", ...session, body: clip((await errorOf(row, ctx)) ?? "The last run failed") }, as };
    };
    return [{ key, at: failedAt(key), from: row, chat: row, failure: true, words }];
  });
  return due.sort((a, b) => a.at - b.at);
}

/** Everything else `person` wants to hear and has not seen, the oldest first. */
export async function dueNow({ person, wants, inbox, sessions, host }: Sources & { readonly inbox: Inbox }, ctx: Ctx): Promise<Due[]> {
  const due: Due[] = [];
  const asking = new Set<string>();
  if (wants.requests)
    // A device that wants to pair has its own alert, to every phone (`devicesDue`).
    for (const view of await waitingNow(inbox, ctx)) {
      const session = askedIn(view);
      if (session) asking.add(session);
      const asked = questionOf(view) ?? (askOf(view) && { question: view.description });
      // Not what they asked themselves, nor a failed session, which has the alert below.
      if (view.raisedAt <= wants.requests.since || view.canWithdraw || view.type === SessionFailed.name) continue;
      due.push({
        key: `request:${view.request}`,
        at: view.raisedAt,
        from: hidesSession(view) ? undefined : (session ?? view.workspace),
        // The chat shows questions only (`asks.ts`).
        chat: asked ? session : undefined,
        request: true,
        words: async (ctx) => {
          const source = await sourceOf(view, ctx);
          const place = source.session ? await about(source.session, ctx) : undefined;
          const push = {
            event: "blocked" as const,
            kind: asked ? ("question" as const) : ("permission" as const),
            title: asked ? "Question" : "Request",
            // The app needs a session to open. A place's id opens none, and the app says so. Without the project the phone
            // takes it for a locked one's while it has any.
            ...(place ?? { sessionId: view.workspace, ...(source.home.workspace ? { workspaceId: source.home.workspace } : {}), subtitle: clip(`${source.who} · ${source.place}`) }),
            body: asked ? withWhy(asked.question, whyOf(view)) : clip(view.description),
          };
          return { push };
        },
      });
    }
  if (wants.sessions) {
    const { since } = wants.sessions;
    for (const { row, summary, marks } of sessions) {
      const { run, busy, answeredAt } = (summary ?? {}) as Partial<SessionSummary>;
      // One that asks something too has its alert for that; one that failed since, for that (`failuresDue`).
      if (asking.has(row) || run !== "idle" || answeredAt === undefined || answeredAt <= since || Number(marks[ReadAt.name] ?? 0) >= answeredAt) continue;
      const answer = `session:${row}:${answeredAt}`;
      // While its subagents work, only an answer to the person counts: the others would be an alert for every step.
      const early = Boolean(busy);
      due.push({
        key: early ? `${answer}:early` : answer,
        at: answeredAt,
        from: row,
        chat: row,
        words: async (ctx) => {
          const session = await about(row, ctx);
          if (session === undefined) return undefined;
          const look = await lookAt(row, person, ctx);
          if (early ? !look.toThem : look.wrote === false) return undefined;
          // Too long to look through: the long ones are those a person walks away from, but not another's.
          if (look.wrote === undefined && (await whoseIs(row, person, host, ctx, look)) === "another's") return undefined;
          return { push: { event: "notify", ...session, title: session.subtitle, subtitle: "Answered", body: clip(look.answer) || "Open it to read the answer." }, as: answer };
        },
      });
    }
  }
  return due.sort((a, b) => a.at - b.at);
}
