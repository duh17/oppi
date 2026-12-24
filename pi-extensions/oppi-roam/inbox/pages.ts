// The Inbox on the phone, in Oppi's page vocabulary: what waits for the person, newest first, then History; one
// question's page when its answers don't fit its row; and which alerts they want.

import type { Ctx, PiRoamPrincipal, RequestView } from "@earendil-works/pi-roam/v1";
import { type AskAnswer, answerWords } from "../ask/contract.ts";
import { askPage, drafted, fitsList, FORM, listRows, tapped } from "../ask/pages.ts";
import { askOf, questionRows, textRow, titleOf } from "../ask/phone.ts";
import type { JsonRecord } from "../core/oppi.js";
import { keep, type Page } from "../phone/follow.ts";
import type { Act, Acted, PhoneEntry } from "../phone/part-pages.ts";
import { PairDevice } from "../phone/pair-request.ts";
import type { AsServer } from "../phone/session.ts";
import { requireReplyAllowed } from "../phone/sharing.ts";
import type { Alerts } from "./alerts.ts";
import { SessionFailed } from "./failed-request.ts";
import { markSeen } from "./failures.ts";
import { answer, type Asked, askedIn, openInbox, printOf, questionOf, readRequest, type Source, sourceOf, whyOf } from "./requests.ts";
import type { Switch } from "./store.ts";

export const INBOX = "oppi.inbox";
/** How many show; Roam's own page has the rest. */
const WAITING = 25;
const FAILED = 10;
/** How many are read for these: as many as Roam gives at once. */
const READ = 100;
const HISTORY = 30;
const CAUGHT_UP = "All caught up";
const ELSEWHERE = "Answer it in Pi Roam on your computer.";

/** A row's or page's id carries its request and what it said, so a tap on an old page is never taken for the new one. */
const idOf = (view: RequestView, ...more: (string | number)[]) => [view.request, printOf(view), ...more].join(":");
const parse = (id: string) => {
  const [request = "", print = "", what = ""] = id.split(":");
  return { request, print, what };
};

const decline = { id: "decline", title: "Decline", symbol: "xmark.circle", role: "destructive", confirm: { title: "Decline this request?", button: "Decline" } };
/** Whether `view` shows here: a device that wants to pair has the app's own sheet. */
const shows = ({ type }: RequestView) => type !== PairDevice.name;
const chatOf = ({ session }: Source) => (session ? { link: `oppi://session/${session}` } : {});
const headerOf = ({ who, place }: Source) => `${who} · ${place}`;

/** Roam's question for a title. Only a session's agent writes Markdown: a plugin's words, as of a schedule, stand as they are. */
const titled = (view: RequestView, { question }: Asked): { readonly title: string; readonly rest?: string } => (askedIn(view) ? titleOf(question) : { title: question });
/** One waiting request: a section of its own, so its answers stand under its words. */
function waiting(view: RequestView, source: Source): JsonRecord {
  const asked = questionOf(view);
  const ask = askOf(view);
  const { title, rest } = asked ? titled(view, asked) : { title: view.description };
  const words = {
    kind: "item",
    id: idOf(view),
    title,
    ...(view.why ? { subtitle: view.why } : {}),
    symbol: asked || ask ? "questionmark.circle" : "shield",
    at: view.raisedAt,
    actions: [decline],
    ...chatOf(source),
  };
  const page = `answer:${idOf(view)}`;
  if (ask) return { id: view.request, header: headerOf(source), rows: [words, ...listRows(ask, (what) => idOf(view, what), page)] };
  const choices = asked?.choices ?? [];
  const whole = fitsList(title, rest);
  const answers = !asked
    ? [{ kind: "text", id: idOf(view, "elsewhere"), text: ELSEWHERE, style: "footnote", tone: "secondary" }]
    : choices.length === 2
      ? [
          ...(whole ? [] : [{ kind: "item", id: idOf(view, "more"), title: "Read all of it…", push: page }]),
          ...choices.map((title, at) => ({ kind: "button", id: idOf(view, at), title, action: "answer" })),
        ]
      : [{ kind: "item", id: idOf(view, "more"), title: choices.length ? `Choose one of ${choices.length}…` : "Write an answer…", push: page }];
  return { id: view.request, header: headerOf(source), rows: [words, ...(rest && whole ? [textRow(idOf(view, "context"), rest)] : []), ...answers] };
}

/** A failed session: its name and error, and Seen. A tap on it opens the chat, which takes it out of the Inbox too. */
const failed = (view: RequestView, source: Source): JsonRecord => {
  const { session, error } = view.input as { session: string; error: string };
  return {
    id: view.request,
    header: headerOf(source),
    footer: view.why,
    rows: [
      { kind: "item", id: idOf(view), title: `Failed: ${session}`, subtitle: error, symbol: "exclamationmark.triangle", at: view.raisedAt, ...chatOf(source) },
      { kind: "button", id: idOf(view, "seen"), title: "Seen", action: "seen" },
    ],
  };
};

/** How a request ended, in Roam's Inbox's words. */
function outcomeOf({ outcome, youAnswered, youDeclined }: RequestView): JsonRecord {
  switch (outcome?.kind) {
    case "resolved":
      return { text: youAnswered && !youDeclined ? "You answered" : "Resolved", tone: "success" };
    case "declined":
      return { text: youDeclined ? "You declined" : outcome.name ? `Declined by ${outcome.name}` : "Declined", tone: "secondary" };
    case "expired":
      return { text: "Expired", tone: "warning" };
    case "closed":
      return { text: outcome.why === "withdrawn" ? "Withdrawn" : "Closed", tone: "secondary" };
    default:
      return { text: "Waiting for others", tone: "secondary" };
  }
}

function past(view: RequestView, source: Source): JsonRecord {
  if (view.type === SessionFailed.name)
    return { kind: "item", id: `past:${view.request}`, title: `Failed: ${(view.input as { session: string }).session}`, subtitle: `${(view.input as { error: string }).error}\n${headerOf(source)}`, ...(view.outcome ? { at: view.outcome.at } : {}), ...chatOf(source) };
  const why = whyOf(view);
  const { text } = (questionOf(view) && (view.yourAnswer as { text?: unknown } | null | undefined)) || {};
  const ask = askOf(view);
  const answered = ask && view.yourAnswer ? answerWords(ask, view.yourAnswer as AskAnswer) : text;
  const asked = questionOf(view);
  return {
    kind: "item",
    id: `past:${view.request}`,
    title: asked ? titled(view, asked).title : view.description,
    // Several answers each stand after their question.
    subtitle: [...(why ? [why] : []), ...(typeof answered === "string" ? [ask && ask.questions.length > 1 ? answered : `Your answer: ${answered}`] : []), headerOf(source)].join("\n"),
    status: outcomeOf(view),
    ...(view.outcome ? { at: view.outcome.at } : {}),
    ...chatOf(source),
  };
}

const listPage =
  (alerts: () => Alerts | undefined, opened: (ctx: Ctx) => () => void): Page =>
  async (ctx, tell) => {
    const inbox = await openInbox(ctx);
    const close = opened(ctx);
    // Each asked of Roam once while the page is open: what a page asks for it holds until it closes.
    const sources = new Map<string, Promise<Source>>();
    const from = (view: RequestView) => {
      const key = JSON.stringify([view.request, view.asker, view.place]);
      const source = sources.get(key) ?? sourceOf(view, ctx);
      sources.set(key, source);
      return source;
    };
    try {
      await keep([inbox.revision], ctx, async () => {
        const [open, count, closed] = await Promise.all([
          inbox.actionablePage({ limit: READ }, ctx),
          inbox.count({}, ctx),
          inbox.page({ closed: true, limit: HISTORY }, ctx),
        ]);
        // What waits for an answer first: a provider that is out can fail every session at once.
        const asked = open.rows.filter((view) => shows(view) && view.type !== SessionFailed.name);
        const failures = open.rows.filter(({ type }) => type === SessionFailed.name);
        const [sections, history] = await Promise.all([
          Promise.all([
            ...asked.slice(0, WAITING).map(async (view) => waiting(view, await from(view))),
            ...failures.slice(0, FAILED).map(async (view) => failed(view, await from(view))),
          ]),
          Promise.all(closed.rows.filter(shows).map(async (view) => past(view, await from(view)))),
        ]);
        const more = count - open.rows.length + Math.max(0, asked.length - WAITING);
        const failedMore = failures.length - FAILED;
        return {
          title: "Inbox",
          ...(alerts() ? { bar: [{ id: "alerts", title: "Alerts", symbol: "bell", push: "alerts" }] } : {}),
          ...(sections.length ? { note: "Waiting for me" } : history.length ? {} : { state: { kind: "empty", title: CAUGHT_UP, message: "Requests from your agents show up here." } }),
          sections: [
            ...(sections.length || !history.length ? sections : [{ id: "none", rows: [{ kind: "text", id: "none", text: CAUGHT_UP, tone: "secondary" }] }]),
            ...(failedMore > 0 ? [{ id: "failed-more", rows: [{ kind: "text", id: "failed-more", text: `${failedMore} more sessions failed. Their projects' pages show them.`, style: "footnote", tone: "secondary" }] }] : []),
            ...(more > 0 ? [{ id: "more", rows: [{ kind: "text", id: "more", text: `${more} more in Pi Roam on your computer.`, style: "footnote", tone: "secondary" }] }] : []),
            ...(history.length ? [{ id: "history", header: "History", collapsed: true, rows: history }] : []),
          ],
        };
      }, tell);
    } finally {
      close();
    }
  };

/** A question with its answers: a button for each choice, a field, or the form of one of our kind. */
const answerPage =
  (id: string): Page =>
  async (ctx, tell) => {
    const { request, print, what } = parse(id);
    const inbox = await openInbox(ctx);
    await keep([inbox.revision], ctx, async () => {
      const view = await readRequest(request, ctx);
      const asked = view && (questionOf(view) ?? askOf(view));
      if (!view || !asked || !view.canAnswer || view.youAnswered || print !== printOf(view)) {
        const title = view && !view.canAnswer ? outcomeOf(view).text : "This question is gone";
        return { title: "Question", state: { kind: "empty", title, message: "It no longer waits for you." }, sections: [] };
      }
      const source = await sourceOf(view, ctx);
      if ("questions" in asked) {
        const { sections, submit } = askPage(asked, headerOf(source), chatOf(source), (what) => idOf(view, what), `answer:${idOf(view)}`, what === FORM);
        return {
          title: "Question",
          sections: [
            ...sections,
            { id: "decline", rows: [{ kind: "button", id: idOf(view, "decline"), title: decline.title, role: decline.role, action: decline.id, confirm: decline.confirm }] },
          ],
          ...(submit ? { submit } : {}),
        };
      }
      const question = {
        id: "question",
        header: headerOf(source),
        rows: askedIn(view) ? questionRows(asked.question) : [{ kind: "text", id: "question", text: asked.question, selectable: true }],
        ...(view.why ? { footer: view.why } : {}),
      };
      if (asked.choices)
        return {
          title: "Question",
          sections: [question, { id: "answers", header: "Your answer", rows: asked.choices.map((title, at) => ({ kind: "button", id: idOf(view, at), title, action: "answer" })) }],
        };
      return {
        title: "Question",
        sections: [question, { id: "answer", rows: [{ kind: "field", id: "answer", placeholder: "Your answer", input: "multiline" }] }],
        submit: { title: "Submit", action: "submit", requires: ["answer"] },
      };
    }, tell);
  };

const SWITCHES = [
  ["requests", "A request is waiting for me"],
  ["sessions", "A session I wrote to answers, or one of mine fails"],
] as const satisfies readonly (readonly [Switch, string])[];

/** Which alerts the person wants, and whether this phone gets any. */
const alertsPage =
  (alerts: Alerts): Page =>
  (ctx, tell) =>
    keep(alerts.sources, ctx, () => {
      const { person, signIn } = ctx.principal as PersonPrincipal;
      const reach = alerts.reach(signIn);
      return {
        title: "Alerts",
        sections: [
          {
            id: "events",
            header: "Tell me when",
            footer: "One alert for each, and none for what you have open here or have read in Pi Roam. A session's newer alert takes the older one's place. One from a private project says only that something waits or has ended.",
            rows: SWITCHES.map(([id, label]) => ({ kind: "toggle", id, label, value: alerts.wants(person, id), action: "switch" })),
          },
          { id: "phone", header: "This device", rows: [{ kind: "text", id: "phone", ...REACH[reach], style: "footnote" }] },
        ],
      };
    }, tell);
type PersonPrincipal = Extract<PiRoamPrincipal, { kind: "person" }>;
const REACH = {
  on: { text: "Gets alerts, sealed so that only it can read them.", tone: "success" },
  phoneOff: { text: "Gets none yet: turn on Push Notifications for this Pi in Oppi, under Settings, Servers.", tone: "warning" },
  noRelay: { text: "Gets none: this Pi has no push relay. Name one in oppi.mobile.alerts.json on your computer.", tone: "warning" },
} as const;

/** `alerts`: undefined while that part isn't running; the Inbox works without it. `opened`: a person has the list open. */
export const inboxEntry = (alerts: () => Alerts | undefined, opened: (ctx: Ctx) => () => void, asServer: (ctx: Ctx) => AsServer): PhoneEntry => ({
  id: INBOX,
  title: "Inbox",
  icon: "tray",
  order: 0,
  page: (name) => {
    if (name === "list") return listPage(alerts, opened);
    if (name.startsWith("answer:")) return answerPage(name.slice("answer:".length));
    const now = alerts();
    return name === "alerts" && now ? alertsPage(now) : undefined;
  },
  act: async ({ page, action, row = "", values, sharing }: Act, ctx): Promise<Acted | undefined> => {
    if (action === "switch") {
      const [id] = SWITCHES.find(([each]) => each === row) ?? [];
      if (id === undefined) throw new Error("There is no such alert.");
      await alerts()?.want(id, values[id] === true, ctx);
      return undefined;
    }
    if (action === "seen") return void (await markSeen(parse(row).request, ctx));
    // The app sends an answer again once its person allowed who gets it: the row may be gone by then.
    if (action === "answer" && row === "") throw new Error("This question no longer waits for you.");
    const check = (view: RequestView) => requireReplyAllowed(asServer(ctx), view, sharing, ctx);
    const { request, print, what } = parse(action === "submit" ? page.slice("answer:".length) : row);
    const view = action === "submit" || action === "answer" ? await readRequest(request, ctx) : undefined;
    const ask = view && askOf(view);
    if (ask && action === "submit") await answer(request, print, drafted(ask, values), ctx, check);
    else if (ask && /^\d+$/.test(what)) await answer(request, print, tapped(ask, Number(what)), ctx, check);
    else if (action === "decline") await answer(request, print, "decline", ctx);
    else if (action === "submit") await answer(request, print, { text: String(values.answer ?? "") }, ctx, check);
    else if (action === "answer" && /^\d+$/.test(what)) await answer(request, print, { choice: Number(what) }, ctx, check);
    else throw new Error("There is no such button.");
    return page === "list" ? undefined : { nav: { kind: "pop" } };
  },
});
