// The calendar in a real browser: press, keys, and a new schedule at a time. Only when asked for, as `page.test.ts`.

import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { type Browser, BROWSER_SKIP } from "@earendil-works/pi-roam/v1/testing";
import { signedIn } from "./browser.ts";
import { ask } from "./model.ts";
import { eventually, gate, HOUR, roam, type Roam, type Schedule } from "./roam.ts";

const HERE = "America/Los_Angeles";
const daily = (expression: string) => ({ trigger: { type: "cron", expression, timeZone: HERE } }) as never;

describe("the calendar's page", { skip: BROWSER_SKIP }, () => {
  let r: Roam;
  let browser: Browser;
  let often: Schedule;
  let pears: Schedule;
  /** The address of all schedules, showing `what`. */
  let address: (what: string) => string;
  before(async () => {
    r = await roam();
    // One that fails there on Wednesday, 16 December, after two hours, at 1:00 at night; then it is 10:20 in the morning.
    await r.at(Date.UTC(2026, 11, 16, 7));
    const failing = gate();
    r.model.plan("broken", { fail: "Overloaded", until: failing.until });
    const broken = await r.schedule("broken", daily("0 12 1 1 *"));
    await broken.held((held, ctx) => held.runNow({ request: "night" }, ctx));
    await broken.run("working");
    await r.at(Date.UTC(2026, 11, 16, 9));
    failing.open();
    await broken.run("failed");
    await r.at(Date.UTC(2026, 11, 16, 18, 20));
    r.model.plan("pears", { say: "Row 2 first: the pears are ready." });
    pears = await r.schedule("pears", daily("30 15 * * *"));
    await pears.held((held, ctx) => held.runNow({ request: "now" }, ctx));
    await pears.run("done");
    often = await r.schedule("often", daily("*/15 * * * *"));
    ({ browser } = await signedIn(r));
    await browser.call("Emulation.setTimezoneOverride", { timezoneId: HERE });
    await browser.open(`http://127.0.0.1:${r.server.port}/?app=pi.coding.app`);
    const link = `[...document.querySelectorAll("a")].find((each) => each.textContent.trim() === "Schedules")`;
    await browser.wait(`${link} !== undefined`);
    await browser.evaluate(`${link}.click()`);
    await browser.wait(`location.pathname.endsWith("/-/list")`);
    const list = await browser.evaluate<string>("location.href");
    address = (what) => list.replace("/-/list", `/-/${what}`);
  });
  after(async () => {
    await browser?.close();
    await r?.close();
  });
  const show = async (what: string) => {
    await browser.open(address(what));
    await browser.wait(`document.querySelector("[data-item]")`);
  };
  const hold = (key: string, times: number, code = key) =>
    Promise.all(Array.from({ length: times }, (_, count) => browser.call("Input.dispatchKeyEvent", { type: "keyDown", key, code, autoRepeat: count > 0 }))).then(() => browser.call("Input.dispatchKeyEvent", { type: "keyUp", key, code }));
  const press = (key: string, code = key) => hold(key, 1, code);
  const focused = (what: string) => browser.evaluate<string>(`document.activeElement?.getAttribute(${JSON.stringify(what)}) ?? ""`);
  /** The focus is on that hour, or on the run `name` in it. */
  const stands = (hour: string, name = "New schedule") => browser.wait(`document.activeElement?.matches('[data-stop][data-at="${hour}"][aria-label^="${name}"]')`);
  // Intl puts thin spaces around the dash.
  const titled = (days: string) => browser.wait(`document.querySelector("[data-calendar-title]")?.textContent.replace(/\\s/g, " ") === ${JSON.stringify(`December ${days}, 2026`)}`);
  const card = "[data-calendar-card]";

  it("is a week first, stays what it was over a reload, and Back leads out of it", async () => {
    await browser.open(address("list"));
    await browser.click(`[aria-label="Show as"] button:nth-child(2)`);
    await browser.wait(`document.querySelector("[data-schedules-calendar]")?.dataset.schedulesCalendar === "week"`);
    await titled("13 – 19");
    await browser.click(`[aria-label="Week after"]`);
    await browser.wait(`location.pathname.endsWith("/week/2026-12-23")`);
    await browser.reload();
    await titled("20 – 26");
    await browser.back();
    await titled("13 – 19");
    await browser.back();
    await browser.wait(`document.querySelector("[data-schedules]")?.dataset.schedules === "list"`);
  });

  it("shows what came of a run on a press, and gives the focus back", async () => {
    await show("week");
    const run = `[data-item][data-state="done"]`;
    assert.match(await browser.evaluate<string>(`document.querySelector(${JSON.stringify(run)}).getAttribute("aria-label")`), /^pears, Orchard 2, Wednesday, December 16, 2026.*, Done$/);
    await browser.click(run);
    await browser.wait(`document.querySelector("${card}")?.innerText.includes("Row 2 first")`);
    await browser.wait(`["Open session", "Run again", "Show schedule"].every((words) => document.querySelector("${card}").innerText.includes(words))`);
    await browser.escape();
    await browser.wait(`document.querySelector("${card}") === null`);
    assert.equal(await focused("data-state"), "done");
  });

  it("is gone through with the arrows: from run to run, and by the hour where there is none", async () => {
    await show("week");
    await press("t", "KeyT");
    await stands("2026-12-16T10", "pears");
    await press("ArrowDown");
    await stands("2026-12-16T11");
    await press("ArrowUp");
    await stands("2026-12-16T10", "pears");
    for (const hour of [11, 12, 13, 14]) {
      await press("ArrowDown");
      await stands(`2026-12-16T${hour}`);
    }
    await press("ArrowDown");
    await stands("2026-12-16T15", "pears");
    // Over the end of the week, where the runs come a moment later.
    for (const day of [17, 18, 19, 20]) {
      await press("ArrowRight");
      await stands(`2026-12-${day}T15`, "pears");
    }
    await browser.wait(`location.pathname.endsWith("/week/2026-12-20")`);
    await press("PageDown");
    await stands("2026-12-27T15", "pears");
    await press("ArrowUp");
    await stands("2026-12-27T14");
    assert.match(await focused("aria-label"), /^New schedule, Sunday, December 27, 2026 at 2:00/);
    await browser.enter();
    await browser.wait(`document.querySelector("#schedule-once")?.value === "2026-12-27T14:00"`);
    await browser.escape();
  });

  it("is two grids to a screen reader, each with one place for Tab, which stays where the keys were", async () => {
    await show("week");
    const tabs = () => browser.evaluate<string[]>(`[...document.querySelectorAll('[data-calendar-scroller] [role="grid"]')].map((grid) => [...grid.querySelectorAll("button")].filter((each) => each.tabIndex === 0).map((each) => each.getAttribute("aria-label")).join("; "))`);
    const [above, hours] = await tabs();
    assert.match(above!, /^Open Wednesday, December 16$/);
    assert.ok(await browser.evaluate(`document.querySelector('[aria-label="Open Tuesday, December 15, Failed"]') !== null`));
    assert.match(hours!, /^pears, [^;]+$/);
    assert.equal(await browser.evaluate(`[...document.querySelectorAll('[data-calendar-scroller] [role="grid"]')].every((grid) => [...grid.querySelectorAll("button")].every((each) => each.closest('[role="gridcell"], [role="columnheader"]')?.parentElement.closest('[role="row"]')?.closest('[role="grid"]') === grid))`), true);
    await browser.evaluate(`document.querySelector('[data-at="2026-12-16"]').focus()`);
    await press("ArrowDown");
    await browser.wait(`document.activeElement?.getAttribute("aria-label")?.startsWith("often, ")`);
    await press("ArrowRight");
    await browser.wait(`document.activeElement?.dataset.at === "2026-12-17"`);
    assert.match((await tabs())[0]!, /^often, .*December 17, 2026, 96 to come$/);
    // On into the hours.
    await press("ArrowDown");
    await stands("2026-12-17T10");
  });

  it("opens at the server's now in a browser whose clock says shortly before midnight", { timeout: 60_000 }, async () => {
    const clock = new Date(2026, 11, 27, 23, 57).getTime();
    const source = `{ const ahead = ${clock} - Date.now(); Date = class extends Date { constructor(...given) { super(...(given.length === 0 ? [Date.now()] : given)); } static now() { return super.now() + ahead; } }; }`;
    const { identifier } = (await browser.call("Page.addScriptToEvaluateOnNewDocument", { source })) as { identifier: string };
    try {
      await show("week");
      await browser.wait(`[...document.querySelectorAll("[data-edge]")].map((each) => each.textContent).join() === "1 below needs you"`);
    } finally {
      await browser.call("Page.removeScriptToEvaluateOnNewDocument", { identifier });
    }
  });

  it("says once what needs somebody out of sight, and goes to where it began", { timeout: 60_000 }, async () => {
    const lines = `[...document.querySelectorAll("[data-edge]")].map((each) => each.textContent).join()`;
    const at = (hour: string) => browser.wait(`document.activeElement?.matches('[data-state="failed"][data-at="${hour}"]') && ${lines} === ""`);
    await show("week");
    await browser.wait(`${lines} === "1 below needs you"`);
    await browser.click("[data-edge]");
    await at("2026-12-15T23");
    // On the next day it goes on from midnight.
    await show("day");
    await browser.wait(`${lines} === "1 above needs you"`);
    await browser.click("[data-edge]");
    await at("2026-12-16T0");
    // It has ended, so nothing goes on "since".
    assert.match(await browser.evaluate<string>("document.activeElement.textContent"), /failedTue 11:00\sPM$/);
  });

  it("turns to the next month from every day a month shows, and one held key is one step for Back", async () => {
    await show("month/2026-12-01");
    const month = (name: string) => browser.wait(`document.querySelector("[data-calendar-title]")?.textContent === ${JSON.stringify(name)}`);
    await press("PageDown");
    await month("January 2027");
    await press("PageUp");
    await month("December 2026");
    // From a day of January that December shows.
    await browser.evaluate(`document.querySelector('[data-cell="2027-01-01"]').focus()`);
    await press("PageDown");
    await month("January 2027");
    const steps = await browser.evaluate<number>("history.length");
    await hold("PageDown", 30);
    await month("July 2029");
    assert.equal(await browser.evaluate("history.length"), steps + 1);
    await browser.back();
    await month("January 2027");
  });

  it("has one request out at a time, and then asks for the newest range only", async () => {
    await show("month/2026-12-01");
    // What goes out and what comes back, as the browser has it.
    await browser.evaluate(`{
      const counts = (window.counts = { asked: 0, out: 0, most: 0 });
      const has = (data, words) => (typeof data === "string" ? data : new TextDecoder().decode(data)).includes(words);
      const { send } = WebSocket.prototype;
      WebSocket.prototype.send = function (data) {
        if (!this.counted) this.addEventListener("message", (event) => has(event.data, '"folds":') && (counts.out -= 1));
        this.counted = true;
        if (has(data, '{"days":')) {
          counts.asked += 1;
          counts.out += 1;
          // The page may ask again while the answer before is still being handed round.
          setTimeout(() => (counts.most = Math.max(counts.most, counts.out)));
        }
        return send.call(this, data);
      };
    }`);
    await hold("PageDown", 30);
    await browser.wait(`document.querySelector("[data-calendar-title]")?.textContent === "June 2029" && document.querySelector('[data-day="2029-06-20"] [data-fold], [data-day="2029-06-20"] [data-calendar-rest]')`);
    const { asked, out, most } = await browser.evaluate<{ asked: number; out: number; most: number }>("window.counts");
    assert.deepEqual([most, out], [1, 0], `${asked} requests`);
  });

  it("makes a schedule for once at the quarter hour that was pressed, and none in the past", async () => {
    await show("day");
    const cell = (hour: number) => `[data-cell="2026-12-16T${hour}"]`;
    await browser.evaluate(`document.querySelector('${cell(9)}').click()`);
    assert.equal(await browser.evaluate(`document.querySelector('${cell(9)}').getAttribute("aria-disabled")`), "true");
    assert.equal(await browser.evaluate(`document.querySelector("[data-schedule-form]")`), null);
    // A little below its middle: half past.
    const { x, y, width, height } = await browser.box(cell(12));
    for (const type of ["mousePressed", "mouseReleased"]) await browser.call("Input.dispatchMouseEvent", { type, x: x + width / 2, y: y + height * 0.6, button: "left", clickCount: 1 });
    await browser.wait(`document.querySelector("#schedule-once")?.value === "2026-12-16T12:30"`);
  });

  it("shows a run of a folded day as it goes on, not as it was when it was opened", async () => {
    const held = gate();
    r.model.plan("often", { say: "Two new orders.", until: held.until });
    await often.held((each, ctx) => each.runNow({ request: "slow" }, ctx));
    await often.run("working");
    await show("week");
    await browser.click(`[data-calendar-often="often"] button`);
    const row = `[...document.querySelectorAll("${card} [data-item]")].find((each) => each.getAttribute("aria-label").endsWith("Working"))`;
    await browser.wait(`${row} !== undefined`);
    await browser.evaluate(`${row}.click()`);
    await browser.wait(`document.querySelector("${card}").innerText.includes("Working for")`);
    held.open();
    await often.run("done");
    await browser.wait(`["Two new orders.", "Run again"].every((words) => document.querySelector("${card}").innerText.includes(words))`);
    await browser.escape();
  });

  it("folds one that runs often into a line a day, and pauses it from there", async () => {
    await show("week");
    const line = `[data-calendar-often="often"]`;
    assert.equal(await browser.evaluate(`document.querySelectorAll('${line} button').length`), 4);
    await browser.click(`${line} button`);
    await browser.wait(`document.querySelector("${card}")?.innerText.includes("to come, the next at")`);
    const pause = `[...document.querySelectorAll("${card} button")].find((each) => each.textContent === "Pause")`;
    await browser.wait(`${pause} !== undefined`);
    await browser.evaluate(`${pause}.click()`);
    await eventually("it paused", async () => (await r.schedules()).find(({ definition }) => definition.trigger.expression === "*/15 * * * *").definition.status === "paused");
    await browser.wait(`document.querySelector('${line} [data-state="coming"]') === null`);
  });

  it("shows what a run that waits asks, and leads to where it is answered", async () => {
    r.model.plan("asks", { code: ask("Pick the pears a day early?\nRain is on its way.") }, { say: "Done." });
    const schedule = await r.schedule("asks", daily("0 9 * * *"));
    await schedule.held((held, ctx) => held.runNow({ request: "now" }, ctx));
    const { session } = await schedule.run("waiting");
    await show("week");
    await browser.wait(`document.querySelector('[data-item][data-state="waiting"]')`);
    await browser.click('[data-item][data-state="waiting"]');
    await browser.wait(`document.querySelector("${card}")?.innerText.includes("Pick the pears a day early?")`);
    assert.doesNotMatch(await browser.text(card), /Rain/);
    await browser.evaluate(`[...document.querySelectorAll("${card} a")].find((each) => each.textContent === "Answer").click()`);
    await browser.wait(`location.pathname.includes(${JSON.stringify(session)})`);
  });

  it("offers to restore the session of a run that a person archived", async () => {
    const { session } = (await pears.runs())[0]!;
    await r.place(pears.workspace, (place, ctx) => place.archiveWorkspace({ workspace: session, archived: true }, ctx));
    await show("week");
    await browser.click(`[data-item][data-state="done"]`);
    const restore = `[...document.querySelectorAll("${card} button")].find((each) => each.textContent === "Restore")`;
    await browser.wait(`${restore} !== undefined && !document.querySelector("${card}").innerText.includes("Open session")`);
    await browser.evaluate(`${restore}.click()`);
    await browser.wait(`location.pathname.includes(${JSON.stringify(session)})`);
  });

  it("says of a run that waited how long it worked, and is drawn by that", async () => {
    r.model.plan("answered", { code: ask("Pick the plums a day early?") }, { say: "Done." });
    const schedule = await r.schedule("answered", daily("0 12 1 1 *"));
    await schedule.held((held, ctx) => held.runNow({ request: "now" }, ctx));
    await schedule.run("waiting");
    await r.at(r.now() + 3 * HOUR);
    await r.answer(await r.asked("Pick the plums"), "Yes");
    await schedule.run("done");
    await show("day");
    const run = `[data-item][aria-label^="answered, "]`;
    const { height } = await browser.box(run);
    assert.ok(height < 30, `${height} high`);
    await browser.evaluate(`document.querySelector(${JSON.stringify(run)}).click()`);
    await browser.wait(`document.querySelector("${card}")?.innerText.includes("Worked for 1 min, 3 hr with waiting")`);
    await browser.escape();
  });

  it("goes down from the button of more that run often into the hours", async () => {
    for (const name of ["one", "two", "three", "four", "five"]) await r.schedule(name, daily("0 * * * *"));
    await show("week");
    const more = `[...document.querySelectorAll("button")].find((each) => each.textContent.endsWith("more that run often"))`;
    await browser.wait(`${more} !== undefined`);
    await browser.evaluate(`${more}.focus()`);
    await press("ArrowDown");
    await browser.wait(`document.activeElement?.matches('[data-stop]')`);
    assert.deepEqual(browser.errors, []);
  });
});
