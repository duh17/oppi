// A run that waits for somebody since two days, in a real browser: every place says so, for one that runs often and for
// one that doesn't. Only when asked for, as `page.test.ts`.

import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { type Browser, BROWSER_SKIP } from "@earendil-works/pi-roam/v1/testing";
import { signedIn } from "./browser.ts";
import { ask } from "./model.ts";
import { HOUR, roam, type Roam, type Schedule } from "./roam.ts";

const HERE = "America/Los_Angeles";

describe("what waits since two days", { skip: BROWSER_SKIP }, () => {
  let r: Roam;
  let browser: Browser;
  let address: (what: string) => string;
  before(async () => {
    r = await roam();
    // Monday, 14 December, 8:00 there: both ask at their time.
    const monday = Date.UTC(2026, 11, 14, 16);
    await r.at(monday - HOUR / 2);
    const both: Schedule[] = [];
    for (const [name, expression] of [["weekly", "0 8 * * 1"], ["hourly", "0 * * * *"]] as const) {
      r.model.plan(name, { code: ask(`What about the ${name}?`) }, { say: "Done." });
      both.push(await r.schedule(name, { trigger: { type: "cron", expression, timeZone: HERE } } as never));
    }
    await r.at(monday);
    for (const each of both) await each.run("waiting");
    // The next hourly one is skipped for it; now it is Wednesday, 10:20.
    await r.at(monday + HOUR);
    await r.at(monday + 2 * 24 * HOUR + 2.34 * HOUR);
    ({ browser } = await signedIn(r));
    await browser.call("Emulation.setTimezoneOverride", { timezoneId: HERE });
    await browser.open(`http://127.0.0.1:${r.server.port}/?app=pi.coding.app`);
    const link = `[...document.querySelectorAll("a")].find((each) => each.textContent.trim() === "Schedules")`;
    await browser.wait(`${link} !== undefined`);
    await browser.evaluate(`${link}.click()`);
    await browser.wait(`location.pathname.endsWith("/-/list")`);
    const list = await browser.evaluate<string>("location.origin + location.pathname");
    address = (what) => list.replace("/-/list", `/-/${what}`);
  });
  after(async () => {
    await browser?.close();
    await r?.close();
  });
  const show = async (what: string, ready: string) => {
    await browser.open(address(what));
    await browser.wait(`document.querySelector(${JSON.stringify(ready)})`);
  };
  /** What there is of `selector`, by its words for a screen reader up to the first comma, and by `more` of it. */
  const all = (selector: string, more = `""`) => browser.evaluate<string[]>(`[...document.querySelectorAll(${JSON.stringify(selector)})].map((each) => (each.getAttribute("aria-label") ?? "").split(",")[0] + ${more})`);
  const waiting = '[data-item][data-state="waiting"]';
  const PHONE = { width: 390, height: 844, phone: true };

  it("is what the list says of both, though the hourly one was skipped since", async () => {
    await show("list", "[data-schedule]");
    assert.deepEqual(await browser.evaluate(`[...document.querySelectorAll("[data-schedule]")].map((row) => row.dataset.schedule + (row.innerText.includes("Waiting for you") && !row.innerText.includes("Skipped")))`), ["hourlytrue", "weeklytrue"]);
  });

  it("stands in the week on each of its days, and its days' names say so; later ones since when", async () => {
    await show("week", waiting);
    const days = ["14T8", "15T0", "16T0"].flatMap((at) => ["hourly", "weekly"].map((name) => `${name} 2026-12-${at}`));
    assert.deepEqual((await all(waiting, `" " + each.dataset.at`)).sort(), days.sort());
    assert.deepEqual(await browser.evaluate(`[...document.querySelectorAll('[role="columnheader"] button')].flatMap((each) => (each.getAttribute("aria-label").endsWith(", Waiting for you") ? [each.dataset.at.slice(8)] : []))`), ["14", "15", "16"]);
    assert.deepEqual(await browser.evaluate(`["14T8", "15T0"].map((at) => document.querySelector('${waiting}[aria-label^="hourly"][data-at="2026-12-' + at + '"]').textContent)`), ["hourly8:00 AM", "hourlysince Mon"]);
    // Not in the line of those that run often, which says what comes.
    assert.deepEqual((await all("[data-calendar-often] [data-fold]", `each.dataset.state`)).slice(0, 2), ["hourlyskipped", "hourlycoming"]);
  });

  it("isn't in the card of those that run often either: as many are in it as its line counts", async () => {
    await show("week", waiting);
    const line = '[data-fold$="/2026-12-14"]';
    assert.match(await browser.evaluate<string>(`document.querySelector('${line}').getAttribute("aria-label")`), /, 1 run,/);
    await browser.click(line);
    await browser.wait(`document.querySelector("[data-calendar-card] [data-item]")`);
    assert.deepEqual(await all("[data-calendar-card] [data-item]", `each.getAttribute("aria-label").split(", ").at(-1)`), ["hourlySkipped"]);
  });

  it("is counted once in the line at the edge, which goes to it on whichever day is shown", async () => {
    const line = `[...document.querySelectorAll("[data-edge]")].map((each) => each.textContent).join()`;
    await show("day", waiting);
    for (const day of ["16", "15"]) {
      await browser.wait(`${line} === "2 above need you" && document.querySelector('${waiting}[data-at="2026-12-${day}T0"]')`);
      if (day === "16") await browser.click('[aria-label="Day before"]');
    }
    await browser.click("[data-edge]");
    await browser.wait(`document.activeElement?.matches('${waiting}[data-at="2026-12-15T0"]') && ${line} === ""`);
  });

  it("is on each of its days in the month, and in none to come", async () => {
    await show("month", waiting);
    assert.deepEqual(await all(waiting, `each.closest("[data-day]").dataset.day.slice(8)`), ["14", "15", "16"].flatMap((day) => [`hourly${day}`, `weekly${day}`]));
  });

  it("has its name in the month where the days are narrow, and with room also since when", async () => {
    await show("month", waiting);
    const lines = (width: number) =>
      browser.size({ width, height: 900, phone: false } as never).then(() =>
        browser.evaluate<string[]>(`new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(() => done([...document.querySelectorAll('[data-day="2026-12-15"] ${waiting}')].map((line) => {
          const [name, time] = line.querySelectorAll(":scope > span:not(:has(svg))");
          return (name.scrollWidth <= name.clientWidth ? name.textContent : "cut") + (time.getBoundingClientRect().top < line.getBoundingClientRect().bottom ? " " + time.textContent : "");
        })))))`));
    for (const width of [720, 1000]) assert.deepEqual(await lines(width), ["hourly", "weekly"], `${width}`);
    assert.deepEqual(await lines(1360), ["hourly since Mon", "weekly since Mon"]);
  });

  it("is said on a phone: in the list, at the top of today, and by a dot on each day", async () => {
    await browser.size(PHONE as never);
    await show("list", "[data-schedules=list] a");
    await browser.wait(`document.body.innerText.split("Waiting for you").length === 3 && !document.body.innerText.includes("Skipped")`);
    const dotted = (days: string, at: string) => browser.evaluate(`[...document.querySelectorAll('${days}')].flatMap((each) => (each.querySelector('i[data-state="waiting"]') ? [each.${at}] : []))`);
    await show("week", waiting);
    assert.deepEqual((await all("[data-item]")).slice(0, 2), ["hourly", "weekly"]);
    assert.deepEqual(await dotted('[aria-label*="December"]', `querySelector("span + span").textContent`), ["14", "15", "16"]);
    await show("month", "[data-cell]");
    await browser.wait(`document.querySelector('i[data-state="waiting"]')`);
    assert.deepEqual(await dotted("[data-day]", "dataset.day.slice(8)"), ["14", "15", "16"]);
    assert.deepEqual(browser.errors, []);
  });
});
