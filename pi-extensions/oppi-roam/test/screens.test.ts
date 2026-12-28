import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { afterEach, beforeEach, it, mock } from "node:test";
import { BACKGROUND_CONTEXT as context, withAbortSignal } from "@earendil-works/pi-roam/v1";
import type { JsonRecord } from "../core/oppi.js";
import { Gone } from "../phone/follow.ts";
import { type Act, type Checked, ours, paged } from "../phone/views.ts";
import { type Screens, screensSocket } from "../phone/screens.ts";
import { changing, checkedView } from "./roam.ts";

beforeEach(() => mock.timers.enable({ apis: ["setTimeout", "Date"], now: 1_000_000 }));
afterEach(() => mock.timers.reset());

/** Lets `ms` pass, a quarter of a second at a time. */
const pass = async (ms: number) => {
  for (let at = 0; at < ms; at += 250) {
    mock.timers.tick(250);
    for (let turn = 0; turn < 5; turn += 1) await new Promise((resolve) => setImmediate(resolve));
  }
};

/** A phone watching a thing no plugin draws, on a Pi that can `break`. */
async function watching(ctx: unknown = context, views: readonly Checked[] = [], more: object = {}) {
  const frames: JsonRecord[] = [];
  const socket = Object.assign(new EventEmitter(), {
    OPEN: 1,
    readyState: 1,
    bufferedAmount: 0,
    terminate: mock.fn(),
    send: (words: string) => void frames.push(JSON.parse(words) as JsonRecord),
  });
  const things = changing({ rows: [{ thing: "t", workspace: "w", kind: "a.b.c", name: "Fern" }] });
  const settings = changing(false);
  const pi = { broken: false, runs: 0 };
  const host = {
    root: async (work: (ctx: never) => Promise<unknown>) => {
      pi.runs += 1;
      // A loop that never lets go would hang this test instead of failing it.
      if (pi.runs > 1000) return new Promise(() => {});
      if (pi.broken) throw new Error("down");
      return work({ get: async () => ({ things }) } as never);
    },
  };
  const screens = { kinds: changing(new Map()), displays: changing(new Map()), settings, webPages: () => false, host, views: Object.assign(changing(new Map(views.map((view) => [view.id, view]))), { has: async () => true, hasNow: async () => true, askedEvery: 30_000, ...more }) } as unknown as Screens;
  await screensSocket(socket as never, undefined as never, ctx as never, screens);
  socket.emit("message", JSON.stringify({ type: "watch", watch: "w1", entry: "oppi.item", scope: "server", page: "t", v: 1, draws: [] }));
  await pass(250);
  const fail = () => {
    pi.broken = true;
    settings.fail(new Error("down"));
  };
  return { frames, socket, things, pi, fail };
}

it("sends a page again after its failure, though its value is the same", async () => {
  const { frames, pi, fail } = await watching();
  fail();
  await pass(10_000);
  pi.broken = false;
  await pass(30_000);
  assert.deepEqual(frames.map(({ type }) => type), ["value", "failed", "value"]);
  assert.deepEqual(frames[2], frames[0]);
});

it("asks a failing Pi less and less often, and still every half minute", async () => {
  const { frames, pi, fail } = await watching();
  fail();
  await pass(10 * 60_000);
  assert.ok(pi.runs > 20 && pi.runs < 45, `${pi.runs} runs`);
  pi.broken = false;
  await pass(30_000);
  assert.equal(frames.at(-1)?.type, "value");
});

it("stops with its socket's scope, which Roam ends before the socket closes", async () => {
  const scope = new AbortController();
  const { pi, fail } = await watching(withAbortSignal(scope.signal, context));
  scope.abort();
  fail();
  const { runs } = pi;
  await pass(60_000);
  assert.ok(pi.runs <= runs + 1, `${pi.runs - runs} more runs`);
});

it("shows another part's page and runs its buttons with the values the page gave them", async () => {
  const taps: Act[] = [];
  const stop = { id: "stop", title: "Stop", values: { job: "j1" } };
  const view = checkedView(ours({
    id: "oppi.builds",
    title: "Builds",
    icon: "hammer",
    places: ["sidebar"],
    order: 1,
    page: paged((name) =>
      name === "list" ? async (_ctx, tell) => tell({ title: "Builds", sections: [{ id: "s", rows: [{ kind: "item", id: "r1", title: "Build", action: stop }] }] }) : undefined,
    ),
  }, {
    act: async (tap) => {
      taps.push(tap);
      if (tap.action !== "stop") throw new Error("Unknown button.");
      return { message: "Stopped." };
    },
  }));
  const { frames, socket } = await watching(context, [view]);
  const say = (frame: JsonRecord) => socket.emit("message", JSON.stringify(frame));
  say({ type: "watch", watch: "w2", entry: "oppi.builds", scope: "server", page: "list", v: 1 });
  await pass(250);
  say({ type: "act", watch: "w2", call: "c1", action: "stop", row: "r1", values: [{ field: "job", value: "other" }] });
  say({ type: "act", watch: "w2", call: "c2", action: "burn", row: "r1" });
  say({ type: "act", watch: "w1", call: "c3", action: "stop", row: "r1" });
  await pass(250);
  assert.deepEqual(taps[0], { page: "list", action: "stop", row: "r1", tapped: "r1", values: { job: "j1" } });
  const results = frames.filter(({ type }) => type === "result").sort((a, b) => String(a.call).localeCompare(String(b.call)));
  assert.deepEqual(results.map(({ ok, message }) => [ok, message]), [[true, "Stopped."], [false, "Unknown button."], [false, "This page is read-only."]]);
});

for (const [how, end] of [
  ["comes late", () => changing(new Map()).watch()],
  ["fails", () => Promise.reject(new Error("down"))],
] as const)
  // A rejection nobody hears fails the test here, and ends Pi Roam there.
  it(`outlives a chat's page that is gone while the list of views ${how}`, async () => {
    const view = checkedView(ours({ id: "oppi.builds", title: "Builds", icon: "hammer", places: ["chat.pill"], order: 1, page: paged(() => async () => { throw new Gone(); }) }));
    const watch = async () => {
      await new Promise((resolve) => setImmediate(resolve));
      return end();
    };
    const { frames, socket } = await watching(context, [view], { watch });
    socket.emit("message", JSON.stringify({ type: "watch", watch: "w2", entry: "oppi.chat", scope: "session:s.1", page: "list", v: 1, draws: ["pills"] }));
    await pass(1000);
    if (how === "comes late") assert.deepEqual(frames.filter(({ watch }) => watch === "w2"), [{ type: "ended", watch: "w2", reason: "gone" }]);
    socket.emit("close");
  });

it("cuts off a phone that stopped reading", async () => {
  const { frames, socket, things } = await watching();
  socket.bufferedAmount = 4 * 1024 * 1024 + 1;
  things.set({ rows: [{ thing: "t", workspace: "w", kind: "a.b.c", name: "Ivy" }] });
  await pass(3000);
  assert.deepEqual([frames.length, socket.terminate.mock.callCount() > 0], [1, true]);
});
