// What another plugin adds to a thing's page in the app, and that nothing of it is anywhere else:
// `PI_ROAM_BROWSER_TESTS=1 CHROMIUM_BIN=… npm test`; else skipped.

import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { type Browser, BROWSER_SKIP, DESKTOP, PHONE } from "@earendil-works/pi-roam/v1/testing";
import { chat, openPage, type Pi, pi } from "./setup.ts";

const APP = `if (self === top) { globalThis.heard = []; globalThis.webkit = { messageHandlers: { piHost: { postMessage: (message) => heard.push(message) } } }; }`;
/** The width of an outline nobody set. */
const NONE = "3px";
const said = `heard.findLast(({ kind }) => kind === "oppi.page")`;

describe("what a plugin adds to a thing's page", { skip: BROWSER_SKIP }, () => {
  let its: Pi;
  let place = "";
  let crate = "";
  const pages: Browser[] = [];
  const made = async (kind: string, name: string) => (await its.roam.at(its.ann, place, (held, ctx) => held.makeThing({ kind, name, input: {} }, ctx))).thing;
  before(async () => {
    its = await pi({}, "crates", "trellis");
    place = (await chat(its, "Garden", [])).project;
    crate = await made("acme.crates.crate", "Crates");
  });
  after(async () => {
    for (const page of pages) await page.close();
    await its?.roam.close();
  });

  const open = async (path: string, app = true) => {
    const page = await openPage(its, { path: "/_pi-roam/signed-in", size: app ? PHONE : DESKTOP, provider: "oppi.mobile" });
    pages.push(page);
    if (app) await page.call("Page.addScriptToEvaluateOnNewDocument", { source: APP });
    await page.open(`http://127.0.0.1:${its.roam.server.port}${path}`);
    await page.wait(`document.querySelector("[data-crate]") !== null`);
    return page;
  };
  const say = (page: Browser, message: object) => page.evaluate(`void dispatchEvent(new CustomEvent("pi-host", { detail: ${JSON.stringify(message)} }))`);
  const dress = (page: Browser, values: object) => say(page, { kind: "oppi.dress", version: 1, values });
  const vine = (name: string) => `document.querySelector("[data-vine]")?.dataset.${name}`;
  const outlines = `["[data-crate]", "body"].map((each) => document.querySelector(each)).map((each) => each && getComputedStyle(each).outlineWidth)`;

  it("shows its part and style with a thing of that kind, and tells it what the app says, checked", async () => {
    const page = await open(`/at/w/${place}/t/${crate}?app=oppi.mobile.thing`);
    await page.wait(`${vine("vine")} === ${JSON.stringify(crate)}`);
    assert.equal(await page.evaluate(vine("only")), "undefined");
    for (const [given, taken] of [[true, "true"], ["true", "undefined"], [false, "false"], [1, "undefined"]] as const) {
      await dress(page, { pencilOnly: given });
      await page.wait(`${vine("only")} === ${JSON.stringify(taken)}`);
      assert.equal(await page.evaluate(`document.documentElement.getAttribute("style").includes("pencilOnly")`), false);
    }
    for (const gesture of ["doubleTap", "hover", undefined, ["squeeze"], "squeeze", "twoFingerTap"]) await say(page, { kind: "oppi.pencil", gesture });
    // It runs a command of the thing's own, and learns when there is none.
    await page.wait(`${vine("gestures")} === "doubleTap true;squeeze false;twoFingerTap true;"`);
    await page.wait(`document.querySelector("[data-crate]").dataset.weighed === "2"`);
    // Its own command stands in the app's menu and runs from there. The one it says the page shows, just run, does not.
    await page.wait(`${said}.menu.some(({ title }) => title === "Climb")`);
    assert.equal((await page.evaluate<{ title: string }[]>(`${said}.menu`)).some(({ title }) => title === "Weigh"), false);
    await say(page, { kind: "oppi.run", id: (await page.evaluate<{ id: string; title: string }[]>(`${said}.menu`)).find(({ title }) => title === "Climb")!.id });
    await page.wait(`${vine("climbed")} === "1"`);
    // One that throws is gone, and the thing is there. A style for another kind isn't.
    assert.deepEqual(await page.evaluate(`[document.querySelector("[data-crate]").checkVisibility(), ...${outlines}]`), [true, "7px", NONE]);
    const board = await made("pi.canvas.board", "Beds");
    await page.evaluate(`crates.navigate(${JSON.stringify(`/at/w/${place}/t/${board}`)})`);
    // Its style, and the canvas's own (`canvas/`).
    await page.wait(`${said}.thing === ${JSON.stringify(board)} && JSON.stringify(${outlines}) === '[null,"9px"]'`);
    assert.deepEqual(await page.evaluate(`[document.querySelector("[data-vine]"), document.adoptedStyleSheets.length]`), [null, 2]);
    assert.equal((await page.evaluate<{ title: string }[]>(`${said}.menu`)).some(({ title }) => title === "Climb"), false);
  });

  it("shows none of it in a browser, nor in an app of Roam's own", async () => {
    for (const [path, app] of [[`/at/w/${place}/t/${crate}`, false], [`/at/w/${place}/t/${crate}?app=oppi.mobile.thing`, false], [`/at/w/${place}/t/${crate}`, true]] as const) {
      const page = await open(path, app);
      await dress(page, { pencilOnly: true });
      await say(page, { kind: "oppi.pencil", gesture: "doubleTap" });
      await new Promise((resolve) => setTimeout(resolve, 500));
      assert.deepEqual(await page.evaluate(`[document.querySelector("[data-vine]"), document.adoptedStyleSheets.length, document.querySelector("[data-crate]").dataset.weighed, ...${outlines}]`), [null, 0, "0", NONE, NONE], path);
    }
  });
});
