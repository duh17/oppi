// The agents as one person may see them.

import { homedir } from "node:os";
import { type Ctx, PI_WORKSPACE, type PiRoamPrincipal, withTicks, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import type { Agent, Agents } from "./contract.ts";
import type { Read, Saved, Thinking } from "./folder.ts";
import { inRoam, isForbidden, modelsAt, type Offered, projectsOf, worksAt } from "./places.ts";

type Host = Parameters<typeof inRoam>[0];
const THINKING: Readonly<Record<Thinking, string>> = {
  off: "No thinking", minimal: "Minimal thinking", low: "Low thinking", medium: "Medium thinking", high: "High thinking", xhigh: "Extra high thinking", max: "Maximum thinking",
};

const limitsOf = ({ starts, allowed }: Saved): string | null => {
  // It has every tool of its project: no limits to speak of.
  if (starts) return null;
  const can = allowed.includes("bash") ? "run commands" : allowed.includes("write") || allowed.includes("edit") ? "change files" : undefined;
  return can === undefined ? null : `It can ${can}, so these limits are rules, not walls.`;
};

/** `path` as an agent's file has it, `~` for the home folder. */
const shortOf = (path: string) => (`${path}/`.startsWith(`${homedir()}/`) ? `~${path.slice(homedir().length)}` : path);

/**
 * Where an agent works, `names` being the projects its reader sees, and why they can start it in none of them. Its folders
 * are from its file, so only an `admin` is told them. A project they don't see is said to nobody: to them there is none.
 */
export function whereOf({ name, worksIn }: Pick<Saved, "name" | "worksIn">, names: readonly string[], admin: boolean): { readonly worksIn: string; readonly noProject: string } {
  const noProject = `There is no project you may start ${name} in.`;
  if (worksIn === "everywhere") return { worksIn: "Every project outside a closed one", noProject };
  const [first, ...more] = admin ? worksIn : [];
  if (names.length > 0) {
    const seen = names.join(", ");
    return { worksIn: seen, noProject: first === undefined ? noProject : `It works only in ${seen}, and you may not start sessions there: that takes the role Editor in the project.` };
  }
  if (first === undefined) return { worksIn: "None of your projects", noProject };
  const folders = `${shortOf(first)}${more.length === 0 ? "" : ` and ${more.length} more folder${more.length === 1 ? "" : "s"}`}`;
  return {
    worksIn: `${folders} (none of your projects)`,
    noProject: `It works only in ${folders}. None of your projects has ${more.length === 0 ? "this folder: make a project with it" : "one of them: make a project with one"}.`,
  };
}

/** Whether they are Admin of Global: the files tell about their owner, so only they read them here. */
const isAdmin = (host: Host, by: PiRoamPrincipal, ctx: Ctx): Promise<boolean> =>
  inRoam(host, async (own) => withTicks(await own.get(Workspace, { workspace: PI_WORKSPACE }), "share") !== undefined, ctx, by).catch((error: unknown) => {
    if (isForbidden(error)) return false;
    throw error;
  });

/** The projects an agent works in: those `by` may start it in, and the names of all of them that `by` sees. */
async function worksFor(host: Host, agents: readonly Saved[], by: PiRoamPrincipal, ctx: Ctx) {
  const [seen, theirs] = await Promise.all([false, true].map((sessions) => inRoam(host, (own) => projectsOf(sessions, own), ctx, by)));
  const mayStart = new Set(theirs!.map(({ workspace }) => workspace));
  return inRoam(host, async (root) =>
    new Map(await Promise.all(agents.map(async (agent) => {
      const works = await Promise.all(seen!.map(({ workspace }) => worksAt(agent, workspace, root)));
      const rows = seen!.filter((_row, at) => works[at]).map(({ workspace, name }) => ({ workspace, name })).sort((a, b) => a.name.localeCompare(b.name));
      return [agent.id, { names: rows.map(({ name }) => name), projects: agent.cant === null ? rows.filter(({ workspace }) => mayStart.has(workspace)) : [] }] as const;
    }))), ctx);
}

/** Those of `agents` that `by` may see: all for an Admin of Global, else those they may start somewhere now. */
export async function seenBy(host: Host, agents: readonly Saved[], by: PiRoamPrincipal, ctx: Ctx) {
  const [admin, works] = await Promise.all([isAdmin(host, by, ctx), worksFor(host, agents, by, ctx)]);
  return { admin, works, seen: agents.filter(({ id }) => admin || works.get(id)!.projects.length > 0) };
}
/** Agent `id`; undefined: there is none, or `by` may not see it, which nobody is told apart. */
export const agentFor = async (host: Host, { agents }: Read, id: string, by: PiRoamPrincipal, ctx: Ctx): Promise<Saved | undefined> => (await seenBy(host, agents.filter((each) => each.id === id), by, ctx)).seen[0];

export async function listFor(host: Host, { agents, problem }: Read, by: PiRoamPrincipal, ctx: Ctx): Promise<Agents> {
  const [{ admin, works, seen }, models] = await Promise.all([seenBy(host, agents, by, ctx), inRoam(host, (root) => modelsAt(PI_WORKSPACE, "new", root), ctx)]);
  const named = new Map(seen.map(({ id, name }) => [id, name]));
  return {
    problem: admin ? problem : null,
    agents: seen.map((agent): Agent => {
      const { id, name, purpose, whenAgentStarts, tools, without, picture, chatStyle, cant, model, role, file } = agent;
      const { names, projects } = works.get(id)!;
      const { worksIn, noProject } = whereOf(agent, names, admin);
      return {
        id, name, purpose, whenAgentStarts, projects, picture, chatStyle, tools: [...tools], limits: limitsOf(agent), without: [...without],
        worksIn, cant: cant ?? (projects.length === 0 ? noProject : null),
        mayStart: agent.mayStart.flatMap((other) => (named.has(other) ? [{ id: other, name: named.get(other)! }] : [])),
        model: models.find((each) => each.id === model.id)?.name ?? model.id,
        thinking: model.id === "" ? "" : THINKING[model.thinking],
        instructions: admin ? role : null,
        file: admin ? file : null,
      };
    }),
  };
}

/**
 * The agents `by` may start now, with the model each gets, in those of `projects` they may start sessions in; undefined:
 * in all of these. One whose model isn't offered there can't start, so it isn't in.
 */
export async function startableFor(host: Host, { agents }: Read, projects: readonly WorkspaceId[] | undefined, by: PiRoamPrincipal, ctx: Ctx): Promise<(readonly [WorkspaceId, Saved, Offered])[]> {
  const theirs = (await inRoam(host, (own) => projectsOf(true, own), ctx, by)).map(({ workspace }) => workspace).filter((workspace) => projects?.includes(workspace) ?? true);
  const able = agents.filter(({ cant }) => cant === null);
  if (able.length === 0) return [];
  return inRoam(host, async (root) =>
    (await Promise.all(theirs.map(async (project) => {
      const models = await modelsAt(project, "new", root);
      return Promise.all(able.map(async (agent) => {
        const model = models.find(({ id }) => id === agent.model.id);
        return model !== undefined && (await worksAt(agent, project, root)) ? [[project, agent, model] as const] : [];
      }));
    }))).flat(2), ctx);
}
