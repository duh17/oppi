// Which model answers the next message is the session's worker's to say, not the server's: with a worker that is behind.
// Its half of Pi Roam's sessions plugin is a copy here that waits while a file is there, before it hears of a changed
// model (`settings`) or tells the server of the one it has (`reports`).

import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { cpSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, beforeEach, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, PI_WORKSPACE } from "@earendil-works/pi-roam/v1";
import { owner, type PagePerson, TEST_MODEL_PROVIDER, type TestServer, testModelProvider, testServer } from "@earendil-works/pi-roam/v1/testing";
import { placesNow } from "../phone/places.ts";
import { type AsServer, createSession, modelsIn, openSession } from "../phone/session.ts";
import { sessionSocket } from "../phone/socket.ts";
import { LOCAL } from "./roam.ts";

const ROOT = join(import.meta.dirname, "..");
const ROAM = realpathSync(join(ROOT, "node_modules/@earendil-works/pi-roam"));

let dir: string;
let server: TestServer;
let ann: PagePerson;
/** The two logins, as Pi Roam and as the app name them. */
let old: { thing: string; provider: string };
let fresh: { thing: string; provider: string };

/** Holds the worker back from `what`, or lets it go on. */
const hold = (what: "settings" | "reports", on = true) => (on ? writeFileSync(join(dir, "hold", what), "") : rmSync(join(dir, "hold", what), { force: true }));

/** Pi Roam's own plugins, with a worker that can be held back. */
function heldBack(): string {
  const to = join(dir, "plugins");
  cpSync(join(ROAM, "plugins"), to, { recursive: true });
  const wait = (what: string) => `(async () => { while (isHeld(${JSON.stringify(join(dir, "hold", what))})) await new Promise((next) => setTimeout(next, 10)); })()`;
  const change = (file: string, from: string, by: string) => {
    const path = join(to, "sessions", file);
    const text = readFileSync(path, "utf8");
    assert.equal(text.split(from).length, 2, `${file} has changed`);
    writeFileSync(path, `import { existsSync as isHeld } from "node:fs";\n${text.replace(from, by)}`);
  };
  change("settings.ts", `if (own.state.value.kind === "live") publish(own);`, `await ${wait("settings")}; if (own.state.value.kind === "live") publish(own);`);
  change("reporter.ts", "queueMicrotask(() => void this.#send());", `void ${wait("reports")}.then(() => this.#send());`);
  return to;
}
const asServer = (<T>(work: (root: Ctx) => Promise<T>) => server.host.root(work as never, context)) as AsServer;
const until = async <T>(what: string, is: () => T | Promise<T>): Promise<NonNullable<T>> => {
  for (const end = Date.now() + 20_000; ; await new Promise((resolve) => setTimeout(resolve, 20))) {
    const found = await is();
    if (found) return found as NonNullable<T>;
    if (Date.now() > end) throw new Error(`Never came: ${what}`);
  }
};
const asAnn = <T>(work: (ctx: Ctx) => Promise<T>) => server.host.root((ctx) => work(ctx as Ctx), context, { principal: ann });
const choiceOf = ({ thing }: typeof old) => ({ provider: thing, model: "faux-1", thinking: "off" });

/** Runs `use` with a new session of the old model's, its chat open on a phone. */
const chatting = (use: (chat: { send(words: string, ...allowed: (typeof old)[]): Promise<any>; choose(which: typeof old): Promise<void>; heard(words: string): Promise<unknown>; reported(): Promise<string | undefined>; has(): Promise<string | undefined> }) => Promise<void>) =>
  asAnn(async (ctx) => {
    const session = await createSession(ctx, PI_WORKSPACE, { model: choiceOf(old) });
    const frames: any[] = [];
    const socket = Object.assign(new EventEmitter(), { OPEN: 1, readyState: 1, bufferedAmount: 0, send: (words: string) => void frames.push(JSON.parse(words)) });
    await sessionSocket(socket as never, { params: { session } } as never, ctx, "epoch", asServer, LOCAL);
    const { agent, conversation, feed } = await openSession(ctx, session);
    socket.emit("message", JSON.stringify({ type: "attach" }));
    /** The model the worker has, by its own view of the conversation. */
    const has = async () => {
      const watch = await feed.view!.watch(ctx);
      await watch.stop();
      return (watch.value as { docs?: Record<string, any> } | null)?.docs?.["pi.agent"]?.model?.provider as string | undefined;
    };
    await until("the first model in the worker", async () => (await has()) === old.thing);
    let count = 0;
    try {
      await use({
        send: (message, ...allowed) => {
          const requestId = `r${(count += 1)}`;
          socket.emit("message", JSON.stringify({ type: "prompt", message, clientTurnId: `${message} ${count}`, requestId, sharing: { providers: allowed.map(({ provider: id }) => ({ id })) } }));
          return until("an answer", () => frames.find((each) => each.type === "command_result" && each.requestId === requestId));
        },
        choose: async (which) => void (await agent.setModel!({ conversation, model: choiceOf(which) as never }, ctx)),
        heard: (words) => until(words, () => JSON.stringify(frames).includes(words)),
        has,
        reported: async () => {
          const watch = await agent.conversations.watch(ctx);
          await watch.stop();
          return watch.value.rows.find((row) => row.conversation === conversation)?.model?.provider;
        },
      });
    } finally {
      for (const what of ["settings", "reports"] as const) hold(what, false);
      socket.readyState = 3;
      socket.emit("close");
    }
  });

before(async () => {
  dir = mkdtempSync(join(tmpdir(), "oppi-roam-behind-"));
  mkdirSync(join(dir, "hold"));
  cpSync(ROOT, join(dir, "oppi"), { recursive: true, filter: (path) => !/\/(node_modules|test|scripts)$/.test(path) });
  server = await testServer({ plugins: [join(dir, "oppi"), TEST_MODEL_PROVIDER], builtIn: heldBack(), bases: "installed" }, context);
  ann = await owner(server, context);
  const [global] = (await asAnn(placesNow)).keys();
  const login = (name: string, answer: string) => testModelProvider(server, { workspace: global as never, by: ann as never, name, script: [answer] }, context);
  const things = [await login("Old", "From the old one."), await login("Fresh", "From the fresh one.")];
  const models = await until("both logins", async () => {
    const listed = await asServer((root) => modelsIn(root, global as never, "new"));
    return things.every((thing) => listed.some((model) => model.thing === thing)) ? listed : undefined;
  });
  [old, fresh] = things.map((thing) => ({ thing: thing as string, provider: models.find((model) => model.thing === thing)!.provider })) as [typeof old, typeof old];
});
beforeEach(() => {
  for (const what of ["settings", "reports"] as const) hold(what, false);
});
after(async () => {
  await server.close(context);
  rmSync(dir, { recursive: true, force: true });
});

/** Leaves `AnsweringModel` out of the plugin's worker part, as an earlier version of it, or puts it back; running workers take that up. */
const older = async (is: boolean) => {
  const text = readFileSync(join(ROOT, "phone/worker.ts"), "utf8");
  const [start, end] = [text.indexOf("  host.serve(\n    AnsweringModel,"), text.indexOf("/** Has the worker keep a comments mention's data")];
  assert.ok(start > 0 && end > start);
  writeFileSync(join(dir, "oppi/phone/worker.ts"), is ? `${text.slice(0, start)}}\n\n${text.slice(end)}` : text);
  await server.apply(context);
};

const isRefused = ({ success, code, error }: any) => {
  assert.equal(success, false);
  assert.ok(code === "ai_sharing_required" || /Nothing was sent/.test(error), String(error));
};

it("sends nothing to a model the worker still has and never told of", async () => {
  hold("reports");
  await chatting(async (chat) => {
    assert.equal(await chat.reported(), undefined);
    hold("settings");
    await chat.choose(fresh);
    assert.equal(await chat.has(), old.thing);
    isRefused(await chat.send("One", fresh));
    // Whoever allowed both is asked nothing, and the new one answers once the worker has it.
    hold("settings", false);
    assert.equal((await chat.send("Two", fresh)).success, true);
    await chat.heard("From the fresh one.");
  });
});

it("sends nothing to a model the worker has while the server has an older word of it", async () => {
  await chatting(async (chat) => {
    await until("the first report", async () => (await chat.reported()) === old.thing);
    hold("reports");
    await chat.choose(fresh);
    // The worker takes that one up, which the server doesn't hear.
    await until("it in the worker", async () => (await chat.has()) === fresh.thing);
    hold("settings");
    await chat.choose(old);
    assert.deepEqual([await chat.reported(), await chat.has()], [old.thing, fresh.thing]);
    isRefused(await chat.send("One", old));
    hold("settings", false);
    assert.equal((await chat.send("Two", old)).success, true);
    await chat.heard("From the old one.");
  });
});

it("refuses in words while a worker runs the plugin from before it could say, and sends once it runs this one", async () => {
  await chatting(async (chat) => {
    assert.equal((await chat.send("One", old)).success, true);
    await chat.heard("From the old one.");
    await older(true);
    const began = performance.now();
    const refusal = await chat.send("Two", old);
    assert.deepEqual([refusal.success, refusal.code, refusal.error], [false, undefined, "Pi Roam is still starting this chat. Nothing was sent. Try again."]);
    assert.ok(performance.now() - began < 3_700);
    await older(false);
    assert.equal((await chat.send("Three", old)).success, true);
  });
});
