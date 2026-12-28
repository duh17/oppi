// The Inbox on the phone, in Oppi's page vocabulary: what waits for the person, newest first, then History; one
// question's page when its answers don't fit its row; and which alerts they want. An app that draws cards (`DRAWS_CARDS`)
// gets each request as one, with who asks by name and icon; one from before them gets the rows it always got.

import type { Ctx, PiRoamPrincipal, RequestView } from "@earendil-works/pi-roam/v1";
import { type AskAnswer, type AskInput, answerWords, HEADLINE_MAX } from "../ask/contract.ts";
import { askCards, askPage, drafted, fitsCard, fitsList, FORM, listRows, tapped } from "../ask/pages.ts";
import { askOf, hasHeadline, questionRows, textRow, titleOf } from "../ask/phone.ts";
import type { View } from "../contract.ts";
import type { JsonRecord } from "../core/oppi.js";
import type { ChosenIcons } from "../icons/chosen.ts";
import { keep, type Page } from "../phone/follow.ts";
import { type Act, type Acted, DRAWS_CARDS, ours, paged } from "../phone/views.ts";
import type { AsServer } from "../phone/session.ts";
import { requireReplyAllowed } from "../phone/sharing.ts";
import type { Alerts } from "./alerts.ts";
import { SessionFailed } from "./failed-request.ts";
import { markSeen } from "./failures.ts";
import { headlineOf, isGrant } from "./grants.ts";
import { partSections, partsOf } from "./parts.ts";
import { answer, type Asked, askedIn, ELSEWHERE, onPhone, openInbox, printOf, questionOf, readRequest, type Source, sourceOf, whyOf } from "./requests.ts";
import type { Switch } from "./store.ts";

export const INBOX = "oppi.inbox";
/** How many show; Roam's own page has the rest. */
const WAITING = 25;
const FAILED = 10;
/** How many are read for these: as many as Roam gives at once. */
const READ = 100;
const HISTORY = 30;
const CAUGHT_UP = "All caught up";

/** A row's or page's id carries its request and what it said, so a tap on an old page is never taken for the new one. */
const idOf = (view: RequestView, ...more: (string | number)[]) => [view.request, printOf(view), ...more].join(":");
const parse = (id: string) => {
  const [request = "", print = "", what = ""] = id.split(":");
  return { request, print, what };
};

const decline = { id: "decline", title: "Decline", symbol: "xmark.circle", role: "destructive", confirm: { title: "Decline this request?", button: "Decline" } };
/** What opens the chat, and whose lock on the phone holds the row or the card it leads. */
const chatOf = ({ link, home }: Source) => ({ ...(link ? { link } : {}), home });
const headerOf = ({ who, place }: Source) => `${who} · ${place}`;

/** On a card every answer is held some seconds by the app, in which the person can take it back (`undo`). */
const declineCard = { ...decline, as: "careful", undo: true };

/** Who asks and the project, each with its icon, on a card. */
const fromOf = ({ who, place, session, project, plugin }: Source, icons: ChosenIcons): JsonRecord => {
  const placeIcon = project === undefined ? undefined : icons.of.get(project);
  return { title: who, symbol: plugin?.symbol ?? (session ? "bubble.left" : "person"), place, ...(placeIcon ? { placeIcon } : {}) };
};
/** A card's head: the whole headline, who asks, how it stands. */
const headOf = (view: RequestView, source: Source, icons: ChosenIcons, title: string, state: string | undefined): JsonRecord => ({
  kind: "item",
  id: idOf(view),
  title,
  from: fromOf(source, icons),
  ...(state ? { state } : {}),
  at: view.raisedAt,
  ...chatOf(source),
});
/** A question without a line of its own that could lead it. */
const UNTITLED = "A question for you";
/**
 * A question on a card: its headline, and what it says under it. An agent's is Markdown, whose headline is plain; a
 * plugin's or a person's stays as it is written. `untitled`: no line of it leads.
 */
function leadOf(view: RequestView, question: string): { readonly title: string; readonly rest?: string; readonly untitled?: true } {
  if (askedIn(view)) return hasHeadline(question) ? titleOf(question) : { title: UNTITLED, untitled: true };
  const text = question.trim();
  const [first = "", ...more] = text.split("\n");
  if (first.trim().length > (more.length ? HEADLINE_MAX : SHORT_ALL)) return { title: UNTITLED, rest: text, untitled: true };
  return more.length ? { title: first.trim(), rest: more.join("\n").trim() } : { title: text };
}
/** How a question that no line leads begins, for the list: all of it is on its page. */
function startOf(view: RequestView, question: string): string {
  const words = (askedIn(view) ? titleOf(question).title : question).replaceAll(/\s+/g, " ").trim();
  return words.length > HEADLINE_MAX ? `${words.slice(0, HEADLINE_MAX - 1).trimEnd()}…` : words;
}
/** The longest question in one line that is its own headline, as a card never cuts it. */
const SHORT_ALL = 200;
/** A question's choices on its card, under all it says. Only a plugin's own word makes one of them the main one. */
const choiceButtons = (view: RequestView, choices: readonly string[], { plugin }: Source): JsonRecord[] =>
  choices.map((title, at) => ({
    kind: "button", id: idOf(view, at), title, action: "answer", undo: true,
    ...(title === plugin?.main ? { as: "main", ...(plugin.mainSymbol ? { symbol: plugin.mainSymbol } : {}) } : { as: "normal" }),
  }));
/** What Roam's question says under its headline: an agent's in Markdown, a plugin's as it is written. */
const restRow = (view: RequestView, rest: string): JsonRecord => (askedIn(view) ? textRow(idOf(view, "context"), rest) : { kind: "text", id: idOf(view, "context"), text: rest });

/** One waiting request as a card. */
function waitingCard(view: RequestView, source: Source, icons: ChosenIcons): JsonRecord {
  const asked = questionOf(view);
  const ask = askOf(view);
  const page = `answer:${idOf(view)}`;
  const { title, rest, untitled } = asked ? leadOf(view, asked.question) : { title: headlineOf(view, true), rest: undefined, untitled: undefined };
  const head = { ...headOf(view, source, icons, untitled ? startOf(view, asked!.question) : title, source.plugin?.state ?? "waiting"), ...(view.why ? { subtitle: view.why } : {}), actions: [declineCard] };
  const card = (...rows: JsonRecord[]) => ({ id: view.request, header: headerOf(source), card: true, rows: [head, ...rows] });
  if (ask) return card(...listRows(ask, (what) => idOf(view, what), page, true));
  // An app that takes approvals opens the request's there (`phone/approvals.ts`); one that doesn't shows the words.
  if (!asked) return card({ kind: "text", id: idOf(view, "elsewhere"), text: ELSEWHERE, style: "footnote", tone: "secondary", ...(isGrant(view) ? { approval: view.request } : {}) });
  const choices = asked.choices ?? [];
  const opens = (title: string): JsonRecord => ({ kind: "item", id: idOf(view, "more"), title, push: page });
  const fits = !untitled && fitsCard(rest);
  // What no session asked may be a yes to an act: its buttons stand only where all of it is read.
  if (choices.length !== 2 || (!fits && !askedIn(view))) return card(opens(choices.length ? `Choose one of ${choices.length}…` : "Write an answer…"));
  return card(...(!fits ? [opens("Read all of it…")] : rest ? [restRow(view, rest)] : []), ...choiceButtons(view, choices, source));
}

/** Roam's question for a title. Only a session's agent writes Markdown: a plugin's words, as of a schedule, stand as they are. */
const titled = (view: RequestView, { question }: Asked): { readonly title: string; readonly rest?: string } => (askedIn(view) ? titleOf(question) : { title: question });
/** One waiting request: a section of its own, so its answers stand under its words. */
function waiting(view: RequestView, source: Source): JsonRecord {
  const asked = questionOf(view);
  const ask = askOf(view);
  const { title, rest } = asked ? titled(view, asked) : { title: headlineOf(view) };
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
const failed = (view: RequestView, source: Source, icons?: ChosenIcons): JsonRecord => {
  const { session, error } = view.input as { session: string; error: string };
  const seen = { kind: "button", id: idOf(view, "seen"), title: "Seen", action: "seen" };
  if (icons) return { id: view.request, header: headerOf(source), footer: view.why, card: true, rows: [{ ...headOf(view, source, icons, `Failed: ${session}`, "failed"), subtitle: error }, seen] };
  return {
    id: view.request,
    header: headerOf(source),
    footer: view.why,
    rows: [
      { kind: "item", id: idOf(view), title: `Failed: ${session}`, subtitle: error, symbol: "exclamationmark.triangle", at: view.raisedAt, ...chatOf(source) },
      seen,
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
    title: asked ? titled(view, asked).title : headlineOf(view),
    // Several answers each stand after their question.
    subtitle: [...(why ? [why] : []), ...(typeof answered === "string" ? [ask && ask.questions.length > 1 ? answered : `Your answer: ${answered}`] : []), headerOf(source)].join("\n"),
    status: outcomeOf(view),
    ...(view.outcome ? { at: view.outcome.at } : {}),
    ...chatOf(source),
  };
}

/** How many wait, by the first page of them and Roam's count of all. */
const waitingOf = (rows: readonly RequestView[], count: number) => count - rows.length + rows.filter(onPhone).length;

const listPage =
  (alerts: () => Alerts | undefined, opened: (ctx: Ctx) => () => void, server: string | undefined, icons: (() => ChosenIcons) | undefined): Page =>
  async (ctx, tell) => {
    const inbox = await openInbox(ctx);
    const close = opened(ctx);
    // Each asked of Roam once while the page is open: what a page asks for it holds until it closes.
    const sources = new Map<string, Promise<Source>>();
    const from = (view: RequestView) => {
      const key = JSON.stringify([view.request, view.asker, view.place]);
      const source = sources.get(key) ?? sourceOf(view, ctx, server);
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
        const asked = open.rows.filter((view) => onPhone(view) && view.type !== SessionFailed.name);
        const failures = open.rows.filter(({ type }) => type === SessionFailed.name);
        const [sections, history] = await Promise.all([
          Promise.all([
            ...asked.slice(0, WAITING).map(async (view) => (icons ? waitingCard(view, await from(view), icons()) : waiting(view, await from(view)))),
            ...failures.slice(0, FAILED).map(async (view) => failed(view, await from(view), icons?.())),
          ]),
          Promise.all(closed.rows.filter(onPhone).map(async (view) => past(view, await from(view)))),
        ]);
        const more = count - open.rows.length + Math.max(0, asked.length - WAITING);
        const failedMore = failures.length - FAILED;
        return {
          title: "Inbox",
          ...(alerts() ? { bar: [{ id: "alerts", title: "Alerts", symbol: "bell", push: "alerts" }] } : {}),
          ...(sections.length ? { note: "Waiting for me", ...(icons ? { noteCount: waitingOf(open.rows, count) } : {}) } : history.length ? {} : { state: { kind: "empty", title: CAUGHT_UP, message: "Requests from your agents show up here." } }),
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

/** The same for an app that draws cards. What a plugin asks for may be a yes to an act: its buttons stand under its whole text, or under the fold that says how much more there is. */
function answerCards(view: RequestView, asked: Asked | AskInput, source: Source, icons: ChosenIcons, form: boolean): JsonRecord {
  if ("questions" in asked) {
    const head = (at: number, title: string): JsonRecord => (at === 0 ? headOf(view, source, icons, title, undefined) : { kind: "item", id: `q${at}question`, title });
    const { title, role, confirm, id: action } = decline;
    const declines = { kind: "button", id: idOf(view, "decline"), title, as: "quiet", role, undo: true, action, confirm };
    return askCards(asked, head, source, (what) => idOf(view, what), `answer:${idOf(view)}`, form, declines);
  }
  const parts = partsOf(asked.question, source.plugin?.parts);
  if (parts && asked.choices) {
    const head = { ...headOf(view, source, icons, parts.headline, undefined), subtitle: parts.notes.join("\n") };
    return { sections: [...partSections(parts, head), { id: "answers", rows: choiceButtons(view, asked.choices, source) }], foot: [] };
  }
  const { title, rest, untitled } = leadOf(view, asked.question);
  const head = { ...headOf(view, source, icons, title, undefined), ...(view.why ? { subtitle: view.why } : {}) };
  const more = askedIn(view) ? (untitled ? questionRows(asked.question) : rest ? [restRow(view, rest)] : []) : rest ? [{ ...restRow(view, rest), selectable: true }] : [];
  if (asked.choices) return { sections: [{ id: "question", card: true, rows: [head, ...more, ...choiceButtons(view, asked.choices, source)] }] };
  return {
    sections: [{ id: "question", card: true, rows: [head, ...more] }, { id: "answer", rows: [{ kind: "field", id: "answer", placeholder: "Your answer", input: "multiline" }] }],
    submit: { title: "Submit", symbol: "arrow.up", action: "submit", requires: ["answer"] },
    foot: [],
  };
}

/** A question with its answers: a button for each choice, a field, or the form of one of our kind. */
const answerPage =
  (id: string, server: string | undefined, icons: (() => ChosenIcons) | undefined): Page =>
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
      const source = await sourceOf(view, ctx, server);
      if (icons) return { title: "Question", ...answerCards(view, asked, source, icons(), what === FORM) };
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
  ["failures", "A session of mine fails"],
  ["answers", "A session I wrote to answers"],
  ["notices", "An agent sends me a notice"],
] as const satisfies readonly (readonly [Switch | "notices", string])[];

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
            footer: "One alert for each, and none for what you have open here or have read in Pi Roam. A session's newer question or failure takes the older one's place, and a newer answer the older answer's. Agents send notices only where Oppi Notices is on, in a project's Settings in Pi Roam. One from a private project says only that something waits, has failed or has answered.",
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

/** `alerts`: undefined while that part isn't running; the Inbox works without it. `icons`: the projects'. `opened`: a person has the list open. `server`: this Pi's fingerprint, for the links. */
export const inboxView = (alerts: () => Alerts | undefined, icons: () => ChosenIcons, opened: (ctx: Ctx) => () => void, asServer: (ctx: Ctx) => AsServer, server: () => string | undefined): View => ours({
  id: INBOX,
  title: "Inbox",
  icon: "tray",
  places: ["sidebar"],
  order: 0,
  live: async (_at, tell, ctx) => {
    const inbox = await openInbox(ctx);
    await keep([inbox.revision], ctx, async () => {
      const [{ rows }, all] = await Promise.all([inbox.actionablePage({ limit: READ }, ctx), inbox.count({}, ctx)]);
      return { count: waitingOf(rows, all) };
    }, ({ count }) => tell(count ? { count: count as number, text: "waiting for you", tone: "warning" } : null));
  },
  page: paged((name, _chat, draws) => {
    const cards = draws.includes(DRAWS_CARDS) ? icons : undefined;
    if (name === "list") return listPage(alerts, opened, server(), cards);
    if (name.startsWith("answer:")) return answerPage(name.slice("answer:".length), server(), cards);
    const now = alerts();
    return name === "alerts" && now ? alertsPage(now) : undefined;
  }),
}, {
  act: async ({ page, action, tapped: row = "", values, sharing }: Act, ctx): Promise<Acted | undefined> => {
    if (action === "switch") {
      const [id] = SWITCHES.find(([each]) => each === row) ?? [];
      if (id === undefined) throw new Error("There is no such alert.");
      await alerts()?.want(id, values[id] === true, ctx);
      return undefined;
    }
    if (action === "seen") return void (await markSeen(parse(row).request, ctx));
    const check = (view: RequestView, answer: string) => requireReplyAllowed(asServer(ctx), view, answer, sharing, ctx);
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
