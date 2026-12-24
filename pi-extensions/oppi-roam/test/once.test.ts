import assert from "node:assert/strict";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, withAbortSignal } from "@earendil-works/pi-roam/v1";
import { owner, person, type PagePerson } from "@earendil-works/pi-roam/v1/testing";
import { Gone } from "../phone/follow.ts";
import { type Kept, once } from "../phone/once.ts";
import { type Roam, roam } from "./roam.ts";

let pi: Roam;
let ann: PagePerson;
let eve: PagePerson;
before(async () => {
  pi = await roam();
  ann = await owner(pi.server, context);
  eve = await person(pi.server, { name: "Eve", in: [], role: "viewer" }, context);
});
after(() => pi.close());

type Make = (ctx: Ctx, kept: Kept<string>) => Promise<string>;
const as = (who: PagePerson, key: string, make: Make, signal?: AbortSignal) =>
  pi.server.host.root((ctx) => once(pi.server.host as never, ctx as Ctx, key, ["Hi"], make), signal ? withAbortSignal(signal, context) : context, { principal: who });

it("goes on when the phone that asked is gone, and gives the next try its answer", async () => {
  const [phone, sent] = [new AbortController(), Promise.withResolvers<void>()];
  let made = 0;
  const first = as(ann, "gone", async (ctx) => {
    made += 1;
    await sent.promise;
    ctx.abortSignal?.throwIfAborted();
    return `chat ${made} of ${(ctx.principal as unknown as PagePerson).person === ann.person ? "Ann" : "nobody"}`;
  }, phone.signal).catch(() => "not heard");
  while (made === 0) await new Promise((resolve) => setTimeout(resolve, 5));
  phone.abort();
  // Beside the first, before it is done.
  const second = as(ann, "gone", async () => `chat ${(made += 1)}`);
  sent.resolve();
  assert.equal(await second, "chat 1 of Ann");
  assert.equal(await first, "not heard");
  assert.equal(await as(ann, "gone", async () => `chat ${(made += 1)}`), "chat 1 of Ann");
  assert.equal(await as(eve, "gone", async () => "Eve's own"), "Eve's own");
});

it("goes on in the session a failed try made, under the same request, and makes another once that is gone", async () => {
  const ids: string[] = [];
  let made = 0;
  const failing = (error: Error): Make => async (_ctx, kept) => {
    kept.made ??= `chat ${(made += 1)}`;
    ids.push(`${kept.made} ${kept.requestId}`);
    throw error;
  };
  await assert.rejects(as(ann, "failed", failing(new Error("Away"))), /Away/);
  await assert.rejects(as(ann, "failed", failing(new Gone())));
  assert.equal(ids[0], ids[1]);
  assert.equal(await as(ann, "failed", async (_ctx, kept) => (kept.made ??= `chat ${(made += 1)}`)), "chat 2");
});
