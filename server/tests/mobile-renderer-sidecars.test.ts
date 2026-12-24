/**
 * Tests for renderer discovery and loading in MobileRendererRegistry.
 *
 * Renderers live in ~/.pi/agent/mobile-renderers/ (separate from extensions).
 */
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { MobileRendererRegistry } from "../src/shared/mobile-renderer.js";
import { discoverMobileRenderers } from "../src/mobile-renderer-files.js";

let tempDir: string;

beforeEach(() => {
  tempDir = mkdtempSync(join(tmpdir(), "oppi-renderer-test-"));
});

afterEach(() => {
  rmSync(tempDir, { recursive: true, force: true });
});

describe("discoverMobileRenderers", () => {
  it("finds .ts files", () => {
    writeFileSync(join(tempDir, "memory.ts"), "export default {}");
    writeFileSync(join(tempDir, "weather.ts"), "export default {}");

    const files = discoverMobileRenderers(tempDir);
    expect(files).toHaveLength(2);
    expect(files[0]).toContain("memory.ts");
    expect(files[1]).toContain("weather.ts");
  });

  it("finds .js files", () => {
    writeFileSync(join(tempDir, "custom.js"), "module.exports = {}");

    const files = discoverMobileRenderers(tempDir);
    expect(files).toHaveLength(1);
    expect(files[0]).toContain("custom.js");
  });

  it("returns empty for non-existent directory", () => {
    expect(discoverMobileRenderers("/non/existent")).toEqual([]);
  });

  it("ignores dotfiles", () => {
    writeFileSync(join(tempDir, ".hidden.ts"), "export default {}");
    expect(discoverMobileRenderers(tempDir)).toEqual([]);
  });

  it("ignores non-ts/js files", () => {
    writeFileSync(join(tempDir, "README.md"), "# Docs");
    writeFileSync(join(tempDir, "config.json"), "{}");
    expect(discoverMobileRenderers(tempDir)).toEqual([]);
  });

  it("finds multiple renderer files", () => {
    writeFileSync(join(tempDir, "memory.ts"), "export default {}");
    writeFileSync(join(tempDir, "weather.js"), "module.exports = {}");
    writeFileSync(join(tempDir, "todos.ts"), "export default {}");

    const files = discoverMobileRenderers(tempDir);
    expect(files).toHaveLength(3);
  });
});

describe("loadRenderer", () => {
  it("loads interactive semantics for an arbitrary exact name", async () => {
    const filePath = join(tempDir, "interactive.ts");
    writeFileSync(
      filePath,
      `export default { choose_next: { outputPresentation: { kind: "interactive" }, renderCall() { return []; }, renderResult() { return []; } } };`,
    );
    const registry = new MobileRendererRegistry();
    expect(await registry.loadRenderer(filePath)).toEqual({ loaded: ["choose_next"], errors: [] });
    expect(registry.outputPresentation("choose_next")).toEqual({ kind: "interactive" });
    expect(registry.outputPresentation("functions.choose_next")).toBeUndefined();
    expect(
      registry.outputPresentation("choose_next", { outputPresentation: { kind: "structured" } }),
    ).toEqual({ kind: "structured" });
  });
  it("loads write-equivalent file facts for an arbitrary tool without requiring language", async () => {
    const filePath = join(tempDir, "files.ts");
    writeFileSync(
      filePath,
      `export default { put_file: {
      inputPresentation: { fields: { path: { role: "filePath" }, content: { role: "fileContent" } } },
      outputPresentation: { kind: "fileContent", provenance: "requested" },
      renderCall(args) { return [{ text: "write ", style: "bold" }, { text: args.path, style: "accent" }]; },
      renderResult() { return []; }
    } };`,
    );
    const reg = new MobileRendererRegistry();
    expect(await reg.loadRenderer(filePath)).toEqual({ loaded: ["put_file"], errors: [] });
    expect(reg.inputPresentation("put_file")).toEqual(reg.inputPresentation("write"));
    expect(reg.outputPresentation("put_file")).toEqual({
      kind: "fileContent",
      provenance: "requested",
    });
    expect(reg.outputPresentation("functions.put_file")).toBeUndefined();
    expect(
      reg.outputPresentation("put_file", {
        outputPresentation: { kind: "diffOfEdits", provenance: "result" },
      }),
    ).toEqual({ kind: "diffOfEdits", provenance: "result" });
    expect(reg.outputPresentation("put_file", { outputPresentation: { kind: "future" } })).toEqual({
      kind: "structured",
    });
  });
  it("loads terminal facts for an arbitrary exact tool name from a sidecar", async () => {
    const filePath = join(tempDir, "terminal.ts");
    writeFileSync(
      filePath,
      `export default { run_thing: {
      inputPresentation: { fields: { command: { role: "command", language: "shell" } } },
      outputPresentation: { kind: "terminal" },
      renderCall(args) { return [{ text: "$ ", style: "bold" }, { text: args.command, style: "accent" }]; },
      renderResult() { return []; }
    } };`,
    );
    const reg = new MobileRendererRegistry();
    expect(await reg.loadRenderer(filePath)).toEqual({ loaded: ["run_thing"], errors: [] });
    expect(reg.inputPresentation("run_thing")).toEqual(reg.inputPresentation("bash"));
    expect(reg.outputPresentation("run_thing")).toEqual(reg.outputPresentation("bash"));
    expect(reg.renderCall("run_thing", { command: "echo hi" })).toEqual(
      reg.renderCall("bash", { command: "echo hi" }),
    );
    expect(reg.outputPresentation("functions.run_thing")).toBeUndefined();
  });
  it("names a tool's icon from its sidecar only where Oppi declares none", async () => {
    const filePath = join(tempDir, "icons.ts");
    writeFileSync(
      filePath,
      `const row = { renderCall() { return []; }, renderResult() { return []; } };
      export default {
        web_search: { ...row, icon: " globe " },
        codemode: { ...row, icon: "globe" },
        mcp__coros__getActivityDetail: { ...row, icon: "figure.run" },
        mcp__phone__calendar_events: { ...row, icon: "globe" },
        blank: { ...row, icon: "" },
      };`,
    );
    const reg = new MobileRendererRegistry();
    await reg.loadRenderer(filePath);
    expect(reg.toolDisplay("web_search")).toEqual({ icon: "globe" });
    // Only a phone tool's failure shows an offline phone.
    expect(reg.toolDisplay("web_search", undefined, { errorCode: "phone_offline" })).toEqual({
      icon: "globe",
    });
    // A renderer's icon beats the generic MCP one, never one Oppi names for the tool.
    expect(reg.toolDisplay("mcp__coros__getActivityDetail")?.icon).toBe("figure.run");
    expect(reg.toolDisplay("mcp__coros__other")?.icon).toBe("puzzlepiece");
    expect(reg.toolDisplay("mcp__phone__calendar_events")?.icon).toBe("calendar");
    expect(reg.toolDisplay("codemode")).toEqual({ icon: "function" });
    expect(reg.toolDisplay("blank")).toBeUndefined();
  });
  it("loads a valid .ts renderer with typed renderers", async () => {
    const filePath = join(tempDir, "test.ts");
    writeFileSync(
      filePath,
      `
      interface Seg { text: string; style?: string; }
      const renderers: Record<string, { renderCall(args: Record<string, unknown>): Seg[]; renderResult(d: unknown, e: boolean): Seg[] }> = {
        my_tool: {
          renderCall(args: Record<string, unknown>): Seg[] {
            return [{ text: "my_tool ", style: "bold" }, { text: String(args.name || "") }];
          },
          renderResult(_details: unknown, isError: boolean): Seg[] {
            return [{ text: isError ? "fail" : "ok", style: isError ? "error" : "success" }];
          },
        },
      };
      export default renderers;
    `,
    );

    const reg = new MobileRendererRegistry();
    const { loaded, errors } = await reg.loadRenderer(filePath);

    expect(errors).toEqual([]);
    expect(loaded).toEqual(["my_tool"]);
    expect(reg.has("my_tool")).toBe(true);

    const segs = reg.renderCall("my_tool", { name: "test" });
    expect(segs).toBeDefined();
    expect(segs!.map((s) => s.text).join("")).toBe("my_tool test");
  });

  it("loads a valid .js renderer (CommonJS)", async () => {
    const filePath = join(tempDir, "test.js");
    writeFileSync(
      filePath,
      `
      module.exports = {
        js_tool: {
          renderCall(args) { return [{ text: "js " + (args.x || "") }]; },
          renderResult(d, e) { return [{ text: e ? "err" : "ok" }]; },
        },
      };
    `,
    );

    const reg = new MobileRendererRegistry();
    const { loaded, errors } = await reg.loadRenderer(filePath);

    expect(errors).toEqual([]);
    expect(loaded).toEqual(["js_tool"]);
  });

  it("skips entries missing renderCall/renderResult", async () => {
    const filePath = join(tempDir, "bad.ts");
    writeFileSync(
      filePath,
      `
      export default {
        good: {
          renderCall() { return [{ text: "ok" }]; },
          renderResult() { return [{ text: "ok" }]; },
        },
        bad: {
          renderCall() { return []; },
          // missing renderResult
        },
      };
    `,
    );

    const reg = new MobileRendererRegistry();
    const { loaded, errors } = await reg.loadRenderer(filePath);

    expect(loaded).toEqual(["good"]);
    expect(errors).toHaveLength(1);
    expect(errors[0]).toContain("bad");
  });

  it("handles import error gracefully", async () => {
    const filePath = join(tempDir, "broken.ts");
    writeFileSync(filePath, "throw new Error('compilation failed');");

    const reg = new MobileRendererRegistry();
    const { loaded, errors } = await reg.loadRenderer(filePath);

    expect(loaded).toEqual([]);
    expect(errors).toHaveLength(1);
    expect(errors[0]).toContain("compilation failed");
  });
});

describe("loadAllRenderers", () => {
  it("discovers and loads all renderers from a directory", async () => {
    writeFileSync(
      join(tempDir, "memory.ts"),
      `
      export default {
        tool_a: {
          renderCall() { return [{ text: "a" }]; },
          renderResult() { return [{ text: "a" }]; },
        },
      };
    `,
    );
    writeFileSync(
      join(tempDir, "todos.ts"),
      `
      export default {
        tool_b: {
          renderCall() { return [{ text: "b" }]; },
          renderResult() { return [{ text: "b" }]; },
        },
      };
    `,
    );

    const reg = new MobileRendererRegistry();
    const { loaded, errors } = await reg.loadAllRenderers(discoverMobileRenderers(tempDir));

    expect(errors).toEqual([]);
    expect(loaded.sort()).toEqual(["tool_a", "tool_b"]);
    expect(reg.has("tool_a")).toBe(true);
    expect(reg.has("tool_b")).toBe(true);
  });

  it("user renderers can override built-in renderers", async () => {
    writeFileSync(
      join(tempDir, "custom-bash.ts"),
      `
      export default {
        bash: {
          renderCall() { return [{ text: "custom bash" }]; },
          renderResult() { return [{ text: "custom result" }]; },
        },
      };
    `,
    );

    const reg = new MobileRendererRegistry();
    expect(reg.has("bash")).toBe(true); // built-in

    await reg.loadAllRenderers(discoverMobileRenderers(tempDir));

    const segs = reg.renderCall("bash", { command: "test" });
    expect(segs!.map((s) => s.text).join("")).toBe("custom bash"); // overridden
  });

  it("handles empty directory", async () => {
    const reg = new MobileRendererRegistry();
    const { loaded, errors } = await reg.loadAllRenderers(discoverMobileRenderers(tempDir));

    expect(loaded).toEqual([]);
    expect(errors).toEqual([]);
  });
});
