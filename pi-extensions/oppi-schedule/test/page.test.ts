// A schedule's page in a real browser. Only when asked for, as Pi Roam's own page tests:
// PI_ROAM_BROWSER_TESTS=1 CHROMIUM_BIN=<Chromium or Chrome> npm test

import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { PI_WORKSPACE, ThingsList, until } from "@earendil-works/pi-roam/v1";
import { type Browser, BROWSER_SKIP, DESKTOP } from "@earendil-works/pi-roam/v1/testing";
import { type Run, SchedulesKind } from "../contract.ts";
import { signedIn } from "./browser.ts";
import { eventually, roam, type Roam, type Schedule } from "./roam.ts";

describe("a schedule's page", { skip: BROWSER_SKIP }, () => {
  let r: Roam;
  let browser: Browser;
  let pi: string;
  before(async () => {
    r = await roam();
    ({ browser, pi } = await signedIn(r));
  });
  after(async () => {
    await browser?.close();
    await r?.close();
  });
  const open = async (schedule: Schedule, workspace = schedule.workspace) => {
    await browser.open(`http://127.0.0.1:${r.server.port}/w/${pi}/${workspace}/t/${schedule.thing}`);
    await browser.wait(`document.querySelector("[data-schedule-project]")?.textContent.startsWith("Orchard")`);
  };
  const button = (words: string) => `[...document.querySelectorAll("button")].find((each) => each.textContent.trim() === ${JSON.stringify(words)})`;
  const press = async (words: string) => {
    await browser.wait(`${button(words)} !== undefined`);
    await browser.evaluate(`${button(words)}.click()`);
  };
  const says = (words: string) => browser.wait(`document.body.innerText.includes(${JSON.stringify(words)})`);

  it("doesn't save over what somebody else changed while Edit was open", async () => {
    const schedule = await r.schedule("edited");
    await open(schedule);
    await press("Edit");
    await browser.wait(`document.querySelector("#schedule-prompt")?.value === "[edited] Go."`);
    await schedule.held((held, ctx) => held.change({ version: 0, draft: { trigger: (held as any).definition.value.trigger, prompt: "[edited] Dig." } }, ctx));
    await browser.wait(`[...document.querySelectorAll("[data-schedule-page] p")].some((each) => each.textContent === "[edited] Dig.")`);
    await press("Save");
    await says("Somebody changed this schedule meanwhile");
    assert.equal((await schedule.definition()).prompt, "[edited] Dig.");
  });

  it("names the project, says that it was moved there, and Resume lets it run there", async () => {
    const schedule = await r.schedule("wanders");
    await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    const to = await r.project();
    await r.place(to, (place, ctx) => place.moveThing({ thing: schedule.thing, from: schedule.workspace }, ctx));
    await eventually("its mark", async () => (await schedule.definition()).moved);
    await open(schedule, to);
    assert.equal(await browser.text("[data-schedule-project]"), await r.place(to, async (place) => place.info.value.name));
    await says("it was moved here from another project");
    await press("Resume");
    await eventually("it on", async () => (await schedule.definition()).status === "active");
  });

  it("brings back the session of an old run, and opens it", async () => {
    const schedule = await r.schedule("old");
    await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    for (let count = 0; count < 6; count += 1) {
      await r.at(r.now() + 60_000);
      await schedule.held((held, ctx) => held.runNow({ request: `${count}` }, ctx));
      await eventually("its end", async () => (await r.look(), (await schedule.runs()).filter(({ state }) => state === "done").length === count + 1));
    }
    const away = await eventually("the oldest put away", async () => (await schedule.runs()).find(({ chat }) => chat === "away"));
    await open(schedule);
    await press("Restore");
    await browser.wait(`location.pathname.includes(${JSON.stringify(away.session)})`);
    assert.notEqual(await r.facts(away.session), undefined);
  });

  it("shows everything in a window of any width from 700 px, and the list and the calendar too", async () => {
    const schedule = await r.schedule("door-sensor-at-noon", { trigger: { type: "cron", expression: "0 9 * * 1-6", timeZone: "Asia/Kolkata" } });
    await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    const say = ["Checked 214 links. Two are broken: /plants/fig on the shop page and the one to the seed list.\n\nNothing to report", "https://orchard.example/".padEnd(200, "x"), "All closed."];
    for (let count = 0; count < 7; count += 1) {
      r.model.plan("door-sensor-at-noon", count === 5 ? { fail: "Overloaded" } : { say: say[count % say.length]! });
      await r.at(r.now() + 60_000);
      await schedule.held((held, ctx) => held.runNow({ request: `${count}` }, ctx));
      await eventually("its end", async () => (await r.look(), (await schedule.runs()).filter(({ state }) => state === "done" || state === "failed").length === count + 1));
    }
    await eventually("the oldest put away", async () => (await r.look(), (await schedule.runs()).at(-1)?.chat === "away"));
    await r.schedule("every-odd-minute", { trigger: { type: "cron", expression: `${Array.from({ length: 29 }, (_, at) => at * 2 + 1)} 0-23 * * *`, timeZone: "UTC" } });
    const book = await r.as(r.ann, async (ctx) => (await until((await ctx.get(ThingsList, { workspace: PI_WORKSPACE, kind: SchedulesKind.name, from: "" })).list, ({ rows }) => rows.length > 0, ctx)).rows[0]!.thing);
    /** What reaches past the page or a box that scrolls sideways, in the page's own words. */
    const cut = (page: string) => browser.evaluate<string[]>(`(() => {
      const page = document.querySelector(${JSON.stringify(page)});
      const right = Math.min(innerWidth, page.getBoundingClientRect().right);
      return [...page.querySelectorAll("*")].filter((each) => each.getBoundingClientRect().right > right + 1 || (each.scrollWidth > each.clientWidth + 1 && ["auto", "scroll"].includes(getComputedStyle(each).overflowX))).map((each) => each.tagName + " " + each.textContent.slice(0, 60));
    })()`);
    const WIDTHS = [700, 720, 767, 768, 800, 900, 960, 1000, 1100, 1280, 1600];
    const resize = async (width: number) => {
      await browser.size({ width, height: 900, phone: false });
      await browser.evaluate("new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => resolve(null))))");
    };
    const forms: Record<string, boolean[]> = {};
    for (const [page, path, there] of [
      ["[data-schedule-page]", `${schedule.workspace}/t/${schedule.thing}`, "Restore"],
      ["[data-schedules]", `t/${book}`, "every-odd-minute"],
    ] as const) {
      await browser.open(`http://127.0.0.1:${r.server.port}/w/${pi}/${path}`);
      await browser.wait(`document.querySelector(${JSON.stringify(page)})?.innerText.includes(${JSON.stringify(there)})`);
      for (const width of WIDTHS) {
        await resize(width);
        assert.deepEqual(await cut(page), [], `${page} at ${width}`);
        // With room for it, a state stands on one line.
        if (width >= 1280) assert.equal(await browser.evaluate<number>(`Math.max(...[...document.querySelectorAll(${JSON.stringify(`${page} [data-schedule-state]`)})].map((each) => Math.round(each.getBoundingClientRect().height)))`) < 30, true, `${page} at ${width}`);
        (forms[width] ??= []).push(await browser.evaluate<boolean>(`document.querySelector(${JSON.stringify(`${page} table`)}) !== null`));
      }
    }
    assert.deepEqual([forms[700], forms[1000], forms[1280]], [[false, false], [true, true], [true, true]]);
    for (const [view, there] of [["week", "every-odd-minute"], ["day", "every-odd-minute"], ["month", "routine"]] as const) {
      await browser.open(`http://127.0.0.1:${r.server.port}/w/${pi}/t/${book}/-/${view}`);
      await browser.wait(`document.querySelector("[data-schedules=${view}]")?.innerText.includes(${JSON.stringify(there)})`);
      for (const width of WIDTHS) {
        await resize(width);
        assert.deepEqual(await cut("[data-schedules]"), [], `${view} at ${width}`);
      }
    }
    await browser.size(DESKTOP);
  });

  it("brings back a session a person archived, and has no link to one that is gone", async () => {
    const schedule = await r.schedule("by-hand");
    await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    const runs = [];
    for (const request of ["away", "gone"]) {
      await r.at(r.now() + 60_000);
      await schedule.held((held, ctx) => held.runNow({ request }, ctx));
      runs.push(await schedule.run("done"));
    }
    const [away, gone] = runs as [Run, Run];
    await r.place(schedule.workspace, async (place, ctx) => {
      await place.archiveWorkspace({ workspace: away.session, archived: true }, ctx);
      await place.removeWorkspace({ workspace: gone.session }, ctx);
    });
    await open(schedule);
    await browser.wait(`[...document.querySelectorAll("[data-run]")].map((row) => ["Open session", "Restore"].filter((words) => row.innerText.includes(words)).join()).join(";") === ";Restore"`);
    await press("Restore");
    await browser.wait(`location.pathname.includes(${JSON.stringify(away.session)})`);
  });
});
