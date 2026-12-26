// A real Pi Roam in this process with the plugin's page over the stand-in server, a scripted model, and a browser signed in
// as Ann.

import { cpSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { BACKGROUND_CONTEXT as context, type Ctx, type PiRoamPrincipal, PI_WORKSPACE, SIGN_IN_STORAGE, ThingsList, until, withTicks, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { SessionModels } from "@earendil-works/pi-roam/v1/providers";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { Browser, owner, type PagePerson, person, type TestServer, testServer } from "@earendil-works/pi-roam/v1/testing";
import { AgentsKind } from "../contract.ts";
import { agentsOf, world } from "./page-agents.ts";
import { drawPictures } from "./page-pictures.ts";

const ROOT = join(import.meta.dirname, "..");

/** The page, the contract and the stand-in: none of the plugin's own server. */
function copyPage(dir: string): string {
  const to = join(dir, "agents");
  mkdirSync(join(to, "test"), { recursive: true });
  for (const file of ["package.json", "plugin.json", "plugin.ts", "contract.ts", "messages.ts", "place.ts", "agents.module.css", "web.tsx", "agents-view.tsx", "agent-view.tsx", "agent-form.tsx", "examples.ts", "new-session.tsx", "picture.tsx", "working-now.tsx", "start-card.tsx", "state.tsx", "report-entry.tsx", "session-faces.tsx", "faces.ts", "start-link.tsx", "test/page-server.ts", "test/page-agents.ts"]) cpSync(join(ROOT, file), join(to, file));
  writeFileSync(join(to, "server.ts"), 'export { default } from "./test/page-server.ts";\n');
  return to;
}

/** It answers everything with "Done." and keeps what it was asked. */
async function scriptedModel() {
  const asked: string[] = [];
  const server = createServer(async (request, response) => {
    let raw = "";
    for await (const chunk of request) raw += chunk;
    asked.push(raw);
    const chunk = (delta: object, finish: string | null) => `data: ${JSON.stringify({ id: "x", object: "chat.completion.chunk", created: 1, model: "m", choices: [{ index: 0, delta, finish_reason: finish }] })}\n\n`;
    response.writeHead(200, { "content-type": "text/event-stream" }).end(`${chunk({ role: "assistant", content: "Done." }, null)}${chunk({}, "stop")}data: [DONE]\n\n`);
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  return {
    asked,
    providers: { providers: { orchard: { baseUrl: `http://127.0.0.1:${(server.address() as AddressInfo).port}/v1`, api: "openai-completions", apiKey: "x", models: [{ id: "apple", name: "Apple", input: ["text"], contextWindow: 100_000, maxTokens: 4_000 }] } } },
    close: () => {
      server.closeAllConnections();
      server.close();
    },
  };
}

/** Signs `by` in, in `browser`; its page keeps its connections in `sockets`. */
export async function signIn(browser: Browser, server: TestServer, { person, name }: PagePerson): Promise<void> {
  const { token } = await server.host.root(async (ctx) => (await ctx.get(SignIns, {})).issue({ person, name, provider: "test", subject: person, label: "page test", kind: "browser" }, ctx), context);
  await browser.call("Page.addScriptToEvaluateOnNewDocument", { source: "globalThis.sockets = []; globalThis.WebSocket = class extends WebSocket { constructor(...args) { super(...args); sockets.push(this); } };" });
  await browser.open(`http://127.0.0.1:${server.port}/_pi-roam/signed-in`);
  await browser.evaluate(`localStorage.setItem(${JSON.stringify(SIGN_IN_STORAGE)}, ${JSON.stringify(token)})`);
}

export async function roam() {
  const dir = mkdtempSync(join(tmpdir(), "oppi-agents-test-"));
  const data = join(dir, "data");
  mkdirSync(data, { mode: 0o700 });
  const model = await scriptedModel();
  writeFileSync(join(data, "models.json"), JSON.stringify(model.providers), { mode: 0o600 });
  const server = await testServer({ plugins: [copyPage(dir)], dataDir: data }, context);
  const as = <T>(principal: PiRoamPrincipal | undefined, work: (ctx: Ctx<PiRoamPrincipal>) => Promise<T>) => server.host.root(work, context, principal ? { principal } : undefined);
  const place = <T>(workspace: string, work: (place: any, ctx: Ctx<PiRoamPrincipal>) => Promise<T>, by: PagePerson) => as(by, async (ctx) => work(await ctx.get(Workspace, { workspace: workspace as WorkspaceId }), ctx));
  const boss = await owner(server, context);
  const project = async (name: string) => {
    const folder = join(dir, name.toLowerCase());
    mkdirSync(folder);
    const { workspace } = await place<{ workspace: string }>(PI_WORKSPACE, (pi, ctx) => pi.makeWorkspace({ kind: "pi.coding.project", name, input: { folder } }, ctx), boss);
    return { workspace: workspace as WorkspaceId, name };
  };
  const projects = { orchard: await project("Orchard"), greenhouse: await project("Greenhouse"), website: await project("Website") };
  const pi: string = await place(PI_WORKSPACE, async (at) => at.info.value.workspace, boss);
  // The computer's owner has the name of whoever runs this: that belongs in no picture.
  const ann = await person(server, { name: "Ann", in: [pi as WorkspaceId], role: "admin" }, context);
  const thing = await as(ann, async (ctx) => (await until((await ctx.get(ThingsList, { workspace: PI_WORKSPACE, kind: AgentsKind.name, from: "" })).list, ({ rows }) => rows.length > 0, ctx)).rows[0]!.thing);
  world.model = await as(undefined, async (ctx) => {
    const models = withTicks(await ctx.get(SessionModels, { workspace: PI_WORKSPACE, agents: "new" }), "worker")!;
    await until(models.complete, (complete) => complete, ctx);
    const { provider, models: offered } = (await models.list({}, ctx)).find(({ models }) => models.some(({ model }) => model === "apple"))!;
    return { provider, model: offered.find(({ model }) => model === "apple")!.model, thinking: "off" };
  });
  world.agents = agentsOf(projects);
  const browser = await Browser.start();
  world.pictures = await drawPictures(browser);
  await signIn(browser, server, ann);
  const origin = () => `http://127.0.0.1:${server.port}`;
  return {
    browser,
    model,
    projects,
    /** Opens the page at `piece`: "", "gardener", "gardener/project:<id>". */
    open: (piece = "") => browser.open(`${origin()}/w/${pi}/t/${thing}${piece && `/-/${piece}`}?app=pi.coding.app`),
    /** Opens the start screen, at a project. */
    start: (project?: string) => browser.open(`${origin()}/w/${pi}${project ? `/${project}` : ""}?app=pi.coding.app`),
    /** Cuts the page's connection; it comes back by itself. */
    cut: () => browser.evaluate("void sockets.forEach((each) => each.close())"),
    close: async () => {
      await browser.close();
      await server.close(context);
      model.close();
      rmSync(dir, { recursive: true, force: true });
    },
  };
}
export type Roam = Awaited<ReturnType<typeof roam>>;
