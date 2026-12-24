// What a person is to be told of now: requests that wait for them, and their sessions that answered
// or failed. Read from Roam as that person, whole each time: nothing is missed for not having listened, after a restart
// either, and what they answered or read meanwhile is no longer in it.

import { type Ctx, type SelectionRow } from "@earendil-works/pi-roam/v1";
import { inputAuthor } from "@earendil-works/pi-roam/v1/harness";
import { ReadAt, type SessionSummary } from "@earendil-works/pi-roam/v1/sessions";
import { askOf } from "../ask/phone.ts";
import type { DevicePush, Entry, JsonRecord, PushNotification, SessionPush } from "../core/oppi.js";
import { refused } from "../phone/follow.ts";
import { timeOf } from "../phone/new-devices.ts";
import type { Pairings } from "../phone/phones.ts";
import { whyFailed } from "../phone/places.ts";
import { allowed, openSession, sessionAt } from "../phone/session.ts";
import { askedIn, hidesSession, type Inbox, questionOf, sourceOf, waitingNow, whyOf } from "./requests.ts";
import type { Switch, Wanted } from "./store.ts";

export type Due = {
  /** Its own for good: one key is told once. */
  readonly key: string;
  readonly at: number;
  /** The session or project it comes from, which may be private; undefined for a session Roam hides, which counts as one. */
  readonly from: string | undefined;
  /** The session whose open chat shows it; undefined for a request that no chat shows. */
  readonly chat: string | undefined;
  readonly request?: true;
  /**
   * News of the paired devices themselves: no switch turns it off, it goes at once and also to an open app, and its words
   * name a device and a time, nothing private. `about`: the device it tells of, which isn't told itself.
   */
  readonly security?: { readonly about?: string };
  /**
   * What the alert says; undefined when it is nothing for this person after all. In a scope of its own: what it holds of
   * a session keeps that session's worker running until the scope ends.
   */
  words(ctx: Ctx): Promise<PushNotification | undefined>;
};

/** `words` without a word of its session's: only that something needs the person or has ended. */
export function wordless({ event, kind, sessionId, workspaceId }: SessionPush, { request }: Due): PushNotification {
  const [title, body] = request
    ? ["Needs you", "Something is waiting for you."]
    : event === "error"
      ? ["Failed", "A session's last run failed."]
      : ["Answered", "A session has answered."];
  return { event, ...(kind ? { kind } : {}), sessionId, ...(workspaceId ? { workspaceId } : {}), title, body };
}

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
async function about(id: string, ctx: Ctx) {
  try {
    const { name, parent } = (await sessionAt(ctx, id)).info.value;
    return { sessionId: id, subtitle: clip(name), ...(parent ? { workspaceId: parent as string } : {}) };
  } catch (error) {
    if (refused(error)) return undefined;
    throw error;
  }
}

const textOf = (message: JsonRecord | undefined) =>
  Array.isArray(message?.content) ? (message.content as JsonRecord[]).flatMap(({ type, text }) => (type === "text" ? [String(text)] : [])).join("") : "";

/** How many entries back a person's own message is looked for. */
const LOOK_BACK = 1000;
type Entries = (query: { order: "descending"; limit: number; maxEntry?: never }, ctx: Ctx) => Promise<{ readonly items: readonly unknown[]; readonly more: boolean }>;
/**
 * The newest answer among a session's `entries`; undefined when `person` never wrote there. A run longer than the look
 * back leaves that unknown, and then it is told: it is the long ones a person walks away from.
 */
export async function answerTo(person: string, entriesOf: Entries, ctx: Ctx): Promise<string | undefined> {
  let answer: string | undefined;
  let maxEntry: number | undefined;
  for (let seen = 0; seen < LOOK_BACK; ) {
    const page = await entriesOf({ order: "descending", limit: 100, ...(maxEntry ? { maxEntry: maxEntry as never } : {}) }, ctx);
    const entries = (page.items as Entry[]).toSorted((a, b) => b.id - a.id);
    for (const entry of entries) {
      if (entry.kind === "pi.assistant") answer ??= textOf(entry.model?.[0]) || undefined;
      const author = inputAuthor(entry);
      if (author?.kind === "person" && author.person === person) return answer ?? "";
    }
    seen += entries.length;
    const oldest = entries.at(-1)?.id ?? 0;
    if (!page.more || oldest <= 1) return undefined;
    maxEntry = oldest - 1;
  }
  return answer ?? "";
}

/** How late a push still says that a device was paired; the app's own page says it longer (`Devices.unseen`). */
const LATE_MS = 7 * 24 * 60 * 60_000;
/** What every paired phone hears of devices: one waits for a yes, one was paired; and one can approve, which it hears itself too, as its key may be a stranger's. */
export function devicesDue({ waiting, paired, approving }: Pairings, now = Date.now()): Due[] {
  const news = (key: string, at: number, push: DevicePush, about?: string): Due => ({ key, at, from: undefined, chat: undefined, security: about ? { about } : {}, words: async () => push });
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
  readonly inbox: Inbox;
  readonly sessions: readonly SelectionRow[];
  /** When the failure of that key was first seen: Roam keeps no time of one. */
  readonly failedAt: (key: string) => number;
};

/** Everything `person` wants to hear and has not seen, the oldest first. */
export async function dueNow({ person, wants, inbox, sessions, failedAt }: Sources, ctx: Ctx): Promise<Due[]> {
  const due: Due[] = [];
  const asking = new Set<string>();
  if (wants.requests)
    // A device that wants to pair has its own alert, to every phone (`devicesDue`).
    for (const view of await waitingNow(inbox, ctx)) {
      const session = askedIn(view);
      if (session) asking.add(session);
      const asked = questionOf(view) ?? (askOf(view) && { question: view.description });
      // Not what they asked themselves.
      if (view.raisedAt <= wants.requests.since || view.canWithdraw) continue;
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
          return {
            event: "blocked",
            kind: asked ? "question" : "permission",
            title: asked ? "Question" : "Request",
            // The app needs a session to open. A place's id opens none, and the app says so.
            ...(place ?? { sessionId: view.workspace, workspaceId: view.workspace, subtitle: clip(`${source.who} · ${source.place}`) }),
            body: asked ? withWhy(asked.question, whyOf(view)) : clip(view.description),
          };
        },
      });
    }
  if (wants.sessions) {
    const { since, working = [] } = wants.sessions;
    for (const { row, touchedAt, summary, marks } of sessions) {
      const { run, busy, answeredAt } = (summary ?? {}) as Partial<SessionSummary>;
      if (busy) continue;
      // One that asks something too has its alert for that; not when it failed since.
      const answered = !asking.has(row) && run === "idle" && answeredAt !== undefined && answeredAt > since && !(Number(marks[ReadAt.name] ?? 0) >= answeredAt);
      const failed = run === "failed" && (touchedAt > since || working.includes(row));
      if (!answered && !failed) continue;
      const key = answered ? `session:${row}:${answeredAt}` : `session:${row}:failed:${touchedAt}`;
      due.push({
        key,
        at: answered ? answeredAt : failedAt(key),
        from: row,
        chat: row,
        words: async (ctx) => {
          const session = await about(row, ctx);
          const entries = session && allowed((await openSession(ctx, row)).feed.entries, "read it");
          const answer = entries && (await answerTo(person, entries as Entries, ctx));
          if (answer === undefined || session === undefined) return undefined;
          if (failed) return { event: "error", title: "Failed", ...session, body: whyFailed(summary) ?? "The last run failed" };
          return { event: "notify", ...session, title: session.subtitle, subtitle: "Answered", body: clip(answer) || "Open it to read the answer." };
        },
      });
    }
  }
  return due.sort((a, b) => a.at - b.at);
}
