// A real Pi Roam in this process with the plugin, made-up agents and a scripted model.

import { cpSync, mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { BACKGROUND_CONTEXT as context, type Ctx, idOf, type PiRoamPrincipal, PI_WORKSPACE, plugin, ThingsList, until, withTicks, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { AgentConversation, AgentKind, ROOT_MAIN, SessionControl } from "@earendil-works/pi-roam/v1/sessions";
import { owner, type PagePerson, type TestServer, testServer } from "@earendil-works/pi-roam/v1/testing";
import { type Agents, AgentsKind, type Start } from "../contract.ts";
import { Crew } from "../crew.ts";
import { agentsPlugin } from "../plugin.ts";
import { type ReportRow, type StartRow, Store } from "../store.ts";
import { type Asked, scriptedModel } from "./model.ts";
import { type Changes, writeWorld } from "./orchard.ts";

export const ROOT = join(import.meta.dirname, "..");

/** What `read` answers once it is something; it is asked again and again until then. */
export async function eventually<T>(what: string, read: () => Promise<T | undefined | false> | T | undefined | false): Promise<T> {
  for (const end = Date.now() + 60_000; Date.now() < end; await new Promise((resolve) => setTimeout(resolve, 25))) {
    const value = await read();
    if (value !== undefined && value !== false) return value;
  }
  throw new Error(`Never came: ${what}`);
}
/** Pi Roam refuses a plugin folder it lies in itself, so a copy is loaded. */
export const copyPlugin = (to: string) => cpSync(ROOT, to, { recursive: true, filter: (path) => !/\/(node_modules|test)$/.test(path) });
/** The role texts of the made-up agents in a request, as the model got it. */
export const rolesIn = ({ system }: Asked) => [...system.matchAll(/ROLE-[A-Z]+/g)].map(([role]) => role);

/** In place of the Oppi plugin: it keeps what this one gives it, by registry. */
const oppiWith = (...registries: string[]) => `import { defineFacet, plugin } from "@earendil-works/pi-roam/v1";
const oppi = plugin("oppi.mobile");
export default defineFacet((host) => {
  for (const name of ${JSON.stringify(registries)}) host.serve(oppi.registry(name, { version: 1 }), { compose: (table) => table[0]?.value });
});
`;
/**
 * `plugins`: more of them, by their folder in `test/plugins`; they are off until `switched` turns them on. `oppi`: with a
 * stand-in for the Oppi plugin; "older": for one from before it took agents. `empty`: without an agent.
 */
export async function roam({ plugins = [], oppi = false, empty = false }: { plugins?: string[]; oppi?: boolean | "older"; empty?: boolean } = {}) {
  const dir = realpathSync(mkdtempSync(join(tmpdir(), "oppi-agents-test-")));
  const [data, shared] = ["data", "shared"].map((name) => join(dir, name)) as [string, string];
  for (const made of [data, shared]) mkdirSync(made, { mode: 0o700 });
  const model = await scriptedModel();
  writeFileSync(join(data, "models.json"), JSON.stringify(model.providers));
  // In a shared folder: one given as under test can't be turned off.
  copyPlugin(join(shared, "agents"));
  for (const name of plugins) cpSync(join(ROOT, "test/plugins", name), join(shared, name), { recursive: true });
  // What a plugin reports goes to the console alone, not among the server's errors.
  const reported: string[] = [];
  const { error } = console;
  console.error = (...args: unknown[]) => {
    if (/ agents: /.test(String(args[0]))) reported.push(String(args[0]));
    error(...args);
  };
  const stand = join(dir, "oppi");
  if (oppi) {
    mkdirSync(stand);
    writeFileSync(join(stand, "plugin.json"), JSON.stringify({ name: "oppi.mobile", version: "0.1.0", title: "Oppi", description: "A stand-in for the Oppi plugin." }));
    writeFileSync(join(stand, "package.json"), JSON.stringify({ name: "stand", version: "0.1.0", type: "module", peerDependencies: { "@earendil-works/pi-roam": "^1.11.0" } }));
    writeFileSync(join(stand, "server.ts"), oppi === "older" ? oppiWith("routes") : oppiWith("routes", "agents"));
  }
  const server: TestServer = await testServer({ plugins: oppi ? [stand] : [], dataDir: data, sharedRoot: shared }, context).catch((error: unknown) => {
    model.close();
    throw error;
  });
  const ann = await owner(server, context);
  const as = <T>(principal: PiRoamPrincipal | undefined, work: (ctx: Ctx<PiRoamPrincipal>) => Promise<T>) => server.host.root(work, context, principal ? { principal } : undefined);
  const place = <T>(workspace: string, work: (place: any, ctx: Ctx<PiRoamPrincipal>) => Promise<T>, by: PagePerson = ann) => as(by, async (ctx) => work(await ctx.get(Workspace, { workspace: workspace as WorkspaceId }), ctx));
  let count = 0;

  const self = {
    server, dir, data, model, ann, as, place,
    /** Makes the agents what `test/orchard.ts` says, with `changes` to some, past all rules. */
    write: (changes: Changes = {}) => as(undefined, (ctx) => writeWorld(ctx as Ctx, ann.person, changes)),
    project: async (name: string): Promise<string> => {
      const at = join(dir, name);
      mkdirSync(at);
      return place(PI_WORKSPACE, async (pi, ctx) => (await pi.makeWorkspace({ kind: "pi.coding.project", name, input: { folder: at } }, ctx)).workspace);
    },
    /** A project closed to agents from elsewhere: it inherits nothing but what its sessions need, and has an Agent to agent of its own. */
    closed: async (name: string): Promise<string> => {
      const project = await self.project(name);
      await place(project, (held, ctx) => held.setShowsThings({ shown: false }, ctx));
      const NEEDED = ["pi.environments.this-device", "pi.harness.codemode", "pi.sessions.agent", "pi.subagents.tools", AgentsKind.name];
      for (const row of await self.things(project)) if (NEEDED.includes(row.kind) || ["orchard", "meadow"].includes(row.name)) await place(project, (held, ctx) => held.hideThing({ thing: row.thing, shown: true }, ctx));
      await place(project, (held, ctx) => held.makeThing({ kind: "pi.agent-to-agent.messages", name: "Agent to agent", input: { disabled: [] } }, ctx));
      return project;
    },
    things: (workspace: string, kind = ""): Promise<any[]> => as(ann, async (ctx) => (await until((await ctx.get(ThingsList, { workspace: workspace as WorkspaceId, kind: kind as never, from: "" })).list, () => true, ctx)).rows as any[]),
    sessions: (project: string): Promise<{ workspace: string; name: string }[]> => place(project, async (held, ctx) => ((await until<any>(held.children, () => true, ctx)).rows)),
    /** Lets the agents of `session` start sessions in `project`. */
    editor: (project: string, session: string) => place(project, (held, ctx) => held.setRole({ party: { kind: "agent", session }, role: "editor" }, ctx)),
    /** The plugin's page, as `by` reaches it. */
    page: <T>(work: (agents: any, ctx: Ctx<PiRoamPrincipal>) => Promise<T>, by: PagePerson = ann, workspace: string = PI_WORKSPACE) =>
      as(by, async (ctx) => {
        const { list } = await ctx.get(ThingsList, { workspace: workspace as WorkspaceId, kind: AgentsKind.name, from: "" });
        const thing = idOf(AgentsKind, (await until(list, ({ rows }) => rows.length > 0, ctx)).rows[0]!)!;
        return work(await ctx.get(AgentsKind.contract, { workspace: workspace as WorkspaceId, thing }), ctx);
      }),
    /** What this plugin gave registry `name` of the Oppi plugin. */
    phone: (name: string): unknown => server.host.usableRegistry(plugin("oppi.mobile").registry<unknown, unknown>(name, { version: 1 }))?.value,
    list: (by: PagePerson = ann, workspace?: string): Promise<Agents> => self.page((agents, ctx) => agents.list({}, ctx), by, workspace),
    /** Starts as a person does on the page: the session first, then their own message. */
    start: async (agent: string, project: string, message = "Hello.", more: Partial<Start> = {}, by: PagePerson = ann): Promise<string> => {
      const { session } = await self.page<{ session: string }>((agents, ctx) => agents.start({ agent, project, request: `r${(count += 1)}`, ...more }, ctx), by);
      if (message !== "") await self.say(session, message);
      return session;
    },
    say: (session: string, text: string) =>
      as(ann, async (ctx) => withTicks(await ctx.get(AgentConversation, { session: session as never, conversation: ROOT_MAIN }), "send")!.submit({ parts: [text], whenBusy: "followUp", requestId: `w${(count += 1)}` }, ctx)),
    /** Has the main agent of `session` run `code`, and answers what that returns, or `{ refused }`. */
    run: async <T = any>(session: string, code: string): Promise<T> => {
      const mark = `{"id":"${(count += 1)}"`;
      const text = model.script(`const value = await (async () => { ${code} })().catch((error) => ({ refused: error.message })); return { id: "${count}", value: value ?? null };`);
      await as(undefined, async (ctx) => (await ctx.get(SessionControl, { session: session as never })).send({ text, author: { kind: "person", person: ann.person, name: "Ann" } as never, requestId: `s${count}`, whenBusy: "followUp" }, ctx));
      const said = await eventually(`what the script says: ${code}`, () => model.asked.flatMap(({ messages }) => messages).find((message) => message.startsWith("tool:") && message.includes(mark)));
      return JSON.parse(said.slice(said.indexOf(mark)).split("\n")[0]!).value;
    },
    /** The first request of the conversation whose first message has `words`. */
    first: (words: string) => eventually(`a request of ${words}`, () => model.of(words)[0]),
    /** Has the server start one as `session`'s agent, without a turn of its model. */
    starting: (session: string, agent: string, project: string, title: string) =>
      as({ kind: "worker", session } as never, async (ctx) => (await ctx.get(Crew, { session: session as never })).start({ agent, project: project as WorkspaceId, title, task: title, request: title }, ctx)),
    reports: (): Promise<ReportRow[]> => as(undefined, async (ctx) => (await ctx.get(Store, {})).reports({}, ctx as Ctx)),
    row: (session: string): Promise<StartRow | null> => as(undefined, async (ctx) => (await ctx.get(Store, {})).of({ session }, ctx as Ctx)),
    mainModel: (session: string) => as(undefined, async (ctx) => {
      const row = (await until((await ctx.get(ThingsList, { workspace: session as WorkspaceId, kind: AgentKind.name, from: "" })).list, ({ rows }) => rows.length > 0, ctx)).rows[0]!;
      return (await until<any>((await ctx.get(AgentKind.contract, { workspace: session as WorkspaceId, thing: idOf(AgentKind, row)! })).model, () => true, ctx)) as { provider: string; model: string };
    }),
    /** Turns the plugin on or off while Roam runs. */
    switched: async (on: boolean, plugin: string = agentsPlugin.name) => {
      const { plugins } = (await server.host.registry(ServerRuntime, context)).value;
      const change = await plugins.change({ kind: "switch", request: { plugins: [plugin as never], on } }, context);
      if (change.kind === "refused") throw new Error(`The switch was refused: ${JSON.stringify(change)}`);
    },
    /** What Roam and the plugin reported in the background; not that nobody takes what is for the Oppi plugin, where that isn't there. */
    errors: (): unknown[] => [
      ...server.errors.flatMap((each): unknown[] => {
        const error: { readonly kind?: string; readonly registry?: string } = each.kind === "host" ? each.error : (each as object);
        return !oppi && error.kind === "registry_undeclared" && error.registry?.startsWith("oppi.mobile.") ? [] : [error];
      }),
      ...reported,
    ],
    close: async () => {
      console.error = error;
      model.close();
      await server.close(context);
      rmSync(dir, { recursive: true, force: true });
    },
  };
  for (const name of plugins) await self.switched(false, `zz.${name}`);
  if (empty) return self;
  await self.write();
  // Roam makes the providers of `models.json` a moment after its start.
  await eventually("the models", async () => (await self.list()).agents.some(({ model: name }) => name === "Pear")).catch(async (error: unknown) => {
    await self.close();
    throw error;
  });
  return self;
}
export type Roam = Awaited<ReturnType<typeof roam>>;
