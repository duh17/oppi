// The project rows of Pi Roam's own sidebar, in a browser: `PI_ROAM_BROWSER_TESTS=1 CHROMIUM_BIN=… npm test`; else skipped.

import assert from "node:assert/strict";
import { cpSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import { BACKGROUND_CONTEXT as context, SIGN_IN_STORAGE, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { CodingApp, Project } from "@earendil-works/pi-roam/v1/coding";
import { ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { Browser, BROWSER_SKIP, DESKTOP, owner, type PagePerson, person } from "@earendil-works/pi-roam/v1/testing";
import { type PlainIcon, ProjectIcons } from "../icons/contract.ts";
import { GLOBAL, type Roam, roam } from "./roam.ts";

describe("a project's row", { skip: BROWSER_SKIP }, () => {
  let pi: Roam;
  let ann: PagePerson;
  const id: Record<string, string> = {};
  const pages: Browser[] = [];
  before(async () => {
    pi = await roam();
    await pi.ranBefore();
    ann = await owner(pi.server, context);
    for (const [name, inside, icon] of [
      ["Orchard", GLOBAL, { kind: "emoji", value: "🍎" }],
      ["Greenhouse", "Orchard", null],
      ["Cellar notes", GLOBAL, null],
      ["Barrels", "Cellar notes", null],
    ] as const) {
      const made = await pi.at(ann, inside === GLOBAL ? GLOBAL : id[inside]!, (held, ctx) => held.makeWorkspace({ kind: Project.name, name, input: { folder: pi.server.home } }, ctx));
      id[name] = made.workspace;
      if (icon) await pi.as(ann, async (ctx) => (await ctx.get(ProjectIcons, {})).choose({ project: made.workspace as WorkspaceId, icon: icon as PlainIcon }, ctx));
    }
    const picture = Buffer.from("R0lGODlhAQABAIAAAP8AAAAAACH5BAAAAAAALAAAAAABAAEAAAICRAEAOw==", "base64");
    await pi.as(ann, async (ctx) => (await ctx.get(ProjectIcons, {})).choosePicture({ project: id.Greenhouse as WorkspaceId, picture }, ctx));
  });
  after(async () => {
    for (const page of pages) await page.close();
    await pi?.close();
  });

  const button = (name: string) => `document.querySelector('[data-coding-fold="${id[name]}"]')`;
  const row = (name: string) => `document.querySelector('[data-coding-row="${id[name]}"]')`;
  /** The page as `who` sees it. */
  const open = async (who: PagePerson) => {
    const { token } = await pi.server.host.root(
      async (ctx) => (await ctx.get(SignIns, {})).issue({ person: who.person, name: who.name, provider: "test", subject: who.person, label: "browser test", kind: "browser" }, ctx),
      context,
    );
    const page = await Browser.start();
    pages.push(page);
    await page.size(DESKTOP);
    const origin = `http://127.0.0.1:${pi.server.port}`;
    await page.open(`${origin}/_pi-roam/signed-in`);
    await page.evaluate(`localStorage.setItem(${JSON.stringify(SIGN_IN_STORAGE)}, ${JSON.stringify(token)})`);
    await page.open(`${origin}/?app=${CodingApp}`);
    return page;
  };
  const menu = async (page: Browser, name: string): Promise<string[]> => {
    await page.evaluate(`${row(name)}.closest('[class*=rail_line]').querySelector('[data-coding-more]').click()`);
    await page.wait(`document.querySelector('[role=menuitem]') !== null`);
    const items = (await page.evaluate(`[...document.querySelectorAll('[role=menuitem]')].map((each) => each.textContent)`)) as string[];
    await page.escape();
    await page.wait(`document.querySelector('[role=menuitem]') === null`);
    return items;
  };
  /** The drawings that show in an element, by their paths. */
  const shown = (page: Browser, element: string) => page.evaluate(`[...${element}.querySelectorAll('svg')].filter((svg) => svg.checkVisibility()).map((svg) => svg.innerHTML).join()`) as Promise<string>;
  const ours = `document.querySelectorAll('[class*=icons_]').length`;
  /** The icons' own settings file. */
  const file = async (value: object) => {
    writeFileSync(join(pi.server.dataDir, "oppi.mobile.icons.json"), JSON.stringify(value), { mode: 0o600 });
    await (await pi.server.host.registry(ServerRuntime, context)).value.config.check(context);
  };

  it("shows at rest whether it is open, with an icon of its own too, and moves no name", async () => {
    const page = await open(ann);
    await page.wait(`${button("Orchard")}?.textContent.includes("🍎")`);
    const cue = (name: string) => `${button(name)}.querySelector('[class*=icons_cue]')`;
    const look = () => page.evaluate(`[${cue("Orchard")}.checkVisibility(), getComputedStyle(${cue("Orchard")}.firstChild).rotate]`);
    const folded = await look();
    await page.evaluate(`${button("Orchard")}.click()`);
    await page.wait(`${button("Orchard")}.getAttribute('aria-expanded') === "true"`);
    const opened = await look();
    assert.deepEqual([folded, opened], [[true, "-90deg"], [true, "none"]]);
    assert.equal(await page.evaluate(`${cue("Orchard")}.closest('button') === ${button("Orchard")}`), true);
    // A folder says it itself.
    assert.equal(await page.evaluate(`${cue("Cellar notes")}`), null);
    const left = (name: string) => page.evaluate(`${row(name)}.getBoundingClientRect().left`);
    assert.equal(await left("Orchard"), await left("Cellar notes"));
    await page.wait(`${button("Greenhouse")}?.querySelector('img') != null && ${cue("Greenhouse")}.checkVisibility()`);
    // Roam says what its page reads for nothing once that goes.
    await page.leave();
    assert.deepEqual(page.errors, []);
  });

  it("folds by a click on the chevron before its icon, at every depth", async () => {
    const page = await open(ann);
    const address = await page.evaluate("location.pathname");
    const is = (name: string, opened: boolean) => page.wait(`${button(name)}?.getAttribute('aria-expanded') === "${opened}"`);
    const click = async (x: number, y: number) => {
      // The pointer is on the row first: Roam shows its own chevron then, and ours is hidden.
      for (const type of ["mouseMoved", "mousePressed", "mouseReleased"]) await page.call("Input.dispatchMouseEvent", { type, x, y, button: type === "mouseMoved" ? "none" : "left", clickCount: 1 });
    };
    const away = () => page.call("Input.dispatchMouseEvent", { type: "mouseMoved", x: 900, y: 700 });
    for (const name of ["Orchard", "Greenhouse"]) {
      await page.wait(`${button(name)}?.querySelector('[class*=icons_cue]')?.checkVisibility() === true`);
      const { x, y, edge, start } = (await page.evaluate(`(() => {
        const [cue, line] = [${button(name)}.querySelector('[class*=icons_cue]').getBoundingClientRect(), ${row(name)}.closest('[class*=rail_line]').getBoundingClientRect()];
        return { x: cue.x + cue.width / 2, y: cue.y + cue.height / 2, edge: line.x, start: cue.x };
      })()`)) as Record<"x" | "y" | "edge" | "start", number>;
      const at = (left: number) => page.evaluate(`document.elementFromPoint(${left}, ${y}).closest('button, a') === ${button(name)}`);
      // What is before the chevron stays the row's, to open and to drag.
      assert.deepEqual([await at(start + 1), await at(start - 2), start > edge], [true, false, true], name);
      await click(x, y);
      await is(name, true);
      if (name === "Greenhouse") {
        await click(x, y);
        await is(name, false);
      }
      assert.equal(await page.evaluate("location.pathname"), address);
      await away();
    }
  });

  it("says in the open picker that icons are off", async () => {
    const page = await open(ann);
    await page.wait(`${button("Orchard")}?.querySelector('[class*=icons_cue]') != null`);
    await page.evaluate(`${row("Orchard")}.closest('[class*=rail_line]').querySelector('[data-coding-more]').click()`);
    await page.wait(`document.querySelector('[role=menuitem]') !== null`);
    await page.evaluate(`[...document.querySelectorAll('[role=menuitem]')].find((each) => each.textContent.includes('Icon…')).click()`);
    const sheet = `document.querySelector('[data-sheet-frame]')`;
    await page.wait(`${sheet}?.querySelector('[data-oppi-icon-emoji]') != null`);
    await file({ off: true });
    try {
      await page.wait(`${sheet}.textContent.includes("turned off") && ${sheet}.querySelector('[data-oppi-icon-emoji]') === null`);
    } finally {
      await file({});
    }
    await page.wait(`${sheet}.querySelector('[data-oppi-icon-emoji]') !== null`);
  });

  it("shows Roam's open folder for a project one only passes through", async () => {
    const rob = await person(pi.server, { name: "Rob", in: [id.Barrels as WorkspaceId], role: "viewer" }, context);
    const page = await open(rob);
    const through = `document.querySelector('[data-coding-inert="${id["Cellar notes"]}"]')`;
    await page.wait(`${through} !== null && ${button("Barrels")} !== null`);
    // Ours are there by then.
    await page.wait(`${button("Barrels")}.querySelector('[class*=icons_]') !== null`);
    const folded = async (is: boolean) => {
      await page.evaluate(`${button("Barrels")}.getAttribute('aria-expanded') === "${is}" && ${button("Barrels")}.click()`);
      await page.wait(`${button("Barrels")}.getAttribute('aria-expanded') === "${!is}"`);
      return shown(page, button("Barrels"));
    };
    const opened = await folded(false);
    assert.notEqual(opened, await folded(true));
    assert.equal(await shown(page, through), opened);
  });

  it("is Roam's own while the icons are off, and while their server half is away", async () => {
    const page = await open(ann);
    await page.wait(`${ours} > 0`);
    assert.ok((await menu(page, "Orchard")).includes("Icon…"));
    await file({ off: true });
    await page.wait(`${ours} === 0`);
    assert.ok((await shown(page, button("Orchard"))).includes("<path"));
    assert.ok(!(await menu(page, "Orchard")).includes("Icon…"));
    await file({});
    await page.wait(`${button("Orchard")}.textContent.includes("🍎")`);

    const half = join(pi.dir, "oppi/server.ts");
    const whole = readFileSync(half, "utf8");
    writeFileSync(half, whole.replace("  icons(host);\n", ""));
    await pi.server.apply(context);
    const later = await open(ann);
    await later.wait(`${button("Orchard")} !== null`);
    await new Promise((resolve) => setTimeout(resolve, 1_000));
    assert.equal(await later.evaluate(ours), 0);
    assert.ok((await shown(later, button("Orchard"))).includes("<path"));
    assert.deepEqual(later.errors, []);
    writeFileSync(half, whole);
    await pi.server.apply(context);
    await later.wait(`${button("Orchard")}?.textContent.includes("🍎")`);
  });

  it("is another plugin's once that draws it, in place, and ours again when it goes", async () => {
    const page = await open(ann);
    await page.wait(`${button("Orchard")}?.textContent.includes("🍎")`);
    await page.evaluate("globalThis.sameDocument = true");
    cpSync(join(import.meta.dirname, "plugins/rows"), join(pi.server.userRoot, "rows"), { recursive: true });
    await pi.server.apply(context);
    await page.wait(`${button("Orchard")}?.querySelector('[data-theirs]') != null && ${ours} === 0`);
    assert.ok(!(await menu(page, "Orchard")).includes("Icon…"));
    const { plugins } = (await pi.server.host.registry(ServerRuntime, context)).value;
    assert.equal((await plugins.change({ kind: "switch", request: { plugins: ["zeta.rows" as never], on: false } }, context)).kind, "delivered");
    await page.wait(`${button("Orchard")}?.textContent.includes("🍎")`);
    assert.equal(await page.evaluate("globalThis.sameDocument"), true);
  });
});
