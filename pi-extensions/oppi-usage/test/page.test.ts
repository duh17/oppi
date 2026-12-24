// The page and the sidebar's row in a real browser. Only when asked for, as Pi Roam's own page tests:
// PI_ROAM_BROWSER_TESTS=1 CHROMIUM_BIN=<Chromium or Chrome> npm test
// With OPPI_USAGE_SHOTS=<folder> it leaves its pictures there.

import assert from "node:assert/strict";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import { PI_WORKSPACE, SIGN_IN_STORAGE } from "@earendil-works/pi-roam/v1";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { Browser, BROWSER_SKIP, DESKTOP, type PagePerson, PHONE } from "@earendil-works/pi-roam/v1/testing";
import { UsageApp } from "../contract.ts";
import { servers } from "./net.ts";
import { world } from "./plugins/world.ts";
import { eventually, roam, type Roam, soon } from "./roam.ts";

/** Of one of Pi Roam's own kinds; made up. */
const plan = (access: string) => ({ type: "oauth", access, refresh: "made-up", expires: Date.now() + 90 * 86_400_000 });
const HOUR = 3_600;
const DAY = 24 * HOUR;
const ROW = "[data-usage-row]";
const PAGE = "[data-usage-page]";
const { OPPI_USAGE_SHOTS: SHOTS } = process.env;

const origin = (r: Roam) => `http://127.0.0.1:${r.server.port}`;
const signIn = async (r: Roam, browser: Browser, { person, name }: PagePerson) => {
  const { token } = await r.as(undefined, async (ctx) => (await ctx.get(SignIns, {})).issue({ person, name, provider: "test", subject: person, label: "page test", kind: "browser" }, ctx));
  await browser.open(`${origin(r)}/_pi-roam/signed-in`);
  await browser.evaluate(`localStorage.setItem(${JSON.stringify(SIGN_IN_STORAGE)}, ${JSON.stringify(token)})`);
};
const shot = async (browser: Browser, name: string) => {
  if (SHOTS === undefined) return;
  await browser.evaluate("document.fonts.ready.then(() => new Promise((resolve) => setTimeout(() => resolve(null), 400)))");
  await browser.screenshot(join(SHOTS, `${name}.png`));
};

describe("the usage on the page", { skip: BROWSER_SKIP }, () => {
  let r: Roam;
  let browser: Browser;
  let orchard: string;
  /** Global, by the id an address names it by. */
  let pi: string;
  const says = (words: string) => browser.wait(`document.body.innerText.includes(${JSON.stringify(words)})`);
  const page = async () => {
    await browser.open(`${origin(r)}/?app=${UsageApp}`);
    await browser.wait(`document.querySelectorAll("[data-usage-provider]").length === 12`);
  };
  const coding = async (at = pi) => {
    await browser.open(`${origin(r)}/w/${at}?app=pi.coding.app`);
    await browser.wait(`document.querySelector("[data-coding-rail]") !== null`);
  };
  const press = async (key: string, code: number, modifiers = 0) => {
    for (const type of ["keyDown", "keyUp"]) await browser.call("Input.dispatchKeyEvent", { type, key, code: key, windowsVirtualKeyCode: code, modifiers, ...(type === "keyDown" && key === "Enter" ? { text: "\r" } : {}) });
  };

  /** Reads `name` as if its minute had passed. */
  const minuteLater = async (name: string) => {
    const { now } = Date;
    Date.now = () => now() + 61_000;
    await r.usage(name);
    Date.now = now;
  };

  before(async () => {
    r = await roam();
    orchard = await r.project("Orchard");
    for (const name of ["Greenhouse", "Website"]) await r.project(name);
    pi = await r.place(PI_WORKSPACE, async (place) => place.info.value.workspace);
    world.reads.orchard = () => ({
      windows: [
        { key: "short", title: "5-hour", usedPercent: 82, seconds: 5 * HOUR, resetAt: soon(2.6 * HOUR) },
        { key: "week", title: "Weekly", usedPercent: 34, seconds: 7 * DAY, resetAt: soon(3.2 * DAY) },
        { key: "week-large", title: "Weekly, large models", usedPercent: 21, seconds: 7 * DAY, resetAt: soon(3.2 * DAY) },
      ],
    });
    world.reads.greenhouse = () => ({ balance: { amount: 18.4, currency: "USD" }, note: "Pay as you go. There is no limit to read" });
    let down = false;
    world.reads.meadow = () => {
      if (down) throw new Error("down");
      return { windows: [{ key: "month", title: "Monthly", usedPercent: 40, seconds: 30 * DAY, resetAt: soon(14 * DAY) }, { key: "gone", title: "Daily", usedPercent: 71, seconds: DAY, resetAt: soon(2) }] };
    };
    world.reads.brook = () => {
      throw new Error("down");
    };
    await r.provider("Orchard AI", { providerType: "orchard" });
    await r.provider("Greenhouse API", { providerType: "greenhouse" });
    await r.provider("Meadow Plan", { providerType: "meadow" });
    await r.provider("Brook", { providerType: "brook" });
    await r.provider("Garden Shed", { providerType: "nobody", address: "http://127.0.0.1:8000/v1" });
    await r.provider("Seed Library", { providerType: "nobody" });
    await r.provider("Tool Room", { providerType: "orchard", authorize: () => { throw Object.assign(new Error("made up"), { code: "pi.providers.needs-model" }); } });
    await r.provider("Old Gate", { providerType: "orchard", status: "signInAgain", authorize: () => { throw new Error("ended"); } });
    await r.provider("Side Door", { providerType: "orchard", bare: true });
    await r.provider("Potting Bench", { providerType: "openai" });
    world.reads.pond = () => ({ refused: 403 });
    await r.provider("Locked Gate", { providerType: "pond" });
    await r.provider("Detour", { providerType: "orchard", address: "https://proxy.example/v1" });
    // One that was read once, and can't be now. The clock moves only while its minute passes.
    down = true;
    await new Promise((resolve) => setTimeout(resolve, 2_000));
    await minuteLater("Meadow Plan");
    assert.equal(await r.usage("Tool Room").then((usage) => usage?.state), "ownSettings");
    browser = await Browser.start();
    await browser.size(DESKTOP);
    await browser.colorScheme("light");
    // The computer's owner has the name of whoever runs this: that belongs in no picture.
    await signIn(r, browser, await r.person("Ann", "admin", pi));
  });
  after(async () => {
    await browser?.close();
    await r?.close();
  });

  it("has a row in the sidebar for the tightest limit, which the keyboard reaches and opens", async () => {
    await coding();
    await browser.wait(`document.querySelector(${JSON.stringify(ROW)}) !== null`);
    assert.match(await browser.evaluate(`document.querySelector(${JSON.stringify(ROW)}).getAttribute("aria-label")`), /^Usage: Orchard AI, 5-hour, 1[78]% left, Behind pace$/);
    await shot(browser, "sidebar-light");
    await browser.colorScheme("dark");
    await shot(browser, "sidebar-dark");
    await browser.colorScheme("light");
    for (let count = 0; count < 40 && !(await browser.evaluate(`document.activeElement?.matches(${JSON.stringify(ROW)}) ?? false`)); count += 1) await press("Tab", 9);
    assert.equal(await browser.evaluate(`document.activeElement.matches(${JSON.stringify(ROW)})`), true);
    await shot(browser, "sidebar-keyboard");
    await press("Enter", 13);
    await browser.wait(`document.querySelector(${JSON.stringify(PAGE)}) !== null`);
    await browser.back();
    await browser.wait(`document.querySelector(${JSON.stringify(ROW)}) !== null`);
  });

  it("says of each provider what is left, or why nothing shows", async () => {
    await page();
    const state = (name: string) => browser.evaluate<string>(`document.querySelector('[data-usage-provider="${name}"]').dataset.usageState`);
    assert.deepEqual(await Promise.all(["Orchard AI", "Greenhouse API", "Meadow Plan", "Brook", "Garden Shed", "Seed Library", "Tool Room", "Old Gate", "Detour", "Side Door", "Potting Bench", "Locked Gate"].map(state)), ["ok", "ok", "old", "failed", "local", "noReporter", "ownSettings", "signInAgain", "otherAddress", "unknownAddress", "payAsYouGo", "refused"]);
    for (const words of ["18% left", "Behind pace", "to last until reset", "Resets in 2 hours", "Balance: $18.40", "This is as of", "It has reset since", "Runs on your computer, no limit", "Oppi can't read usage for this provider yet", "This one has settings of its own", "you pay as you go", "The provider refused to tell its usage", "Its sign-in no longer works", "It is set to another address", "Pi Roam doesn't say which address it uses"]) await says(words);
  });

  it("tells a screen reader what the bar and its mark show", async () => {
    const bar = await browser.evaluate<Record<string, string>>(`((each) => ({ role: each.getAttribute("role"), now: each.getAttribute("aria-valuenow"), text: each.getAttribute("aria-valuetext"), name: document.getElementById(each.getAttribute("aria-labelledby")).textContent }))(document.querySelector('[data-usage-limit="short"]'))`);
    assert.deepEqual([bar.role, bar.now, bar.name], ["meter", "18", "5-hour"]);
    assert.match(bar.text!, /^18% left, Behind pace, ≈[\d.]+%\/hour to last until reset, Resets in 2 hours \d+ minutes$/);
  });

  it("fits windows of every width, light and dark", async () => {
    await page();
    const cut = () =>
      browser.evaluate<string[]>(`(() => {
        const page = document.querySelector(${JSON.stringify(PAGE)});
        const right = Math.min(innerWidth, page.getBoundingClientRect().right);
        return [...page.querySelectorAll("*")].filter((each) => each.getBoundingClientRect().right > right + 1).map((each) => each.tagName + " " + each.textContent.slice(0, 60));
      })()`);
    for (const width of [1280, 1000, 700, 390, 320]) {
      await browser.size(width < 500 ? { ...PHONE, width } : { width, height: 1500, phone: false });
      await browser.evaluate("new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => resolve(null))))");
      assert.deepEqual(await cut(), [], `at ${width}`);
    }
    for (const scheme of ["light", "dark"] as const) {
      await browser.colorScheme(scheme);
      await browser.size({ width: 1280, height: 1500, phone: false });
      await shot(browser, `page-${scheme}`);
      await browser.size({ width: 700, height: 1500, phone: false });
      await shot(browser, `page-narrow-${scheme}`);
      await browser.size({ width: 390, height: 1700, phone: true });
      await shot(browser, `page-phone-width-${scheme}`);
    }
    await browser.colorScheme("light");
    await browser.size(DESKTOP);
  });

  it("has the row in a phone's drawer too, and an earlier reading says that it is one", async () => {
    world.reads.orchard = () => Promise.reject(new Error("down"));
    await minuteLater("Orchard AI");
    await coding();
    await browser.wait(`document.querySelector(${JSON.stringify(ROW)}) !== null`);
    assert.match(await browser.evaluate(`document.querySelector(${JSON.stringify(ROW)}).getAttribute("aria-label")`), /, Behind pace, as of \d+:\d\d [AP]M$/);
    await shot(browser, "sidebar-old");
    await browser.colorScheme("dark");
    await shot(browser, "sidebar-old-dark");
    await browser.colorScheme("light");
    await browser.size(PHONE);
    await browser.click("[data-coding-rail-open]");
    await browser.wait(`document.querySelector(${JSON.stringify(ROW)})?.getBoundingClientRect().left >= 0`);
    await shot(browser, "sidebar-phone-width");
    // Closed by hand: a wider window closes it too, and that goes back in the history while the next case opens a page.
    await browser.back();
    await browser.wait(`!location.search.includes("sheet") && !(document.querySelector(${JSON.stringify(ROW)})?.getBoundingClientRect().right > 0)`);
    await browser.size(DESKTOP);
  });

  it("shows whoever manages nothing neither a row nor a provider", async () => {
    await signIn(r, browser, await r.person("Vera", "viewer", orchard));
    await browser.open(`${origin(r)}/?app=${UsageApp}`);
    await says("Nothing to show");
    await shot(browser, "page-nothing-to-show");
    await coding(`${pi}/${orchard}`);
    await browser.evaluate("new Promise((resolve) => setTimeout(() => resolve(null), 1000))");
    assert.equal(await browser.evaluate(`document.querySelector(${JSON.stringify(ROW)})`), null);
    await browser.leave();
    assert.deepEqual(browser.errors, []);
  });
});

describe("a page as somebody has it who uses many providers", { skip: BROWSER_SKIP }, () => {
  let r: Roam;
  let browser: Browser;
  const box = (name: string, state: string) => `[...document.querySelectorAll('[data-usage-provider="${name}"][data-usage-state="${state}"]')][0]`;
  before(async () => {
    const iso = (seconds: number) => new Date(soon(seconds) * 1000).toISOString();
    world.reads.anthropic = () => ({
      windows: [
        { key: "five_hour", title: "5-hour", usedPercent: 38, seconds: 5 * HOUR, resetAt: soon(2.7 * HOUR) },
        { key: "seven_day", title: "7-day", usedPercent: 61, seconds: 7 * DAY, resetAt: soon(2.4 * DAY) },
      ],
    });
    servers["chatgpt.com"] = () => Response.json({ plan_type: "pro", rate_limit: { primary_window: { used_percent: 22, limit_window_seconds: 5 * HOUR, reset_at: soon(1.4 * HOUR) }, secondary_window: { used_percent: 74, limit_window_seconds: 7 * DAY, reset_at: soon(3.1 * DAY) } } });
    servers["openrouter.ai"] = ({ url }) =>
      url.endsWith("/key") ? Response.json({ data: { limit: 50, limit_reset: "monthly", limit_remaining: 31.6, usage_daily: 0.8, usage_weekly: 4.1, usage_monthly: 18.4 } }) : url.endsWith("/credits") ? Response.json({ data: { total_credits: 60, total_usage: 41.6 } }) : new Response(null, { status: 404 });
    servers["cli-chat-proxy.grok.com"] = ({ url }) =>
      url.endsWith("/settings") ? Response.json({ subscription_tier_display: "SuperGrok" }) : Response.json({ config: { creditUsagePercent: 12, currentPeriod: { type: "WEEKLY", start: iso(-2 * DAY), end: iso(5 * DAY) } } });
    servers["opencode.ai"] = () => Response.json({ usage: { rolling: { percent: 9, resetsAt: iso(3.3 * HOUR) }, weekly: { percent: 41, resetsAt: iso(3.6 * DAY) }, monthly: { percent: 28, resetsAt: iso(19 * DAY) } } });
    for (const host of ["auth.openai.com", "auth.x.ai", "platform.claude.com"]) servers[host] = () => new Response(null, { status: 404 });
    r = await roam({
      models: {
        anthropic: { apiKey: "made-up" },
        omlx: { baseUrl: "http://127.0.0.1:8000/v1", api: "openai-completions", apiKey: "made-up", models: [{ id: "m", name: "M" }] },
      },
    });
    await r.signIn("openai-codex", "OpenAI Codex", plan("made-up"));
    await r.signIn("openai", "OpenAI", plan("made-up"));
    await r.signIn("openrouter", "OpenRouter", { type: "api_key", key: "made-up" });
    await r.signIn("xai", "xAI", plan("made-up"));
    await r.signIn("opencode-go", "OpenCode Go", { type: "api_key", key: "made-up" });
    browser = await Browser.start();
    await browser.size({ width: 1280, height: 1700, phone: false });
    await browser.colorScheme("light");
    const pi: string = await r.place(PI_WORKSPACE, async (place) => place.info.value.workspace);
    await signIn(r, browser, await r.person("Ann", "admin", pi));
  });
  after(async () => {
    await browser?.close();
    await r?.close();
    for (const host of Object.keys(servers)) delete servers[host];
  });

  const open = async (count: number) => {
    await browser.open(`${origin(r)}/?app=${UsageApp}`);
    await browser.wait(`document.querySelectorAll("[data-usage-provider]").length === ${count}`);
  };
  const both = async (name: string) => {
    for (const scheme of ["light", "dark"] as const) {
      await browser.colorScheme(scheme);
      await shot(browser, `${name}-${scheme}`);
    }
    await browser.colorScheme("light");
  };

  it("leads from a provider kept in models.json to Pi Roam's own sign-in for it", async () => {
    await open(7);
    await browser.wait(`${box("Anthropic", "needsSignIn")} !== undefined`);
    await browser.evaluate(`${box("Anthropic", "needsSignIn")}.scrollIntoView({ block: "center" })`);
    assert.match(await browser.evaluate(`${box("Anthropic", "needsSignIn")}.innerText`), /This sign-in comes from models\.json, and Pi Roam uses it for chats only\. Sign in to Anthropic here as well to see your plan's usage\. Your chats go on as before\./);
    await both("sign-in-row");
    await browser.evaluate(`${box("Anthropic", "needsSignIn")}.querySelector("button").click()`);
    await browser.wait(`document.body.innerText.includes("Anthropic (Claude Pro/Max)")`);
    await both("sign-in-sheet");
    await browser.back();
    await browser.wait(`!document.body.innerText.includes("Anthropic (Claude Pro/Max)")`);
  });

  it("shows them all once it is signed in to, and asks for no more", async () => {
    await r.signIn("anthropic", "Claude", plan("sk-ant-oat01-MADE-UP"));
    await eventually("Claude's usage", async () => (await r.usage("Claude"))?.state === "ok");
    await open(8);
    for (const name of ["Claude", "OpenAI Codex", "OpenAI", "OpenRouter", "xAI", "OpenCode Go"]) await browser.wait(`${box(name, "ok")} !== undefined`);
    await browser.wait(`${box("omlx", "local")} !== undefined`);
    assert.equal(await browser.evaluate(`${box("Anthropic", "needsSignIn")}.querySelector("button")`), null);
    assert.match(await browser.evaluate(`${box("Anthropic", "needsSignIn")}.innerText`), /Your plan's usage is under Claude\. Your chats use this one\./);
    await both("many-providers");
    assert.deepEqual(browser.errors, []);
  });
});
