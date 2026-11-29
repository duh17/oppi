import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { beforeEach, describe, expect, it, vi } from "vitest";

import { parseCliArgs } from "../src/cli/args.js";
import { cmdAgent } from "../src/cli/commands/agent.js";
import { localApiRequest, type LocalApiConnection } from "../src/cli/local-api-client.js";
import { captureCliOutput } from "../src/cli/output.js";
import { runCli } from "../src/cli/runner.js";

vi.mock("../src/cli/local-api-client.js", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../src/cli/local-api-client.js")>();
  return { ...actual, localApiRequest: vi.fn() };
});

const storage = {} as LocalApiConnection;
const request = vi.mocked(localApiRequest);

const created = { agent: { id: "agent-1", name: "Reviewer", status: "active", version: 1 } };
const updated = { agent: { id: "agent-1", name: "Reviewer", status: "active", version: 4 } };

async function runAgent(
  action: string,
  positional: string[],
  flags: Record<string, string>,
): Promise<{ stdout: string; exitCode: number }> {
  return captureCliOutput(() => cmdAgent(storage, action, positional, { json: "true", ...flags }));
}

function postedBody(): Record<string, unknown> {
  const call = request.mock.calls.find((entry) => entry[1] === "/agents");
  expect(call).toBeDefined();
  return (call?.[2] as { body: Record<string, unknown> }).body;
}

function patchedBody(): Record<string, unknown> {
  const call = request.mock.calls.find((entry) => String(entry[1]).startsWith("/agents/"));
  expect(call).toBeDefined();
  return (call?.[2] as { body: Record<string, unknown> }).body;
}

describe("agent create/update editor-flag parity", () => {
  beforeEach(() => {
    request.mockReset();
    request.mockResolvedValue(created as never);
  });

  it("maps first-class create flags onto the native-editor definition fields", async () => {
    const captured = await runAgent("create", [], {
      name: "Reviewer",
      description: "Reviews diffs",
      icon: "🧘",
      instructions: "Be careful",
      "instructions-mode": "replace",
      tools: "read, bash",
      plugins: "webtools, notebook",
      mcp: "gmail, xcode",
      skills: "review, security",
      "no-ask": "true",
      "no-context-files": "true",
      "allowed-workspaces": "ws-1, ws-2",
      "required-runtime": "sandbox",
    });

    expect(captured.exitCode).toBe(0);
    expect(postedBody()).toEqual({
      name: "Reviewer",
      description: "Reviews diffs",
      icon: { kind: "emoji", value: "🧘" },
      instructions: { mode: "replace", text: "Be careful" },
      capabilities: {
        tools: ["read", "bash"],
        ask: false,
        plugins: ["webtools", "notebook"],
        mcp: { gmail: "all", xcode: "all" },
      },
      context: { skills: ["review", "security"], contextFiles: false },
      launchConstraints: {
        allowedWorkspaceIds: ["ws-1", "ws-2"],
        requiredRuntime: "sandbox",
      },
    });
  });

  it("writes --chat-style on create and clears it with default on update", async () => {
    await runAgent("create", [], { name: "Reviewer", "chat-style": "chat" });
    expect(postedBody()).toEqual({ name: "Reviewer", chatStyle: "chat" });

    // A new Agent already follows the app setting; the server refuses a null style.
    request.mockClear();
    await runAgent("create", [], { name: "Reviewer", "chat-style": "default" });
    expect(postedBody()).toEqual({ name: "Reviewer" });

    request.mockClear();
    request.mockResolvedValueOnce(updated as never);
    await runAgent("update", ["Reviewer"], { "chat-style": "default" });
    expect(patchedBody()).toEqual({ chatStyle: null });

    request.mockClear();
    request.mockResolvedValueOnce(updated as never);
    await runAgent("update", ["Reviewer"], { "chat-style": "full" });
    expect(patchedBody()).toEqual({ chatStyle: "full" });

    request.mockClear();
    const refused = await runAgent("create", [], { name: "Reviewer", "chat-style": "compact" });
    expect(refused.exitCode).toBe(1);
    expect(JSON.parse(refused.stdout)).toMatchObject({
      ok: false,
      error: { message: "--chat-style must be full, chat, or default" },
    });
    expect(request).not.toHaveBeenCalled();
  });

  it("lets create omission inherit defaults instead of sending empty editor fields", async () => {
    await runAgent("create", [], { name: "Reviewer" });
    expect(postedBody()).toEqual({ name: "Reviewer" });
  });

  it("defaults instruction mode to append when creating from text without --instructions-mode", async () => {
    await runAgent("create", [], { name: "Reviewer", instructions: "Review diffs" });
    expect(postedBody()).toEqual({
      name: "Reviewer",
      instructions: { mode: "append", text: "Review diffs" },
    });
  });

  it("keeps JSON instructions.mode when overlaying --instructions without --instructions-mode", async () => {
    await runAgent("create", [], {
      name: "Reviewer",
      instructions: "new",
      "definition-json": JSON.stringify({
        instructions: { mode: "replace", text: "old" },
      }),
    });
    expect(postedBody()).toEqual({
      name: "Reviewer",
      instructions: { mode: "replace", text: "new" },
    });
  });

  it("reads --instructions-file and rejects combining it with --instructions", async () => {
    const dir = mkdtempSync(join(tmpdir(), "oppi-agent-instructions-"));
    try {
      const path = join(dir, "instructions.md");
      writeFileSync(path, "From file");
      await runAgent("create", [], {
        name: "Reviewer",
        "instructions-file": path,
        "instructions-mode": "replace",
      });
      expect(postedBody()).toEqual({
        name: "Reviewer",
        instructions: { mode: "replace", text: "From file" },
      });
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }

    request.mockClear();
    const captured = await runAgent("create", [], {
      name: "Reviewer",
      instructions: "inline",
      "instructions-file": "instructions.md",
    });
    expect(captured.exitCode).toBe(1);
    expect(JSON.parse(captured.stdout)).toMatchObject({
      ok: false,
      error: { message: "--instructions and --instructions-file cannot be used together" },
    });
    expect(request).not.toHaveBeenCalled();
  });

  it("reads `none` as exact none, `all` as inherit where there is one, and refuses an empty value", async () => {
    await runAgent("create", [], {
      name: "Reviewer",
      skills: "none",
      plugins: "none",
      mcp: "none",
    });
    expect(postedBody()).toEqual({
      name: "Reviewer",
      capabilities: { plugins: [], mcp: {} },
      context: { skills: [] },
    });
    request.mockReset();
    request.mockResolvedValue(created as never);
    await runAgent("create", [], { name: "Reviewer", skills: "all" });
    expect(postedBody()).toEqual({ name: "Reviewer", context: { skills: null } });
    // Plugins and MCP servers have no "all": an Agent reaches only what it names.
    request.mockClear();
    const all = await runAgent("create", [], { name: "Reviewer", mcp: "all" });
    expect(all.exitCode).toBe(1);
    expect(JSON.parse(all.stdout)).toMatchObject({
      ok: false,
      error: { message: expect.stringContaining("--mcp all is not a choice") },
    });
    expect(request).not.toHaveBeenCalled();
    // An empty value reads as "everything" to whoever meant "nothing": it is refused instead.
    request.mockClear();
    const refused = await runAgent("create", [], { name: "Reviewer", skills: "" });
    expect(refused.exitCode).toBe(1);
    expect(JSON.parse(refused.stdout)).toMatchObject({
      ok: false,
      error: { message: expect.stringContaining("an empty value is neither none nor all") },
    });
    expect(request).not.toHaveBeenCalled();
  });

  it("maps parseCliArgs --skills none and --mcp none through cmdAgent to exact none", async () => {
    const parsed = parseCliArgs([
      "agent",
      "create",
      "--name",
      "Reviewer",
      "--skills",
      "none",
      "--mcp",
      "none",
    ]);
    expect(parsed.flags).toMatchObject({ name: "Reviewer", skills: "none", mcp: "none" });
    await runAgent(parsed.positional[0] ?? "create", parsed.positional.slice(1), parsed.flags);
    expect(postedBody()).toEqual({
      name: "Reviewer",
      capabilities: { mcp: {} },
      context: { skills: [] },
    });
  });

  it("maps parseCliArgs empty --allowed-workspaces to the empty-list rejection", async () => {
    const parsed = parseCliArgs([
      "agent",
      "create",
      "--name",
      "Reviewer",
      "--allowed-workspaces",
      "",
    ]);
    expect(parsed.flags["allowed-workspaces"]).toBe("");
    const captured = await runAgent(
      parsed.positional[0] ?? "create",
      parsed.positional.slice(1),
      parsed.flags,
    );
    expect(captured.exitCode).toBe(1);
    expect(JSON.parse(captured.stdout)).toMatchObject({
      ok: false,
      error: { message: "--allowed-workspaces must not be empty" },
    });
    expect(request).not.toHaveBeenCalled();
  });

  it("rejects an empty --allowed-workspaces list", async () => {
    const captured = await runAgent("create", [], {
      name: "Reviewer",
      "allowed-workspaces": " , ",
    });
    expect(captured.exitCode).toBe(1);
    expect(JSON.parse(captured.stdout)).toMatchObject({
      ok: false,
      error: { message: "--allowed-workspaces must not be empty" },
    });
    expect(request).not.toHaveBeenCalled();
  });

  it("rejects --clear-* flags on create", async () => {
    const result = await runCli(
      ["agent", "create", "--name", "Reviewer", "--clear-description", "--json"],
      { captureHuman: true },
    );
    expect(result.exitCode).toBe(1);
    expect(result.error?.message).toMatch(
      /^Unsupported flag for 'agent create': --clear-description\./,
    );
    expect(request).not.toHaveBeenCalled();
  });

  it("patches from editor flags without JSON and overlays --name", async () => {
    request.mockResolvedValueOnce(updated as never);
    const captured = await runAgent("update", ["Reviewer"], {
      name: "FlagName",
      description: "Updated from flags",
      icon: "folder",
      "required-runtime": "host",
      "expected-version": "3",
    });

    expect(captured.exitCode).toBe(0);
    expect(request).toHaveBeenCalledWith(storage, "/agents/Reviewer?expectedVersion=3", {
      method: "PATCH",
      body: {
        name: "FlagName",
        description: "Updated from flags",
        icon: { kind: "symbol", name: "folder" },
        launchConstraints: { requiredRuntime: "host" },
      },
    });
  });

  it("rejects nested flags when definition JSON already set the parent object to null", async () => {
    const resources = await runAgent("update", ["Reviewer"], {
      skills: "review",
      "definition-json": JSON.stringify({ context: null }),
    });
    expect(resources.exitCode).toBe(1);
    expect(JSON.parse(resources.stdout)).toMatchObject({
      ok: false,
      error: {
        message: "cannot overlay context.skills because context is null in the definition JSON",
      },
    });
    expect(request).not.toHaveBeenCalled();

    const constraints = await runAgent("update", ["Reviewer"], {
      "required-runtime": "sandbox",
      "definition-json": JSON.stringify({ launchConstraints: null }),
    });
    expect(constraints.exitCode).toBe(1);
    expect(JSON.parse(constraints.stdout).error.message).toBe(
      "cannot overlay launchConstraints.requiredRuntime because launchConstraints is null in the definition JSON",
    );
    expect(request).not.toHaveBeenCalled();
  });

  it("overlays flags onto JSON without dropping sibling nested fields", async () => {
    request.mockResolvedValueOnce(updated as never);
    await runAgent("update", ["Reviewer"], {
      skills: "new-skill",
      "required-runtime": "sandbox",
      "definition-json": JSON.stringify({
        capabilities: { tools: ["read", "write"], plugins: ["webtools"] },
        context: { skills: ["old-skill"], sessionHistory: false },
        launchConstraints: { allowedWorkspaceIds: ["ws-1"], requiredRuntime: "host" },
        sessionDefaults: { model: "json-model" },
      }),
    });

    expect(patchedBody()).toEqual({
      capabilities: { tools: ["read", "write"], plugins: ["webtools"] },
      context: { skills: ["new-skill"], sessionHistory: false },
      launchConstraints: { allowedWorkspaceIds: ["ws-1"], requiredRuntime: "sandbox" },
      sessionDefaults: { model: "json-model" },
    });
  });

  it("requires instruction text from flags or JSON when --instructions-mode is set", async () => {
    const modeOnly = await runAgent("update", ["Reviewer"], { "instructions-mode": "replace" });
    expect(modeOnly.exitCode).toBe(1);
    expect(JSON.parse(modeOnly.stdout)).toMatchObject({
      ok: false,
      error: {
        message:
          "--instructions-mode requires --instructions, --instructions-file, or instructions.text in the definition JSON",
      },
    });
    expect(request).not.toHaveBeenCalled();

    request.mockResolvedValueOnce(updated as never);
    await runAgent("update", ["Reviewer"], {
      "instructions-mode": "replace",
      "definition-json": JSON.stringify({
        instructions: { mode: "append", text: "Keep me" },
      }),
    });
    expect(patchedBody()).toEqual({
      instructions: { mode: "replace", text: "Keep me" },
    });
  });

  it("writes update reset flags as JSON-null nested keys and rejects value/clear twins", async () => {
    request.mockResolvedValueOnce(updated as never);
    await runAgent("update", ["Reviewer"], {
      "clear-description": "true",
      "clear-icon": "true",
      "clear-instructions": "true",
      "clear-skills": "true",
      "clear-plugins": "true",
      "clear-mcp": "true",
      "clear-allowed-workspaces": "true",
      "clear-required-runtime": "true",
    });
    expect(patchedBody()).toEqual({
      description: null,
      icon: null,
      instructions: null,
      capabilities: { plugins: null, mcp: null },
      context: { skills: null },
      launchConstraints: { allowedWorkspaceIds: null, requiredRuntime: null },
    });

    request.mockClear();
    const captured = await runAgent("update", ["Reviewer"], {
      description: "keep",
      "clear-description": "true",
    });
    expect(captured.exitCode).toBe(1);
    expect(JSON.parse(captured.stdout)).toMatchObject({
      ok: false,
      error: { message: "--description and --clear-description cannot be used together" },
    });
    expect(request).not.toHaveBeenCalled();
  });

  it.each([
    ["icon", "clear-icon"],
    ["instructions", "clear-instructions"],
    ["instructions-file", "clear-instructions"],
    ["instructions-mode", "clear-instructions"],
    ["skills", "clear-skills"],
    ["plugins", "clear-plugins"],
    ["mcp", "clear-mcp"],
    ["allowed-workspaces", "clear-allowed-workspaces"],
    ["required-runtime", "clear-required-runtime"],
  ] as const)("rejects combining --%s with --%s", async (valueFlag, clearFlag) => {
    const captured = await runAgent("update", ["Reviewer"], {
      [valueFlag]: valueFlag === "required-runtime" ? "host" : "x",
      [clearFlag]: "true",
    });
    expect(captured.exitCode).toBe(1);
    expect(JSON.parse(captured.stdout).error.message).toMatch(
      new RegExp(`--${valueFlag}.*--${clearFlag}|--${clearFlag}`),
    );
    expect(request).not.toHaveBeenCalled();
  });

  it("keeps JSON-only create and update bodies unchanged when no editor flags are set", async () => {
    await runAgent("create", [], {
      "definition-json": JSON.stringify({
        name: "Inline Reviewer",
        description: "Inline create",
        context: { skills: ["review"] },
      }),
    });
    expect(postedBody()).toEqual({
      name: "Inline Reviewer",
      description: "Inline create",
      context: { skills: ["review"] },
    });

    request.mockResolvedValueOnce(updated as never);
    await runAgent("update", ["agent-1"], {
      "definition-json": JSON.stringify({ description: "Inline update" }),
    });
    expect(patchedBody()).toEqual({ description: "Inline update" });
  });
});

describe("agent get human inspection", () => {
  beforeEach(() => {
    request.mockReset();
    request.mockResolvedValue({
      agent: { id: "agent-1", name: "Sensei", status: "active", version: 2 },
    } as never);
  });

  it("prints metadata and tells agents to pass --json for the full definition", async () => {
    const log = vi.spyOn(console, "log").mockImplementation(() => undefined);
    try {
      await cmdAgent(storage, "get", ["Sensei"], {});
      const text = log.mock.calls.flat().join("\n");
      expect(text).toContain("agent-1");
      expect(text).toContain("Sensei");
      expect(text).toContain("active");
      expect(text).toContain("v2");
      expect(text).toContain("For the full definition, run `oppi agent get Sensei --json`.");
      expect(text).not.toContain("sessionDefaults");
      expect(text).not.toContain("capabilities");
    } finally {
      log.mockRestore();
    }
  });
});
