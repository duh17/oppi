// What is asked of Roam about projects and sessions.

import { realpath } from "node:fs/promises";
import { type Ctx, type Host, idOf, isChordError, PI_WORKSPACE, type PiRoamPrincipal, RolePlaces, sessionOf, ThingsList, until, withTicks, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { MessagesKind } from "@earendil-works/pi-roam/v1/agent-to-agent";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { ThisDevice } from "@earendil-works/pi-roam/v1/environments";
import type { ModelChoice } from "@earendil-works/pi-roam/v1/harness";
import { builtInKindOf, SessionModels } from "@earendil-works/pi-roam/v1/providers";
import { AgentConversation, AgentKind, ROOT_MAIN, SessionDefaultsKind, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { Things } from "@earendil-works/pi-roam/v1/server";
import type { Saved } from "./folder.ts";

type Roam = Pick<Host<PiRoamPrincipal>, "root">;
/** Runs `work` as the server, or as `principal`, with what Roam lets them do now. */
export const inRoam = <T>(host: Roam, work: (ctx: Ctx) => Promise<T>, ctx: Ctx, principal?: PiRoamPrincipal): Promise<T> => host.root((own) => work(own as Ctx), ctx, ...(principal ? [{ principal }] : []));

export const isForbidden = (error: unknown) => isChordError(error, "forbidden");
const rowsAt = async (kind: string, from: string, workspace: WorkspaceId, root: Ctx) => (await until((await root.get(ThingsList, { workspace, kind: kind as never, from: from as never })).list, () => true, root)).rows;

/**
 * Roam's own fence between places: the Agent to agent in effect there. Agents of two places with another one don't reach
 * each other, and a place with another one than Global's is closed. Undefined: agents there reach nobody.
 */
export const networkAt = async (workspace: WorkspaceId, root: Ctx): Promise<string | undefined> => (await rowsAt(MessagesKind.name, "", workspace, root)).findLast(({ hidden }) => !hidden)?.thing;

/** The folder of a project on this computer as the disk has it; undefined: it has none here. */
async function folderAt(project: WorkspaceId, root: Ctx): Promise<string | undefined> {
  const [row] = await rowsAt(SessionDefaultsKind.name, "here", project, root);
  const thing = row && idOf(SessionDefaultsKind, row);
  if (thing === undefined) return undefined;
  const { location } = await until(withTicks(await root.get(SessionDefaultsKind.contract, { workspace: project, thing }), "read")!.defaults, () => true, root);
  const device = (await rowsAt(ThisDevice.name, "", PI_WORKSPACE, root)).at(-1)?.thing;
  return location?.kind === "folder" && location.location.machine === device ? realFolder(location.location.folder) : undefined;
}
const realFolder = (path: string) => realpath(path).catch(() => path);

/** Whether an agent may work in `project`, as its entry in `roam.json` says. */
export async function worksAt({ worksIn }: Pick<Saved, "worksIn">, project: WorkspaceId, root: Ctx): Promise<boolean> {
  if (worksIn === "everywhere") return (await networkAt(project, root)) === (await networkAt(PI_WORKSPACE, root));
  const folder = await folderAt(project, root);
  return folder !== undefined && (await Promise.all(worksIn.map(realFolder))).includes(folder);
}

/** The projects `principal` has a role in; `sessions`: only those where they may start sessions. */
export const projectsOf = async (sessions: boolean, own: Ctx) =>
  (await until((await own.get(RolePlaces, { under: PI_WORKSPACE, kind: Project.name, containers: false, makes: sessions ? SessionWorkspace.name : "", activity: false })).list, () => true, own)).rows;

/**
 * `name`: the model's. `shown`: what the Oppi plugin calls it to the app. `from`: the provider's name for people,
 * "Anthropic", or "Work (Anthropic)" for one with a name of its own, or the name of one you added.
 */
export type Offered = Pick<ModelChoice, "provider" | "model"> & { readonly id: string; readonly name: string; readonly shown: string; readonly from: string };
/**
 * The models new sessions in `workspace` may use, or those of session `workspace` itself, the nearest provider's first.
 * `id` is what an agent's file calls it, `anthropic/claude-…`: a provider Roam brings goes by its type, which nobody can
 * give another, and any other by its name, unless that is the type of one Roam brings. `shown` is what the Oppi plugin
 * calls it to the app: by its provider's name, and the nearest of two with one name has it plain.
 */
export async function modelsAt(workspace: WorkspaceId, agents: "new" | "own", root: Ctx): Promise<Offered[]> {
  const [offers, things] = await Promise.all([root.get(SessionModels, { workspace, agents }), root.get(Things, {})]);
  const listing = withTicks(offers, "worker");
  if (listing === undefined) return [];
  await until(listing.complete, (complete) => complete, root);
  const rows = await Promise.all((await listing.list({}, root)).toReversed().map(async (row) => ({ row, kind: await things.kindOf({ thing: row.provider as never }, root) })));
  const names = new Map<string, number>();
  return rows.flatMap(({ row: { provider, name: called, providerName, models }, kind }) => {
    const type = kind?.startsWith(BUILT_IN) ? kind.slice(BUILT_IN.length) : "";
    const [named, plain] = [called, providerName].map((each) => each.toLowerCase().replaceAll(/[^a-z0-9]+/g, "-")) as [string, string];
    const count = (names.get(plain) ?? 0) + 1;
    names.set(plain, count);
    const shown = count === 1 ? plain : `${plain}-${count}`;
    const before = isBuiltIn(type) ? type : isBuiltIn(named) ? undefined : named;
    const from = isBuiltIn(type) && called.toLowerCase() !== providerName.toLowerCase() ? `${called} (${providerName})` : called;
    return before === undefined ? [] : models.map(({ model, name }) => ({ id: `${before}/${model}`, provider, model, name, shown: `${shown}/${model}`, from }));
  });
}
const BUILT_IN = "pi.providers.";
const isBuiltIn = (type: string) => builtInKindOf(type as never) !== undefined;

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
