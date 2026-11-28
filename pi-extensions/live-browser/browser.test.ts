import { existsSync, readdirSync } from "node:fs";
import { createServer, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { afterAll, afterEach, beforeAll, describe, expect, it } from "vitest";
import { findChromium, LiveBrowser, VIEWPORT } from "./browser.ts";

// These drive a real headless Chromium: Playwright's headless shell, Chromium, or Chrome
// (`findChromium`). Without one the tests fail, as the plugin would.
const chrome = findChromium();

/** A small site: a search form, links, a new-tab link, dialogs, and a page to scroll. */
const PAGES: Record<string, (query: URLSearchParams) => string> = {
  "/": () => `<!doctype html><title>Parks</title>
    <h1>Find a park</h1>
    <form action="/results"><label>Park <input name="q" value="old"></label></form>
    <p><a href="/next">Next page</a> <a href="/popup" target="_blank">In a new tab</a></p>
    <button onclick="document.title = confirm('Delete everything?') ? 'confirmed' : 'kept'">Delete</button>
    <button onclick="alert('Saved'); document.title = 'after alert'">Save</button>`,
  "/results": (query) =>
    `<!doctype html><title>Results</title><h1>Results for ${query.get("q")}</h1>`,
  "/next": () => `<!doctype html><title>Next</title><h1>Next page</h1>`,
  "/popup": () => `<!doctype html><title>Popup</title><h1>Opened from a link</h1>`,
  "/long": () => `<!doctype html><title>top</title>
    <body style="height: 5000px" onscroll="document.title = 'at ' + scrollY">
    <script>addEventListener('scroll', () => document.title = 'at ' + Math.round(scrollY))</script>
    <h1>Long</h1></body>`,
};

let server: Server;
let origin: string;
beforeAll(async () => {
  if (!chrome)
    throw new Error(
      "No Chromium: install Playwright's chromium-headless-shell or set LIVE_BROWSER_CHROME",
    );
  server = createServer((request, response) => {
    const url = new URL(request.url ?? "/", "http://localhost");
    const page = PAGES[url.pathname];
    response.writeHead(page ? 200 : 404, { "content-type": "text/html" });
    response.end(page ? page(url.searchParams) : "missing");
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  origin = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
});
afterAll(() => new Promise<void>((resolve) => server.close(() => resolve())));

const browsers: LiveBrowser[] = [];
afterEach(async () => {
  await Promise.all(browsers.splice(0).map((browser) => browser.close()));
});
async function launch(): Promise<LiveBrowser> {
  const browser = await LiveBrowser.launch(chrome!);
  browsers.push(browser);
  return browser;
}

/** The ref the snapshot gives the element whose line contains `text`. */
function refOf(snapshot: string, text: string): string {
  const line = snapshot.split("\n").find((candidate) => candidate.includes(text));
  const ref = line?.match(/\[ref=(e\d+)\]/)?.[1];
  if (!ref) throw new Error(`No ref for ${text} in:\n${snapshot}`);
  return ref;
}

describe("LiveBrowser", () => {
  it("reads a page, types into a field by ref, and submits it", async () => {
    const browser = await launch();
    expect(await browser.navigate(`${origin}/`)).toMatchObject({
      title: "Parks",
      url: `${origin}/`,
    });
    const page = await browser.snapshot();
    expect(page.text).toContain('- heading "Find a park" [level=1]');

    const state = await browser.type({ ref: refOf(page.text, 'textbox "Park"') }, "tiger", true);

    // What the field held was replaced, and Enter submitted the form.
    expect(state).toMatchObject({ title: "Results", url: `${origin}/results?q=tiger` });
    expect((await browser.snapshot()).text).toContain('heading "Results for tiger"');
  });

  it("clicks by ref, and refuses a ref the page no longer has", async () => {
    const browser = await launch();
    await browser.navigate(`${origin}/`);
    const page = await browser.snapshot();
    const next = refOf(page.text, 'link "Next page"');

    expect(await browser.click({ ref: next })).toMatchObject({
      title: "Next",
      url: `${origin}/next`,
    });
    await expect(browser.click({ ref: next })).rejects.toThrow("Take a new snapshot");
    await expect(browser.click({ ref: "e99" })).rejects.toThrow(
      "No element e99 in the last snapshot",
    );
  });

  it("follows a link that opens a new tab in its one page", async () => {
    const browser = await launch();
    await browser.navigate(`${origin}/`);
    const page = await browser.snapshot();
    await browser.click({ ref: refOf(page.text, 'link "In a new tab"') });

    const deadline = Date.now() + 10_000;
    let title = "";
    while (title !== "Popup" && Date.now() < deadline) {
      title = (await browser.snapshot()).state.title;
      if (title !== "Popup") await new Promise((resolve) => setTimeout(resolve, 200));
    }
    expect(title).toBe("Popup");
  });

  it("declines a confirm, accepts an alert, and says so in the next state", async () => {
    const browser = await launch();
    await browser.navigate(`${origin}/`);
    const page = await browser.snapshot();

    const declined = await browser.click({ ref: refOf(page.text, 'button "Delete"') });
    expect(declined.title).toBe("kept");
    expect(declined.dialogs).toEqual(['confirm "Delete everything?": declined']);

    const accepted = await browser.click({ ref: refOf(page.text, 'button "Save"') });
    expect(accepted.title).toBe("after alert");
    expect(accepted.dialogs).toEqual(['alert "Saved": accepted']);
  });

  it("scrolls the page and presses keys", async () => {
    const browser = await launch();
    await browser.navigate(`${origin}/long`);
    expect((await browser.scroll("down", 900)).title).toBe("at 900");
    expect((await browser.press("Home")).title).toBe("at 0");
    await expect(browser.press("F13")).rejects.toThrow("Unknown key");
  });

  it("does not wait for a load that a same-page address never fires", async () => {
    const browser = await launch();
    await browser.navigate(`${origin}/`);
    const started = Date.now();
    expect(await browser.navigate(`${origin}/#find`)).toMatchObject({ url: `${origin}/#find` });
    expect(Date.now() - started).toBeLessThan(5_000);
  });

  it("opens only web addresses", async () => {
    const browser = await launch();
    await expect(browser.navigate("file:///etc/passwd")).rejects.toThrow("Not a web address");
    await expect(browser.navigate("javascript:alert(1)")).rejects.toThrow("Not a web address");
    await expect(browser.navigate("example.com")).rejects.toThrow("Not a web address");
  });

  it("takes a screenshot whose pixels are click coordinates", async () => {
    const browser = await launch();
    await browser.navigate(`${origin}/`);
    const shot = await browser.screenshot();
    const jpeg = Buffer.from(shot.data, "base64");
    expect(shot.mimeType).toBe("image/jpeg");
    expect(jpegSize(jpeg)).toEqual(VIEWPORT);
    await expect(browser.click({ x: VIEWPORT.width, y: 10 })).rejects.toThrow("outside");
  });

  it("deletes its profile when it closes", async () => {
    const before = profiles();
    const browser = await LiveBrowser.launch(chrome!);
    const created = profiles().filter((name) => !before.includes(name));
    expect(created).toHaveLength(1);
    await browser.close();
    expect(existsSync(`${tmpdir()}/${created[0]}`)).toBe(false);
    expect(browser.isClosed).toBe(true);
  });
});

function profiles(): string[] {
  return readdirSync(tmpdir()).filter((name) => name.startsWith("oppi-live-browser-"));
}

/** A JPEG's size from its first start-of-frame marker. */
function jpegSize(jpeg: Buffer): { width: number; height: number } {
  let offset = 2;
  while (offset < jpeg.length) {
    const marker = jpeg[offset + 1]!;
    const length = jpeg.readUInt16BE(offset + 2);
    if (marker >= 0xc0 && marker <= 0xc3)
      return { width: jpeg.readUInt16BE(offset + 7), height: jpeg.readUInt16BE(offset + 5) };
    offset += 2 + length;
  }
  throw new Error("No JPEG frame header");
}
