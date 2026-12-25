// The real plugin Agents beside this one, with a made-up folder of agents (`oppi-agents/test/orchard.ts`): Picker with a
// tool list on Orchard's Apple, Grower on its Pear, Taster on Meadow's Clover. Meadow is at another host, as a phone
// sees it.

import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { BACKGROUND_CONTEXT as context, ThingsList, until } from "@earendil-works/pi-roam/v1";
import { ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import type { PagePerson } from "@earendil-works/pi-roam/v1/testing";
import { SchedulesKind } from "../contract.ts";
import { eventually, ROOT, roam, type Roam } from "./roam.ts";

export const AGENTS = join(ROOT, "../oppi-agents");
export const skip = !existsSync(join(AGENTS, "launch.ts")) && "the plugin Agents isn't beside this one";
type World = typeof import("../../oppi-agents/test/orchard.ts");
export type Changes = Parameters<World["writeWorld"]>[1];

export async function roamWithAgents({ plugins = [] as string[] } = {}) {
  const { writeWorld, roleOf } = (await import("../../oppi-agents/test/orchard.ts")) as World;
  let folder = "";
  const r: Roam = await roam({
    plugins: [AGENTS, ...plugins],
    shared: ["oppi-agents"],
    edit: (plugin) => {
      folder = join(plugin, "../agents");
      const data = join(plugin, "../data");
      mkdirSync(folder);
      writeWorld(folder);
      writeFileSync(join(data, "oppi.agents.json"), JSON.stringify({ folder }));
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
    r, folder, offered, roleOf,
    /** Writes the agents' files anew, with `changes` to some. */
    write: (changes: Changes = {}) => writeWorld(folder, changes),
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
