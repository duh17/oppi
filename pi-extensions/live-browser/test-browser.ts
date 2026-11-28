/**
 * Tests only, never shipped: a throwaway headless Chromium on its own debugging port and profile
 * (never the owner's browser), and a raw CDP client that drives it the way an agent's tools do.
 */
import { spawn, type ChildProcess } from "node:child_process";
import { existsSync, mkdtempSync, readdirSync, rmSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";

/** `LIVE_BROWSER_TEST_CHROME`, else Playwright's Chrome for Testing, else Google Chrome. */
export function findTestChromium(env: NodeJS.ProcessEnv = process.env): string | undefined {
  if (env.LIVE_BROWSER_TEST_CHROME) return env.LIVE_BROWSER_TEST_CHROME;
  const cache = join(homedir(), "Library/Caches/ms-playwright");
  const arch = process.arch === "arm64" ? "arm64" : "x64";
  let builds: string[] = [];
  try {
    builds = readdirSync(cache)
      .filter((name) => /^chromium-\d+$/.test(name))
      .sort((a, b) => Number(b.slice(9)) - Number(a.slice(9)));
  } catch {
    // none
  }
  return [
    ...builds.map((dir) =>
      join(
        cache,
        dir,
        `chrome-mac-${arch}`,
        "Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing",
      ),
    ),
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
  ].find((path) => existsSync(path));
}

export class TestBrowser {
  private constructor(
    readonly child: ChildProcess,
    readonly endpoint: string,
    readonly socketUrl: string,
    private readonly profile: string,
  ) {}

  static async launch(): Promise<TestBrowser> {
    const chrome = findTestChromium();
    if (!chrome) throw new Error("The tests need Chromium (npx playwright install chromium)");
    const profile = mkdtempSync(join(tmpdir(), "live-browser-test-"));
    const child = spawn(
      chrome,
      [
        "--headless=new",
        "--remote-debugging-port=0",
        `--user-data-dir=${profile}`,
        "--no-first-run",
        "--no-default-browser-check",
        "--use-mock-keychain",
        "--password-store=basic",
        "--window-size=800,600",
        "about:blank",
      ],
      { stdio: ["ignore", "ignore", "pipe"] },
    );
    const socketUrl = await new Promise<string>((resolve, reject) => {
      let text = "";
      child.stderr!.on("data", (chunk: Buffer) => {
        text += chunk.toString();
        const match = /DevTools listening on (ws:\S+)/.exec(text);
        if (match) resolve(match[1]!);
      });
      child.once("exit", (code) => reject(new Error(`Chromium exited (${code})`)));
    });
    return new TestBrowser(child, `http://${new URL(socketUrl).host}`, socketUrl, profile);
  }

  get running(): boolean {
    return this.child.exitCode === null && this.child.signalCode === null;
  }

  /** Page targets as the browser lists them, front tab first. */
  async pages(): Promise<{ id: string; url: string; title: string }[]> {
    const list = (await (await fetch(`${this.endpoint}/json/list`)).json()) as {
      id: string;
      type: string;
      url: string;
      title: string;
    }[];
    return list.filter((target) => target.type === "page");
  }

  async close(): Promise<void> {
    if (this.running) {
      const exited = new Promise((resolve) => this.child.once("exit", resolve));
      this.child.kill("SIGKILL");
      await exited;
    }
    rmSync(this.profile, { recursive: true, force: true });
  }
}

/** The agent's side: a CDP client that may do anything, as the DevTools MCP does. */
export class Driver {
  private nextId = 1;
  private readonly pending = new Map<number, (message: Record<string, unknown>) => void>();

  private constructor(private readonly socket: WebSocket) {
    socket.addEventListener("message", (event) => {
      const message = JSON.parse(String(event.data)) as { id?: number };
      if (message.id !== undefined) this.pending.get(message.id)?.(message);
    });
  }

  static async connect(socketUrl: string): Promise<Driver> {
    const socket = new WebSocket(socketUrl);
    await new Promise((resolve, reject) => {
      socket.addEventListener("open", resolve);
      socket.addEventListener("error", reject);
    });
    return new Driver(socket);
  }

  async send<T = Record<string, unknown>>(
    method: string,
    params: object = {},
    sessionId?: string,
  ): Promise<T> {
    const id = this.nextId++;
    const message = await new Promise<Record<string, unknown>>((resolve) => {
      this.pending.set(id, resolve);
      this.socket.send(JSON.stringify({ id, method, params, ...(sessionId ? { sessionId } : {}) }));
    });
    if (message.error) throw new Error(`${method}: ${JSON.stringify(message.error)}`);
    return message.result as T;
  }

  /** Opens a tab on `html`, in front unless `background`. */
  async open(html: string, background = false): Promise<string> {
    const { targetId } = await this.send<{ targetId: string }>("Target.createTarget", {
      url: `data:text/html,${encodeURIComponent(html)}`,
      background,
    });
    return targetId;
  }

  async navigate(targetId: string, html: string): Promise<void> {
    const { sessionId } = await this.send<{ sessionId: string }>("Target.attachToTarget", {
      targetId,
      flatten: true,
    });
    await this.send(
      "Page.navigate",
      { url: `data:text/html,${encodeURIComponent(html)}` },
      sessionId,
    );
    await this.send("Target.detachFromTarget", { sessionId });
  }

  activate(targetId: string): Promise<unknown> {
    return this.send("Target.activateTarget", { targetId });
  }

  close(): void {
    this.socket.close();
  }
}

export async function until(check: () => boolean, what: string, timeoutMs = 10_000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (!check()) {
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
}
