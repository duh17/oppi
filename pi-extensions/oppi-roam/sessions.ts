// Roam's sessions, projects and models in the app's words, each read as the signed-in person: Roam's own rules decide
// what they see and may do.

import {
  type Ctx,
  idOf,
  PI_WORKSPACE,
  SelectionList,
  type SelectionRow,
  type SessionId,
  sessionOf,
  ThingsList,
  until,
  Workspace,
  type WorkspaceId,
  withTicks,
} from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { SessionModels } from "@earendil-works/pi-roam/v1/providers";
import { AgentConversation, AgentKind, type SessionSummary, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { lastTotals } from "./context.ts";
import type { JsonRecord } from "./core/oppi.js";
import { oppiMobile } from "./plugin.ts";

/** The sessions a person sees, newest first, and the projects they live in. */
export const Sessions = oppiMobile.selection("sessions", {
  kinds: [SessionWorkspace],
  depth: "everything",
  sort: [{ by: "touchedAt", dir: "desc" }],
});
export const Projects = oppiMobile.selection("projects", {
  kinds: [Project],
  depth: "everything",
  sort: [{ by: "touchedAt", dir: "desc" }],
});

/** The app's workspace for sessions in no project: Roam's Global. */
export const GLOBAL = "global";

export type Listing = { readonly sessions: readonly SelectionRow[]; readonly projects: readonly SelectionRow[] };

export async function openLists(ctx: Ctx) {
  const screen = oppiMobile.id("app");
  const [sessions, projects] = await Promise.all(
    [Sessions, Projects].map((selection) =>
      ctx.get(SelectionList, { screen, selection: selection.name, workspace: PI_WORKSPACE }),
    ),
  );
  return { sessions: sessions!.list, projects: projects!.list };
}

export async function listing(ctx: Ctx): Promise<Listing> {
  const lists = await openLists(ctx);
  const [sessions, projects] = await Promise.all([
    until(lists.sessions, () => true, ctx),
    until(lists.projects, () => true, ctx),
  ]);
  return { sessions: sessions.rows, projects: projects.rows };
}

/** When a session or project was made: its id is a UUIDv7, which starts with the time. */
export function madeAt(id: string): number {
  return Number.parseInt(id.replaceAll("-", "").slice(0, 12), 16);
}

export function workspaceIdOf(row: SelectionRow, projects: readonly SelectionRow[]): string {
  return projects.some((project) => project.row === row.parent) ? row.parent : GLOBAL;
}

export function workspaceViews({ projects }: Listing): JsonRecord[] {
  const views = projects.map((project) => ({
    id: project.row as string,
    name: project.name,
    createdAt: madeAt(project.row),
    updatedAt: project.touchedAt as number,
  }));
  return [...views, { id: GLOBAL, name: "Global", createdAt: 0, updatedAt: 0 }];
}

export function sessionView(row: SelectionRow, { projects }: Pick<Listing, "projects">, ctx: Ctx): JsonRecord {
  const summary = row.summary as SessionSummary | null;
  const workspaceId = workspaceIdOf(row, projects);
  return {
    id: row.row,
    workspaceId,
    workspaceName: projects.find((project) => project.row === workspaceId)?.name ?? "Global",
    name: row.name,
    status: summary?.run === "busy" ? "busy" : "ready",
    createdAt: madeAt(row.row),
    lastActivity: row.touchedAt,
    ...(summary?.answeredAt ? { lastAgentReplyAt: summary.answeredAt } : {}),
    messageCount: summary?.answeredAt ? 1 : 0,
    ...lastTotals(ctx, row.row),
    runtime: "oppi",
    engine: "durable",
  };
}

export function workspaceSummaries(listing: Listing): JsonRecord[] {
  return workspaceViews(listing).map(({ id }) => {
    const sessions = listing.sessions.filter((row) => workspaceIdOf(row, listing.projects) === id);
    return {
      workspaceId: id,
      activeCount: sessions.length,
      stoppedCount: 0,
      hasAttention: sessions.some((row) => row.attention === "needs-you"),
      hasErrorRoot: false,
      ...(sessions[0] ? { latestActivity: sessions[0].touchedAt } : {}),
    };
  });
}

/** Session `id`'s agent and main conversation, held as the caller; Roam refuses a session they may not read. */
export async function openSession(ctx: Ctx, id: string) {
  const session: SessionId = sessionOf(id as WorkspaceId);
  const things = await ctx.get(ThingsList, { workspace: session, kind: AgentKind.name, from: "" });
  const [row] = (await until(things.list, (list) => list.rows.length > 0, ctx)).rows;
  const thing = row && idOf(AgentKind, row);
  if (!thing) throw new Error("This session has no agent.");
  const agent = await ctx.get(AgentKind.contract, { workspace: session, thing });
  const main = await until(agent.main, (key) => key !== null, ctx);
  if (main === null) throw new Error("This session has no conversation.");
  const feed = await ctx.get(AgentConversation, { session, conversation: main });
  return { session, agent, conversation: main, feed };
}
export type OpenSession = Awaited<ReturnType<typeof openSession>>;

/** What a tick gives (`withTicks`), or an error in the reader's words when their role doesn't give it. */
export function allowed<T>(held: T | undefined, act: string): T {
  if (held === undefined) throw new Error(`Your role here doesn't let you ${act}.`);
  return held;
}

/** A model as the app names it: `<provider>/<model>`, the provider a short name for Roam's provider thing. */
export type Model = {
  readonly id: string;
  readonly provider: string;
  readonly thing: string;
  readonly model: string;
  readonly name: string;
  readonly contextWindow: number;
  readonly reasoning: boolean;
};

/** Runs `work` as the server, for the few reads Roam gives only to server code. */
export type AsServer = <T>(work: (root: Ctx) => Promise<T>) => Promise<T>;

/**
 * The models agents in `workspace` may use: a session's own agents, or a new session's. Read as the server (`ctx`): Roam
 * gives people the same list only in pieces. Call it only for a workspace the person was let in to.
 */
export async function modelsIn(ctx: Ctx, workspace: WorkspaceId, agents: "own" | "new"): Promise<Model[]> {
  const models = await ctx.get(SessionModels, { workspace, agents });
  const worker = allowed(withTicks(models, "worker"), "list models");
  await until(worker.complete, (complete) => complete, ctx);
  const names = new Set<string>();
  // Nearest last in Roam's list, and the nearest login of a provider keeps its plain name.
  return (await worker.list({}, ctx)).toReversed().flatMap((row) => {
    const plain = row.providerName.toLowerCase().replaceAll(/[^a-z0-9]+/g, "-");
    let provider = plain;
    for (let count = 2; names.has(provider); count += 1) provider = `${plain}-${count}`;
    names.add(provider);
    return row.models.map((model) => ({
      id: `${provider}/${model.model}`,
      provider,
      thing: row.provider as string,
      model: model.model as string,
      name: model.name,
      contextWindow: model.contextWindow,
      reasoning: model.reasoning,
    }));
  });
}

/** The place a new session goes for the app's workspace `id`. */
export function placeOf(id: string): WorkspaceId {
  return id === GLOBAL ? PI_WORKSPACE : (id as WorkspaceId);
}

export async function createSession(
  ctx: Ctx,
  workspace: string,
  { name, model }: { name?: string | undefined; model?: { provider: string; model: string; thinking: string } | undefined },
): Promise<string> {
  const place = await ctx.get(Workspace, { workspace: placeOf(workspace) });
  const made = await allowed(place.makeWorkspace, "start a session here")(
    {
      kind: SessionWorkspace.name,
      name: name ?? "New session",
      input: { ...(model ? { model } : {}), ...(name ? {} : { nameFromFirstMessage: true }) },
    },
    ctx,
  );
  return made.workspace;
}
