import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { browserCall, DEFAULT_CONFIG, readConfig } from "./config.ts";

const dirs: string[] = [];
afterEach(() => {
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

const bash = (command: string) => ({ name: "bash", arguments: { command } });
const env = {};

describe("browserCall", () => {
  it("counts the Chrome DevTools MCP's tools and agent-browser runs by default", () => {
    expect(
      browserCall(DEFAULT_CONFIG, { name: "mcp__chrome_devtools__navigate_page" }, env),
    ).toEqual({ agentBrowserSessions: [] });
    expect(browserCall(DEFAULT_CONFIG, { name: "mcp__chrome_devtools_x__click" }, env)).toBe(
      undefined,
    );
    expect(browserCall(DEFAULT_CONFIG, { name: "mcp__gmail__search" }, env)).toBeUndefined();
    expect(
      browserCall(DEFAULT_CONFIG, bash("agent-browser open https://example.com"), env),
    ).toEqual({ agentBrowserSessions: ["default"] });
    // Any call with a `command` argument, by any tool name.
    expect(
      browserCall(
        DEFAULT_CONFIG,
        { name: "run", arguments: { command: "cd x && agent-browser snapshot" } },
        env,
      ),
    ).toBeDefined();
  });

  it("matches the program as a command word, not as text in another word or argument", () => {
    expect(
      browserCall(DEFAULT_CONFIG, bash("~/.local/bin/agent-browser click @e2"), env),
    ).toBeDefined();
    expect(browserCall(DEFAULT_CONFIG, bash("x=1; (agent-browser get url)"), env)).toBeDefined();
    expect(browserCall(DEFAULT_CONFIG, bash("npm i my-agent-browser-kit"), env)).toBeUndefined();
    expect(browserCall(DEFAULT_CONFIG, bash("agent-browsers list"), env)).toBeUndefined();
    expect(browserCall(DEFAULT_CONFIG, bash("rg agent-browser-config src"), env)).toBeUndefined();
  });

  it("names the agent-browser sessions a command runs", () => {
    const sessions = (command: string, environment = env) =>
      browserCall(DEFAULT_CONFIG, bash(command), environment)?.agentBrowserSessions;
    expect(sessions("agent-browser --session shop open x")).toEqual(["shop"]);
    expect(sessions("agent-browser --session=shop snapshot && agent-browser close")).toEqual([
      "shop",
      "default",
    ]);
    expect(sessions("AGENT_BROWSER_SESSION=docs agent-browser open x")).toEqual(["docs"]);
    expect(sessions("agent-browser open x", { AGENT_BROWSER_SESSION: "env" })).toEqual(["env"]);
  });

  it("takes the configured tool patterns and programs instead of the defaults", () => {
    const config = {
      ...DEFAULT_CONFIG,
      tools: ["browser_*", "playwright"],
      commands: ["chromectl"],
    };
    expect(browserCall(config, { name: "browser_click" }, env)).toBeDefined();
    expect(browserCall(config, { name: "playwright" }, env)).toBeDefined();
    expect(browserCall(config, { name: "playwright_x" }, env)).toBeUndefined();
    expect(browserCall(config, { name: "mcp__chrome_devtools__click" }, env)).toBeUndefined();
    expect(browserCall(config, bash("chromectl tabs"), env)).toBeDefined();
    expect(browserCall(config, bash("agent-browser open x"), env)).toBeUndefined();
  });
});

describe("readConfig", () => {
  function dir(contents?: string): string {
    const path = mkdtempSync(join(tmpdir(), "live-browser-config-"));
    dirs.push(path);
    if (contents !== undefined) writeFileSync(join(path, "live-browser.json"), contents);
    return path;
  }

  it("is the default without a file, with a broken one, and for keys it lacks", () => {
    expect(readConfig(dir())).toEqual(DEFAULT_CONFIG);
    expect(readConfig(dir("{ nope"))).toEqual(DEFAULT_CONFIG);
    expect(readConfig(dir('{"endpoints":["http://127.0.0.1:9444"]}'))).toEqual({
      ...DEFAULT_CONFIG,
      endpoints: ["http://127.0.0.1:9444"],
    });
  });

  it("keeps an empty list, which turns that kind of match off", () => {
    expect(readConfig(dir('{"tools":[],"commands":[],"agentBrowser":false}'))).toEqual({
      ...DEFAULT_CONFIG,
      tools: [],
      commands: [],
      agentBrowser: false,
    });
  });
});
