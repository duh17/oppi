/**
 * Tests for MobileRendererRegistry and built-in tool renderers.
 */
import { describe, expect, it } from "vitest";
import { MobileRendererRegistry, type StyledSegment } from "../src/shared/mobile-renderer.js";

function textOf(segs: StyledSegment[] | undefined): string {
  return (segs || []).map((s) => s.text).join("");
}

function styleOf(segs: StyledSegment[] | undefined, index: number): string | undefined {
  return segs?.[index]?.style;
}

describe("MobileRendererRegistry", () => {
  it("only registry declarations grant voice setting effects", () => {
    const registry = new MobileRendererRegistry();
    const details = {
      kind: "voice_reply_mode",
      mode: "manual",
      outputPresentation: { kind: "structured", settingEffect: "voiceReplyMode" },
    };
    expect(registry.outputPresentation("unrelated", details)).toEqual({ kind: "structured" });
    expect(registry.outputPresentation("voice_reply_mode", details)).toEqual({
      kind: "structured",
      settingEffect: "voiceReplyMode",
    });
    registry.register("custom_settings", {
      outputPresentation: { kind: "structured", settingEffect: "voiceReplyMode" },
      renderCall: () => [],
      renderResult: () => [],
    });
    expect(registry.outputPresentation("custom_settings", details)).toEqual({
      kind: "structured",
      settingEffect: "voiceReplyMode",
    });
  });
  it("declares the codemode status header that clients may hide", () => {
    const registry = new MobileRendererRegistry();
    const fact = registry.outputPresentation("codemode", { calls: [] });
    expect(fact?.kind).toBe("structured");
    const header = new RegExp(`^(?:${fact?.statusHeader})`);
    // Live results join content items with "", history with "\n".
    for (const output of [
      "Script completed\nWall time 1.6 seconds\nOutput:\nhello",
      "Script failed\nWall time 0.1 seconds\nOutput:\n\nScript error:\nTypeError",
    ]) {
      expect(header.test(output)).toBe(true);
      expect(output.replace(header, "").startsWith("\n")).toBe(false);
    }
    expect(header.test("Rejected input: timeout_ms must be positive")).toBe(false);
    // A result cannot declare its own header.
    expect(
      registry.outputPresentation("unrelated", {
        outputPresentation: { kind: "structured", statusHeader: ".*" },
      }),
    ).toEqual({ kind: "structured" });
  });
  it("declares file roles and requested/result semantics independently of summaries", () => {
    const reg = new MobileRendererRegistry();
    expect(reg.inputPresentation("read")).toEqual({
      fields: {
        path: { role: "filePath" },
        offset: { role: "lineOffset" },
        limit: { role: "lineLimit" },
      },
    });
    expect(reg.inputPresentation("write")).toEqual({
      fields: {
        path: { role: "filePath" },
        content: { role: "fileContent" },
      },
    });
    expect(reg.inputPresentation("edit")).toEqual({
      fields: { path: { role: "filePath" }, edits: { role: "edits" } },
    });
    expect(reg.outputPresentation("read")).toEqual({ kind: "fileContent", provenance: "result" });
    expect(reg.outputPresentation("write")).toEqual({
      kind: "fileContent",
      provenance: "requested",
    });
    expect(reg.outputPresentation("edit")).toEqual({ kind: "diffOfEdits", provenance: "result" });
    for (const name of ["Read", "functions.read", "tools/write", "mcp__x__edit"]) {
      expect(reg.inputPresentation(name)).toBeUndefined();
      expect(reg.outputPresentation(name)).toBeUndefined();
    }
    expect(
      textOf(reg.renderCall("read", { path: "/skills/testing/SKILL.md", offset: 3, limit: 5 })),
    ).toBe("read [skill] testing:3-7");
  });
  it("has built-in renderers for all standard tools", () => {
    const reg = new MobileRendererRegistry();
    for (const tool of [
      "ask",
      "oppi",
      "bash",
      "read",
      "edit",
      "write",
      "grep",
      "find",
      "ls",
      "todo",
    ]) {
      expect(reg.has(tool), `missing renderer for ${tool}`).toBe(true);
    }
  });

  it("returns undefined for unknown tools", () => {
    const reg = new MobileRendererRegistry();
    expect(reg.renderCall("unknown_tool", {})).toBeUndefined();
    expect(reg.renderResult("unknown_tool", {}, false)).toBeUndefined();
  });

  it("catches renderer errors and returns undefined", () => {
    const reg = new MobileRendererRegistry();
    reg.register("broken", {
      renderCall() {
        throw new Error("boom");
      },
      renderResult() {
        throw new Error("boom");
      },
    });
    expect(reg.renderCall("broken", {})).toBeUndefined();
    expect(reg.renderResult("broken", {}, false)).toBeUndefined();
  });

  it("rejects invalid sidecar segment shapes and styles", () => {
    const reg = new MobileRendererRegistry();
    reg.register("unsafe", {
      renderCall: () => [{ text: "unsafe", style: "html" }] as never,
      renderResult: () => [{ text: 42 }] as never,
    });

    expect(reg.renderCall("unsafe", {})).toBeUndefined();
    expect(reg.renderResult("unsafe", {}, false)).toBeUndefined();
  });

  it("registerAll merges renderers", () => {
    const reg = new MobileRendererRegistry();
    reg.registerAll({
      custom_tool: {
        renderCall(args) {
          return [{ text: `custom ${args.x}` }];
        },
        renderResult(_d, isError) {
          return [{ text: isError ? "fail" : "ok" }];
        },
      },
    });
    expect(reg.has("custom_tool")).toBe(true);
    expect(textOf(reg.renderCall("custom_tool", { x: "hi" }))).toBe("custom hi");
  });

  it("registerAll skips invalid entries", () => {
    const reg = new MobileRendererRegistry();
    const before = reg.size;
    reg.registerAll({
      bad1: { renderCall: "not a function" } as any,
      bad2: null as any,
    });
    expect(reg.size).toBe(before);
  });
});

describe("oppi renderer", () => {
  const reg = new MobileRendererRegistry();

  it("renders only the resource then action; parameters stay in the expanded view", () => {
    const segs = reg.renderCall("oppi", {
      args: ["session", "search", "workspace", "search", "--workspace", "oppi"],
    });

    expect(textOf(segs)).toBe("oppi session search");
    expect(styleOf(segs, 0)).toBe("bold");
    expect(styleOf(segs, 1)).toBe("accent");
    expect(styleOf(segs, 2)).toBe("muted");
    expect(textOf(segs)).not.toContain("workspace search");
  });

  it.each([
    { args: ["status", "--help"], title: "oppi status" },
    { args: ["session", "help"], title: "oppi session" },
    { args: ["session", "help", "send"], title: "oppi session send" },
    { args: ["help", "session", "inspect"], title: "oppi session inspect" },
    { args: ["session", "inspect", "--help"], title: "oppi session inspect" },
  ])("normalizes help form $args to $title", ({ args, title }) => {
    expect(textOf(reg.renderCall("oppi", { args }))).toBe(title);
  });

  it("normalizes the optional leading oppi accepted by the command classifier", () => {
    const segs = reg.renderCall("oppi", {
      args: ["oppi", "session", "search", "workspace"],
    });

    expect(textOf(segs)).toBe("oppi session search");
  });

  it.each([
    { args: ["status"], title: "oppi status" },
    { args: ["workspace", "list"], title: "oppi workspace list" },
    { args: ["workspace", "get", "ws-1"], title: "oppi workspace get" },
    { args: ["workspace", "create", "--name", "Scratch"], title: "oppi workspace create" },
    { args: ["workspace", "update", "ws-1", "--name", "Renamed"], title: "oppi workspace update" },
    { args: ["workspace", "delete", "ws-1"], title: "oppi workspace delete" },
    { args: ["workspace", "remove", "ws-1"], title: "oppi workspace remove" },
    { args: ["worktree", "list", "--workspace", "ws-1"], title: "oppi worktree list" },
    { args: ["worktree", "get", "main", "--workspace", "ws-1"], title: "oppi worktree get" },
    { args: ["worktree", "status", "main", "--workspace", "ws-1"], title: "oppi worktree status" },
    {
      args: ["worktree", "preview", "main", "--workspace", "ws-1", "--into", "base"],
      title: "oppi worktree preview",
    },
    {
      args: ["worktree", "create", "--workspace", "ws-1", "--branch", "feature/x"],
      title: "oppi worktree create",
    },
    {
      args: ["worktree", "open", "--workspace", "ws-1", "--branch", "feature/x"],
      title: "oppi worktree open",
    },
    { args: ["worktree", "remove", "wt-1", "--workspace", "ws-1"], title: "oppi worktree remove" },
    { args: ["agent", "list"], title: "oppi agent list" },
    { args: ["agent", "get", "agent-1"], title: "oppi agent get" },
    { args: ["agent", "create", "--name", "Reviewer"], title: "oppi agent create" },
    { args: ["agent", "update", "agent-1", "--definition-json", "{}"], title: "oppi agent update" },
    { args: ["agent", "archive", "agent-1"], title: "oppi agent archive" },
    { args: ["session", "list", "--workspace", "ws-1"], title: "oppi session list" },
    { args: ["session", "get", "sess-1"], title: "oppi session get" },
    { args: ["session", "trace-outline", "sess-1"], title: "oppi session trace-outline" },
    { args: ["session", "read", "sess-1", "--tail", "10"], title: "oppi session read" },
    { args: ["session", "events", "sess-1", "--since", "10"], title: "oppi session events" },
    { args: ["session", "trace", "sess-1", "--include", "tools"], title: "oppi session trace" },
    { args: ["session", "search", "needle", "--all"], title: "oppi session search" },
    { args: ["session", "inspect", "sess-1", "--view", "summary"], title: "oppi session inspect" },
    { args: ["session", "tool-output", "sess-1", "call-1"], title: "oppi session tool-output" },
    {
      args: ["session", "trace-page", "sess-1", "--target-events", "20"],
      title: "oppi session trace-page",
    },
    {
      args: ["session", "wait", "sess-1", "--for", "idle"],
      title: "oppi session wait sess-1 · idle",
    },
    {
      args: ["session", "create", "--workspace", "ws-1", "--prompt", "Review"],
      title: "oppi session create",
    },
    { args: ["session", "send", "sess-1", "--text", "Continue"], title: "oppi session send" },
    { args: ["session", "abort", "sess-1"], title: "oppi session abort" },
    { args: ["session", "stop", "sess-1"], title: "oppi session stop" },
    { args: ["session", "resume", "sess-1"], title: "oppi session resume" },
    { args: ["session", "fork", "sess-1", "--entry", "entry-1"], title: "oppi session fork" },
    { args: ["session", "delete", "sess-1"], title: "oppi session delete" },
    { args: ["schedule", "list", "--workspace", "ws-1"], title: "oppi schedule list" },
    { args: ["schedule", "get", "sch-1"], title: "oppi schedule get" },
    { args: ["schedule", "runs", "sch-1", "--limit", "10"], title: "oppi schedule runs" },
    {
      args: ["schedule", "create", "--workspace", "ws-1", "--prompt", "Review", "--every", "1d"],
      title: "oppi schedule create",
    },
    {
      args: ["schedule", "update", "sch-1", "--definition-json", "{}"],
      title: "oppi schedule update",
    },
    { args: ["schedule", "run", "sch-1", "--request-id", "req-1"], title: "oppi schedule run" },
    { args: ["schedule", "pause", "sch-1"], title: "oppi schedule pause" },
    { args: ["schedule", "resume", "sch-1"], title: "oppi schedule resume" },
    { args: ["schedule", "archive", "sch-1"], title: "oppi schedule archive" },
    { args: ["schedule", "restore", "sch-1"], title: "oppi schedule restore" },
  ])("keeps $title collapsed consistently", ({ args, title }) => {
    expect(textOf(reg.renderCall("oppi", { args }))).toBe(title);
  });

  it("bounds and sanitizes malformed command titles", () => {
    const longResource = `resource-${"x".repeat(200)}\n# injected`;
    const longAction = `action-${"y".repeat(200)}\n## injected`;
    const title = textOf(reg.renderCall("oppi", { args: [longResource, longAction] }));

    expect(title).not.toContain("\n");
    expect(title.length).toBeLessThanOrEqual(90);
    expect(title).not.toContain("injected");
  });

  it("does not expose malformed flag-first arguments before classification rejects them", () => {
    const segs = reg.renderCall("oppi", {
      args: ["--text", "private message"],
    });

    expect(textOf(segs)).toBe("oppi command");
    expect(textOf(segs)).not.toContain("private message");
  });

  it("does not expose inline write bodies in collapsed chrome", () => {
    const segs = reg.renderCall("oppi", {
      args: ["session", "send", "sess-1", "--text", "private message"],
    });

    expect(textOf(segs)).toBe("oppi session send");
    expect(textOf(segs)).not.toContain("private message");
  });

  it("includes shortened wait targets and the effective condition immediately", () => {
    const segs = reg.renderCall("oppi", {
      args: [
        "session",
        "wait",
        "5c6965d2-591a-4f6c-9676-f7fa400cf370",
        "--for",
        "either",
        "--timeout",
        "20m",
      ],
    });

    expect(textOf(segs)).toBe("oppi session wait 5c6965d2… · either");
    expect(textOf(segs)).not.toContain("20m");
    expect(textOf(segs)).not.toContain("--timeout");
  });

  it("keeps short wait ids as-is and defaults omitted --for to either", () => {
    expect(textOf(reg.renderCall("oppi", { args: ["session", "wait", "sess-1"] }))).toBe(
      "oppi session wait sess-1 · either",
    );
    expect(
      textOf(reg.renderCall("oppi", { args: ["session", "wait", "VdIJFnVV", "--for", "idle"] })),
    ).toBe("oppi session wait VdIJFnVV · idle");
  });

  it("caps wait titles at two ids then +N", () => {
    expect(
      textOf(
        reg.renderCall("oppi", {
          args: ["session", "wait", "one", "two", "three", "four", "--timeout", "5m"],
        }),
      ),
    ).toBe("oppi session wait one two +2 · either");
  });

  it("shows a concise result count for session search", () => {
    const segs = reg.renderResult(
      "oppi",
      {
        args: ["session", "search", "workspace"],
        data: { total_results: 3, results: [{}, {}, {}] },
      },
      false,
    );

    expect(textOf(segs)).toBe("3 results");
    expect(styleOf(segs, 0)).toBe("success");
  });

  it("renders errors explicitly", () => {
    const segs = reg.renderResult("oppi", { args: ["session", "get", "missing"] }, true);

    expect(textOf(segs)).toBe("failed");
    expect(styleOf(segs, 0)).toBe("error");
  });

  it("renders cancellation without a successful search badge", () => {
    const segs = reg.renderResult(
      "oppi",
      {
        args: ["session", "search", "workspace"],
        outcome: "cancelled",
        data: { total_results: 0 },
      },
      false,
    );

    expect(textOf(segs)).toBe("cancelled");
    expect(styleOf(segs, 0)).toBe("dim");
  });
});

describe("ask renderer", () => {
  const reg = new MobileRendererRegistry();

  it("renderCall shows ask prefix and question count", () => {
    const segs = reg.renderCall("ask", {
      questions: [
        { id: "install", question: "Where should I install it?" },
        { id: "scope", question: "Which scope?" },
      ],
    });
    expect(textOf(segs)).toBe("ask 2 questions");
    expect(styleOf(segs, 0)).toBe("bold");
    expect(styleOf(segs, 1)).toBe("muted");
  });

  it("renderResult uses question text and joins multi-select answer labels", () => {
    const segs = reg.renderResult(
      "ask",
      {
        questions: [
          {
            id: "targets",
            question: "Which targets?",
            options: [
              { value: "ios", label: "iOS app" },
              { value: "mac", label: "Mac app" },
            ],
          },
        ],
        answers: { targets: ["ios", "mac"] },
        allIgnored: false,
      },
      false,
    );
    expect(textOf(segs)).toBe("✓ Which targets?: iOS app, Mac app");
    expect(styleOf(segs, 0)).toBe("success");
  });

  it("renderResult falls back to id when question text is missing", () => {
    const segs = reg.renderResult(
      "ask",
      {
        questions: [{ id: "targets" }],
        answers: { targets: "ios" },
        allIgnored: false,
      },
      false,
    );
    expect(textOf(segs)).toBe("✓ targets: ios");
  });
});

describe("bash renderer", () => {
  const reg = new MobileRendererRegistry();

  it("renderCall shows first line of command", () => {
    const segs = reg.renderCall("bash", { command: "npm test\necho done" });
    expect(textOf(segs)).toBe("$ npm test");
    expect(styleOf(segs, 0)).toBe("bold");
    expect(styleOf(segs, 1)).toBe("accent");
  });

  it("renderCall keeps enough command text for wide tablet rows", () => {
    const command =
      "cd /Users/testuser/workspace/oppi && bun scripts/duplication-scan.ts && git diff -- clients/apple/Oppi/Features/Chat";
    const segs = reg.renderCall("bash", { command });
    expect(textOf(segs)).toBe(`$ ${command}`);
  });

  it("renderCall caps very long commands", () => {
    const command = "x".repeat(240);
    const segs = reg.renderCall("bash", { command });
    expect(textOf(segs)).toBe(`$ ${"x".repeat(199)}…`);
  });

  it("renderCall handles missing command", () => {
    const segs = reg.renderCall("bash", {});
    expect(textOf(segs)).toBe("$ ");
  });

  it("renderResult shows exit code on error", () => {
    const segs = reg.renderResult("bash", { exitCode: 127 }, true);
    expect(textOf(segs)).toBe("exit 127");
    expect(styleOf(segs, 0)).toBe("error");
  });

  it("renderResult empty on success", () => {
    const segs = reg.renderResult("bash", { exitCode: 0 }, false);
    expect(segs).toBeUndefined(); // empty segments → undefined (no badge needed)
  });

  it("renderResult reads the exit code from the status line Pi ends a failed run with", () => {
    expect(textOf(reg.renderResult("bash", undefined, true, "boom\n\nCommand exited with code 3"))).toBe(
      "exit 3",
    );
    // The phrase inside the output, not as the closing status line, is not the run's code.
    expect(
      textOf(reg.renderResult("bash", undefined, true, "Command exited with code 3\nthen it timed out")),
    ).toBe("exit ?");
  });

  it("renderResult shows non-zero exit code even without isError", () => {
    const segs = reg.renderResult("bash", { exitCode: 1 }, false);
    expect(textOf(segs)).toBe("exit 1");
    expect(styleOf(segs, 0)).toBe("error");
  });
});

describe("read renderer", () => {
  const reg = new MobileRendererRegistry();

  it("renderCall shows path", () => {
    const segs = reg.renderCall("read", { path: "src/main.ts" });
    expect(textOf(segs)).toBe("read src/main.ts");
  });

  it("renderCall shows offset:limit range", () => {
    const segs = reg.renderCall("read", { path: "foo.ts", offset: 10, limit: 20 });
    expect(textOf(segs)).toContain(":10-29");
  });

  it("renderCall shortens home paths", () => {
    const home = process.env.HOME || "";
    const segs = reg.renderCall("read", { path: `${home}/workspace/foo.ts` });
    expect(textOf(segs)).toContain("~/workspace/foo.ts");
  });

  it("renderResult shows truncation", () => {
    const segs = reg.renderResult(
      "read",
      { truncation: { truncated: true, outputLines: 50, totalLines: 200 } },
      false,
    );
    expect(textOf(segs)).toBe("50/200 lines");
    expect(styleOf(segs, 0)).toBe("warning");
  });

  it("renderResult empty when not truncated", () => {
    const segs = reg.renderResult("read", {}, false);
    expect(segs).toBeUndefined(); // empty segments → undefined (no badge needed)
  });
});

describe("edit renderer", () => {
  const reg = new MobileRendererRegistry();

  it("renderCall shows path", () => {
    const segs = reg.renderCall("edit", { path: "src/main.ts" });
    expect(textOf(segs)).toBe("edit src/main.ts");
  });

  it("renderResult shows applied with line number", () => {
    const segs = reg.renderResult("edit", { firstChangedLine: 42 }, false);
    expect(textOf(segs)).toBe("applied :42");
    expect(styleOf(segs, 0)).toBe("success");
  });

  it("renderResult error returns empty (icon is sufficient)", () => {
    const segs = reg.renderResult("edit", null, true);
    expect(segs).toBeUndefined();
  });
});

describe("write renderer", () => {
  const reg = new MobileRendererRegistry();

  it("renderCall shows path", () => {
    const segs = reg.renderCall("write", { path: "new-file.ts" });
    expect(textOf(segs)).toBe("write new-file.ts");
  });

  it("renderResult success", () => {
    const segs = reg.renderResult("write", {}, false);
    expect(textOf(segs)).toBe("✓");
    expect(styleOf(segs, 0)).toBe("success");
  });
});

describe("grep renderer", () => {
  const reg = new MobileRendererRegistry();

  it("renderCall shows pattern and path", () => {
    const segs = reg.renderCall("grep", { pattern: "TODO", path: "src/" });
    expect(textOf(segs)).toContain("/TODO/");
    expect(textOf(segs)).toContain("src/");
  });

  it("renderCall includes glob", () => {
    const segs = reg.renderCall("grep", { pattern: "x", path: ".", glob: "*.ts" });
    expect(textOf(segs)).toContain("(*.ts)");
  });

  it("renderResult shows truncation warning", () => {
    const segs = reg.renderResult("grep", { matchLimitReached: 100 }, false);
    expect(textOf(segs)).toContain("100 match limit");
  });
});

describe("find renderer", () => {
  const reg = new MobileRendererRegistry();

  it("renderCall shows pattern and path", () => {
    const segs = reg.renderCall("find", { pattern: "*.ts", path: "src/" });
    expect(textOf(segs)).toContain("*.ts");
    expect(textOf(segs)).toContain("src/");
  });
});

describe("ls renderer", () => {
  const reg = new MobileRendererRegistry();

  it("renderCall defaults to .", () => {
    const segs = reg.renderCall("ls", {});
    expect(textOf(segs)).toBe("ls .");
  });

  it("renderResult shows entry limit", () => {
    const segs = reg.renderResult("ls", { entryLimitReached: 500 }, false);
    expect(textOf(segs)).toContain("500 entry limit");
  });
});

describe("todo renderer", () => {
  const reg = new MobileRendererRegistry();

  it("renderCall shows action and title", () => {
    const segs = reg.renderCall("todo", { action: "create", title: "Fix the bug" });
    expect(textOf(segs)).toContain("todo ");
    expect(textOf(segs)).toContain("create");
    expect(textOf(segs)).toContain("Fix the bug");
  });

  it("renderCall shows action and id", () => {
    const segs = reg.renderCall("todo", { action: "get", id: "TODO-abc123" });
    expect(textOf(segs)).toContain("TODO-abc123");
  });

  it("renderResult list shows count", () => {
    const segs = reg.renderResult("todo", { action: "list", todos: [{}, {}, {}] }, false);
    expect(textOf(segs)).toBe("3 todo(s)");
  });

  it("renderResult error returns empty (icon is sufficient)", () => {
    const segs = reg.renderResult("todo", { error: "not found" }, true);
    expect(segs).toBeUndefined();
  });
});
