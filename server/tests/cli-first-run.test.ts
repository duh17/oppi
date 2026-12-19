/**
 * CLI integration tests: what a first-time user sees from `serve`, `status`, and `doctor`.
 *
 * An owner token only means setup ran. A host is paired once a device has enrolled, so a
 * host whose first invite expired unused must keep offering a fresh one.
 */
import { execFileSync } from "node:child_process";
import { generateKeyPairSync } from "node:crypto";
import { mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { Storage } from "../src/storage.js";
import { CLI } from "./harness/cli-process.js";
import {
  getFreePort,
  hasOpenSSL,
  logSkip,
  run,
  runUntilOutput,
  stripAnsi,
  TERMINAL_STDOUT_ENV,
  useCliDataDir,
} from "./harness/cli-test-env.js";
import { makeTempDir } from "./harness/temp-dir.js";

useCliDataDir();

/** A loopback host with TLS already chosen, so `serve` reaches the pairing output offline. */
async function prepareHost(dir: string): Promise<Record<string, string>> {
  const env = { OPPI_DATA_DIR: dir };
  for (const [key, value] of [
    ["port", String(await getFreePort())],
    ["host", "127.0.0.1"],
    ["tls", '{"mode":"self-signed"}'],
  ] as const) {
    expect(run(["config", "set", key, value], env).exitCode).toBe(0);
  }
  return env;
}

function enrollDevice(dir: string): void {
  const storage = new Storage(dir);
  const { publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const enrollment = storage.enrollViaPairing(storage.issuePairingToken(), {
    publicKey: publicKey.export({ format: "jwk" }),
    name: "Phone",
  });
  if (!enrollment) throw new Error("pairing failed");
}

function pairedFromStatus(env: Record<string, string>): boolean {
  const { stdout, exitCode } = run(["status", "--json"], env);
  expect(exitCode).toBe(0);
  return (JSON.parse(stdout) as { data: { status: { paired: boolean } } }).data.status.paired;
}

describe("status --json pairing state", () => {
  function statusFlags(env: Record<string, string>): { paired: boolean; pending: boolean } {
    const { stdout } = run(["status", "--json"], env);
    const status = (
      JSON.parse(stdout) as {
        data: { status: { paired: boolean; pairingInvitePending: boolean } };
      }
    ).data.status;
    return { paired: status.paired, pending: status.pairingInvitePending };
  }

  it("reports an unexpired invite as pending until a device enrolls", () => {
    const dir = makeTempDir("oppi-cli-status-invite-");
    try {
      const env = { OPPI_DATA_DIR: dir };
      const storage = new Storage(dir);
      storage.ensurePaired();
      expect(statusFlags(env)).toEqual({ paired: false, pending: false });

      storage.issuePairingToken();
      expect(statusFlags(env)).toEqual({ paired: false, pending: true });

      // Enrolling consumes the invite.
      const { publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
      storage.enrollViaPairing(storage.issuePairingToken(), {
        publicKey: publicKey.export({ format: "jwk" }),
        name: "Phone",
      });
      expect(statusFlags(env)).toEqual({ paired: true, pending: false });
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("mints a code with --max-uses and shows its uses left", () => {
    const dir = makeTempDir("oppi-cli-status-code-");
    try {
      const env = { OPPI_DATA_DIR: dir };
      const storage = new Storage(dir);
      storage.ensurePaired();
      storage.mutateConfig(() => ({ publicUrl: "https://oppi.example.com" }));

      for (const [flags, message] of [
        [["--max-uses", "3"], "--max-uses works only with --code"],
        [["--code", "--max-uses", "11"], '--max-uses takes a whole number from 1 to 10 (got "11")'],
        [["--code", "--max-uses", "2x"], '--max-uses takes a whole number from 1 to 10 (got "2x")'],
      ] as const) {
        const refused = run(["pair", ...flags, "--json"], env);
        expect(refused.exitCode).toBe(1);
        expect(refused.stderr).toContain(message);
      }
      expect(new Storage(dir).getConfig().pairingCode).toBeUndefined();

      const minted = run(["pair", "--code", "--preapproved", "--max-uses", "3", "--json"], env);
      expect(minted.exitCode).toBe(0);
      expect(JSON.parse(minted.stdout)).toMatchObject({ preapproved: true, maxUses: 3 });

      const codeStatus = () =>
        (
          JSON.parse(run(["status", "--json"], env).stdout) as {
            data: { status: { pairingCode?: { usesLeft: number; maxUses: number } } };
          }
        ).data.status.pairingCode;
      expect(codeStatus()).toMatchObject({ usesLeft: 3, maxUses: 3 });

      const { publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
      // The CLI wrote the code in another process; a fresh Storage reads it from disk.
      const latest = new Storage(dir);
      const enrolled = latest.enrollViaPairing(latest.getConfig().pairingCode!.pairingToken, {
        publicKey: publicKey.export({ format: "jwk" }),
        name: "Phone",
      });
      expect(enrolled).not.toBeNull();
      expect(codeStatus()).toMatchObject({ usesLeft: 2, maxUses: 3 });
      expect(stripAnsi(run(["status"], env).stdout)).toContain("Code:     2 of 3 uses left");
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

describe.skipIf(logSkip(!hasOpenSSL, "cli-first-run serve", "openssl is not available"))(
  "serve on a host with an owner token",
  () => {
    it("in a terminal, offers an invite until a device has enrolled", async () => {
      const dir = makeTempDir("oppi-cli-first-run-token-");
      try {
        const env = { ...(await prepareHost(dir)), ...TERMINAL_STDOUT_ENV };
        new Storage(dir).ensurePaired();
        expect(pairedFromStatus(env)).toBe(false);

        const out = stripAnsi(await runUntilOutput(["serve"], "oppi server install", env, 60_000));
        expect(out).toContain("oppi://connect?");
        expect(out).not.toContain("✓ Paired");
        expect(out).toContain("Keep this terminal open while you pair");
        expect(out).toContain("oppi pair");
        expect(out).not.toContain("then Ctrl+C when done");
      } finally {
        rmSync(dir, { recursive: true, force: true });
      }
    }, 90_000);

    it("in a terminal, keeps an invite that is still pending", async () => {
      const dir = makeTempDir("oppi-cli-first-run-pending-");
      try {
        const env = { ...(await prepareHost(dir)), ...TERMINAL_STDOUT_ENV };
        const storage = new Storage(dir);
        storage.ensurePaired();
        const pending = storage.issuePairingToken(14 * 86_400_000);

        const out = stripAnsi(
          await runUntilOutput(["serve"], "Run 'oppi pair' for a new code", env, 60_000),
        );
        expect(out).toContain("still pending");
        expect(out).not.toContain("oppi://connect?");
        expect(new Storage(dir).getConfig().pairingToken).toBe(pending);
      } finally {
        rmSync(dir, { recursive: true, force: true });
      }
    }, 90_000);

    it("in a terminal, treats an invite stored without an expiry as pending", async () => {
      const dir = makeTempDir("oppi-cli-first-run-legacy-");
      try {
        const env = { ...(await prepareHost(dir)), ...TERMINAL_STDOUT_ENV };
        const storage = new Storage(dir);
        storage.ensurePaired();
        const pending = storage.issuePairingToken();
        const configPath = join(dir, "config.json");
        const raw = JSON.parse(readFileSync(configPath, "utf8")) as Record<string, unknown>;
        delete raw.pairingTokenExpiresAt;
        writeFileSync(configPath, JSON.stringify(raw));

        const out = stripAnsi(
          await runUntilOutput(["serve"], "Run 'oppi pair' for a new code", env, 60_000),
        );
        expect(out).toContain("no expiry recorded");
        expect(new Storage(dir).getConfig().pairingToken).toBe(pending);
      } finally {
        rmSync(dir, { recursive: true, force: true });
      }
    }, 90_000);

    it("without a terminal, such as a service log, prints no invite and keeps the pending one", async () => {
      const dir = makeTempDir("oppi-cli-first-run-service-");
      try {
        const env = await prepareHost(dir);
        const storage = new Storage(dir);
        storage.ensurePaired();
        const pending = storage.issuePairingToken(14 * 86_400_000);

        const out = stripAnsi(await runUntilOutput(["serve"], "for a pairing code", env, 60_000));
        expect(out).toContain("No device is paired yet");
        expect(out).not.toContain("oppi://connect?");
        expect(new Storage(dir).getConfig().pairingToken).toBe(pending);
      } finally {
        rmSync(dir, { recursive: true, force: true });
      }
    }, 90_000);

    it("reports paired and prints no invite once a device has enrolled", async () => {
      const dir = makeTempDir("oppi-cli-first-run-paired-");
      try {
        const env = await prepareHost(dir);
        new Storage(dir).ensurePaired();
        enrollDevice(dir);
        expect(pairedFromStatus(env)).toBe(true);

        const out = stripAnsi(
          await runUntilOutput(["serve"], "Waiting for connections...", env, 60_000),
        );
        expect(out).toContain("✓ Paired");
        expect(out).not.toContain("oppi://connect?");
      } finally {
        rmSync(dir, { recursive: true, force: true });
      }
    }, 90_000);
  },
);

describe("doctor model providers", () => {
  /** A bare environment: no host API keys, an empty Pi agent dir, an empty HOME. */
  function doctor(extraEnv: Record<string, string>): string {
    const root = makeTempDir("oppi-cli-doctor-providers-");
    try {
      const agentDir = join(root, "agent");
      mkdirSync(agentDir);
      try {
        return stripAnsi(
          execFileSync("node", [CLI, "doctor"], {
            encoding: "utf-8",
            env: {
              PATH: process.env.PATH ?? "",
              HOME: root,
              OPPI_DATA_DIR: join(root, "data"),
              PI_CODING_AGENT_DIR: agentDir,
              ...extraEnv,
            },
            timeout: 30_000,
          }),
        );
      } catch (err: unknown) {
        // A fresh host fails other checks and exits non-zero; the provider line still prints.
        return stripAnsi((err as { stdout?: string }).stdout ?? "");
      }
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }

  it("tells the user how to connect a provider when none has credentials", () => {
    const out = doctor({});
    expect(out).toContain("no built-in model provider credentials found");
    expect(out).toContain("server menu \u2192 Providers");
    expect(out).not.toContain("pi auth");
  });

  it("names the provider a standard API key variable enables", () => {
    const out = doctor({ ANTHROPIC_API_KEY: "sk-ant-doctor-test" });
    expect(out).toContain("model providers with credentials:");
    expect(out).toContain("anthropic");
    expect(out).not.toContain("no built-in model provider credentials found");
  });
});
