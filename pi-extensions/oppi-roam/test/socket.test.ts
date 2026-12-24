import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { readFileSync } from "node:fs";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, createHost, type Ctx, defineFacet, idOf, PI_WORKSPACE, type PiRoamPrincipal, ThingsList, until, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { Machines } from "@earendil-works/pi-roam/v1/environments";
import { createHttp, Http, OneThing, ServerRuntime, WebSocket, type WebSocketHandle } from "@earendil-works/pi-roam/v1/server";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { AgentKind, ConversationChoice, SessionDefaultsKind } from "@earendil-works/pi-roam/v1/sessions";
import { owner, type PagePerson, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import type { JsonRecord } from "../core/oppi.js";
import { createUpload, mentionsOf, receiveUpload } from "../phone/files.ts";
import { placesNow } from "../phone/places.ts";
import { closeSocket } from "../phone/server.ts";
import { createSession, modelsIn, openSession } from "../phone/session.ts";
import { appEvents, sendFrame, sessionSocket } from "../phone/socket.ts";
import { type Roam, roam } from "./roam.ts";

let pi: Roam;
let ann: PagePerson;
before(async () => {
  pi = await roam(TEST_MODEL_PROVIDER);
  ann = await owner(pi.server, context);
});
after(() => pi.close());

const asServer = (<T>(work: (root: Ctx) => Promise<T>) => pi.server.host.root(work, context)) as never;

/** Runs `use` with session `session`'s chat open on a phone; `ask` sends a command and gives its result. */
const chatting = (session: string, use: (chat: { frames: JsonRecord[]; ask(frame: JsonRecord): Promise<JsonRecord>; until(is: (frame: JsonRecord) => unknown): Promise<JsonRecord> }) => Promise<void>) =>
  pi.as(ann, async (ctx) => {
    const frames: JsonRecord[] = [];
    const socket = Object.assign(new EventEmitter(), { OPEN: 1, readyState: 1, bufferedAmount: 0, send: (words: string) => void frames.push(JSON.parse(words) as JsonRecord) });
    const next = async (is: (frame: JsonRecord) => unknown) => {
      for (const end = Date.now() + 20_000; ; ) {
        const found = frames.find(is);
        if (found) return found;
        if (Date.now() > end) throw new Error(`Never came: ${JSON.stringify(frames).slice(-1500)}`);
        await new Promise((resolve) => setTimeout(resolve, 20));
      }
    };
    let asked = 0;
    await sessionSocket(socket as never, { params: { session } } as never, ctx, "epoch", asServer);
    await use({
      frames,
      until: next,
      ask: (frame) => {
        const requestId = `r${(asked += 1)}`;
        socket.emit("message", JSON.stringify({ ...frame, requestId }));
        return next((each) => each.type === "command_result" && each.requestId === requestId);
      },
    });
    socket.readyState = 3;
    socket.emit("close");
  });
const answered = (frame: JsonRecord) => (frame.entries as { kind: string }[] | undefined)?.some(({ kind }) => kind === "pi.assistant");

it("refuses a first message only when Roam has no model, and otherwise picks the default model", async () => {
  const [global] = (await pi.as(ann, placesNow)).keys();
  const make = () => pi.as(ann, (ctx) => createSession(ctx, PI_WORKSPACE, {}));
  const prompt = { type: "prompt", message: "Hi", clientTurnId: "t1" };
  const session = await make();
  // No provider yet: Roam truly has no model at all, so the first message is refused.
  await chatting(session, async (chat) => {
    const refusal = await chat.ask(prompt);
    assert.deepEqual([refusal.success, refusal.error], [false, "Choose a model first."]);
    assert.ok(chat.frames.every(({ type }) => type !== "turn_ack"));
  });
  // Once a provider exists, even with no Session defaults model configured, Roam's firstOffered rule applies.
  const provider = await testModelProvider(pi.server, { workspace: global as never, by: ann as never, script: ["Hello.", "From defaults."] }, context);
  const models = await pi.server.host.root((ctx) => modelsIn(ctx as Ctx, session as never, "own"), context);
  assert.ok(models[0]?.id);
  await chatting(session, async (chat) => {
    await chat.ask({ type: "attach" });
    assert.equal((await chat.ask({ ...prompt, clientTurnId: "t2" })).success, true);
    await chat.until(answered);
    const state = chat.frames.find((f) => f.type === "state" && (f.session as JsonRecord | undefined)?.model === models[0]?.id);
    assert.ok(state, "expected state frame with first offered model");
  });
  // Explicit Session defaults override firstOffered.
  const thing = await pi.server.host.root(async (root) => until((await root.get(OneThing, { kind: SessionDefaultsKind.name })).thing, (id) => id !== "", root), context);
  await pi.as(ann, async (ctx) => {
    const defaults = await ctx.get(SessionDefaultsKind.contract, { workspace: PI_WORKSPACE, thing: thing as never });
    await defaults.setFields?.({ model: { provider, model: "faux-thinking", thinking: "low" } as never }, ctx);
  });
  await chatting(await make(), async (chat) => {
    assert.equal((await chat.ask({ ...prompt, clientTurnId: "t3" })).success, true);
    await chat.ask({ type: "attach" });
    await chat.until(answered);
  });
});

it("reports the session's nearest default model on connect and refuses sending if that choice changes before the first prompt", async () => {
  const [global] = (await pi.as(ann, placesNow)).keys();
  const provA = await testModelProvider(pi.server, { workspace: global as never, by: ann as never, name: "Alpha", script: ["From A."] }, context);
  const project = (
    await pi.at(ann, PI_WORKSPACE, (held, ctx) => held.makeWorkspace({ kind: Project.name, name: "Orchard", input: { folder: pi.server.home } }, ctx))
  ).workspace;
  const provB = await testModelProvider(pi.server, { workspace: project as never, by: ann as never, name: "Beta", script: ["From B."] }, context);

  // Set Global's default to provA/faux-thinking ("faux-2/faux-thinking") and Orchard's default to provB/faux-1 ("faux/faux-1").
  const globalDefaultsId = await pi.server.host.root(
    async (root) => until((await root.get(OneThing, { kind: SessionDefaultsKind.name })).thing, (id) => id !== "", root),
    context,
  );
  await pi.as(ann, async (ctx) => {
    const defaults = await ctx.get(SessionDefaultsKind.contract, { workspace: PI_WORKSPACE, thing: globalDefaultsId as never });
    await defaults.setFields?.({ model: { provider: provA, model: "faux-thinking", thinking: "low" } as never }, ctx);
  });
  const projectDefaultsId = await pi.as(ann, async (ctx) => {
    const list = await ctx.get(ThingsList, { workspace: project as never, kind: SessionDefaultsKind.name, from: "" });
    const rows = (await until(list.list, (l) => l.rows.length > 0, ctx)).rows;
    const row = rows.findLast((r) => !r.hidden);
    return row ? idOf(SessionDefaultsKind, row) : undefined;
  });
  assert.ok(projectDefaultsId, "project has its own SessionDefaults");
  // Make a bare session in Orchard while Orchard's defaults still have model: null (so neither pi.agent nor agent.model has a model yet).
  await pi.as(ann, async (ctx) => {
    const defaults = await ctx.get(SessionDefaultsKind.contract, { workspace: project as never, thing: projectDefaultsId! });
    await defaults.setFields?.({ model: null }, ctx);
  });
  const session = await pi.as(ann, (ctx) => createSession(ctx, project, {}));
  // Now configure Orchard's default to provB/faux-1 (nearest provider -> "faux/faux-1", distinct from Global's "faux-2/faux-thinking").
  await pi.as(ann, async (ctx) => {
    const defaults = await ctx.get(SessionDefaultsKind.contract, { workspace: project as never, thing: projectDefaultsId! });
    await defaults.setFields?.({ model: { provider: provB, model: "faux-1", thinking: "off" } as never }, ctx);
  });

  await chatting(session, async (chat) => {
    // Even before any message, connected.session.model must report Orchard's default (faux/faux-1), not undefined and not Global's faux-2/faux-thinking.
    const connected = await chat.until((f) => f.type === "connected");
    assert.equal((connected.session as JsonRecord).model, "faux/faux-1");

    // Now change Orchard's default to provA/faux-thinking ("faux-2/faux-thinking") while the chat is open and before sending:
    await pi.as(ann, async (ctx) => {
      const defaults = await ctx.get(SessionDefaultsKind.contract, { workspace: project as never, thing: projectDefaultsId! });
      await defaults.setFields?.({ model: { provider: provA, model: "faux-thinking", thinking: "high" } as never }, ctx);
    });
    const refusal = await chat.ask({ type: "prompt", message: "Hi", clientTurnId: "p-changed" });
    assert.equal(refusal.success, false, "must refuse when resolved model changed since last reported");
    assert.ok(typeof refusal.error === "string" && refusal.error.length > 0);
    assert.ok(chat.frames.every((f) => f.type !== "turn_ack"), "must not dispatch turn before consent sees new model");
    const updated = chat.frames.findLast((f) => f.type === "state");
    assert.equal((updated?.session as JsonRecord | undefined)?.model, "faux-2/faux-thinking");
    assert.equal((updated?.session as JsonRecord | undefined)?.thinkingLevel, "high");

    // Sending again after the updated state was reported succeeds with the new model.
    await chat.ask({ type: "attach" });
    assert.equal((await chat.ask({ type: "prompt", message: "Hi again", clientTurnId: "p-ok" })).success, true);
    await chat.until(answered);
  });
});

it("stops all watches and never sends when an appEvents socket closes during handshake", async () => {
  await pi.as(ann, async (realCtx) => {
    let sentWhileClosed = 0;
    const socket = Object.assign(new EventEmitter(), {
      OPEN: 1,
      CLOSED: 3,
      readyState: 1,
      bufferedAmount: 0,
      send: () => {
        if (socket.readyState !== socket.OPEN) {
          sentWhileClosed += 1;
          throw new Error("WebSocket is not open");
        }
      },
    });
    let activeWatches = 0;
    let closeTriggered = false;
    const wrapWatchable = <T extends { watch: (c: Ctx) => Promise<{ stop: () => Promise<void> }> }>(obj: T): T =>
      new Proxy(obj, {
        get(target, prop) {
          if (prop === "watch") {
            return async (c: Ctx) => {
              const handle = await target.watch(c);
              activeWatches += 1;
              // Simulate revocation / disconnect while the initial watch Promise.all is in flight.
              if (!closeTriggered) {
                closeTriggered = true;
                socket.readyState = 3;
                socket.emit("close");
              }
              let stopped = false;
              return new Proxy(handle, {
                get(hTarget, hProp) {
                  if (hProp === "stop") {
                    return async () => {
                      if (!stopped) {
                        stopped = true;
                        activeWatches -= 1;
                      }
                      return hTarget.stop();
                    };
                  }
                  const v = Reflect.get(hTarget, hProp, hTarget);
                  return typeof v === "function" ? v.bind(hTarget) : v;
                },
              });
            };
          }
          const v = Reflect.get(target, prop, target);
          return typeof v === "function" ? v.bind(target) : v;
        },
      });
    const ctx = new Proxy(realCtx, {
      get(target, prop) {
        if (prop === "get") {
          return async (kind: unknown, args: unknown) => {
            const res = (await target.get(kind as never, args as never)) as Record<string, unknown>;
            if (res && typeof res === "object") {
              if ("list" in res && res.list && typeof res.list === "object") {
                return new Proxy(res, {
                  get(rTarget, rProp) {
                    if (rProp === "list") return wrapWatchable(rTarget.list as never);
                    const v = Reflect.get(rTarget, rProp, rTarget);
                    return typeof v === "function" ? v.bind(rTarget) : v;
                  },
                });
              }
              if ("revision" in res && res.revision && typeof res.revision === "object") {
                return new Proxy(res, {
                  get(rTarget, rProp) {
                    if (rProp === "revision") return wrapWatchable(rTarget.revision as never);
                    const v = Reflect.get(rTarget, rProp, rTarget);
                    return typeof v === "function" ? v.bind(rTarget) : v;
                  },
                });
              }
            }
            return res;
          };
        }
        const v = Reflect.get(target, prop, target);
        return typeof v === "function" ? v.bind(target) : v;
      },
    });

    await appEvents(socket as never, {} as never, ctx);
    assert.equal(sentWhileClosed, 0);
    assert.equal(activeWatches, 0, "all three Chord watches must be stopped when socket closes mid-handshake");
  });
});

it("forcibly terminates a revoked socket that ignores the polite close frame", async () => {
  let closedWith: [number, string] | undefined;
  let terminated = false;
  const hung = Object.assign(new EventEmitter(), {
    CLOSED: 3 as const,
    readyState: 1,
    close: (code?: number, reason?: string) => {
      closedWith = [code ?? 0, String(reason ?? "")];
      // Simulate a revoked client that never ACKs the close frame (readyState stays CLOSING = 2).
      hung.readyState = 2;
    },
    terminate: () => {
      terminated = true;
      hung.readyState = 3;
      hung.emit("close");
    },
  });
  closeSocket(hung as never, 4001, "auth_expired", 30);
  assert.deepEqual(closedWith, [4001, "auth_expired"]);
  assert.equal(terminated, false);
  await new Promise((r) => setTimeout(r, 80));
  assert.equal(terminated, true);

  // A polite peer that closes promptly is never forcibly terminated.
  let politeTerminated = false;
  const polite = Object.assign(new EventEmitter(), {
    CLOSED: 3 as const,
    readyState: 1,
    close: () => {
      polite.readyState = 3;
      polite.emit("close");
    },
    terminate: () => {
      politeTerminated = true;
    },
  });
  closeSocket(polite as never, 4001, "auth_expired", 30);
  await new Promise((r) => setTimeout(r, 60));
  assert.equal(politeTerminated, false);
});

it("binds uploaded attachments to their target session and consumes them on dispatch", async () => {
  const make = () => pi.as(ann, (ctx) => createSession(ctx, PI_WORKSPACE, {}));
  const [sessionA, sessionB] = [await make(), await make()];
  const port = (await pi.server.host.registry(ServerRuntime, context)).value.listening()!.port;
  const { signIn } = await pi.server.host.root(
    async (ctx) => (await ctx.get(SignIns, {})).issue({ person: ann.person, name: ann.name, provider: "test", subject: "d1", label: "Test", kind: "device" }, ctx),
    context,
  );
  const uploadId = await pi.as({ ...ann, signIn }, async (ctx) => {
    const created = await createUpload(sessionA, { name: "secret.txt", mimeType: "text/plain", sizeBytes: 6 }, ctx as Ctx);
    const id = String(created.uploadId);
    const fakeReq = {
      params: { session: sessionA, attachment: id },
      async *body() {
        yield new TextEncoder().encode("secret");
      },
    };
    await receiveUpload(fakeReq as never, port, ctx as Ctx);
    return id;
  });

  // Cross-session use in sessionB must fail.
  await chatting(sessionB, async (chat) => {
    const res = await chat.ask({ type: "prompt", message: "Steal", attachments: [{ id: uploadId, name: "secret.txt" }], clientTurnId: "t-b" });
    assert.equal(res.success, false, "cross-session attachment must be refused");
  });

  // Same-session use in sessionA succeeds once, then replay fails.
  await chatting(sessionA, async (chat) => {
    const ok = await chat.ask({ type: "prompt", message: "Use", attachments: [{ id: uploadId, name: "secret.txt" }], clientTurnId: "t-a1" });
    assert.equal(ok.success, true, `same-session attachment should succeed: ${JSON.stringify(ok)}`);
    const replay = await chat.ask({ type: "prompt", message: "Again", attachments: [{ id: uploadId, name: "secret.txt" }], clientTurnId: "t-a2" });
    assert.equal(replay.success, false, "replayed attachment must be refused");
  });
});

/** `ctx` with the session's agent working at `location`. */
const elsewhere = (ctx: Ctx, location: { machine: string; folder: string }) => {
  const at = { value: location, watch: async () => ({ value: location, start() {}, stop: async () => ({ kind: "stopped" }), closed: new Promise(() => {}) }) };
  return new Proxy(ctx, {
    get(target, prop) {
      const own = Reflect.get(target, prop, target);
      if (prop !== "get") return typeof own === "function" ? own.bind(target) : own;
      return async (type: { name?: string }, ...rest: never[]) => {
        const held = await (target.get as (...args: unknown[]) => Promise<object>)(type, ...rest);
        if (type.name !== AgentKind.name) return held;
        return new Proxy(held, {
          get(agent, name) {
            const value = name === "location" ? at : Reflect.get(agent, name, agent);
            return typeof value === "function" ? value.bind(agent) : value;
          },
        });
      };
    },
  });
};

it("sends an attachment to the computer its conversation works on, though another is listed first", async () => {
  const port = (await pi.server.host.registry(ServerRuntime, context)).value.listening()!.port;
  const { signIn } = await pi.server.host.root(
    async (ctx) => (await ctx.get(SignIns, {})).issue({ person: ann.person, name: ann.name, provider: "test", subject: "d2", label: "Test", kind: "device" }, ctx),
    context,
  );
  const as = <T>(work: (ctx: Ctx) => Promise<T>) => pi.as({ ...ann, signIn }, (ctx) => work(ctx as Ctx));
  // Nothing listens there: a computer that is off.
  const address = { host: "127.0.0.1", port: 1, user: "alex" };
  const { thing: attic } = await pi.at(ann, PI_WORKSPACE, (held, ctx) =>
    held.makeThing({ kind: "pi.ssh.host", name: "Attic", input: { address, hostKeys: ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMadeUpMadeUpMadeUpMadeUpMadeUpMadeUpMade"], signIn: { kind: "system" } } }, ctx),
  );
  try {
    const session = await as((ctx) => createSession(ctx, PI_WORKSPACE, {}));
    const attach = (worksOn?: string) =>
      as(async (real) => {
        // Roam moves no session to a computer that is off: this one went off since.
        const ctx = worksOn === undefined ? real : elsewhere(real, { machine: worksOn, folder: "/work" });
        const id = String((await createUpload(session, { name: "note.txt", mimeType: "text/plain", sizeBytes: 5 }, ctx)).uploadId);
        await receiveUpload({ params: { session, attachment: id }, async *body() { yield new TextEncoder().encode("beans"); } } as never, port, ctx);
        const [mention] = mentionsOf(session, [{ id, name: "note.txt" }]);
        return mention!.subject as unknown as { machine: string; path: string };
      });
    const here = await as(async (ctx) => {
      const machines = await until((await ctx.get(Machines, { workspace: session as never })).machines, ({ rows }) => rows.length === 2, ctx);
      assert.equal(machines.rows[0]?.machine, attic);
      return machines.rows[1]!.machine as string;
    });
    const sent = await attach();
    assert.deepEqual([sent.machine, readFileSync(sent.path, "utf8")], [here, "beans"]);

    // No place chosen: This device, as in Roam's composer.
    await as(async (ctx) => {
      const { agent } = await openSession(ctx, session);
      await withTicks(agent, "configure")!.moveLocation({ location: null }, ctx);
      await until(agent.location, (at) => at === null, ctx);
    });
    assert.equal((await attach()).machine, here);
    await assert.rejects(attach(attic), /The computer this chat works on can't be reached now/);
  } finally {
    await pi.at(ann, PI_WORKSPACE, (held, ctx) => held.removeThing({ thing: attic }, ctx));
  }
});

it("terminates sessionSocket and appEvents sockets when unsent data passes the limit", async () => {
  const session = await pi.as(ann, (ctx) => createSession(ctx, PI_WORKSPACE, {}));
  const waitState = async (what: string, is: () => unknown) => {
    for (const end = Date.now() + 10_000; !is(); await new Promise((r) => setTimeout(r, 20))) {
      if (Date.now() > end) throw new Error(`Never came: ${what}`);
    }
  };
  await pi.as(ann, async (ctx) => {
    const makeSocket = () => {
      const frames: JsonRecord[] = [];
      let terminated = false;
      const socket = Object.assign(new EventEmitter(), {
        OPEN: 1,
        CLOSED: 3,
        readyState: 1,
        bufferedAmount: 0,
        send: (words: string) => void frames.push(JSON.parse(words) as JsonRecord),
        terminate: () => {
          terminated = true;
          socket.readyState = 3;
          socket.emit("close");
        },
      });
      return { socket, frames, terminated: () => terminated };
    };

    // sessionSocket: once bufferedAmount exceeds 4 MB, sending terminates instead of queueing more.
    const chat = makeSocket();
    await sessionSocket(chat.socket as never, { params: { session } } as never, ctx, "epoch", asServer);
    const beforeChat = chat.frames.length;
    chat.socket.bufferedAmount = 4 * 1024 * 1024 + 1;
    chat.socket.emit("message", JSON.stringify({ type: "get_state", requestId: "st-1" }));
    await waitState("sessionSocket terminated", chat.terminated);
    assert.equal(chat.frames.length, beforeChat);

    // appEvents: once bufferedAmount exceeds 4 MB, the next event terminates instead of sending.
    const events = makeSocket();
    await appEvents(events.socket as never, {} as never, ctx);
    const beforeEvents = events.frames.length;
    events.socket.bufferedAmount = 4 * 1024 * 1024 + 1;
    await createSession(ctx, PI_WORKSPACE, { name: "Trigger backpressure" });
    await waitState("appEvents terminated", events.terminated);
    assert.equal(events.frames.length, beforeEvents);
  });
});

it("closes sessionSocket and appEvents when a watch ends unexpectedly", async () => {
  const [global] = (await pi.as(ann, placesNow)).keys();
  const provider = await testModelProvider(pi.server, { workspace: global as never, by: ann as never, script: ["Hello."] }, context);
  const session = await pi.as(ann, (ctx) => createSession(ctx, PI_WORKSPACE, { model: { provider, model: "faux-1", thinking: "off" } }));
  const waitState = async (what: string, is: () => unknown) => {
    for (const end = Date.now() + 10_000; !is(); await new Promise((r) => setTimeout(r, 20))) {
      if (Date.now() > end) throw new Error(`Never came: ${what}`);
    }
  };

  await pi.as(ann, async (realCtx) => {
    // 1. sessionSocket: a Roam object refuses once inside #advance -> watch ends -> socket closes with 1011.
    let armed = false;
    let refusedOnce = false;
    const chatCtx = new Proxy(realCtx, {
      get(target, prop) {
        if (prop === "get") {
          return async (kind: { name?: string }, args: unknown, opts?: unknown) => {
            if (armed && !refusedOnce && kind?.name === "pi.things.workspace") {
              refusedOnce = true;
              throw new Error("temporarily unavailable");
            }
            return target.get(kind as never, args as never, opts as never);
          };
        }
        const v = Reflect.get(target, prop, target);
        return typeof v === "function" ? v.bind(target) : v;
      },
    });
    const frames: JsonRecord[] = [];
    let closedWith: [number, string] | undefined;
    const chatSocket = Object.assign(new EventEmitter(), {
      OPEN: 1,
      CLOSED: 3,
      readyState: 1,
      bufferedAmount: 0,
      send: (words: string) => void frames.push(JSON.parse(words) as JsonRecord),
      close: (code?: number, reason?: string) => {
        closedWith = [code ?? 0, String(reason ?? "")];
        chatSocket.readyState = 3;
        chatSocket.emit("close");
      },
      terminate: () => {
        chatSocket.readyState = 3;
        chatSocket.emit("close");
      },
    });
    await sessionSocket(chatSocket as never, { params: { session } } as never, chatCtx, "epoch", asServer);
    armed = true;
    chatSocket.emit("message", JSON.stringify({ type: "prompt", message: "Hi", clientTurnId: "t-watch", requestId: "p1" }));
    await waitState("sessionSocket closed on watch error", () => closedWith !== undefined);
    assert.equal(refusedOnce, true);
    assert.equal(closedWith?.[0], 1011);

    // 2. appEvents: one of its three watches ends unexpectedly -> socket closes with 1011 and other watches stop.
    let endOneWatch: ((end: { kind: "ended" }) => void) | undefined;
    let stoppedCount = 0;
    let wrappedFirst = false;
    const wrapWatchable = <T extends { watch: (c: Ctx) => Promise<{ stop: () => Promise<unknown>; closed: Promise<unknown> }> }>(obj: T): T =>
      new Proxy(obj, {
        get(target, prop) {
          if (prop === "watch") {
            return async (c: Ctx) => {
              const handle = await target.watch(c);
              const isTarget = !wrappedFirst;
              wrappedFirst = true;
              const customClosed = isTarget
                ? new Promise<{ kind: "ended" }>((resolve) => {
                    endOneWatch = resolve;
                  })
                : undefined;
              let stopped = false;
              return new Proxy(handle, {
                get(hTarget, hProp) {
                  if (hProp === "closed" && customClosed) return Promise.race([hTarget.closed, customClosed]);
                  if (hProp === "stop") {
                    return async () => {
                      if (!stopped) {
                        stopped = true;
                        stoppedCount += 1;
                      }
                      return hTarget.stop();
                    };
                  }
                  const v = Reflect.get(hTarget, hProp, hTarget);
                  return typeof v === "function" ? v.bind(hTarget) : v;
                },
              });
            };
          }
          const v = Reflect.get(target, prop, target);
          return typeof v === "function" ? v.bind(target) : v;
        },
      });
    const eventsCtx = new Proxy(realCtx, {
      get(target, prop) {
        if (prop === "get") {
          return async (kind: unknown, args: unknown) => {
            const res = (await target.get(kind as never, args as never)) as Record<string, unknown>;
            if (res && typeof res === "object") {
              if ("list" in res && res.list && typeof res.list === "object") {
                return new Proxy(res, {
                  get(rTarget, rProp) {
                    if (rProp === "list") return wrapWatchable(rTarget.list as never);
                    const v = Reflect.get(rTarget, rProp, rTarget);
                    return typeof v === "function" ? v.bind(rTarget) : v;
                  },
                });
              }
              if ("revision" in res && res.revision && typeof res.revision === "object") {
                return new Proxy(res, {
                  get(rTarget, rProp) {
                    if (rProp === "revision") return wrapWatchable(rTarget.revision as never);
                    const v = Reflect.get(rTarget, rProp, rTarget);
                    return typeof v === "function" ? v.bind(rTarget) : v;
                  },
                });
              }
            }
            return res;
          };
        }
        const v = Reflect.get(target, prop, target);
        return typeof v === "function" ? v.bind(target) : v;
      },
    });
    let eventsClosedWith: [number, string] | undefined;
    const eventsSocket = Object.assign(new EventEmitter(), {
      OPEN: 1,
      CLOSED: 3,
      readyState: 1,
      bufferedAmount: 0,
      send: () => {},
      close: (code?: number, reason?: string) => {
        eventsClosedWith = [code ?? 0, String(reason ?? "")];
        eventsSocket.readyState = 3;
        eventsSocket.emit("close");
      },
      terminate: () => {
        eventsSocket.readyState = 3;
        eventsSocket.emit("close");
      },
    });
    await appEvents(eventsSocket as never, {} as never, eventsCtx);
    endOneWatch!({ kind: "ended" });
    await waitState("appEvents closed on watch end", () => eventsClosedWith !== undefined);
    assert.equal(eventsClosedWith?.[0], 1011);
    assert.equal(stoppedCount, 3);
  });
});

it("delivers 5 MB and 8 MB frames followed by a small frame over loopback, and cuts off a phone that reads nothing", async () => {
  const host = createHost<PiRoamPrincipal>({ onError: () => {} });
  let serverSocket: WebSocketHandle | undefined;
  let onAccepted = () => {};
  const http = createHttp(host, { listen: { host: "127.0.0.1", port: 0 }, onError: () => {} }, context);
  const facet = defineFacet((_host, self) => {
    self.contribute(Http, {
      maxPayload: 16 * 1024 * 1024,
      sockets: {
        "/ws": {
          public: true,
          handler: (socket) => {
            serverSocket = socket;
            onAccepted();
          },
        },
      },
    });
  });
  await host.load([{ name: "chord.http", facet: http.facet }, { name: "test.loopback", facet }], context);
  const { port } = await http.listening(context);

  const openPair = async () => {
    serverSocket = undefined;
    const accepted = new Promise<void>((resolve) => {
      onAccepted = resolve;
    });
    const client = new WebSocket(`ws://127.0.0.1:${port}/ws`, { maxPayload: 16 * 1024 * 1024 });
    await Promise.all([
      new Promise<void>((resolve, reject) => {
        client.once("open", () => resolve());
        client.once("error", reject);
      }),
      accepted,
    ]);
    return { client, server: serverSocket! };
  };

  try {
    // 1. Healthy phone receives a 5 MB frame + small frame, then an 8 MB frame + small frame.
    const healthy = await openPair();
    const received: JsonRecord[] = [];
    const closed = new Promise<number>((resolve) => healthy.client.once("close", (code: number) => resolve(code)));
    let notify = () => {};
    healthy.client.on("message", (raw: unknown) => {
      received.push(JSON.parse(String(raw)) as JsonRecord);
      notify();
    });
    const waitFrames = async (count: number) => {
      for (const end = Date.now() + 10_000; received.length < count; ) {
        const remaining = end - Date.now();
        if (remaining <= 0) throw new Error(`Only received ${received.length}/${count} frames`);
        await Promise.race([
          new Promise<void>((resolve) => {
            notify = resolve;
          }),
          closed.then((code) => {
            throw new Error(`Healthy socket closed early (code ${code}) after ${received.length}/${count} frames`);
          }),
          new Promise<void>((resolve) => setTimeout(resolve, Math.min(remaining, 50))),
        ]);
      }
    };

    const fiveMb = "a".repeat(5 * 1024 * 1024);
    sendFrame(healthy.server, { type: "older", payload: fiveMb });
    sendFrame(healthy.server, { type: "command_result", tag: "after-5mb" });
    await waitFrames(2);
    assert.equal(String(received[0]?.payload ?? "").length, fiveMb.length);
    assert.equal(received[1]?.tag, "after-5mb");

    const eightMb = "b".repeat(8 * 1024 * 1024);
    sendFrame(healthy.server, { type: "older", payload: eightMb });
    sendFrame(healthy.server, { type: "command_result", tag: "after-8mb" });
    await waitFrames(4);
    assert.equal(String(received[2]?.payload ?? "").length, eightMb.length);
    assert.equal(received[3]?.tag, "after-8mb");
    assert.equal(healthy.server.readyState, healthy.server.OPEN);
    healthy.client.close();
    await closed;

    // 2. A phone that reads nothing is still cut off once unsent data beyond the largest frame passes 4 MB.
    const stalled = await openPair();
    stalled.client.on("error", () => {});
    stalled.server.on("error", () => {});
    stalled.client.pause();
    const serverClosed = new Promise<void>((resolve) => stalled.server.once("close", () => resolve()));
    const chunk = "x".repeat(256 * 1024);
    for (let i = 0; i < 64 && stalled.server.readyState === stalled.server.OPEN; i += 1) {
      sendFrame(stalled.server, { type: "chunk", i, payload: chunk });
    }
    assert.notEqual(stalled.server.readyState, stalled.server.OPEN, "stalled socket must be terminated");
    await Promise.race([
      serverClosed,
      new Promise<never>((_, reject) => setTimeout(() => reject(new Error("stalled server socket did not close")), 5_000)),
    ]);
    stalled.client.terminate();
  } finally {
    await http.close(context);
    await host.close(context);
  }
});

it("reads the session before sending stream_connected so a refusal in sessionNow sends no frame", async () => {
  const session = await pi.as(ann, (ctx) => createSession(ctx, PI_WORKSPACE, {}));
  await pi.as(ann, async (realCtx) => {
    const frames: JsonRecord[] = [];
    const socket = Object.assign(new EventEmitter(), {
      OPEN: 1,
      CLOSED: 3,
      readyState: 1,
      bufferedAmount: 0,
      send: (words: string) => void frames.push(JSON.parse(words) as JsonRecord),
      close: () => {
        socket.readyState = 3;
        socket.emit("close");
      },
      terminate: () => {
        socket.readyState = 3;
        socket.emit("close");
      },
    });
    const ctx = new Proxy(realCtx, {
      get(target, prop) {
        if (prop === "get") {
          return async (kind: { name?: string }, args: unknown, opts?: unknown) => {
            if (kind?.name === "pi.things.role-places") throw new Error("sessionNow refused");
            return target.get(kind as never, args as never, opts as never);
          };
        }
        const v = Reflect.get(target, prop, target);
        return typeof v === "function" ? v.bind(target) : v;
      },
    });
    await assert.rejects(sessionSocket(socket as never, { params: { session } } as never, ctx, "epoch", asServer), /sessionNow refused/);
    assert.deepEqual(frames, [], "stream_connected must not be sent before chat.session() succeeds");
    socket.readyState = 3;
    socket.emit("close");
  });
});

it("refreshes a chat's model list once providers finish loading and before set_model", async () => {
  const [global] = (await pi.as(ann, placesNow)).keys();
  const far = await testModelProvider(pi.server, { workspace: global as never, by: ann as never, name: "Acme", script: ["Far."] }, context);
  const near = await testModelProvider(pi.server, { workspace: global as never, by: ann as never, name: "Acme", script: ["Near."] }, context);
  const beta = await testModelProvider(pi.server, { workspace: global as never, by: ann as never, name: "Beta", script: ["Beta."] }, context);
  const gamma = await testModelProvider(pi.server, { workspace: global as never, by: ann as never, name: "Gamma", script: ["Gamma."] }, context);
  const session = await pi.as(ann, (ctx) => createSession(ctx, PI_WORKSPACE, {}));

  const rowFor = (provider: string, providerName: string, contextWindow: number) => ({
    provider,
    providerName,
    name: providerName,
    models: [{ model: "faux-1", name: "Faux 1", contextWindow, reasoning: false }],
  });
  let isComplete = false;
  const listeners = new Set<(call: { kind: "value"; value: boolean }) => void>();
  const complete = {
    get value() {
      return isComplete;
    },
    set(next: boolean) {
      isComplete = next;
      for (const listener of [...listeners]) listener({ kind: "value", value: next });
    },
    watch: async (watchCtx: Ctx) => {
      let end = (_: { kind: "stopped" | "aborted" }) => {};
      const closed = new Promise<{ kind: "stopped" | "aborted" }>((resolve) => {
        end = resolve;
      });
      let listener: ((call: { kind: "value"; value: boolean }) => void) | undefined;
      const onAbort = () => {
        if (listener) listeners.delete(listener);
        end({ kind: "aborted" });
      };
      if (watchCtx.abortSignal?.aborted) onAbort();
      else watchCtx.abortSignal?.addEventListener("abort", onAbort, { once: true });
      return {
        value: isComplete,
        start: (fn: (call: { kind: "value"; value: boolean }) => void) => {
          listener = fn;
          listeners.add(fn);
        },
        stop: async () => {
          if (listener) listeners.delete(listener);
          watchCtx.abortSignal?.removeEventListener("abort", onAbort);
          end({ kind: "stopped" });
          return { kind: "stopped" as const };
        },
        closed,
      };
    },
  };
  let rows = [rowFor(far, "Acme", 64_000)];
  let listCalls = 0;
  const fakeAsServer = (<T>(work: (root: Ctx) => Promise<T>) =>
    pi.server.host.root((realRoot) => {
      const wrapped = new Proxy(realRoot as Ctx, {
        get(target, prop) {
          if (prop === "get") {
            return async (kind: { name?: string }, args: unknown, opts?: unknown) => {
              if (kind?.name === "pi.providers.session-models") {
                return {
                  granted: new Set(["worker"]),
                  complete,
                  list: async () => {
                    listCalls += 1;
                    return rows;
                  },
                };
              }
              return target.get(kind as never, args as never, opts as never);
            };
          }
          const v = Reflect.get(target, prop, target);
          return typeof v === "function" ? v.bind(target) : v;
        },
      });
      return work(wrapped);
    }, context)) as never;

  await pi.as(ann, async (ctx) => {
    const frames: JsonRecord[] = [];
    const socket = Object.assign(new EventEmitter(), {
      OPEN: 1,
      CLOSED: 3,
      readyState: 1,
      bufferedAmount: 0,
      send: (words: string) => void frames.push(JSON.parse(words) as JsonRecord),
      close: () => {
        socket.readyState = 3;
        socket.emit("close");
      },
      terminate: () => {
        socket.readyState = 3;
        socket.emit("close");
      },
    });
    const next = async (is: (frame: JsonRecord) => unknown) => {
      for (const end = Date.now() + 10_000; ; ) {
        const found = frames.find(is);
        if (found) return found;
        if (Date.now() > end) throw new Error(`Never came: ${JSON.stringify(frames).slice(-1500)}`);
        await new Promise((resolve) => setTimeout(resolve, 20));
      }
    };
    let asked = 0;
    const ask = (frame: JsonRecord) => {
      const requestId = `m${(asked += 1)}`;
      socket.emit("message", JSON.stringify({ ...frame, requestId }));
      return next((each) => each.type === "command_result" && each.requestId === requestId);
    };

    try {
      await sessionSocket(socket as never, { params: { session } } as never, ctx, "epoch", fakeAsServer, 20);
      assert.equal(listCalls, 1, "opening a chat waits for the providers once");

      // Providers finish loading: nearer Acme login (last in Roam order) takes plain "acme", far becomes "acme-2", Beta appears.
      rows = [rowFor(far, "Acme", 64_000), rowFor(near, "Acme", 200_000), rowFor(beta, "Beta", 128_000)];
      complete.set(true);
      for (const end = Date.now() + 5_000; listCalls < 2; await new Promise((r) => setTimeout(r, 20))) {
        if (Date.now() > end) break;
      }
      assert.ok(listCalls >= 2, `expected model list to be re-read once complete turned true (listCalls=${listCalls})`);

      // Missing model from before completion is now accepted.
      const setBeta = await ask({ type: "set_model", model: "beta/faux-1" });
      assert.equal(setBeta.success, true, `expected beta/faux-1 to succeed: ${JSON.stringify(setBeta)}`);

      // Plain "acme/faux-1" must point to the nearer login (near), not the earlier-loaded far login.
      const setAcme = await ask({ type: "set_model", model: "acme/faux-1" });
      assert.equal(setAcme.success, true, `expected acme/faux-1 to succeed: ${JSON.stringify(setAcme)}`);
      const choice = await ctx.get(ConversationChoice, { session: session as never, conversation: "1" as never });
      assert.equal(choice.model.value?.provider, near, "plain provider id must select the nearer login");

      // A provider added after complete was already true is picked up before set_model.
      rows = [...rows, rowFor(gamma, "Gamma", 256_000)];
      const setGamma = await ask({ type: "set_model", model: "gamma/faux-1" });
      assert.equal(setGamma.success, true, `expected gamma/faux-1 to succeed after refresh before set_model: ${JSON.stringify(setGamma)}`);
    } finally {
      socket.readyState = 3;
      socket.emit("close");
    }
  });
});
