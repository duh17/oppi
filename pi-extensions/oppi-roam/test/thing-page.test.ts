// A thing's own page as the app shows it, in a browser that stands for the app's web view: `PI_ROAM_BROWSER_TESTS=1
// CHROMIUM_BIN=… npm test`; else skipped.

import assert from "node:assert/strict";
import { appendFileSync } from "node:fs";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import { BACKGROUND_CONTEXT as context, SIGN_IN_STORAGE } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { WidgetKind } from "@earendil-works/pi-roam/v1/html-widgets";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { Browser, BROWSER_SKIP, DESKTOP, owner, type PagePerson, PHONE } from "@earendil-works/pi-roam/v1/testing";
import { PhoneSide } from "../phone/phones.ts";
import { Crate } from "./plugins/crates/contract.ts";
import { changing, GLOBAL, type Roam, roam } from "./roam.ts";

const LIGHT = { scheme: "light", background: "#f4f3efff", surface: "#ffffffff", text: "#222222ff", secondaryText: "#6b6259ff", tint: "#2766a8ff", onTint: "#ffffffff", fill: "#e6e5e2ff", separator: "#e2e0daff", corner: 16, textSize: 17 };
const DARK = { ...LIGHT, scheme: "dark", background: "#1b1d28ff", surface: "#262a3bff", text: "#c8d0f0ff" };
const RED = "rgb(200, 0, 0)";

/** Says each of the page's messages from its own frame, in every way it has. */
const HOSTILE = `<!doctype html><p>Hello</p><script>
const link = "oppi://session/x", page = { kind: "oppi.page", version: 1, title: "Forged", thing: "x", menu: [{ id: "x", title: "Forged" }], main: { title: "Forged" } };
const dress = { kind: "oppi.dress", version: 1, values: { scheme: "dark", background: "#ff0000ff" } };
for (const message of [page, dress, { kind: "oppi.open", link }, { kind: "oppi.run", id: "acme.crates.weigh" }, { kind: "oppi.main" }])
  for (const channel of ["oppi.mobile", "pi.html-widgets", undefined]) {
    parent.postMessage({ channel, ...message }, "*");
    parent.postMessage({ channel, message }, "*");
    try { parent.dispatchEvent(new CustomEvent("pi-host", { detail: message })); } catch {}
    try { parent.webkit.messageHandlers.piHost.postMessage(message); } catch {}
  }
document.title = "done";
</script>`;

/**
 * The app's side of a document: what it heard, and `strays`, the addresses at which anything but a thing's page was to be
 * seen, looked for at every change and every frame. Both are kept over a load of another document.
 */
const APP = `if (self === top && location.origin !== "null") {
  const kept = (name) => JSON.parse(sessionStorage.getItem("test." + name) ?? "[]");
  const add = (name, each) => { globalThis[name].push(each); sessionStorage.setItem("test." + name, JSON.stringify(globalThis[name])); };
  globalThis.heard = kept("heard");
  globalThis.strays = kept("strays");
  globalThis.webkit = { messageHandlers: { piHost: { postMessage: (message) => add("heard", message) } } };
  const Socket = WebSocket;
  const sockets = [];
  globalThis.WebSocket = class extends Socket { constructor(url, ...rest) { super(globalThis.cut ? "ws://127.0.0.1:9/" : url, ...rest); sockets.push(this); } };
  globalThis.loseConnection = () => { globalThis.cut = true; for (const each of sockets) each.close(); };
  const look = () => {
    if (!document.getElementById("root")?.firstChild || getComputedStyle(document.documentElement).display === "none") return;
    if (document.querySelector("[data-oppi-thing], [data-things-not-available]") === null || document.querySelector("[data-coding-frame], [data-home], [data-command-more]")) add("strays", location.pathname + location.search);
  };
  new MutationObserver(look).observe(document, { subtree: true, childList: true, attributes: true, attributeFilter: ["style"] });
  const frame = () => { look(); requestAnimationFrame(frame); };
  frame();
}`;

describe("a thing's page in the app", { skip: BROWSER_SKIP }, () => {
  let pi: Roam;
  let ann: PagePerson;
  let project = "";
  let greenhouse = "";
  let chat = "";
  const pages: Browser[] = [];
  const made = async (kind: string, name: string, input: object = {}, place = project) => (await pi.at(ann, place, (held, ctx) => held.makeThing({ kind, name, input }, ctx))).thing;
  const widget = (name: string, html: string) => made(WidgetKind.name, name, { html });
  before(async () => {
    pi = await roam("crates");
    ann = await owner(pi.server, context);
    project = (await pi.at(ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: Project.name, name: "Orchard", input: { folder: pi.server.home } }, ctx))).workspace;
    greenhouse = (await pi.at(ann, project, (held, ctx) => held.makeWorkspace({ kind: Project.name, name: "Greenhouse", input: { folder: pi.server.home } }, ctx))).workspace;
    chat = (await pi.at(ann, project, (held, ctx) => held.makeWorkspace({ kind: SessionWorkspace.name, name: "Weekend trip", input: {} }, ctx))).workspace;
  });
  after(async () => {
    for (const page of pages) await page.close();
    await pi?.close();
  });

  const address = (thing: string) => `/at/w/${project}/t/${thing}?app=oppi.mobile.thing`;
  /** The page at `path`; `app`: with the app's message handler, as its web view has it. `before`: what runs before each document. */
  const open = async (path: string, app = true, before = ""): Promise<Browser> => {
    const { token } = await pi.server.host.root(
      async (ctx) => (await ctx.get(SignIns, {})).issue({ person: ann.person, name: ann.name, provider: "oppi.mobile", subject: "dev_page", label: "Page", kind: "browser" }, ctx),
      context,
    );
    const page = await Browser.start();
    pages.push(page);
    await page.size(app ? PHONE : DESKTOP);
    const origin = `http://127.0.0.1:${pi.server.port}`;
    await page.open(`${origin}/_pi-roam/signed-in`);
    await page.evaluate(`localStorage.setItem(${JSON.stringify(SIGN_IN_STORAGE)}, ${JSON.stringify(token)})`);
    if (app) await page.call("Page.addScriptToEvaluateOnNewDocument", { source: APP + before });
    await page.open(`${origin}${path}`);
    return page;
  };
  const say = (page: Browser, message: object) => page.evaluate(`void dispatchEvent(new CustomEvent("pi-host", { detail: ${JSON.stringify(message)} }))`);
  const dress = (page: Browser, values: object) => say(page, { kind: "oppi.dress", version: 1, values });
  const strays = (page: Browser) => page.evaluate<string[]>("strays");
  type Said = { title: string; thing: string; menu: { id: string; title: string }[]; main: { title: string } | null };
  /** What the page said last, once `is` holds for it. */
  const told = async (page: Browser, is: string): Promise<Said> => {
    const last = `heard.findLast(({ kind }) => kind === "oppi.page")`;
    await page.wait(`((said) => said && ${is})(${last})`);
    return page.evaluate(last);
  };
  const links = (page: Browser) => page.evaluate<string[]>(`heard.filter(({ kind }) => kind === "oppi.open").map(({ link }) => link)`);
  const inFrame = (page: Browser, code: string) => page.evaluate(`new Promise((resolve) => {
    addEventListener("message", ({ data }) => data?.id === "test" && resolve(data.ok ? JSON.parse(data.json ?? "null") : data.error));
    document.querySelector("iframe").contentWindow.postMessage({ channel: "pi.html-widgets", kind: "run", id: "test", code: ${JSON.stringify(code)} }, "*");
  })`);

  it("shows the thing alone and lets the app name it, run its commands and press its main button, in a sheet too", async () => {
    const page = await open(address(await made("acme.crates.crate", "Crates")));
    const said = await told(page, `said.main?.title === "New label" && said.menu.length > 1`);
    assert.equal(said.title, "Crates");
    assert.equal(said.menu[0]?.title, "Weigh");
    assert.ok(said.menu.every(({ id }) => /^(acme\.crates|pi\.things)\./.test(id)), JSON.stringify(said.menu));
    const weigh = said.menu[0]!.id;
    // Roam's bar is gone, and the plugin's own button in it stays.
    assert.deepEqual(await page.evaluate(`[document.querySelector("[data-title-bar]"), document.querySelector("[data-oppi-bar]").innerText.trim(), document.querySelector("h1").checkVisibility(), document.querySelector("[data-main]").checkVisibility()]`), [null, "Sort", false, false]);
    await say(page, { kind: "oppi.run", id: weigh });
    await say(page, { kind: "oppi.run", id: weigh.replace("acme.crates.weigh", "pi.commands.open") });
    await page.wait(`document.querySelector("[data-weighed='1']") !== null`);
    await say(page, { kind: "oppi.main" });
    // The app's button is the sheet's while that is open.
    await told(page, `said.main?.title === "Save" && said.menu.length === 0`);
    await say(page, { kind: "oppi.main" });
    await page.wait(`document.querySelector("[data-saved=Pears]") !== null`);
    await told(page, `said.main?.title === "New label" && said.menu.length > 1`);
    // So does a list to choose from.
    await page.evaluate(`document.body.insertAdjacentHTML("beforeend", '<div role="listbox" id="list">Pears</div>')`);
    await told(page, "said.main === null");
    await page.evaluate(`document.getElementById("list").remove()`);
    await told(page, `said.main?.title === "New label"`);
    await page.leave();
    assert.deepEqual(page.errors, []);
  });

  it("takes the app's look by checked values, over the theme its person chose for Roam", async () => {
    const page = await open(address(await made("pi.canvas.board", "Garden plan")));
    const canvas = () => page.evaluate(`[getComputedStyle(document.querySelector("header, main") ?? document.body).colorScheme, getComputedStyle(document.documentElement).getPropertyValue("--semantic-color-background-canvas").trim()]`);
    assert.ok((await told(page, `said.menu.length > 3`)).menu.some(({ title }) => title === "Fit"));
    await dress(page, LIGHT);
    assert.deepEqual(await canvas(), ["light", "#f4f3efff"]);
    await dress(page, { ...DARK, tint: "url(https://other.example/a)", corner: "9px", textSize: 400, unknown: 1 });
    assert.deepEqual(await canvas(), ["dark", "#1b1d28ff"]);
    assert.deepEqual(await page.evaluate(`["tint", "corner", "textSize", "unknown"].map((name) => document.documentElement.style.getPropertyValue("--oppi-" + name))`), ["", "", "", ""]);
    await page.evaluate(`document.documentElement.dataset.colorScheme = "light"`);
    await page.wait(`document.documentElement.dataset.colorScheme === "dark"`);
  });

  /** A crate that shows `links`. */
  const crateOf = async (links: string[]) => {
    const thing = await made("acme.crates.crate", "Crates");
    await pi.as(ann, async (ctx) => ((await ctx.get(Crate.contract, { workspace: project, thing } as never)) as any).setLinks({ links: links.join("\n") }, ctx));
    return thing;
  };
  /** This Pi in the app's links. */
  const fingerprint = async () => String((await pi.server.host.registry(PhoneSide, context)).value!.server());

  it("stays in the page from thing to thing, and hands chats and projects to the app", async () => {
    const to = await made("pi.canvas.board", "Beds");
    const origin = `http://127.0.0.1:${pi.server.port}`;
    const server = await fingerprint();
    assert.match(server, /^sha256:/);
    const shown = [`/at/w/${project}/t/${to}?view=pi.canvas.board`, `${origin}/at/w/${chat}?from=pi.coding.app`, "/?app=pi.home.app", `/at/w/${project}/p/x`];
    const from = await crateOf(shown);
    const page = await open(address(from));
    await page.wait(`document.querySelectorAll("[data-crate] a").length === 4`);
    await page.evaluate("globalThis.sameDocument = true");
    const tap = (at: number) => page.evaluate(`document.querySelectorAll("[data-crate] a")[${at}].click()`);
    for (const at of [1, 2, 3]) await tap(at);
    await page.evaluate(`document.querySelector("[data-open-place]").click()`);
    await page.wait(`heard.filter(({ kind }) => kind === "oppi.open").length === 2`);
    assert.deepEqual(await links(page), [`oppi://session/${chat}?server=${server}`, `oppi://sessions?workspace=${project}&server=${server}`]);
    assert.equal((await told(page, "true")).thing, from);
    await tap(0);
    assert.equal((await told(page, `said.thing === ${JSON.stringify(to)}`)).title, "Beds");
    await page.back();
    await told(page, `said.thing === ${JSON.stringify(from)}`);
    assert.equal(await page.evaluate("globalThis.sameDocument"), true);
    await page.leave();
    assert.deepEqual(page.errors, []);
  });

  it("shows and names nothing that lives in another place: that is the app's to open", async () => {
    const hidden = await made("pi.canvas.board", "Secret beds", {}, greenhouse);
    const other = `/at/w/${greenhouse}/t/${hidden}`;
    const from = await crateOf([`${other}?from=oppi.mobile.thing`, `/at/w/${project}/t/${hidden}`]);
    const page = await open(address(from));
    const link = `oppi://thing/${hidden}?server=${await fingerprint()}`;
    const opened = (count: number) => page.wait(`JSON.stringify(heard.filter(({ kind }) => kind === "oppi.open").map(({ link }) => link)) === ${JSON.stringify(JSON.stringify(Array(count).fill(link)))}`);
    await page.wait(`document.querySelectorAll("[data-crate] a").length === 2`);
    for (const at of [0, 1]) {
      await page.evaluate(`document.querySelectorAll("[data-crate] a")[${at}].click()`);
      await opened(at + 1);
    }
    // A move the page didn't see begin, here the host bridge's.
    await say(page, { kind: "hello", version: 1, sequence: 1, capabilities: ["route"], values: { insets: { top: 0, right: 0, bottom: 0, left: 0 }, titlebarArea: { x: 0, y: 0, width: 0, height: 0 }, regions: [] } });
    // Hidden until it draws the thing, it still tells the app when it is to be seen.
    await page.wait(`heard.some(({ kind }) => kind === "ready")`);
    await say(page, { kind: "navigate", version: 1, key: `${other}?app=oppi.mobile.thing`, entry: "push" });
    await opened(3);
    await page.wait(`location.pathname.endsWith(${JSON.stringify(from)}) && document.querySelector("[data-crate]") !== null`);
    assert.equal(await page.evaluate(`heard.some((said) => said.kind === "oppi.page" && (said.title === "Secret beds" || said.thing === ${JSON.stringify(hidden)}))`), false);
    await page.leave();
    assert.deepEqual(page.errors, []);
  });

  /** Every way out of a page there is, each to what `to` gives, an address of a chat, a project or a thing elsewhere. */
  const WAYS: Record<string, (to: string) => string> = {
    "a link": (to) => `click(${JSON.stringify(to)})`,
    "a link in another window": (to) => `click(${JSON.stringify(to)}, "_blank")`,
    "a plugin's step": (to) => `crates.navigate(${JSON.stringify(to)})`,
    "a plugin's correction": (to) => `crates.redirect(${JSON.stringify(to)})`,
    "the browser's history": (to) => `history.pushState(null, "", ${JSON.stringify(to)})`,
    "another document": (to) => `location.href = ${JSON.stringify(to)}`,
    "another window": (to) => `window.open(${JSON.stringify(to)})`,
    "a form": (to) => `form(${JSON.stringify(to)})`,
  };
  const HANDS = `globalThis.click = (href, target = "") => { const link = Object.assign(document.createElement("a"), { href, target }); document.querySelector("[data-crate]").append(link); link.click(); };
    globalThis.form = (action) => { const made = Object.assign(document.createElement("form"), { action }); document.querySelector("[data-crate]").append(made); made.requestSubmit(); };`;
  const asked = (page: Browser, count: number) => page.wait(`heard.filter(({ kind }) => kind === "oppi.open").length >= ${count}`);

  it("lets no way out of the page show another place, not for a frame, and hands each to the app", async () => {
    const hidden = await made("pi.canvas.board", "Secret beds", {}, greenhouse);
    const crate = await made("acme.crates.crate", "Crates");
    const page = await open(address(crate));
    await page.wait(`document.querySelector("[data-crate]") !== null`);
    await page.evaluate(`globalThis.sameDocument = true; ${HANDS}`);
    const server = await fingerprint();
    const expected: string[] = [];
    for (const [name, way] of Object.entries(WAYS))
      for (const [to, link] of [
        [`/at/w/${chat}`, `oppi://session/${chat}`],
        [`/at/w/${greenhouse}?app=pi.coding.app`, `oppi://sessions?workspace=${greenhouse}`],
        [`/at/w/${greenhouse}/t/${hidden}`, `oppi://thing/${hidden}`],
      ] as const) {
        // A form replaces the query, and has none here.
        if (name === "a form" && to.includes("?")) continue;
        expected.push(`${link}${link.includes("?") ? "&" : "?"}server=${server}`);
        await page.evaluate(`(() => { ${way(to)}; })()`);
        await asked(page, expected.length);
        assert.deepEqual([name, await links(page)], [name, expected]);
      }
    // Its router reads these as the plain ones.
    for (const to of [`/at/%77/${chat}`, `/at//w/${chat}`, `/%61t/w/${chat}`]) {
      expected.push(`oppi://session/${chat}?server=${server}`);
      await page.evaluate(`click(${JSON.stringify(to)})`);
      await asked(page, expected.length);
    }
    // Home, a person, a sheet of Roam's own, an address nobody can read, a file: nothing.
    for (const to of ["/", "/-", "/%2D/x", `/at/w/${project}/p/x`, `/at/w/${project}/t/${crate}?app=oppi.mobile.thing&modal=pi.chrome.me`, "/-/%zz", `/at/w/${chat}/-/%zz`, "/x/pi.files/download/x"])
      for (const way of ["a link", "a link in another window", "another document"]) await page.evaluate(`(() => { ${WAYS[way]!(to)}; })()`);
    for (const type of ["keyDown", "keyUp"]) await page.call("Input.dispatchKeyEvent", { type, key: "k", code: "KeyK", windowsVirtualKeyCode: 75, modifiers: 4 });
    await new Promise((resolve) => setTimeout(resolve, 500));
    assert.deepEqual([await links(page), await strays(page)], [expected, []]);
    assert.deepEqual(await page.evaluate(`[sameDocument, location.pathname.endsWith(${JSON.stringify(crate)}), document.querySelector("[data-crate]").checkVisibility(), document.querySelector("[data-command-menu], [role=dialog]")]`), [true, true, true, null]);
    // The web view may still be made to load another address. It stays the page of its place.
    await page.open(`http://127.0.0.1:${pi.server.port}/at/w/${chat}?app=pi.coding.app`);
    expected.push(`oppi://session/${chat}?server=${server}`);
    await asked(page, expected.length);
    await page.wait(`document.querySelector("[data-crate]")?.checkVisibility() === true`);
    assert.deepEqual([await links(page), await strays(page)], [expected, []]);
    // Nor while the plugin's page starts anew, and after.
    appendFileSync(join(pi.dir, "oppi/web.ts"), "Object.assign(globalThis, { startedAnew: true });\n");
    await pi.server.apply(context);
    await page.wait(`globalThis.startedAnew && document.querySelector("[data-crate]")?.checkVisibility() === true`);
    for (const way of ["a plugin's step", "another window"]) {
      expected.push(`oppi://session/${chat}?server=${server}`);
      await page.evaluate(`(() => { ${WAYS[way]!(`/at/w/${chat}`)}; })()`);
      await asked(page, expected.length);
    }
    assert.deepEqual([await links(page), await strays(page)], [expected, []]);
    await page.leave();
    assert.deepEqual(page.errors, []);
  });

  it("leaves an open sheet open at a link, hands its own project to the app, and says when there is nothing to open", async () => {
    const page = await open(address(await made("acme.crates.crate", "Crates")));
    await told(page, `said.main?.title === "New label"`);
    await say(page, { kind: "oppi.main" });
    await told(page, `said.main?.title === "Save"`);
    await page.evaluate(`document.querySelector("[data-open-place]").click()`);
    await asked(page, 1);
    const notice = `document.querySelector("[data-oppi-notice]")?.textContent ?? ""`;
    assert.equal(await page.evaluate(notice), "");
    // As Share's own row: a link that Roam's page would follow, whose own press closes something.
    await page.evaluate(`(() => {
      const link = Object.assign(document.createElement("a"), { href: "/at/w/${project}/p/${ann.person}?from=oppi.mobile.thing", onclick: () => { globalThis.pressed = true; } });
      document.querySelector("[role=dialog]").append(link);
      link.click();
    })()`);
    await page.wait(`(${notice}).includes("Open it in Pi Roam on your computer")`);
    await new Promise((resolve) => setTimeout(resolve, 300));
    assert.deepEqual(await page.evaluate(`[document.querySelector("[role=dialog]")?.checkVisibility(), globalThis.pressed ?? false]`), [true, false]);
    assert.deepEqual([await links(page), await strays(page)], [[`oppi://sessions?workspace=${project}&server=${await fingerprint()}`], []]);
    await say(page, { kind: "oppi.main" });
    await page.wait(`document.querySelector("[data-saved=Pears]") !== null`);
    await page.leave();
    assert.deepEqual(page.errors, []);
  });

  it("lets Roam say that a web view is too old for it", async () => {
    const page = await open(address(await made("acme.crates.crate", "Crates")), true, "delete globalThis.navigation;");
    await page.wait(`document.querySelector(".pi-roam-too-old") !== null`);
    assert.equal(await page.evaluate(`document.querySelector(".pi-roam-too-old").checkVisibility()`), true);
  });

  it("says that a thing is gone, and hands on one that was moved, instead of going up to its project", async () => {
    const [gone, moved] = [await made("acme.crates.crate", "Crates"), await made("acme.crates.crate", "Crates")];
    for (const thing of [gone, moved]) {
      const page = await open(address(thing));
      await told(page, `said.main?.title === "New label"`);
      if (thing === gone) await pi.at(ann, project, (held, ctx) => held.removeThing({ thing }, ctx));
      else await pi.at(ann, greenhouse, (held, ctx) => (held as any).moveThing({ thing, from: project }, ctx));
      const last = await told(page, `said.thing === ""`);
      assert.deepEqual([last.menu, last.main], [[], null]);
      if (thing === moved) await asked(page, 1);
      await new Promise((resolve) => setTimeout(resolve, 300));
      assert.deepEqual([await links(page), await strays(page)], [thing === gone ? [] : [`oppi://thing/${thing}?server=${await fingerprint()}`], []]);
    }
  });

  it("does nothing at a press that was offered for the thing before", async () => {
    const to = await made("acme.crates.crate", "Crates");
    const page = await open(address(await crateOf([`/at/w/${project}/t/${to}`])));
    const { menu, thing } = await told(page, "said.menu.length > 1");
    await page.evaluate(`document.querySelector("[data-crate] a").click()`);
    const now = await told(page, `said.thing === ${JSON.stringify(to)} && said.menu.length > 1`);
    await say(page, { kind: "oppi.run", id: menu[0]!.id });
    await say(page, { kind: "oppi.main", thing });
    await say(page, { kind: "oppi.run", id: now.menu[0]!.id });
    await page.wait(`document.querySelector("[data-crate]").dataset.weighed !== "0"`);
    await new Promise((resolve) => setTimeout(resolve, 200));
    assert.deepEqual(await page.evaluate(`[document.querySelector("[data-crate]").dataset.weighed, document.querySelector("[role=dialog]")]`), ["1", null]);
  });

  it("keeps Roam's search over everything out of the page a command answers", async () => {
    const page = await open(address(await made("acme.crates.crate", "Crates")));
    const { menu } = await told(page, `said.menu.some(({ title }) => title.startsWith("Copy invite link"))`);
    await say(page, { kind: "oppi.run", id: menu.find(({ title }) => title.startsWith("Copy invite link"))!.id });
    const rows = `[...document.querySelectorAll("[data-command-menu] [data-command-row]")].filter((each) => each.checkVisibility()).map((each) => each.dataset.commandRow)`;
    await page.wait(`${rows}.includes("Editor") && document.activeElement?.closest("[data-command-menu]") != null`);
    for (const type of ["keyDown", "keyUp"]) await page.call("Input.dispatchKeyEvent", { type, key: "Backspace", code: "Backspace", windowsVirtualKeyCode: 8 });
    assert.ok((await page.evaluate<string[]>(rows)).includes("Editor"));
    await page.call("Input.insertText", { text: "Edit" });
    await page.wait(`${rows}.join() === "Editor"`);
    await page.evaluate(`document.activeElement.select()`);
    await page.call("Input.insertText", { text: "Weekend" });
    await new Promise((resolve) => setTimeout(resolve, 700));
    assert.deepEqual([await page.evaluate(rows), await strays(page)], [[], []]);
  });

  it("shows that the connection is lost", async () => {
    const page = await open(address(await made("pi.canvas.board", "Beds")));
    await told(page, "said.menu.length > 3");
    const bar = () => page.evaluate(`document.querySelector("[data-oppi-bar]").getBoundingClientRect().height`);
    assert.equal(await bar(), 0);
    await page.evaluate("loseConnection()");
    await page.wait(`document.querySelector("[data-oppi-bar] [data-connection]")?.checkVisibility() === true`);
    assert.notEqual(await bar(), 0);
  });

  it("gives a widget the base style, which any rule of its own beats, and the app its main button", async () => {
    const html = `<!doctype html><style>h2{font-size:30px}</style><h2>Pack</h2><p>Six things</p><input><button data-main onclick="p.textContent='asked'">Ask</button><p id="p"></p>`;
    const page = await open(address(await widget("Packing", html)));
    await dress(page, DARK);
    await told(page, `said.main?.title === "Ask"`);
    await page.wait(`document.querySelector("iframe[data-oppi-dressed]") !== null`);
    const look = `const of = (each) => getComputedStyle(document.querySelector(each)); return [of("html").backgroundColor, of("p").color, of("p").fontSize, of("h2").fontSize, of("button").display]`;
    assert.deepEqual(await inFrame(page, look), ["rgb(27, 29, 40)", "rgb(200, 208, 240)", "17px", "30px", "none"]);
    await dress(page, LIGHT);
    assert.deepEqual(((await inFrame(page, look)) as string[]).slice(0, 2), ["rgb(244, 243, 239)", "rgb(34, 34, 34)"]);
    await say(page, { kind: "oppi.main" });
    assert.equal(await inFrame(page, `return document.getElementById("p").textContent`), "asked");
    await page.leave();
    assert.deepEqual(page.errors, []);
  });

  it("shows a widget's form controls on its own ground in the dark, under any rule of the widget's", async () => {
    const controls = `<input type="checkbox"><input type="radio"><input><textarea></textarea>`;
    const look = `return [...document.querySelectorAll("input,textarea")].map((each) => { const { mixBlendMode, backgroundColor, borderRadius } = getComputedStyle(each); return [mixBlendMode, backgroundColor, borderRadius]; })`;
    const FILL = "rgb(230, 229, 226)";
    const of = async (html: string, values: object) => {
      const page = await open(address(await widget("Controls", `<!doctype html>${html}`)));
      await dress(page, values);
      await page.wait(`document.querySelector("iframe[data-oppi-dressed]") !== null`);
      return (await inFrame(page, look)) as string[][];
    };
    const [box, radio, field, area] = await of(controls, DARK);
    assert.deepEqual([box![0], radio![0], field, area], ["lighten", "lighten", ["normal", FILL, "8px"], ["normal", FILL, "8px"]]);
    const own = await of(`<style>input{mix-blend-mode:normal;border-radius:3px}</style>${controls}`, DARK);
    assert.deepEqual([own[0]![0], own[2]], ["normal", ["normal", FILL, "3px"]]);
    for (const untouched of [await of(controls, LIGHT), await of(`<style>p{color:${RED}}</style>${controls}`, DARK)]) assert.deepEqual(untouched.map(([blend, ground]) => [blend, ground === FILL]), Array(4).fill(["normal", false]));
  });

  it("leaves a widget with colours of its own as it is in the dark, a drawing too", async () => {
    const own = { style: `<style>.card{background:#fff}p{color:${RED}}</style><p class="card">Three</p>`, svg: `<svg viewBox="0 0 9 9"><path d="M0 0h9v9z"/></svg>`, fill: `<svg><path fill="#222" stroke="currentColor"/></svg>`, table: `<table bgcolor="#eee"><tr><td>1</td></tr></table>`, canvas: `<p>Late</p><script>setTimeout(() => document.body.append(document.createElement("canvas")), 300)</script>` };
    const ours = { words: `<style>.dot{fill:currentColor}</style><svg><circle class="dot" r="4"/></svg>`, names: `<svg fill="none" stroke="var(--app-tint)"><path d="M0 0h9"/></svg><p style="color:var(--app-text)">Two</p>` };
    for (const [name, html] of Object.entries({ ...own, ...ours })) {
      const page = await open(address(await widget(name, `<!doctype html>${html}`)));
      await dress(page, DARK);
      await page.wait(`document.querySelector("iframe[data-oppi-dressed]") !== null`);
      const look = `if (document.readyState !== "complete") await new Promise((resolve) => addEventListener("load", resolve, { once: true }));
        const colors = () => { const { backgroundColor, color } = getComputedStyle(document.documentElement); return backgroundColor + " " + color; };`;
      // One may draw late, so its colours are waited for; the others are judged as they load.
      if (name in own) await inFrame(page, `${look} while (colors() !== "rgba(0, 0, 0, 0) rgb(0, 0, 0)") await new Promise((resolve) => setTimeout(resolve, 20));`);
      else assert.deepEqual([name, await inFrame(page, `${look} return colors();`)], [name, "rgb(27, 29, 40) rgb(200, 208, 240)"]);
    }
  });

  it("takes none of the page's messages from a widget's frame", async () => {
    const page = await open(address(await widget("Hello", HOSTILE)));
    await told(page, `said.title === "Hello"`);
    await dress(page, LIGHT);
    await page.wait(`document.querySelector("iframe[data-oppi-dressed]") !== null`);
    assert.equal(await inFrame(page, "return document.title"), "done");
    const heard = await page.evaluate(`JSON.stringify(heard) + document.documentElement.getAttribute("style")`);
    assert.doesNotMatch(heard as string, /Forged|session\/x|ff0000/);
  });

  it("opens a setting that a project's Settings lead to, one from a place above too", async () => {
    await made("pi.prompt.instructions", "House rules", { text: "Be brief." }, GLOBAL);
    const web = { webPages: changing(true) };
    const phone = await pi.phone(ann, web);
    const page = (id: string) => phone.watch("oppi.place.page", id);
    type Row = { id: string; title: string; push?: string; placeItem?: string };
    const rows = async (id: string, section: string): Promise<Row[]> => (await page(id).until(({ sections }) => sections?.some((each: { id: string }) => each.id === section))).sections.find((each: { id: string }) => each.id === section).rows;
    for (const [section, name, words] of [["instructions", "House rules", "Be brief."], ["tools", undefined, ""]] as const) {
      const row = (await rows(`${project}/settings`, section)).find(({ title, push }) => push?.includes("/setting/") && (name === undefined || title === name))!;
      const [change] = await rows(row.push!, "roam");
      assert.equal(change!.title, "Change it in Pi Roam");
      const { title, path } = await phone.watch("oppi.item", change!.placeItem!, ["file", "page", "dressed"]).until(({ show }) => show === "dressed");
      const opened = await open(path);
      assert.equal((await told(opened, `said.thing === ${JSON.stringify(change!.placeItem)} && said.title !== ""`)).title, title);
      // There to change it, not only to read.
      await opened.wait(`document.querySelector("[data-oppi-thing]").querySelector("textarea,input,[contenteditable=true],[role=switch],button") !== null && document.querySelector("[data-oppi-thing]").innerText.includes(${JSON.stringify(words)})`);
      // Its name is the app's to show, and the button Roam has it in, to change it, goes with it.
      await opened.wait(`document.querySelector("[data-oppi-thing] [data-things-name]")?.checkVisibility() === false`);
      assert.equal(await opened.evaluate(`document.querySelector("[data-things-rename-open]").checkVisibility()`), false);
      assert.deepEqual([await strays(opened), await links(opened)], [[], []]);
      await opened.leave();
      assert.deepEqual(opened.errors, []);
    }
  });

  it("is an ordinary page of Roam's in a browser", async () => {
    const crate = await made("acme.crates.crate", "Crates");
    const page = await open(address(crate), false);
    await page.wait(`document.querySelector("[data-crate]") !== null && !location.search.includes("oppi.mobile.thing")`);
    assert.deepEqual(await page.evaluate(`[document.querySelector("[data-title-bar]") !== null, document.querySelector("[data-oppi-bar]"), document.querySelector("[data-crate] [data-main]").checkVisibility()]`), [true, null, true]);
  });

  it("is one in Roam's own app too, by a link that was copied in the page", async () => {
    const page = await open(`/at/w/${project}/t/${await made("acme.crates.crate", "Crates")}?from=oppi.mobile.thing`);
    await page.wait(`document.querySelector("[data-crate]")?.checkVisibility() === true && !location.search.includes("oppi.mobile.thing")`);
    assert.deepEqual(await page.evaluate(`[document.querySelector("[data-title-bar]") !== null, heard.some(({ kind }) => kind.startsWith("oppi."))]`), [true, false]);
  });
});
