import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { cpSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, idOf, type PiRoamPrincipal, ThingKindsView, ThingsList, until, Workspace, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { inputAuthor } from "@earendil-works/pi-roam/v1/harness";
import { ServerRuntime, ThingKinds } from "@earendil-works/pi-roam/v1/server";
import { SessionDefaultsKind, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { callAnswer, owner, person, TEST_MODEL_PROVIDER, type TestServer, testModelProvider, testServer } from "@earendil-works/pi-roam/v1/testing";
import type { Entry, JsonRecord } from "../core/oppi.js";
import { itemContent } from "../phone/items.ts";
import { PhoneSenders, pluginsOf } from "../phone/plugin-senders.ts";
import { openSession } from "../phone/session.ts";
import { sessionSocket } from "../phone/socket.ts";
import { GLOBAL, heldRun, LOCAL, roam } from "./roam.ts";

// The example to copy, `../../example-recipes`, on a real Pi Roam: with this plugin, and alike without it.

const EXAMPLE = join(import.meta.dirname, "../../example-recipes");
const SOUP = "# Tomato soup\n\nOnions first.\n";

const eventually = async <T>(what: string, read: () => Promise<T | undefined | false> | T | undefined | false): Promise<T> => {
  for (const end = Date.now() + 30_000; ; await new Promise((resolve) => setTimeout(resolve, 25))) {
    const found = await read();
    if (found) return found;
    if (Date.now() > end) throw new Error(`Never came: ${what}`);
  }
};
const as = <T>(server: TestServer, who: PiRoamPrincipal, work: (ctx: Ctx<PiRoamPrincipal>) => Promise<T>) => server.host.root(work, context, { principal: who });

/** Ann writes a recipe and starts a chat about it; Eve, who may only write recipes, starts none. Answers the recipe and the chat. */
async function cooking(server: TestServer) {
  const ann = await owner(server, context);
  const make = (place: string, how: "makeWorkspace" | "makeThing", args: object) =>
    as(server, ann, async (ctx) => ((await ctx.get(Workspace, { workspace: place as never })) as any)[how](args, ctx));
  const kitchen: string = (await make(GLOBAL, "makeWorkspace", { kind: Project.name, name: "Kitchen", input: { folder: server.home } })).workspace;
  const provider = await testModelProvider(server, { workspace: kitchen as never, by: ann as never, script: ["Chop them."], name: "Faux" }, context);
  const recipe: string = (await make(kitchen, "makeThing", { kind: "acme.recipes.recipe", name: "Soup", input: {} })).thing;
  const { contract } = (server.host.usableRegistry(ThingKinds)!.value.get("acme.recipes.recipe" as never) as any).value;
  const holding = <T>(who: PiRoamPrincipal, work: (held: any, ctx: Ctx<PiRoamPrincipal>) => Promise<T>) => as(server, who, async (ctx) => work(await ctx.get(contract, { workspace: kitchen, thing: recipe } as never), ctx));
  await holding(ann, (held, ctx) => held.setText({ text: SOUP }, ctx));

  const eve = await person(server, { name: "Eve", in: [kitchen as never], role: "participant" }, context);
  await assert.rejects(holding(eve, (held, ctx) => held.cook({}, ctx)), /no chat may be started here/);

  await as(server, ann, async (ctx) => {
    const { list } = await ctx.get(ThingsList, { workspace: kitchen as never, kind: SessionDefaultsKind.name, from: "here" });
    const thing = idOf(SessionDefaultsKind, (await until(list, ({ rows }) => rows.length > 0, ctx)).rows[0]!)!;
    await withTicks(await ctx.get(SessionDefaultsKind.contract, { workspace: kitchen as never, thing }), "edit")!.setFields({ model: { provider, model: "faux-1" as never, thinking: "off" } }, ctx);
  });
  const chat: string = await holding(ann, (held, ctx) => held.cook({}, ctx));
  const entries = await eventually("the answer", () => as(server, ann, async (ctx) => {
    const { items } = await withTicks((await openSession(ctx as Ctx, chat)).feed, "read")!.entries({ order: "ascending", limit: 100 }, ctx);
    return JSON.stringify(items).includes("Chop them.") && (items as Entry[]);
  }));
  const sent = entries.filter((entry) => inputAuthor(entry));
  assert.deepEqual(sent.map((entry) => inputAuthor(entry)), [{ kind: "plugin", plugin: "acme.recipes", name: "Recipes" }]);
  assert.match(JSON.stringify(sent[0]!.model), /Cook this with me, step by step\.\\n\\n# Tomato soup/);
  assert.equal(await holding(ann, async (held, ctx) => until(held.text, () => true, ctx)), SOUP);
  return { ann, recipe, chat };
}

it("shows a recipe on the phone as a file, live, and names its message after the recipe", async () => {
  const pi = await roam(TEST_MODEL_PROVIDER, EXAMPLE);
  try {
    const { ann, recipe, chat } = await cooking(pi.server);
    const phone = await pi.phone(ann);
    const file = await phone.watch("oppi.item", recipe).until(({ show }) => show === "file");
    assert.deepEqual([file.title, file.name, file.bytes], ["Soup", "Soup.md", SOUP.length]);
    const content = await pi.as(ann, async (ctx) => {
      const found = await itemContent(recipe, pi.kinds, ctx);
      return found?.kind === "bytes" ? Buffer.from(await found.read(0, 1_000, ctx)).toString() : undefined;
    });
    assert.equal(content, SOUP);

    const plugins = pluginsOf(pi.server.host.usableRegistry(ServerRuntime)!, pi.server.host.usableRegistry(PhoneSenders)!);
    await pi.as(ann, async (ctx) => {
      const frames: JsonRecord[] = [];
      const socket = Object.assign(new EventEmitter(), { OPEN: 1, readyState: 1, bufferedAmount: 0, send: (words: string) => void frames.push(JSON.parse(words) as JsonRecord), close: () => {}, terminate: () => {} });
      await sessionSocket(socket as never, { params: { session: chat } } as never, ctx as Ctx, "epoch", (<T>(work: (root: Ctx) => Promise<T>) => pi.server.host.root(work, context)) as never, LOCAL, undefined, undefined, plugins);
      socket.emit("message", JSON.stringify({ type: "attach" }));
      const origin = await eventually("the recipe's name", () => frames.flatMap(({ entries = [] }) => entries as { origin?: JsonRecord }[]).find((entry) => entry.origin?.name === "Tomato soup")?.origin);
      assert.deepEqual([origin.source, (origin.icon as JsonRecord).name], ["Recipes", "fork.knife"]);
      socket.readyState = 3;
      socket.emit("close");
    });
    assert.deepEqual(pi.errors(), []);
  } finally {
    await pi.close();
  }
});

it("works alike where Oppi isn't installed", async () => {
  const dir = mkdtempSync(join(tmpdir(), "example-recipes-"));
  const plugin = join(dir, "recipes");
  cpSync(EXAMPLE, plugin, { recursive: true, filter: (path) => !path.endsWith("/node_modules") });
  const server = await testServer({ plugins: [plugin, TEST_MODEL_PROVIDER] }, context);
  try {
    await cooking(server);
    // Pi Roam says once that nobody declares the two registries, and that is all.
    assert.deepEqual(server.errors.map((each) => each.kind === "host" && each.error.kind === "registry_undeclared" && each.error.registry), ["oppi.mobile.displays", "oppi.mobile.senders"]);
  } finally {
    await server.close(context);
    rmSync(dir, { recursive: true, force: true });
  }
});

it("is known to an open page and a chat at work as soon as it is installed", async () => {
  const server = await testServer({ plugins: [TEST_MODEL_PROVIDER] }, context);
  const held = heldRun();
  try {
    const ann = await owner(server, context);
    const make = (place: string, args: object) => as(server, ann, async (ctx) => (await ((await ctx.get(Workspace, { workspace: place as never })) as any).makeWorkspace(args, ctx)).workspace as string);
    const kitchen = await make(GLOBAL, { kind: Project.name, name: "Kitchen", input: { folder: server.home } });
    const look = (when: string) => callAnswer("codemode", { code: `return "${when}: " + await tools.pi__things__workspace__things({ kind: "acme__recipes__recipe" }).then(({ length }) => length + " recipes", (error) => error.message)` });
    const provider = await testModelProvider(server, { workspace: kitchen as never, by: ann as never, script: [look("Before"), held.call, look("After"), "Done."], name: "Faux" }, context);
    const chat = await make(kitchen, { kind: SessionWorkspace.name, name: "At work", input: { model: { provider, model: "faux-1", thinking: "off" } } });
    const heard = (words: RegExp) => eventually(String(words), () => as(server, ann, async (ctx) => {
      const { items } = await withTicks((await openSession(ctx as Ctx, chat)).feed, "read")!.entries({ order: "ascending", limit: 100 }, ctx);
      return words.test(JSON.stringify(items));
    }));
    const page = await server.client(ann, context);
    await page.root(async (ctx) => {
      const { kinds } = await ctx.get(ThingKindsView, {});
      await until(kinds, (now) => !("acme.recipes.recipe" in now), ctx);
      await as(server, ann, async (own) => withTicks((await openSession(own as Ctx, chat)).feed, "send")!.submit({ parts: ["Look."], whenBusy: "steer", requestId: chat as never }, own));
      await held.started();
      await heard(/Before: [^"]*is no kind here/);

      cpSync(EXAMPLE, join(server.userRoot, "recipes"), { recursive: true, filter: (path) => !path.endsWith("/node_modules") });
      await server.apply(context);
      await eventually("the kind on the open page", () => "acme.recipes.recipe" in kinds.value);
      held.release();
      await heard(/After: 0 recipes/);
    }, context);
    assert.deepEqual(server.errors.map((each) => (each.kind === "host" ? each.error.kind : each.kind)), ["registry_undeclared", "registry_undeclared"]);
  } finally {
    held.release();
    await server.close(context);
  }
});
