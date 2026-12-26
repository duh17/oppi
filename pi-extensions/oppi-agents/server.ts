// The plugin on Roam's server: what a person sees and starts, and what a session's own agents may.

import { createHash, randomUUID } from "node:crypto";
import { allow, type Caller, constant, type Ctx, defineFacet, deny, forbidden, type PiRoamPrincipal } from "@earendil-works/pi-roam/v1";
import { ServerRuntime, thingInterface, thingServer } from "@earendil-works/pi-roam/v1/server";
import { serveAgentStore } from "./agents-store.ts";
import { AgentsKind, Part } from "./contract.ts";
import { Crew, type Mate } from "./crew.ts";
import { editing } from "./edit.ts";
import { serveFaces } from "./faces.server.ts";
import { serveLaunch } from "./launch.ts";
import { agentFor, listFor } from "./list.ts";
import { servePhone } from "./phone.ts";
import { AWAY, NOT_OFFERED, refusal } from "./refusal.ts";
import { type Read, Saved, type SavedAgent, serveSaved } from "./saved.ts";
import { Leavings, serveReports } from "./reports.ts";
import { serveStarter, Starter } from "./start.ts";
import { serveStore, type StartRow, Store } from "./store.ts";
import { TakenOver, takeOver, takingProblem } from "./take-over.ts";
import { workFor } from "./working.ts";

/** Another at each start, so that nobody can try out what a revision is made of. */
const SALT = randomUUID();

/** Those the agent of a start may start; nobody, once that one itself was put away. */
const matesOf = (row: StartRow | undefined, { agents }: Pick<Read, "agents">): readonly SavedAgent[] => {
  const own = agents.find(({ id }) => id === row?.agent);
  return own === undefined ? [] : own.mayStart.flatMap((id) => agents.find((each) => each.id === id) ?? []);
};

export default defineFacet((host, self) => {
  serveStore(host);
  serveAgentStore(host);
  serveSaved(host);
  takeOver(host, self);
  serveStarter(host);
  serveLaunch(host);
  serveReports(host);
  serveFaces(host);
  servePhone(host);

  thingInterface(host, Part);
  thingServer(host, AgentsKind, {
    workspaceGone: async (workspace, ctx) => {
      await (await ctx.get(Store, {})).gone({ session: workspace }, ctx);
    },
    implement: ({ caller, self }) => {
      const runtime = self.registry(ServerRuntime);
      const saved = self.registry(Saved);
      const starter = self.registry(Starter);
      const store = self.get(Store, {});
      const taken = self.get(TakenOver, {});
      const read = async (ctx: Ctx) => {
        if (saved.value === undefined) throw refusal(AWAY);
        return saved.value.read(ctx);
      };
      const edit = editing(() => runtime.value.host);
      const by = (ctx: object) => personOf(caller, ctx);
      return {
        revision: () => self.derive([saved], ([now]) => createHash("sha256").update(`${SALT}${now?.last?.revision}`).digest("base64url")),
        list: async (_args, ctx) => {
          const found = await listFor(runtime.value.host, await read(ctx as Ctx), by(ctx), ctx as Ctx);
          return { ...found, ...(found.mayMake ? { taken: await taken.said({}, ctx), problem: takingProblem() } : { taken: null, problem: null }) };
        },
        seen: async (_args, ctx) => (by(ctx), taken.seen({}, ctx)),
        working: async (_args, ctx) => {
          const [starts, reports] = await Promise.all([store.all({}, ctx), store.reports({}, ctx)]);
          return workFor(runtime.value.host, { starts, reports, saved: saved.value?.last ?? { agents: [] } }, by(ctx), ctx as Ctx);
        },
        picture: async ({ agent }, ctx) => {
          const picture = await saved.value?.picture(await agentFor(runtime.value.host, await read(ctx as Ctx), agent, by(ctx), ctx as Ctx), ctx as Ctx);
          if (picture === undefined) throw refusal("There is no such picture.");
          return picture;
        },
        start: async ({ agent, project, request, about = "", model, thinking }, ctx) => {
          const found = await agentFor(runtime.value.host, await read(ctx as Ctx), agent, by(ctx), ctx as Ctx);
          if (found === undefined) throw refusal(NOT_OFFERED);
          if (starter.value === undefined) throw refusal(AWAY);
          return starter.value.start(found, { project, request, about, task: "", model, thinking }, by(ctx), ctx as Ctx);
        },
        options: (_args, ctx) => edit.options(by(ctx), ctx as Ctx),
        fields: ({ agent }, ctx) => edit.fields(by(ctx), agent, ctx as Ctx),
        make: ({ request, fields, anyway }, ctx) => edit.make(by(ctx), request, fields, anyway === true, ctx as Ctx),
        change: ({ agent, version, fields }, ctx) => edit.change(by(ctx), agent, version, fields, ctx as Ctx),
        setPicture: ({ agent, picture }, ctx) => edit.setPicture(by(ctx), agent, picture, ctx as Ctx),
        putAway: ({ agent, away }, ctx) => edit.putAway(by(ctx), agent, away, ctx as Ctx),
      };
    },
  });

  host.serve(Crew, ({ session }, principal, _admitted, self) => {
    const saved = self.registry(Saved);
    const starter = self.registry(Starter);
    const leavings = self.registry(Leavings);
    const store = self.get(Store, {});
    const by = principal as Extract<PiRoamPrincipal, { kind: "worker" }>;
    /** The agent of that name, if this session may start it. One that it may not is refused as one that isn't there. */
    const mate = async (name: string, whenAgentStarts: Mate["whenAgentStarts"], ctx: Ctx) => {
      if (saved.value === undefined || starter.value === undefined) throw refusal(AWAY);
      const mates = matesOf((await store.of({ session }, ctx)) ?? undefined, await saved.value.read(ctx));
      const found = mates.find((each) => each.name === name);
      if (found === undefined) throw refusal(`You may start no agent named “${name}”.${mates.length === 0 ? "" : ` You may start: ${mates.map((each) => each.name).join(", ")}.`} Nothing was started.`);
      if (found.whenAgentStarts !== whenAgentStarts) throw refusal(whenAgentStarts === "subagent" ? `${name} gets a session of its own: start it with tools.oppi__agents__agents__start.` : `${name} is a subagent: start it with tools.pi__subagents__tools__spawn and \`agent\`.`);
      return [found, starter.value] as const;
    };
    return {
      now: self.derive([self.liveQuery(store.starts.of, { session: session as string }, { first: 1 }), saved], ([{ rows }, now]) => {
        const row = rows[0];
        return { agent: row?.agent ?? null, mates: matesOf(row, now?.last ?? { agents: [] }).map(({ name, purpose, whenAgentStarts }) => ({ name, purpose, whenAgentStarts })) };
      }),
      start: async ({ agent, project, title, task, request }, ctx) => {
        const [found, starting] = await mate(agent, "session", ctx as Ctx);
        return starting.start(found, { project, request, about: title, task }, by, ctx as Ctx);
      },
      subagent: async ({ agent, model, thinking }, ctx) => {
        const [found, starting] = await mate(agent, "subagent", ctx as Ctx);
        return starting.subagent(found, { model, thinking }, by, ctx as Ctx);
      },
      leaving: async (_args, ctx) => {
        await leavings.value?.(session, ctx as Ctx);
        return null;
      },
    };
  }, {
    // Roam says which session a worker is of; what the worker says of itself counts for nothing.
    admit: ({ session }, principal) => constant(principal.kind === "worker" && principal.session === session ? allow({}) : deny("agents: only a session's own agents")),
  });
});

/** Who calls, as the page's thing has them: people only. */
function personOf(caller: Caller, { principal }: { readonly principal?: unknown }): Extract<PiRoamPrincipal, { kind: "person" }> {
  if (caller.kind !== "person" || (principal as PiRoamPrincipal | undefined)?.kind !== "person") throw forbidden("agents: only people");
  return principal as Extract<PiRoamPrincipal, { kind: "person" }>;
}
