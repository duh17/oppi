import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { afterEach, describe, expect, it } from "vitest";

import { runCli } from "../src/cli/runner.js";
import { captureCliOutput } from "../src/cli/output.js";
import { cmdConfig } from "../src/cli/commands/config.js";
import { createCliConfigStorage } from "../src/cli/connection-config.js";
import { SERVER_FEATURE_DEFAULTS, serverFeatures } from "../src/server-features.js";

const dirs: string[] = [];

afterEach(() => {
  for (const dir of dirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
  process.exitCode = undefined;
});

function makeDataDir(): string {
  const dataDir = mkdtempSync(join(tmpdir(), "oppi-cli-config-"));
  dirs.push(dataDir);
  return dataDir;
}

describe("config command agent safety", () => {
  it("returns pure JSON on errors and does not set process.exitCode under capture", async () => {
    const dataDir = makeDataDir();
    const before = process.exitCode;
    const result = await runCli(["config", "get", "missing.key"], {
      dataDir,
      captureHuman: true,
      forceJson: true,
    });
    expect(result.ok).toBe(false);
    expect(result.exitCode).toBe(1);
    expect(process.exitCode).toBe(before);
    expect(() => JSON.parse(result.stdout)).not.toThrow();
    expect(result.stdout.trim().startsWith("{")).toBe(true);
    expect(result.stdout).not.toContain("✗");
    expect(result.humanOutput).toContain("unset");
  });

  it("redacts token on get/show while preserving non-secret values", async () => {
    const dataDir = makeDataDir();
    const storage = createCliConfigStorage(dataDir);
    storage.mutateConfig(() => ({
      ...storage.getConfig(),
      token: "owner-secret-token",
      runtimeEnv: {
        OPENAI_API_KEY: "sk-test",
        TTS_BASE_URL: "http://127.0.0.1:7937",
      },
    }));

    const getToken = await runCli(["config", "get", "token"], {
      dataDir,
      captureHuman: true,
      forceJson: true,
    });
    expect(getToken.json).toMatchObject({
      ok: true,
      data: { key: "token", value: "[REDACTED]" },
    });

    const show = await runCli(["config", "show"], {
      dataDir,
      captureHuman: true,
      forceJson: true,
    });
    expect(JSON.stringify(show.json)).toContain("[REDACTED]");
    expect(JSON.stringify(show.json)).not.toContain("owner-secret-token");
    expect(JSON.stringify(show.json)).toContain("http://127.0.0.1:7937");
  });

  it("redacts the stored pairing-code invite on get/show", async () => {
    const dataDir = makeDataDir();
    const storage = createCliConfigStorage(dataDir);
    storage.mutateConfig(() => ({
      pairingCode: {
        codeHash: "sha256:abc",
        pairingToken: "pt_secretpairingtoken",
        inviteToken: "eyJzaWduZWQtaW52aXRlLWVudmVsb3BlIjp0cnVlfQ",
        expiresAt: Date.now() + 60_000,
        usesLeft: 1,
        origin: { method: "code", ttlMs: 60_000 },
      },
    }));

    const show = await runCli(["config", "show"], { dataDir, captureHuman: true, forceJson: true });
    const shown = JSON.stringify(show.json);
    expect(shown).toContain('"inviteToken":"[REDACTED]"');
    expect(shown).not.toContain("eyJzaWduZWQtaW52aXRlLWVudmVsb3BlIjp0cnVlfQ");

    const get = await runCli(["config", "get", "pairingCode.inviteToken"], {
      dataDir,
      captureHuman: true,
      forceJson: true,
    });
    expect(JSON.stringify(get.json)).not.toContain("eyJzaWduZWQtaW52aXRlLWVudmVsb3BlIjp0cnVlfQ");
  });

  it("keeps captured failures off the process exitCode", async () => {
    const dataDir = makeDataDir();
    const storage = createCliConfigStorage(dataDir);
    process.exitCode = undefined;
    await captureCliOutput(
      async () => {
        cmdConfig(storage, "get", ["does.not.exist"], { json: "true" });
      },
      { includeHuman: true },
    );
    expect(process.exitCode).toBeUndefined();
  });

  it("captures human output on successful config actions", async () => {
    const dataDir = makeDataDir();
    const storage = createCliConfigStorage(dataDir);
    storage.mutateConfig(() => ({
      ...storage.getConfig(),
      runtimeEnv: { TTS_BASE_URL: "http://127.0.0.1:7937" },
    }));

    const get = await runCli(["config", "get", "runtimeEnv.TTS_BASE_URL"], {
      dataDir,
      captureHuman: true,
      forceJson: true,
    });
    expect(get.ok).toBe(true);
    expect(get.json).toMatchObject({
      ok: true,
      data: { key: "runtimeEnv.TTS_BASE_URL", value: "http://127.0.0.1:7937" },
    });
    expect(get.humanOutput).toContain("http://127.0.0.1:7937");

    const set = await runCli(
      ["config", "set", "runtimeEnv.TTS_BASE_URL", "http://127.0.0.1:7938"],
      {
        dataDir,
        captureHuman: true,
        forceJson: true,
      },
    );
    expect(set.ok).toBe(true);
    expect(set.json).toMatchObject({ ok: true, data: { key: "runtimeEnv.TTS_BASE_URL" } });
    expect(set.humanOutput).toContain("✓");
    expect(set.humanOutput).toContain("7938");
  });

  it("turns Durable Sessions off through config set and requires restart", async () => {
    const dataDir = makeDataDir();
    const options = { dataDir, captureHuman: true, forceJson: true } as const;
    const key = "experimental.serverDurable";
    // A new server has saved no value: Durable Sessions is on.
    expect(createCliConfigStorage(dataDir).getConfig().experimental?.serverDurable).toBeUndefined();
    const set = await runCli(["config", "set", key, "false"], options);
    expect(set.json).toMatchObject({
      ok: true,
      data: {
        key,
        value: false,
        restartHint: "Restart the Oppi server for this change to take effect.",
      },
    });
    expect(createCliConfigStorage(dataDir).getConfig().experimental).toEqual({
      serverDurable: false,
    });
    const bad = await runCli(["config", "set", key, "maybe"], options);
    expect(bad.ok).toBe(false);
  });

  it("prints the restart hint for host in human output as well as JSON", async () => {
    const dataDir = makeDataDir();
    const options = { dataDir, captureHuman: true, forceJson: true } as const;
    const hint = "Restart the Oppi server for this change to take effect.";

    const host = await runCli(["config", "set", "host", "0.0.0.0"], options);
    expect(host.ok).toBe(true);
    expect(host.json).toMatchObject({ ok: true, data: { key: "host", restartHint: hint } });
    expect(host.humanOutput).toContain(hint);
    expect(host.humanOutput).toContain("Saved to");
  });

  it("sets the OpenAI Codex plan quota opt-in and hints that the running server needs a restart", async () => {
    const dataDir = makeDataDir();
    const key = "providerQuotas.openaiUseCodexPlan";
    const options = { dataDir, captureHuman: true, forceJson: true } as const;

    const before = await runCli(["config", "get", key], options);
    expect(before.json).toMatchObject({ ok: true, data: { key, value: false } });

    const set = await runCli(["config", "set", key, "on"], options);
    expect(set.ok).toBe(true);
    expect(set.json).toMatchObject({ ok: true, data: { key, value: true } });
    expect(set.json).toMatchObject({
      data: { restartHint: "Restart the Oppi server for this change to take effect." },
    });

    const after = await runCli(["config", "get", key], options);
    expect(after.json).toMatchObject({ ok: true, data: { key, value: true } });
    expect(createCliConfigStorage(dataDir).getConfig().providerQuotas).toEqual({
      openaiUseCodexPlan: true,
    });

    const bad = await runCli(["config", "set", key, "maybe"], options);
    expect(bad.ok).toBe(false);
  });

  it("hints restart when publicUrl or proxy trust changes", async () => {
    const dataDir = makeDataDir();
    const restartHint = "Restart the Oppi server for this change to take effect.";

    const publicUrl = await runCli(["config", "set", "publicUrl", "https://oppi.example.com"], {
      dataDir,
      captureHuman: true,
      forceJson: true,
    });
    expect(publicUrl.ok).toBe(true);
    expect(publicUrl.json).toMatchObject({
      ok: true,
      data: { key: "publicUrl", restartHint },
    });
    // Human output says it too, not only the JSON envelope.
    expect(publicUrl.humanOutput).toContain(restartHint);

    const peers = await runCli(["config", "set", "proxy.trustedPeers", '["127.0.0.1/32"]'], {
      dataDir,
      captureHuman: true,
      forceJson: true,
    });
    expect(peers.ok).toBe(true);
    expect(peers.json).toMatchObject({
      ok: true,
      data: { key: "proxy.trustedPeers", restartHint },
    });

    const sessions = await runCli(["config", "set", "maxSessionsGlobal", "50"], {
      dataDir,
      captureHuman: true,
      forceJson: true,
    });
    expect(sessions.ok).toBe(true);
    expect(sessions.json).toMatchObject({ ok: true, data: { key: "maxSessionsGlobal" } });
    expect(
      (sessions.json as { ok: true; data: { restartHint?: string } }).data.restartHint,
    ).toBeUndefined();
    expect(sessions.humanOutput).not.toContain(restartHint);
  });

  it("sets feature switches as an object or one by one, refusing presets and unknown names", async () => {
    const dataDir = makeDataDir();
    const set = (key: string, value: string) =>
      runCli(["config", "set", key, value], { dataDir, captureHuman: true, forceJson: true });
    const features = () => createCliConfigStorage(dataDir).getConfig().features;
    expect(serverFeatures({ features: features() })).toEqual(SERVER_FEATURE_DEFAULTS);
    expect(SERVER_FEATURE_DEFAULTS).toEqual({
      schedules: true,
      mcp: true,
      liveStreams: false,
      providerAuth: true,
    });

    const off = await set("features", '{"schedules":false,"mcp":false}');
    expect(off.json).toMatchObject({ ok: true, data: { restartHint: expect.any(String) } });
    expect((await set("features.liveStreams", "on")).ok).toBe(true);
    expect(serverFeatures({ features: features() })).toEqual({
      schedules: false,
      mcp: false,
      liveStreams: true,
      providerAuth: true,
    });

    // The presets and the retired switches are gone, and a switch the server lacks changes
    // nothing: an owner's script fails loudly instead.
    expect((await set("features", "plainPi")).ok).toBe(false);
    expect((await set("features.terminal", "false")).ok).toBe(false);
    expect((await set("features", '{"voice":false}')).ok).toBe(false);
    expect(serverFeatures({ features: features() })).toEqual({
      schedules: false,
      mcp: false,
      liveStreams: true,
      providerAuth: true,
    });
  });

  it("reports invalid validation as structured data with a clean JSON run", async () => {
    const dataDir = makeDataDir();
    const badPath = join(dataDir, "bad-config.json");
    writeFileSync(badPath, "{ not valid json");

    const result = await runCli(["config", "validate", "--config-file", badPath], {
      dataDir,
      captureHuman: true,
      forceJson: true,
    });
    expect(result.ok).toBe(true);
    expect(result.exitCode).toBe(0);
    expect(result.json).toMatchObject({
      ok: true,
      data: { path: badPath, valid: false },
    });
    expect(result.humanOutput).toContain("✗");
    expect(result.humanOutput).toContain("invalid JSON");
  });
});
