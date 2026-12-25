// "Open in Oppi…" on Pi Roam's own page, in a browser: `PI_ROAM_BROWSER_TESTS=1 CHROMIUM_BIN=… npm test`; else skipped.
// With OPPI_SHOTS=<folder> it leaves pictures there.

import assert from "node:assert/strict";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import { Person, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { type Browser, BROWSER_SKIP } from "@earendil-works/pi-roam/v1/testing";
import { GLOBAL } from "./roam.ts";
import { freePort } from "./port.ts";
import { openPage, oppiPair, otherOwner, type Pi, pi, scripted, wait } from "./setup.ts";

describe("Open in Oppi…", { skip: BROWSER_SKIP }, () => {
  let its: Pi;
  const pages: Browser[] = [];
  const id: Record<string, string> = {};
  const open = async (path: string) => {
    const page = await openPage(its, { path });
    pages.push(page);
    return page;
  };
  before(async () => {
    its = await pi({ mobile: { url: "https://pi.example:8443", port: await freePort() } });
    await its.roam.as(its.ann, async (ctx) => withTicks(await ctx.get(Person, { person: its.ann.person }), "rename")?.renamePerson({ name: "Ann" }, ctx));
    const make = async (name: string, inside: string, kind: string, input: object) => (id[name] = (await its.roam.at(its.ann, inside, (held, ctx) => held.makeWorkspace({ kind, name, input }, ctx))).workspace);
    await make("Orchard", GLOBAL, Project.name, { folder: its.roam.server.home });
    await make("Pruning", id.Orchard!, SessionWorkspace.name, {});
    for (const [name, inside] of [["Rows", "Orchard"], ["Cuts", "Pruning"]] as const)
      id[name] = (await its.roam.at(its.ann, id[inside]!, (held, ctx) => held.makeThing({ kind: "pi.canvas.board", name, input: {} }, ctx))).thing;
  });
  after(async () => {
    for (const page of pages) await page.close();
    await its?.roam.close();
  });
  const ITEMS = "[...document.querySelectorAll('[role=menuitem]')]";
  const SHEET = "document.querySelector('[data-oppi-open-in]')";
  /** The words of the menu of the sidebar's row `key`, which stays open. */
  const menu = async (page: Browser, key: string): Promise<string[]> => {
    const row = `document.querySelector('[data-coding-row="${key}"]')`;
    await page.wait(`${row} !== null`);
    await page.evaluate(`${row}.closest('[class*=rail_line]').querySelector('[data-coding-more]').click()`);
    await page.wait(`${ITEMS}.length > 0`);
    return page.evaluate(`${ITEMS}.map((each) => each.textContent)`);
  };
  /** What the command menu offers for "Oppi", which stays open. */
  const offered = async (page: Browser): Promise<string[]> => {
    await page.evaluate("dispatchEvent(new KeyboardEvent('keydown', { key: 'k', code: 'KeyK', metaKey: true, bubbles: true }))");
    await page.wait("document.querySelector('[role=combobox], [role=dialog] input') !== null");
    await page.call("Input.insertText", { text: "Open in Oppi" });
    await wait(500);
    return page.evaluate("[...document.querySelectorAll('[role=option]')].map((each) => each.textContent)");
  };
  const picture = async (page: Browser, name: string) => {
    if (process.env.OPPI_SHOTS === undefined) return;
    await wait(600);
    const { data } = (await page.call("Page.captureScreenshot", { format: "png" })) as { data: string };
    writeFileSync(join(process.env.OPPI_SHOTS, `${name}.png`), Buffer.from(data, "base64"));
  };
  const chatPath = (piece = "") => `/at/w/${id.Pruning}${piece}?app=pi.coding.app`;

  it("isn't there while no phone is paired, and comes to the open page once one is", async () => {
    const page = await open(chatPath());
    assert.ok(!(await menu(page, id.Pruning!)).some((each) => each.includes("Oppi")));
    await page.escape();
    await page.wait(`${ITEMS}.length === 0`);
    assert.equal((await scripted(its, "Ann's iPhone").pair((await oppiPair(its)).url)).status, 200);
    let words: string[] = [];
    for (let tries = 0; tries < 20 && !words.includes("Open in Oppi…"); tries += 1) {
      await wait(100);
      words = await menu(page, id.Pruning!);
      if (words.includes("Open in Oppi…")) break;
      await page.escape();
      await page.wait(`${ITEMS}.length === 0`);
    }
    assert.ok(words.includes("Open in Oppi…"), words.join());
    await picture(page, "open-in-oppi-menu");
  });

  it("shows a chat's link from its row's menu, to scan and to copy, and a project has none", async () => {
    const page = await open(chatPath());
    assert.ok(!(await menu(page, id.Orchard!)).some((each) => each.includes("Oppi")));
    await page.escape();
    await page.wait(`${ITEMS}.length === 0`);
    await menu(page, id.Pruning!);
    await page.evaluate(`${ITEMS}.find((each) => each.textContent === "Open in Oppi…").click()`);
    await page.wait(`${SHEET}?.querySelector('svg') != null`);
    const link = `oppi://session/${id.Pruning}?server=${its.roam.fingerprint()}`;
    assert.equal(await page.evaluate(`${SHEET}.dataset.oppiOpenIn`), link);
    assert.ok(await page.evaluate(`document.body.textContent.includes("Open “Pruning” in Oppi")`));
    await page.evaluate("void (navigator.clipboard.writeText = async (text) => void (globalThis.copied = text))");
    await page.click("[data-oppi-link]");
    await page.wait(`globalThis.copied === ${JSON.stringify(link)}`);
    await picture(page, "open-in-oppi-chat");
    await page.escape();
    await page.wait(`${SHEET} === null`);
    await page.leave();
    assert.deepEqual(page.errors, []);
  });

  it("is not available by its address to another owner, whom no phone here acts as", async () => {
    const page = await openPage(its, { path: `/?modal=oppi.mobile.open-in/chat/${id.Pruning}`, who: await otherOwner(its) });
    pages.push(page);
    await page.wait("document.querySelector('[data-sheet-frame]')?.textContent.includes('Not available')");
    assert.deepEqual(await page.evaluate(`[${SHEET}, document.querySelector('[data-sheet-frame]').textContent.includes("Pruning")]`), [null, false]);
  });

  for (const [what, path, name] of [
    ["a board of a project", () => `/at/w/${id.Orchard}/t/${id.Rows}?app=pi.coding.app`, "Rows"],
    ["a board open beside its chat", () => chatPath(`/-/~thing/${id.Cuts}`), "Cuts"],
  ] as const)
    it(`offers it in the command menu for ${what}`, async () => {
      const page = await open(path());
      await page.wait("document.querySelector('[data-canvas-surface]') !== null");
      const options = await offered(page);
      assert.ok(options.some((each) => each.includes("Open in Oppi…")), options.join());
      await page.evaluate(`[...document.querySelectorAll('[role=option]')].find((each) => each.textContent.includes("Open in Oppi…")).click()`);
      await page.wait(`${SHEET}?.querySelector('svg') != null`);
      assert.equal(await page.evaluate(`${SHEET}.dataset.oppiOpenIn`), `oppi://thing/${id[name]}?server=${its.roam.fingerprint()}`);
      await picture(page, `open-in-oppi-${name}`);
    });
});
