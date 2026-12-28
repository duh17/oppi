// A board's page as the app shows it, under a browser's own pen and touches, and the same board on the desktop:
// `PI_ROAM_BROWSER_TESTS=1 CHROMIUM_BIN=… npm test`; else skipped.

import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, PI_WORKSPACE, until as untilIs, withTicks, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { BoardKind, type Item } from "@earendil-works/pi-roam/v1/canvas";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { type Browser, BROWSER_SKIP, DESKTOP, person, type Viewport } from "@earendil-works/pi-roam/v1/testing";
import { openPage, type Pi, pi, until, wait } from "./setup.ts";

const BOARD = `document.querySelector("[data-canvas-surface]") !== null`;
const PHONE = { width: 390, height: 700, phone: true };
/** What the app's side of a page is: the handler its web view has, and all it heard. */
const APP = `if (self === top) {
  globalThis.heard = [];
  globalThis.webkit = { messageHandlers: { piHost: { postMessage: (message) => heard.push(message) } } };
}`;
const LOOK = { scheme: "light", background: "#f4f3efff", surface: "#ffffffff", text: "#222222ff", secondaryText: "#6b6259ff", tint: "#2766a8ff", onTint: "#ffffffff", fill: "#e6e5e2ff", separator: "#e2e0daff", corner: 16, textSize: 17 };
const say = (page: Browser, message: object) => page.evaluate(`void dispatchEvent(new CustomEvent("pi-host", { detail: ${JSON.stringify(message)} }))`);
const dress = (page: Browser, values: object = {}) => say(page, { kind: "oppi.dress", version: 1, values: { ...LOOK, ...values } });
const inApp = (workspace: string, thing: string) => `/at/w/${workspace}/t/${thing}?app=oppi.mobile.thing`;

describe("a board's page", { skip: BROWSER_SKIP }, () => {
  let its: Pi;
  let orchard = "";
  const pages: Browser[] = [];
  before(async () => {
    its = await pi();
    orchard = await make(PI_WORKSPACE, Project.name, "Orchard", { folder: its.roam.server.home });
  });
  after(async () => {
    for (const page of pages) await page.close();
    await its?.roam.close();
  });

  const make = async (inside: string, kind: string, name: string, input: object = {}) => (await its.roam.at(its.ann, inside, (place, ctx) => place.makeWorkspace({ kind, name, input }, ctx))).workspace;
  const newChat = (name: string) => make(orchard, SessionWorkspace.name, name);
  const newBoard = async (workspace: string, name: string) => (await its.roam.at(its.ann, workspace, (place, ctx) => place.makeThing({ kind: BoardKind.name, name, input: {} }, ctx))).thing;
  const items = (workspace: string, thing: string) =>
    its.roam.as(its.ann, async (ctx) => {
      const board = withTicks(await ctx.get(BoardKind.contract, { workspace, thing } as never), "read")!;
      return [...(await untilIs(board.items, () => true, ctx as Ctx)).rows] as Item[];
    });
  /** A page at `path`, signed in as `who`. `app`: as the app's web view, which it then dresses by `dress`. */
  const open = async (path: string, { app = true, size = { width: 744, height: 1000, phone: true } as Viewport, who = its.ann, before = "" } = {}) => {
    const page = await openPage(its, { path: "/_pi-roam/signed-in", size, provider: "oppi.mobile", who });
    pages.push(page);
    await page.call("Page.addScriptToEvaluateOnNewDocument", { source: (app ? APP : "") + before });
    await page.open(`http://127.0.0.1:${its.roam.server.port}${path}`);
    return page;
  };

  /** A new board, in a chat of its own, in the app's page. */
  const opened = async (values: object, options: Parameters<typeof open>[1] = {}) => {
    const chat = await newChat("Garden");
    const board = await newBoard(chat, "Garden plan");
    const page = await open(inApp(chat, board), options);
    await page.wait(BOARD);
    await dress(page, values);
    await page.wait(`document.adoptedStyleSheets.length > 0 && document.documentElement.dataset.oppiDress !== undefined`);
    await wait(100);
    return { page, chat, board, strokes: () => strokesOf(chat, board) };
  };
  /** The points of each stroke on the board, by how many. */
  const strokesOf = async (chat: string, board: string) => (await items(chat, board)).flatMap(({ body }) => (body.kind === "pencil" ? [body.points.length / 2] : []));
  const pen = (page: Browser, type: "mousePressed" | "mouseMoved" | "mouseReleased", x: number, y: number) =>
    page.call("Input.dispatchMouseEvent", { type, x, y, button: "left", buttons: type === "mouseReleased" ? 0 : 1, clickCount: 1, pointerType: "pen", force: 0.5 });
  const touch = (page: Browser, type: "touchStart" | "touchMove" | "touchEnd", ...at: [x: number, y: number, id: number][]) =>
    page.call("Input.dispatchTouchEvent", { type, touchPoints: at.map(([x, y, id]) => ({ x, y, id })) });
  /** Where the board stands, and how large. */
  const view = async (page: Browser) => {
    const [zoom = 0, x = 0, y = 0] = [...(await page.evaluate<string>(`document.querySelector("[data-canvas-surface] g").getAttribute("transform")`)).matchAll(/-?[\d.]+(?:e-?\d+)?/g)].map(Number);
    return { zoom, x, y };
  };
  const line = async (page: Browser, to: number, each: (step: number) => Promise<unknown> = async () => {}) => {
    await pen(page, "mousePressed", 100, 300);
    for (let step = 1; step <= to; step += 1) {
      await pen(page, "mouseMoved", 100 + step * 6, 300);
      await each(step);
    }
    await pen(page, "mouseReleased", 100 + to * 6, 300);
  };
  const drag = async (page: Browser) => {
    const { x, y } = await page.evaluate<{ x: number; y: number }>(`document.querySelector("[data-canvas-surface],[data-other=surface]").getBoundingClientRect().toJSON()`);
    await touch(page, "touchStart", [x + 100, y + 200, 1]);
    for (let step = 1; step <= 20; step += 1) await touch(page, "touchMove", [x + 100 + step * 8, y + 200 + step * 4, 1]);
    await touch(page, "touchEnd");
  };
  const pinch = async (page: Browser) => {
    await touch(page, "touchStart", [130, 400, 1]);
    await touch(page, "touchStart", [130, 400, 1], [260, 400, 2]);
    for (let step = 1; step <= 10; step += 1) await touch(page, "touchMove", [130 - step * 6, 400, 1], [260 + step * 6, 400, 2]);
    await touch(page, "touchEnd");
  };
  const tool = (page: Browser) => page.evaluate<string>(`document.querySelector("[data-canvas-surface]").dataset.cursor`);
  type Menu = readonly { readonly id: string; readonly title: string; readonly destructive?: boolean }[];
  const said = `heard.findLast(({ kind }) => kind === "oppi.page")`;
  /** The app's menu once `is` holds for it. */
  const menu = async (page: Browser, is: string): Promise<Menu> => {
    await page.wait(`((menu) => ${is})(${said}?.menu ?? [])`);
    return page.evaluate(`${said}.menu`);
  };
  const press = async (page: Browser, title: string) => say(page, { kind: "oppi.run", id: (await page.evaluate<Menu>(`${said}.menu`)).find((each) => each.title === title)?.id });

  it("lets only the pen draw, with every point it gave, while a finger moves the board and two pinch", async () => {
    const { page, strokes } = await opened({ pencilOnly: true });
    await page.evaluate(`globalThis.moves = 0; globalThis.own = []; addEventListener("pointermove", (event) => { if (event.isTrusted) moves += 1; else own.push(event.getCoalescedEvents().map(({ clientX }) => clientX).join() === String(event.clientX)); }, true)`);
    await pen(page, "mousePressed", 100, 300);
    // As fast as they come: the browser joins what falls into one frame, as an iPad does with a pen's 240 a second.
    await Promise.all(Array.from({ length: 240 }, (_, at) => pen(page, "mouseMoved", 100 + at * 2.2, 300 + 60 * Math.sin(at / 9))));
    await pen(page, "mouseReleased", 628, 300);
    const [points = 0] = await until("the stroke", async () => (await strokes()).length > 0 && strokes());
    assert.ok(points >= 238, `${points} of 240 points`);
    assert.ok((await page.evaluate<number>("moves")) < 200, "the browser joined none of them, so this shows nothing");
    // Each of those it is given one by one answers for itself, should Roam ask it.
    assert.deepEqual(await page.evaluate(`[own.length > 200, own.every(Boolean)]`), [true, true]);
    const start = await view(page);
    await drag(page);
    const moved = await view(page);
    assert.ok(moved.x - start.x > 100 && moved.y - start.y > 40 && moved.zoom === start.zoom, JSON.stringify([start, moved]));
    await pinch(page);
    assert.ok((await view(page)).zoom > moved.zoom * 1.3);
    assert.equal((await strokes()).length, 1);
    await page.leave();
    assert.deepEqual(page.errors, []);
  });

  for (const pencilOnly of [true, false]) {
    it(`takes no hand for anything while the pen draws, one there before it either${pencilOnly ? "" : ", where a finger may draw too"}`, async () => {
      const { page, strokes } = await opened({ pencilOnly });
      const start = await view(page);
      await line(page, 60, async (step) => {
        if (step === 20) await touch(page, "touchStart", [420, 620, 5]);
        if (step > 20) await touch(page, "touchMove", [420 + step, 620, 5]);
      });
      await touch(page, "touchMove", [500, 620, 5]);
      await touch(page, "touchEnd");
      await until("the first line", async () => (await strokes()).length === 1);
      // The hand first, and it slides before the pen comes down.
      await touch(page, "touchStart", [420, 620, 6]);
      await touch(page, "touchMove", [440, 640, 6]);
      const rested = await view(page);
      await line(page, 60, () => touch(page, "touchMove", [450, 650, 6]));
      await touch(page, "touchEnd");
      assert.deepEqual(await until("both lines", async () => (await strokes()).length > 1 && strokes()), [61, 61]);
      assert.deepEqual(await view(page), rested);
      if (!pencilOnly) assert.deepEqual(rested, start);
      await page.leave();
      assert.deepEqual(page.errors, []);
    });
  }

  it("lets a finger draw as in Roam where the pen isn't alone", async () => {
    for (const values of [{ pencilOnly: false }, {}]) {
      const { page, strokes } = await opened(values, { size: PHONE });
      const start = await view(page);
      await drag(page);
      await until("the finger's line", async () => (await strokes()).length === 1);
      assert.deepEqual(await view(page), start);
      await pinch(page);
      assert.ok((await view(page)).zoom > 1.3);
      assert.equal((await strokes()).length, 1);
    }
  });

  it("writes a text at a finger's tap where only the pen draws", async () => {
    const { page, chat, board } = await opened({ pencilOnly: true });
    await page.evaluate(`document.querySelector("[data-tool=text]").click()`);
    await until("the tool", async () => (await tool(page)) === "text");
    await touch(page, "touchStart", [200, 400, 1]);
    await touch(page, "touchEnd");
    await page.wait(`document.activeElement?.tagName === "TEXTAREA"`);
    await page.call("Input.insertText", { text: "Beans" });
    await page.evaluate("document.activeElement.blur()");
    const [text] = await until("the text", async () => ((now) => now.length > 0 && now)(await items(chat, board)));
    assert.equal(text?.body.kind === "text" && text.body.text, "Beans");
  });

  /** What of the bar a finger hits: each control's place, by looking which one answers at the points around its middle. */
  const HITS = `[...document.querySelectorAll("[data-canvas-bar] button")].filter((each) => each.checkVisibility()).map((each) => {
    const { x, y, width, height } = each.getBoundingClientRect();
    const [left, top] = [x + width / 2, y + height / 2];
    const corners = [[-21, -21], [21, -21], [-21, 21], [21, 21]].filter(([dx, dy]) => document.elementFromPoint(left + dx, top + dy)?.closest("button") === each).length;
    return { name: each.ariaLabel, row: Math.round(top), corners, inside: left - 22 >= 0 && left + 22 <= innerWidth };
  })`;
  type Hit = { readonly name: string; readonly row: number; readonly corners: number; readonly inside: boolean };

  it("has a bar of 44 points for each control, in one row on an iPad mini, two on an iPhone and none cut at 320, without Send to agent", async () => {
    for (const [size, rows] of [[{ width: 744, height: 1000, phone: true }, [16]], [PHONE, [8, 8]], [{ width: 372, height: 700, phone: true }, [8, 8]], [{ width: 371, height: 700, phone: true }, [5, 7, 4]], [{ width: 320, height: 568, phone: true }, [5, 6, 5]]] as const) {
      const { page } = await opened({}, { size });
      const hits = await page.evaluate<Hit[]>(HITS);
      assert.deepEqual(hits.filter(({ corners, inside }) => corners !== 4 || !inside), []);
      assert.deepEqual([...Map.groupBy(hits, ({ row }) => row).values()].map((each) => each.length), rows);
      assert.equal(await page.evaluate(`document.documentElement.scrollWidth <= innerWidth && document.querySelector("[data-canvas-bar]").scrollWidth <= innerWidth`), true);
      // On the page's ground, in the app's look: no band of another.
      for (const scheme of ["light", "dark"]) {
        await dress(page, { scheme, background: scheme === "light" ? "#f4f3efff" : "#1b1d28ff" });
        assert.equal(await page.evaluate(`getComputedStyle(document.querySelector("[data-canvas-bar]")).backgroundColor`), scheme === "light" ? "rgb(244, 243, 239)" : "rgb(27, 29, 40)");
      }
      assert.deepEqual(await page.evaluate(`["send", "clear"].map((name) => document.querySelector("[data-canvas-" + name + "]").checkVisibility())`), [false, false]);
    }
  });

  it("asks before it clears the board, from the app's menu, and has no Clear for who may not", async () => {
    const { page, chat, board, strokes } = await opened({});
    await drag(page);
    await until("the line", async () => (await strokes()).length === 1);
    const all = await menu(page, `menu.some(({ title }) => title === "Clear the board…")`);
    // What the bar shows isn't in the menu again, also what a stroke brought: Undo.
    await page.wait(`document.querySelector("[data-canvas-undo]").disabled === false`);
    await wait(100);
    assert.deepEqual((await page.evaluate<Menu>(`${said}.menu`)).map(({ title }) => title).filter((title) => /^(Pen|Text|Eraser|Undo|Redo)$/.test(title)), []);
    assert.ok(all.some(({ title }) => title === "Fit"));
    assert.deepEqual(all.filter(({ destructive }) => destructive !== undefined).map(({ title, destructive }) => [title, destructive]), [["Clear the board…", true]]);
    await press(page, "Clear the board…");
    await page.wait(`document.querySelector("[data-canvas-clear-confirm]") !== null`);
    assert.equal((await strokes()).length, 1);
    const bob = await person(its.roam.server, { name: "Bob", in: [orchard as WorkspaceId], role: "participant" }, context);
    const theirs = await open(inApp(chat, board), { who: bob });
    const his = await menu(theirs, `menu.some(({ title }) => title === "Fit")`);
    await wait(200);
    assert.equal(his.some(({ title }) => title.startsWith("Clear")), false);
    // Who else is here still shows, and leads to their view.
    await page.wait(`document.querySelector("[data-canvas-who] button")?.checkVisibility() === true`);
  });

  it("switches pen and eraser at a double tap and a squeeze, and undoes at two fingers' tap", async () => {
    const { page, strokes } = await opened({ pencilOnly: true });
    const does = async (gesture: string, now: string) => {
      await say(page, { kind: "oppi.pencil", gesture });
      await until(now, async () => (await tool(page)) === now);
    };
    await does("doubleTap", "eraser");
    await does("squeeze", "pen");
    await page.evaluate(`document.querySelector("[data-tool=text]").click()`);
    await until("the text tool", async () => (await tool(page)) === "text");
    await does("doubleTap", "eraser");
    await does("doubleTap", "pen");
    await line(page, 30);
    await until("the line", async () => (await strokes()).length === 1);
    await page.wait(`document.querySelector("[data-canvas-undo]").disabled === false`);
    await say(page, { kind: "oppi.pencil", gesture: "hover" });
    await say(page, { kind: "oppi.pencil", gesture: "twoFingerTap" });
    await until("the undo", async () => (await strokes()).length === 0);
  });

  it("puts the chat's other boards into the app's menu, the newest first, and opens them in the same page", async () => {
    const chat = await newChat("Weekend trip");
    const [beds, herbs, trees] = [await newBoard(chat, "Beds"), await newBoard(chat, "Herbs"), await newBoard(chat, "Trees")];
    const others = (all: Menu) => all.map(({ title }) => title).filter((title) => title.startsWith("Open"));
    const page = await open(inApp(chat, herbs));
    assert.deepEqual(others(await menu(page, `menu.filter(({ title }) => title.startsWith("Open")).length === 2`)), ["Open “Trees”", "Open “Beds”"]);
    await press(page, "Open “Beds”");
    await page.wait(`${said}.thing === ${JSON.stringify(beds)}`);
    assert.deepEqual(others(await menu(page, `menu.filter(({ title }) => title.startsWith("Open")).length === 2`)), ["Open “Trees”", "Open “Herbs”"]);
    assert.equal(await page.evaluate(`heard.some(({ kind }) => kind === "oppi.open")`), false);
    await its.roam.at(its.ann, chat, (place, ctx) => place.removeThing({ thing: trees }, ctx));
    assert.deepEqual(others(await menu(page, `menu.filter(({ title }) => title.startsWith("Open")).length === 1`)), ["Open “Herbs”"]);
    // A project's boards are no chat's.
    const [plan] = [await newBoard(orchard, "Rows"), await newBoard(orchard, "Paths")];
    const project = await open(inApp(orchard, plan!));
    const all = await menu(project, `menu.some(({ title }) => title === "Clear the board…")`);
    await wait(300);
    assert.deepEqual(others(all), []);
  });

  const DESKTOPS = { "a browser": DESKTOP, "a browser on a phone": PHONE } as const;
  for (const [name, size] of Object.entries(DESKTOPS)) {
    it(`leaves the board in ${name} as Roam made it`, async () => {
      const chat = await newChat("Garden");
      const board = await newBoard(chat, "Garden plan");
      await newBoard(chat, "Herbs");
      for (const path of [`/at/w/${chat}/t/${board}?view=pi.canvas.board`, inApp(chat, board)]) {
        const page = await open(path, { app: false, size });
        await page.wait(BOARD);
        await dress(page, { pencilOnly: true });
        await say(page, { kind: "oppi.pencil", gesture: "doubleTap" });
        await wait(500);
        assert.equal(await tool(page), "pen");
        assert.deepEqual(await page.evaluate(`[document.adoptedStyleSheets.length, ...["send", "clear"].map((name) => document.querySelector("[data-canvas-" + name + "]").checkVisibility()), document.querySelector("[data-tool=pen]").getBoundingClientRect().width < 44, ((style) => [style.backgroundColor === getComputedStyle(document.querySelector("[data-canvas]")).backgroundColor, style.flexWrap])(getComputedStyle(document.querySelector("[data-canvas-bar]")))]`), [0, true, true, true, [false, "nowrap"]]);
        const before = (await strokesOf(chat, board)).length;
        await drag(page);
        await until("a finger's line", async () => (await strokesOf(chat, board)).length === before + 1);
        await page.call("Input.dispatchKeyEvent", { type: "keyDown", key: "k", code: "KeyK", windowsVirtualKeyCode: 75, modifiers: 4 });
        await page.wait(`document.querySelector("[data-command-menu]") !== null`);
        await page.call("Input.insertText", { text: "Clear the board" });
        await wait(400);
        assert.doesNotMatch(await page.evaluate<string>(`document.querySelector("[data-command-menu]").innerText`), /Clear the board…|Open “/);
        await page.leave();
        assert.deepEqual(page.errors, []);
      }
    });
  }

  it("takes the hint off an empty board at the first touch", async () => {
    const { page, strokes } = await opened({ pencilOnly: false });
    const hint = `[...document.querySelectorAll("[data-canvas-surface] ~ p")].some((each) => each.checkVisibility())`;
    assert.equal(await page.evaluate(hint), true);
    await pen(page, "mousePressed", 100, 300);
    await page.wait(`!${hint}`);
    await pen(page, "mouseMoved", 160, 300);
    assert.equal(await page.evaluate(hint), false, "and it stays away while the line is drawn");
    await pen(page, "mouseReleased", 160, 300);
    await until("the line", async () => (await strokes()).length === 1);
    await page.leave();
    assert.deepEqual(page.errors, []);
  });

  it("leaves it so in an app of Roam's own, whose page isn't ours", async () => {
    const chat = await newChat("Garden");
    const board = await newBoard(chat, "Garden plan");
    const page = await open(`/at/w/${chat}/t/${board}?view=pi.canvas.board`);
    await page.wait(BOARD);
    await dress(page, { pencilOnly: true });
    await wait(500);
    assert.deepEqual(await page.evaluate(`[document.adoptedStyleSheets.length, document.querySelector("[data-canvas-send]").checkVisibility()]`), [0, true]);
    await drag(page);
    await until("a finger's line", async () => (await strokesOf(chat, board)).length === 1);
  });

  it("is Roam's own board where Roam's names are others", async () => {
    // As an update of Roam's might have it, from its first moment on.
    const before = `new MutationObserver(() => { for (const name of ["surface", "bar", "send", "clear"]) for (const each of document.querySelectorAll("[data-canvas-" + name + "]")) { each.removeAttribute("data-canvas-" + name); each.dataset.other = name; } }).observe(document, { subtree: true, childList: true });`;
    const chat = await newChat("Garden");
    const board = await newBoard(chat, "Garden plan");
    const page = await open(inApp(chat, board), { before });
    await page.wait(`document.querySelector("[data-other=surface]") !== null`);
    await dress(page, { pencilOnly: true });
    await say(page, { kind: "oppi.pencil", gesture: "doubleTap" });
    await wait(300);
    assert.deepEqual(await page.evaluate(`[document.querySelector("[data-other=surface]").dataset.cursor, document.querySelector("[data-other=send]").checkVisibility()]`), ["pen", true]);
    await drag(page);
    await until("a finger's line", async () => (await strokesOf(chat, board)).length === 1);
    await page.leave();
    assert.deepEqual(page.errors, []);
  });
});
