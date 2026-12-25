// The agents' page in a real browser. Only when asked for, as Pi Roam's own page tests:
// PI_ROAM_BROWSER_TESTS=1 CHROMIUM_BIN=<Chromium or Chrome> npm test
// With OPPI_AGENTS_SHOTS=<folder> it leaves its pictures there.

import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { join } from "node:path";
import { after, before, beforeEach, describe, it } from "node:test";
import { type Browser, BROWSER_SKIP } from "@earendil-works/pi-roam/v1/testing";
import { agentsOf, world } from "./page-agents.ts";
import { roam, type Roam } from "./page-roam.ts";

const { OPPI_AGENTS_SHOTS: SHOTS } = process.env;
const WIDE = { width: 1440, height: 1000, phone: false };
const NARROW = { width: 760, height: 1000, phone: false };
const LIST = "[data-agents-page] [data-agent]";
const BOX = "[data-agent-new] [data-message]";
const SEND = "[data-agent-new] [data-composer-send]";
const AGAIN = "[data-agent-again]";
const q = JSON.stringify;

describe("the agents' page", { skip: BROWSER_SKIP }, () => {
  let r: Roam;
  let browser: Browser;
  before(async () => {
    r = await roam();
    ({ browser } = r);
  });
  after(async () => {
    await r?.close();
  });
  beforeEach(async () => {
    Object.assign(world, { agents: agentsOf(r.projects), problem: null, work: [], listFails: undefined, listWaits: undefined, startWaits: undefined, refuses: undefined, asked: [] });
    await browser.size(WIDE);
    await media("light");
  });

  const media = (scheme: "light" | "dark", motion: "reduce" | "no-preference" = "no-preference") =>
    browser.call("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: scheme }, { name: "prefers-reduced-motion", value: motion }] });
  const says = (words: string) => browser.wait(`document.body.innerText.includes(${q(words)})`);
  const there = (selector: string) => browser.wait(`document.querySelector(${q(selector)}) !== null`);
  const visible = (selector: string) => browser.evaluate<boolean>(`document.querySelector(${q(selector)})?.checkVisibility() ?? false`);
  const press = async (key: string, code: number, modifiers = 0) => {
    for (const type of ["keyDown", "keyUp"]) await browser.call("Input.dispatchKeyEvent", { type, key, code: key, windowsVirtualKeyCode: code, modifiers, ...(type === "keyDown" && key === "Enter" ? { text: "\r" } : {}) });
  };
  const tabTo = async (selector: string) => {
    const on = () => browser.evaluate<boolean>(`document.activeElement?.matches(${q(selector)}) ?? false`);
    for (let count = 0; count < 60 && !(await on()); count += 1) await press("Tab", 9);
    assert.equal(await on(), true, `Tab never came to ${selector}`);
  };
  const shot = async (name: string) => {
    if (SHOTS === undefined) return;
    await browser.evaluate("document.fonts.ready.then(() => new Promise((resolve) => setTimeout(() => resolve(null), 400)))");
    await browser.screenshot(join(SHOTS, `${name}.png`));
  };
  /** Light and dark, wide and narrow; ends light and wide. */
  const shots = async (name: string) => {
    if (SHOTS === undefined) return;
    for (const [size, viewport] of [["1440", WIDE], ["narrow", NARROW]] as const) {
      await browser.size(viewport);
      for (const scheme of ["light", "dark"] as const) {
        await media(scheme);
        await shot(`${name}-${size}-${scheme}`);
      }
    }
    await browser.size(WIDE);
    await media("light");
  };
  /** What the box holds: its words, its file, the reason above it, and whether Try Again shows. */
  const box = async () => ({
    text: await browser.text(BOX),
    reason: await browser.text('[data-agent-new] [data-notice="negative"]'),
    again: await visible(AGAIN),
  });
  const openAgent = async (piece: string) => {
    await r.open(piece);
    await there(BOX);
  };
  const write = async (text: string, file?: string) => {
    await browser.type(BOX, text);
    if (file === undefined) return;
    await browser.evaluate(`(() => { const data = new DataTransfer(); data.items.add(new File([${q(file)}], "rows.txt", { type: "text/plain" })); document.querySelector(${q(BOX)}).dispatchEvent(new ClipboardEvent("paste", { clipboardData: data, bubbles: true, cancelable: true })); })()`);
    await browser.wait(`document.querySelector(${q(BOX)}).textContent.includes("rows.txt")`);
  };
  const inSession = async (request: string) => browser.wait(`location.pathname.includes(${q(world.sessions[request])})`);
  const until = async (what: string, check: () => boolean) => {
    for (const end = Date.now() + 60_000; !check(); await new Promise((resolve) => setTimeout(resolve, 25))) if (Date.now() > end) throw new Error(`Never came: ${what}`);
  };

  it("lists the agents in their order, says which can't start and why, and a row opens the agent's page", async () => {
    await r.open();
    await there(LIST);
    assert.deepEqual(await browser.evaluate(`[...document.querySelectorAll(${q(LIST)})].map((row) => row.dataset.agent)`), ["gardener", "grafter", "taster", "beekeeper", "seed-keeper", "weather-watcher"]);
    assert.match(await browser.text('[data-agent="weather-watcher"]'), /Can't start\. Its model, Cloud Nine, isn't signed in on this Pi\./);
    assert.match(await browser.text('[data-agent="seed-keeper"]'), /Works in: Greenhouse, Website$/);
    await browser.wait("document.querySelectorAll('[data-agents-page] [data-agent-picture=still]').length === 5");
    await shots("list");
    await tabTo('[data-agent="grafter"]');
    await shot("list-keyboard");
    await browser.enter();
    await there('[data-agent-page="grafter"]');
    await browser.back();
    await there(LIST);
  });

  it("says that it loads, that there is none, what is wrong with the files, and why there is no list", async () => {
    const waits = Promise.withResolvers<void>();
    world.listWaits = waits.promise;
    world.agents = [];
    await r.open();
    await says("Loading…");
    await shot("loading");
    waits.resolve();
    await there("[data-agents-none]");
    await shots("empty");
    world.agents = agentsOf(r.projects).slice(0, 2);
    world.problem = "roam.json names “pruner”, but there is no pruner.json beside it.";
    await r.open();
    await there("[data-agents-problem]");
    assert.equal(await browser.evaluate(`document.querySelectorAll(${q(LIST)}).length`), 2);
    await shots("problem");
    world.agents = [];
    await r.open();
    await there("[data-agents-problem]");
    assert.equal(await visible("[data-agents-none]"), false);
    world.listFails = "The agents' folder can't be read.";
    await r.open();
    await there("[data-agents-failed]");
    await shot("no-list");
    Object.assign(world, { listFails: undefined, problem: null, agents: agentsOf(r.projects) });
    await browser.click("[data-agents-failed] button");
    await there(LIST);
    assert.equal(await visible("[data-agents-failed]"), false);
  });

  it("shows who works now, each under whoever started it, with its state in words", async () => {
    const work = (session: string, name: string, agent: string, more: object) => ({ session, name, agent, project: "Orchard", state: "working", at: Date.now() - 120_000, starter: null, note: null, subagents: [], ...more });
    world.work = [
      work("s1", "Gardener: Fix the gate", "gardener", { starter: "s0", state: "needsYou", subagents: [{ conversation: "7", name: "Grafter: hinge", agent: "grafter", state: "working" }, { conversation: "9", name: "notes", agent: null, state: "failed" }] }),
      work("s0", "Seed Keeper", "seed-keeper", { state: "done", project: "Desk" }),
      work("s2", "Gardener: Water", "gardener", { state: "failed", note: "Whoever started it was put away, so no agent was told" }),
    ] as never;
    await r.open();
    await there("[data-agents-working]");
    const rows = () => browser.evaluate<string[]>("[...document.querySelectorAll('[data-agents-work], [data-agents-subagent]')].map((row) => row.innerText.replaceAll('\\n', '|'))");
    const shown = await rows();
    assert.deepEqual(shown.map((row) => row.split("|")[0]), ["Seed Keeper", "Gardener: Fix the gate", "Grafter: hinge", "notes", "Gardener: Water"]);
    assert.deepEqual(shown.map((row) => row.split("|").at(-1)), ["Done", "Needs you", "Working", "Failed", "Failed"]);
    const order = async () => {
      const words = await browser.evaluate<string>("document.querySelector('[data-agents-page]').innerText");
      return ["Working now", "All agents", "Choose one to start", "Beekeeper"].map((each) => words.indexOf(each));
    };
    const below = await order();
    assert.ok(below[0]! >= 0 && below.every((at, index) => index === 0 || at > below[index - 1]!));
    await shots("working");
    // It goes on while the page is open, and then the page is as without it.
    world.work = [];
    await browser.wait("document.querySelector('[data-agents-working]') === null");
    const without = await order();
    assert.deepEqual([without[0], without[1], without[2]! > 0], [-1, -1, true]);
  });

  it("shows one agent, the instructions folded, and leads to those it can start", async () => {
    await openAgent("gardener");
    const words = await browser.evaluate<string>("document.querySelector('[data-agent-page]').innerText");
    const order = ["Agents", "Gardener", "Takes one job", "New session with Gardener", "Works in", "Can do", "It can run commands, so these limits are rules, not walls.", "Starts without", "Can start", "Model", "Instructions", "~/agents/gardener.json"].map((each) => words.indexOf(each));
    assert.deepEqual(order, [...order].sort((a, b) => a - b));
    assert.equal(order.includes(-1), false);
    assert.equal(words.includes("Walk the rows"), false);
    await browser.click("[data-agent-instructions]");
    await says("Walk the rows");
    await browser.click('[data-agent-other="taster"]');
    await there('[data-agent-page="taster"]');
    await r.open("beekeeper");
    await there('[data-agent-page="beekeeper"]');
    assert.equal(await visible("[data-agent-limits]"), false);
    await r.open("nobody");
    await says("This agent isn't here");
    await r.open("weather-watcher");
    await there("[data-agent-cant]");
    assert.equal(await visible(BOX), false);
    await shot("cant");
  });

  it("moves the picture on the agent's page only, and not with Reduce Motion", async () => {
    /** How many different views of it there are in ten looks. */
    const views = async (selector: string) => {
      await browser.wait(`document.querySelector(${q(selector)})?.matches("[data-agent-picture=moving], [data-agent-picture=still]")`);
      await browser.evaluate("new Promise((resolve) => setTimeout(resolve, 500))");
      const clip = { ...(await browser.box(selector)), scale: 1 };
      const seen = new Set<string>();
      for (let count = 0; count < 10; count += 1) {
        const { data } = (await browser.call("Page.captureScreenshot", { format: "png", clip })) as { data: string };
        seen.add(createHash("sha256").update(data).digest("hex"));
        await new Promise((resolve) => setTimeout(resolve, 90));
      }
      return seen.size;
    };
    await openAgent("gardener");
    assert.ok((await views("[data-agent-page] [data-agent-picture]")) > 2);
    assert.equal(await views("[data-agent-other] [data-agent-picture]"), 1);
    await media("light", "reduce");
    assert.equal(await views("[data-agent-page] [data-agent-picture=still]"), 1);
    // Drawn, not empty.
    assert.equal(await browser.evaluate("(() => { const canvas = document.querySelector('[data-agent-page] canvas'); return canvas.getContext('2d').getImageData(0, 0, canvas.width, canvas.height).data.some((each, at) => at % 4 !== 3 && each > 0); })()"), true);
    await media("light");
    await r.open();
    await there(LIST);
    assert.equal(await views('[data-agent="gardener"] [data-agent-picture]'), 1);
  });

  it("starts a session with text and file as its first message, and opens it", async () => {
    await openAgent(`gardener/project:${r.projects.orchard.workspace}`);
    assert.equal(await browser.text("[data-agent-project]"), "Orchard");
    await browser.wait("document.querySelector('[data-agent-page] [data-agent-picture=moving]') !== null");
    await shots("agent");
    await write("Count the pear trees. ", "Row 7 has nine pears");
    const waits = Promise.withResolvers<void>();
    world.startWaits = waits.promise;
    await browser.click(SEND);
    await says("Starting Gardener…");
    await shot("agent-starting");
    waits.resolve();
    await until("a start", () => world.asked.length === 1);
    const [{ agent, project, request, about }] = world.asked as [(typeof world.asked)[0]];
    assert.deepEqual([agent, project], ["gardener", r.projects.orchard.workspace]);
    assert.match(about!, /^Count the pear trees\. .*rows\.txt/);
    await until("the session", () => world.sessions[request] !== undefined);
    await inSession(request);
    await until("the first message", () => r.model.asked.some((each) => each.includes("Count the pear trees.") && each.includes("rows.txt")));
    // The next one is a session of its own, in the project of the last one, and the box is empty.
    await openAgent("gardener");
    await browser.wait("document.querySelector('[data-agent-project]').textContent === 'Orchard'");
    assert.deepEqual(await box(), { text: "", reason: "", again: false });
    await write("Count the plums.");
    await browser.click(SEND);
    await until("the second start", () => world.asked.length === 2);
    assert.notEqual(world.asked[1]!.request, request);
  });

  it("keeps text and file when it is refused, says why, and Try Again asks for the same session", async () => {
    await openAgent(`grafter/project:${r.projects.greenhouse.workspace}`);
    await write("Graft the old quince. ", "Row 2");
    world.refuses = "Claude Sonnet 5.6 isn't signed in for Greenhouse. Nothing was sent.";
    await browser.click(SEND);
    await browser.wait(`document.querySelector(${q(AGAIN)}).checkVisibility()`);
    const kept = await box();
    assert.match(kept.text, /^Graft the old quince\. .*rows\.txt/);
    assert.equal(kept.reason, world.refuses);
    await shots("refused");
    await tabTo(AGAIN);
    await shot("refused-keyboard");
    await browser.enter();
    await until("the second try", () => world.asked.length === 2);
    await browser.wait(`document.querySelector(${q(AGAIN)}).checkVisibility()`);
    assert.deepEqual(await box(), kept);
    // Also after another page and a reload.
    await r.open();
    await there(LIST);
    await openAgent(`grafter/project:${r.projects.greenhouse.workspace}`);
    assert.match(await browser.text(BOX), /Graft the old quince/);
    world.refuses = undefined;
    await browser.click(SEND);
    await until("the third try", () => world.asked.length === 3);
    const [first, second, third] = world.asked;
    assert.equal(second!.request, first!.request);
    // A file is gone from the box after a reload, as from Roam's own: that is another message, so another session.
    assert.deepEqual([third!.about, third!.request === first!.request], ["Graft the old quince.", false]);
    await until("the session", () => world.sessions[third!.request] !== undefined);
    await inSession(third!.request);
  });

  it("says so when the connection is lost, and Try Again comes back to the session that was made", async () => {
    await openAgent(`taster/project:${r.projects.orchard.workspace}`);
    await write("Taste the first cherries.");
    const waits = Promise.withResolvers<void>();
    world.startWaits = waits.promise;
    await browser.click(SEND);
    await until("the start", () => world.asked.length === 1);
    await r.cut();
    await browser.wait(`document.querySelector(${q(AGAIN)}).checkVisibility()`);
    waits.resolve();
    assert.deepEqual(await box(), { text: "Taste the first cherries.", reason: "The connection to Pi Roam was lost before the session was ready. Nothing was sent.", again: true });
    await browser.click(AGAIN);
    await until("the second try", () => world.asked.length === 2);
    assert.equal(world.asked[1]!.request, world.asked[0]!.request);
    await until("the first message", () => r.model.asked.some((each) => each.includes("Taste the first cherries.")));
    await inSession(world.asked[0]!.request);
  });

  it("asks for another session once the text is another, as the first may be at work by then", async () => {
    await openAgent(`taster/project:${r.projects.orchard.workspace}`);
    await write("Taste the plums.");
    const waits = Promise.withResolvers<void>();
    world.startWaits = waits.promise;
    await browser.click(SEND);
    await until("the start", () => world.asked.length === 1);
    await r.cut();
    await browser.wait(`document.querySelector(${q(AGAIN)}).checkVisibility()`);
    waits.resolve();
    const [first] = world.asked;
    await write(" And the pears.");
    await browser.click(SEND);
    await until("the second start", () => world.asked.length === 2);
    const second = world.asked[1]!;
    assert.notEqual(second.request, first!.request);
    await until("the second session", () => world.sessions[second.request] !== undefined);
    await inSession(second.request);
    await until("its message", () => r.model.asked.some((each) => each.includes("And the pears.")));
  });

  it("asks for a project before it starts, offers only the agent's own, and Back forgets nothing", async () => {
    await openAgent("seed-keeper");
    await write("Sort the beans.");
    await browser.click(SEND);
    await says("Choose a project below, then try again.");
    assert.equal(world.asked.length, 0);
    await shot("choose-project");
    await browser.click("[data-agent-project]");
    await there("[data-agent-project-choice]");
    assert.deepEqual(await browser.evaluate("[...document.querySelectorAll('[data-agent-project-choice]')].map((each) => each.dataset.agentProjectChoice)"), ["Greenhouse", "Website"]);
    await shot("projects");
    await browser.click('[data-agent-project-choice="Website"]');
    await browser.wait("document.querySelector('[data-agent-project]').textContent === 'Website'");
    await browser.reload();
    await browser.wait("document.querySelector('[data-agent-project]')?.textContent === 'Website'");
    await browser.click(SEND);
    await until("the start", () => world.asked.length === 1);
    assert.equal(world.asked[0]!.project, r.projects.website.workspace);
  });

  it("comes from the start screen with the project chosen there", async () => {
    await r.start(r.projects.orchard.workspace);
    await there("[data-agents-start]");
    await shots("start-screen");
    await tabTo("[data-agents-start]");
    await shot("start-screen-keyboard");
    await browser.enter();
    await there(LIST);
    await browser.click('[data-agent="taster"]');
    await browser.wait("document.querySelector('[data-agent-project]')?.textContent === 'Orchard'");
    // One that can't work there says so, and starts nowhere else by itself.
    await browser.back();
    await browser.click('[data-agent="seed-keeper"]');
    await there("[data-agent-elsewhere]");
    assert.equal(await browser.text("[data-agent-project]"), "Choose a project");
    await shot("elsewhere");
    await r.start();
    await browser.click("[data-agents-start]");
    await there(LIST);
    assert.equal(await browser.evaluate("location.href.includes('project:')"), false);
  });

  it("cuts nothing off in a window of any width", async () => {
    for (const [piece, page] of [["", "[data-agents-page]"], ["gardener", "[data-agent-page]"]] as const) {
      await r.open(piece);
      await there(page === "[data-agents-page]" ? LIST : BOX);
      for (const width of [320, 390, 700, 768, 900, 1100, 1440]) {
        await browser.size({ width, height: 900, phone: width < 500 });
        await browser.evaluate("new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => resolve(null))))");
        assert.deepEqual(await browser.evaluate(`(() => { const page = document.querySelector(${q(page)}); const right = Math.min(innerWidth, page.getBoundingClientRect().right); return [...page.querySelectorAll("*")].filter((each) => each.getBoundingClientRect().right > right + 1).map((each) => each.tagName + " " + each.textContent.slice(0, 60)); })()`), [], `${page} at ${width}`);
        if (width === 390) await shot(`${piece || "list"}-phone-width`);
      }
    }
    await browser.leave();
    assert.deepEqual(browser.errors, []);
  });
});
