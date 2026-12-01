import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { blenderCall, DEFAULT_CONFIG, readConfig } from "./config.ts";

const dirs: string[] = [];
afterEach(() => {
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

function configDir(content: string): string {
  const dir = mkdtempSync(join(tmpdir(), "live-blender-config-"));
  dirs.push(dir);
  writeFileSync(join(dir, "live-blender.json"), content);
  return dir;
}

describe("blenderCall", () => {
  it("counts the tools of the configured MCP servers by Pi's names for them", () => {
    expect(blenderCall(DEFAULT_CONFIG, "mcp__blender__execute_blender_code")).toBe(true);
    // Pi shortens a long name with a hash after the server's prefix.
    expect(
      blenderCall(DEFAULT_CONFIG, "mcp__blender__get_polyhaven_categories_and_mo_1a2b3c4d"),
    ).toBe(true);
    expect(blenderCall(DEFAULT_CONFIG, "mcp__blender_x__look")).toBe(false);
    expect(blenderCall(DEFAULT_CONFIG, "mcp__chrome_devtools__click")).toBe(false);
    expect(blenderCall(DEFAULT_CONFIG, "blender")).toBe(false);
    // A server name with characters a tool name cannot hold.
    const config = { ...DEFAULT_CONFIG, servers: ["blender-mcp.local"] };
    expect(blenderCall(config, "mcp__blender_mcp_local__look")).toBe(true);
  });

  it("adds the configured tool patterns, and an empty server list turns servers off", () => {
    const config = { ...DEFAULT_CONFIG, servers: [], tools: ["blender_*"] };
    expect(blenderCall(config, "blender_render")).toBe(true);
    expect(blenderCall(config, "mcp__blender__look")).toBe(false);
  });
});

describe("readConfig", () => {
  it("is the default without a file, or for a file that is not an object", () => {
    const empty = mkdtempSync(join(tmpdir(), "live-blender-config-"));
    dirs.push(empty);
    expect(readConfig(empty)).toEqual(DEFAULT_CONFIG);
    expect(readConfig(configDir("[1]"))).toEqual(DEFAULT_CONFIG);
    expect(readConfig(configDir("{"))).toEqual(DEFAULT_CONFIG);
  });

  it("takes valid keys and keeps the default for each invalid one", () => {
    expect(
      readConfig(
        configDir(
          JSON.stringify({
            servers: ["blender-dev"],
            stream: " blender-dev ",
            port: 9877,
            fps: 30,
            width: 961,
            idleSeconds: 20,
            capture: "offscreen",
          }),
        ),
      ),
    ).toEqual({
      ...DEFAULT_CONFIG,
      servers: ["blender-dev"],
      stream: "blender-dev",
      port: 9877,
      fps: 30,
      width: 960,
      idleSeconds: 20,
      capture: "offscreen",
    });
    expect(
      readConfig(
        configDir(
          JSON.stringify({
            servers: "blender",
            stream: "",
            port: 0,
            fps: 0.5,
            width: 99_999,
            capture: "screen",
          }),
        ),
      ),
    ).toEqual(DEFAULT_CONFIG);
  });
});
