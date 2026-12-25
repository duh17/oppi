// The page "Oppi" in a browser: `PI_ROAM_BROWSER_TESTS=1 CHROMIUM_BIN=… npm test`; else skipped.

import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { type Browser, BROWSER_SKIP } from "@earendil-works/pi-roam/v1/testing";
import { WRITING_GUIDE } from "../phone/writing-guide.ts";
import { certificate, httpsFront, namedFront } from "./front.ts";
import { freePort } from "./port.ts";
import { inviteIn, openPage, otherAdmin, otherOwner, type Pi, pi, scripted, state } from "./setup.ts";

describe("the page Oppi", { skip: BROWSER_SKIP }, () => {
  let its: Pi;
  let gate = 0;
  let front: Awaited<ReturnType<typeof httpsFront>>;
  const pages: Browser[] = [];
  const open = async (options?: Parameters<typeof openPage>[1]) => {
    const page = await openPage(its, options);
    pages.push(page);
    return page;
  };
  before(async () => {
    gate = await freePort();
    its = await pi({ mobile: { port: gate } });
    front = await namedFront(() => gate);
  });
  after(async () => {
    for (const page of pages) await page.close();
    await front?.close();
    await its?.roam.close();
  });
  const has = (words: string) => `document.querySelector('[data-oppi-page]')?.textContent.includes(${JSON.stringify(words)})`;
  /** Everything a code could be left in. */
  const left = (page: Browser) => page.evaluate<string>(`document.documentElement.outerHTML + location.href + document.title + JSON.stringify(history.state) + JSON.stringify({ ...localStorage }) + JSON.stringify({ ...sessionStorage })`);

  it("opens from Pi's Settings, pairs a phone by an address typed in, and keeps the code nowhere", async () => {
    const page = await open({ path: "/-/~settings?app=pi.coding.app" });
    await page.wait(`document.querySelector('[data-oppi-row] a, a[data-oppi-row]') !== null`);
    await page.evaluate(`document.querySelector('[data-oppi-row] a, a[data-oppi-row]').click()`);
    await page.wait(has("Tailscale isn't on this computer."));
    // It can't make a code before there is an address.
    assert.equal(await page.evaluate(`document.querySelector('[data-oppi-new-code]').disabled`), true);
    await page.click("[data-oppi-own]");
    const cert = certificate();
    cert.trust();
    const own = await httpsFront(cert, () => gate);
    await page.type("[data-oppi-address]", own.url);
    await page.enter();
    await page.wait(has("it works only on this computer. Your phone can't reach it."));
    assert.equal(await page.evaluate(`document.querySelector('[data-oppi-new-code]').disabled`), true);
    await own.close();
    await page.evaluate(`document.querySelector('[data-oppi-address]').select()`);
    await page.call("Input.insertText", { text: front.url.replace("https://", "") });
    await page.enter();
    await page.wait(has("Your phone can reach this Pi"));
    await page.wait(`document.querySelector('[data-oppi-new-code]')?.disabled === false`);
    await page.click("[data-oppi-new-code]");
    await page.wait(`document.querySelector('[data-oppi-code] svg') !== null`);
    await page.wait(`/Valid for 9:5\\d/.test(document.querySelector('[data-oppi-left]').textContent)`);
    assert.doesNotMatch(await left(page), /oppi:\/\//);
    // Another tab is not told it.
    const other = await open();
    await other.wait(has("it can't be shown again"));
    assert.doesNotMatch(await left(other), /oppi:\/\//);
    await page.evaluate("void (navigator.clipboard.writeText = async (text) => void (globalThis.copied = text))");
    await page.click("[data-oppi-stuck]");
    await page.click("[data-oppi-link]");
    const link = await page.evaluate<string>("globalThis.copied");
    assert.equal(inviteIn(link).port, front.port);
    assert.equal((await scripted(its, "Ann's iPhone").pair(link)).status, 200);
    await page.wait(has("“Ann's iPhone” is paired."));
    assert.equal(await page.evaluate(`document.querySelector('[data-oppi-code]')`), null);
    await other.leave();
    await page.leave();
    assert.deepEqual([page.errors, other.errors], [[], []]);
  });

  it("asks who waits, is worked by keys alone, and says that an unpaired one is gone", async () => {
    const page = await open();
    await page.wait(has("Ann's iPhone"));
    await page.wait(`document.querySelector('[data-oppi-new-code]')?.disabled === false`);
    const { link } = await its.page(({ pairing, ctx }) => pairing.newCode(ctx));
    const tablet = scripted(its, "Ann's iPad", { showsApprovalCode: true });
    const { json } = await tablet.pair(link);
    await page.wait(has(`Say yes only if your new device shows ${json.approvalCode.slice(0, 3)} ${json.approvalCode.slice(3)}.`));
    await page.evaluate(`document.querySelector('[data-oppi-yes]').focus()`);
    await page.enter();
    await page.wait(`document.querySelector('[data-oppi-waiting]') === null`);
    for (let tries = 0; tries < 100 && (await tablet.poll()) !== 200; tries += 1) await new Promise((resolve) => setTimeout(resolve, 100));
    const row = `[data-oppi-device="Ann's iPad"]`;
    await page.wait(`document.querySelector(${JSON.stringify(row)}) !== null`);
    await page.click(`${row} [data-oppi-rename]`);
    // The field has the focus and all of the name marked: typing replaces it.
    await page.wait(`document.activeElement?.matches('[data-oppi-name]') && document.activeElement.selectionEnd > 0`);
    await page.call("Input.insertText", { text: "Kitchen" });
    await page.enter();
    await page.wait(`document.querySelector('[data-oppi-device="Kitchen"]') !== null`);
    await page.evaluate(`document.querySelector('[data-oppi-device="Kitchen"] [data-oppi-unpair]').focus()`);
    await page.enter();
    await page.wait(`document.querySelector('[data-oppi-unpair-ask]') !== null`);
    // Cancel has the focus: a second press by mistake unpairs nobody.
    await page.enter();
    await page.wait(`document.querySelector('[data-oppi-unpair-ask]') === null`);
    assert.equal((await state(its, "pairing", "devices", (all) => all)).length, 2);
    await page.click(`[data-oppi-device="Kitchen"] [data-oppi-unpair]`);
    await page.wait(`document.querySelector('[data-oppi-unpair-ask]') !== null`);
    await page.evaluate(`[...document.querySelectorAll('[data-oppi-unpair-ask] button')].at(-1).click()`);
    await page.wait(`document.querySelector('[data-oppi-device="Kitchen"]') === null`);
    await page.wait(`document.activeElement?.matches('[data-oppi-devices]')`);
    await page.leave();
    assert.deepEqual(page.errors, []);
  });

  it("shows what agents are told in chats from the phone, and switches it", async () => {
    const page = await open();
    const on = "document.querySelector('[data-oppi-writing-switch]')?.getAttribute('aria-checked')";
    await page.wait(`${on} === "false"`);
    assert.equal(await page.evaluate("document.querySelector('[data-oppi-told]').textContent"), WRITING_GUIDE);
    await page.click("[data-oppi-writing-switch]");
    await page.wait(`${on} === "true"`);
    await page.click("[data-oppi-writing-switch]");
    await page.wait(`${on} === "false"`);
    await page.leave();
    assert.deepEqual(page.errors, []);
  });

  it("turns an extra on in every open page at once, and says when a file decides", async () => {
    const [page, other] = [await open(), await open()];
    const on = (name: string) => `document.querySelector('[data-oppi-extra=${name}][aria-checked=true]') !== null`;
    for (const each of [page, other]) await each.wait(`document.querySelector('[data-oppi-extra=icons]') !== null`);
    assert.deepEqual([await page.evaluate(on("questions")), await page.evaluate(on("icons"))], [false, false]);
    await page.click("[data-oppi-extra=icons]");
    for (const each of [page, other]) await each.wait(on("icons"));
    assert.equal(await other.evaluate(on("questions")), false);
    await its.write("oppi.mobile.icons.json", { off: true });
    for (const each of [page, other]) await each.wait(`!(${on("icons")})`);
    await page.wait(has("Off by your file oppi.mobile.icons.json, until you choose here."));
    await page.click("[data-oppi-extra=icons]");
    await other.wait(has("Chosen here. Your file oppi.mobile.icons.json says off."));
    await other.wait(on("icons"));
    assert.deepEqual([page.errors, other.errors], [[], []]);
  });

  it("loses a code on the screen when Pi Roam starts anew, and says so", async () => {
    const page = await open();
    await page.wait(`document.querySelector('[data-oppi-new-code]')?.disabled === false`);
    await page.click("[data-oppi-new-code]");
    await page.wait(`document.querySelector('[data-oppi-code] svg') !== null`);
    // Here it comes back at another port, so this page stays without it. At the same one the page says that the code is gone.
    await its.roam.restart();
    await page.wait(has("the code is gone from here"));
    assert.equal(await page.evaluate(`document.querySelector('[data-oppi-code]')`), null);
  });

  it("has no row for another owner, and tells one who opens its address why", async () => {
    const bob = await otherOwner(its);
    const settings = await open({ who: bob, path: "/-/~settings?app=pi.coding.app" });
    await settings.wait(`document.querySelector('[data-chrome-plugins-row]') !== null`);
    // Long enough for the row to come, had he one.
    await new Promise((resolve) => setTimeout(resolve, 1000));
    assert.equal(await settings.evaluate(`document.querySelector('[data-oppi-row]')`), null);
    const theirs = await open({ who: bob });
    await theirs.wait(has("So only they can use this page, not the other owners."));
    assert.equal(await theirs.evaluate(`document.querySelector('[data-oppi-connection], [data-oppi-new-code]')`), null);
  });

  it("shows nothing to another Admin, and says why inside the app", async () => {
    const eve = await otherAdmin(its);
    const theirs = await open({ who: eve });
    await theirs.wait(`document.body.textContent.includes("Not available")`);
    assert.equal(await theirs.evaluate(`document.querySelector('[data-oppi-page]')`), null);
    const inside = await open({ provider: "oppi.mobile" });
    await inside.wait(has("Pi Roam's page inside the Oppi app can't."));
    assert.equal(await inside.evaluate(`document.querySelector('[data-oppi-new-code]')`), null);
  });
});
