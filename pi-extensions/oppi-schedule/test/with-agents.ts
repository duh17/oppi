// The real plugin Agents beside this one, with made-up agents (`oppi-agents/test/orchard.ts`): Picker with a
// tool list on Orchard's Apple, Grower on its Pear, Taster on Meadow's Clover. Meadow is at another host, as a phone
// sees it.

import { cpSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { BACKGROUND_CONTEXT as context, plugin, ThingsList, until } from "@earendil-works/pi-roam/v1";
import { ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import type { PagePerson } from "@earendil-works/pi-roam/v1/testing";
import { SchedulesKind } from "../contract.ts";
import { eventually, ROOT, roam, type Roam } from "./roam.ts";

export const AGENTS = join(ROOT, "../oppi-agents");
export const skip = !existsSync(join(AGENTS, "launch.ts")) && "the plugin Agents isn't beside this one";
type World = typeof import("../../oppi-agents/test/orchard.ts");
export type Changes = Parameters<World["writeWorld"]>[2];

/**
 * Has the copy of the plugin Agents in `folder` make those agents when it starts without any, and change them by a
 * registry. From here its store is out of reach: its contract is of the Pi Roam that plugin has beside it, not of this one's.
 */
export function withWorld(folder: string): void {
  cpSync(join(AGENTS, "test/orchard.ts"), join(folder, "test/orchard.ts"));
  writeFileSync(join(folder, "world.ts"), `import { contribute } from "@earendil-works/pi-roam/v1";
import { Things } from "@earendil-works/pi-roam/v1/server";
import { AgentStore } from "./agents-store.ts";
import { agentsPlugin } from "./plugin.ts";
import { writeWorld } from "./test/orchard.ts";
const World = agentsPlugin.registry("world", { version: 1 });
export const serveWorld = (host) => {
  host.serve(World, { compose: (table) => table[0]?.value });
  contribute(host, agentsPlugin.id("world"), (own) => {
    const [store, things] = [own.get(AgentStore, {}), own.get(Things, {})];
    own.contribute(World, writeWorld);
    own.onLive(async (ctx) => void ((await store.all({}, ctx)).length > 0 || (await writeWorld(ctx, await things.owner({}, ctx)))));
  });
};
`);
  const server = join(folder, "server.ts");
  writeFileSync(server, `import { serveWorld } from "./world.ts";\n${readFileSync(server, "utf8").replace("  serveAgentStore(host);\n", "  serveAgentStore(host);\n  serveWorld(host);\n")}`);
}
const World = plugin("oppi.agents").registry<never, World["writeWorld"] | undefined>("world", { version: 1 });

export async function roamWithAgents({ plugins = [] as string[] } = {}) {
  const { roleOf } = (await import("../../oppi-agents/test/orchard.ts")) as World;
  const r: Roam = await roam({
    plugins: [AGENTS, ...plugins],
    shared: ["oppi-agents"],
    edit: (schedule) => {
      withWorld(join(schedule, "../oppi-agents"));
      const data = join(schedule, "../data");
      const { providers } = JSON.parse(readFileSync(join(data, "models.json"), "utf8"));
      const [apple] = providers.orchard.models;
      const model = (id: string) => ({ ...apple, id, name: id, reasoning: true });
      writeFileSync(join(data, "models.json"), JSON.stringify({ providers: { orchard: { ...providers.orchard, models: [model("apple"), model("pear")] }, meadow: { ...providers.orchard, baseUrl: providers.orchard.baseUrl.replace("127.0.0.1", "0.0.0.0"), models: [model("clover")] } } }));
    },
  });
  const offered = (project: string, person: PagePerson = r.ann): Promise<any[]> =>
    r.as(person, async (ctx) => {
      const { rows } = await until((await ctx.get(ThingsList, { workspace: project as never, kind: SchedulesKind.name, from: "" })).list, (now) => now.rows.length > 0, ctx);
      return ((await ctx.get(SchedulesKind.contract, { workspace: project as never, thing: rows[0]!.thing as never })) as any).agents({ workspace: project }, ctx);
    });
  const self = {
    r, offered, roleOf,
    /** Makes the agents anew, with `changes` to some. */
    write: (changes: Changes = {}) => r.as(undefined, (ctx) => r.server.host.usableRegistry(World)!.value!(ctx as never, r.ann.person, changes)),
    /** Agent `id` as the form would save it now. */
    chosen: async (id: string, project: string, person?: PagePerson) => {
      const { provider } = await eventually(`${id} offered`, async () => (await offered(project, person)).find((each) => each.id === id));
      return { id, provider };
    },
    /** Turns the plugin Agents on or off while Roam runs. */
    switched: async (on: boolean) => {
      const { plugins: all } = (await r.server.host.registry(ServerRuntime, context)).value;
      const change = await all.change({ kind: "switch", request: { plugins: ["oppi.agents" as never], on } }, context);
      if (change.kind === "refused") throw new Error(`The switch was refused: ${JSON.stringify(change)}`);
    },
  };
  return self;
}
export type WithAgents = Awaited<ReturnType<typeof roamWithAgents>>;
