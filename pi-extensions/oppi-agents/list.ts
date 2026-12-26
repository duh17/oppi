// The agents as one person may see them.

import { type Ctx, type EpochMs, type PersonId, PI_WORKSPACE, type PiRoamPrincipal, withTicks, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { People } from "@earendil-works/pi-roam/v1/server";
import type { Agent, Agents } from "./contract.ts";
import type { Read, SavedAgent, Thinking } from "./saved.ts";
import { inRoam, isForbidden, modelsAt, type Offered, projectsOf, toolsAt, worksAt } from "./places.ts";

type Host = Parameters<typeof inRoam>[0];
const THINKING: Readonly<Record<Thinking, string>> = {
  off: "No thinking", minimal: "Minimal thinking", low: "Low thinking", medium: "Medium thinking", high: "High thinking", xhigh: "Extra high thinking", max: "Maximum thinking",
};

const limitsOf = ({ starts, allowed }: SavedAgent): string | null => {
  // It has every tool of its project: no limits to speak of.
  if (starts) return null;
  const can = allowed.includes("bash") ? "run commands" : allowed.includes("write") || allowed.includes("edit") ? "change files" : undefined;
  return can === undefined ? null : `It can ${can}, so these limits are rules, not walls.`;
};

/** Where an agent works, `names` being the projects its reader sees, and why they can start it in none of them; an `admin` hears more. */
export function whereOf({ name, worksIn }: Pick<SavedAgent, "name" | "worksIn">, names: readonly string[], admin: boolean): { readonly worksIn: string; readonly noProject: string } {
  const noProject = `There is no project you may start ${name} in.`;
  if (worksIn === "everywhere") return { worksIn: "Every project outside a closed one", noProject };
  if (names.length === 0) return { worksIn: "None of your projects", noProject: admin ? "None of the projects it works in is here. Choose others for it." : noProject };
  const seen = names.join(", ");
  return { worksIn: seen, noProject: admin ? `It works only in ${seen}, and you may not start sessions there: that takes the role Editor in the project.` : noProject };
}

/** Whether they are Admin of Global: only they read instructions, and make agents. */
export const isAdmin = (host: Host, by: PiRoamPrincipal, ctx: Ctx): Promise<boolean> =>
  inRoam(host, async (own) => withTicks(await own.get(Workspace, { workspace: PI_WORKSPACE }), "share") !== undefined, ctx, by).catch((error: unknown) => {
    if (isForbidden(error)) return false;
    throw error;
  });

/** The projects an agent works in: those `by` may start it in, and the names of all of them that `by` sees. */
async function worksFor(host: Host, agents: readonly SavedAgent[], by: PiRoamPrincipal, ctx: Ctx) {
  const [seen, theirs] = await Promise.all([false, true].map((sessions) => inRoam(host, (own) => projectsOf(sessions, own), ctx, by)));
  const mayStart = new Set(theirs!.map(({ workspace }) => workspace));
  return inRoam(host, async (root) =>
    new Map(await Promise.all(agents.map(async (agent) => {
      const works = await Promise.all(seen!.map(({ workspace }) => worksAt(agent, workspace, root)));
      const rows = seen!.filter((_row, at) => works[at]).map(({ workspace, name }) => ({ workspace, name })).sort((a, b) => a.name.localeCompare(b.name));
      return [agent.id, { names: rows.map(({ name }) => name), projects: rows.filter(({ workspace }) => mayStart.has(workspace)) }] as const;
    }))), ctx);
}

/** Those of `agents` that `by` may see: all for an Admin of Global, else those they may start somewhere now. */
export async function seenBy(host: Host, agents: readonly SavedAgent[], by: PiRoamPrincipal, ctx: Ctx) {
  const [admin, works] = await Promise.all([isAdmin(host, by, ctx), worksFor(host, agents, by, ctx)]);
  return { admin, works, seen: agents.filter(({ id }) => admin || works.get(id)!.projects.length > 0) };
}
/** Agent `id`; undefined: there is none, or `by` may not see it, which nobody is told apart. */
export const agentFor = async (host: Host, { agents }: Pick<Read, "agents">, id: string, by: PiRoamPrincipal, ctx: Ctx): Promise<SavedAgent | undefined> => (await seenBy(host, agents.filter((each) => each.id === id), by, ctx)).seen[0];

export async function listFor(host: Host, { agents, away }: Read, by: Extract<PiRoamPrincipal, { kind: "person" }>, ctx: Ctx): Promise<Omit<Agents, "taken" | "problem">> {
  const [{ admin, works, seen }, [models, tools]] = await Promise.all([seenBy(host, agents, by, ctx), inRoam(host, (root) => Promise.all([modelsAt(PI_WORKSPACE, "new", root), toolsAt([PI_WORKSPACE], root)]), ctx)]);
  const named = new Map(seen.map(({ id, name }) => [id, name]));
  const people = new Map(admin ? await Promise.all([...new Set(seen.map(({ changedBy }) => changedBy))].map(async (person) => [person, await nameOf(host, person, ctx)] as const)) : []);
  return {
    mayMake: admin,
    away: admin ? away.map(({ id, name }) => ({ id, name })) : [],
    agents: seen.map((agent): Agent => {
      const { id, name, purpose, whenAgentStarts, picture, chatStyle, model, role, version } = agent;
      const { names, projects } = works.get(id)!;
      const { worksIn, noProject } = whereOf(agent, names, admin);
      return {
        id, name, purpose, whenAgentStarts, projects, picture, chatStyle, version, limits: limitsOf(agent), worksIn, cant: projects.length === 0 ? noProject : null,
        tools: agent.starts ? ["Every tool of its project"] : agent.allowed.map((tool) => tools.find((each) => each.id === tool)?.name ?? tool),
        mayStart: agent.mayStart.flatMap((other) => (named.has(other) ? [{ id: other, name: named.get(other)! }] : [])),
        model: models.find((each) => each.id === model.id)?.name ?? model.id,
        thinking: THINKING[model.thinking],
        instructions: admin ? role : null,
        changed: admin ? { by: people.get(agent.changedBy)!, at: agent.changedAt as EpochMs } : null,
        mayEdit: admin && agent.person === by.person, mayPutAway: admin,
      };
    }),
  };
}
/** What people call `person`, as Pi Roam knows them now. */
export const nameOf = (host: Host, person: PersonId, ctx: Ctx): Promise<string> => inRoam(host, async (root) => (await (await root.get(People, {})).named({ person }, root))?.name ?? "Somebody", ctx);

/**
 * The agents `by` may start now, with the model each gets, in those of `projects` they may start sessions in; undefined:
 * in all of these. One whose model isn't offered there can't start, so it isn't in.
 */
export async function startableFor(host: Host, { agents }: Pick<Read, "agents">, projects: readonly WorkspaceId[] | undefined, by: PiRoamPrincipal, ctx: Ctx): Promise<(readonly [WorkspaceId, SavedAgent, Offered])[]> {
  const theirs = (await inRoam(host, (own) => projectsOf(true, own), ctx, by)).map(({ workspace }) => workspace).filter((workspace) => projects?.includes(workspace) ?? true);
  if (agents.length === 0) return [];
  return inRoam(host, async (root) =>
    (await Promise.all(theirs.map(async (project) => {
      const models = await modelsAt(project, "new", root);
      return Promise.all(agents.map(async (agent) => {
        const model = models.find(({ id }) => id === agent.model.id);
        return model !== undefined && (await worksAt(agent, project, root)) ? [[project, agent, model] as const] : [];
      }));
    }))).flat(2), ctx);
}
