// What a person is to be told of now: requests that wait for them, and their sessions that failed or answered, in the words
// of an Oppi server (`server/src/session-push-notifier.ts`). Read from Roam as that person, whole each time: nothing is
// missed for not having listened, after a restart either, and what they answered or read meanwhile is no longer in it.

import { type Ctx, type Host, type PiRoamPrincipal, type SelectionRow } from "@earendil-works/pi-roam/v1";
import { ReadAt, type SessionSummary } from "@earendil-works/pi-roam/v1/sessions";
import { askOf, titleOf } from "../ask/phone.ts";
import { type DevicePush, fitPushBody, oneLine, type PushNotification, type SessionPush } from "../core/oppi.js";
import { refused } from "../phone/follow.ts";
import { timeOf } from "../phone/new-devices.ts";
import type { Pairings } from "../phone/phones.ts";
import { sessionAt } from "../phone/session.ts";
import { SessionFailed } from "./failed-request.ts";
import { headlineOf } from "./grants.ts";
import { askedIn, hidesSession, type Inbox, questionOf, sourceOf, waitingNow } from "./requests.ts";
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
  /** The session whose failures, and whose requests, are each told at most once a minute. */
  readonly session?: string;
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
  title: "Sessions Failed",
  body: `${count} sessions stopped with an error. Your Inbox lists them.`,
});

/** What waits, by its kind: the title, and the body where there is nothing else to say. The app says the same under a lock. */
const WAITS = {
  permission: { title: "Needs Approval", body: "Waiting for your approval." },
  question: { title: "Question", body: "Waiting for your answer." },
  auth: { title: "Sign-in Needed", body: "Waiting for you to sign in." },
} as const;
/** Never the error itself: that stands in the Inbox and in the chat. */
const FAILED = { title: "Session Failed", body: "Stopped with an error." } as const;

/** `words` without a word of its session's: only what kind of thing waits, or that a session failed or answered. */
export function wordless({ event, kind = "question", sessionId, workspaceId }: SessionPush): SessionPush {
  const { title, body } = event === "blocked" ? WAITS[kind] : event === "error" ? FAILED : { title: "Answered", body: "A session has answered." };
  return { event, ...(event === "blocked" ? { kind } : {}), sessionId, ...(workspaceId ? { workspaceId } : {}), title, body };
}

/** An agent's notice in a private project, without a word of it. */
export const WORDLESS_NOTICE = { title: "Notice", body: "An agent has something for you to read." };

const WORDS_MAX = 200;
const clip = (words: string) => {
  const line = [...words.replaceAll(/\s+/g, " ").trim()];
  return line.length > WORDS_MAX ? `${line.slice(0, WORDS_MAX - 1).join("")}…` : line.join("");
};
/** The first line of `words`: a command, a diff or what else is asked about stands on the lines below. Undefined for code. */
const firstLine = (words: string) => {
  const line = words.trim().split(/\r\n|[\r\n\u2028\u2029]/, 1)[0]!;
  return /^(?:```|~~~)/.test(line) ? undefined : oneLine(line);
};

/** The longest beginning of `words` of at most `most` characters that takes at most `bytes` in a push, which has 510 for everything. */
export function within(words: string, bytes: number, most = Number.POSITIVE_INFINITY): string {
  const all = [...words].slice(0, most);
  while (Buffer.byteLength(JSON.stringify(all.join(""))) - 2 > bytes) all.pop();
  return all.join("").trim();
}
/** A session's name, or who asks: capped, so that the words beside it have room. */
const nameOf = (words: string) => within(clip(words), 96, 40);
/** `words` as a push with `fields` holds them: shortened, never the name beside them. */
export function fitted(fields: Omit<SessionPush, "body">, words: string): string {
  const whole = fitPushBody(fields, words, "");
  return whole === words ? words : fitPushBody(fields, words, "…");
}

/** What every alert of session `id` says of it; undefined when the person can't open it any more. */
export async function about(id: string, ctx: Ctx) {
  try {
    const { name, parent } = (await sessionAt(ctx, id)).info.value;
    return { sessionId: id, subtitle: nameOf(name), ...(parent ? { workspaceId: parent as string } : {}) };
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

/** Roam's request for a sign-in at an MCP server, which it exports to nobody. */
const MCP_SIGN_IN = "pi.mcp.sign-in";

type Sources = {
  readonly person: string;
  readonly wants: Partial<Record<Switch, Wanted>>;
  readonly sessions: readonly SelectionRow[];
  readonly host: Pick<Host<PiRoamPrincipal>, "root">;
};

/** The failed sessions `person` wants to hear of, the oldest first. `failedAt`: when the failure of a key was first seen, as Roam keeps no time of one. */
export function failuresDue({ person, wants, sessions, host, failedAt }: Sources & { readonly failedAt: (key: string) => number }): Due[] {
  if (wants.failures === undefined) return [];
  const { since, working = [] } = wants.failures;
  const due = sessions.flatMap(({ row, touchedAt, summary }): Due[] => {
    if ((summary as Partial<SessionSummary> | null)?.run !== "failed" || (touchedAt <= since && !working.includes(row))) return [];
    const key = `session:${row}:failed:${touchedAt}`;
    const words = async (ctx: Ctx): Promise<Said | undefined> => {
      const session = await about(row, ctx);
      if (session === undefined) return undefined;
      const look = await lookAt(row, person, ctx);
      // One that only other sessions' agents wrote to works for those. The Inbox lists it.
      if (look.wrote === false && look.sessions.size > 0) return undefined;
      if ((await whoseIs(row, person, host, ctx, look)) === "another's") return undefined;
      // Failing again without a whole answer or a message of theirs in between is the same trouble for a while.
      const spell = `session:${row}:failed-since:${look.since}`;
      const as = `${spell}:${Math.max(0, Math.floor((failedAt(key) - failedAt(spell)) / SPELL_MS))}`;
      return { push: { event: "error", ...session, ...FAILED }, as };
    };
    return [{ key, at: failedAt(key), from: row, chat: row, failure: true, session: row, words }];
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
        ...(session ? { session } : {}),
        words: async (ctx) => {
          const source = await sourceOf(view, ctx);
          const place = source.session ? await about(source.session, ctx) : undefined;
          const kind: keyof typeof WAITS = asked ? "question" : view.type === MCP_SIGN_IN ? "auth" : "permission";
          const { title, body } = WAITS[kind];
          // Only a session's agent writes Markdown. A sign-in names its server by an id.
          const line = kind === "auth" ? undefined : firstLine(asked ? asked.question : headlineOf(view));
          const push = {
            event: "blocked" as const,
            kind,
            title,
            // The app needs a session to open. A place's id opens none, and the app says so. Without the project the phone
            // takes it for a locked one's while it has any.
            ...(place ?? { sessionId: view.workspace, ...(source.home.workspace ? { workspaceId: source.home.workspace } : {}), subtitle: nameOf(`${source.who} · ${source.place}`) }),
            body: (line && clip(asked && session ? titleOf(line).title : line)) || body,
          };
          return { push };
        },
      });
    }
  if (wants.answers) {
    const { since } = wants.answers;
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
