// Who may change a saved agent, and what one may be. The page and the phone both write by these functions alone, as the
// person who asks.

import { createHash } from "node:crypto";
import { type Ctx, type EpochMs, type PersonId, type PiRoamPrincipal, PI_WORKSPACE, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { type AgentRow, AgentStore } from "./agents-store.ts";
import type { Change, Fields, Options, Picture, Saving } from "./contract.ts";
import { isAdmin, nameOf } from "./list.ts";
import { inRoam, modelsAt, projectsOf, toolsAt } from "./places.ts";
import { pictureOf } from "./pictures.ts";
import { refusal } from "./refusal.ts";

type Person = Extract<PiRoamPrincipal, { kind: "person" }>;
type Host = Parameters<typeof inRoam>[0];

/** With these an agent could switch off what limits it. */
export const CONTROL: readonly string[] = ["pi__control__plugins", "pi__control__tools"];
const [NAME_MAX, PURPOSE_MAX, ROLE_MAX] = [80, 1_000, 100_000];
/** A new agent is a plain chat with a role until its person says more. */
const NEW: Omit<Fields, "name" | "role" | "model"> = {
  purpose: "", thinking: "medium", tools: null, projects: null, mayStart: [], otherModels: [], whenAgentStarts: "session", lasting: false, chatStyle: null,
};
const SAVED = "Nothing was saved.";

const fieldsOf = (row: AgentRow): Fields => ({
  name: row.name, purpose: row.purpose, role: row.role, model: row.model, thinking: row.thinking as Fields["thinking"], tools: row.tools, projects: row.projects as WorkspaceId[] | null, mayStart: row.mayStart, otherModels: row.otherModels,
  whenAgentStarts: row.whenAgentStarts as Fields["whenAgentStarts"], lasting: row.lasting, chatStyle: row.chatStyle === "" ? null : (row.chatStyle as Fields["chatStyle"]),
});
const rowOf = ({ chatStyle, ...fields }: Fields) => ({ ...fields, chatStyle: chatStyle ?? "" });
/** The same request of the same person is one agent. */
const idOf = (person: PersonId, request: string) => createHash("sha256").update(JSON.stringify([person, request])).digest("hex").slice(0, 32);

export function editing(host: () => Host) {
  const store = (ctx: Ctx) => ctx.get(AgentStore, {});
  const asServer = <T>(work: (root: Ctx) => Promise<T>, ctx: Ctx) => inRoam(host(), work, ctx);
  const all = (ctx: Ctx) => asServer(async (root) => (await store(root)).all({}, root), ctx);

  /** What `next` may not be, in words. `was`: what it is now, which may have what isn't there any more. */
  const wrongWith = async (next: Fields, was: Fields | undefined, rows: readonly AgentRow[], by: Person, ctx: Ctx): Promise<string | undefined> => {
    const { name, purpose, role, model, tools, projects, mayStart, otherModels, whenAgentStarts } = next;
    if (name === "" || /[\p{Cc}\p{Zl}\p{Zp}]/u.test(name) || name.length > NAME_MAX) return `It needs a name of one line, at most ${NAME_MAX} characters.`;
    if (purpose.length > PURPOSE_MAX) return `What it is for may have at most ${PURPOSE_MAX} characters.`;
    if (role === "" || role.length > ROLE_MAX) return `It needs instructions, at most ${ROLE_MAX.toLocaleString("en")} characters.`;
    if (model === "") return "It needs a model.";
    if ([model, ...otherModels].some((each) => each !== was?.model && was?.otherModels.includes(each) !== true)) {
      const offered = new Set((await asServer((root) => modelsAt(PI_WORKSPACE, "new", root), ctx)).map(({ id }) => id));
      const missing = [model, ...otherModels].find((each) => !offered.has(each) && each !== was?.model && was?.otherModels.includes(each) !== true);
      if (missing !== undefined) return `The model ${missing} isn't offered here. Choose another.`;
    }
    if (tools?.some((tool) => CONTROL.includes(tool))) return "An agent with a list of tools can't have those that switch tools and plugins.";
    if (tools !== null && mayStart.length > 0) return "One that may start others gets every tool of its project: Pi Roam takes the tools for that from every agent with a list. Choose every tool, or nobody to start.";
    if (tools === null && whenAgentStarts === "subagent") return "As a subagent it needs a list of tools of its own. Choose them, or let it get a session.";
    const fresh = mayStart.filter((id) => was?.mayStart.includes(id) !== true);
    if (fresh.some((id) => rows.find(({ agent }) => agent === id)?.person !== by.person)) return "It may start only agents of yours.";
    if (projects?.length === 0 && was?.projects?.length !== 0) return "Choose a project it works in, or every project.";
    const places = projects?.filter((id) => was?.projects?.includes(id) !== true) ?? [];
    if (places.length > 0) {
      const seen = new Set((await inRoam(host(), (own) => projectsOf(false, own), ctx, by)).map(({ workspace }) => workspace));
      if (places.some((id) => !seen.has(id))) return "One of those projects isn't there any more. Choose again.";
    }
    return undefined;
  };
  const tidy = ({ name, purpose, role, ...rest }: Fields): Fields => ({ ...rest, name: name.trim(), purpose: purpose.trim(), role: role.replaceAll("\r\n", "\n").trim() });
  const mine = async (by: Person, agent: string, ctx: Ctx, alsoAdmin = false) => {
    const rows = await all(ctx);
    const row = rows.find((each) => each.agent === agent);
    // One its reader may not see is one that isn't there; whoever isn't Admin of Global sees nobody's instructions.
    const admin = await isAdmin(host(), by, ctx);
    if (row === undefined || !admin) throw refusal(`That agent isn't there any more, or you may not change it. ${SAVED}`);
    if (row.person !== by.person && !alsoAdmin) throw refusal(`Only whoever made ${row.name} may change it. ${SAVED}`);
    return { row, rows };
  };
  const savingOf = ({ agent, version }: AgentRow): Saving => ({ agent, version, newer: null });
  /** Writes what `change` makes of the agent, as often as somebody else is quicker. */
  const write = async (by: Person, agent: string, version: number | undefined, alsoAdmin: boolean, change: (row: AgentRow, rows: readonly AgentRow[]) => Promise<Partial<AgentRow>>, ctx: Ctx, picture?: Picture): Promise<Saving> => {
    for (;;) {
      const { row, rows } = await mine(by, agent, ctx, alsoAdmin);
      if (version !== undefined && version !== row.version) return { ...savingOf(row), newer: { by: await nameOf(host(), row.changedBy, ctx), at: row.changedAt } };
      const next: AgentRow = { ...row, ...(await change(row, rows)), version: row.version + 1, changedBy: by.person, changedAt: Date.now() as EpochMs };
      const done = await asServer(async (root) => (await store(root)).put({ row: next, was: row.version, ...(picture ? { picture } : {}) }, root), ctx);
      if (done === "taken") throw refusal(`There is already an agent named ${next.name}. ${SAVED}`);
      if (done === "done") return savingOf(next);
    }
  };

  /** `version`: the one the change began from; undefined: whatever it is now. */
  const changeTo = (by: Person, agent: string, version: number | undefined, fields: Change, ctx: Ctx): Promise<Saving> =>
    write(by, agent, version, false, async (row, rows) => {
      const was = fieldsOf(row);
      const next = tidy({ ...was, ...given(fields) });
      const wrong = await wrongWith(next, was, rows, by, ctx);
      if (wrong !== undefined) throw refusal(`${wrong} ${SAVED}`);
      return rowOf(next);
    }, ctx);
  const onlyAdmin = async (by: Person, ctx: Ctx) => {
    if (!(await isAdmin(host(), by, ctx))) throw refusal(`Only an Admin of this Pi makes agents. ${SAVED}`);
  };

  return {
    options: async (by: Person, ctx: Ctx): Promise<Options> => {
      await onlyAdmin(by, ctx);
      const projects = await inRoam(host(), (own) => projectsOf(false, own), ctx, by);
      const [tools, models] = await asServer((root) => Promise.all([toolsAt([PI_WORKSPACE, ...projects.map(({ workspace }) => workspace)], root), modelsAt(PI_WORKSPACE, "new", root)]), ctx);
      return { tools, models: models.map(({ id, provider, model }) => ({ id, provider, model })), projects: projects.map(({ workspace, name }) => ({ workspace, name })).sort((a, b) => a.name.localeCompare(b.name)) };
    },
    fields: async (by: Person, agent: string, ctx: Ctx) => {
      const { row } = await mine(by, agent, ctx);
      return { version: row.version, fields: fieldsOf(row) };
    },
    /**
     * Asked again with one `request`, as an answer was lost, what is given last counts: it is written as a change of the
     * agent as it was made. `anyway`: also over somebody else's change since.
     */
    make: async (by: Person, request: string, fields: Change, anyway: boolean, ctx: Ctx): Promise<Saving> => {
      await onlyAdmin(by, ctx);
      const agent = idOf(by.person, request);
      const next = tidy({ ...NEW, name: "", role: "", model: "", ...given(fields) });
      for (;;) {
        const rows = await all(ctx);
        const before = rows.find((each) => each.agent === agent);
        if (before !== undefined) {
          const was = fieldsOf(before);
          const same = Object.entries(next).every(([field, value]) => JSON.stringify(value) === JSON.stringify(was[field as keyof Fields]));
          return same ? savingOf(before) : changeTo(by, agent, anyway ? undefined : 1, next, ctx);
        }
        const wrong = await wrongWith(next, undefined, rows, by, ctx);
        if (wrong !== undefined) throw refusal(`${wrong} ${SAVED}`);
        const now = Date.now() as EpochMs;
        const row: AgentRow = { ...rowOf(next), agent, person: by.person, picture: "", away: false, version: 1, changedBy: by.person, changedAt: now, createdAt: now };
        const done = await asServer(async (root) => (await store(root)).put({ row, was: 0 }, root), ctx);
        if (done === "taken") throw refusal(`There is already an agent named ${next.name}. ${SAVED}`);
        if (done === "full") throw refusal(`There are too many agents, put away ones among them. ${SAVED}`);
        // The same request was quicker.
        if (done === "done") return savingOf(row);
      }
    },
    change: changeTo,
    setPicture: async (by: Person, agent: string, bytes: Uint8Array | null, ctx: Ctx): Promise<Saving> => {
      const picture = bytes === null ? undefined : pictureOf(bytes);
      if (typeof picture === "string") throw refusal(`${picture} ${SAVED}`);
      return write(by, agent, undefined, false, async () => ({ picture: picture === undefined ? "" : createHash("sha256").update(picture.bytes).digest("base64url") }), ctx, picture);
    },
    /** Any Admin of Global may: its person may have left. */
    putAway: (by: Person, agent: string, away: boolean, ctx: Ctx): Promise<Saving> => write(by, agent, undefined, true, async () => ({ away }), ctx),
  };
}
export type Editing = ReturnType<typeof editing>;

/** `fields` without those left out as `undefined`. */
const given = (fields: Change): Partial<Fields> => Object.fromEntries(Object.entries(fields).filter(([, value]) => value !== undefined));
