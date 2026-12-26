// The two requests of Roam's own that give an agent more than an answer, as cards: to make a thing for it, and Admin for a
// while. Every word is ours but names, the agent's reason and the frame. What the phone can't show whole, or what only
// Roam's own form asks for, says so (`blocked`) and is never approved there. A form of Roam's this version doesn't know has
// no card at all.

import { checkValue, type Ctx, epochNow, epochPlus, type JsonValue, KindName, lit, map, obj, opt, type RequestView, type Static, str, union, unknown, until } from "@earendil-works/pi-roam/v1";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import type { Json } from "../core/oppi.js";
import type { Kinds } from "../phone/items.ts";
import { openPlaces } from "../phone/places.ts";
import { type Card, printOf } from "./card.ts";
import { effectOf } from "./effects.ts";
import { askedIn, subagentOf } from "./requests.ts";
import { quoted, unseenIn, unseenInName } from "./seen.ts";

/** Roam's names of its two types: their declarations are given to pages and workers only. */
const MAKE = "pi.things.thing";
const ELEVATION = "pi.things.elevation";
/** Their forms, closed: with a field more, a card of ours would not say all. */
const MakeInput = obj({ kind: KindName, category: union([lit("interface"), lit("kind")]), prefill: opt(obj({ name: opt(str()), input: opt(map(unknown())) })) });
const ElevationInput = obj({ renewal: opt(unknown()) });

/** How long Admin given on the phone lasts, as Roam's own form begins with. */
const HOUR_MS = 60 * 60_000;
/** The longest text a card shows. */
const TEXT_MAX = 20_000;
const HEADLINE_MAX = 120;

/** A request that takes a signed yes: its card, the print of card and answer, and the answer a yes gives Roam. */
export type Grant = { readonly card: Card; readonly print: string; readonly answer: () => JsonValue };
type Shown = Pick<Card, "headline" | "facts" | "verbatim" | "approve" | "blocked">;
type Fact = Card["facts"][number];
const fact = (label: string, value: string): Fact => ({ label, value });

type Rows = Awaited<ReturnType<typeof openPlaces>>["value"]["rows"];
const pathOf = (names: readonly string[]) => names.map(quoted).join(" › ") || "Global";
/** Workspace `id` by the names on its path as the person sees them, each in quotes; undefined when they have no role there. */
function placeOf(rows: Rows, id: string) {
  const row = rows.find(({ workspace }) => workspace === id);
  if (row === undefined) return undefined;
  const names = row.path.slice(1).map(({ name }) => name);
  return { name: row.name, names, path: pathOf(names), session: row.kind === SessionWorkspace.name };
}
type Where = NonNullable<ReturnType<typeof placeOf>>;
const reachOf = ({ path, names, session }: Where) => (session ? `Only in the session ${path}` : names.length ? `${path}, and everything inside it` : "Global: everywhere in this Pi");

const wordOf = (kind: string) => kind.slice(kind.lastIndexOf(".") + 1).replaceAll(/[-_]/g, " ");
/** Our words, and the name after them where both fit. */
const headed = (words: string, name: string) => {
  const titled = `${words} ${quoted(name)}`;
  return name !== "" && titled.length <= HEADLINE_MAX ? titled : words.slice(0, HEADLINE_MAX);
};
const makeHeadline = ({ kind, prefill }: Static<typeof MakeInput>) => headed(`Make: ${wordOf(kind)}`, prefill?.name?.trim() ?? "");
const ADMIN = "Make an agent Admin";
const ADMIN_HOUR = `${ADMIN} for 1 hour`;

const hidden = (names: readonly string[]) => names.map(unseenInName).find(Boolean);

/** What a thing starts with, a field after the other. Each line of a longer text stands behind a bar, so none passes for a field. */
const written = (input: Readonly<Record<string, unknown>>) =>
  Object.entries(input)
    .map(([field, value]) => {
      const name = /^\w+$/.test(field) ? field : JSON.stringify(field);
      return typeof value === "string" && value.includes("\n") ? `${name}:\n${value.replace(/^/gm, "| ")}` : `${name}: ${JSON.stringify(value, null, 2)}`;
    })
    .join("\n");

function make(input: Static<typeof MakeInput>, where: Where | undefined, { kinds }: Pick<Kinds, "kinds">): Shown & { act: Json; answer: () => JsonValue } {
  const { kind: id, category, prefill = {} } = input;
  const kind = kinds.value.get(id)?.value;
  const name = prefill.name?.trim() ?? "";
  const values = prefill.input ?? {};
  const text = written(values);
  // The bars of `written` would hide a gap from the check.
  const unseen = [text, ...Object.values(values).filter((value) => typeof value === "string")].map(unseenIn).find(Boolean);
  const effect = kind && effectOf(kind, values);
  const word = wordOf(id);
  const blocked =
    category === "interface"
      ? "Which kind to make is yours to choose."
      : kind === undefined || where === undefined
        ? "What it asks for isn't here now."
        : kind.make?.for === "people"
          ? "Only a person may make one of these, in its own form."
          : name === ""
            ? "It has no name yet."
            : checkValue(kind.input, values) !== undefined
              ? "Something is missing that only its own form asks for."
              : text.length > TEXT_MAX
                ? "It is too long to show whole here."
                : (hidden([name, ...where.names]) ?? unseen ?? (effect ? undefined : "The phone can't say what one of these does."));
  const lines = text === "" ? 0 : text.split("\n").length;
  const whole = text.length <= TEXT_MAX && unseen === undefined;
  return {
    headline: makeHeadline(input),
    facts: [
      ...(name ? [fact("Name", quoted(name))] : []),
      fact("Kind", `${word} (${id})`),
      ...(where ? [fact("Where", kind?.appliesOnlyBelow ? `What is made in ${where.path} from now on` : reachOf(where))] : []),
      fact("Made by", "You: it counts as yours, not the agent's"),
      ...(effect ? [fact("What it does", effect.does)] : []),
      ...(effect?.on ? [fact("Turns on", effect.on)] : []),
      ...(effect?.off ? [fact("Turns off", effect.off)] : []),
      ...(kind?.make?.atLeast.agents === "admin" ? [fact("For agents", "It changes what agents there are told, given or may do")] : []),
      ...(kind?.override ? [fact("Instead of", "The one from above, there and inside")] : []),
      fact("Starts with", lines ? `${lines} ${lines === 1 ? "line" : "lines"}, ${whole ? "all of them below" : "not shown here"}. What they leave out is as its kind has it` : "Nothing filled in: all is as its kind has it"),
    ],
    ...(lines && whole ? { verbatim: { title: "What it starts with, written by the agent", text } } : {}),
    approve: "Make",
    ...(blocked ? { blocked } : {}),
    act: { kind: id, name, input: values as Json, version: kind?.served.at(-1)?.fingerprint },
    answer: () => ({ kind: id, name, input: values as JsonValue }),
  };
}

function elevation({ renewal }: Static<typeof ElevationInput>, asked: string, where: Where | undefined, session: Where | undefined): Shown & { act: Json; answer: () => JsonValue } {
  const blocked = session === undefined || where === undefined ? "Pi Roam doesn't tell you which session asks." : hidden([...session.names, ...where.names]);
  return {
    headline: headed(`${ADMIN_HOUR}:`, session?.name ?? "").replace(/:$/, ""),
    facts: [
      ...(session ? [fact("Who", `The agent of the session ${session.path}, and its subagents`)] : []),
      ...(where ? [fact("Where", reachOf(where))] : []),
      fact("Can become for good", "In that hour it can also make itself or others Admin for good, and make invite links that work for months"),
      fact("Role", "Admin"),
      fact("They could then", "Read, change and remove everything there, message and stop its sessions, start new ones, change what agents may do, and give people and agents roles, up to Admin. Not what Pi Roam keeps for people, such as sign-ins"),
      fact("Ends", "Only this hour's Admin: 1 hour after your yes, or when you take it back in Pi Roam under Share"),
      fact("Stays", "All it did in that hour: what it made or changed, the roles it gave, and its invite links"),
      ...(where && !where.session ? [fact("The session", "Becomes Private, until an Admin opens it again")] : []),
      ...(renewal === undefined ? [] : [fact("Before", "This session's agent was made Admin before")]),
    ],
    approve: "Make Admin",
    ...(blocked ? { blocked } : {}),
    act: { workspace: asked, lasts: HOUR_MS },
    answer: () => ({ workspace: asked, until: epochPlus(epochNow(), HOUR_MS) }),
  };
}

/** Who asks, by names in quotes: the session, or a subagent of it. */
const sourceNamed = (session: Where | undefined, subagent: string | undefined, where: Where | undefined) => ({
  who: session === undefined ? "An agent" : subagent === undefined ? quoted(session.name) : `${quoted(subagent)}, a subagent of ${quoted(session.name)}`,
  place: session ? pathOf(session.names.slice(0, -1)) : (where?.path ?? ""),
});

const makesThing = ({ type, input }: RequestView) => type === MAKE && checkValue(MakeInput, input) === undefined;
/** Whether `view` is one of the two, so that it has a card (`grantOf`). */
export const isGrant = (view: RequestView): boolean => makesThing(view) || (view.type === ELEVATION && checkValue(ElevationInput, view.input) === undefined);

/**
 * What heads `view` in the Inbox: its card's headline, but for Admin without the session's name, which stands over it there.
 * The hour only where the yes is given here (`here`): on the computer a person can give more, and may have.
 */
export const headlineOf = (view: RequestView, here = false): string =>
  makesThing(view) ? makeHeadline(view.input as Static<typeof MakeInput>) : isGrant(view) ? (here ? ADMIN_HOUR : ADMIN) : view.description;

/** `view` as such a card, read as `ctx`'s person; undefined for any other request. */
export async function grantOf(view: RequestView, kinds: Pick<Kinds, "kinds">, ctx: Ctx): Promise<Grant | undefined> {
  const { type, input, workspace, why } = view;
  if (!isGrant(view)) return undefined;
  const makes = makesThing(view);
  const [{ rows }, subagent] = await Promise.all([openPlaces(ctx).then((list) => until(list, () => true, ctx)), view.conversation && subagentOf(view.conversation, ctx)]);
  const where = placeOf(rows, workspace);
  const id = askedIn(view);
  const session = placeOf(rows, id ?? "");
  const { act, answer, ...shown } = makes ? make(input as Static<typeof MakeInput>, where, kinds) : elevation(input as Static<typeof ElevationInput>, workspace, where, session);
  const seen = unseenIn(why) === undefined;
  const blocked = shown.blocked ?? hidden([...(session?.names ?? []), ...(subagent ? [subagent] : [])]) ?? (seen ? undefined : "The agent's reason can't be shown as it is.");
  const card: Card = {
    request: view.request,
    version: 1,
    type,
    ...shown,
    source: { ...sourceNamed(session, subagent, where), ...(id ? { session: id } : {}), at: view.raisedAt },
    ...(why && seen ? { context: why } : {}),
    ...(blocked ? { blocked: `${blocked} Answer it in Pi Roam on your computer.` } : {}),
    expiresAt: view.expiresAt,
  };
  return { card, print: printOf(card, act), answer };
}
