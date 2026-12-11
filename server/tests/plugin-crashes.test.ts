import { existsSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { afterEach, describe, expect, it, vi } from "vitest";
import {
  leaveCrashNote,
  pluginForError,
  safeModeReason,
  stackFrames,
  stackPaths,
  takeCrashNote,
  type PluginLocation,
} from "../src/plugin-crashes.js";
import { makeTempDir } from "./harness/temp-dir.js";

afterEach(() => {
  vi.unstubAllEnvs();
});

/** An Error whose stack runs through `paths`, innermost first. */
function errorThrough(...paths: string[]): Error {
  const error = new Error("boom");
  error.stack = [
    "Error: boom",
    ...paths.map((path, i) => `    at fn${i} (${path}:${i + 1}:5)`),
  ].join("\n");
  return error;
}

const plugins: PluginLocation[] = [
  {
    name: "single",
    source: "owner",
    dir: "/agent/plugins",
    facet: "/agent/plugins/single.server.ts",
  },
  {
    name: "folder",
    source: "owner",
    dir: "/agent/plugins/folder",
    facet: "/agent/plugins/folder/server.ts",
  },
  {
    name: "nested",
    source: "owner",
    dir: "/agent/plugins/folder/vendor/nested",
    facet: "/agent/plugins/folder/vendor/nested/server.ts",
  },
  {
    name: "oppi-sql",
    source: "built-in",
    dir: "/oppi/plugins/sql",
    facet: "/oppi/plugins/sql/server.ts",
  },
];

describe("plugin crashes", () => {
  it("reads the file of each frame, named or anonymous, path or file URL", () => {
    const stack = [
      "Error: boom",
      "    at Timeout._onTimeout (/agent/plugins/single.server.ts:3:9)",
      `    at ${pathToFileURL("/agent/plugins/folder/lib/a b.ts").href}:10:2`,
      "    at node:internal/timers:594:17",
      "    at <anonymous>",
    ].join("\n");
    expect(stackPaths(stack)).toEqual([
      "/agent/plugins/single.server.ts",
      "/agent/plugins/folder/lib/a b.ts",
      "node:internal/timers",
    ]);
  });

  it("names the plugin of the innermost frame a plugin owns", () => {
    expect(
      pluginForError(
        errorThrough(
          "node:internal/timers",
          "/agent/plugins/folder/lib/util.ts",
          "/oppi/dist/x.js",
        ),
        plugins,
      )?.name,
    ).toBe("folder");
    // Innermost wins: the built-in called into the owner plugin's code.
    expect(
      pluginForError(
        errorThrough("/agent/plugins/single.server.ts", "/oppi/plugins/sql/server.ts"),
        plugins,
      )?.name,
    ).toBe("single");
  });

  it("gives a single-file plugin only its own file, and a nested folder to the deepest plugin", () => {
    // Another file beside single.server.ts is not single's code.
    expect(pluginForError(errorThrough("/agent/plugins/other.ts"), plugins)).toBeUndefined();
    expect(
      pluginForError(errorThrough("/agent/plugins/folder/vendor/nested/index.ts"), plugins)?.name,
    ).toBe("nested");
  });

  it("names no plugin for Oppi's own code, a missing stack or a non-error", () => {
    expect(pluginForError(errorThrough("/oppi/dist/src/server.js"), plugins)).toBeUndefined();
    const bare = new Error("no stack");
    bare.stack = undefined;
    expect(pluginForError(bare, plugins)).toBeUndefined();
    expect(pluginForError("a string", plugins)).toBeUndefined();
  });

  it("prints only an error's frames", () => {
    expect(stackFrames(errorThrough("/a.ts", "/b.ts"))).toBe(
      "    at fn0 (/a.ts:1:5)\n    at fn1 (/b.ts:2:5)",
    );
    expect(stackFrames("not an error")).toBeUndefined();
  });

  it("leaves a private crash note that the next start takes once", () => {
    const dir = makeTempDir("oppi-plugin-crash-");
    leaveCrashNote(dir, {
      at: "2026-12-11T05:00:00.000Z",
      message: "boom",
      plugin: { name: "single", path: "/agent/plugins/single.server.ts" },
    });
    const file = join(dir, "plugin-crash.json");
    expect(statSync(file).mode & 0o777).toBe(0o600);
    expect(takeCrashNote(dir)).toEqual({
      at: "2026-12-11T05:00:00.000Z",
      message: "boom",
      plugin: { name: "single", path: "/agent/plugins/single.server.ts" },
    });
    expect(existsSync(file)).toBe(false);
    expect(takeCrashNote(dir)).toBeUndefined();

    leaveCrashNote(dir, { at: "t", message: "early", safeMode: true });
    expect(takeCrashNote(dir)).toEqual({ at: "t", message: "early", safeMode: true });
  });

  it("drops an unreadable or malformed crash note instead of acting on it", () => {
    const dir = makeTempDir("oppi-plugin-crash-");
    const file = join(dir, "plugin-crash.json");
    writeFileSync(file, "{not json");
    expect(takeCrashNote(dir)).toBeUndefined();
    expect(existsSync(file)).toBe(false);
    writeFileSync(file, JSON.stringify({ at: 1, message: "x", safeMode: true }));
    expect(takeCrashNote(dir)).toBeUndefined();
    writeFileSync(
      file,
      JSON.stringify({ at: "t", message: "x", plugin: { name: 3 }, safeMode: "yes" }),
    );
    expect(takeCrashNote(dir)).toEqual({ at: "t", message: "x" });
  });

  it("runs in safe mode when OPPI_SAFE_MODE is set to anything but 0", () => {
    vi.stubEnv("OPPI_SAFE_MODE", "");
    expect(safeModeReason()).toBeUndefined();
    vi.stubEnv("OPPI_SAFE_MODE", "0");
    expect(safeModeReason()).toBeUndefined();
    vi.stubEnv("OPPI_SAFE_MODE", "1");
    expect(safeModeReason()).toContain("OPPI_SAFE_MODE");
  });
});
