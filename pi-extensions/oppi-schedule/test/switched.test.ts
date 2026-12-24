// The plugin turned on while Pi Roam runs: an open page and a session at work hear of its kinds.

import assert from "node:assert/strict";
import { it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, ThingKindsView, until } from "@earendil-works/pi-roam/v1";
import { ScheduleKind, SchedulesKind } from "../contract.ts";
import { Routes } from "./plugins/phone/server.ts";
import { eventually, gate, roam } from "./roam.ts";

const OURS: readonly string[] = [ScheduleKind.name, SchedulesKind.name];
const oursIn = (kinds: object) => Object.keys(kinds).filter((name) => OURS.includes(name)).sort();

it("tells an open page and a session at work of its kinds when it is turned off and on again", async () => {
  const r = await roam({ plugins: ["phone"], switchable: true });
  try {
    const project = await r.project();
    const kept = await r.schedule("kept", {}, { project });
    await kept.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    const [model] = await r.models("apple");
    const page = await r.server.client(r.ann, context);
    await page.root(async (ctx: Ctx) => {
      const { kinds } = await ctx.get(ThingKindsView, {});
      assert.deepEqual(oursIn(kinds.value), OURS);
      await r.switched(false);
      await until(kinds, (now) => oursIn(now).length === 0, ctx);

      // At work from before it is on until after: a session that starts later reads the list anew.
      const on = gate();
      r.model.plan("at-work", { code: `return "Before: " + await tools.pi__things__workspace__things({ kind: "oppi__schedule__schedule" }).catch((error) => error.message)` }, { code: `return "After: " + JSON.stringify((await tools.pi__things__workspace__things({ kind: "oppi__schedule__schedule" }).catch((error) => [{ name: error.message }])).map(({ name }) => name))`, until: on.until }, { say: "Done." });
      const session = await r.place(project, async (place, own) => (await place.makeWorkspace({ kind: "pi.sessions.session", name: "At work", input: { model } }, own)).workspace as string);
      await r.write(session, "[at-work] Look.");
      const said = (words: string) => eventually(words, () => r.model.of("at-work").at(-1)?.messages.find((message) => message.startsWith("tool:") && message.includes(words)));
      assert.match(await said("Before: "), /is no kind here/);

      await r.switched(true);
      const { kinds: now } = await ctx.get(ThingKindsView, {});
      await eventually("the kinds on the open page", () => oursIn(now.value).length === OURS.length);
      assert.ok(r.server.host.usableRegistry(Routes)?.value?.routes["GET /schedules"]);
      on.open();
      assert.match(await said("After: "), /After: \["kept"\]/);
    }, context as Ctx);
    assert.deepEqual(r.errors(), []);
  } finally {
    await r.close();
  }
});
