import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  symlinkSync,
  utimesSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";

import {
  AGY_STATUSLINE_SCRIPT,
  adapterFor,
  readSidecar,
  resumeCommand,
  sessionCommand,
  stableRuntimePath,
} from "./adapters.ts";
import { piTranscriptPath } from "./transcript.ts";

const SAMPLE_STATUSLINE = JSON.parse(
  readFileSync(join(import.meta.dir, "testdata/agy-statusline.json"), "utf8"),
) as Record<string, unknown>;

describe("adapters", () => {
  const fixedId = "e69d9e29-4c83-4d96-8595-3ef65875a955";

  test("registry covers agy, claude, and pi only; skips codex, cursor-agent, opencode, and shell wrappers", () => {
    expect(adapterFor(["agy"])?.provider).toBe("Google");
    expect(adapterFor(["/Users/me/.local/bin/agy"])?.id).toBe("agy");
    expect(adapterFor(["claude"])?.provider).toBe("Anthropic");
    expect(adapterFor(["/opt/homebrew/bin/claude"])?.id).toBe("claude");
    expect(adapterFor(["pi"])?.provider).toBe("the model pi runs");
    expect(adapterFor(["/opt/homebrew/bin/pi"])?.id).toBe("pi");

    expect(adapterFor(["codex"])).toBeUndefined();
    expect(adapterFor(["cursor-agent"])).toBeUndefined();
    expect(adapterFor(["opencode"])).toBeUndefined();
    expect(
      adapterFor(["bash", "-lc", "cd ~/repo && agy --dangerously-skip-permissions"]),
    ).toBeUndefined();
    expect(adapterFor(["bash", "-lc", "claude"])).toBeUndefined();
    expect(adapterFor([])).toBeUndefined();
  });

  test("agy: model, unattended (trust follows), existing flags kept, brief -i, and resume keeps flags", () => {
    const adapter = adapterFor(["agy"])!;
    expect(adapter.id).toBe("agy");
    expect(adapter.provider).toBe("Google");

    // 1. Fresh agy with model + unattended + brief: adds --model, --dangerously-skip-permissions,
    //    --settings (statusLine + trustedWorkspaces), and -i brief prompt.
    const res = adapter.adapt({
      argv: ["agy"],
      cwd: "/tmp/wt",
      dir: "/tmp/oppi-rex-test",
      model: "gemini-4-neon-high",
      unattended: true,
      briefPath: "/tmp/oppi-rex-test/brief.md",
      runtime: "/opt/bin/bun",
      scriptPath: "/srv/agy-statusline.mjs",
    });

    expect(res.sidecarPath).toBe("/tmp/oppi-rex-test/sidecar.json");
    expect(res.conversationId).toBeUndefined();
    expect(res.argv).toContain("--model");
    expect(res.argv[res.argv.indexOf("--model") + 1]).toBe("gemini-4-neon-high");
    expect(res.argv).toContain("--dangerously-skip-permissions");
    const settingsIndex = res.argv.indexOf("--settings");
    expect(settingsIndex).toBeGreaterThan(0);
    const parsed = JSON.parse(res.argv[settingsIndex + 1]!) as {
      statusLine: { type: string; command: string; stack_with_default: boolean };
      trustedWorkspaces?: string[];
    };
    expect(parsed).toEqual({
      statusLine: {
        type: "command",
        command: '"/opt/bin/bun" "/srv/agy-statusline.mjs" "/tmp/oppi-rex-test/sidecar.json"',
        stack_with_default: true,
      },
      trustedWorkspaces: ["/tmp/wt"],
    });
    expect(res.argv.slice(-2)).toEqual(["-i", "Read /tmp/oppi-rex-test/brief.md and do it."]);
    expect(res.changes.some((line) => line.includes("--model gemini-4-neon-high"))).toBe(true);
    expect(res.changes.some((line) => line.includes("--dangerously-skip-permissions"))).toBe(true);
    expect(res.changes.some((line) => line.includes("trustedWorkspaces"))).toBe(true);
    expect(res.changes.some((line) => line.includes("statusLine"))).toBe(true);
    expect(res.changes.some((line) => line.includes("brief.md"))).toBe(true);

    // sessionCommand keeps model & unattended without --settings or -i brief.
    expect(res.sessionFlags).toEqual([
      "--model",
      "gemini-4-neon-high",
      "--dangerously-skip-permissions",
    ]);
    expect(sessionCommand(["agy"], res.sessionFlags)).toEqual([
      "agy",
      "--model",
      "gemini-4-neon-high",
      "--dangerously-skip-permissions",
    ]);

    // resume keeps model, effort, and unattended flags while dropping --settings and -i.
    expect(adapter.resume(fixedId, res.argv)).toEqual([
      "-r",
      fixedId,
      "--model",
      "gemini-4-neon-high",
      "--dangerously-skip-permissions",
    ]);
    expect(
      adapter.resume(fixedId, [
        "agy",
        "--model=gemini-4-pro",
        "--effort",
        "high",
        "--dangerously-skip-permissions",
      ]),
    ).toEqual([
      "-r",
      fixedId,
      "--model=gemini-4-pro",
      "--effort",
      "high",
      "--dangerously-skip-permissions",
    ]);

    // 2. Without unattended (and without --dangerously-skip-permissions): statusLine only, no trust.
    const safe = adapter.adapt({
      argv: ["/Users/me/.local/bin/agy", "--model", "gemini-4-neon-high"],
      cwd: "/tmp/wt",
      dir: "/tmp/oppi-rex-test",
    });
    const safeSettings = JSON.parse(safe.argv[safe.argv.indexOf("--settings") + 1]!) as Record<
      string,
      unknown
    >;
    expect(safeSettings.trustedWorkspaces).toBeUndefined();
    expect(safeSettings.statusLine).toMatchObject({ type: "command", stack_with_default: true });
    expect(safe.argv).not.toContain("--dangerously-skip-permissions");
    expect(safe.changes.some((line) => line.includes("trustedWorkspaces"))).toBe(false);

    // 3. Lead's existing --model, --dangerously-skip-permissions, and --settings are never duplicated.
    const kept = adapter.adapt({
      argv: [
        "agy",
        "--model",
        "lead-model",
        "--dangerously-skip-permissions",
        "--settings",
        '{"foo":1}',
      ],
      cwd: "/tmp/wt",
      dir: "/tmp/oppi-rex-test",
      model: "other-model",
      unattended: true,
    });
    expect(kept.argv).toEqual([
      "agy",
      "--model",
      "lead-model",
      "--dangerously-skip-permissions",
      "--settings",
      '{"foo":1}',
    ]);
    expect(kept.sidecarPath).toBeUndefined();
    expect(kept.changes).toEqual([
      "Kept existing --model unchanged.",
      "Kept existing --dangerously-skip-permissions unchanged.",
      "Kept existing --settings unchanged (did not add statusLine sidecar or trustedWorkspaces).",
    ]);
  });

  test("claude: preset --session-id, exceptions, model, unattended, positional brief, and resume", () => {
    const adapter = adapterFor(["claude"])!;
    expect(adapter.id).toBe("claude");
    expect(adapter.provider).toBe("Anthropic");

    // 1. Fresh claude with model, unattended, brief.
    const res = adapter.adapt({
      argv: ["claude", "--effort", "high"],
      cwd: "/tmp/wt",
      dir: "/tmp/oppi-rex-test",
      model: "opus",
      unattended: true,
      briefPath: "/tmp/oppi-rex-test/brief.md",
      sessionId: fixedId,
    });
    expect(res.conversationId).toBe(fixedId);
    expect(res.sidecarPath).toBeUndefined();
    expect(res.argv).toEqual([
      "claude",
      "--effort",
      "high",
      "--session-id",
      fixedId,
      "--model",
      "opus",
      "--dangerously-skip-permissions",
      "--",
      "Read /tmp/oppi-rex-test/brief.md and do it.",
    ]);
    expect(res.changes).toEqual([
      `Added --session-id ${fixedId}.`,
      "Added --model opus.",
      "Added --dangerously-skip-permissions (unattended mode).",
      'Added positional launch prompt ("Read /tmp/oppi-rex-test/brief.md and do it.").',
    ]);
    expect(res.sessionFlags).toEqual(["--model", "opus", "--dangerously-skip-permissions"]);
    expect(sessionCommand(["claude", "--effort", "high"], res.sessionFlags)).toEqual([
      "claude",
      "--effort",
      "high",
      "--model",
      "opus",
      "--dangerously-skip-permissions",
    ]);
    expect(adapter.resume(fixedId, res.argv)).toEqual([
      "--resume",
      fixedId,
      "--effort",
      "high",
      "--model",
      "opus",
      "--dangerously-skip-permissions",
    ]);

    // Trailing optional-value `-r` or variadic `--add-dir` cannot swallow the positional brief,
    // and an existing `--` is never duplicated.
    const trailingR = adapter.adapt({
      argv: ["claude", "-r"],
      cwd: "/tmp/wt",
      dir: "/tmp/oppi-rex-test",
      briefPath: "/tmp/oppi-rex-test/brief.md",
      sessionId: fixedId,
    });
    expect(trailingR.argv).toEqual([
      "claude",
      "-r",
      "--",
      "Read /tmp/oppi-rex-test/brief.md and do it.",
    ]);
    const trailingAddDir = adapter.adapt({
      argv: ["claude", "--add-dir", "/extra"],
      cwd: "/tmp/wt",
      dir: "/tmp/oppi-rex-test",
      briefPath: "/tmp/oppi-rex-test/brief.md",
      sessionId: fixedId,
    });
    expect(trailingAddDir.argv).toEqual([
      "claude",
      "--add-dir",
      "/extra",
      "--session-id",
      fixedId,
      "--",
      "Read /tmp/oppi-rex-test/brief.md and do it.",
    ]);
    const existingDashDash = adapter.adapt({
      argv: ["claude", "--", "existing"],
      cwd: "/tmp/wt",
      dir: "/tmp/oppi-rex-test",
      briefPath: "/tmp/oppi-rex-test/brief.md",
      sessionId: fixedId,
    });
    expect(existingDashDash.argv).toEqual([
      "claude",
      "--session-id",
      fixedId,
      "--",
      "existing",
      "Read /tmp/oppi-rex-test/brief.md and do it.",
    ]);

    // 2. Without unattended: never adds --dangerously-skip-permissions.
    const safe = adapter.adapt({
      argv: ["claude"],
      cwd: "/tmp/wt",
      dir: "/tmp/oppi-rex-test",
      sessionId: fixedId,
    });
    expect(safe.argv).toEqual(["claude", "--session-id", fixedId]);
    expect(safe.argv).not.toContain("--dangerously-skip-permissions");

    // 3. Lead's own --session-id, --model, --dangerously-skip-permissions are kept unchanged.
    const leadId = "11111111-2222-4333-8444-555555555555";
    const kept = adapter.adapt({
      argv: ["claude", "--session-id", leadId, "--model=sonnet", "--dangerously-skip-permissions"],
      cwd: "/tmp/wt",
      dir: "/tmp/oppi-rex-test",
      model: "opus",
      unattended: true,
      sessionId: fixedId,
    });
    expect(kept.conversationId).toBe(leadId);
    expect(kept.argv).toEqual([
      "claude",
      "--session-id",
      leadId,
      "--model=sonnet",
      "--dangerously-skip-permissions",
    ]);
    expect(kept.changes).toEqual([
      "Kept existing --session-id unchanged.",
      "Kept existing --model unchanged.",
      "Kept existing --dangerously-skip-permissions unchanged.",
    ]);

    // 4. Resume/continue exceptions: never presets --session-id; records valid UUID from --resume/-r.
    for (const [flags, expectedId] of [
      [["--resume", leadId], leadId],
      [[`--resume=${leadId}`], leadId],
      [["-r", leadId], leadId],
      [["--resume", "not-a-uuid"], undefined],
      [["-r"], undefined],
      [["--continue"], undefined],
      [["-c"], undefined],
    ] as const) {
      const skipped = adapter.adapt({
        argv: ["claude", ...flags],
        cwd: "/tmp/wt",
        dir: "/tmp/oppi-rex-test",
        sessionId: fixedId,
      });
      expect(skipped.conversationId).toBe(expectedId);
      expect(skipped.argv).toEqual(["claude", ...flags]);
      expect(skipped.changes.some((line) => line.includes("did not preset --session-id"))).toBe(
        true,
      );
    }
  });

  test("pi: preset --session path, exceptions, model, unattended (--approve), positional brief, and resume", () => {
    const adapter = adapterFor(["pi"])!;
    expect(adapter.id).toBe("pi");
    expect(adapter.provider).toBe("the model pi runs");
    const expectedSessionFile = piTranscriptPath(fixedId, "/tmp/wt")!;
    expect(expectedSessionFile.endsWith(`/${fixedId}.jsonl`)).toBe(true);

    // 1. Fresh pi with model, unattended, brief.
    const res = adapter.adapt({
      argv: ["pi", "--thinking", "high"],
      cwd: "/tmp/wt",
      dir: "/tmp/oppi-rex-test",
      model: "anthropic/claude-opus-5-5:high",
      unattended: true,
      briefPath: "/tmp/oppi-rex-test/brief.md",
      sessionId: fixedId,
    });
    expect(res.conversationId).toBe(fixedId);
    expect(res.sidecarPath).toBeUndefined();
    expect(res.argv).toEqual([
      "pi",
      "--thinking",
      "high",
      "--session",
      expectedSessionFile,
      "--model",
      "anthropic/claude-opus-5-5:high",
      "--approve",
      "--",
      "Read /tmp/oppi-rex-test/brief.md and do it.",
    ]);
    expect(res.changes).toEqual([
      `Added --session ${expectedSessionFile}.`,
      "Added --model anthropic/claude-opus-5-5:high.",
      "Added --approve (trusts project-local files for this run).",
      'Added positional launch prompt ("Read /tmp/oppi-rex-test/brief.md and do it.").',
    ]);
    expect(res.sessionFlags).toEqual(["--model", "anthropic/claude-opus-5-5:high", "--approve"]);
    expect(sessionCommand(["pi", "--thinking", "high"], res.sessionFlags)).toEqual([
      "pi",
      "--thinking",
      "high",
      "--model",
      "anthropic/claude-opus-5-5:high",
      "--approve",
    ]);
    expect(adapter.resume(fixedId, res.argv, "/tmp/wt")).toEqual([
      "--session",
      expectedSessionFile,
      "--thinking",
      "high",
      "--model",
      "anthropic/claude-opus-5-5:high",
      "--approve",
    ]);

    // Trailing option or existing `--` handles positional brief cleanly without duplicating `--`.
    const piWithDashDash = adapter.adapt({
      argv: ["pi", "--", "@notes.md"],
      cwd: "/tmp/wt",
      dir: "/tmp/oppi-rex-test",
      briefPath: "/tmp/oppi-rex-test/brief.md",
      sessionId: fixedId,
    });
    expect(piWithDashDash.argv).toEqual([
      "pi",
      "--session",
      expectedSessionFile,
      "--",
      "@notes.md",
      "Read /tmp/oppi-rex-test/brief.md and do it.",
    ]);

    // 2. Without unattended: never adds --approve.
    const safe = adapter.adapt({
      argv: ["pi"],
      cwd: "/tmp/wt",
      dir: "/tmp/oppi-rex-test",
      sessionId: fixedId,
    });
    expect(safe.argv).toEqual(["pi", "--session", expectedSessionFile]);
    expect(safe.argv).not.toContain("--approve");

    // 3. Lead's --approve/-a/--no-approve/-na and --model are respected; options insert before `--`.
    const noApprove = adapter.adapt({
      argv: ["pi", "--no-approve", "--model", "sonnet", "--", "- literal"],
      cwd: "/tmp/wt",
      dir: "/tmp/oppi-rex-test",
      model: "opus",
      unattended: true,
      sessionId: fixedId,
    });
    expect(noApprove.argv).toEqual([
      "pi",
      "--no-approve",
      "--model",
      "sonnet",
      "--session",
      expectedSessionFile,
      "--",
      "- literal",
    ]);
    expect(noApprove.changes).toEqual([
      `Added --session ${expectedSessionFile}.`,
      "Kept existing --model unchanged.",
      "Kept existing --no-approve unchanged (did not add --approve).",
    ]);

    const shortApprove = adapter.adapt({
      argv: ["pi", "-a"],
      cwd: "/tmp/wt",
      dir: "/tmp/oppi-rex-test",
      unattended: true,
      sessionId: fixedId,
    });
    expect(shortApprove.argv).toEqual(["pi", "-a", "--session", expectedSessionFile]);
    expect(shortApprove.changes).toContain("Kept existing -a unchanged.");

    // 4. Pi resume/session exceptions: never presets --session.
    const leadId = "22222222-3333-4444-8555-666666666666";
    const ownId = adapter.adapt({
      argv: ["pi", "--session-id", leadId],
      cwd: "/tmp/wt",
      dir: "/tmp/oppi-rex-test",
      sessionId: fixedId,
    });
    expect(ownId.conversationId).toBe(leadId);
    expect(ownId.argv).toEqual(["pi", "--session-id", leadId]);
    expect(ownId.changes).toContain(
      "Kept existing --session-id unchanged (did not preset --session).",
    );

    for (const [flags, expectedId, expectedChange] of [
      [["--session", leadId], leadId, "Kept existing --session unchanged."],
      [[`--session=${leadId}`], leadId, "Kept existing --session unchanged."],
      [["--session", "/tmp/session.jsonl"], undefined, "Kept existing --session unchanged."],
      [["--resume"], undefined, "did not preset --session"],
      [["-r"], undefined, "did not preset --session"],
      [["--continue"], undefined, "did not preset --session"],
      [["-c"], undefined, "did not preset --session"],
      [["--fork", leadId], undefined, "did not preset --session"],
      [["--no-session"], undefined, "did not preset --session"],
    ] as const) {
      const skipped = adapter.adapt({
        argv: ["pi", ...flags],
        cwd: "/tmp/wt",
        dir: "/tmp/oppi-rex-test",
        sessionId: fixedId,
      });
      expect(skipped.conversationId).toBe(expectedId);
      expect(skipped.argv).toEqual(["pi", ...flags]);
      expect(skipped.changes.some((line) => line.includes(expectedChange))).toBe(true);
    }

    // 5. Lead-supplied pi UUIDs resume by id (--session <id>), while preset sessions resume by path.
    expect(adapter.resume(leadId, ["pi", "--session-id", leadId], "/tmp/wt")).toEqual([
      "--session",
      leadId,
    ]);
    expect(adapter.resume(leadId, ["pi", "--session", leadId], "/tmp/wt")).toEqual([
      "--session",
      leadId,
    ]);
    expect(
      adapter.resume(leadId, ["pi", `--session-id=${leadId}`, "--approve"], "/tmp/wt"),
    ).toEqual(["--session", leadId, "--approve"]);
    expect(
      adapter.resume(leadId, ["pi", `--session=${leadId}`, "--model", "opus"], "/tmp/wt"),
    ).toEqual(["--session", leadId, "--model", "opus"]);
    expect(adapter.resume(fixedId, ["pi"], "/tmp/wt")).toEqual(["--session", expectedSessionFile]);
    expect(resumeCommand(["pi", "--session-id", leadId, "--approve"], leadId, "/tmp/wt")).toBe(
      `cd /tmp/wt && pi --session ${leadId} --approve`,
    );
  });

  test("resumeCommand builds shell-quoted cd + resume argv with kept flags for agy, claude, and pi", () => {
    expect(resumeCommand(["agy", "--dangerously-skip-permissions"], fixedId)).toBe(
      `agy -r ${fixedId} --dangerously-skip-permissions`,
    );
    expect(
      resumeCommand(
        ["agy", "--model", "gemini-4-neon-high", "--dangerously-skip-permissions"],
        fixedId,
        "/tmp/wt",
      ),
    ).toBe(
      `cd /tmp/wt && agy -r ${fixedId} --model gemini-4-neon-high --dangerously-skip-permissions`,
    );
    expect(resumeCommand(["agy"], fixedId, "/Users/me/my repo")).toBe(
      `cd '/Users/me/my repo' && agy -r ${fixedId}`,
    );
    expect(resumeCommand(["/Users/me/my tools/agy"], fixedId, "/Users/me/it's here")).toBe(
      `cd '/Users/me/it'\\''s here' && '/Users/me/my tools/agy' -r ${fixedId}`,
    );
    expect(
      resumeCommand(
        ["claude", "--model", "opus", "--dangerously-skip-permissions"],
        fixedId,
        "/tmp/wt",
      ),
    ).toBe(`cd /tmp/wt && claude --resume ${fixedId} --model opus --dangerously-skip-permissions`);
    const expectedPiPath = piTranscriptPath(fixedId, "/tmp/wt")!;
    expect(
      resumeCommand(
        ["pi", "--model", "anthropic/claude-opus-5-5:high", "--approve"],
        fixedId,
        "/tmp/wt",
      ),
    ).toBe(
      `cd /tmp/wt && pi --session ${expectedPiPath} --model anthropic/claude-opus-5-5:high --approve`,
    );

    expect(resumeCommand(["agy"], undefined, "/tmp/wt")).toBeUndefined();
    expect(resumeCommand(["agy"], "../bad", "/tmp/wt")).toBeUndefined();
    expect(resumeCommand(["codex"], fixedId, "/tmp/wt")).toBeUndefined();
    expect(resumeCommand(["bash", "-lc", "agy"], fixedId, "/tmp/wt")).toBeUndefined();
  });

  test("stableRuntimePath prefers PATH symlink over versioned Cellar execPath and falls back when absent", () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-rex-runtime-"));
    try {
      const cellarDir = join(root, "Cellar", "bun", "1.4.4", "bin");
      const brewBin = join(root, "bin");
      mkdirSync(cellarDir, { recursive: true });
      mkdirSync(brewBin, { recursive: true });
      const cellarBun = join(cellarDir, "bun");
      const stableBun = join(brewBin, "bun");
      writeFileSync(cellarBun, "#!/bin/sh\n");
      chmodSync(cellarBun, 0o755);
      symlinkSync(cellarBun, stableBun);

      // Resolves to the stable symlink on PATH rather than the versioned Cellar path.
      expect(stableRuntimePath(cellarBun, `${brewBin}${delimiter}/usr/bin`)).toBe(stableBun);
      // Falls back to execPath when the executable is not on PATH.
      expect(stableRuntimePath(cellarBun, "/nonexistent-dir")).toBe(cellarBun);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });
});

describe("agy-statusline.mjs sidecar", () => {
  let dir: string;

  beforeEach(() => {
    dir = mkdtempSync(join(tmpdir(), "oppi-rex-sidecar-"));
    chmodSync(dir, 0o700);
  });

  afterEach(() => {
    rmSync(dir, { recursive: true, force: true });
  });

  function runSidecar(
    input: unknown,
    target: string,
    runtime = process.execPath,
  ): ReturnType<typeof spawnSync> {
    return spawnSync(runtime, [AGY_STATUSLINE_SCRIPT, target], {
      input: typeof input === "string" ? input : JSON.stringify(input),
      encoding: "utf8",
    });
  }

  test("writes only allow-listed keys with mode 0600, strips email/plan/quota/cwd, prints nothing", () => {
    const target = join(dir, "sidecar.json");
    const payload = {
      ...SAMPLE_STATUSLINE,
      email: "private@example.com",
      account: { email: "private@example.com", plan: "ultra" },
      plan: "ultra",
    };
    const res = runSidecar(payload, target);
    expect(res.status).toBe(0);
    expect(res.stdout).toBe("");
    expect(res.stderr).toBe("");

    const raw = readFileSync(target, "utf8");
    expect(raw).not.toContain("private@example.com");
    expect(raw).not.toContain("ultra");
    expect(raw).not.toContain("quota");
    expect(raw).not.toContain("workspace/scratch");
    expect(raw).not.toContain("transcript_path");

    const written = JSON.parse(raw) as Record<string, unknown>;
    expect(Object.keys(written).sort()).toEqual(["contextUsedPercent", "conversationId", "model"]);
    expect(written.conversationId).toBe("e69d9e29-4c83-4d96-8595-3ef65875a955");
    expect(written.model).toBe("Gemini 4 Neon (High)");
    expect(written.contextUsedPercent).toBeCloseTo(1.7124, 3);
    expect(statSync(target).mode & 0o777).toBe(0o600);

    expect(readSidecar(target)).toEqual({
      conversationId: "e69d9e29-4c83-4d96-8595-3ef65875a955",
      model: "Gemini 4 Neon (High)",
      contextUsedPercent: written.contextUsedPercent as number,
    });
  });

  test("ignores invalid conversation_id (../x) and ignores a second distinct conversation id", () => {
    const target = join(dir, "sidecar.json");
    expect(runSidecar({ ...SAMPLE_STATUSLINE, conversation_id: "../x" }, target).status).toBe(0);
    expect(existsSync(target)).toBe(false);

    // First valid UUID is written.
    expect(runSidecar(SAMPLE_STATUSLINE, target).status).toBe(0);
    expect(readSidecar(target)?.conversationId).toBe("e69d9e29-4c83-4d96-8595-3ef65875a955");

    // Second valid UUID is ignored (first id wins).
    const second = {
      ...SAMPLE_STATUSLINE,
      conversation_id: "11111111-2222-3333-4444-555555555555",
      model: { display_name: "Other Model" },
    };
    expect(runSidecar(second, target).status).toBe(0);
    expect(readSidecar(target)).toMatchObject({
      conversationId: "e69d9e29-4c83-4d96-8595-3ef65875a955",
      model: "Gemini 4 Neon (High)",
    });

    // readSidecar also rejects a manually tampered non-UUID file.
    const bad = join(dir, "bad.json");
    writeFileSync(bad, JSON.stringify({ conversationId: "../escape", model: "x" }));
    expect(readSidecar(bad)).toBeUndefined();
  });

  test("skips rewrite when id, model, and rounded contextUsedPercent match; rewrites when rounded % or model changes", () => {
    const target = join(dir, "sidecar.json");
    expect(runSidecar(SAMPLE_STATUSLINE, target).status).toBe(0);
    // SAMPLE_STATUSLINE has used_percentage ~1.7124 (rounds to 2).
    const past = new Date("2025-01-01T00:00:00Z");
    utimesSync(target, past, past);
    const beforeStat = statSync(target);

    // Refresh with same id, same model, and same rounded context % (2.2 -> rounds to 2): no write.
    const sameRounded = {
      ...SAMPLE_STATUSLINE,
      context_window: { used_percentage: 2.2 },
    };
    expect(runSidecar(sameRounded, target).status).toBe(0);
    const afterSame = statSync(target);
    expect(afterSame.mtimeMs).toBe(beforeStat.mtimeMs);
    expect(afterSame.ino).toBe(beforeStat.ino);

    // Refresh with a changed rounded context % (42): rewrites atomically with only the 3 fields.
    const changedPct = {
      ...SAMPLE_STATUSLINE,
      context_window: { used_percentage: 42 },
    };
    expect(runSidecar(changedPct, target).status).toBe(0);
    expect(readSidecar(target)).toEqual({
      conversationId: "e69d9e29-4c83-4d96-8595-3ef65875a955",
      model: "Gemini 4 Neon (High)",
      contextUsedPercent: 42,
    });
    expect(statSync(target).mode & 0o777).toBe(0o600);

    // Refresh with a new model: rewrites atomically.
    const switched = {
      ...SAMPLE_STATUSLINE,
      model: { display_name: "Gemini 4 Pro" },
      context_window: { used_percentage: 12 },
    };
    expect(runSidecar(switched, target).status).toBe(0);
    expect(readSidecar(target)).toEqual({
      conversationId: "e69d9e29-4c83-4d96-8595-3ef65875a955",
      model: "Gemini 4 Pro",
      contextUsedPercent: 12,
    });
  });

  test("exits silently when the target folder is missing or input is invalid", () => {
    const missing = join(dir, "gone", "sidecar.json");
    const res1 = runSidecar(SAMPLE_STATUSLINE, missing);
    expect(res1.status).toBe(0);
    expect(res1.stdout).toBe("");
    expect(res1.stderr).toBe("");

    const res2 = runSidecar("not json", join(dir, "sidecar.json"));
    expect(res2.status).toBe(0);
    expect(res2.stdout).toBe("");
    expect(res2.stderr).toBe("");
    expect(existsSync(join(dir, "sidecar.json"))).toBe(false);
  });

  test("runs cleanly under node as well as bun", () => {
    const target = join(dir, "sidecar-node.json");
    const res = runSidecar(SAMPLE_STATUSLINE, target, "node");
    if (res.error && (res.error as NodeJS.ErrnoException).code === "ENOENT") return;
    expect(res.status).toBe(0);
    expect(res.stdout).toBe("");
    expect(res.stderr).toBe("");
    expect(readSidecar(target)?.conversationId).toBe("e69d9e29-4c83-4d96-8595-3ef65875a955");
  });
});
