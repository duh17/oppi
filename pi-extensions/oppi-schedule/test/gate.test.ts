// An old run opened again by a paired phone, through the real Oppi plugin beside this one.

import assert from "node:assert/strict";
import { generateKeyPairSync } from "node:crypto";
import { existsSync, writeFileSync } from "node:fs";
import { type AddressInfo, createServer } from "node:net";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/pi-roam/v1";
import { ServerCommands, ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { eventually, ROOT, roam, type Roam, type Schedule } from "./roam.ts";

const OPPI = join(ROOT, "../oppi-roam");
const skip = !existsSync(join(OPPI, "core/oppi.js")) && "the Oppi plugin isn't built beside this one (npm run build there)";

describe("an old run on a paired phone", { skip }, () => {
  let r: Roam;
  let gate = 0;
  let token = "";
  const ask = async (method: string, path: string, body?: unknown) => {
    const answer = await fetch(`http://127.0.0.1:${gate}${path}`, {
      method,
      headers: { "content-type": "application/json", ...(token ? { authorization: `Bearer ${token}` } : {}) },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    });
    return { status: answer.status, json: (await answer.json()) as any };
  };

  before(async () => {
    r = await roam({ plugins: [OPPI] });
    const free = createServer().listen(0, "127.0.0.1");
    await new Promise((resolve) => free.once("listening", resolve));
    gate = (free.address() as AddressInfo).port;
    await new Promise((resolve) => free.close(resolve));
    writeFileSync(join(r.data, "oppi.mobile.json"), JSON.stringify({ url: "https://pi.example", port: gate }), { mode: 0o600 });
    await (await r.server.host.registry(ServerRuntime, context)).value.config.check(context);
    const command = (await r.server.host.registry(ServerCommands, context)).value.get("oppi-pair");
    const { url } = await eventually("an address", async () => (await command?.run(context).catch(() => undefined)) as { url: string } | undefined);
    const { signedPayload } = JSON.parse(Buffer.from(new URL(url).searchParams.get("invite") ?? "", "base64url").toString());
    const { pairingToken } = JSON.parse(Buffer.from(signedPayload, "base64url").toString());
    const { kty, crv, x, y } = generateKeyPairSync("ec", { namedCurve: "P-256" }).publicKey.export({ format: "jwk" });
    const paired = await eventually("the gate", () => ask("POST", "/pair", { pairingToken, deviceName: "Ann's iPhone", devicePublicKey: { kty, crv, x, y } }).catch(() => undefined));
    assert.equal(paired.status, 200);
    token = paired.json.accessToken;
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
