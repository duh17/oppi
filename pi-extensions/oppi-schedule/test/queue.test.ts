// The line that calendar requests wait in.

import assert from "node:assert/strict";
import { it } from "node:test";
import { BACKGROUND_CONTEXT, type Ctx } from "@earendil-works/pi-roam/v1";
import { queue } from "../queue.ts";

const context = BACKGROUND_CONTEXT as Ctx;
it("answers one after the other, and one that never answers or fails holds up no other", async () => {
  const inLine = queue(50);
  const seen: string[] = [];
  const work = (name: string, ms = 0) => async () => {
    seen.push(`${name} begins`);
    await new Promise((resolve) => setTimeout(resolve, ms));
    seen.push(`${name} ends`);
    return name;
  };
  const [slow, hung, wrong, last] = [inLine(work("slow", 20), context), inLine(() => new Promise(() => {}), context), inLine(() => Promise.reject(new Error("wrong")), context), inLine(work("last"), context)];
  await Promise.all([assert.rejects(hung), assert.rejects(wrong, /wrong/)]);
  assert.deepEqual([await slow, await last, seen], ["slow", "last", ["slow begins", "slow ends", "last begins", "last ends"]]);
});
