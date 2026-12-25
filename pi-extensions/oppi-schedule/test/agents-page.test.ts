// Choosing a saved agent on a schedule's page, in a real browser. Only when asked for, as Pi Roam's own page tests:
// PI_ROAM_BROWSER_TESTS=1 CHROMIUM_BIN=<Chromium or Chrome> npm test

import assert from "node:assert/strict";
import { it } from "node:test";
import { type Browser, BROWSER_SKIP } from "@earendil-works/pi-roam/v1/testing";
import { signedIn } from "./browser.ts";
import { eventually, roam, type Roam, type Schedule } from "./roam.ts";
import { roamWithAgents, skip } from "./with-agents.ts";

const opened = async (r: Roam) => {
  const { browser, pi } = await signedIn(r);
  return { browser, open: async ({ workspace, thing }: Schedule) => {
    await browser.open(`http://127.0.0.1:${r.server.port}/w/${pi}/${workspace}/t/${thing}`);
    await browser.wait(`document.querySelector("[data-schedule-project]")?.textContent.startsWith("Orchard")`);
  } };
};
const presser = (browser: Browser) => async (words: string, among = "button") => {
  const found = `[...document.querySelectorAll(${JSON.stringify(among)})].find((each) => each.textContent.trim() === ${JSON.stringify(words)})`;
  await browser.wait(`${found} !== undefined`);
  await browser.evaluate(`${found}.click()`);
};
const ROW = "[data-schedule-agent]";

it("offers the saved agents, says which model each brings, and asks for a save after a change of provider", { skip: BROWSER_SKIP || skip }, async () => {
  const w = await roamWithAgents();
  const { r } = w;
  let browser: Browser | undefined;
  try {
    const page = await opened(r);
    browser = page.browser;
    const press = presser(browser);
    const says = (selector: string, words: string) => browser!.wait(`document.querySelector(${JSON.stringify(selector)})?.innerText.includes(${JSON.stringify(words)})`);
    const [model] = await r.models("pear");
    const schedule = await r.schedule("chosen", { model: model! });
    await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    await w.chosen("picker", schedule.workspace);
    await page.open(schedule);
    await press("Edit");
    await says(ROW, "None");
    await browser.click(`${ROW} button, button${ROW}`);
    await press("Picker", "[role=menuitemradio], [role=option], [role=menuitem]");
    await says(ROW, "Picker brings its own model: orchard/apple, from orchard.");
    await press("Save");
    await says("[data-schedule-runs-as]", "Picker\norchard/apple, from orchard");
    const chosen = await schedule.definition();
    assert.deepEqual([chosen.agent!.id, chosen.model], ["picker", null]);

    w.write({ picker: { file: { sessionDefaults: { model: "meadow/clover", thinkingLevel: "low" } } } });
    await page.open(schedule);
    await says("[data-schedule-runs-as]", "Picker now runs on meadow, not orchard as when you chose it.");
    await press("Edit");
    await says(ROW, "Its model is meadow/clover. Save to allow that.");
    await press("Save");
    await eventually("the new provider", async () => (await schedule.definition()).agent!.provider.name === "meadow");

    w.write({ picker: { entry: { offered: false } } });
    await page.open(schedule);
    await says("[data-schedule-runs-as]", "Picker can't start here");
    await press("Edit");
    await says(ROW, "Picker can't start in this project now.");
    await browser.wait(`[...document.querySelectorAll("button")].find((each) => each.textContent.trim() === "Save").disabled`);
  } finally {
    await browser?.close();
    await r.close();
  }
});

it("has no such choice without the plugin Agents", { skip: BROWSER_SKIP }, async () => {
  const r = await roam();
  let browser: Browser | undefined;
  try {
    const page = await opened(r);
    browser = page.browser;
    const schedule = await r.schedule("plain");
    await page.open(schedule);
    await presser(browser)("Edit");
    await browser.wait(`document.querySelector("#schedule-prompt")?.value === "[plain] Go."`);
    await presser(browser)("More options");
    await browser.wait(`document.body.innerText.includes("With none chosen, runs use the project's default model.")`);
    assert.equal(await browser.evaluate(`document.querySelector("${ROW}, [data-schedule-runs-as]")`), null);
  } finally {
    await browser?.close();
    await r.close();
  }
});
