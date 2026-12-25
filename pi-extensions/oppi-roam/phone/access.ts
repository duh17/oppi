// Who has access to a place, on its Settings, to read: the rows of Roam's own Share there (`ShareList`), in its order and
// words, for whom Roam shows it. Of open invite links (`InviteLinks`, for who may share the place) only that there are
// some and until when: their notes, ids and addresses never leave this file.

import { compareNames, type Ctx, InviteLinks, type NativeWatchable, RUNGS, ShareList, type ShareRow, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import type { JsonRecord } from "../core/oppi.js";
import { followed, Gone, keep, orRefused, type Page } from "./follow.ts";
import { openPlaces, placesOf } from "./places.ts";
import { count, FULL, PART, plain, SHORT, words } from "./rows.ts";

const ROLES: Readonly<Record<string, string>> = { viewer: "Viewer", participant: "Participant", editor: "Editor", admin: "Admin" };
const PRIVATE = "Private: roles from above stop here, except Admin. You still get in.";
/** Sessions' agents a place's Settings names before it only counts them. */
const AGENTS = 2;

/** A plugin's role by the end of its name. Its label is in `ThingKindsView`, as a message that takes a page's catalogs to put into words. */
const roleWord = (name: string): string => {
  const word = plain(name.slice(name.lastIndexOf(".") + 1).replaceAll(/[-_]/g, " "), 40);
  return word.charAt(0).toUpperCase() + word.slice(1);
};
const rolesOf = ({ owner, role, extras }: ShareRow): string => [owner ? "Owner" : (ROLES[role] ?? roleWord(role)), ...extras.map(roleWord)].join(", ");
const isAgent = ({ party }: ShareRow): boolean => party.kind === "agent";
/** As Roam's Share has them: owners, then by role, then by name, those without one last. */
const inOrder = (a: ShareRow, b: ShareRow): number =>
  Number(b.owner) - Number(a.owner) || RUNGS.indexOf(b.role) - RUNGS.indexOf(a.role) || Number(a.unnamed) - Number(b.unnamed) || compareNames(a, b);

/** Who has access at `workspace`, followed; undefined for whom Roam doesn't tell. `title`: a place above, by its name. */
export async function openAccess(ctx: Ctx, workspace: WorkspaceId, title: (from: string) => string) {
  const at = await ctx.get(Workspace, { workspace });
  const list = await orRefused(async () => followed((await ctx.get(ShareList, { workspace, thing: "" as never })).list, ctx));
  if (list === undefined) return undefined;
  const links = await orRefused(async () => followed((await ctx.get(InviteLinks, { workspace })).list, ctx));
  const rowOf = (row: ShareRow, among: "all" | "agents"): JsonRecord => ({
    kind: "item",
    id: `party-${row.partyKey}`,
    // Roam names no agent of a session this person isn't let in to.
    title: plain(row.name) || (isAgent(row) ? "An agent" : "Somebody"),
    subtitle: words(row.party.kind === "group" && "Group", isAgent(row) && among === "all" && "A session's agents", rolesOf(row), row.elevation !== null && "elevated", row.from === null ? "Set here" : `From ${title(row.from)}`),
    symbol: row.party.kind === "person" ? "person" : row.party.kind === "group" ? "person.2" : "sparkles",
  });
  const people = () => list.value.rows.filter((row) => !isAgent(row)).toSorted(inOrder);
  const agents = () => list.value.rows.filter(isAgent).toSorted(inOrder);
  /** One that ended stays in Roam's list as long as people are here by it. */
  const openLinks = () => (links?.value.rows ?? []).filter(({ expiresAt, uses, used }) => expiresAt > Date.now() && (uses === "unlimited" || used < uses));
  /** Undefined without open links. */
  const invites = (): JsonRecord | undefined => {
    const open = openLinks();
    if (open.length === 0) return undefined;
    const until = new Date(Math.max(...open.map(({ expiresAt }) => expiresAt))).toLocaleString("en-US", { month: "short", day: "numeric", hour: "numeric", minute: "2-digit" });
    const one = open.length === 1;
    return { kind: "item", id: "invites", title: `${count(open.length, "invite link")} ${one ? "is" : "are"} open`, subtitle: `${one ? "Until" : "The last until"} ${until}`, symbol: "link" };
  };
  return {
    sources: [at.info, list, ...(links ? [links] : [])] as readonly NativeWatchable<unknown>[],
    /** When the next open link ends: its list doesn't tell. */
    next: () => openLinks().reduce<number | undefined>((soonest, { expiresAt }) => Math.min(soonest ?? expiresAt, expiresAt), undefined),
    /** The rows of the section on the page of place `id`. */
    section: (id: string): JsonRecord[] => {
      const { value: info } = at.info;
      const [named, sessions, open] = [people(), agents(), invites()];
      const long = named.length > FULL;
      return [
        ...(info.present && info.private ? [{ kind: "text", id: "private", text: PRIVATE, tone: "secondary" }] : []),
        ...(long ? named.slice(0, SHORT) : named).map((row) => rowOf(row, "all")),
        ...(long ? [{ kind: "item", id: "access-all", title: `All ${named.length} people and groups`, symbol: "list.bullet", push: `${id}/access` }] : []),
        ...(sessions.length > AGENTS
          ? [{ kind: "item", id: "access-agents", title: `Agents of ${sessions.length} sessions`, subtitle: [...new Set(sessions.map(rolesOf))].join(", "), symbol: "sparkles", push: `${id}/access-agents` }]
          : sessions.map((row) => rowOf(row, "all"))),
        ...(open ? [open] : []),
      ];
    },
    people: () => people().map((row) => rowOf(row, "all")),
    agents: () => agents().map((row) => rowOf(row, "agents")),
  };
}

const LISTS = { access: ["Who has access", "people"], "access-agents": ["Sessions' agents", "agents"] } as const;

/** `<id>/access` and `<id>/access-agents`, from row `from` on. Undefined for any other page of `oppi.place.page`. */
export function accessScreen(name: string): Page | undefined {
  const [id = "", which = "", from = "0", more] = name.split("/");
  if (!Object.hasOwn(LISTS, which) || !/^\d{1,6}$/.test(from) || more !== undefined) return undefined;
  const [title, list] = LISTS[which as keyof typeof LISTS];
  const at = Number(from);
  return async (ctx, tell) => {
    const tree = await followed(await openPlaces(ctx), ctx);
    const places = () => placesOf(tree.value.rows);
    if (!places().get(id)?.here) throw new Gone();
    const access = await openAccess(ctx, id as WorkspaceId, (above) => places().get(above)?.title ?? "a place above");
    if (access === undefined) throw new Gone();
    await keep([tree, ...access.sources], ctx, () => {
      const rows = access[list]();
      const end = at + PART;
      return {
        title,
        ...(rows.length > FULL ? { search: { prompt: "Search names" } } : {}),
        sections: [{ id: which, rows: rows.slice(at, end), ...(rows.length > end ? { more: { title: "Load more", page: `${id}/${which}/${end}` } } : {}) }],
      };
    }, tell);
  };
}
