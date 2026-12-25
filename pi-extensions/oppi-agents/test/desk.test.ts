// What the plugin adds to Roam's own pages, over its own server in a real browser: the pictures in the sidebar's rows and
// the cards in a chat. Only when asked for, as `page.test.ts`.
//
// The first test is also the alarm for a Roam update that moves the row or its look: the pictures would go, or Pin.

import assert from "node:assert/strict";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import { BACKGROUND_CONTEXT as context, PI_WORKSPACE } from "@earendil-works/pi-roam/v1";
import { Browser, BROWSER_SKIP, person } from "@earendil-works/pi-roam/v1/testing";
import { Faces } from "../faces.ts";
import { drawPictures } from "./page-pictures.ts";
import { signIn } from "./page-roam.ts";
import { eventually, roam, type Roam } from "./roam.ts";

const q = JSON.stringify;
const FACE = "[data-agent-face]";
const ID = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-/;

describe("Roam's own pages", { skip: BROWSER_SKIP }, () => {
  let r: Roam;
  let browser: Browser;
  let [desk, orchard, foreman, grower, plain] = ["", "", "", "", ""];
  before(async () => {
    r = await roam({ plugins: ["row"] });
    browser = await Browser.start();
    const pictures = await drawPictures(browser);
    mkdirSync(join(r.folder, "pictures"));
    for (const name of ["gardener", "grafter"]) writeFileSync(join(r.folder, "pictures", `${name}.webp`), pictures[name]!.bytes);
    r.write({ foreman: { entry: { picture: "gardener.webp" } }, grower: { entry: { picture: "grafter.webp" } } });
    [desk, orchard] = [await r.project("Desk"), await r.project("Orchard")];
    foreman = await r.start("foreman", desk, "foreman-begins", { about: "Morning" });
    await r.editor(orchard, foreman);
    grower = (await r.run(foreman, `return await tools.oppi__agents__agents__start(${q({ agent: "Grower", project: orchard, title: "stamps", task: "Fix them." })})`)).session;
    plain = await r.place(orchard, async (place, ctx) => (await place.makeWorkspace({ kind: "pi.sessions.session", name: "Plain", input: { model: { ...(await r.mainModel(foreman)), thinking: "off" } } }, ctx)).workspace as string);
    await signIn(browser, r.server, r.ann);
    // The words of an error, which the browser's own list doesn't have.
    await browser.call("Page.addScriptToEvaluateOnNewDocument", { source: "globalThis.said = []; const say = console.error; console.error = (...all) => { said.push(all.map((each) => String(each?.error?.message ?? each?.error ?? each)).join(' ')); say(...all); };" });
    // A narrow one has another menu.
    await browser.size({ width: 1200, height: 800, phone: false });
    const pi = await r.place(PI_WORKSPACE, async (at) => at.info.value.workspace as string);
    await browser.open(`http://127.0.0.1:${r.server.port}/w/${pi}/${desk}/${foreman}?app=pi.coding.app`);
    await there(row(foreman));
    await browser.evaluate(`document.querySelector('[data-coding-fold=${q(orchard)}][aria-expanded=false]')?.click()`);
    await there(row(grower));
  });
  after(async () => {
    await browser?.close();
    await r?.close();
  });
  const row = (session: string) => `[data-coding-row=${q(session)}]`;
  const there = (selector: string) => eventually(`${selector} on the page`, () => browser.evaluate<boolean>(`document.querySelector(${q(selector)}) !== null`));
  /** The agent whose picture is in the row of `session`, below `within`. */
  const faceOf = (session: string, within = "") => browser.evaluate<string | null>(`document.querySelector(${q(`${within} ${row(session)}`)})?.parentElement.querySelector(${q(FACE)})?.dataset.agentFace ?? null`);
  const face = (session: string, name: string | null, within?: string) => eventually(`${name} in its row`, async () => (await faceOf(session, within)) === name);
  const menu = async (session: string) => {
    await browser.evaluate(`document.querySelector(${q(row(session))}).closest('div').querySelector('[data-coding-more]').click()`);
    await there("[data-coding-menu] [role=menuitem]");
    return browser.evaluate<string[]>("[...document.querySelectorAll('[data-coding-menu] [role=menuitem]')].map((item) => item.textContent)");
  };
  /** How the row of `session` is built: its elements and their classes, without words, a time among them. */
  const built = (session: string) => browser.evaluate<string>(`(() => { const line = document.querySelector(${q(row(session))})?.closest("div"); return line == null ? "" : [line, ...line.querySelectorAll("*")].map((each) => each.tagName + "." + (each.getAttribute("class") ?? "")).join(" "); })()`);

  it("shows each agent's picture in its session's row, whose menu, Pin and all, stays Roam's, and leaves other rows alone", async () => {
    await face(foreman, "foreman");
    await face(grower, "grower");
    assert.equal(await faceOf(plain), null);
    // The name stands beside it: read out, it would be said twice.
    assert.deepEqual(await browser.evaluate(`(({ alt, ariaHidden }) => [alt, ariaHidden])(document.querySelector(${q(FACE)}))`), ["", "true"]);
    // Drawn, not empty, and still.
    assert.match(await browser.evaluate(`document.querySelector(${q(FACE)}).src`), /^data:image\/png/);
    const items = await menu(grower);
    assert.deepEqual(["Pin", "Rename", "Archive"].filter((item) => !items.includes(item)), []);
    await browser.evaluate("[...document.querySelectorAll('[data-coding-menu] [role=menuitem]')].find((item) => item.textContent === 'Pin').click()");
    await face(grower, "grower", "[data-coding-pinned]");
    assert.ok((await menu(grower)).includes("Unpin"));
    await browser.evaluate("[...document.querySelectorAll('[data-coding-menu] [role=menuitem]')].find((item) => item.textContent === 'Unpin').click()");
    await face(grower, "grower", "[data-coding-places]");
  });

  it("follows a new session and a changed picture while the page is open", async () => {
    const taster = await r.starting(foreman, "Grower", orchard, "later").then(({ session }) => session as string);
    await face(taster, "grower");
    const src = () => browser.evaluate<string>(`document.querySelector(${q(row(taster))}).parentElement.querySelector(${q(FACE)}).src`);
    const before = await src();
    r.write({ foreman: { entry: { picture: "gardener.webp" } }, grower: { entry: { picture: "gardener.webp" } } });
    await eventually("the other picture", async () => (await src()) !== before);
  });

  it("leaves the row to another plugin that replaces it, and to Roam while it is off itself", async () => {
    const before = await built(plain);
    assert.notEqual(before, "");
    await r.switched(true, "zz.row");
    await there("[data-their-row]");
    await eventually("theirs alone", () => browser.evaluate<boolean>(`document.querySelector(${q(FACE)}) === null`));
    await r.switched(false, "zz.row");
    await face(foreman, "foreman");
    await r.switched(false);
    await face(foreman, null);
    assert.ok((await menu(foreman)).includes("Pin"));
    await eventually("the plain row as it was", async () => (await built(plain)) === before);
    await r.switched(true);
    await face(foreman, "foreman");
  });

  it("tells whoever may start no agent of none of them", async () => {
    const ben = await person(r.server, { name: "Ben", in: [orchard as never], role: "viewer" } as never, context);
    const seen = async (by = ben) => r.as(by, async (ctx) => { const faces = await ctx.get(Faces, {}); return eventually("the faces", () => faces.rows.value ?? undefined); });
    assert.deepEqual(await seen(), { agents: [], sessions: [] });
    assert.ok((await seen(r.ann)).sessions.some(({ session }) => session === grower));
    await assert.rejects(r.as(ben, async (ctx) => (await ctx.get(Faces, {})).picture({ agent: "grower" }, ctx)), /no such picture/);
  });

  it("shows a start and its report as cards that open the session, with no id in sight, though the model has it", async () => {
    await there("[data-agents-report]");
    await there("[data-agent-started]");
    const chat = await browser.evaluate<string>("document.querySelector('main, [role=main]')?.innerText ?? document.body.innerText");
    assert.match(chat, /Grower: stamps/);
    assert.match(chat, /Started in a session of its own/);
    assert.doesNotMatch(chat, ID);
    // The card may stand there before the model is asked.
    await eventually("the model told", () => r.model.of("foreman-begins").some(({ messages }) => messages.some((message) => message.includes(`“Grower: stamps” (session ${grower}) is done`))));
    await browser.evaluate("document.querySelector('[data-agent-started] a').click()");
    await browser.wait(`location.pathname.includes(${q(grower)})`);
    // Roam's word for the moment in which another plugin's row had come and ours hadn't stepped aside.
    const said = await browser.evaluate<string[]>("said");
    assert.equal(said.length, 1);
    assert.match(said[0]!, /rail-row-view" is contributed twice/);
    assert.deepEqual(r.errors(), []);
  });
});
