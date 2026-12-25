// Starts an agent: in a session of its own, or as a subagent, for which it says what that gets.
//
// A session's order: the request is written, the session is made as whoever asks, with what Roam lets them do, and stored;
// then come its tool list and its role text, and only then its first message is decided and sent. Whatever stops before
// that leaves a session nobody wrote in, which is put away, so the same request makes a new one. From there on it goes
// forward: the message carries the request's id, which Roam takes once.

import { createHash, randomUUID } from "node:crypto";
import { awaitWithContext, BACKGROUND_CONTEXT, contribute, type Ctx, type EpochMs, type FacetHost, type PiRoamPrincipal, PI_WORKSPACE, type RegistryTable, reportError, type SessionId, sessionOf, sleep, until, withAbortSignal, withTicks, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import type { ModelChoice } from "@earendil-works/pi-roam/v1/harness";
import { ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { ROOT_MAIN, SessionControl, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { Role } from "./crew.ts";
import type { Saved as SavedAgent, Thinking } from "./folder.ts";
import { agentOf, inRoam, isForbidden, isLive, isWrittenIn, modelsAt, networkAt, type Offered, putAway, worksAt } from "./places.ts";
import { agentsPlugin } from "./plugin.ts";
import { isRefusal, refusal } from "./refusal.ts";
import { type StartRow, Store } from "./store.ts";

/** Before a start that a stop cut off is looked at again. */
const AGAIN_MS = 15_000;
const NAME_MAX = 80;

type Worker = Extract<PiRoamPrincipal, { kind: "worker" }>;
export type Asked = {
  readonly project: WorkspaceId;
  readonly request: string;
  /** What names the session after the agent's name; "": nothing. */
  readonly about: string;
  /** Its first message; "": the person's page sends it. */
  readonly task: string;
  /** Another than the agent's own: a person's choice only, so whoever lets an agent ask passes neither on. */
  readonly model?: Pick<ModelChoice, "provider" | "model"> | undefined;
  readonly thinking?: Thinking | undefined;
  /** Refuses the model it would run on by throwing, before anything is made. */
  readonly mayGoTo?: ((model: Offered) => Promise<void>) | undefined;
  /** Asked for by another plugin (`launch.ts`), whose requests are its own: what this one is for, beside the agent and the project. */
  readonly launch?: readonly string[] | undefined;
};
export type Starting = {
  /** Whoever calls these has seen to it that `by` may start `agent` at all. */
  readonly start: (agent: SavedAgent, asked: Asked, by: PiRoamPrincipal, ctx: Ctx) => Promise<{ session: SessionId }>;
  /** Puts away the session of another plugin's `request`, unless somebody has written in it. The request may then start another. */
  readonly giveUp: (request: string, ctx: Ctx) => Promise<void>;
  readonly subagent: (agent: SavedAgent, asked: { readonly model?: ModelChoice | undefined; readonly thinking?: Thinking | undefined }, by: Worker, ctx: Ctx) => Promise<{ role: string; tools: string[]; model: ModelChoice }>;
};
export const Starter = agentsPlugin.registry<Starting, Starting | undefined>("starter", { version: 1 });

/** The name its session has until our row knows it. Its id is ours alone, so no other session has it. */
const markOf = ({ start }: Pick<StartRow, "start">) => `Starting (${start})`;
const oneLine = (text: string) => {
  const line = text.trim().split(/\r?\n/, 1)[0]!.replaceAll(/\s+/g, " ").trim();
  const letters = [...line];
  return letters.length > NAME_MAX ? `${letters.slice(0, NAME_MAX - 1).join("").trimEnd()}…` : line;
};
/** What it is told: its role, and what it runs on, which commit trailers ask for and it can't look up. */
const roleOf = ({ role }: SavedAgent, model: string, thinking: Thinking) => `${role}\n\nYou run on ${model}, thinking ${thinking}.`;
/** Without the person, whom `asked` has: a request that is somebody else's by now still finds what it had begun. */
const launchKey = (request: string) => `launch:${request}`;
const sessionIn = ({ session }: Pick<StartRow, "session">) => session as WorkspaceId & SessionId;

export function serveStarter(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(Starter, { compose: (table: RegistryTable<Starting>) => table[0]?.value });
  contribute(host, agentsPlugin.id("starting"), (own) => {
    const runtime = own.registry(ServerRuntime);
    const store = own.get(Store, {});
    const life = own.open(async () => new AbortController(), (each) => each.abort());
    const asServer = <T>(work: (root: Ctx) => Promise<T>, ctx: Ctx) => inRoam(runtime.value.host, work, ctx);

    /** One start at a time for a request, and the sweep after it: two at once would both find nothing made yet. */
    const turns = new Map<string, Promise<unknown>>();
    const inTurn = <T>(key: string, work: () => Promise<T>): Promise<T> => {
      const turn = (turns.get(key) ?? Promise.resolve()).then(work, work);
      turns.set(key, turn);
      const over = () => void (turns.get(key) === turn && turns.delete(key));
      turn.then(over, over);
      return turn;
    };

    const offered = async (agent: SavedAgent, at: WorkspaceId, chosen: Asked["model"], ctx: Ctx): Promise<Offered> => {
      const models = await asServer((root) => modelsAt(at, "new", root), ctx);
      const model = models.find(({ id, provider, model }) => (chosen === undefined ? id === agent.model.id : provider === chosen.provider && model === chosen.model));
      if (model === undefined && chosen !== undefined) throw refusal(`The model ${chosen.model} isn't offered there. Nothing was started.`);
      // Never another one instead: where its words may go is a part of what it is.
      if (model === undefined) throw refusal(`${agent.name} runs on ${agent.model.id}, which isn't offered there. Nothing was started.`);
      return model;
    };
    /** Refuses where its entry doesn't let it work. */
    const mayWork = async (agent: SavedAgent, project: WorkspaceId, ctx: Ctx) => {
      if (agent.cant !== null) throw refusal(`${agent.name} can't start. ${agent.cant}`);
      if (!(await asServer((root) => worksAt(agent, project, root), ctx)))
        throw refusal(agent.worksIn === "everywhere" ? `${agent.name} works in every project outside a closed one, and this one is closed. Nothing was started.` : `${agent.name} doesn't work in this project (“worksIn” in roam.json). Nothing was started.`);
    };
    /** Roam's own fence, which the server passes, so it is asked here; "": agents there reach nobody. */
    const networkOf = (place: WorkspaceId, ctx: Ctx) => asServer(async (root) => (await networkAt(place, root)) ?? "", ctx);
    const APART = "One of the two projects is closed: agents start nothing across that. Nothing was started.";

    /** The session of a start, also one a stop left behind before the row knew it. */
    const madeFor = async (row: StartRow, ctx: Ctx): Promise<WorkspaceId | undefined> => {
      if (row.session !== "") return sessionIn(row);
      return asServer(async (root) => {
        const { children } = await root.get(Workspace, { workspace: row.project });
        return (await until(children, () => true, root)).rows.find(({ name }) => name === markOf(row))?.workspace;
      }, ctx).catch((error: unknown) => {
        // The project went, and all in it.
        if (isForbidden(error)) return undefined;
        throw error;
      });
    };
    const undo = async (row: StartRow, ctx: Ctx) => {
      const session = await madeFor(row, ctx);
      if (session !== undefined) await asServer((root) => putAway(session, root), ctx);
      await store.drop({ key: row.key }, ctx);
    };

    /** `undo`, but for a session somebody has written in: that stays, and the answer is false. */
    const undoUnwritten = async (row: StartRow, ctx: Ctx): Promise<boolean> => {
      const session = await madeFor(row, ctx);
      if (session !== undefined && (await asServer(async (root) => (await isLive(session, root)) && (await isWrittenIn(session, root)), ctx))) return false;
      await undo(row, ctx);
      return true;
    };

    /** Sends the first message that is decided, once, unless a fence has come between the two since. */
    const deliver = async (row: StartRow, ctx: Ctx): Promise<void> => {
      const session = sessionIn(row);
      if (!(await asServer((root) => isLive(session, root), ctx))) return void (await store.drop({ key: row.key }, ctx));
      const starter = row.starter as WorkspaceId & SessionId;
      // One that was put away since is where it was.
      const from = (await asServer((root) => isLive(starter, root), ctx)) ? await networkOf(starter, ctx) : row.network;
      if (from !== "" && from === (await networkOf(session, ctx)))
        await asServer(async (root) => {
          const control = await root.get(SessionControl, { session });
          await control.send({ text: row.task, author: { kind: "agent", session: starter, name: row.starterName }, requestId: `start:${row.start}` }, root);
        }, ctx);
      // It may be out already, and only the answer was lost: then its session stays.
      else if (!(await asServer((root) => isWrittenIn(session, root), ctx))) {
        await undo(row, ctx);
        throw refusal(APART);
      }
      await store.started(row, ctx);
    };

    const make = async (agent: SavedAgent, asked: Asked, key: string, by: PiRoamPrincipal, ctx: Ctx): Promise<{ session: SessionId }> => {
      const starter = by.kind === "worker" ? by.session : "";
      const { project, about, task, model: chosen, thinking = agent.model.thinking, mayGoTo, launch } = asked;
      const digest = createHash("sha256").update(JSON.stringify([agent.id, project, task, ...(launch ?? []), ...(chosen || asked.thinking ? [chosen?.provider, chosen?.model, asked.thinking] : [])])).digest("base64url");
      const before = await store.one({ key }, ctx);
      if (before !== null && before.state !== "begun") {
        if (before.asked === digest) {
          if (before.state === "sending") await deliver(before, ctx);
          return { session: sessionIn(before) };
        }
        // Another plugin's was decided anew since.
        if (launch === undefined || !(await undoUnwritten(before, ctx))) throw refusal("That request has started something else already. Take a new one.");
      } else if (before !== null) await undo(before, ctx);

      // Whether they may start sessions there comes first: whoever may not learns nothing else of the project.
      const NOT_THERE = "You may not start sessions there: that takes the role Editor in the project. Nothing was started.";
      const asAsker = <T>(work: (place: any, own: Ctx) => Promise<T>) =>
        inRoam(runtime.value.host, async (own) => {
          const place = await own.get(Workspace, { workspace: project }).catch((error: unknown) => {
            throw isForbidden(error) ? refusal(NOT_THERE) : error;
          });
          if (!place.makes?.value.includes(SessionWorkspace.name)) throw refusal(NOT_THERE);
          return work(place, own);
        }, ctx, by);
      if ((await asAsker(async ({ info }) => info.value.kind)) !== Project.name) throw refusal("That is no project. Nothing was started.");
      const network = starter === "" ? "" : await networkOf(starter as WorkspaceId, ctx);
      if (starter !== "" && (network === "" || network !== (await networkOf(project, ctx)))) throw refusal(APART);
      const starterName = starter === "" ? "" : await asServer(async (root) => (await root.get(Workspace, { workspace: starter as WorkspaceId })).info.value.name, ctx);
      await mayWork(agent, project, ctx);
      const runsOn = await offered(agent, project, chosen, ctx);
      await mayGoTo?.(runsOn);
      const { id, provider, model } = runsOn;

      const title = oneLine(about);
      let row: StartRow = { key, asked: digest, start: randomUUID(), agent: agent.id, name: title === "" || (agent.lasting && starter === "" && launch === undefined) ? agent.name : `${agent.name}: ${title}`, project, starter, starterName, network, state: "begun", session: "", task, at: Date.now() as EpochMs };
      await store.put(row, ctx);
      try {
        const { workspace: session } = (await asAsker((place, own) =>
          place.makeWorkspace({ kind: SessionWorkspace.name, name: markOf(row), input: { model: { provider, model, thinking } } }, own))) as { workspace: WorkspaceId };
        row = { ...row, session };
        await store.put(row, ctx);
        await asServer(async (root) => {
          // Roam takes the tools that start and message others from every agent with a list, so one that starts others has none.
          if (!agent.starts) await withTicks(await agentOf(session, root), "spawn")!.setTools({ conversation: ROOT_MAIN, tools: [...agent.allowed] }, root);
          await (await root.get(Role, { session: sessionOf(session) })).give({ text: roleOf(agent, id, thinking) }, root);
          await withTicks(await root.get(Workspace, { workspace: session }), "rename")!.setName({ name: row.name }, root);
        }, ctx);
        row = { ...row, state: task === "" ? "started" : "sending" };
        await store.put(row, ctx);
      } catch (error) {
        await undo(row, ctx).catch(() => left());
        throw error;
      }
      if (row.state === "sending")
        await deliver(row, ctx).catch((error: unknown) => {
          if (isRefusal(error)) throw error;
          left();
          reportError("agents: a first message", error, ctx);
          throw refusal("Its session is made, and its first message goes out as soon as Pi Roam can send it. Don't start it again.");
        });
      return { session: sessionIn(row) };
    };

    const subagent: Starting["subagent"] = async (agent, { model: asked, thinking }, { session }, ctx) => {
      const { parent, runsOn } = await asServer(async (root) => ({
        parent: (await root.get(Workspace, { workspace: session })).info.value.parent,
        runsOn: (await until((await agentOf(session, root)).model, () => true, root))?.provider,
      }), ctx);
      await mayWork(agent, parent ?? PI_WORKSPACE, ctx);
      const answer = ({ id, provider, model }: Offered, saved: Thinking) => {
        const level = thinking ?? saved;
        return { role: roleOf(agent, id, level), tools: [...agent.allowed], model: { provider, model, thinking: level } };
      };
      const models = await asServer((root) => modelsAt(session, "own", root), ctx);
      const own = models.find(({ id }) => id === agent.model.id);
      if (asked === undefined) {
        if (own === undefined) throw refusal(`${agent.name} runs on ${agent.model.id}, which isn't offered here. Nothing was started.`);
        return answer(own, agent.model.thinking);
      }
      const other = models.find(({ provider, model }) => provider === asked.provider && model === asked.model);
      if (other === undefined) throw refusal(`The model ${asked.model} isn't offered here. Nothing was started.`);
      // The task's words go to whoever runs the model: its own provider, the one that has them already, or one the owner wrote down.
      if (other.provider !== own?.provider && other.provider !== runsOn && !agent.otherModels.includes(other.id))
        throw refusal(`${agent.name} may not run on ${other.id}: its words would go to a provider nobody allowed for it. A model of its own provider or of yours may be named; for this one the owner has to add “${other.id}” to “otherModels” of “${agent.id}” in roam.json. Nothing was started.`);
      return answer(other, asked.thinking);
    };

    own.contribute(Starter, {
      // A caller that stops waiting doesn't cut it off in the middle.
      start: (agent, asked, by, ctx) => {
        const key = asked.launch ? launchKey(asked.request) : `${by.kind === "worker" ? `session:${by.session}` : by.kind === "person" ? `person:${by.person}` : by.kind}:${asked.request}`;
        const lasting = withAbortSignal(life.value.signal, BACKGROUND_CONTEXT) as Ctx;
        return awaitWithContext(inTurn(key, () => make(agent, asked, key, by, lasting)), ctx);
      },
      giveUp: (request, ctx) => {
        const lasting = withAbortSignal(life.value.signal, BACKGROUND_CONTEXT) as Ctx;
        const key = launchKey(request);
        return awaitWithContext(inTurn(key, async () => {
          const row = await store.one({ key }, lasting);
          if (row !== null) await undoUnwritten(row, lasting);
        }), ctx);
      },
      subagent,
    });

    let wake = Promise.withResolvers<void>();
    /** Something is left that the sweep has to look at. */
    const left = () => wake.resolve();
    own.onLive(async (ctx) => {
      while (!ctx.abortSignal?.aborted) {
        wake = Promise.withResolvers<void>();
        let failed = false;
        for (const { key } of await store.open({}, ctx as Ctx))
          await inTurn(key, async () => {
            const row = await store.one({ key }, ctx);
            if (row?.state === "begun") await undo(row, ctx as Ctx);
            else if (row?.state === "sending") await deliver(row, ctx as Ctx);
          }).catch((error: unknown) => {
            // Refused: it is undone.
            if (ctx.abortSignal?.aborted || isRefusal(error)) return;
            failed = true;
            reportError("agents: a start that was cut off", error, ctx);
          });
        if (!failed) await awaitWithContext(wake.promise, ctx);
        await sleep(AGAIN_MS, ctx);
      }
    });
  });
}
