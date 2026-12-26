// The phone's routes where a request comes twice, breaks off or fails: nothing is made twice, and what the app is told
// is written for a person.

import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, withAbortSignal } from "@earendil-works/pi-roam/v1";
import { type PagePerson, person } from "@earendil-works/pi-roam/v1/testing";
import { Book } from "../book.ts";
import { runText } from "../start.ts";
import { Routes, Senders } from "./plugins/phone/server.ts";
import { eventually, HOURLY, MINUTE, roam, type Roam } from "./roam.ts";

let r: Roam;
before(async () => void (r = await roam({ plugins: ["phone"] })));
after(() => r?.close());

const PLAIN = "Something went wrong in Pi Roam. Try again.";
type Asked = { params?: Record<string, string>; query?: string; body?: unknown; who?: PagePerson; signal?: AbortSignal };
/** What the phone gets of `route`; it gives up once `signal` is aborted. */
const phone = (route: string, { params = {}, query = "", body = {}, who = r.ann, signal = new AbortController().signal }: Asked = {}): Promise<any> =>
  r.server.host.root(
    (ctx) => r.server.host.usableRegistry(Routes)!.value.routes[route]({ params, query: new URLSearchParams(query), json: async () => (typeof body === "function" ? body() : body), requireAllowed: async () => {} }, ctx),
    withAbortSignal(signal, context) as Ctx,
    { principal: who },
  );
const wanted = (project: string, name: string, more: object = {}) => ({ name, trigger: HOURLY, action: { type: "new_session", workspaceId: project, prompt: `[${name}] Go.`, ...more } });
const create = async (body: unknown, more: Asked = {}): Promise<string> => (await phone("POST /schedules", { body, ...more })).schedule.id;
const refusal = (asked: Promise<unknown>) => asked.then(() => assert.fail("it was not refused"), (error: Error) => error.message);
const inProject = async (project: string) => (await r.schedules()).filter(({ place }) => place === project);

describe("saved agents, asked for by the app's editor of schedules", () => {
  it("are none for an Oppi plugin from before it took any", async () => {
    const answer = await eventually("the route", async () => r.server.host.usableRegistry(Routes)!.value.routes["GET /agents"] && phone("GET /agents"));
    assert.deepEqual(answer, { agents: [] });
  });

  it("are refused in words in a schedule that hasn't that one, a new one and one there is, which stays as it was", async () => {
    const project = await r.project();
    const words = "Choose the agent in Pi Roam on your computer.";
    assert.equal(await refusal(create(wanted(project, "with an agent", { agentId: "gardener" }))), words);
    assert.deepEqual(await inProject(project), []);
    const id = await create(wanted(project, "without"));
    const change = { action: { type: "new_session", workspaceId: project, prompt: "Dig.", agentId: "gardener" } };
    assert.equal(await refusal(phone("PATCH /schedules/:id", { params: { id }, body: change })), words);
    assert.equal((await phone("GET /schedules/:id", { params: { id } })).schedule.action.prompt, "[without] Go.");
  });
});

describe("a schedule asked for twice from the phone", () => {
  it("is made once, one after the other and at the same moment", async () => {
    const project = await r.project();
    const first = await create(wanted(project, "twice"));
    assert.equal(await create(wanted(project, "twice")), first);
    const [one, other] = await Promise.all([create(wanted(project, "at once")), create(wanted(project, "at once"))]);
    assert.equal(one, other);
    assert.equal((await inProject(project)).length, 2);
    assert.notEqual(await create(wanted(project, "twice", { prompt: "[twice] Dig." })), first);
  });

  it("is made once when the phone gave up on the first answer", async () => {
    const project = await r.project();
    const gaveUp = new AbortController();
    const first = create(wanted(project, "given up"), { signal: gaveUp.signal }).catch(() => undefined);
    await eventually("its row", async () => (await inProject(project)).length === 1);
    gaveUp.abort();
    await first;
    const again = await create(wanted(project, "given up"));
    assert.deepEqual((await inProject(project)).map(({ schedule }) => schedule), [again]);
  });

  it("is not begun once the phone has given up", async () => {
    const project = await r.project();
    const gaveUp = new AbortController();
    const body = () => {
      gaveUp.abort();
      return wanted(project, "too late");
    };
    await assert.rejects(create(body, { signal: gaveUp.signal }));
    await new Promise((resolve) => setTimeout(resolve, 500));
    assert.deepEqual(await inProject(project), []);
  });

  it("is another one after the first was changed, paused, renamed or removed, minutes later, or for somebody else", async () => {
    const project = await r.project();
    const made: string[] = [];
    const another = async (who = r.ann) => {
      const id = await create(wanted(project, "again"), { who });
      assert.ok(!made.includes(id));
      made.push(id);
      return id;
    };
    await phone("PATCH /schedules/:id", { params: { id: await another() }, body: { action: { prompt: "Dig." } } });
    await phone("POST /schedules/:id/pause", { params: { id: await another() } });
    const renamed = await another();
    await phone("PATCH /schedules/:id", { params: { id: renamed }, body: { name: "Other" } });
    await eventually("the new name", () => r.server.host.usableRegistry(Book)?.value?.[renamed]?.name === "Other");
    const after = await another();
    assert.equal(await create(wanted(project, "again")), after);
    await r.place(project, (place, ctx) => place.removeThing({ thing: after }, ctx));
    await another();
    await another(await person(r.server, { name: "Ben", in: [project as never] }, context));
    await r.at(r.now() + 6 * MINUTE);
    await another();
  });
});

describe("a change asked for twice from the phone", () => {
  it("answers with the schedule once it says all of it, and is refused when it says something else", async () => {
    const project = await r.project();
    const id = await create(wanted(project, "changes"));
    const change = (prompt: string) => phone("PATCH /schedules/:id", { params: { id }, query: "expectedVersion=0", body: { ...wanted(project, "changes"), action: { type: "new_session", workspaceId: project, prompt } } });
    assert.equal((await change("Dig.")).schedule.version, 1);
    assert.equal((await change("Dig.")).schedule.version, 1);
    assert.equal(await refusal(change("Water.")), "Somebody changed this schedule meanwhile. Open it again to see the new version.");
  });
});

describe("a run asked for twice from the phone", () => {
  it("is one, also when the first answer never came and the run has ended", async () => {
    const project = await r.project();
    const id = await create(wanted(project, "runs"));
    const run = (signal?: AbortSignal) => phone("POST /schedules/:id/run", { params: { id }, body: { requestId: "tap" }, ...(signal ? { signal } : {}) });
    const runs = () => r.store<any[]>((store, ctx) => store.newest({ schedule: id, limit: 10 }, ctx));
    const gaveUp = new AbortController();
    const first = run(gaveUp.signal).catch(() => undefined);
    await eventually("its row", async () => (await runs()).length === 1);
    gaveUp.abort();
    await first;
    await eventually("its end", async () => (await r.look(), (await runs())[0].state === "done"));
    const again = await run();
    assert.deepEqual([(await runs()).map((each) => each.run), again.run.status], [[again.run.id], "completed"]);
  });
});

describe("who a run's message is from, for the phone", () => {
  const names = (session: string, text: string, who = r.ann): Promise<any> =>
    r.server.host.root((ctx) => r.server.host.usableRegistry(Senders)!.value.names({ session, messages: [{ id: 3, text }] }, ctx), context as Ctx, { principal: who });

  it("is the schedule by its name of now, on one line, for who may see it, and nobody once it has none or is gone", async () => {
    const schedule = await r.schedule("signed");
    const { session, at, kind } = await (r.at(r.now() + 60 * MINUTE - (r.now() % (60 * MINUTE))), schedule.run("done"));
    const text = runText("[signed] Go.", { kind, at }, at, "UTC");
    assert.deepEqual(await names(session!, text), { 3: { name: "signed", symbol: "calendar" } });
    // The answer to a proposal is about a schedule, and from none; another session has no run.
    assert.deepEqual(await names(session!, "Your proposal for the schedule “signed”: yes."), {});
    assert.deepEqual(await names(schedule.workspace, text), {});
    assert.deepEqual(await names(session!, text, await person(r.server, { name: "Eve", in: [(await r.project()) as never] }, context)), {});
    const rename = async (name: string) => {
      await r.place(schedule.workspace, (place, ctx) => place.renameThing({ thing: schedule.thing, name }, ctx));
      await eventually("the new name", () => r.server.host.usableRegistry(Book)?.value?.[schedule.thing]?.name === name);
    };
    await rename(`Morning\nreport \u202e${"x".repeat(150)}`);
    assert.deepEqual(await names(session!, text), { 3: { name: `Morning report ${"x".repeat(64)}…`, symbol: "calendar" } });
    await rename("\u200b");
    assert.deepEqual(await names(session!, text), {});
    await rename("signed");
    await r.place(schedule.workspace, (place, ctx) => place.removeThing({ thing: schedule.thing }, ctx));
    await eventually("its end", () => r.server.host.usableRegistry(Book)?.value?.[schedule.thing] === undefined);
    assert.deepEqual(await names(session!, text), {});
  });
});

describe("a run started from the phone", () => {
  it("is answered with its session, for the app to link to at once", async () => {
    const id = await create(wanted(await r.project(), "linked"));
    const { run } = await phone("POST /schedules/:id/run", { params: { id }, body: { requestId: "linked" } });
    assert.equal(typeof run.sessionId, "string");
    assert.ok(await r.facts(run.sessionId));
  });

  it("is answered as it is when its session takes too long", async (t) => {
    const id = await create(wanted(await r.project(), "slow start"));
    const host = Object.getPrototypeOf(r.server.host);
    const { root } = host;
    let asked = false;
    let lookedUp = 0;
    // Once its model and her right are looked up, nothing done as Ann ends: her run is claimed, and its session never made.
    t.mock.method(host, "root", function (this: unknown, work: unknown, ctx: unknown, options?: { principal?: { person?: string } }) {
      return asked && options?.principal?.person === r.ann.person && (lookedUp += 1) > 2 ? new Promise(() => {}) : root.call(this, work, ctx, options);
    });
    const answered = phone("POST /schedules/:id/run", { params: { id }, body: () => ((asked = true), { requestId: "slow" }) });
    const watched = await Promise.race([answered, new Promise((resolve) => setTimeout(resolve, 9_000, "late"))]);
    t.mock.restoreAll();
    assert.notEqual(watched, "late");
    assert.deepEqual([(watched as any).run.status, (watched as any).run.sessionId], ["claimed", undefined]);
  });
});

describe("a skipped run on the phone", () => {
  it("says so on the calendar and in the history, and stays failed with its reason for an older app", async () => {
    const id = await create(wanted(await r.project(), "skips"));
    await phone("POST /schedules/:id/pause", { params: { id } });
    await phone("POST /schedules/:id/resume", { params: { id } });
    const at = r.now() + 1;
    await r.store((store, ctx) => store.claim({ schedule: id, run: `${id}:${at}`, at, late: true }, ctx));
    await phone("POST /schedules/:id/run", { params: { id }, body: { requestId: "not skipped" } });
    const { runs } = await phone("GET /schedules/:id/runs", { params: { id } });
    const { entries } = await phone("GET /schedules/calendar", { query: `from=${at - 1}&to=${at + MINUTE}` });
    const onCalendar = entries.filter((entry: any) => entry.scheduleId === id && entry.run).map((entry: any) => entry.run);
    for (const all of [runs, onCalendar]) {
      const [skipped, other] = [all.find((run: any) => run.kind === "due"), all.find((run: any) => run.kind === "manual")];
      assert.deepEqual([skipped.skipped, skipped.status, skipped.error], [true, "failed", "Skipped: this Pi was off or asleep for too long"]);
      assert.equal("skipped" in other, false);
    }
  });
});

describe("a schedule that was moved while it was paused", () => {
  it("is resumed from the phone only once its person was told where it is", async () => {
    const [from, to] = [await r.project(), await r.project()];
    const id = await create(wanted(from, "travels"));
    await phone("POST /schedules/:id/pause", { params: { id } });
    await r.place(to, (place, ctx) => place.moveThing({ thing: id, from }, ctx));
    await eventually("its mark", async () => (await r.schedules()).find(({ schedule }) => schedule === id).definition.moved);
    const resume = () => phone("POST /schedules/:id/resume", { params: { id } });
    assert.match(await refusal(resume()), /^This schedule was moved to another project: Orchard \d+\. Resume it once more to let it run there\.$/);
    // A double tap is no yes to what the first one said.
    assert.match(await refusal(resume()), /^This schedule was moved/);
    await new Promise((resolve) => setTimeout(resolve, 2_000));
    assert.equal((await resume()).schedule.status, "active");
    const [now] = await inProject(to);
    assert.deepEqual([now.schedule, now.definition.moved], [id, false]);
    await phone("POST /schedules/:id/pause", { params: { id } });
  });
});

describe("an archived schedule restored from the phone", () => {
  const archived = async (name: string) => {
    const project = await r.project();
    const id = await create(wanted(project, name));
    await phone("POST /schedules/:id/archive", { params: { id } });
    return { project, id };
  };
  const restore = (id: string, who = r.ann) => phone("POST /schedules/:id/restore", { params: { id }, who });
  const kept = async (id: string) => (await r.schedules()).find(({ schedule }) => schedule === id);

  it("is active as after Resume: for whoever did it, from now on, with nothing made up for", async () => {
    const { project, id } = await archived("back");
    const ben = await person(r.server, { name: "Ben", in: [project as never] }, context);
    await r.at(r.now() + 3 * 60 * MINUTE);
    assert.equal((await restore(id, ben)).schedule.status, "active");
    const { person: decided, definition } = await kept(id);
    assert.equal(decided, ben.person);
    assert.ok(definition.next > r.now() && definition.next <= r.now() + 60 * MINUTE);
    await r.look();
    assert.deepEqual((await phone("GET /schedules/:id/runs", { params: { id } })).runs, []);
    assert.equal((await restore(id, ben)).schedule.status, "active");
    await phone("POST /schedules/:id/pause", { params: { id } });
  });

  it("stays archived where Resume is refused, and says why", async () => {
    const { project, id } = await archived("stays");
    const eve = await person(r.server, { name: "Eve", in: [project as never], role: "viewer" }, context);
    assert.equal(await refusal(restore(id, eve)), "You may not change this schedule.");
    const to = await r.project();
    await r.place(to, (place, ctx) => place.moveThing({ thing: id, from: project }, ctx));
    await eventually("its mark", async () => (await kept(id)).definition.moved);
    assert.match(await refusal(restore(id)), /^This schedule was moved to another project: Orchard/);
    assert.equal((await kept(id)).definition.status, "archived");
  });
});

describe("what the phone is told went wrong", () => {
  it("is ours or Roam's own words for a person", async () => {
    const project = await r.project();
    const past = { ...wanted(project, "past"), trigger: { type: "at", at: r.now() - MINUTE, timeZone: "UTC" } };
    assert.equal(await refusal(create(past)), "That time is past.");
    assert.equal(await refusal(create(wanted(project, "model", { model: "nobody/nothing" }))), "This project does not have that model any more. Choose another.");
    const ben = await person(r.server, { name: "Ben", in: [await r.project() as never] }, context);
    assert.equal(await refusal(create(wanted(project, "unseen", { model: "nobody/nothing" }), { who: ben })), "You have no access to this here.");
  });

  it("is one plain sentence for anything unexpected, which Roam's server hears of whole", async (t) => {
    const project = await r.project();
    const told = t.mock.method(console, "error", () => {});
    const broken = () => {
      throw new SyntaxError("Unexpected token at /private/pi/server.ts:12");
    };
    assert.equal(await refusal(create(broken)), PLAIN);
    // Refused by Chord, in words for a programmer.
    assert.equal(await refusal(create(wanted(project, "empty", { prompt: "" }))), PLAIN);
    assert.match(told.mock.calls.map(({ arguments: words }) => words.join(" ")).join("\n"), /a route of the phone.*server\.ts:12[^]*a route of the phone.*\/prompt/);
  });

  it("in a run that could not start holds no words for a programmer either", async (t) => {
    const schedule = await r.schedule("breaks");
    await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    const host = Object.getPrototypeOf(r.server.host);
    const { root } = host;
    t.mock.method(host, "root", function (this: unknown, work: unknown, ctx: unknown, options?: { principal?: { person?: string } }) {
      if (options?.principal?.person === r.ann.person) throw new Error("spawn /private/pi/worker ENOENT");
      return root.call(this, work, ctx, options);
    });
    await r.store((store, ctx) => store.claimByHand({ schedule: schedule.thing, run: `${schedule.thing}:by-hand:1` }, ctx));
    await schedule.run("failed");
    t.mock.restoreAll();
    const { runs } = await phone("GET /schedules/:id/runs", { params: { id: schedule.thing } });
    assert.equal(runs[0].error, "It failed");
  });
});
