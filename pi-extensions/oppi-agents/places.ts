// What is asked of Roam about projects and sessions.

import { agentKind, type Ctx, type Host, idOf, isChordError, PI_WORKSPACE, type PiRoamPrincipal, RolePlaces, sessionOf, ThingsList, until, withTicks, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { MessagesKind } from "@earendil-works/pi-roam/v1/agent-to-agent";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { McpServerKind } from "@earendil-works/pi-roam/v1/mcp";
import { AgentTools, type ModelChoice } from "@earendil-works/pi-roam/v1/harness";
import { builtInKindOf, SessionModels } from "@earendil-works/pi-roam/v1/providers";
import { AgentConversation, AgentKind, ROOT_MAIN, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { Things } from "@earendil-works/pi-roam/v1/server";
import { namedProviders } from "./provider-ids.ts";
import type { SavedAgent } from "./saved.ts";

type Roam = Pick<Host<PiRoamPrincipal>, "root">;
/** Runs `work` as the server, or as `principal`, with what Roam lets them do now. */
export const inRoam = <T>(host: Roam, work: (ctx: Ctx) => Promise<T>, ctx: Ctx, principal?: PiRoamPrincipal): Promise<T> => host.root((own) => work(own as Ctx), ctx, ...(principal ? [{ principal }] : []));

export const isForbidden = (error: unknown) => isChordError(error, "forbidden");
export const rowsAt = async (kind: string, from: string, workspace: WorkspaceId, root: Ctx) => (await until((await root.get(ThingsList, { workspace, kind: kind as never, from: from as never })).list, () => true, root)).rows;

/**
 * Roam's own fence between places: the Agent to agent in effect there. Agents of two places with another one don't reach
 * each other, and a place with another one than Global's is closed. Undefined: agents there reach nobody.
 */
export const networkAt = async (workspace: WorkspaceId, root: Ctx): Promise<string | undefined> => (await rowsAt(MessagesKind.name, "", workspace, root)).findLast(({ hidden }) => !hidden)?.thing;

/** Whether an agent may work in `project`. */
export const worksAt = async ({ worksIn }: Pick<SavedAgent, "worksIn">, project: WorkspaceId, root: Ctx): Promise<boolean> =>
  worksIn === "everywhere" ? (await networkAt(project, root)) === (await networkAt(PI_WORKSPACE, root)) : worksIn.includes(project);

/** The projects `principal` has a role in; `sessions`: only those where they may start sessions. */
export const projectsOf = async (sessions: boolean, own: Ctx) =>
  (await until((await own.get(RolePlaces, { under: PI_WORKSPACE, kind: Project.name, containers: false, makes: sessions ? SessionWorkspace.name : "", activity: false })).list, () => true, own)).rows;

/**
 * `name`: the model's. `shown`: what the Oppi plugin calls it to the app. `former`: what it called it before an
 * endpoint went by its own name. `from`: the provider's name for people, "Anthropic", or
 * "Work (Anthropic)" for one with a name of its own, or the name of one you added.
 */
export type Offered = Pick<ModelChoice, "provider" | "model"> & { readonly id: string; readonly name: string; readonly shown: string; readonly former?: string; readonly from: string };
/** The model `shown` names, or named before. */
export const findOffered = (models: readonly Offered[], shown: string): Offered | undefined => models.find((each) => each.shown === shown || each.former === shown);
/**
 * The models new sessions in `workspace` may use, or those of session `workspace` itself, the nearest provider's first.
 * `id` is what an agent's model is called, `anthropic/claude-…`: a provider Roam brings goes by its type, which nobody can
 * give another, and any other by its name, unless that is the type of one Roam brings. `shown` is what the Oppi plugin
 * calls it to the app (`namedProviders`).
 */
export async function modelsAt(workspace: WorkspaceId, agents: "new" | "own", root: Ctx): Promise<Offered[]> {
  const [offers, things] = await Promise.all([root.get(SessionModels, { workspace, agents }), root.get(Things, {})]);
  const listing = withTicks(offers, "worker");
  if (listing === undefined) return [];
  await until(listing.complete, (complete) => complete, root);
  const rows = await Promise.all(namedProviders(await listing.list({}, root)).map(async (row) => ({ row, kind: await things.kindOf({ thing: row.provider as never }, root) })));
  return rows.flatMap(({ row: { id: shown, formerId, provider, name: called, providerName, models }, kind }) => {
    const type = kind?.startsWith(BUILT_IN) ? kind.slice(BUILT_IN.length) : "";
    const named = called.toLowerCase().replaceAll(/[^a-z0-9]+/g, "-");
    const before = isBuiltIn(type) ? type : isBuiltIn(named) ? undefined : named;
    const from = isBuiltIn(type) && called.toLowerCase() !== providerName.toLowerCase() ? `${called} (${providerName})` : called;
    return before === undefined ? [] : models.map(({ model, name }) => ({
      id: `${before}/${model}`,
      provider,
      model,
      name,
      shown: `${shown}/${model}`,
      ...(formerId ? { former: `${formerId}/${model}` } : {}),
      from,
    }));
  });
}
const BUILT_IN = "pi.providers.";
const isBuiltIn = (type: string) => builtInKindOf(type as never) !== undefined;

/** What the coding tools and code mode are called to people. */
const OWN_TOOLS = [["read", "Read files"], ["write", "Write files"], ["edit", "Edit files"], ["bash", "Run commands"], ["codemode", "Scripts"]] as const;
/** Kinds of tools that aren't one group: those above, and those Roam takes from every agent with a list. */
const NO_GROUP: readonly string[] = ["pi.tools.coding", "pi.harness.codemode", "pi.subagents.tools", MessagesKind.name, "pi.control.plugins", "pi.control.tools"];
/** Its thing only switches these: they are the `Workspace` contract's. */
const PLACES = "pi.harness.places";
/** An MCP server's part of its tools' names, as Pi Roam makes it of its alias or its name. */
const partOf = (name: string) => name.replaceAll(/[^A-Za-z0-9]+/g, "_").replaceAll(/^_|_$/g, "").slice(0, 30).replace(/_$/, "") || "server";

/** The tools an agent may be given in `places`, by the name Pi Roam's own list of a subagent's tools takes, and what people call them. */
export async function toolsAt(places: readonly WorkspaceId[], root: Ctx): Promise<{ readonly id: string; readonly name: string }[]> {
  const found = new Map<string, string>(OWN_TOOLS);
  await Promise.all(places.map(async (workspace) => {
    const [groups, servers] = await Promise.all([rowsAt(AgentTools.name, "", workspace, root), rowsAt(McpServerKind.name, "", workspace, root)]);
    for (const { kind, name, available } of groups) if (available && !NO_GROUP.includes(kind)) found.set(agentKind(kind === PLACES ? Workspace.name : kind), name);
    await Promise.all(servers.filter(({ available }) => available).map(async (row) => {
      const alias = withTicks(await root.get(McpServerKind.contract, { workspace, thing: idOf(McpServerKind, row)! }), "read")?.alias.value;
      found.set(`mcp__${partOf(alias || row.name)}`, row.name);
    }));
  }));
  return [...found].map(([id, name]) => ({ id, name }));
}

/** The agent thing of a session, held as the server. */
export async function agentOf(session: WorkspaceId, root: Ctx) {
  const { list } = await root.get(ThingsList, { workspace: session, kind: AgentKind.name, from: "" });
  const { rows } = await until(list, (now) => now.rows.length > 0, root);
  return root.get(AgentKind.contract, { workspace: session, thing: idOf(AgentKind, rows[0]!)! });
}

/** Puts a session away; one that is away or gone already stays so. */
export async function putAway(session: WorkspaceId, root: Ctx): Promise<void> {
  try {
    const { parent } = (await root.get(Workspace, { workspace: session })).info.value;
    if (parent !== null) await withTicks(await root.get(Workspace, { workspace: parent }), "move")!.archiveWorkspace({ workspace: session, archived: true }, root);
  } catch (error) {
    if (!isForbidden(error)) throw error;
  }
}

/** Whether anybody has written to the session's main agent. */
export async function isWrittenIn(session: WorkspaceId, root: Ctx): Promise<boolean> {
  const read = withTicks(await root.get(AgentConversation, { session: sessionOf(session), conversation: ROOT_MAIN }), "read")!;
  const { items } = await read.entries({ limit: 100, order: "ascending" }, root);
  return (items as { readonly data?: { readonly author?: unknown } }[]).some(({ data }) => data?.author !== undefined);
}

/** Whether the session is there: neither put away nor removed. */
export const isLive = async (session: WorkspaceId, root: Ctx): Promise<boolean> => {
  try {
    await root.get(Workspace, { workspace: session });
    return true;
  } catch (error) {
    if (isForbidden(error)) return false;
    throw error;
  }
};
