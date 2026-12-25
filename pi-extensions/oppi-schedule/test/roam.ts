// A real Pi Roam in this process with the plugin, the test clock and a scripted model.

import { cpSync, mkdirSync, mkdtempSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join, resolve } from "node:path";
import { AllPeople, BACKGROUND_CONTEXT as context, type Ctx, type PiRoamPrincipal, PI_WORKSPACE, Request, RequestInbox, type RequestView, until, withTicks, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { ServerRuntime, Things } from "@earendil-works/pi-roam/v1/server";
import { AgentConversation, ROOT_MAIN, SessionControl } from "@earendil-works/pi-roam/v1/sessions";
import { owner, type PagePerson, type TestServer, testServer } from "@earendil-works/pi-roam/v1/testing";
import { Book } from "../book.ts";
import { Clock } from "../clock.ts";
import { type Definition, type Draft, type Proposal, type ProposalAnswer, type Run, ScheduleKind } from "../contract.ts";
import { modelsAt } from "../models.ts";
import { schedulePlugin } from "../plugin.ts";
import { Runner } from "../runner.ts";
import { type ScheduleId, Store } from "../store.ts";
import { scriptedModel } from "./model.ts";

export const ROOT = join(import.meta.dirname, "..");
export const MINUTE = 60_000;
export const HOUR = 60 * MINUTE;
export const START = Date.UTC(2026, 11, 16, 12);
/** Every hour, on the hour. */
export const HOURLY = { type: "cron", expression: "0 * * * *", timeZone: "UTC" } as const;

/** What `read` answers once it is something; it is asked again and again until then. */
export async function eventually<T>(what: string, read: () => Promise<T | undefined | false> | T | undefined | false): Promise<T> {
  for (const end = Date.now() + 90_000; Date.now() < end; await new Promise((resolve) => setTimeout(resolve, 25))) {
    const value = await read();
    if (value !== undefined && value !== false) return value;
  }
  throw new Error(`Never came: ${what}`);
}

/** A promise and what keeps it: an answer held back. */
export function gate() {
  const { promise, resolve } = Promise.withResolvers<void>();
  return { until: promise, open: () => resolve() };
}

/** Copies the plugin and the test's own, or others by their path, into `dir`: Pi Roam refuses a plugin folder it lies in itself. */
export function copyPlugins(dir: string, ...names: string[]): string[] {
  const filter = (path: string) => !/\/(node_modules|test)$/.test(path);
  cpSync(ROOT, join(dir, "schedule"), { recursive: true, filter });
  for (const name of names) cpSync(resolve(ROOT, "test/plugins", name), join(dir, basename(name)), { recursive: true, filter });
  return ["schedule", ...names.map((name) => basename(name))].map((name) => join(dir, name));
}

/**
 * `edit`: changes the copied plugin in the folder it is given before it starts; `self.dir`/schedule is that folder.
 * `switchable`: `self.switched` turns the plugin off and on, which Roam does only with one that lies in a shared folder.
 * `shared`: others of `plugins` for that folder, by its name for them.
 */
export async function roam({ plugins = [] as string[], edit = (_plugin: string): void => {}, switchable = false, shared: others = [] as string[] } = {}) {
  const dir = mkdtempSync(join(tmpdir(), "oppi-schedule-test-"));
  const data = join(dir, "data");
  mkdirSync(data, { mode: 0o700 });
  const model = await scriptedModel();
  writeFileSync(join(data, "models.json"), JSON.stringify(model.providers));
  let now = START;
  const clock = () => writeFileSync(join(data, "clock.json"), JSON.stringify({ now }));
  clock();
  const copied = copyPlugins(dir, "clock", ...plugins);
  edit(copied[0]!);
  const shared = join(dir, "shared");
  const toShare = [...(switchable ? ["schedule"] : []), ...others];
  if (toShare.length > 0) mkdirSync(shared);
  for (const name of toShare) renameSync(copied.splice(copied.indexOf(join(dir, name)), 1)[0]!, join(shared, name));
  let server: TestServer = await testServer({ plugins: copied, dataDir: data, ...(toShare.length > 0 ? { sharedRoot: shared } : {}) }, context);
  const ann = await owner(server, context);
  const as = <T>(principal: PiRoamPrincipal | undefined, work: (ctx: Ctx<PiRoamPrincipal>) => Promise<T>) => server.host.root(work, context, principal ? { principal } : undefined);
  /** The plugin's store, as its own server code holds it. */
  const store = <T>(work: (store: any, ctx: Ctx<PiRoamPrincipal>) => Promise<T>) => as(undefined, async (ctx) => work(await ctx.get(Store, {}), ctx));
  const look = () => as(undefined, async (ctx) => (await ctx.get(Runner, {})).look({}, ctx));
  let count = 0;

  const self = {
    get server() {
      return server;
    },
    dir,
    data,
    model,
    ann,
    as,
    store,
    look,
    now: () => now,
    /** Moves the clock, and waits until the plugin goes by it. */
    at: async (time: number) => {
      now = time;
      clock();
      await eventually("the new time", () => server.host.usableRegistry(Clock)?.value() === now);
      await look();
    },
    /** Runs `work` with place `workspace` held as `person`. */
    place: <T>(workspace: string, work: (place: any, ctx: Ctx<PiRoamPrincipal>) => Promise<T>, person: PagePerson = ann) =>
      as(person, async (ctx) => work(await ctx.get(Workspace, { workspace: workspace as WorkspaceId }), ctx)),
    project: async (): Promise<string> => {
      const folder = join(dir, `project-${(count += 1)}`);
      mkdirSync(folder);
      return self.place(PI_WORKSPACE, async (place, ctx) => (await place.makeWorkspace({ kind: "pi.coding.project", name: `Orchard ${count}`, input: { folder } }, ctx)).workspace);
    },
    /** A schedule in a project of its own, whose prompt is `[key]`; made by `by`. */
    schedule: async (key: string, draft: Partial<Draft> = {}, { by = ann, project = undefined as string | undefined } = {}) => {
      const workspace = project ?? (await self.project());
      const thing = await self.place(workspace, async (place, ctx) => (await place.makeThing({ kind: ScheduleKind.name, name: key, input: { trigger: HOURLY, prompt: `[${key}] Go.`, ...draft } }, ctx)).thing as ScheduleId, by);
      const held = <T>(work: (schedule: any, ctx: Ctx<PiRoamPrincipal>) => Promise<T>, person = ann) =>
        as(person, async (ctx) => work(await ctx.get(ScheduleKind.contract, { workspace: workspace as WorkspaceId, thing }), ctx));
      const runs = (): Promise<Run[]> => store((each, ctx) => each.newest({ schedule: thing, limit: 200 }, ctx));
      const made = {
        workspace,
        thing,
        held,
        runs,
        definition: async () => (await store<any>((each, ctx) => each.one({ schedule: thing }, ctx))).definition as Definition,
        /** The newest run once it is in one of `states`. */
        run: (...states: Run["state"][]): Promise<Run> =>
          eventually(`${key} ${states}`, async () => {
            await look();
            const [run] = await runs();
            return run !== undefined && states.includes(run.state) && run;
          }),
        sessions: () =>
          self.place(workspace, async (place, ctx) => {
            const list: any = await until(place.children, () => true, ctx);
            return list.rows as { workspace: string; name: string }[];
          }),
      };
      // The book hears of it a moment later.
      await eventually("the schedule in the book", () => server.host.usableRegistry(Book)?.value?.[thing] !== undefined);
      return made;
    },
    /** An agent in a session of Ann's in `project`, with `role` there; `run` has it run a script in code mode. */
    agent: async (project: string, role?: "editor" | "admin") => {
      const key = `agent-${(count += 1)}`;
      const [model] = await self.models("apple");
      const session = await self.place(project, async (place, ctx) => (await place.makeWorkspace({ kind: "pi.sessions.session", name: `Bench ${count}`, input: { model } }, ctx)).workspace as string);
      if (role) await self.place(project, (place, ctx) => place.setRole({ party: { kind: "agent", session }, role }, ctx));
      return self.agentIn(session, key);
    },
    agentIn: (session: string, key: string) => {
      const run = async <T = any>(code: string): Promise<T> => {
        const id = `${(count += 1)}`;
        const text = `[${key}] ${model.script(`const value = await (async () => { ${code} })().catch((error) => ({ refused: error.message })); return { id: "${id}", value };`)}`;
        await as(undefined, async (ctx) => (await ctx.get(SessionControl, { session: session as never })).send({ text, author: { kind: "person", person: ann.person, name: "Ann" } as never, requestId: id, whenBusy: "followUp" }, ctx));
        const mark = `{"id":"${id}"`;
        const said = await eventually(`what the script says: ${code}`, () => model.of(key).flatMap(({ messages }) => messages).find((message) => message.startsWith("tool:") && message.includes(mark)));
        return JSON.parse(said.slice(said.indexOf(mark))).value;
      };
      return {
        session,
        run,
        propose: (proposal: Partial<Proposal>) => run<ProposalAnswer & { refused?: string }>(`return await tools.oppi__schedule__schedule__propose(${JSON.stringify(proposal)})`),
        /** What the agent was told from outside since, by our own server code. */
        told: () => (model.of(key).at(-1)?.messages ?? []).filter((message) => message.startsWith("user:") && message.includes("Your proposal")),
      };
    },
    /** What waits in the Inbox of `person`. */
    inbox: (person: PagePerson = ann): Promise<readonly RequestView[]> => as(person, async (ctx) => (await (await ctx.get(RequestInbox, {})).actionablePage({ limit: 100 }, ctx)).rows),
    /** The question in the Inbox of `person` that has `words` in it, or in what stands below it. */
    asked: (words: string, person: PagePerson = ann) => eventually(`a question with ${words}`, async () => (await self.inbox(person)).find(({ input, why }) => `${(input as { question?: string }).question}\n${why}`.includes(words))),
    answer: ({ request }: Pick<RequestView, "request">, text: string, person: PagePerson = ann) =>
      as(person, async (ctx) => void (await withTicks(await ctx.get(Request, { request }), "respond")!.answer({ answer: { text } }, ctx))),
    /** The schedules as the store has them. */
    schedules: () => store<any[]>((each, ctx) => each.all({}, ctx)),
    /** The models with `id` a new session may use. */
    models: async (id: string) => {
      const found = await eventually("the models", async () => {
        const offered = (await modelsAt(server.host, PI_WORKSPACE, context as Ctx)).filter(({ model }) => model === id);
        return offered.length > 0 && offered;
      });
      return found.map(({ provider, model }) => ({ provider, model, thinking: "off" as const }));
    },
    removePerson: ({ person }: PagePerson) => as(ann, async (ctx) => (await ctx.get(AllPeople, {})).removePerson({ person }, ctx)),
    facts: async (session: string | null) => as(undefined, async (ctx) => (await (await ctx.get(Things, {})).factsOf({ rows: [session as never] }, ctx))[0]),
    /** Stops Roam and starts it again on the same data, at `time`. */
    restart: async (time = now) => {
      const restarted = server.restart(context);
      if (time !== now) {
        now = time;
        clock();
      }
      server = await restarted;
    },
    /** Turns the plugin on or off while Roam runs; for a `switchable` one. */
    switched: async (on: boolean) => {
      const { plugins } = (await server.host.registry(ServerRuntime, context)).value;
      const change = await plugins.change({ kind: "switch", request: { plugins: [schedulePlugin.name as never], on } }, context);
      if (change.kind === "refused") throw new Error(`The switch was refused: ${JSON.stringify(change)}`);
    },
    /** Writes `text` in `session` as `person`, in its main conversation unless another is named. */
    write: (session: string | null, text: string, { to = "agent" as "agent" | "people", whenBusy = "followUp" as "followUp" | "steer", conversation = ROOT_MAIN as string, person = ann } = {}) =>
      as(person, async (ctx) => withTicks(await ctx.get(AgentConversation, { session: session as never, conversation: conversation as never }), "send")!.submit({ parts: [text], whenBusy, to, requestId: `w${(count += 1)}` }, ctx)),
    /** What Roam reported in the background. */
    errors: () => server.errors.map((each) => (each.kind === "host" ? each.error : each)),
    close: async () => {
      model.close();
      await server.close(context);
      rmSync(dir, { recursive: true, force: true });
    },
  };
  return self;
}
export type Roam = Awaited<ReturnType<typeof roam>>;
export type Schedule = Awaited<ReturnType<Roam["schedule"]>>;
