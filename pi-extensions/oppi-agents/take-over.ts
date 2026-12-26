// Temporary: goes once the first release is out, with its table, `taken`, `problem` and `seen` in `contract.ts`, their lines
// in `server.ts`, `saved.ts` (`takenOver`), `agents-view.tsx` and `test/page-server.ts`, and `test/take-over.test.ts`.
//
// Before there was a store the agents were files in a folder, which `oppi.agents.json` names. That folder is taken in once,
// whole or not at all, while there is no agent yet; never changed, and never read again.

import { createHash } from "node:crypto";
import { readdir, readFile, realpath } from "node:fs/promises";
import { homedir } from "node:os";
import { basename, dirname, isAbsolute, join, normalize } from "node:path";
import { awaitWithContext, checkValue, contribute, type Ctx, type EpochMs, type FacetHost, type FacetSelf, idOf, method, nul, obj, opt, type PersonId, PI_WORKSPACE, type PiRoamPrincipal, reportError, sleep, str, union, until, withTicks, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { ThisDevice } from "@earendil-works/pi-roam/v1/environments";
import { ThinkingLevel } from "@earendil-works/pi-roam/v1/harness";
import { ConfigFiles, configFile, defineConfigFile, ServerRuntime, Things } from "@earendil-works/pi-roam/v1/server";
import { SessionDefaultsKind } from "@earendil-works/pi-roam/v1/sessions";
import { type AgentRow, AgentStore, plain } from "./agents-store.ts";
import { AgentId } from "./contract.ts";
import { CONTROL } from "./edit.ts";
import { inRoam, projectsOf, rowsAt } from "./places.ts";
import { pictureOf } from "./pictures.ts";
import { agentsPlugin } from "./plugin.ts";

type Json = Readonly<Record<string, any>>;
const AgentsFile = defineConfigFile({ name: "oppi.agents.json", format: "jsonc", schema: obj({ folder: opt(str({ min: 1, max: 4_096 })) }), display: { "/folder": "value" }, reporters: [agentsPlugin.id("folder")] });
const TOOLS: readonly string[] = ["read", "write", "edit", "bash", "codemode"];
const pathOf = (path: string) => normalize(path.startsWith("~/") ? join(homedir(), path.slice(2)) : path);
const shortOf = (path: string) => (path.startsWith(`${homedir()}/`) ? `~${path.slice(homedir().length)}` : path);
const real = (path: string) => realpath(path).catch(() => path);

/** What was said of it, until somebody has read that; nothing stands here once they have. */
const Taken = agentsPlugin.table("taken", { version: 1, columns: { key: str(), said: str() }, key: ["key"] });
export const TakenOver = agentsPlugin.local("taken-over", { version: 1, params: {}, members: { said: method(obj({}), union([str(), nul()])), say: method(obj({ said: str() })), seen: method(obj({})) } });
/** Why nothing was taken over, for the page. */
let problem: string | null = null;
let over = Promise.withResolvers<void>();
/** Until then nobody is told that there are no agents: a schedule may be due at once. */
export const takenOver = (ctx: Ctx) => awaitWithContext(over.promise, ctx);
/** No longer than this. */
const WAIT_MS = 20_000;
export const takingProblem = () => problem;

type Found = { readonly row: Omit<AgentRow, "person" | "changedBy" | "changedAt" | "createdAt">; readonly bytes: Uint8Array | undefined; readonly without: readonly string[] };

/** Everything the folder has, with where agents work still as paths; it throws in words over the first thing that is wrong. */
async function readFolder(folder: string): Promise<Found[]> {
  const json = async (path: string): Promise<Json> => {
    const text = await readFile(join(folder, path), "utf8").catch(() => Promise.reject(new Error(`${path} can't be read.`)));
    try {
      return JSON.parse(text) as Json;
    } catch {
      throw new Error(`${path} is no valid JSON.`);
    }
  };
  const { agents: entries = {}, plugins = {} } = await json("roam.json");
  const files = new Map<string, string>();
  for (const at of ["agents", "agents/standalone"]) for (const name of await readdir(join(folder, at)).catch(() => [])) if (name.endsWith(".json")) files.set(name.slice(0, -5), join(at, name));
  const found = await Promise.all(Object.entries(entries as Json).map(async ([id, entry]): Promise<Found> => {
    const path = files.get(id);
    const wrong = (what: string) => new Error(`${id}: ${what}`);
    if (path === undefined || checkValue(AgentId, id) !== undefined) throw wrong("it has no file, or its id isn't one.");
    const { name, description = "", instructions, capabilities = {}, sessionDefaults = {}, context, chatStyle } = await json(path);
    const texts = await Promise.all(((instructions?.files ?? []) as string[]).map((file) => readFile(join(folder, dirname(path), basename(file)), "utf8").catch(() => Promise.reject(wrong(`its text ${file} can't be read.`)))));
    const role = texts.map((text) => text.trim()).join("\n\n").trim();
    const { model, thinkingLevel } = sessionDefaults;
    if (typeof name !== "string" || name.trim() === "" || role === "" || typeof model !== "string" || !model.includes("/") || checkValue(ThinkingLevel, thinkingLevel) !== undefined) throw wrong("it has no name, instructions, model or thinking level.");
    const picture = entry.picture === undefined ? undefined : pictureOf(await readFile(join(folder, "pictures", basename(entry.picture))).catch(() => Promise.reject(wrong("its picture can't be read."))));
    if (typeof picture === "string") throw wrong(picture);
    const { tools = [], plugins: named = [], mcp = {}, ask, notify, subagent } = capabilities;
    const every = subagent === true && entry.whenAgentStarts !== "subagent";
    const groups: string[] = every ? [] : named.flatMap((plugin: string) => plugins[plugin] ?? []);
    return {
      bytes: picture?.bytes,
      row: {
        agent: id, name: name.trim(), purpose: description, role, model, thinking: thinkingLevel, otherModels: entry.otherModels ?? [], lasting: entry.lasting === true, chatStyle: entry.chatStyle ?? chatStyle ?? "", version: 1,
        tools: every ? null : [...tools.filter((tool: string) => TOOLS.includes(tool)), ...groups.filter((tool) => !CONTROL.includes(tool))], mayStart: every ? (entry.mayStart ?? []) : [],
        projects: entry.worksIn === "everywhere" ? null : entry.worksIn, whenAgentStarts: entry.whenAgentStarts ?? "session", away: entry.offered !== true, picture: picture === undefined ? "" : createHash("sha256").update(picture.bytes).digest("base64url"),
      },
      without: [
        ...(every ? [] : tools.filter((tool: string) => !TOOLS.includes(tool))), ...groups.filter((tool) => CONTROL.includes(tool)), ...named.filter((plugin: string) => plugins[plugin] === undefined), ...Object.keys(mcp).map((server) => `MCP server ${server}`),
        ...(ask === true && !every ? ["asking you"] : []), ...(notify === true ? ["notices"] : []), ...(context?.sessionHistory === true ? ["reading other sessions"] : []),
        ...(instructions?.mode === "append" ? [] : [`instructions in place of Pi Roam's own (those of ${name.trim()} are added to them)`]),
      ],
    };
  }));
  const names = found.filter(({ row }) => !row.away).map(({ row }) => plain(row.name));
  if (new Set(names).size < names.length) throw new Error("two agents have one name.");
  return found;
}

/** The projects of this computer by their folders. */
async function projectsIn(owner: PiRoamPrincipal, host: Parameters<typeof inRoam>[0], ctx: Ctx): Promise<Map<string, WorkspaceId>> {
  const projects = await inRoam(host, (own) => projectsOf(false, own), ctx, owner);
  return inRoam(host, async (root) => {
    const device = (await rowsAt(ThisDevice.name, "", PI_WORKSPACE, root)).at(-1)?.thing;
    const found = new Map<string, WorkspaceId>();
    for (const { workspace } of projects) {
      const [row] = await rowsAt(SessionDefaultsKind.name, "here", workspace, root);
      const thing = row && idOf(SessionDefaultsKind, row);
      if (thing === undefined) continue;
      const { location } = await until(withTicks(await root.get(SessionDefaultsKind.contract, { workspace, thing }), "read")!.defaults, () => true, root);
      if (location?.kind === "folder" && location.location.machine === device) found.set(await real(location.location.folder), workspace);
    }
    return found;
  }, ctx);
}

export function takeOver(host: FacetHost<PiRoamPrincipal>, facet: FacetSelf): void {
  facet.contribute(ConfigFiles, [AgentsFile]);
  over = Promise.withResolvers();
  host.serve(TakenOver, (_params, self) => {
    const taken = self.table(Taken);
    return {
      said: (_args, ctx) => self.tx(async (tx) => (await tx.get(taken, { key: "" }))?.said ?? null, ctx),
      say: ({ said }, ctx) => self.tx(async (tx) => (tx.put(taken, { key: "", said }), null), ctx),
      seen: (_args, ctx) => self.tx(async (tx) => (tx.delete(taken, { key: "" }), null), ctx),
    };
  });
  contribute(host, agentsPlugin.id("folder"), (own) => {
    const settings = own.follow(configFile(own, AgentsFile).attach);
    const store = own.get(AgentStore, {});
    const things = own.get(Things, {});
    const runtime = own.registry(ServerRuntime);
    const taken = own.get(TakenOver, {});
    const take = async (folder: string, ctx: Ctx) => {
      if ((await store.all({}, ctx)).length > 0) return;
      const found = await readFolder(folder);
      const person: PersonId = await things.owner({}, ctx);
      const projects = await projectsIn({ kind: "person", person, name: "" } as PiRoamPrincipal, runtime.value.host, ctx);
      const nowhere: string[] = [];
      const now = Date.now();
      const rows = await Promise.all(found.map(async ({ row }, index): Promise<AgentRow> => {
        const at = await Promise.all((row.projects ?? []).map(async (path) => [path, projects.get(await real(pathOf(path)))] as const));
        for (const [path, project] of at) if (project === undefined) nowhere.push(`${row.name} worked in ${shortOf(pathOf(path))}, which is no project here.`);
        return { ...row, projects: row.projects === null ? null : at.flatMap(([, project]) => project ?? []), person, changedBy: person, changedAt: now as EpochMs, createdAt: (now + index) as EpochMs };
      }));
      const pictures = found.flatMap(({ row, bytes }) => (bytes === undefined ? [] : [{ picture: row.picture, bytes: bytes as never, type: (pictureOf(bytes) as { type: string }).type }]));
      if (!(await store.fill({ rows, pictures }, ctx))) return;
      const without = [...new Set(found.flatMap((each) => each.without))];
      await taken.say({
        said: [
          `${rows.length} agents came over from ${shortOf(folder)}: ${rows.map(({ name }) => name).join(", ")}. From now on you change them here. The folder is as it was, and isn't read any more.`,
          ...nowhere, ...(without.length === 0 ? [] : [`They start without these: ${without.join(", ")}.`]),
        ].join(" "),
      }, ctx);
    };
    const begin = async (ctx: Ctx) => {
      const layer = settings.value.layers.pi;
      const folder = layer.kind === "read" ? layer.value.folder : undefined;
      if (layer.kind === "unreadable") throw new Error("oppi.agents.json can't be read.");
      if (folder === undefined) return;
      if (!isAbsolute(pathOf(folder))) throw new Error("“folder” in oppi.agents.json has to be a full path.");
      await take(pathOf(folder), ctx);
    };
    own.onLive(async (ctx) => {
      problem = null;
      const taking = begin(ctx as Ctx).catch(async (error: Error) => {
        if (ctx.abortSignal?.aborted || (await store.all({}, ctx).catch(() => [])).length > 0) return;
        problem = `Your folder of agents wasn't taken over. ${error.message} Put it right and start Pi Roam again.`;
        reportError("agents: taking over the folder", error, ctx);
      });
      await Promise.race([taking, sleep(WAIT_MS, ctx).catch(() => {})]);
      over.resolve();
      await taking;
    });
  });
}
