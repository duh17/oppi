// A real Pi Roam in this process with the plugin and the Oppi plugin beside it, and pages of it in a browser: as the app's
// web view shows them, or as any browser does.

import { cpSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { BACKGROUND_CONTEXT as context, type Ctx, type PiRoamPrincipal, PI_WORKSPACE, plugin, SIGN_IN_STORAGE, until, withTicks, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { BoardKind, type Item } from "@earendil-works/pi-roam/v1/canvas";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { Browser, owner, type PagePerson, person, TEST_MODEL_PROVIDER, testServer, type Viewport } from "@earendil-works/pi-roam/v1/testing";

const ROOT = join(import.meta.dirname, "..");
export const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

/** What `read` answers once it is something; it is asked again and again until then. */
export async function eventually<T>(what: string, read: () => Promise<T | undefined | false> | T | undefined | false): Promise<T> {
  for (const end = Date.now() + 20_000; Date.now() < end; await wait(30)) {
    const value = await read();
    if (value !== undefined && value !== false) return value;
  }
  throw new Error(`Never came: ${what}`);
}

/** The Oppi plugin's registry of offers, once it has looked at them. */
type Offers = ReadonlyMap<string, { readonly title: string; readonly symbol: string; readonly kind: string; open(session: string, ctx: Ctx): Promise<{ thing: string }> }>;
const ChatOffers = plugin("oppi.mobile").registry<object, Offers>("chat-offers", { version: 1 });

/** What the app's side of a page is: the handler its web view has, and all it heard. */
const APP = `if (self === top) {
  globalThis.heard = [];
  globalThis.webkit = { messageHandlers: { piHost: { postMessage: (message) => heard.push(message) } } };
}`;

export async function roam() {
  const dir = mkdtempSync(join(tmpdir(), "oppi-canvas-test-"));
  // Copies: Pi Roam refuses a plugin folder it lies in itself.
  const copy = (from: string, to: string) => {
    cpSync(from, join(dir, to), { recursive: true, filter: (path) => !/\/(node_modules|test|scripts)$/.test(path) });
    return join(dir, to);
  };
  const server = await testServer({ plugins: [copy(ROOT, "oppi-canvas"), copy(join(ROOT, "../oppi-roam"), "oppi"), TEST_MODEL_PROVIDER] }, context);
  const ann = await owner(server, context);
  const as = <T>(principal: PiRoamPrincipal, work: (ctx: Ctx) => Promise<T>) => server.host.root((ctx) => work(ctx as Ctx), context, { principal });
  const at = <T>(workspace: string, work: (place: any, ctx: Ctx) => Promise<T>, by: PagePerson = ann) => as(by, async (ctx) => work(await ctx.get(Workspace, { workspace: workspace as WorkspaceId }), ctx));
  const make = async (inside: string, kind: string, name: string, input: object = {}): Promise<string> => (await at<{ workspace: string }>(inside, (place, ctx) => place.makeWorkspace({ kind, name, input }, ctx))).workspace;
  const pages: Browser[] = [];
  const orchard = await make(PI_WORKSPACE, Project.name, "Orchard", { folder: server.home });
  const self = {
    server, ann, as, at, orchard,
    chat: (name: string) => make(orchard, SessionWorkspace.name, name),
    person: (name: string, role: "viewer" | "participant" | "editor", ...places: string[]): Promise<PagePerson> => person(server, { name, in: places as WorkspaceId[], role }, context),
    board: async (workspace: string, name: string): Promise<string> => (await at<{ thing: string }>(workspace, (place, ctx) => place.makeThing({ kind: BoardKind.name, name, input: {} }, ctx))).thing,
    items: (workspace: string, thing: string) =>
      as(ann, async (ctx) => {
        const board = withTicks(await ctx.get(BoardKind.contract, { workspace, thing } as never), "read")!;
        return [...(await until(board.items, () => true, ctx)).rows] as Item[];
      }),
    offers: async () => (await server.host.registry(ChatOffers, context)).value,
    /** A page at `path`, signed in as `who`. `app`: as the app's web view, which it then dresses by `dress`. */
    open: async (path: string, { app = true, size = { width: 744, height: 1000, phone: true } as Viewport, who = ann, before = "" } = {}): Promise<Browser> => {
      const { token } = await server.host.root(
        async (ctx) => (await ctx.get(SignIns, {})).issue({ person: who.person, name: who.name, provider: "oppi.mobile", subject: "dev_page", label: "Page", kind: "browser" }, ctx),
        context,
      );
      const page = await Browser.start();
      pages.push(page);
      await page.size(size);
      const origin = `http://127.0.0.1:${server.port}`;
      await page.open(`${origin}/_pi-roam/signed-in`);
      await page.evaluate(`localStorage.setItem(${JSON.stringify(SIGN_IN_STORAGE)}, ${JSON.stringify(token)})`);
      await page.call("Page.addScriptToEvaluateOnNewDocument", { source: (app ? APP : "") + before });
      await page.open(`${origin}${path}`);
      return page;
    },
    close: async () => {
      for (const page of pages) await page.close();
      await server.stop(context);
      rmSync(dir, { recursive: true, force: true });
    },
  };
  return self;
}
export type Roam = Awaited<ReturnType<typeof roam>>;

const LOOK = { scheme: "light", background: "#f4f3efff", surface: "#ffffffff", text: "#222222ff", secondaryText: "#6b6259ff", tint: "#2766a8ff", onTint: "#ffffffff", fill: "#e6e5e2ff", separator: "#e2e0daff", corner: 16, textSize: 17 };
export const say = (page: Browser, message: object) => page.evaluate(`void dispatchEvent(new CustomEvent("pi-host", { detail: ${JSON.stringify(message)} }))`);
export const dress = (page: Browser, values: object = {}) => say(page, { kind: "oppi.dress", version: 1, values: { ...LOOK, ...values } });
export const inApp = (workspace: string, thing: string) => `/at/w/${workspace}/t/${thing}?app=oppi.mobile.thing`;
