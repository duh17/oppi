// An old run opened again by a paired phone, through the real Oppi plugin beside this one.

import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { plugin } from "@earendil-works/pi-roam/v1";
import { OPPI, paired, skip } from "./paired.ts";
import { eventually, roam, type Roam, type Schedule } from "./roam.ts";

describe("an old run on a paired phone", { skip }, () => {
  let r: Roam;
  let gate = 0;
  let token = "";
  let ask: Awaited<ReturnType<typeof paired>>["ask"];

  before(async () => {
    r = await roam({ plugins: [OPPI] });
    ({ gate, token, ask } = await paired(r));
  });
  after(() => r?.close());

  /** Opens a session's chat as the app does, until `words` are in it. */
  const chatSays = (project: string, session: string, words: string) =>
    new Promise<void>((resolve, reject) => {
      const socket = new WebSocket(`ws://127.0.0.1:${gate}/workspaces/${project}/sessions/${session}/stream`, { headers: { authorization: `Bearer ${token}` } } as never);
      socket.addEventListener("close", ({ reason }) => reject(new Error(`closed without them: ${reason}`)));
      socket.addEventListener("message", ({ data }) => {
        if (JSON.parse(String(data)).type === "connected") socket.send(JSON.stringify({ type: "attach", requestId: "1" }));
        if (!String(data).includes(words)) return;
        resolve();
        socket.close();
      });
    });
  /** A schedule's runs as the phone lists them, once `runs` of them ended with nothing to report: all but the newest put away. */
  const oldRuns = async (key: string, runs: number): Promise<{ schedule: Schedule; old: any[] }> => {
    r.model.plan(key, { say: "No frost.\n\nNothing to report" });
    const schedule = await r.schedule(key);
    await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    for (let each = 0; each < runs; each += 1) {
      await r.at(r.now() + 1_000);
      const id = await schedule.held<string>((held, ctx) => held.runNow({ request: `${each}` }, ctx));
      await eventually("its end", async () => (await r.look(), (await schedule.runs()).find(({ run }) => run === id)?.state === "done"));
    }
    const old = await eventually("the old runs put away", async () => {
      await r.look();
      const { json } = await ask("GET", `/schedules/${schedule.thing}/runs`);
      const away = json.runs.filter((run: any) => run.archivedSessionId);
      return away.length === runs - 1 && away;
    });
    return { schedule, old };
  };
  const reopen = (schedule: Schedule, run: string) => ask("POST", `/schedules/${schedule.thing}/runs/${run}/open`, {});

  it("leaves the list of saved agents to an Oppi plugin that takes them", async () => {
    const routes = plugin("oppi.mobile").registry<unknown, { served: readonly { plugin: string; steps: readonly string[] }[] }>("routes", { version: 1 });
    // Longer than it looks for one.
    await new Promise((resolve) => setTimeout(resolve, 11_000));
    const { served } = r.server.host.usableRegistry(routes)!.value;
    assert.ok(served.some(({ steps }) => steps[1] === "schedules"));
    assert.deepEqual(served.filter(({ steps }) => steps[1] === "agents"), []);
    assert.deepEqual(await ask("GET", "/agents"), { status: 200, json: { agents: [] } });
  });

  it("can be read as soon as the answer came, and its chat has what was said", async () => {
    const { schedule, old } = await oldRuns("reopened", 5);
    for (const { id, archivedSessionId: session } of old) {
      // Put away it can only be read, under a name that says so.
      assert.equal((await ask("GET", `/sessions/${session}`)).json.session.name, "reopened · Archived");
      const { status, json } = await reopen(schedule, id);
      const read = await ask("GET", `/sessions/${session}`);
      assert.deepEqual([status, json.run.sessionId, "archivedSessionId" in json.run], [200, session, false]);
      assert.deepEqual([read.status, read.json.session?.id, read.json.session?.name], [200, session, "reopened"]);
    }
    await chatSays(schedule.workspace, old[0].archivedSessionId, "No frost.");
  });

  it("can be read as soon as the answer came right after Pi Roam started again", async () => {
    const { schedule, old: [{ id, archivedSessionId: session }] } = await oldRuns("restarted", 2);
    await r.restart();
    const { status } = await eventually("the gate and the book", async () => {
      const answer = await reopen(schedule, id).catch(() => undefined);
      return answer !== undefined && answer.status !== 404 && answer;
    });
    assert.deepEqual([status, (await ask("GET", `/sessions/${session}`)).json.session?.name], [200, "restarted"]);
    await chatSays(schedule.workspace, session, "No frost.");
  });

  it("is refused in our words once its session is removed", async () => {
    const { schedule, old: [{ id, archivedSessionId: session }] } = await oldRuns("removed", 2);
    await r.place(schedule.workspace, (place, ctx) => place.removeWorkspace({ workspace: session }, ctx));
    assert.deepEqual(await reopen(schedule, id), { status: 400, json: { error: "This session is gone." } });
  });
});
