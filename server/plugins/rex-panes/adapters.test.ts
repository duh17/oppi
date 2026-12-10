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
  stableRuntimePath,
} from "./adapters.ts";

const SAMPLE_STATUSLINE = JSON.parse(
  readFileSync(join(import.meta.dir, "testdata/agy-statusline.json"), "utf8"),
) as Record<string, unknown>;

describe("adapters", () => {
  test("agy with --dangerously-skip-permissions gets statusLine and trustedWorkspaces", () => {
    const adapter = adapterFor([
      "agy",
      "--model",
      "gemini-4-neon-high",
      "--dangerously-skip-permissions",
    ]);
    expect(adapter?.id).toBe("agy");
    expect(adapter?.hasLaunchPrompt).toBe(true);

    const res = adapter!.adapt({
      command: ["agy", "--model", "gemini-4-neon-high", "--dangerously-skip-permissions"],
      cwd: "/tmp/wt",
      dir: "/tmp/oppi-rex-test",
      runtime: "/opt/bin/bun",
      scriptPath: "/srv/agy-statusline.mjs",
    });

    expect(res.sidecarPath).toBe("/tmp/oppi-rex-test/sidecar.json");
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
    expect(res.changes.some((line) => line.includes("trustedWorkspaces"))).toBe(true);
    expect(res.changes.some((line) => line.includes("statusLine"))).toBe(true);
  });

  test("agy without --dangerously-skip-permissions gets statusLine only (no trustedWorkspaces)", () => {
    const adapter = adapterFor(["/Users/me/.local/bin/agy", "--model", "gemini-4-neon-high"]);
    expect(adapter?.id).toBe("agy");

    const res = adapter!.adapt({
      command: ["/Users/me/.local/bin/agy", "--model", "gemini-4-neon-high"],
      cwd: "/tmp/wt",
      dir: "/tmp/oppi-rex-test",
    });

    const settingsIndex = res.argv.indexOf("--settings");
    const parsed = JSON.parse(res.argv[settingsIndex + 1]!) as Record<string, unknown>;
    expect(parsed.trustedWorkspaces).toBeUndefined();
    expect(parsed.statusLine).toMatchObject({ type: "command", stack_with_default: true });
    expect(res.changes.some((line) => line.includes("trustedWorkspaces"))).toBe(false);
  });

  test("shell-wrapped command has no adapter, and existing --settings is left alone", () => {
    expect(
      adapterFor(["bash", "-lc", "cd ~/repo && agy --dangerously-skip-permissions"]),
    ).toBeUndefined();
    expect(adapterFor(["claude"])).toBeUndefined();
    expect(adapterFor([])).toBeUndefined();

    const adapter = adapterFor(["agy", "--settings", '{"foo":1}'])!;
    const res = adapter.adapt({
      command: ["agy", "--settings", '{"foo":1}'],
      cwd: "/tmp/wt",
      dir: "/tmp/oppi-rex-test",
    });
    expect(res.argv).toEqual(["agy", "--settings", '{"foo":1}']);
    expect(res.sidecarPath).toBeUndefined();
    expect(res.changes.some((line) => line.includes("--settings"))).toBe(true);
  });

  test("brief appends -i launch prompt", () => {
    const adapter = adapterFor(["agy", "--dangerously-skip-permissions"])!;
    const res = adapter.adapt({
      command: ["agy", "--dangerously-skip-permissions"],
      cwd: "/tmp/wt",
      dir: "/tmp/oppi-rex-test",
      briefPath: "/tmp/oppi-rex-test/brief.md",
    });
    expect(res.argv.slice(-2)).toEqual(["-i", "Read /tmp/oppi-rex-test/brief.md and do it."]);
    expect(res.changes.some((line) => line.includes("brief.md"))).toBe(true);
  });

  test("resumeCommand builds shell-quoted cd + resume argv only for resumable harnesses with valid UUID", () => {
    const id = "e69d9e29-4c83-4d96-8595-3ef65875a955";
    expect(resumeCommand(["agy", "--dangerously-skip-permissions"], id)).toBe(`agy -r ${id}`);
    expect(resumeCommand(["agy", "--dangerously-skip-permissions"], id, "/tmp/wt")).toBe(
      `cd /tmp/wt && agy -r ${id}`,
    );
    expect(resumeCommand(["agy"], id, "/Users/me/my repo")).toBe(
      `cd '/Users/me/my repo' && agy -r ${id}`,
    );
    expect(resumeCommand(["/Users/me/my tools/agy"], id, "/Users/me/it's here")).toBe(
      `cd '/Users/me/it'\\''s here' && '/Users/me/my tools/agy' -r ${id}`,
    );
    expect(resumeCommand(["agy"], undefined, "/tmp/wt")).toBeUndefined();
    expect(resumeCommand(["agy"], "../bad", "/tmp/wt")).toBeUndefined();
    expect(resumeCommand(["claude"], id, "/tmp/wt")).toBeUndefined();
    expect(resumeCommand(["bash", "-lc", "agy"], id, "/tmp/wt")).toBeUndefined();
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
