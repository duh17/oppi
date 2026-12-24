#!/usr/bin/env bun
// Development only: the owner's desktop on `dev-roam.ts`'s Pi Roam, with its environment: what a person would do on
// Roam's own page, by Roam's own API (`/chord`) and command. Made-up data.
//   bun scripts/dev-desktop.ts invite                               (each pairs one phone)
//   bun scripts/dev-desktop.ts seed
//   bun scripts/dev-desktop.ts rename "Greenhouse" "Glasshouse"     (a place, a document or another thing)
//   bun scripts/dev-desktop.ts move "Glasshouse" "Website"          (a place, into a place or Global)
//   bun scripts/dev-desktop.ts archive|restore "Glasshouse"
//   bun scripts/dev-desktop.ts write "Vent schedule" "# New text"   (a document)
//   bun scripts/dev-desktop.ts plugin recipes|plants|recipes-v2     (installs one, or swaps in the next version)
//   bun scripts/dev-desktop.ts thing "Bread" "Orchard" '{"text":"# Bread"}' acme.recipes.recipe
import { appendFileSync, cpSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { $ } from "bun";

const dir = process.env.OPPI_ROAM_DEV_DIR ?? "/tmp/oppi-roam-dev";
const release = process.env.OPPI_ROAM_DEV_RELEASE;
const node = release ? join(release, "node/bin/node") : "node";
const dist = join(release ?? dir, "node_modules/@earendil-works/pi-roam/dist");
const data = join(dir, "pi");
/** Roam's own command, on this Pi. */
export const roam = (...args: string[]) =>
  $`${node} ${join(dist, "pi-roam.js")} ${args} --dir ${data}`.env({ ...process.env, HOME: join(dir, "home") }).quiet().text();

/** Writes a new invite, which pairs one phone, to `invite.txt`. */
export async function invite(): Promise<void> {
  const { askServer } = (await import(join(dist, "src/local-socket.js"))) as { askServer(dir: string, request: object, ms: number): Promise<{ answer?: { value?: { url: string } } }> };
  const reply = await askServer(data, { kind: "command", name: "oppi-pair" }, 5000);
  if (!reply.answer?.value?.url) throw new Error(`no invite: ${JSON.stringify(reply)}`);
  writeFileSync(join(dir, "invite.txt"), reply.answer.value.url, { mode: 0o600 });
}

/** The link of a new code, as the page Oppi in Pi's Settings gets it at the press of its button. */
export async function pageCode(): Promise<string> {
  const desk = await desktop(await signIn());
  try {
    return await desk.code();
  } finally {
    await desk.close();
  }
}

/** Answers what waits for the owner about device `name` in Roam's Inbox; false when nothing does within `ms`. */
export async function answerDevice(name: string, yes = true, ms = 10_000): Promise<boolean> {
  const desk = await desktop(await signIn());
  try {
    return await desk.device(name, yes, ms);
  } finally {
    await desk.close();
  }
}

/** Pairs a scripted phone: `call` posts to the Pi. When a phone is paired already, the owner says yes at the desktop. */
export async function pairPhone<T extends { readonly status: number; readonly json: any }>(call: (path: string, body: object) => Promise<T>, body: { readonly deviceName: string }): Promise<T> {
  const first = await call("/pair", body);
  if (first.status !== 202) return first;
  await answerDevice(body.deviceName);
  const { approvalId, pendingToken } = first.json;
  for (;;) {
    const answer = await call("/pair/approval-status", { approvalId, pendingToken });
    if (answer.status !== 202) return answer;
    await Bun.sleep(500);
  }
}

/**
 * Changes plugin file `file`, for an update that starts the plugin anew. Not by a comment: the build drops it, and Roam goes
 * on running code that came out the same.
 */
export const touch = (file: string): void => appendFileSync(file, `Object.assign(globalThis, { oppiTouched: ${Date.now()} });\n`);

/** A browser's sign-in, by the owner's link. */
export async function signIn(): Promise<{ origin: string; token: string }> {
  const link = new URL((await roam("start")).match(/http:\S+/)?.[0] ?? "");
  const answer = await fetch(`${link.origin}${link.pathname}`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ token: link.hash.slice(1) }),
  });
  return { origin: link.origin, token: ((await answer.json()) as { token: string }).token };
}

const DOCUMENT = "pi.markdown-documents.document";
const PROJECT = "pi.coding.project";

/** Roam's page as code: places and things by their titles. */
export async function desktop({ origin, token }: { origin: string; token: string }) {
  const { ArchivedList, BACKGROUND_CONTEXT: context, createHost, MyMarks, Request, RequestInbox, RolePlaces, ThingsList, until, webSocketLink, withTicks, Workspace } = await import(join(dist, "src/api/v1/index.js"));
  const { DocumentKind } = await import(join(dist, "plugins/markdown-documents/contract.js"));
  // Our own contract, declared by the Pi Roam that runs, not by the one in `node_modules`: Roam takes no other copy's.
  Bun.plugin({ name: "pi-roam", setup: (build) => void build.module("@earendil-works/pi-roam/v1", async () => ({ exports: await import(join(dist, "src/api/v1/index.js")), loader: "object" })) });
  const { PhonePairing } = await import("../pairing/contract.ts");
  const host = createHost({ onError: () => {} });
  const socket = new WebSocket(`${origin.replace("http", "ws")}/chord`, { headers: { authorization: `Bearer ${token}` } } as never);
  host.connect(webSocketLink(socket), { principal: { kind: "server" } }, context);
  await host.load([], context);
  const as = (work: (ctx: any) => Promise<any>) => host.root(work, context);
  const held = (ctx: any, workspace: string) => ctx.get(Workspace, { workspace });
  const places = async (ctx: any) => (await until((await ctx.get(RolePlaces, { under: "", kind: "", containers: false, makes: "", activity: false })).list, () => true, ctx)).rows as any[];
  const place = async (ctx: any, title: string) => {
    const found = title === "Global" ? "" : (await places(ctx)).find(({ name }) => name === title)?.workspace;
    if (found === undefined) throw new Error(`No place "${title}".`);
    return found as string;
  };
  const thing = async (ctx: any, title: string) => {
    for (const { workspace } of await places(ctx)) {
      const { rows } = await until((await ctx.get(ThingsList, { workspace, kind: "", from: "here" })).list, () => true, ctx);
      const found = rows.find(({ name }: { name: string }) => name === title);
      if (found) return { workspace, thing: found.thing as string };
    }
    return undefined;
  };
  return {
    place: (title: string, inside = "Global", kind = PROJECT): Promise<string> =>
      as(async (ctx) => (await (await held(ctx, await place(ctx, inside))).makeWorkspace({ kind, name: title, input: kind === PROJECT ? { folder: join(dir, "home") } : {} }, ctx)).workspace),
    thing: (title: string, inside: string, input: object = {}, kind = DOCUMENT): Promise<string> =>
      as(async (ctx) => (await (await held(ctx, await place(ctx, inside))).makeThing({ kind, name: title, input }, ctx)).thing),
    rename: (title: string, name: string) =>
      as(async (ctx) => {
        const found = await thing(ctx, title);
        if (found) await (await held(ctx, found.workspace)).renameThing({ thing: found.thing, name }, ctx);
        else await (await held(ctx, await place(ctx, title))).setName({ name }, ctx);
      }),
    move: (title: string, to: string) =>
      as(async (ctx) => {
        const workspace = await place(ctx, title);
        const { parent } = (await held(ctx, workspace)).info.value;
        const target = (await held(ctx, await place(ctx, to))).info.value.workspace;
        await (await held(ctx, parent)).moveWorkspace({ workspace, to: target }, ctx);
      }),
    archive: (title: string) =>
      as(async (ctx) => {
        const workspace = await place(ctx, title);
        const { parent } = (await held(ctx, workspace)).info.value;
        await (await held(ctx, parent)).archiveWorkspace({ workspace, archived: true }, ctx);
      }),
    restore: (title: string) =>
      as(async (ctx) => {
        const { rows } = await until((await ctx.get(ArchivedList, { workspace: "", screen: "dev" })).list, () => true, ctx);
        const { workspace, parent } = rows.find(({ name }: { name: string }) => name === title);
        await (await held(ctx, parent)).archiveWorkspace({ workspace, archived: false }, ctx);
      }),
    write: (title: string, markdown: string) =>
      as(async (ctx) => {
        const found = await thing(ctx, title);
        await (await ctx.get(DocumentKind.contract, found)).writeText({ markdown }, ctx);
      }),
    /** Reads session `id`, as its page does once its newest answer shows. */
    read: (id: string) =>
      as(async (ctx) => {
        await (await ctx.get(MyMarks, {})).set({ workspace: id, row: id, mark: "pi.sessions.read-at", value: Date.now() }, ctx);
      }),
    code: (): Promise<string> => as(async (ctx) => (await (await ctx.get(PhonePairing, {})).newCode(ctx)).link),
    /** Answers the request about device `name`, as its Inbox's buttons do. */
    device: (name: string, yes: boolean, ms: number): Promise<boolean> =>
      as(async (ctx) => {
        const inbox = await ctx.get(RequestInbox, {});
        for (const end = Date.now() + ms; Date.now() < end; await Bun.sleep(100)) {
          const { rows } = await inbox.actionablePage({ limit: 100 }, ctx);
          const found = rows.find(({ type, input }: any) => type === "oppi.mobile.pair-device" && input.device === name);
          if (found === undefined) continue;
          console.log(`the desktop's Inbox: ${found.description} ${found.why}`);
          const respond = withTicks(await ctx.get(Request, { request: found.request }), "respond") as any;
          await (yes ? respond.answer({ answer: {} }, ctx) : respond.decline({}, ctx));
          return true;
        }
        return false;
      }),
    close: () => host.close(context),
  };
}

/** Puts test plugin `name` in the Pi's plugin folder and applies it; `recipes-v2` is the next version of `recipes`. */
export async function plugin(name: string): Promise<string> {
  const from = join(import.meta.dir, "../test/plugins");
  if (name === "recipes-v2") cpSync(join(from, "recipes/server-v2.ts"), join(data, "plugins/recipes/server.ts"));
  else cpSync(join(from, name), join(data, "plugins", name), { recursive: true });
  return roam("apply");
}

/** A made-up tree: nested projects, documents and a board. */
export async function seed(desk: Awaited<ReturnType<typeof desktop>>): Promise<void> {
  await desk.place("Orchard");
  await desk.place("Greenhouse", "Orchard");
  await desk.place("Drip lines", "Greenhouse");
  await desk.place("Website");
  const schedule = Array.from({ length: 40 }, (_, day) => `## Day ${day + 1}\n\nOpen the vents at ${6 + (day % 4)}:00, close them at sunset.\n`);
  await desk.thing("Vent schedule", "Greenhouse", { markdown: `# Vent schedule\n\n${schedule.join("\n")}` });
  await desk.thing("Planting plan", "Orchard", { markdown: "# Planting plan\n\n| Row | Tree |\n| --- | --- |\n| 1 | Apple |\n| 2 | Pear |\n" });
  await desk.thing("Bed planner", "Greenhouse", {}, "pi.canvas.board");
}

if (import.meta.main) {
  const [act = "", ...words] = process.argv.slice(2);
  if (act === "invite") await invite();
  else if (act === "plugin") console.log(await plugin(words[0] ?? ""));
  else {
    const desk = await desktop(await signIn());
    if (act === "seed") await seed(desk);
    else if (act === "thing") await desk.thing(words[0]!, words[1]!, JSON.parse(words[2] ?? "{}"), words[3]);
    else await (desk as unknown as Record<string, (...words: string[]) => Promise<unknown>>)[act]!(...words);
    await desk.close();
  }
  process.exit(0);
}
