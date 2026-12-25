import assert from "node:assert/strict";
import { generateKeyPairSync } from "node:crypto";
import { EventEmitter } from "node:events";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, it as test } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, Question, until as untilValue, withAbortSignal, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { inputAuthor } from "@earendil-works/pi-roam/v1/harness";
import { SessionPresence, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { callAnswer, owner, person, type PagePerson, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import { ensureIdentityMaterial, identityConfigForDataDir, type JsonRecord } from "../core/oppi.js";
import { Alerts } from "../inbox/alerts.ts";
import { AlertStore, type Switch } from "../inbox/store.ts";
import { type Look, lookBack, whoseIs } from "../inbox/whose.ts";
import { Gone } from "../phone/follow.ts";
import type { OpenSocket, PairedPhone, Pairings } from "../phone/phones.ts";
import { placesNow, sessionNow } from "../phone/places.ts";
import { openSession } from "../phone/session.ts";
import { appEvents, sessionSocket } from "../phone/socket.ts";
import { openPush, registration, standInRelay } from "./relay.ts";
import { changing, GLOBAL, heldRun, LOCAL, NO_AGENTS, type Roam, roam } from "./roam.ts";

// Agents that give work to other sessions, as a crew does: what the person hears of it, and who is woken when one fails.

/** Each ends by itself, also when it waits for what never comes: this file must not hold up the next. */
const it = (name: string, work: () => Promise<void>) => test(name, { timeout: 240_000 }, work);
const PACE = { quiet: 300, looking: 1200, again: 400, crowd: 1500 };
const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const until = async <T>(what: string, is: () => T | Promise<T>, ms = 90_000): Promise<NonNullable<T>> => {
  for (const end = Date.now() + ms; ; await wait(30)) {
    const found = await is();
    if (found) return found as NonNullable<T>;
    if (Date.now() > end) throw new Error(`Never came: ${what}`);
  }
};

let pi: Roam;
let ann: PagePerson;
let kim: PagePerson;
let shop: string;
let global: string;
let count = 0;
before(async () => {
  pi = await roam(TEST_MODEL_PROVIDER);
  ann = await owner(pi.server, context);
  global = [...(await pi.as(ann, placesNow)).keys()][0] ?? "";
  const address = { host: "127.0.0.1", port: 1, user: "alex" };
  const hostKeys = ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMadeUpMadeUpMadeUpMadeUpMadeUpMadeUpMade"];
  await pi.at(ann, GLOBAL, (held, ctx) => held.makeThing({ kind: "pi.ssh.host", name: "Attic", input: { address, hostKeys, signIn: { kind: "system" } } }, ctx));
  shop = (await pi.at(ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: Project.name, name: "Shop", input: { folder: pi.server.home } }, ctx))).workspace;
  kim = await person(pi.server, { name: "Kim", in: [shop as never], role: "editor" }, context);
});
after(async () => {
  await pi.close();
  assert.deepEqual(pi.errors(), []);
});

const model = async (...script: string[]) => ({
  provider: await testModelProvider(pi.server, { workspace: global as never, by: ann as never, script, name: `Faux ${(count += 1)}` }, context),
  model: "faux-1",
  thinking: "off",
});
/** An answer the made-up provider fails with, a tool call it can't read; its words, up to 21 characters, stand in the error. */
const failing = (words: string) => callAnswer("x", {}).replace(/\{.*$/s, () => words);
const calls = (code: string) => callAnswer("codemode", { code });
/** A session of `who`'s in the shop whose agent may make others there. */
const session = async (name: string, script: string[], who = ann) => {
  const { workspace } = await pi.at(who, shop, async (held, ctx) => held.makeWorkspace({ kind: SessionWorkspace.name, name, input: { model: await model(...script) } }, ctx));
  await pi.at(ann, shop, (held, ctx) => (held as unknown as { setRole: (args: object, ctx: unknown) => Promise<null> }).setRole({ party: { kind: "agent", session: workspace }, role: "editor" }, ctx));
  return workspace;
};
/** The call that makes a lead and gives it its work; it answers the lead's id. */
const starts = async (name: string, ...script: string[]) =>
  calls(`const { session } = await tools.pi__sessions__session__make(${JSON.stringify({ workspace: shop, name, shared: true, model: await model(...script) })});
await tools.pi__agent_to_agent__messages__send({ session, message: "Do it." });
return session;`);
/** The call that writes to session `id`. */
const writes = (id: string, message: string) => calls(`return await tools.pi__agent_to_agent__messages__send(${JSON.stringify({ session: id, message })});`);
const answersIn = (id: string) => pi.as(ann, async (ctx) => Number((await sessionNow(ctx as Ctx, id)).lastAgentReplyAt ?? 0));
const say = (to: string, words: string, by = ann) =>
  pi.as(by, async (ctx) => void (await withTicks((await openSession(ctx as Ctx, to)).feed, "send")?.submit({ parts: [words], whenBusy: "followUp", requestId: `${to}${words}` as never }, ctx)));
const inShop = async (): Promise<JsonRecord[]> => (await phoneOf(ann)).sections?.find(({ id }) => id === "sessions")?.rows ?? [];
const phoneOf = async (who: PagePerson): Promise<{ sections?: { id: string; rows: JsonRecord[] }[] }> => (await pi.phone(who)).watch("oppi.place.page", shop).until(({ title }) => title === "Shop");
const lead = (name: string) => until(name, async () => (await inShop()).find(({ title }) => title === name)?.id as string | undefined);
/** The plugin's own messages in session `id`. */
const notices = (id: string) =>
  pi.as(ann, async (ctx) => {
    const page = await (await openSession(ctx as Ctx, id)).feed.entries?.({ order: "ascending", limit: 100 } as never, ctx);
    return ((page?.items ?? []) as { model?: JsonRecord[] }[]).filter((entry) => inputAuthor(entry as never)?.kind === "plugin").map((entry) => JSON.stringify(entry.model));
  });

/** Ann's phone away, with the alerts part on it. */
const away = (...wanted: Switch[]) => awayOf(ann, pi.server.host, ...wanted);
async function awayOf(who: PagePerson, host: object, ...wanted: Switch[]) {
  const folder = mkdtempSync(join(tmpdir(), "oppi-roam-crew-"));
  const identity = ensureIdentityMaterial(identityConfigForDataDir(folder));
  const relay = await standInRelay();
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const paired: PairedPhone = { device: "dev_1", person: who.person, name: "Theirs", signIn: "s1" as never, called: "Phone", at: 0, used: 0, fresh: false, key: publicKey.export({ format: "jwk" }), open: [] };
  const phones = changing<readonly PairedPhone[] | undefined>([paired]);
  const start = () => {
    const pairings = changing<Pairings | undefined>({ waiting: [], paired: [], approving: [] });
    const alerts = new Alerts({ store: new AlertStore(join(folder, "alerts.json")), identity, host: host as never, phones, pairings, changed: changing<object>({}), inboxOpen: () => false, log: () => {}, pace: PACE });
    alerts.setRelay(relay.origin);
    const stop = new AbortController();
    const done = pi.server.host.root((ctx) => alerts.run(ctx as Ctx), withAbortSignal(stop.signal, context));
    return { alerts, stop: async () => (stop.abort(), await done.catch(() => {}), await alerts.settled()) };
  };
  let running = start();
  const close = async () => {
    await running.stop();
    await relay.close();
    rmSync(folder, { recursive: true });
  };
  running.alerts.register("s1" as never, registration({ device: "dev_1", key: privateKey, fingerprint: identity.fingerprint, relay: relay.origin, sendToken: "osp1.r.p.one" }));
  try {
    for (const each of wanted) await pi.as(who, (ctx) => running.alerts.want(each, true, ctx));
  } catch (error) {
    await close();
    throw error;
  }
  // Failures are told from the first look on.
  await wait(300);
  return {
    opens: (...open: OpenSocket[]) => phones.set([{ ...paired, open }]),
    restart: async () => {
      await running.stop();
      running = start();
    },
    pushed: async () => (await Promise.all(relay.pushed.map(({ envelope }) => openPush(envelope, identity.publicKeyRaw)))).map(({ title, subtitle, body }) => [title, subtitle, body]),
    close,
  };
}
/** The failed sessions in `who`'s Inbox, by name. */
const inbox = async (who = ann) => {
  const page = await (await pi.phone(who)).watch("oppi.inbox", "list").until(({ title }) => title === "Inbox");
  return (page.sections as { id: string; rows: JsonRecord[] }[]).filter(({ id }) => id !== "history").flatMap(({ rows }) => rows.flatMap(({ kind, title }) => (kind === "item" ? [String(title)] : [])));
};

it("tells of a failed session an agent of theirs started, with its error, until it works again", async () => {
  const phone = await away("sessions");
  try {
    const boss = await session("Desk", [await starts("Lead: stamps", failing("Bearer s3cr3t\nnext")), "Handed over."]);
    await say(boss, "Get the stamps done");
    const id = await lead("Lead: stamps");
    await until("both alerts", async () => (await phone.pushed()).length === 2);
    const [title, subtitle, body] = (await phone.pushed()).find(([first]) => first === "Failed") ?? [];
    assert.deepEqual([title, subtitle], ["Failed", "Lead: stamps"]);
    assert.match(String(body), /Bearer \[REDACTED\]/);
    assert.doesNotMatch(String(body), /s3cr3t|next/);
    // The same words on its row.
    assert.deepEqual([(await inShop()).find((row) => row.id === id)?.reason, (await pi.as(ann, (ctx) => sessionNow(ctx as Ctx, id))).reason], [body, body]);
    await until("the entry", async () => (await inbox()).includes("Failed: “Lead: stamps”"));
    assert.deepEqual(await inbox(kim), []);
    await phone.restart();
    await wait(1500);
    assert.deepEqual([await notices(boss), (await phone.pushed()).length, (await inbox()).length], [[], 2, 1]);
    const good = await model("Done now.");
    await pi.as(ann, async (ctx) => {
      const open = await openSession(ctx as Ctx, id);
      await withTicks(open.agent, "configure")?.setModel({ conversation: open.conversation, model: good as never }, ctx);
    });
    await say(id, "Go on");
    await until("the entry gone", async () => (await inbox()).length === 0);
  } finally {
    await phone.close();
  }
});

it("tells again of a session that fails anew after the person wrote there, not after its agents did", async () => {
  const phone = await away("sessions");
  try {
    const id = await session("Coins", [failing("no coins")]);
    const boss = await session("Bank", [writes(id, "Go on"), "Told it.", writes(id, "Once more"), "Told it again."]);
    const failures = async () => (await phone.pushed()).filter(([title]) => title === "Failed").length;
    await say(id, "Get the coins");
    await until("the first", async () => (await failures()) === 1);
    for (const words of ["Look after it", "And again"]) {
      const before = await answersIn(boss);
      await say(boss, words);
      await until("its message", async () => (await answersIn(boss)) > before);
      await wait(1500);
    }
    assert.equal(await failures(), 1);
    await say(id, "Try it once more");
    await until("the second", async () => (await failures()) === 2);
    // Seen on the phone once it is opened there.
    await until("the entry", async () => (await inbox()).includes("Failed: “Coins”"));
    phone.opens({ session: id, answers: async () => true });
    await until("the entry gone", async () => (await inbox()).length === 0);
  } finally {
    await phone.close();
  }
});

it("takes an entry back when they come to Roam's page, not when a page left open connects again", async () => {
  const phone = await away("sessions");
  try {
    const id = await session("Tab", [failing("no tab")]);
    /** Ann's page showing the session, until it is left. */
    const page = async () => {
      let leave = () => {};
      const left = new Promise<void>((resolve) => (leave = resolve));
      let shown = () => {};
      const ready = new Promise<void>((resolve) => (shown = resolve));
      const done = pi.as(ann, async (ctx) => {
        const { count: people } = await ctx.get(SessionPresence, { session: id as never });
        await untilValue(people, (now) => now > 0, ctx);
        shown();
        await left;
      });
      await ready;
      return async () => (leave(), await done);
    };
    await say(id, "Go");
    await until("the entry", async () => (await inbox()).includes("Failed: “Tab”"));
    const first = await page();
    await wait(800);
    assert.deepEqual(await inbox(), ["Failed: “Tab”"]);
    await first();
    await wait(PACE.looking + 300);
    const second = await page();
    await until("the entry gone", async () => (await inbox()).length === 0);
    await second();
  } finally {
    await phone.close();
  }
});

it("tells of many failures at once by their number, and shows questions before them", async () => {
  const phone = await away("sessions");
  try {
    const names = Array.from({ length: 30 }, (_, at) => `Out ${at}`);
    const chats = await Promise.all(names.map((name) => session(name, [failing("overcast")])));
    await pi.at(kim, shop, (held, ctx) => held.raise({ type: Question.name, input: { question: "Shall we wait?" }, why: "" }, ctx));
    await Promise.all(chats.map((id) => say(id, "Go")));
    const told = async () => (await phone.pushed()).reduce((sum, [, , body]) => sum + Number(/^(\d+) sessions failed/.exec(String(body))?.[1] ?? 1), 0);
    // Each starts a process of its own to be read: slow on a busy computer.
    await until("all of them", async () => (await told()) === 30, 120_000);
    assert.ok((await phone.pushed()).length <= 12, `${(await phone.pushed()).length} alerts`);
    const page = await until("the Inbox", async () => {
      const now = await (await pi.phone(ann)).watch("oppi.inbox", "list").until(({ title }) => title === "Inbox");
      return now.sections.some(({ id, rows }: { id: string; rows: JsonRecord[] }) => id === "failed-more" && /^20 more/.test(String(rows[0]?.text))) ? now : undefined;
    });
    assert.equal(page.sections[0].rows[0].title, "Shall we wait?");
  } finally {
    await phone.close();
  }
});

it("doesn't take a long session of another person's for the reader's, nor one whose sender is gone", async () => {
  const made = (by: string) => ({ rowHere: true, by: { kind: "system", as: "maker" }, party: { kind: "person", person: by } });
  const as = (rows: object[], known: Partial<Look>) => {
    const ctx = { get: async ({ name }: { name: string }) => (name === "pi.things.share-list" ? { list: changing({ rows }) } : Promise.reject(new Gone())) };
    const host = { root: async (work: (root: object) => unknown) => work({ get: async () => ({ archivedOf: async ({ workspaces }: { workspaces: string[] }) => workspaces.flatMap((workspace) => (workspace === "gone" ? [] : [{ workspace, archived: workspace === "archived" }])) }) }) };
    return whoseIs("s1", "ann", host as never, ctx as never, { wrote: undefined, answer: "", toThem: false, since: 0, people: new Set(), sessions: new Set(), ...known });
  };
  assert.deepEqual(
    [await as([made("kim")], {}), await as([made("ann")], {}), await as([], {}), await as([], { sessions: new Set(["gone"]) }), await as([], { sessions: new Set(["archived"]) }), await as([], { sessions: new Set(["closed"]) }), await as([], { people: new Set(["kim"]) }), await as([made("kim")], { wrote: true })],
    ["another's", "theirs", "unknown", "unknown", "unknown", "another's", "another's", "theirs"],
  );
});

it("counts only a whole answer as one, though Roam counts what broke off", async () => {
  const by = (author: object) => ({ kind: "pi.harness.input", data: { author } });
  const said = (stopReason: string) => ({ kind: "pi.assistant", model: [{ role: "assistant", stopReason, content: [{ type: "text", text: stopReason }] }] });
  const lead = { kind: "agent", session: "boss", name: "" };
  const items = [by({ kind: "person", person: "ann", name: "" }), said("stop"), by(lead), said("error"), by(lead), said("aborted")].map((entry, at) => ({ ...entry, id: at + 1 }));
  const look = await lookBack("ann", (async () => ({ items, more: false })) as never, context as Ctx);
  assert.deepEqual([look.since, look.toThem, look.wrote], [2, true, true]);
});

it("leaves another person's sessions alone", async () => {
  const phone = await away("sessions");
  try {
    const hers = await session("Kim's desk", [await starts("Kim's lead", failing("hers")), "Handed over."], kim);
    await say(hers, "Go", kim);
    const broken = await session("Kim's own", [failing("hers too")], kim);
    await say(broken, "Go", kim);
    await lead("Kim's lead");
    const boss = await session("Post", [await starts("Lead: letters", failing("no letters")), "Handed over."]);
    await say(boss, "Go");
    await until("the alert", async () => (await phone.pushed()).some(([, subtitle]) => subtitle === "Lead: letters"));
    await wait(1500);
    assert.ok((await phone.pushed()).every(([, subtitle, body]) => !/Kim|hers/.test(`${subtitle} ${body}`)));
    assert.deepEqual([(await inbox()).filter((title) => /Kim/.test(title)), await notices(hers)], [[], []]);
  } finally {
    await phone.close();
  }
});

it("tells an answer to the person while a subagent still works, and the end once it is done", async () => {
  const held = heldRun();
  const phone = await away("sessions");
  try {
    const worker = await model(held.call, "Worker is done.");
    const boss = await session("Mill", [calls(`return await tools.pi__subagents__tools__spawn(${JSON.stringify({ name: "worker", task: "Grind.", model: worker })})`), "The worker grinds.", "All ground."]);
    await say(boss, "Grind the corn");
    await until("the answer", async () => (await phone.pushed()).length === 1);
    assert.equal((await phone.pushed())[0]?.[2], "The worker grinds.");
    held.release();
    await until("the end", async () => (await phone.pushed()).length === 2);
    await wait(1000);
    assert.deepEqual((await phone.pushed()).map(([, , body]) => body), ["The worker grinds.", "All ground."]);
  } finally {
    held.release();
    await phone.close();
  }
});

it("tells an app that opened a subagent when that is done", async () => {
  const held = heldRun();
  try {
    const worker = await model(held.call, "Woven.");
    const boss = await session("Loom", [calls(`return (await tools.pi__subagents__tools__spawn(${JSON.stringify({ name: "weaver", task: "Weave.", model: worker })}))`), "Weaving."]);
    await say(boss, "Weave");
    const id = await until("the subagent", () =>
      pi.as(ann, async (ctx) => {
        const { agent } = await openSession(ctx as Ctx, boss);
        const watch = await agent.subagents.watch(ctx);
        const [row] = watch.value.rows.filter(({ run }) => run.kind === "busy");
        await watch.stop();
        return row && `${boss}.${row.conversation}`;
      }),
    );
    const socket = () => {
      const frames: JsonRecord[] = [];
      const made = Object.assign(new EventEmitter(), { OPEN: 1, CLOSED: 3, readyState: 1, bufferedAmount: 0, send: (words: string) => void frames.push(JSON.parse(words) as JsonRecord), close: () => {}, terminate: () => {} });
      return { frames, socket: made, end: () => ((made.readyState = 3), made.emit("close")) };
    };
    const [app, other, chat] = [socket(), socket(), socket()];
    const rows = (of: typeof app) => of.frames.flatMap(({ type, summary }) => (type === "session_summary" && (summary as JsonRecord).id === id ? [(summary as JsonRecord).mark] : []));
    const asServer = (work: (root: Ctx) => Promise<unknown>) => pi.server.host.root((root) => work(root as Ctx), context);
    await pi.as({ ...ann, signIn: "phone-2" } as never, async (theirs) => {
      await appEvents(other.socket as never, {} as never, theirs as Ctx, NO_AGENTS);
      await pi.as({ ...ann, signIn: "phone-1" } as never, async (ctx) => {
        await appEvents(app.socket as never, {} as never, ctx as Ctx, NO_AGENTS);
        await sessionSocket(chat.socket as never, { params: { session: id } } as never, ctx as Ctx, "epoch", asServer as never, LOCAL);
        await until("its row", () => rows(app).at(-1) === "working");
        // The chat is left while it works.
        chat.end();
        held.release();
        await until("its end", () => rows(app).at(-1) === null);
        const told = app.frames.filter(({ type, sessionId }) => type === "session_summary" && sessionId === id);
        assert.ok(told.every(({ summary }) => (summary as JsonRecord).unlisted === true), "it takes no row in the app's lists");
        assert.equal("unlisted" in (await sessionNow(ctx as Ctx, boss)), false);
        app.end();
      });
      assert.deepEqual(rows(other), []);
      other.end();
    });
  } finally {
    held.release();
  }
});

it("tells once of a session that fails again with each report of its subagents", async () => {
  const held = heldRun();
  const phone = await away("sessions");
  try {
    const worker = await model(held.call, "Dug.");
    const id = await session("Quarry", [calls(`return await tools.pi__subagents__tools__spawn(${JSON.stringify({ name: "digger", task: "Dig.", model: worker })})`), failing("no stone")]);
    const errors = () =>
      pi.as(ann, async (ctx) => {
        const page = await (await openSession(ctx as Ctx, id)).feed.entries?.({ order: "ascending", limit: 100 } as never, ctx);
        return ((page?.items ?? []) as { model?: JsonRecord[] }[]).filter(({ model }) => model?.[0]?.stopReason === "error").length;
      });
    const failures = async () => (await phone.pushed()).filter(([title]) => title === "Failed").length;
    await say(id, "Get stones");
    await until("the first", async () => (await failures()) === 1);
    const before = await errors();
    held.release();
    await until("the next failure", async () => (await errors()) > before);
    await wait(2500);
    assert.equal(await failures(), 1);
  } finally {
    held.release();
    await phone.close();
  }
});

it("tells a question while failed sessions can't be read, and those once they can", async () => {
  /** Failed sessions on a machine that doesn't answer: what is asked of them comes to nothing until it is given up. */
  const silent = new Set<string>();
  const quiet = (own: object) =>
    new Proxy(own, {
      get(target, key) {
        const value = Reflect.get(target, key, target);
        if (typeof value !== "function") return value;
        if (key !== "get") return value.bind(target);
        return (contract: unknown, args: { workspace?: string }, ...more: unknown[]) => {
          if (!silent.has(args.workspace ?? "")) return value.call(target, contract, args, ...more);
          const { abortSignal } = target as Ctx;
          abortSignal?.throwIfAborted();
          return new Promise((_, reject) => abortSignal?.addEventListener("abort", () => reject(abortSignal.reason), { once: true }));
        };
      },
    });
  const host = { root: (work: (own: object) => unknown, ctx: never, options?: never) => pi.server.host.root((own) => work(quiet(own)) as never, ctx, options) };
  const phone = await awayOf(ann, host, "requests", "sessions");
  try {
    const names = Array.from({ length: 8 }, (_, at) => `Far ${at}`);
    const chats = await Promise.all(names.map((name) => session(name, [failing("too far")])));
    for (const id of chats) silent.add(id);
    await Promise.all(chats.map((id) => say(id, "Go")));
    await until("all to fail", async () => (await inShop()).filter(({ id, mark }) => chats.includes(String(id)) && mark === "failed").length === chats.length);
    await wait(PACE.quiet + 1000);
    await pi.at(kim, shop, (held, ctx) => held.raise({ type: Question.name, input: { question: "Is anybody there?" }, why: "" }, ctx));
    await until("the question", async () => (await phone.pushed()).some(([, , body]) => body === "Is anybody there?"));
    assert.ok((await phone.pushed()).every(([title]) => title !== "Failed"));
    // The machine is back: what waited for an answer of it is given up, and asked anew.
    silent.clear();
    await until("their entries", async () => {
      const page = await (await pi.phone(ann)).watch("oppi.inbox", "list").until(({ title }) => title === "Inbox");
      const titles = JSON.stringify(page.sections);
      return names.every((name) => titles.includes(`Failed: “${name}”`));
    });
  } finally {
    await phone.close();
  }
});

it("tells nobody of a failed session that a private one of another person's started", async () => {
  // Pi Roam lists sessions only to somebody with a role in Global; an editor there doesn't see private ones.
  const lou = await person(pi.server, { name: "Lou", in: [global as never], role: "editor" }, context);
  const phone = await awayOf(lou, pi.server.host, "sessions");
  try {
    const { workspace: desk } = await pi.at(ann, shop, async (held, ctx) =>
      held.makeWorkspace({ kind: SessionWorkspace.name, name: "Ann's closed desk", input: { model: await model(await starts("Ann's lead", failing("no luck")), "Handed over."), shared: false } }, ctx),
    );
    await pi.at(ann, shop, (held, ctx) => (held as unknown as { setRole: (args: object, ctx: unknown) => Promise<null> }).setRole({ party: { kind: "agent", session: desk }, role: "editor" }, ctx));
    await assert.rejects(pi.as(lou, (ctx) => openSession(ctx as Ctx, desk)));
    await say(desk, "Go");
    const id = await lead("Ann's lead");
    await until("it to fail", async () => (await inShop()).find((row) => row.id === id)?.mark === "failed");
    // Lou can open the lead itself, so only who gave it its work says that it is Ann's.
    await pi.as(lou, (ctx) => openSession(ctx as Ctx, id));
    const own = await session("Lou's try", [failing("no luck either")], lou);
    await say(own, "Go", lou);
    await until("Lou's own", async () => (await phone.pushed()).some(([, subtitle]) => subtitle === "Lou's try"));
    await wait(2500);
    assert.deepEqual((await phone.pushed()).map(([, subtitle]) => subtitle), ["Lou's try"]);
    assert.ok((await inbox(lou)).every((title) => !title.includes("Ann's lead")));
  } finally {
    await phone.close();
  }
});
