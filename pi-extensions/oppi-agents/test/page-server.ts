// A stand-in for the plugin's server: it answers the contract with the made-up agents, and a start makes a real session.

import { type Ctx, defineFacet, invalid, type PiRoamPrincipal, Workspace } from "@earendil-works/pi-roam/v1";
import { ServerRuntime, thingInterface, thingServer } from "@earendil-works/pi-roam/v1/server";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { AgentsKind, Part, type Start } from "../contract.ts";
import { messages } from "../messages.ts";
import { world } from "./page-agents.ts";

const refused = (why: string) => invalid("args", why, { message: messages.message("refused", why) });

export default defineFacet((host) => {
  thingInterface(host, Part);
  thingServer(host, AgentsKind, {
    implement: ({ self }) => {
      const runtime = self.registry(ServerRuntime);
      const make = async ({ agent, project, request, about = "" }: Start, ctx: Ctx<PiRoamPrincipal>) => {
        const name = `${world.agents.find(({ id }) => id === agent)!.name}: ${about.slice(0, 40)}`;
        const { workspace } = await runtime.value.host.root(
          async (own) => ((await own.get(Workspace, { workspace: project })) as any).makeWorkspace({ kind: SessionWorkspace.name, name, input: { model: world.model } }, own),
          ctx,
          { principal: ctx.principal },
        );
        world.sessions[request] = workspace;
        return workspace;
      };
      return {
        revision: () => self.derive([runtime], () => "1"),
        list: async () => {
          await world.listWaits;
          if (world.listFails !== undefined) throw refused(world.listFails);
          return { agents: world.agents, problem: world.problem, mayMake: world.mayMake, away: [], taken: null };
        },
        // Making and changing them is tried over the plugin's own server (`page-real.test.ts`).
        ...(Object.fromEntries(["seen", "options", "fields", "make", "change", "setPicture", "putAway"].map((name) => [name, () => Promise.reject(refused("Not here."))])) as any),
        working: async () => world.work,
        picture: async ({ agent }) => world.pictures[agent] ?? Promise.reject(refused("No such picture.")),
        start: async (asked, ctx) => {
          world.asked.push(asked);
          await world.startWaits;
          if (world.refuses !== undefined) throw refused(world.refuses);
          return { session: (world.sessions[asked.request] ?? (await make(asked, ctx as Ctx<PiRoamPrincipal>))) as never };
        },
      };
    },
  });
});
