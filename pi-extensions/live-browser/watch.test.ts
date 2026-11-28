import { afterEach, describe, expect, it } from "vitest";
import { CdpSocket } from "./cdp.ts";
import { Driver, TestBrowser, until } from "./test-browser.ts";
import { BrowserWatch, type Activity } from "./watch.ts";

const cleanups: (() => Promise<void> | void)[] = [];
afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) await cleanup();
});

async function setup() {
  const browser = await TestBrowser.launch();
  cleanups.push(() => browser.close());
  const agent = await Driver.connect(browser.socketUrl);
  cleanups.push(() => agent.close());
  const before = await agent.open("<title>Before</title>before");
  const seen: Activity[] = [];
  const watch = await BrowserWatch.open(browser.endpoint, (_watch, activity) =>
    seen.push(activity),
  );
  cleanups.push(() => watch.close());
  return { browser, agent, watch, seen, before };
}

describe("BrowserWatch", () => {
  it("follows the agent's tabs: created, navigated, and brought to the front", async () => {
    const { agent, watch, seen, before } = await setup();
    // A tab the browser already had is not activity.
    expect(watch.pages.has(before)).toBe(true);
    expect(watch.frontPage()).toBe(before);
    expect(seen).toEqual([]);

    const a = await agent.open("<title>A</title>a");
    await until(() => seen.some((activity) => activity.targetId === a), "tab A");
    expect(seen[0]).toEqual({ targetId: a, reason: "created" });
    // The new tab came to the front, which the next read of the tab order sees.
    await until(() => watch.frontPage() === a, "tab A in front", 5_000);

    seen.length = 0;
    await agent.navigate(before, "<title>Moved</title>moved");
    await until(() => seen.length > 0, "the navigation");
    expect(seen).toContainEqual({ targetId: before, reason: "navigated" });

    // Bringing a tab to the front sends no CDP event; the front tab is read every second.
    seen.length = 0;
    await agent.activate(before);
    await until(
      () => seen.some((activity) => activity.reason === "activated"),
      "the activation",
      5_000,
    );
    expect(seen).toContainEqual({ targetId: before, reason: "activated" });
    expect(watch.frontPage()).toBe(before);
  });

  it("streams a tab's frames, and leaves the browser as it found it", async () => {
    const { browser, watch, before } = await setup();
    const pagesBefore = await browser.pages();
    const frames: Buffer[] = [];
    const stop = await watch.screencast(before, (jpeg) => frames.push(jpeg));
    await until(() => frames.length > 0, "a frame");
    expect(frames[0]!.subarray(0, 2)).toEqual(Buffer.from([0xff, 0xd8]));
    await stop();
    watch.close();
    await watch.closed;
    expect(browser.running).toBe(true);
    const tabs = (pages: { id: string; url: string }[]) =>
      pages.map((page) => `${page.id} ${page.url}`).sort();
    expect(tabs(await browser.pages())).toEqual(tabs(pagesBefore));
  });

  it("refuses to drive the browser: only discovery and screencast are sent", async () => {
    const { browser } = await setup();
    const cdp = await CdpSocket.connect(browser.socketUrl);
    cleanups.push(() => cdp.close());
    for (const method of [
      "Target.createTarget",
      "Target.closeTarget",
      "Target.activateTarget",
      "Page.navigate",
      "Page.bringToFront",
      "Runtime.evaluate",
      "Input.dispatchMouseEvent",
      "Browser.close",
    ])
      await expect(cdp.send(method, {})).rejects.toThrow("the live view only watches the browser");
    expect(browser.running).toBe(true);
  });
});
