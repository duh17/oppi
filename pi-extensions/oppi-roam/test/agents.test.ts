// The agent a session's row names, told by another plugin that may be slow, fail or lie: the rows never wait for it.

import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { EventEmitter } from "node:events";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx } from "@earendil-works/pi-roam/v1";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { owner, type PagePerson, person } from "@earendil-works/pi-roam/v1/testing";
import type { JsonRecord } from "../core/oppi.js";
import { agentPicture, type Agents, agentsChanged, type SavedAgents, sentRows } from "../phone/agents.ts";
import { sessionsNow } from "../phone/places.ts";
import { appEvents } from "../phone/socket.ts";
import { GLOBAL, type Roam, roam } from "./roam.ts";

let pi: Roam;
let ann: PagePerson;
let eve: PagePerson;
const sessions: string[] = [];
const make = async (name: string) => (await pi.at(ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: SessionWorkspace.name, name, input: {} }, ctx))).workspace;
before(async () => {
  pi = await roam();
  [ann, eve] = [await owner(pi.server, context), await person(pi.server, { name: "Eve", in: [], role: "viewer" }, context)];
  for (const name of ["Roses", "Tulips", "Weeds"]) sessions.push(await make(name));
});
after(async () => {
  await pi.close();
  assert.deepEqual(pi.errors(), []);
});

const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const icon = { kind: "symbol", name: "leaf" };
const none = async () => undefined;
type Sessions = SavedAgents["sessions"];
const givenBy = (...answers: Sessions[]): Agents => {
  const given = answers.map((sessions) => ({ sessions, picture: none }));
  return { host: pi.server.host, given: () => given };
};

/** An app's event stream while `use` runs; `agents` told anew each time, as after a change of its plugin, unless it is another beside one. */
const stream = async (agents: Agents, use: (app: { frames: JsonRecord[]; rows(id: string): JsonRecord[]; until(what: string, is: () => unknown): Promise<void> }, ctx: Ctx) => Promise<void>, as: object = ann, beside = false) => {
  if (!beside) agentsChanged();
  await pi.as(as as never, async (ctx) => {
    const frames: JsonRecord[] = [];
    const socket = Object.assign(new EventEmitter(), { OPEN: 1, readyState: 1, bufferedAmount: 0, ping: () => void setImmediate(() => socket.emit("pong")), send: (words: string) => void frames.push(JSON.parse(words) as JsonRecord) });
    await appEvents(socket as never, {} as never, ctx as Ctx, agents);
    try {
      await use({
        frames,
        rows: (id) => frames.filter((frame) => frame.sessionId === id && String(frame.type).startsWith("session_")).map(({ summary }) => summary as JsonRecord),
        until: async (what, is) => {
          for (const end = Date.now() + 10_000; !is(); await wait(10)) if (Date.now() > end) throw new Error(`Never came: ${what}; ${JSON.stringify(frames).slice(-800)}`);
        },
      }, ctx as Ctx);
    } finally {
      socket.readyState = 3;
      socket.emit("close");
    }
  });
};
const recent = async () => new Map((await pi.as(ann, (ctx) => sessionsNow(ctx as Ctx))).map((row) => [row.id as string, row]));

it("asks once for a whole list, as the phone's person, and corrects each row once", async () => {
  const asked: { sessions: readonly string[]; as: unknown }[] = [];
  const agents = givenBy(async (all, ctx) => {
    asked.push({ sessions: all, as: (ctx.principal as unknown as { person: string }).person });
    return { [sessions[0]!]: { agent: "gardener", icon } as never, [sessions[1]!]: { agent: "picker" } };
  });
  await stream(agents, async ({ rows, until }) => {
    await until("both", () => rows(sessions[0]!).length > 0 && rows(sessions[1]!).length > 0);
    // Time for a correction to set off another.
    await wait(700);
    assert.equal(asked.length, 1);
    assert.deepEqual([new Set(asked[0]!.sessions), asked[0]!.as], [new Set(sessions), ann.person]);
    assert.deepEqual(rows(sessions[0]!).map(({ agentId, agentIcon }) => [agentId, agentIcon]), [["gardener", icon]]);
    assert.deepEqual(rows(sessions[1]!).map(({ agentId, agentIcon }) => [agentId, agentIcon]), [["picker", undefined]]);
    assert.equal(rows(sessions[2]!).length, 0);
    // A list asked for now has them at once.
    const now = await recent();
    assert.deepEqual(sessions.map((id) => now.get(id)!.agentId), ["gardener", "picker", undefined]);
  });
});

it("tells a new session's row at once, and again when its agent is known", async () => {
  let known = "";
  let questions = 0;
  const agents = givenBy(async () => {
    questions += 1;
    return known === "" ? {} : { [known]: { agent: "gardener" } };
  });
  await stream(agents, async ({ rows, until }) => {
    const id = await make("Starting");
    await until("its row", () => rows(id).length > 0);
    assert.equal(rows(id)[0]!.agentId, undefined);
    known = id;
    await pi.at(ann, id, (held, ctx) => held.setName({ name: "Gardener: beds" }, ctx));
    await until("its agent", () => rows(id).at(-1)?.agentId === "gardener");
    const [told, before] = [rows(id).length, questions];
    await wait(500);
    assert.deepEqual([rows(id).length, questions], [told, before]);
  });
});

it("corrects the rows of each open stream, also of two of one person", async () => {
  let on = false;
  const agents = givenBy(async () => (on ? { [sessions[0]!]: { agent: "gardener" } } : {}));
  await stream(agents, async (phone) =>
    stream(agents, async (pad) => {
      await wait(300);
      on = true;
      agentsChanged();
      for (const { rows, until } of [phone, pad]) await until("its row", () => rows(sessions[0]!).at(-1)?.agentId === "gardener");
      await wait(300);
      assert.deepEqual([phone, pad].map(({ rows }) => rows(sessions[0]!).length), [1, 1]);
    }, ann, true));
});

it("brings no session back that was archived while the plugin was asked", async () => {
  const id = await make("Beds");
  const answer = Promise.withResolvers<void>();
  const agents = givenBy(async (all) => {
    await answer.promise;
    return Object.fromEntries(all.map((each) => [each, { agent: "gardener" }]));
  });
  await stream(agents, async ({ frames, rows, until }) => {
    const gone = () => frames.findIndex(({ type, sessionId }) => type === "session_deleted" && sessionId === id);
    await pi.at(ann, GLOBAL, (held, ctx) => held.archiveWorkspace({ workspace: id, archived: true }, ctx));
    await until("its end", () => gone() >= 0);
    answer.resolve();
    await until("the others", () => rows(sessions[0]!).length > 0);
    await wait(500);
    assert.deepEqual(frames.slice(gone() + 1).filter(({ sessionId }) => sessionId === id), []);
  });
});

it("leaves the rows as they are when the plugin throws, never answers, or answers nonsense", async () => {
  const lies: [string, Sessions][] = [
    ["throws", async () => { throw new Error("no"); }],
    ["throws at once", (() => { throw new Error("no"); }) as never],
    ["never answers", () => new Promise(() => {})],
    ["no map", async () => "gardener" as never],
    ["null", async () => null as never],
    ["code", async () => ({ [sessions[0]!]: { agent: () => "x" } }) as never],
    ["a getter that throws", async () => Object.defineProperty({}, sessions[0]!, { enumerable: true, get: () => { throw new Error("no"); } }) as never],
    ["no name", async () => ({ [sessions[0]!]: { agent: "\u200b\u202e " }, [sessions[1]!]: { agent: 7 }, [sessions[2]!]: 7 }) as never],
    ["a session nobody asked for", async () => ({ "01a2a000-0000-7000-8000-000000000000": { agent: "gardener" } })],
  ];
  for (const [what, answer] of lies)
    await stream(givenBy(answer), async ({ frames, until }) => {
      await until(`the stream, ${what}`, () => frames.some(({ type }) => type === "app_events_connected"));
      const began = performance.now();
      const now = await recent();
      assert.ok(performance.now() - began < 1_500, `${what}: the list waited`);
      await wait(100);
      assert.deepEqual(sessions.map((id) => ["agentId" in now.get(id)!, frames.some(({ sessionId }) => sessionId === id)]), sessions.map(() => [false, false]), what);
    });
});

it("takes the other plugins' word while one is slow, and only what an app can draw", async () => {
  const slow = givenBy(() => new Promise(() => {}), async () => ({ [sessions[0]!]: { agent: `\u202egar\u0000dener${"x".repeat(500)}`, icon: { kind: "emoji", value: "two words" } } as never, [sessions[1]!]: { agent: "picker", icon } as never }));
  await stream(slow, async ({ rows, until }) => {
    await until("both", () => rows(sessions[0]!).length > 0 && rows(sessions[1]!).length > 0);
    const [{ agentId, agentIcon }] = rows(sessions[0]!) as [JsonRecord];
    assert.deepEqual([/^gardenerx{80,92}$/.test(String(agentId)), agentIcon], [true, undefined]);
    assert.deepEqual(rows(sessions[1]!)[0]!.agentIcon, icon);
  });
});

it("asks for a session its stream doesn't list only once, and forgets all when the plugin goes", async () => {
  const asked: (readonly string[])[] = [];
  const old = "01a2a000-0000-7000-8000-000000000001";
  let offers = true;
  const agents = givenBy(async (all) => {
    asked.push(all);
    return offers ? { [sessions[0]!]: { agent: "gardener" } } : {};
  });
  const phone = { ...ann, signIn: "phone-1" };
  await stream(agents, async ({ rows, until }, ctx) => {
    await until("the first", () => rows(sessions[0]!).length > 0);
    for (let times = 0; times < 3; times += 1) sentRows([old, sessions[0]!], ctx);
    await until("the older", () => asked.length === 2);
    await wait(200);
    assert.deepEqual(asked.slice(1), [[old]]);
    assert.equal((await recent()).get(sessions[0]!)!.agentId, "gardener");
    offers = false;
    agentsChanged();
    assert.equal((await recent()).get(sessions[0]!)!.agentId, undefined);
    await until("asked again", () => asked.length === 3);
  }, phone);
});

it("gives an agent's picture by its content alone, and one answer for all it doesn't give", async () => {
  const png = Buffer.concat([Buffer.from("\x89PNG\r\n\x1a\n", "latin1"), Buffer.from("rose")]);
  const nameOf = (bytes: Uint8Array) => `ia_${createHash("sha256").update(bytes).digest("base64url")}`;
  const of = (picture: SavedAgents["picture"]): Agents => {
    const given = [{ sessions: async () => ({}), picture }];
    return { host: pi.server.host, given: () => given };
  };
  const ask = (agents: Agents, name: string, as: PagePerson = ann) => pi.as(as, (ctx) => agentPicture(agents, name, ctx as Ctx));
  const hers: SavedAgents["picture"] = async (_name, ctx) => ((ctx.principal as unknown as { person: string }).person === ann.person ? png : undefined);
  const given = (await ask(of(hers), nameOf(png))) as unknown as { mime: string; read(from: number, length: number): Promise<Uint8Array> };
  assert.deepEqual([given.mime, Buffer.from(await given.read(0, png.length))], ["image/png", png]);
  const page = Buffer.from("<svg onload='x'/>");
  const large = Buffer.concat([png, Buffer.alloc(2 * 1024 * 1024)]);
  assert.equal(await ask(of(hers), nameOf(png), eve), undefined);
  for (const [picture, name] of [
    [none, nameOf(png)],
    [async () => { throw new Error("no"); }, nameOf(png)],
    [async () => png, nameOf(page)],
    [async () => page, nameOf(page)],
    [async () => large, nameOf(large)],
    [async () => "png" as never, nameOf(png)],
    [async () => png, "../../secret"],
  ] as const) assert.equal(await ask(of(picture), name), undefined);
  const began = performance.now();
  assert.equal(await ask(of(() => new Promise(() => {})), nameOf(png)), undefined);
  assert.ok(performance.now() - began < 8_000);
});
