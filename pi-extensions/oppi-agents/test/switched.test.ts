// The plugin turned on while Pi Roam runs: an open page and a chat at work hear of it. Pi Roam 1.11.0 tells them of no new
// kind when one of these has no interface, which is what `Part` in `contract.ts` is for.

import assert from "node:assert/strict";
import { it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, idOf, PI_WORKSPACE, ThingKindsView, ThingsList, until } from "@earendil-works/pi-roam/v1";
import { AgentsKind } from "../contract.ts";
import { eventually, roam } from "./roam.ts";

it("is there for an open page and a chat at work once it is turned on, without a reload", async () => {
  const r = await roam();
  try {
    const [desk, orchard] = [await r.project("Desk"), await r.project("Orchard")];
    const foreman = await r.start("foreman", desk, "foreman-begins");
    await r.editor(orchard, foreman);
    await r.first("foreman-begins");
    const page = await r.server.client(r.ann, context);
    await page.root(async (ctx: Ctx) => {
      const { kinds } = await ctx.get(ThingKindsView, {});
      const isThere = (now: object) => Object.hasOwn(now, AgentsKind.name);
      await r.switched(false);
      await until(kinds, (now) => !isThere(now), ctx);
      // One turn from before it is on until after: a chat that starts later reads everything anew.
      const waits = r.model.script(`let asked = 0; for (; asked < 5000; asked += 1) { try { await tools.pi__things__workspace__things({ kind: "oppi__agents__agents" }); break; } catch {} } return "asked " + asked;`);
      const starts = r.model.script(`return await tools.oppi__agents__agents__start(${JSON.stringify({ agent: "Grower", project: orchard, title: "after", task: "after-it-is-on" })});`);
      const said = (words: string) => r.model.of("foreman-begins").at(-1)!.messages.find((message) => message.startsWith("tool:") && message.includes(words));
      await r.say(foreman, `${waits} ${starts}`);
      await new Promise((resolve) => setTimeout(resolve, 2_000));
      assert.equal(said("asked "), undefined);
      await r.switched(true);
      await eventually("the kind on the open page", () => isThere(kinds.value));
      assert.match(await eventually("the chat's first script", () => said("asked ")), /asked [1-9]/);
      await r.first("after-it-is-on");
      // Its page, held by the browser that was open all the while.
      const { list } = await ctx.get(ThingsList, { workspace: PI_WORKSPACE, kind: AgentsKind.name, from: "" });
      const row = (await until(list, ({ rows }) => rows.some(({ available }) => available), ctx)).rows[0]!;
      const { agents } = await (await ctx.get(AgentsKind.contract, { workspace: PI_WORKSPACE, thing: idOf(AgentsKind, row)! }) as any).list({}, ctx);
      assert.ok(agents.some(({ name }: { name: string }) => name === "Foreman"));
    }, context as Ctx);
  } finally {
    await r.close();
  }
});
