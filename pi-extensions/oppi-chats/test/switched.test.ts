// The plugin turned on while Pi Roam runs: an open page and a chat at work hear of it. Pi Roam 1.11.0 tells them of no new
// kind when one of these has no interface; ours has that of Pi Roam's agent tools.

import assert from "node:assert/strict";
import { it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, ThingKindsView, until } from "@earendil-works/pi-roam/v1";
import { callAnswer } from "@earendil-works/pi-roam/v1/testing";
import { ChatsKind } from "../kind.ts";
import { eventually, roam } from "./roam.ts";

it("is there for an open page and a chat at work once it is turned on, without a reload", async () => {
  const r = await roam();
  try {
    const shop = await r.project("Shop");
    const id = await r.chat(shop, "Stamps", "Which glue?", "Take the wheat paste, it comes off again.");
    await r.allow(shop);
    const page = await r.server.client(r.ann, context);
    await page.root(async (ctx: Ctx) => {
      const { kinds } = await ctx.get(ThingKindsView, {});
      const isThere = (now: object) => Object.hasOwn(now, ChatsKind.name);
      await r.switched("oppi.chats", false);
      await until(kinds, (now) => !isThere(now), ctx);
      // One turn from before it is on until after: a chat that starts later reads everything anew.
      const waits = `let asked = 0; for (; asked < 5000; asked += 1) { try { await tools.pi__things__workspace__things({ kind: "oppi__chats__tools" }); break; } catch {} } return "asked " + asked;`;
      const finds = `return await tools.oppi__chats__tools__find({ words: "wheat paste" });`;
      const session = await r.session(shop, "At work", [callAnswer("codemode", { code: waits }), callAnswer("codemode", { code: finds }), "Done."]);
      await r.say(session, "Look.");
      await new Promise((resolve) => setTimeout(resolve, 2_000));
      assert.deepEqual(await r.results(session), []);
      await r.switched("oppi.chats", true);
      await eventually("the kind on the open page", () => isThere(kinds.value));
      const [before, after] = await eventually("both answers", async () => { const all = await r.results(session); return all.length === 2 && all; });
      assert.match(before!, /asked [1-9]/);
      assert.match(after!, new RegExp(id));
    }, context as Ctx);
    assert.deepEqual(r.server.errors, []);
  } finally {
    await r.close();
  }
});
