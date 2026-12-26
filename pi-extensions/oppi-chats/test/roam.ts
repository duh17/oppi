// A real Pi Roam in this process with the plugin and the Oppi plugin beside it, and agents that do what a script says.

import { cpSync, mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { BACKGROUND_CONTEXT as context, type Ctx, type PersonId, type PiRoamPrincipal, PI_WORKSPACE, ThingsList, until, withTicks, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { SessionSearch } from "@earendil-works/pi-roam/v1/search";
import { AgentConversation, ROOT_MAIN, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { callAnswer, owner, type PagePerson, person, type TestServer, TEST_MODEL_PROVIDER, testModelProvider, testServer } from "@earendil-works/pi-roam/v1/testing";
import { ChatsKind, type FindAnswer, type ListAnswer, type ReadAnswer } from "../kind.ts";

const ROOT = join(import.meta.dirname, "..");
const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

/** What `read` answers once it is something; it is asked again and again until then. */
export async function eventually<T>(what: string, read: () => Promise<T | undefined | false> | T | undefined | false): Promise<T> {
  for (const end = Date.now() + 30_000; Date.now() < end; await wait(30)) {
    const value = await read();
    if (value !== undefined && value !== false) return value;
  }
  throw new Error(`Never came: ${what}`);
}

export type Call = readonly [tool: "find" | "list" | "read", request: object];
/** What an agent got for a call: its value, or the words of its refusal. */
export type Answer = { readonly value?: unknown; readonly error?: string };
export const found = (answer: Answer | undefined) => (answer?.value as FindAnswer | ListAnswer).chats.map(({ id }) => id);
export const part = (answer: Answer | undefined) => answer?.value as ReadAnswer;

/** `oppi`: with the Oppi plugin. Both are in a shared folder: a plugin given as under test can't be turned off. */
export async function roam({ oppi = true } = {}) {
  const dir = mkdtempSync(join(tmpdir(), "oppi-chats-test-"));
  const [data, shared] = [join(dir, "data"), join(dir, "shared")];
  for (const made of [data, shared]) mkdirSync(made, { mode: 0o700 });
  // Copies: Pi Roam refuses a plugin folder it lies in itself.
  const copy = (from: string, to: string) => cpSync(from, join(shared, to), { recursive: true, filter: (path) => !/\/(node_modules|test|scripts)$/.test(path) });
  copy(ROOT, "chats");
  if (oppi) copy(join(ROOT, "../oppi-roam"), "oppi");
  let server: TestServer = await testServer({ plugins: [TEST_MODEL_PROVIDER], dataDir: data, sharedRoot: shared }, context);
  const ann = await owner(server, context);
  const as = <T>(principal: PiRoamPrincipal | undefined, work: (ctx: Ctx<PiRoamPrincipal>) => Promise<T>) => server.host.root(work, context, principal ? { principal } : undefined);
  const at = <T>(workspace: string, work: (place: any, ctx: Ctx) => Promise<T>, by: PagePerson = ann) => as(by, async (ctx) => work(await ctx.get(Workspace, { workspace: workspace as WorkspaceId }), ctx as Ctx));
  let count = 0;
  const self = {
    get server() {
      return server;
    },
    dir, data, shared, ann, as, at,
    person: (name: string, ...places: string[]): Promise<PagePerson> => person(server, { name, in: places as WorkspaceId[], role: "editor" }, context),
    make: async (inside: string, kind: string, name: string, input: object, by = ann): Promise<string> => (await at<{ workspace: string }>(inside, (place, ctx) => place.makeWorkspace({ kind, name, input }, ctx), by)).workspace,
    project: (name: string, inside: string = PI_WORKSPACE) => {
      const folder = join(dir, `project-${(count += 1)}`);
      mkdirSync(folder);
      return self.make(inside, "pi.coding.project", name, { folder });
    },
    /** A project whose agents have an Agent to agent of their own. */
    fenced: async (name: string) => {
      const project = await self.project(name);
      await at(project, (place, ctx) => place.makeThing({ kind: "pi.agent-to-agent.messages", name: "Agent to agent", input: { disabled: [] } }, ctx));
      return project;
    },
    setPrivate: (workspace: string) => at(workspace, (place, ctx) => place.setPrivate({ private: true }, ctx)),
    letIn: (workspace: string, who: PersonId, role = "viewer") => at(workspace, (place, ctx) => place.setRole({ party: { kind: "person", person: who }, role }, ctx)),
    /** A session whose model answers with `script`. */
    session: async (inside: string, name: string, script: string[], input: object = {}, by = ann) => {
      const provider = await testModelProvider(server, { workspace: inside as never, by: ann as never, script, name: `Faux ${(count += 1)}` }, context);
      return self.make(inside, SessionWorkspace.name, name, { model: { provider, model: "faux-1", thinking: "off" }, ...input }, by);
    },
    say: (session: string, words: string, by = ann) =>
      as(by, async (ctx) => void (await withTicks(await ctx.get(AgentConversation, { session: session as never, conversation: ROOT_MAIN }), "send")!.submit({ parts: [words], whenBusy: "followUp", requestId: `r${(count += 1)}` }, ctx))),
    /** A chat in which Ann said `words` and got `answer`, once Pi Roam's search knows of it. */
    chat: async (inside: string, name: string, words: string, answer: string, input: object = {}) => {
      const session = await self.session(inside, name, [answer], input);
      await self.say(session, words);
      await eventually(`${answer} in the search`, () => as(ann, async (ctx) => (await (await ctx.get(SessionSearch, {})).search({ query: answer.split(" ").slice(0, 6).join(" "), limit: 100 }, ctx)).some((hit) => hit.session === session)));
      return session;
    },
    archive: async (session: string) => {
      const parent = await at(session, async (place) => place.info.value.parent as string);
      await at(parent, (place, ctx) => place.archiveWorkspace({ workspace: session, archived: true }, ctx));
      // Its files don't say when that is: of a worker that Pi Roam cuts off, as on a busy computer, the log stays for good.
      await eventually("the end of its worker", async () => !(session in (await server.workers(context))));
    },
    /** Turns the tools on at `place`, for it and what is in it. */
    allow: (place: string) => at(place, (held, ctx) => held.makeThing({ kind: ChatsKind.name, name: "Other chats", input: { disabled: ["manage"] } }, ctx)),
    /** A session in `inside` whose agent makes `calls` once it is written to; `got` has what came of them. */
    asking: (inside: string, calls: readonly Call[], input: object = {}, by = ann) => {
      const code = `const got = []; for (const [tool, request] of ${JSON.stringify(calls)}) { try { got.push({ value: await tools["oppi__chats__tools__" + tool](request) }); } catch (error) { got.push({ error: String(error.message) }); } } return got;`;
      return self.session(inside, "Asking", [callAnswer("codemode", { code }), "Done."], input, by);
    },
    results: (session: string) =>
      as(ann, async (ctx) => {
        const { items } = await withTicks(await ctx.get(AgentConversation, { session: session as never, conversation: ROOT_MAIN }), "read")!.entries({ order: "ascending", limit: 100 }, ctx);
        return (items as { model?: { role: string; content: { text?: string }[] }[] }[]).flatMap(({ model }) => model ?? []).filter(({ role }) => role === "toolResult").map(({ content }) => content.map(({ text }) => text).join("\n"));
      }),
    got: (session: string): Promise<Answer[]> =>
      eventually(`answers in ${session}`, async () => {
        const [text] = await self.results(session);
        return text !== undefined && (JSON.parse(text.slice(text.indexOf("["), text.lastIndexOf("]") + 1)) as Answer[]);
      }),
    /** What an agent in `inside` gets for `calls`, asked by Ann. */
    agent: async (inside: string, calls: readonly Call[], input: object = {}) => {
      const session = await self.asking(inside, calls, input);
      await self.say(session, "Go");
      return self.got(session);
    },
    things: (workspace: string, kind = "") => as(ann, async (ctx) => (await until((await ctx.get(ThingsList, { workspace: workspace as WorkspaceId, kind: kind as never, from: "" })).list, () => true, ctx)).rows),
    /** Turns plugin `plugin` on or off while Pi Roam runs. */
    switched: async (plugin: string, on: boolean) => {
      const { plugins } = (await server.host.registry(ServerRuntime, context)).value;
      const change = await plugins.change({ kind: "switch", request: { plugins: [plugin as never], on } }, context);
      if (change.kind === "refused") throw new Error(`The switch was refused: ${JSON.stringify(change)}`);
    },
    /** The same Pi in a new process, as far as it can tell; `without`: with that plugin's folder gone. */
    restart: async (without?: string) => {
      if (without !== undefined) rmSync(join(shared, without), { recursive: true });
      server = await server.restart(context);
    },
    close: async () => {
      await server.close(context);
      rmSync(dir, { recursive: true, force: true });
    },
  };
  return self;
}
export type Roam = Awaited<ReturnType<typeof roam>>;
