// A real Pi Roam in this process with the plugin, made-up providers and made-up reporters.

import { cpSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { MockTracker } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, type PiRoamPrincipal, PI_WORKSPACE, until, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { FileVaultKind } from "@earendil-works/pi-roam/v1/secrets";
import { OneThing, ServerRuntime, ThingKinds } from "@earendil-works/pi-roam/v1/server";
import { CredentialSignIns } from "@earendil-works/pi-roam/v1/server/auth";
import { owner, type PagePerson, person, type TestServer, testServer, within } from "@earendil-works/pi-roam/v1/testing";
import { Reporters } from "../contract.server.ts";
import { type ProviderUsage, UsageReader } from "../contract.ts";
import { type MadeUp, world } from "./plugins/world.ts";

const ROOT = join(import.meta.dirname, "..");
export const REPORTERS = "oppi.usage-reporters";
export const MADE_UP = "oppi.usage-made-up";
export const soon = (seconds: number) => Math.floor(Date.now() / 1000) + seconds;

/** What `read` answers once it is something; it is asked again and again until then. */
export async function eventually<T>(what: string, read: () => Promise<T | undefined | false> | T | undefined | false): Promise<T> {
  for (const end = Date.now() + 90_000; Date.now() < end; await new Promise((resolve) => setTimeout(resolve, 25))) {
    const value = await read();
    if (value !== undefined && value !== false) return value;
  }
  throw new Error(`Never came: ${what}`);
}

/** Everything this process writes from now on. */
export const written = ({ mock }: { readonly mock: MockTracker }) => {
  let text = "";
  for (const stream of [process.stdout, process.stderr]) {
    const { write } = stream;
    mock.method(stream, "write", function (this: unknown, ...args: any[]) {
      text += String(args[0]);
      return (write as any).apply(stream, args);
    });
  }
  return () => text;
};

/** Pi Roam refuses a plugin folder it lies in itself, so a copy is loaded. */
function copy(dir: string): string {
  const to = join(dir, "usage");
  cpSync(ROOT, to, { recursive: true, filter: (path) => !/\/(node_modules|test)$/.test(path) });
  return to;
}

/** `plugins`: more of them, by folder. `madeUp: false`: without the made-up providers and reporters. */
export async function roam({ models = {} as Record<string, unknown>, plugins = [] as string[], madeUp = true } = {}) {
  const dir = mkdtempSync(join(tmpdir(), "oppi-usage-test-"));
  const data = join(dir, "data");
  mkdirSync(data, { mode: 0o700 });
  writeFileSync(join(data, "models.json"), JSON.stringify({ providers: models }), { mode: 0o600 });
  // In the owner's own folder: one given as under test can't be turned off.
  if (madeUp) cpSync(join(ROOT, "test/plugins"), join(data, "plugins/made-up"), { recursive: true });
  const server: TestServer = await testServer({ plugins: [copy(dir), ...plugins], dataDir: data }, context);
  const ann = await owner(server, context);
  const as = <T>(principal: PiRoamPrincipal | undefined, work: (ctx: Ctx<PiRoamPrincipal>) => Promise<T>) => server.host.root(work, context, principal ? { principal } : undefined);
  const place = <T>(workspace: string, work: (place: any, ctx: Ctx<PiRoamPrincipal>) => Promise<T>, by: PagePerson = ann) => as(by, async (ctx) => work(await ctx.get(Workspace, { workspace: workspace as WorkspaceId }), ctx));
  let count = 0;
  const self = {
    server,
    dir,
    ann,
    as,
    place,
    /** What `by` is told of all providers. */
    read: (by: PagePerson = ann): Promise<ProviderUsage[]> => as(by, async (ctx) => (await ctx.get(UsageReader, {})).read({}, ctx)),
    usage: async (name: string, by: PagePerson = ann) => (await self.read(by)).find((each) => each.name === name)?.usage,
    project: async (name = `Orchard ${count + 1}`): Promise<string> => {
      const folder = join(dir, `project-${(count += 1)}`);
      mkdirSync(folder);
      return place(PI_WORKSPACE, async (pi, ctx) => (await pi.makeWorkspace({ kind: "pi.coding.project", name, input: { folder } }, ctx)).workspace);
    },
    person: (name: string, role: "viewer" | "editor" | "admin", ...places: string[]): Promise<PagePerson> => person(server, { name, in: places as WorkspaceId[], role } as never, context),
    /** Makes a provider named `name`, by `by`, and waits until the plugin knows of it. */
    provider: async (name: string, is: MadeUp, { workspace = PI_WORKSPACE as string, by = ann } = {}): Promise<string> => {
      world.providers[name] = is;
      const { thing } = await place<{ thing: string }>(workspace, (at, ctx) => at.makeThing({ kind: `${MADE_UP}.${is.bare ? "bare" : "provider"}`, name, input: { is: name } }, ctx), by);
      await eventually(`${name} in the readings`, async () => (await self.read()).some((each) => each.provider === thing));
      return thing;
    },
    /** Makes a provider of Pi Roam's own kind for `type`, signed in with `credential`, which is made up; answers its id. */
    signIn: async (type: string, name: string, credential: Record<string, unknown>, by: PagePerson = ann): Promise<string> => {
      const kind = `pi.providers.${type}`;
      const attempt = await as(undefined, async (ctx) => {
        const vault = (await ctx.get(OneThing, { kind: FileVaultKind.name })).thing;
        await until(vault, (id) => id !== "", within("the file vault", ctx));
        return (await ctx.get(CredentialSignIns, { person: by.person })).hold({ flow: kind as never, credential: credential as never }, ctx);
      });
      return (await place<{ thing: string }>(PI_WORKSPACE, (at, ctx) => at.makeThing({ kind, name, input: { attempt } }, ctx), by)).thing;
    },
    change: (name: string, is: Partial<MadeUp>) => {
      Object.assign(world.providers[name]!, is);
      for (const changed of world.changed) changed();
    },
    /** Turns `REPORTERS` or `MADE_UP` off or on as its owner does, and waits until what it brings is as it then is. */
    turn: async (plugin: string, on: boolean) => {
      const { plugins } = (await server.host.registry(ServerRuntime, context)).value;
      const answer = await plugins.change({ kind: "switch", request: { plugins: [plugin as never], on } }, context);
      if (answer.kind === "refused") throw new Error(`refused: ${JSON.stringify(answer.refusals)}`);
      if (plugin === REPORTERS) await until(await server.host.registry(Reporters, context), (reporters) => reporters.has("orchard") === on, context);
      else await until(await server.host.registry(ThingKinds, context), (kinds) => kinds.has(`${MADE_UP}.provider` as never) === on, context);
    },
    /** What Roam reported in the background, whole. */
    errors: () => server.errors.map((each) => (each.kind === "host" ? each.error : each)),
    close: async () => {
      await server.close(context);
      rmSync(dir, { recursive: true, force: true });
    },
  };
  return self;
}
export type Roam = Awaited<ReturnType<typeof roam>>;
