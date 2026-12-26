// What an end must not carry: over the edge of a closed project, or to a starter that is put away or has no role there.

import assert from "node:assert/strict";
import { readdirSync } from "node:fs";
import { join } from "node:path";
import { it } from "node:test";
import { BACKGROUND_CONTEXT as context, PI_WORKSPACE } from "@earendil-works/pi-roam/v1";
import { person } from "@earendil-works/pi-roam/v1/testing";
import type { Work } from "../contract.ts";
import { archive, closedAs, desk, foreman, grow, hears, isKept, move, orchard, pause, r, starter, told, vault, worked } from "./foreman.ts";
import { eventually } from "./roam.ts";

it("carries nothing over the edge of a closed project, and keeps no word of it", async () => {
  for (const [title, step] of [["secret-result", { say: "SECRET-ANSWER" }], ["secret-reason", { fail: "SECRET-REASON" }]] as const) {
    const held = r.model.on(title, { until: true, ...step });
    const session = await grow(title);
    await r.first(title);
    await move(session);
    held.release();
    await closedAs(session, "withheld");
    assert.match((await worked(session))!.note!, /Report withheld/);
  }
  await r.run(foreman, "return 1");
  assert.equal(r.model.of("foreman-begins").filter(({ raw }) => raw.includes("SECRET-")).length, 0);
  // Read only once it was allowed, so it was never written down.
  assert.ok(isKept("secret-result") && !isKept("SECRET-ANSWER") && !isKept("SECRET-REASON"));
});

it("tells of one that was put away only where it is certain that no fence is between the two", async () => {
  const at = async (title: string, place: string, work: (session: string) => Promise<unknown>) => {
    const held = r.model.on(title, { until: true });
    const session = await grow(title, title, foreman, place);
    await r.first(title);
    await work(session);
    held.release();
    return session;
  };
  const shed = await r.project("Shed");
  await r.editor(shed, foreman);
  await at("away-here", orchard, (session) => archive(orchard, session));
  assert.match((await hears("away-here"))[0]!, /was put away\. Whether it was done isn't known/);
  const closed = [
    await at("away-closed", orchard, async (session) => { await move(session); await archive(vault, session); }),
    // Its project went with it: that is an answer, not something to try again.
    await at("away-project", shed, () => archive(PI_WORKSPACE, shed)),
    await at("away-deleted", orchard, (session) => r.place(orchard, (place, ctx) => place.removeWorkspace({ workspace: session }, ctx))),
  ];
  for (const session of closed) await eventually(`${session} withheld`, async () => { const row = (await r.reports()).find((each) => each.session === session); return row === undefined || row.state === "withheld"; });
  await pause();
  for (const title of ["away-closed", "away-project", "away-deleted"]) assert.equal(told(title).length, 0, title);
});

it("asks again when the starter is awake, right before it sends", async () => {
  const boss = await starter("sleeper-begins");
  const held = r.model.on("gap-", { until: true, say: "SECRET-GAP" });
  const session = await grow("gap-", "gap-", boss);
  await r.first("gap-");
  const files = () => readdirSync(join(r.data, "workers", boss)).length;
  await eventually("the starter asleep", () => files() === 1);
  held.release();
  await eventually("the starter's worker on its way", () => files() > 1);
  await move(session);
  await closedAs(session, "withheld");
  assert.equal(told("gap-", "sleeper-begins").length, 0);
});

it("tells nothing to a starter that may not open the session any more, and says so", async () => {
  const boss = await starter("roleless-begins");
  const held = r.model.on("after-role", { until: true, say: "AFTER-THE-ROLE" });
  const session = await grow("after-role", "after-role", boss);
  await r.first("after-role");
  await r.place(orchard, (place, ctx) => place.unsetRole({ party: { kind: "agent", session: boss } }, ctx));
  held.release();
  await closedAs(session, "noRole");
  assert.match((await worked(session))!.note!, /has no role here any more/);
  assert.equal(told("after-role", "roleless-begins").length, 0);
  assert.equal(isKept("AFTER-THE-ROLE"), false);
});

it("wakes no starter that was put away, and says so where the work is listed", async () => {
  const boss = await starter("boss-begins");
  const held = r.model.on("orphan", { until: true, say: "Nobody hears this." });
  const session = await grow("orphan", "orphan", boss);
  await r.first("orphan");
  await r.place(desk, (place, ctx) => place.archiveWorkspace({ workspace: boss, archived: true }, ctx));
  const asked = r.model.of("boss-begins").length;
  held.release();
  await eventually("it unheard", async () => (await r.reports()).some((each) => each.session === session && each.state === "unheard"));
  const row = (await worked(session))!;
  assert.deepEqual([row.starter, row.state, row.note], [null, "done", "Whoever started it was put away, so no agent was told"]);
  assert.equal(r.model.of("boss-begins").length, asked);
});

it("shows only the work its reader may read, and not who started it when that is closed to them", async () => {
  const ben = await person(r.server, { name: "Ben", in: [orchard as never], role: "viewer" } as never, context);
  const seen: Work[] = await r.page((agents, ctx) => agents.working({}, ctx), ben, orchard);
  assert.ok(seen.length > 0);
  assert.deepEqual([...new Set(seen.map(({ project, starter: by }) => `${project} ${by}`))], ["Orchard null"]);
});

it("reports nothing in the background", () => assert.deepEqual(r.errors(), []));
