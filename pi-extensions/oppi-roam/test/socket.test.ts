import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { readFileSync } from "node:fs";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, createHost, type Ctx, defineFacet, idOf, PI_WORKSPACE, type PiRoamPrincipal, ThingsList, until, withAbortSignal, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { Machines } from "@earendil-works/pi-roam/v1/environments";
import { createHttp, Http, OneThing, ServerRuntime, WebSocket, type WebSocketHandle } from "@earendil-works/pi-roam/v1/server";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { AgentKind, ConversationChoice, SessionDefaultsKind, SessionMention, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { callAnswer, owner, type PagePerson, person, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import type { JsonRecord } from "../core/oppi.js";
import { consumeUploads, createUpload, mentionsOf, receiveUpload, restageUpload } from "../phone/files.ts";
import { placesNow } from "../phone/places.ts";
import { closeSocket } from "../phone/server.ts";
import { type AsServer, createSession, modelsIn, openSession } from "../phone/session.ts";
import { appEvents, sendFrame, SESSION_COMMANDS, sessionSocket } from "../phone/socket.ts";
import { ALLOWED, heldRun, LOCAL, NO_AGENTS, type Roam, roam } from "./roam.ts";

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
    await sessionSocket(socket as never, { params: { session } } as never, ctx, "epoch", asServer, LOCAL);
    await use({
      frames,
      until: next,
      ask: (frame) => {
        const requestId = `r${(asked += 1)}`;
        socket.emit("message", JSON.stringify({ sharing: ALLOWED, ...frame, requestId }));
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

it("reports the session's nearest default model on connect and asks about another before the first prompt goes there", async () => {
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
    const refusal = await chat.ask({ type: "prompt", message: "Hi", clientTurnId: "p-changed", sharing: { providers: [{ id: "faux" }] } });
    assert.deepEqual([refusal.success, (refusal.sharingRequired as JsonRecord).provider], [false, "faux-2"]);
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

    await appEvents(socket as never, {} as never, ctx, NO_AGENTS);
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
    await receiveUpload(fakeReq as never, port, ctx as Ctx, async () => true);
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
        await receiveUpload({ params: { session, attachment: id }, async *body() { yield new TextEncoder().encode("beans"); } } as never, port, ctx, async () => true);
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
    await sessionSocket(chat.socket as never, { params: { session } } as never, ctx, "epoch", asServer, LOCAL);
    const beforeChat = chat.frames.length;
    chat.socket.bufferedAmount = 4 * 1024 * 1024 + 1;
    chat.socket.emit("message", JSON.stringify({ type: "get_state", requestId: "st-1" }));
    await waitState("sessionSocket terminated", chat.terminated);
    assert.equal(chat.frames.length, beforeChat);

    // appEvents: once bufferedAmount exceeds 4 MB, the next event terminates instead of sending.
    const events = makeSocket();
    await appEvents(events.socket as never, {} as never, ctx, NO_AGENTS);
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
    await sessionSocket(chatSocket as never, { params: { session } } as never, chatCtx, "epoch", asServer, LOCAL);
    armed = true;
    chatSocket.emit("message", JSON.stringify({ type: "prompt", sharing: ALLOWED, message: "Hi", clientTurnId: "t-watch", requestId: "p1" }));
    await waitState("sessionSocket closed on watch error", () => closedWith !== undefined);
    assert.equal(refusedOnce, true);
    assert.equal(closedWith?.[0], 1011);

    // 2. appEvents: one of its watches ends unexpectedly -> socket closes with 1011 and other watches stop.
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
    await appEvents(eventsSocket as never, {} as never, eventsCtx, NO_AGENTS);
    endOneWatch!({ kind: "ended" });
    await waitState("appEvents closed on watch end", () => eventsClosedWith !== undefined);
    assert.equal(eventsClosedWith?.[0], 1011);
    assert.equal(stoppedCount, 4, "sessions, places, the Inbox and pins");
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
    await assert.rejects(sessionSocket(socket as never, { params: { session } } as never, ctx, "epoch", asServer, LOCAL), /sessionNow refused/);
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
                  definition: async ({ model }: { model: string }) => ({ id: model, provider: "faux", api: "openai-completions", baseUrl: "http://localhost:1" }),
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
      socket.emit("message", JSON.stringify({ sharing: ALLOWED, ...frame, requestId }));
      return next((each) => each.type === "command_result" && each.requestId === requestId);
    };

    try {
      await sessionSocket(socket as never, { params: { session } } as never, ctx, "epoch", fakeAsServer, LOCAL, 20);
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

// ── Message queue & Stop-returned tests ──

type QueueShape = { version: number; steering: JsonRecord[]; followUp: JsonRecord[] };
type ReturnedItem = { id: string; message: string; attachments?: JsonRecord[]; carried: boolean };

async function waitFor<T>(what: string, check: () => Promise<T | undefined> | T | undefined, ms = 15_000): Promise<T> {
  for (const end = Date.now() + ms; ; ) {
    const value = await check();
    if (value !== undefined) return value;
    if (Date.now() > end) throw new Error(`Timed out waiting for: ${what}`);
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
}

/**
 * Runs `use` with `who`'s phone socket open on `session`. `close()` ends the socket's Chord scope just as Roam's HTTP
 * server does, releasing held remote objects immediately.
 */
const chattingAs = async (
  who: PiRoamPrincipal,
  session: string,
  use: (chat: {
    frames: JsonRecord[];
    ask(frame: JsonRecord): Promise<JsonRecord>;
    sendRaw(frame: JsonRecord): string;
    until(is: (frame: JsonRecord) => unknown): Promise<JsonRecord>;
    queue(): Promise<QueueShape>;
    close(): Promise<void>;
  }) => Promise<void>,
  wrapCtx?: (ctx: Ctx) => Ctx,
  queueWaitMs?: number,
) => {
  const scope = new AbortController();
  const frames: JsonRecord[] = [];
  const socket = Object.assign(new EventEmitter(), {
    OPEN: 1,
    readyState: 1,
    bufferedAmount: 0,
    send: (words: string) => void frames.push(JSON.parse(words) as JsonRecord),
  });
  let opened = () => {};
  let failedOpen = (_: unknown) => {};
  const ready = new Promise<void>((resolve, reject) => {
    opened = resolve;
    failedOpen = reject;
  });
  const running = pi.server.host
    .root(
      async (rawCtx) => {
        const ctx = wrapCtx ? wrapCtx(rawCtx as Ctx) : (rawCtx as Ctx);
        try {
          await (sessionSocket as (s: unknown, r: unknown, c: Ctx, e: string, a: AsServer, l: typeof LOCAL, m?: number, q?: number) => Promise<void>)(
            socket,
            { params: { session } },
            ctx,
            "epoch",
            asServer,
            LOCAL,
            undefined,
            queueWaitMs,
          );
          opened();
        } catch (error) {
          failedOpen(error);
          return;
        }
        await new Promise<void>((resolve) => {
          if (scope.signal.aborted) resolve();
          else scope.signal.addEventListener("abort", () => resolve(), { once: true });
        });
      },
      withAbortSignal(scope.signal, context),
      { principal: who },
    )
    .catch(() => {});
  await ready;
  const next = async (is: (frame: JsonRecord) => unknown) => {
    for (const end = Date.now() + 20_000; ; ) {
      const found = frames.find(is);
      if (found) return found;
      if (Date.now() > end) throw new Error(`Never came: ${JSON.stringify(frames).slice(-1500)}`);
      await new Promise((resolve) => setTimeout(resolve, 20));
    }
  };
  let asked = 0;
  const sendRaw = (frame: JsonRecord) => {
    const requestId = `q${(asked += 1)}`;
    socket.emit("message", JSON.stringify({ sharing: ALLOWED, ...frame, requestId }));
    return requestId;
  };
  const ask = (frame: JsonRecord) => {
    const requestId = sendRaw(frame);
    return next((each) => each.type === "command_result" && each.requestId === requestId);
  };
  const close = async () => {
    if (socket.readyState !== 3) {
      socket.readyState = 3;
      socket.emit("close");
    }
    if (!scope.signal.aborted) scope.abort();
    await running;
  };
  try {
    await use({
      frames,
      ask,
      sendRaw,
      until: next,
      queue: async () => {
        const before = frames.length;
        const res = await ask({ type: "get_queue" });
        assert.equal(res.success, true, `get_queue failed: ${JSON.stringify(res)}`);
        const qs = frames.slice(before).find((f) => f.type === "queue_state");
        return (qs?.queue ?? res.data) as QueueShape;
      },
      close,
    });
  } finally {
    await close();
  }
};

/** Uploads a file to `session` as `who` and returns its `ChatAttachmentRef`. */
async function uploadFile(who: PagePerson, session: string, name: string, mimeType: string, bytes: Uint8Array): Promise<JsonRecord> {
  const port = (await pi.server.host.registry(ServerRuntime, context)).value.listening()!.port;
  const { signIn } = await pi.server.host.root(
    async (ctx) =>
      (await ctx.get(SignIns, {})).issue(
        { person: who.person, name: who.name, provider: "test", subject: `u-${Date.now()}-${Math.random()}`, label: "Phone", kind: "device" },
        ctx,
      ),
    context,
  );
  return pi.as({ ...who, signIn }, async (ctx) => {
    const created = await createUpload(session, { name, mimeType, sizeBytes: bytes.byteLength }, ctx as Ctx);
    const id = String(created.uploadId);
    const landed = await receiveUpload(
      {
        params: { session, attachment: id },
        async *body() {
          yield bytes;
        },
      } as never,
      port,
      ctx as Ctx,
      async () => true,
    );
    return landed.attachment as JsonRecord;
  });
}

/** Reads `who`'s current `AgentConversation.returned` list on `session` without taking any item. */
async function peekReturned(who: PiRoamPrincipal, session: string) {
  return pi.as(who, async (ctx) => {
    const { feed } = await openSession(ctx as Ctx, session);
    const watch = await withTicks(feed, "send")!.returned.watch(ctx as Ctx);
    try {
      return watch.value;
    } finally {
      await watch.stop();
    }
  });
}

/** Waits until the session's live run is busy (`pi.live.run` set). */
async function waitBusy(who: PiRoamPrincipal, session: string) {
  await waitFor("session busy", () =>
    pi.as(who, async (ctx) => {
      const { feed } = await openSession(ctx as Ctx, session);
      const view = (await withTicks(feed, "read")!.view.watch(ctx as Ctx));
      try {
        const docs = (view.value as { docs?: Record<string, JsonRecord> } | null)?.docs;
        return docs?.["pi.live"]?.run !== undefined ? true : undefined;
      } finally {
        await view.stop();
      }
    }),
  );
}

it("advertises get_returned, take_returned, and remove_queued_message (not take_queue), and cancels/re-sends a queued message with attachment", async () => {
  const advertised = SESSION_COMMANDS as readonly string[];
  assert.ok(advertised.includes("remove_queued_message"), "SESSION_COMMANDS must advertise remove_queued_message");
  assert.ok(advertised.includes("get_returned"), "SESSION_COMMANDS must advertise get_returned");
  assert.ok(advertised.includes("take_returned"), "SESSION_COMMANDS must advertise take_returned");
  assert.ok(!advertised.includes("take_queue"), "SESSION_COMMANDS must NOT advertise take_queue");

  const held = heldRun();
  const project = (
    await pi.at(ann, PI_WORKSPACE, (h, ctx) => h.makeWorkspace({ kind: Project.name, name: "QueueBay", input: { folder: pi.server.home } }, ctx))
  ).workspace;
  const provider = await testModelProvider(pi.server, { workspace: project as never, by: ann as never, script: [held.call, "Done.", "After."] }, context);
  const session = await pi.as(ann, (ctx) => createSession(ctx, project, { model: { provider, model: "faux-1", thinking: "off" } }));

  try {
    await chattingAs(ann, session, async (chat) => {
      await chat.ask({ type: "attach" });
      assert.equal((await chat.ask({ type: "take_queue" })).success, false, "take_queue must be unsupported");

      assert.equal((await chat.ask({ type: "prompt", message: "Start work", clientTurnId: "q-start" })).success, true);
      await waitBusy(ann, session);

      // Queue two messages: the second carries an uploaded file.
      const noteRef = await uploadFile(ann, session, "plan.txt", "text/plain", new TextEncoder().encode("step 1"));
      assert.equal((await chat.ask({ type: "follow_up", message: "First waiting", clientTurnId: "q-1" })).success, true);
      assert.equal(
        (await chat.ask({ type: "follow_up", message: "Second with file", attachments: [noteRef], clientTurnId: "q-2" })).success,
        true,
      );

      const two = await waitFor("two queued items", async () => {
        const q = await chat.queue();
        return q.followUp.length === 2 ? q : undefined;
      });
      assert.deepEqual(
        two.followUp.map((each) => each.message),
        ["First waiting", "Second with file"],
      );
      const queuedAtt1 = (two.followUp[1]?.attachments as JsonRecord[] | undefined)?.[0];
      assert.equal(queuedAtt1?.name, "plan.txt");
      // Calling get_queue again returns the exact same restaged attachment id (does not pile up).
      const twoAgain = await chat.queue();
      assert.equal((twoAgain.followUp[1]?.attachments as JsonRecord[] | undefined)?.[0]?.id, queuedAtt1?.id);

      // Cancel the first waiting message via remove_queued_message.
      const removed = await chat.ask({ type: "remove_queued_message", itemId: two.followUp[0]!.id });
      assert.equal(removed.success, true, `remove_queued_message failed: ${JSON.stringify(removed)}`);
      const afterRemove = await waitFor("one remaining queued item", async () => {
        const q = await chat.queue();
        return q.followUp.length === 1 ? q : undefined;
      });
      assert.deepEqual(
        afterRemove.followUp.map((each) => each.message),
        ["Second with file"],
      );

      // Edit flow: remove the queued message with attachment and re-send using its restaged attachment ref.
      assert.equal((await chat.ask({ type: "remove_queued_message", itemId: afterRemove.followUp[0]!.id })).success, true);
      const resend = await chat.ask({ type: "follow_up", message: "Edited second", attachments: [queuedAtt1], clientTurnId: "q-resend" });
      assert.equal(resend.success, true, `re-sending restaged attachment failed: ${JSON.stringify(resend)}`);
      await chat.ask({ type: "stop" });
    });
  } finally {
    held.release();
  }
});

it("lists returned messages idempotently with get_returned, ticks each off with take_returned, and preserves every message across closes", async () => {
  const held1 = heldRun();
  const held2 = heldRun();
  const held3 = heldRun();
  const held4 = heldRun();
  const project = (
    await pi.at(ann, PI_WORKSPACE, (h, ctx) => h.makeWorkspace({ kind: Project.name, name: "StopBay", input: { folder: pi.server.home } }, ctx))
  ).workspace;
  const provider = await testModelProvider(
    pi.server,
    { workspace: project as never, by: ann as never, script: [held1.call, held2.call, held3.call, held4.call] },
    context,
  );
  const session = await pi.as(ann, (ctx) => createSession(ctx, project, { model: { provider, model: "faux-1", thinking: "off" } }));

  try {
    // 1. Stop -> get_returned twice gives same items + same attachment id -> take_returned ticks each off once (asking twice returns false).
    await chattingAs(ann, session, async (chat) => {
      await chat.ask({ type: "attach" });
      assert.equal((await chat.ask({ type: "prompt", message: "Run 1", clientTurnId: "s-1" })).success, true);
      await waitBusy(ann, session);

      const fileRef = await uploadFile(ann, session, "spec.txt", "text/plain", new TextEncoder().encode("specs"));
      assert.equal((await chat.ask({ type: "follow_up", message: "Wait one", attachments: [fileRef], clientTurnId: "s-q1" })).success, true);
      assert.equal((await chat.ask({ type: "follow_up", message: "Wait two", clientTurnId: "s-q2" })).success, true);
      await waitFor("two queued before phone stop", async () => {
        const q = await chat.queue();
        return q.followUp.length === 2 ? q : undefined;
      });

      assert.equal((await chat.ask({ type: "stop" })).success, true);
      const list1 = await chat.ask({ type: "get_returned" });
      assert.equal(list1.success, true, `get_returned failed: ${JSON.stringify(list1)}`);
      const items1 = (list1.data as { items: ReturnedItem[] }).items;
      assert.deepEqual(
        items1.map((each) => ({ message: each.message, carried: each.carried })),
        [
          { message: "Wait one", carried: true },
          { message: "Wait two", carried: true },
        ],
      );
      const att1 = items1[0]?.attachments?.[0];
      assert.equal(att1?.name, "spec.txt");

      // Listing again takes nothing and reuses the exact same attachment id (does not pile up).
      const list2 = await chat.ask({ type: "get_returned" });
      assert.equal(list2.success, true);
      const items2 = (list2.data as { items: ReturnedItem[] }).items;
      assert.equal(items2.length, 2);
      assert.equal(items2[0]?.attachments?.[0]?.id, att1?.id);

      // Tick off each item with take_returned; asking twice is harmless (returns false).
      const t1 = await chat.ask({ type: "take_returned", itemId: items1[0]!.id });
      assert.deepEqual([t1.success, (t1.data as { taken: boolean }).taken], [true, true]);
      const t1Again = await chat.ask({ type: "take_returned", itemId: items1[0]!.id });
      assert.deepEqual([t1Again.success, (t1Again.data as { taken: boolean }).taken], [true, false]);
      const t2 = await chat.ask({ type: "take_returned", itemId: items1[1]!.id });
      assert.deepEqual([t2.success, (t2.data as { taken: boolean }).taken], [true, true]);
      assert.deepEqual(await peekReturned(ann, session), []);

      // Restored attachment ref works on re-send.
      assert.equal((await chat.ask({ type: "prompt", message: "Resend spec", attachments: [att1], clientTurnId: "s-re" })).success, true);
      await waitBusy(ann, session);
      assert.equal((await chat.ask({ type: "stop" })).success, true);
    });

    // 2. Socket closed after get_returned (before draft stored): nothing taken, messages stay in Roam for next connect.
    await chattingAs(ann, session, async (chat) => {
      await chat.ask({ type: "attach" });
      assert.equal((await chat.ask({ type: "prompt", message: "Run 2", clientTurnId: "s-2" })).success, true);
      await waitBusy(ann, session);
      assert.equal((await chat.ask({ type: "follow_up", message: "Drop one", clientTurnId: "s-d1" })).success, true);
      assert.equal((await chat.ask({ type: "follow_up", message: "Drop two", clientTurnId: "s-d2" })).success, true);
      await waitFor("two queued before drop after get_returned", async () => {
        const q = await chat.queue();
        return q.followUp.length === 2 ? q : undefined;
      });
      assert.equal((await chat.ask({ type: "stop" })).success, true);
      const listed = await chat.ask({ type: "get_returned" });
      assert.equal((listed.data as { items: ReturnedItem[] }).items.length, 2);
      // Close socket (ending its Chord scope) right after get_returned!
      await chat.close();
    });
    assert.deepEqual((await peekReturned(ann, session)).map((r) => r.said), ["Drop one", "Drop two"]);

    // 3. Reconnect, store draft, close BEFORE any take_returned, reconnect, close BETWEEN two take_returned calls:
    // every message ends in composer or Roam, none in neither, none twice in composer.
    const composerDraft: string[] = [];
    const seenDraftIds = new Set<string>();
    let pendingTakeIds: string[] = [];

    await chattingAs(ann, session, async (chat) => {
      const listed = await chat.ask({ type: "get_returned" });
      const items = (listed.data as { items: ReturnedItem[] }).items;
      for (const item of items) {
        if (!seenDraftIds.has(item.id)) {
          seenDraftIds.add(item.id);
          composerDraft.push(item.message);
          pendingTakeIds.push(item.id);
        }
      }
      // Close socket right after draft is stored, before any take_returned!
      await chat.close();
    });
    // Both in composer AND still in Roam (none lost).
    assert.deepEqual(composerDraft, ["Drop one", "Drop two"]);
    assert.equal((await peekReturned(ann, session)).length, 2);

    // Reconnect: tick off first, then close socket BEFORE ticking off second!
    await chattingAs(ann, session, async (chat) => {
      const firstId = pendingTakeIds[0]!;
      const t = await chat.ask({ type: "take_returned", itemId: firstId });
      assert.deepEqual([t.success, (t.data as { taken: boolean }).taken], [true, true]);
      pendingTakeIds = pendingTakeIds.slice(1);
      await chat.close();
    });
    assert.deepEqual((await peekReturned(ann, session)).map((r) => r.said), ["Drop two"]);

    // Final reconnect: tick off the remaining id; draft still has each message once, Roam now has none.
    await chattingAs(ann, session, async (chat) => {
      for (const id of [...pendingTakeIds]) {
        const t = await chat.ask({ type: "take_returned", itemId: id });
        assert.deepEqual([t.success, (t.data as { taken: boolean }).taken], [true, true]);
        pendingTakeIds = pendingTakeIds.filter((each) => each !== id);
      }
    });
    assert.deepEqual(composerDraft, ["Drop one", "Drop two"]);
    assert.deepEqual(pendingTakeIds, []);
    assert.deepEqual(await peekReturned(ann, session), []);

    // 4. Desktop takes first: phone's take_returned gets { taken: false } (never in both places).
    await chattingAs(ann, session, async (chat) => {
      await chat.ask({ type: "attach" });
      assert.equal((await chat.ask({ type: "prompt", message: "Run 4", clientTurnId: "s-4" })).success, true);
      await waitBusy(ann, session);
      assert.equal((await chat.ask({ type: "follow_up", message: "Desktop wins", clientTurnId: "s-dw" })).success, true);
      await waitFor("queued before desktop race", async () => {
        const q = await chat.queue();
        return q.followUp.length === 1 ? q : undefined;
      });
      assert.equal((await chat.ask({ type: "stop" })).success, true);
      const listed = await chat.ask({ type: "get_returned" });
      const itemId = (listed.data as { items: ReturnedItem[] }).items[0]!.id;

      // Desktop wins Roam's take() before the phone calls take_returned.
      const desktopWon = await pi.as(ann, async (ctx) => {
        const { feed } = await openSession(ctx as Ctx, session);
        return withTicks(feed, "send")!.take({ item: Number(itemId) }, ctx as Ctx);
      });
      assert.equal(desktopWon, true);

      const phoneTake = await chat.ask({ type: "take_returned", itemId });
      assert.deepEqual([phoneTake.success, (phoneTake.data as { taken: boolean }).taken], [true, false]);
    });
  } finally {
    held1.release();
    held2.release();
    held3.release();
    held4.release();
  }
});

it("clears the phone queue on a desktop Stop without stealing returned messages from the desktop composer", async () => {
  const held = heldRun();
  const project = (
    await pi.at(ann, PI_WORKSPACE, (h, ctx) => h.makeWorkspace({ kind: Project.name, name: "DesktopStopBay", input: { folder: pi.server.home } }, ctx))
  ).workspace;
  const provider = await testModelProvider(pi.server, { workspace: project as never, by: ann as never, script: [held.call] }, context);
  const session = await pi.as(ann, (ctx) => createSession(ctx, project, { model: { provider, model: "faux-1", thinking: "off" } }));

  try {
    await chattingAs(ann, session, async (chat) => {
      await chat.ask({ type: "attach" });
      assert.equal((await chat.ask({ type: "prompt", message: "Run desk 1", clientTurnId: "d-1" })).success, true);
      await waitBusy(ann, session);
      assert.equal((await chat.ask({ type: "follow_up", message: "Desk waits", clientTurnId: "d-q1" })).success, true);
      await waitFor("queued before desktop stop", async () => {
        const q = await chat.queue();
        return q.followUp.length === 1 ? q : undefined;
      });

      // Stop pressed on desktop (direct AgentConversation.abort).
      await pi.as(ann, async (ctx) => {
        const { feed } = await openSession(ctx as Ctx, session);
        await withTicks(feed, "stop")!.abort(ctx as Ctx);
      });

      // Phone sees queue cleared.
      await waitFor("phone queue cleared after desktop stop", async () => {
        const q = await chat.queue();
        return q.steering.length === 0 && q.followUp.length === 0 ? q : undefined;
      });

      // Phone did NOT steal it: desktop can still take it from returned.
      const rows = await peekReturned(ann, session);
      assert.deepEqual(
        rows.map((r) => r.said),
        ["Desk waits"],
      );
      const desktopTook = await pi.as(ann, async (ctx) => {
        const { feed } = await openSession(ctx as Ctx, session);
        return withTicks(feed, "send")!.take({ item: rows[0]!.item }, ctx as Ctx);
      });
      assert.equal(desktopTook, true);
    });
  } finally {
    held.release();
  }
});

it("reports already sent when remove_queued_message races with the run taking the message", async () => {
  const held = heldRun();
  const project = (
    await pi.at(ann, PI_WORKSPACE, (h, ctx) => h.makeWorkspace({ kind: Project.name, name: "GoneBay", input: { folder: pi.server.home } }, ctx))
  ).workspace;
  const provider = await testModelProvider(
    pi.server,
    { workspace: project as never, by: ann as never, script: [held.call, "First done.", "Queued answered."] },
    context,
  );
  const session = await pi.as(ann, (ctx) => createSession(ctx, project, { model: { provider, model: "faux-1", thinking: "off" } }));

  try {
    await chattingAs(ann, session, async (chat) => {
      await chat.ask({ type: "attach" });
      assert.equal((await chat.ask({ type: "prompt", message: "Start 1", clientTurnId: "g-1" })).success, true);
      await waitBusy(ann, session);
      assert.equal((await chat.ask({ type: "follow_up", message: "Taken by run", clientTurnId: "g-q1" })).success, true);
      const q = await waitFor("queued item before release", async () => {
        const cur = await chat.queue();
        return cur.followUp.length === 1 ? cur : undefined;
      });
      const staleId = q.followUp[0]!.id;

      // Release the run and wait until the queued message is taken and answered.
      held.release();
      await waitFor("queued item drained by run", async () => {
        const cur = await chat.queue();
        return cur.followUp.length === 0 ? cur : undefined;
      });

      const res = await chat.ask({ type: "remove_queued_message", itemId: staleId });
      assert.equal(res.success, false, "gone item must fail remove_queued_message");
      assert.match(String(res.error), /already sent/i);
    });
  } finally {
    held.release();
  }
});

it("offers and withdraws only the caller's own queued messages, leaves others' untouched, and refuses a person without send", async () => {
  const held = heldRun();
  const project = (
    await pi.at(ann, PI_WORKSPACE, (h, ctx) => h.makeWorkspace({ kind: Project.name, name: "SharedQueue", input: { folder: pi.server.home } }, ctx))
  ).workspace;
  const eve = await person(pi.server, { name: "Eve", in: [project as never], role: "participant" }, context);
  const sam = await person(pi.server, { name: "Sam", in: [project as never], role: "viewer" }, context);
  const provider = await testModelProvider(pi.server, { workspace: project as never, by: ann as never, script: [held.call, "Done."] }, context);
  const session = await pi.as(ann, (ctx) => createSession(ctx, project, { model: { provider, model: "faux-1", thinking: "off" } }));

  try {
    await chattingAs(ann, session, async (annChat) => {
      await annChat.ask({ type: "attach" });
      assert.equal((await annChat.ask({ type: "prompt", message: "Start shared", clientTurnId: "sh-1" })).success, true);
      await waitBusy(ann, session);

      // Both Ann and Eve queue messages.
      assert.equal((await annChat.ask({ type: "follow_up", message: "Ann waiting", clientTurnId: "sh-ann" })).success, true);
      let eveItemId = "";
      await chattingAs(eve, session, async (eveChat) => {
        await eveChat.ask({ type: "attach" });
        assert.equal((await eveChat.ask({ type: "follow_up", message: "Eve waiting", clientTurnId: "sh-eve" })).success, true);

        const eveQ = await waitFor("Eve sees only Eve's queued message", async () => {
          const q = await eveChat.queue();
          return q.followUp.length > 0 ? q : undefined;
        });
        assert.deepEqual(
          eveQ.followUp.map((each) => each.message),
          ["Eve waiting"],
        );
        eveItemId = String(eveQ.followUp[0]!.id);

        // Ann sees ONLY Ann's message, never Eve's.
        const annQ = await waitFor("Ann sees only Ann's queued message", async () => {
          const q = await annChat.queue();
          return q.followUp.length > 0 ? q : undefined;
        });
        assert.deepEqual(
          annQ.followUp.map((each) => each.message),
          ["Ann waiting"],
        );

        // Ann cannot cancel Eve's queued message.
        const steal = await annChat.ask({ type: "remove_queued_message", itemId: eveItemId });
        assert.equal(steal.success, false, "Ann must not cancel Eve's queued message");

        // Ann withdraws ONLY Ann's own message; Eve's stays in Eve's queue.
        const annRemoved = await annChat.ask({ type: "remove_queued_message", itemId: annQ.followUp[0]!.id });
        assert.equal(annRemoved.success, true);
        assert.deepEqual(
          (await eveChat.queue()).followUp.map((each) => each.message),
          ["Eve waiting"],
        );

        // Sam (viewer, no send right) sees NO queued messages and is refused on all queue commands.
        await chattingAs(sam, session, async (samChat) => {
          await samChat.ask({ type: "attach" });
          const samQ = await samChat.queue();
          assert.deepEqual(samQ.steering, []);
          assert.deepEqual(samQ.followUp, []);
          for (const cmd of [
            { type: "remove_queued_message", itemId: eveItemId },
            { type: "get_returned" },
            { type: "take_returned", itemId: eveItemId },
          ]) {
            const refused = await samChat.ask(cmd);
            assert.equal(refused.success, false, `viewer must be refused ${cmd.type}`);
            assert.match(String(refused.error), /role/i);
          }
        });

        // Eve's message is still queued and untouched.
        assert.deepEqual(
          (await eveChat.queue()).followUp.map((each) => each.message),
          ["Eve waiting"],
        );
      });

      await annChat.ask({ type: "stop" });
      // After Stop, Ann's get_returned must NOT include Eve's returned message.
      const annReturned = await annChat.ask({ type: "get_returned" });
      assert.equal(annReturned.success, true);
      assert.deepEqual((annReturned.data as { items: ReturnedItem[] }).items, []);
    });
  } finally {
    held.release();
  }
});

it("projects a message sent with a non-image attachment once with an Attached files block so the phone matches its pending row", async () => {
  const project = (
    await pi.at(ann, PI_WORKSPACE, (h, ctx) => h.makeWorkspace({ kind: Project.name, name: "AttachBay", input: { folder: pi.server.home } }, ctx))
  ).workspace;
  const provider = await testModelProvider(pi.server, { workspace: project as never, by: ann as never, script: ["Read it."] }, context);
  const session = await pi.as(ann, (ctx) => createSession(ctx, project, { model: { provider, model: "faux-1", thinking: "off" } }));

  await chattingAs(ann, session, async (chat) => {
    await chat.ask({ type: "attach" });
    const fileRef = await uploadFile(ann, session, "notes.txt", "text/plain", new TextEncoder().encode("hello file"));
    assert.equal(
      (await chat.ask({ type: "prompt", message: "Review this", attachments: [fileRef], clientTurnId: "att-1" })).success,
      true,
    );
    await chat.until(answered);
    const userEntries = chat.frames
      .flatMap((f) => (f.entries as { id: number; kind: string; model?: { content: { type: string; text?: string }[] }[] }[] | undefined) ?? [])
      .filter((e) => e.kind === "pi.user");
    assert.equal(userEntries.length, 1, "must emit exactly one committed user entry");
    const text = userEntries[0]?.model?.[0]?.content?.[0]?.text;
    assert.equal(text, "Review this\n\nAttached files:\n- notes.txt: notes.txt");
  });
});

it("does not block remove_queued_message behind a slow compact and refuses remove_queued_message if it waited too long", async () => {
  const held = heldRun();
  const project = (
    await pi.at(ann, PI_WORKSPACE, (h, ctx) => h.makeWorkspace({ kind: Project.name, name: "LateQueueBay", input: { folder: pi.server.home } }, ctx))
  ).workspace;
  const provider = await testModelProvider(pi.server, { workspace: project as never, by: ann as never, script: [held.call] }, context);
  const session = await pi.as(ann, (ctx) => createSession(ctx, project, { model: { provider, model: "faux-1", thinking: "off" } }));

  let releaseCompact = () => {};
  let compactStarted = false;
  let releaseBlocker = () => {};
  let blockNextState = false;
  let stateBlocked = false;

  try {
    await chattingAs(
      ann,
      session,
      async (chat) => {
        await chat.ask({ type: "attach" });
        assert.equal((await chat.ask({ type: "prompt", message: "Start slow", clientTurnId: "lq-0" })).success, true);
        await waitBusy(ann, session);
        assert.equal((await chat.ask({ type: "follow_up", message: "Keep me", clientTurnId: "lq-1" })).success, true);
        const queued = await waitFor("queued before compact", async () => {
          const q = await chat.queue();
          return q.followUp.length === 1 ? q : undefined;
        });

        // 1. A slow compact must NOT block remove_queued_message.
        const compactId = chat.sendRaw({ type: "compact" });
        await waitFor("compact started", () => (compactStarted ? true : undefined));
        const removed = await chat.ask({ type: "remove_queued_message", itemId: queued.followUp[0]!.id });
        assert.equal(removed.success, true, `remove_queued_message should not wait behind compact: ${JSON.stringify(removed)}`);
        releaseCompact();
        await chat.until((f) => f.type === "command_result" && f.requestId === compactId);

        // 2. A remove_queued_message waiting behind a slow serialized command past the wait limit is refused without withdrawing.
        assert.equal((await chat.ask({ type: "follow_up", message: "Do not drop", clientTurnId: "lq-2" })).success, true);
        const q2 = await waitFor("second queued before stale check", async () => {
          const q = await chat.queue();
          return q.followUp.length === 1 ? q : undefined;
        });

        blockNextState = true;
        const blockerId = chat.sendRaw({ type: "get_state" });
        await waitFor("blocker entered", () => (stateBlocked ? true : undefined));
        const lateRemove = chat.sendRaw({ type: "remove_queued_message", itemId: q2.followUp[0]!.id });
        // Hold past queueWaitMs (80ms in this test) before letting the serialized line move on.
        await new Promise((r) => setTimeout(r, 120));
        releaseBlocker();
        await chat.until((f) => f.type === "command_result" && f.requestId === blockerId);

        const result = await chat.until((f) => f.type === "command_result" && f.requestId === lateRemove);
        assert.equal(result.success, false, `late remove_queued_message must be refused: ${JSON.stringify(result)}`);

        // The queued message is still safely in the queue!
        const stillThere = await chat.queue();
        assert.deepEqual(stillThere.followUp.map((each) => each.message), ["Do not drop"]);
        await chat.ask({ type: "stop" });
      },
      (realCtx) =>
        new Proxy(realCtx, {
          get(target, prop) {
            if (prop === "get") {
              return async (kind: { name?: string }, args: unknown, opts?: unknown) => {
                if (blockNextState && kind?.name === "pi.things.role-places") {
                  blockNextState = false;
                  stateBlocked = true;
                  await new Promise<void>((resolve) => {
                    releaseBlocker = resolve;
                  });
                }
                const res = (await target.get(kind as never, args as never, opts as never)) as Record<string, unknown>;
                if (kind?.name === "pi.sessions.agent-conversation" && res && typeof res === "object") {
                  return new Proxy(res, {
                    get(rTarget, rProp) {
                      if (rProp === "compact") {
                        return async () => {
                          compactStarted = true;
                          await new Promise<void>((resolve) => {
                            releaseCompact = resolve;
                          });
                          return null;
                        };
                      }
                      const v = Reflect.get(rTarget, rProp, rTarget);
                      return typeof v === "function" ? v.bind(rTarget) : v;
                    },
                  });
                }
                return res;
              };
            }
            const v = Reflect.get(target, prop, target);
            return typeof v === "function" ? v.bind(target) : v;
          },
        }),
      80,
    );
  } finally {
    releaseCompact();
    releaseBlocker();
    held.release();
  }
});

it("marks returned messages holding desktop mentions as carried: false with uncut text while carrying phone-safe ones", async () => {
  const held = heldRun();
  const project = (
    await pi.at(ann, PI_WORKSPACE, (h, ctx) => h.makeWorkspace({ kind: Project.name, name: "MentionsBay", input: { folder: pi.server.home } }, ctx))
  ).workspace;
  const provider = await testModelProvider(pi.server, { workspace: project as never, by: ann as never, script: [held.call] }, context);
  const session = await pi.as(ann, (ctx) => createSession(ctx, project, { model: { provider, model: "faux-1", thinking: "off" } }));

  try {
    await chattingAs(ann, session, async (chat) => {
      await chat.ask({ type: "attach" });
      assert.equal((await chat.ask({ type: "prompt", message: "Run mentions", clientTurnId: "m-0" })).success, true);
      await waitBusy(ann, session);

      // Desktop queues a message with a session mention AND one with an inline file mention; phone queues a plain message with an attachment.
      const fileRef = await uploadFile(ann, session, "a.txt", "text/plain", new TextEncoder().encode("abc"));
      await pi.as(ann, async (ctx) => {
        const { feed } = await openSession(ctx as Ctx, session);
        const send = withTicks(feed, "send")!;
        await send.submit(
          {
            parts: ["As in ", { kind: "mention", type: SessionMention.name, subject: { session }, label: "Fix login" }],
            whenBusy: "followUp",
            requestId: "desk-session-mention",
          },
          ctx as Ctx,
        );
        await send.submit(
          {
            parts: ["See ", { kind: "mention", type: "pi.files.file" as never, subject: { machine: "m", path: "/a.txt" }, label: "a.txt" }, " please"],
            whenBusy: "followUp",
            requestId: "desk-inline-file",
          },
          ctx as Ctx,
        );
      });
      assert.equal(
        (await chat.ask({ type: "follow_up", message: "Plain phone", attachments: [fileRef], clientTurnId: "m-phone" })).success,
        true,
      );

      const queuedAll = await waitFor("all three queued", async () => {
        const q = await chat.queue();
        return q.followUp.length === 3 ? q : undefined;
      });
      // Queue projection also marks desktop-mention items as carried: false with full uncut text and no attachments
      // so the phone offers only Remove (never Edit) on them.
      assert.deepEqual(
        queuedAll.followUp.map((each) => ({
          message: each.message,
          carried: each.carried,
          hasAttachments: Boolean((each.attachments as unknown[] | undefined)?.length),
        })),
        [
          { message: "As in @Fix login", carried: false, hasAttachments: false },
          { message: "See @a.txt please", carried: false, hasAttachments: false },
          { message: "Plain phone", carried: undefined, hasAttachments: true },
        ],
      );

      // Stop moves all three to Roam's returned; get_returned reports carried: false with full uncut text for mentions,
      // and carried: true with restaged attachment for the phone-safe message.
      assert.equal((await chat.ask({ type: "stop" })).success, true);
      const listed = await chat.ask({ type: "get_returned" });
      assert.equal(listed.success, true, `get_returned failed: ${JSON.stringify(listed)}`);
      const items = (listed.data as { items: ReturnedItem[] }).items;
      assert.equal(items.length, 3);
      assert.deepEqual(
        items.map((each) => ({ message: each.message, carried: each.carried, hasAttachments: Boolean(each.attachments?.length) })),
        [
          { message: "As in @Fix login", carried: false, hasAttachments: false },
          { message: "See @a.txt please", carried: false, hasAttachments: false },
          { message: "Plain phone", carried: true, hasAttachments: true },
        ],
      );

      // Taking only the carried item leaves the two desktop-mention items in Roam's returned.
      const carriedItem = items.find((each) => each.carried)!;
      const took = await chat.ask({ type: "take_returned", itemId: carriedItem.id });
      assert.deepEqual([took.success, (took.data as { taken: boolean }).taken], [true, true]);

      const stillReturned = await peekReturned(ann, session);
      assert.equal(stillReturned.length, 2, "desktop-mention messages must remain in Roam's returned");
    });
  } finally {
    held.release();
  }
});

it("tells the phone a restored attachment is no longer available once expired or cleared", async () => {
  const project = (
    await pi.at(ann, PI_WORKSPACE, (h, ctx) => h.makeWorkspace({ kind: Project.name, name: "ExpiredAttBay", input: { folder: pi.server.home } }, ctx))
  ).workspace;
  const provider = await testModelProvider(pi.server, { workspace: project as never, by: ann as never, script: ["Hi."] }, context);
  const session = await pi.as(ann, (ctx) => createSession(ctx, project, { model: { provider, model: "faux-1", thinking: "off" } }));

  const ref = restageUpload(session, "old.txt", { machine: "m1", path: "/u/old.txt" }, "text/plain");
  // While live, the restaged attachment keeps the exact machine it lives on.
  assert.deepEqual(
    mentionsOf(session, [{ id: String(ref.id), name: "old.txt" }]).map((each) => each.subject),
    [{ machine: "m1", path: "/u/old.txt" }],
  );
  // Simulate plugin reload / expiry removing the restaged upload from memory.
  consumeUploads([{ id: String(ref.id), name: "old.txt" }]);

  await chattingAs(ann, session, async (chat) => {
    const res = await chat.ask({ type: "prompt", message: "Retry old", attachments: [ref], clientTurnId: "exp-1" });
    assert.equal(res.success, false);
    assert.match(String(res.error), /no longer available.*attach it again/i);
  });
});

it("draws an approval in the open chat that asked for it, and again as soon as it is declined there", async () => {
  const [global] = (await pi.as(ann, placesNow)).keys();
  const { workspace: shop } = await pi.at(ann, PI_WORKSPACE, (held, ctx) => held.makeWorkspace({ kind: Project.name, name: "Shop", input: { folder: pi.server.home } }, ctx));
  const code = `return await tools.pi__things__workspace__ask_elevation(${JSON.stringify({ workspace: shop, why: "To install." })})`;
  const provider = await testModelProvider(pi.server, { workspace: global as never, by: ann as never, name: "Asker", script: [callAnswer("codemode", { code }), "Asked.", "Fine."] }, context);
  const { workspace: session } = await pi.at(ann, shop, (held, ctx) => held.makeWorkspace({ kind: SessionWorkspace.name, name: "Set up", input: { model: { provider, model: "faux-1", thinking: "off" } } }, ctx));
  await chatting(session, async (chat) => {
    await chat.ask({ type: "attach" });
    assert.equal((await chat.ask({ type: "prompt", message: "Go", clientTurnId: "asks" })).success, true);
    await chat.until((frame) => (frame.entries as { kind: string }[] | undefined)?.some(({ kind }) => kind === "pi.things.request"));
  });
  let newest = 0;
  // Opened again, as from its notification.
  await chatting(session, async (chat) => {
    await chat.ask({ type: "attach" });
    type Shown = { readonly kind: string; readonly card?: { readonly status?: string; readonly actions?: readonly { readonly id: string; readonly kind: string }[] } };
    const cards = () => chat.frames.flatMap(({ entries }) => (Array.isArray(entries) ? (entries as Shown[]) : [])).filter(({ kind }) => kind === "pi.things.request").map(({ card }) => card);
    await chat.until(() => cards().length > 0);
    assert.deepEqual([cards()[0]?.status, cards()[0]?.actions?.[0]?.kind], ["Waiting for you", "reviewRequest"]);
    newest = Math.max(...chat.frames.flatMap(({ entries }) => (Array.isArray(entries) ? (entries as { id: number }[]).map(({ id }) => id) : [])));
    assert.equal((await chat.ask({ type: "extension_ui_response", id: cards()[0]!.actions![0]!.id, cancelled: true })).success, true);
    await chat.until(() => cards().at(-1)?.status === "Declined");
    assert.equal(cards().at(-1)?.actions, undefined);
  });
  // An app that comes back holds the card as it was, and asks only for what came after its newest entry.
  await chatting(session, async (chat) => {
    await chat.ask({ type: "attach", afterEntryId: newest });
    const back = (await chat.until(({ type }) => type === "update")).entries as { kind: string; card?: { status?: string } }[];
    assert.deepEqual(back.filter(({ kind }) => kind === "pi.things.request").map(({ card }) => card?.status), ["Declined"]);
  });
});
