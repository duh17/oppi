/**
 * One private headless Chromium with one page, driven over CDP the way browser tools for models
 * are shaped: navigate, read the page as an accessibility snapshot with refs, click and type by
 * ref or by screenshot pixel, press keys, scroll, take a screenshot. Its profile is a new
 * temporary folder, deleted when it closes, so it holds none of the owner's logins, cookies or
 * history. Downloads are refused, dialogs are answered and reported, and a page that opens a
 * new tab is followed in the one page instead.
 */
import { spawn, type ChildProcess } from "node:child_process";
import { existsSync, mkdtempSync, readdirSync, rmSync } from "node:fs";
import { homedir, platform, tmpdir } from "node:os";
import { join } from "node:path";
import type { Readable, Writable } from "node:stream";
import { CdpError, CdpPipe } from "./cdp.ts";
import { formatSnapshot, type AXNode } from "./snapshot.ts";

export const VIEWPORT = { width: 1280, height: 800 } as const;
const NAVIGATION_TIMEOUT_MS = 15_000;
/** How long after an action a navigation it caused may take to start. */
const SETTLE_MS = 350;

export type Target = { ref: string } | { x: number; y: number };

/** The page after an action. */
export interface PageState {
  url: string;
  title: string;
  /** Dialogs the page opened since the last action, and how each was answered. */
  dialogs: string[];
}

/**
 * The Chromium to run: `LIVE_BROWSER_CHROME`, else Playwright's headless shell or its Chromium
 * (newest first), else Google Chrome. Undefined when none is installed.
 */
export function findChromium(env: NodeJS.ProcessEnv = process.env): string | undefined {
  if (env.LIVE_BROWSER_CHROME)
    return existsSync(env.LIVE_BROWSER_CHROME) ? env.LIVE_BROWSER_CHROME : undefined;
  const mac = platform() === "darwin";
  const cache =
    env.PLAYWRIGHT_BROWSERS_PATH ??
    join(homedir(), mac ? "Library/Caches/ms-playwright" : ".cache/ms-playwright");
  const arch = process.arch === "arm64" ? "arm64" : "x64";
  const builds = (prefix: string): string[] => {
    try {
      return readdirSync(cache)
        .filter((name) => name.startsWith(prefix))
        .sort((a, b) => Number(b.slice(prefix.length)) - Number(a.slice(prefix.length)))
        .map((name) => join(cache, name));
    } catch {
      return [];
    }
  };
  const candidates = [
    ...builds("chromium_headless_shell-").map((dir) =>
      mac
        ? join(dir, `chrome-headless-shell-mac-${arch}`, "chrome-headless-shell")
        : join(dir, "chrome-headless-shell-linux64", "chrome-headless-shell"),
    ),
    ...builds("chromium-").map((dir) =>
      mac
        ? join(
            dir,
            `chrome-mac-${arch}`,
            "Google Chrome for Testing.app",
            "Contents",
            "MacOS",
            "Google Chrome for Testing",
          )
        : join(dir, "chrome-linux64", "chrome"),
    ),
    mac ? "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" : "/usr/bin/google-chrome",
  ];
  return candidates.find((path) => existsSync(path));
}

export class LiveBrowser {
  /** Settles when Chromium exits, for whatever reason. */
  readonly exited: Promise<void>;
  private refs = new Map<string, number>();
  private dialogs: string[] = [];
  private loading = 0;
  private loads = 0;
  private closed = false;

  private constructor(
    private readonly child: ChildProcess,
    private readonly cdp: CdpPipe,
    private readonly profile: string,
    private readonly targetId: string,
    private readonly session: string,
  ) {
    this.exited = new Promise((resolve) => child.once("exit", () => resolve()));
    void this.exited.then(() => this.removeProfile());
    const mine = (sessionId: string | undefined) => sessionId === this.session;
    cdp.on("Page.frameStartedLoading", (params, sessionId) => {
      if (mine(sessionId) && params.frameId === targetId) this.loading++;
    });
    cdp.on("Page.loadEventFired", (_params, sessionId) => {
      if (mine(sessionId)) this.loads++;
    });
    cdp.on("Page.javascriptDialogOpening", (params, sessionId) => {
      if (!mine(sessionId)) return;
      // An alert or a leave-page question is accepted; a confirm or prompt is declined, so a page
      // cannot get a yes the agent never gave.
      const accept = params.type === "alert" || params.type === "beforeunload";
      this.dialogs.push(
        `${String(params.type)} ${JSON.stringify(String(params.message ?? ""))}: ${accept ? "accepted" : "declined"}`,
      );
      void cdp.send("Page.handleJavaScriptDialog", { accept }, this.session).catch(() => {});
    });
    // A new tab the page opens (a `target=_blank` link, `window.open`) is followed here instead.
    cdp.on("Target.targetCreated", (params) => {
      const info = params.targetInfo as
        { targetId: string; type: string; openerId?: string; url?: string } | undefined;
      if (!info || info.type !== "page" || info.openerId !== targetId) return;
      void this.adopt(info.targetId, info.url);
    });
  }

  /** Starts Chromium on a new temporary profile with one blank page of `VIEWPORT`. */
  static async launch(chromePath: string): Promise<LiveBrowser> {
    const profile = mkdtempSync(join(tmpdir(), "oppi-live-browser-"));
    const headlessShell = /headless[-_]shell/.test(chromePath);
    const child = spawn(
      chromePath,
      [
        "--remote-debugging-pipe",
        `--user-data-dir=${profile}`,
        ...(headlessShell ? [] : ["--headless=new"]),
        "--no-first-run",
        "--no-default-browser-check",
        "--disable-extensions",
        "--disable-sync",
        "--mute-audio",
        "--hide-scrollbars",
        // No macOS Keychain: a full Chrome would otherwise ask for it on the Mac's screen.
        "--use-mock-keychain",
        "--password-store=basic",
        `--window-size=${VIEWPORT.width},${VIEWPORT.height}`,
        "about:blank",
      ],
      { stdio: ["ignore", "ignore", "ignore", "pipe", "pipe"] },
    );
    const cdp = new CdpPipe(child.stdio[3] as Writable, child.stdio[4] as Readable);
    try {
      const failed = new Promise<never>((_resolve, reject) => {
        child.once("error", (error) =>
          reject(new Error(`Chromium did not start: ${error.message}`)),
        );
        child.once("exit", (code) => reject(new Error(`Chromium exited at start (code ${code})`)));
      });
      const started = (async () => {
        await cdp.send("Target.setDiscoverTargets", { discover: true });
        const { targetInfos } = await cdp.send<{
          targetInfos: { targetId: string; type: string }[];
        }>("Target.getTargets");
        const targetId =
          targetInfos.find((info) => info.type === "page")?.targetId ??
          (await cdp.send<{ targetId: string }>("Target.createTarget", { url: "about:blank" }))
            .targetId;
        const { sessionId } = await cdp.send<{ sessionId: string }>("Target.attachToTarget", {
          targetId,
          flatten: true,
        });
        await cdp.send("Browser.setDownloadBehavior", { behavior: "deny" });
        await cdp.send("Page.enable", {}, sessionId);
        await cdp.send(
          "Emulation.setDeviceMetricsOverride",
          { ...VIEWPORT, deviceScaleFactor: 1, mobile: false },
          sessionId,
        );
        return new LiveBrowser(child, cdp, profile, targetId, sessionId);
      })();
      return await Promise.race([started, failed]);
    } catch (error) {
      child.kill("SIGKILL");
      rmSync(profile, { recursive: true, force: true });
      throw error;
    }
  }

  get isClosed(): boolean {
    return this.closed || this.child.exitCode !== null;
  }

  /** Loads `url` (http or https) and waits for it, at most 15 s. */
  async navigate(url: string): Promise<PageState> {
    const parsed = URL.canParse(url) ? new URL(url) : undefined;
    if (!parsed || (parsed.protocol !== "https:" && parsed.protocol !== "http:"))
      throw new Error(`Not a web address: ${url}. Give a full http:// or https:// URL.`);
    const loads = this.loads;
    const { errorText, loaderId } = await this.send<{ errorText?: string; loaderId?: string }>(
      "Page.navigate",
      { url: parsed.href },
    );
    if (errorText) throw new Error(`Could not open ${parsed.href}: ${errorText}`);
    // A move within the page (an anchor) has no loader and fires no load event.
    if (loaderId) await this.until(() => this.loads > loads, NAVIGATION_TIMEOUT_MS);
    return this.state();
  }

  /** The page as an accessibility snapshot; its refs replace the last snapshot's. */
  async snapshot(): Promise<{ state: PageState; text: string }> {
    const { nodes } = await this.send<{ nodes: AXNode[] }>("Accessibility.getFullAXTree");
    const snapshot = formatSnapshot(nodes);
    this.refs = snapshot.refs;
    return { state: await this.state(), text: snapshot.text };
  }

  /** Clicks an element by ref, or a point in screenshot pixels. */
  async click(target: Target): Promise<PageState> {
    const { x, y } = await this.point(target);
    await this.mouse("mouseMoved", x, y);
    await this.mouse("mousePressed", x, y, { button: "left", clickCount: 1 });
    await this.mouse("mouseReleased", x, y, { button: "left", clickCount: 1 });
    return this.settle();
  }

  /**
   * Types `text` into the element `target` names, replacing what it holds, or wherever the focus
   * is. A short text goes in key by key, so someone watching sees it typed.
   */
  async type(target: Target | undefined, text: string, submit: boolean): Promise<PageState> {
    if (target) {
      const { x, y } = await this.point(target);
      await this.mouse("mousePressed", x, y, { button: "left", clickCount: 1 });
      await this.mouse("mouseReleased", x, y, { button: "left", clickCount: 1 });
      await this.send("Input.dispatchKeyEvent", {
        type: "rawKeyDown",
        key: "a",
        code: "KeyA",
        modifiers: platform() === "darwin" ? 4 : 2,
        commands: ["selectAll"],
      });
      await this.send("Input.dispatchKeyEvent", { type: "keyUp", key: "a", code: "KeyA" });
    }
    if (text.length <= 80) {
      for (const character of text) {
        await this.send("Input.insertText", { text: character });
        await sleep(18);
      }
    } else await this.send("Input.insertText", { text });
    if (submit) return this.press("Enter");
    return this.state();
  }

  /** Presses one key (`Enter`, `Tab`, `Escape`, `Backspace`, `ArrowDown`, …), with its default action. */
  async press(key: string): Promise<PageState> {
    const known = KEYS[key];
    if (!known)
      throw new Error(
        `Unknown key ${JSON.stringify(key)}. Known keys: ${Object.keys(KEYS).join(", ")}.`,
      );
    const domKey = known.text === " " ? " " : key;
    await this.send("Input.dispatchKeyEvent", {
      type: known.text ? "keyDown" : "rawKeyDown",
      key: domKey,
      code: known.code,
      windowsVirtualKeyCode: known.keyCode,
      ...(known.text ? { text: known.text } : {}),
    });
    await this.send("Input.dispatchKeyEvent", {
      type: "keyUp",
      key: domKey,
      code: known.code,
      windowsVirtualKeyCode: known.keyCode,
    });
    return this.settle();
  }

  /** Scrolls the page, or what is under `target`, by `pixels` in `direction`, in visible steps. */
  async scroll(
    direction: "up" | "down" | "left" | "right",
    pixels: number,
    target?: Target,
  ): Promise<PageState> {
    const { x, y } = target
      ? await this.point(target, false)
      : { x: VIEWPORT.width / 2, y: VIEWPORT.height / 2 };
    const steps = 6;
    const step = pixels / steps;
    const [deltaX, deltaY] =
      direction === "down"
        ? [0, step]
        : direction === "up"
          ? [0, -step]
          : direction === "right"
            ? [step, 0]
            : [-step, 0];
    for (let index = 0; index < steps; index++) {
      await this.send("Input.dispatchMouseEvent", { type: "mouseWheel", x, y, deltaX, deltaY });
      await sleep(40);
    }
    return this.settle();
  }

  /** The viewport as a JPEG, base64, at `VIEWPORT` size: screenshot pixels are click coordinates. */
  async screenshot(): Promise<{ data: string; mimeType: "image/jpeg"; state: PageState }> {
    const { data } = await this.send<{ data: string }>("Page.captureScreenshot", {
      format: "jpeg",
      quality: 80,
    });
    return { data, mimeType: "image/jpeg", state: await this.state() };
  }

  /** Starts sending the page's frames, as JPEG, to `onFrame` while it changes. */
  async startScreencast(onFrame: (jpeg: Buffer) => void): Promise<() => Promise<void>> {
    const stopListening = this.cdp.on("Page.screencastFrame", (params, sessionId) => {
      if (sessionId !== this.session) return;
      onFrame(Buffer.from(String(params.data), "base64"));
      void this.cdp
        .send("Page.screencastFrameAck", { sessionId: params.sessionId }, this.session)
        .catch(() => {});
    });
    await this.send("Page.startScreencast", {
      format: "jpeg",
      quality: 70,
      maxWidth: VIEWPORT.width,
      maxHeight: VIEWPORT.height,
      everyNthFrame: 1,
    });
    return async () => {
      stopListening();
      await this.send("Page.stopScreencast").catch(() => {});
    };
  }

  /** Closes Chromium and deletes its profile. */
  async close(): Promise<void> {
    if (this.closed) return this.exited;
    this.closed = true;
    await this.cdp.send("Browser.close").catch(() => {});
    const killed = setTimeout(() => this.child.kill("SIGKILL"), 2_000);
    await this.exited;
    clearTimeout(killed);
  }

  /** Kills Chromium now, for a process that is exiting. */
  kill(): void {
    this.closed = true;
    this.child.kill("SIGKILL");
    this.removeProfile();
  }

  private removeProfile(): void {
    try {
      rmSync(this.profile, { recursive: true, force: true });
    } catch {
      // A profile Chromium still writes to is removed on its exit.
    }
  }

  private send<T = Record<string, unknown>>(method: string, params: object = {}): Promise<T> {
    return this.cdp.send<T>(method, params, this.session);
  }

  private mouse(type: string, x: number, y: number, extra: object = {}): Promise<unknown> {
    return this.send("Input.dispatchMouseEvent", { type, x, y, ...extra });
  }

  /** The middle of a ref's element, scrolled into view first; or a point checked against the viewport. */
  private async point(target: Target, scroll = true): Promise<{ x: number; y: number }> {
    if (!("ref" in target)) {
      if (target.x < 0 || target.y < 0 || target.x >= VIEWPORT.width || target.y >= VIEWPORT.height)
        throw new Error(
          `(${target.x}, ${target.y}) is outside the ${VIEWPORT.width}×${VIEWPORT.height} viewport.`,
        );
      return target;
    }
    const backendNodeId = this.refs.get(target.ref);
    if (backendNodeId === undefined)
      throw new Error(
        `No element ${target.ref} in the last snapshot. Take a snapshot first: refs change when the page does.`,
      );
    try {
      if (scroll) await this.send("DOM.scrollIntoViewIfNeeded", { backendNodeId });
      const { quads } = await this.send<{ quads: number[][] }>("DOM.getContentQuads", {
        backendNodeId,
      });
      const quad = quads.find((candidate) => candidate.length === 8);
      if (!quad) throw new Error(`Element ${target.ref} is not visible.`);
      const xs = [quad[0]!, quad[2]!, quad[4]!, quad[6]!];
      const ys = [quad[1]!, quad[3]!, quad[5]!, quad[7]!];
      return {
        x: (Math.min(...xs) + Math.max(...xs)) / 2,
        y: (Math.min(...ys) + Math.max(...ys)) / 2,
      };
    } catch (error) {
      if (error instanceof CdpError)
        throw new Error(`Element ${target.ref} is gone from the page. Take a new snapshot.`);
      throw error;
    }
  }

  /** After an input: when it started a navigation, waits for the page to load. */
  private async settle(): Promise<PageState> {
    const loading = this.loading;
    const loads = this.loads;
    await sleep(SETTLE_MS);
    if (this.loading > loading) await this.until(() => this.loads > loads, NAVIGATION_TIMEOUT_MS);
    return this.state();
  }

  private async state(): Promise<PageState> {
    const { result } = await this.send<{ result: { value?: [string, string] } }>(
      "Runtime.evaluate",
      {
        expression: "[location.href, document.title]",
        returnByValue: true,
      },
    );
    const [url, title] = result.value ?? ["", ""];
    const dialogs = this.dialogs;
    this.dialogs = [];
    return { url, title, dialogs };
  }

  private async until(done: () => boolean, timeoutMs: number): Promise<void> {
    const deadline = Date.now() + timeoutMs;
    while (!done() && Date.now() < deadline && !this.isClosed) await sleep(50);
  }

  /** A tab the page opened: closed, and its address opened in the one page. */
  private async adopt(targetId: string, url: string | undefined): Promise<void> {
    let address = url;
    if (!address || address === "about:blank") {
      await sleep(500);
      const { targetInfos } = await this.cdp
        .send<{ targetInfos: { targetId: string; url: string }[] }>("Target.getTargets")
        .catch(() => ({ targetInfos: [] }));
      address = targetInfos.find((info) => info.targetId === targetId)?.url;
    }
    await this.cdp.send("Target.closeTarget", { targetId }).catch(() => {});
    if (address && /^https?:/.test(address))
      await this.send("Page.navigate", { url: address }).catch(() => {});
  }
}

/** Keys `press` knows: the DOM `code`, the Windows key code Chromium wants, and the text a key types. */
const KEYS: Record<string, { code: string; keyCode: number; text?: string }> = {
  Enter: { code: "Enter", keyCode: 13, text: "\r" },
  Tab: { code: "Tab", keyCode: 9 },
  Escape: { code: "Escape", keyCode: 27 },
  Backspace: { code: "Backspace", keyCode: 8 },
  Delete: { code: "Delete", keyCode: 46 },
  Space: { code: "Space", keyCode: 32, text: " " },
  ArrowUp: { code: "ArrowUp", keyCode: 38 },
  ArrowDown: { code: "ArrowDown", keyCode: 40 },
  ArrowLeft: { code: "ArrowLeft", keyCode: 37 },
  ArrowRight: { code: "ArrowRight", keyCode: 39 },
  Home: { code: "Home", keyCode: 36 },
  End: { code: "End", keyCode: 35 },
  PageUp: { code: "PageUp", keyCode: 33 },
  PageDown: { code: "PageDown", keyCode: 34 },
};
export const KEY_NAMES = Object.keys(KEYS);

function sleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}
