/**
 * CLI integration tests: first-run TLS bootstrap for serve, pair, and init.
 * Each test uses a temp data dir via OPPI_DATA_DIR to avoid touching real config.
 */
import { describe, expect, it } from "vitest";
import { spawn } from "node:child_process";
import { generateKeyPairSync } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { Storage } from "../src/storage.js";
import { autoChosenSelfSignedPath } from "../src/cli/first-run-tls.js";
import { CLI } from "./harness/cli-process.js";
import {
  cliProcessEnv,
  connectedTailscaleEnv,
  disconnectedTailscaleEnv,
  generateDoctorCertificate,
  getFreePort,
  run,
  runAsync,
  runUntilOutput,
  stripAnsi,
  TERMINAL_STDOUT_ENV,
  useCliDataDir,
} from "./harness/cli-test-env.js";
import { makeTempDir } from "./harness/temp-dir.js";

useCliDataDir();

function setCliConfig(dir: string, key: string, value: string): void {
  const { exitCode } = run(["config", "set", key, value], { OPPI_DATA_DIR: dir });
  expect(exitCode).toBe(0);
}

function readTlsMode(dir: string): string | undefined {
  const { stdout, exitCode } = run(["config", "get", "tls"], { OPPI_DATA_DIR: dir });
  expect(exitCode).toBe(0);
  return (JSON.parse(stdout) as { mode?: string }).mode;
}

function decodeConnectInvite(stdout: string): {
  host?: string;
  port?: number;
  scheme?: string;
  tlsCertFingerprint?: string;
} {
  const link = stripAnsi(stdout).match(/oppi:\/\/connect\?[^\s]+/);
  expect(link).not.toBeNull();
  const invite = new URL(link![0]).searchParams.get("invite");
  expect(invite).toBeTruthy();
  const envelope = JSON.parse(Buffer.from(invite!, "base64url").toString("utf-8")) as {
    signedPayload?: string;
  };
  expect(envelope.signedPayload).toBeTruthy();
  return JSON.parse(Buffer.from(envelope.signedPayload!, "base64url").toString("utf-8")) as {
    host?: string;
    port?: number;
    scheme?: string;
    tlsCertFingerprint?: string;
  };
}

describe("first-run tls bootstrap (serve, pair, init)", () => {
  const tailnetHost = "node.tail00000.ts.net";

  // The fake binary is selected through OPPI_TAILSCALE_BIN: `serve`, `pair`, and
  // `init` replace PATH with config.runtimePathEntries before they look for it.
  function serveWithTailscale(
    serveDir: string,
    tailscaleEnv: Record<string, string>,
  ): Record<string, string> {
    return {
      OPPI_DATA_DIR: serveDir,
      OPPI_TAILSCALE_BIN: tailscaleEnv.OPPI_TAILSCALE_BIN!,
      ...TERMINAL_STDOUT_ENV,
    };
  }

  /**
   * Fresh-host config for `serve`: only the test port and loopback bind. No
   * `tls` key, so the stored default decides.
   */
  async function writeConfigWithoutTls(serveDir: string): Promise<void> {
    writeFileSync(
      join(serveDir, "config.json"),
      JSON.stringify({ port: await getFreePort(), host: "127.0.0.1" }),
    );
  }

  function issueTailnetCert(dir: string): { certPath: string; keyPath: string } {
    const fixtureDir = join(dir, "issued");
    mkdirSync(fixtureDir, { recursive: true });
    const certFixture = {
      certPath: join(fixtureDir, "server.crt"),
      keyPath: join(fixtureDir, "server.key"),
    };
    generateDoctorCertificate(certFixture.certPath, certFixture.keyPath, tailnetHost);
    return certFixture;
  }

  it("upgrades legacy disabled TLS to self-signed on first serve when Tailscale is stopped", async () => {
    const serveDir = makeTempDir("oppi-cli-serve-tls-");

    try {
      setCliConfig(serveDir, "tls", '{"mode":"disabled"}');
      setCliConfig(serveDir, "port", String(await getFreePort()));
      setCliConfig(serveDir, "host", "127.0.0.1");
      expect(readTlsMode(serveDir)).toBe("disabled");

      // `serve` is long-running; stop it once startup reaches the invite output.
      const serveStdout = await runUntilOutput(
        ["serve"],
        "oppi://connect?",
        serveWithTailscale(serveDir, disconnectedTailscaleEnv(serveDir)),
        60_000,
      );

      const strippedServe = stripAnsi(serveStdout);
      expect(strippedServe).toContain("First run — TLS mode set to self-signed");
      // No tailnet, nothing to probe: no Tailscale noise and no empty cert dir.
      expect(strippedServe).not.toContain("Tailscale HTTPS");
      expect(existsSync(join(serveDir, "tls", "tailscale"))).toBe(false);
      expect(strippedServe).toContain("Scan this QR code in Oppi:");
      expect(strippedServe).toContain("oppi://connect?");
      expect(strippedServe).not.toContain("✓ Paired");
      expect(strippedServe).not.toContain("Waiting for connections...");
      expect(readTlsMode(serveDir)).toBe("self-signed");
    } finally {
      rmSync(serveDir, { recursive: true, force: true });
    }
  }, 90_000);

  it("fresh host: first serve uses Tailscale TLS and a *.ts.net invite when a certificate can be issued", async () => {
    const serveDir = makeTempDir("oppi-cli-serve-tailscale-");

    try {
      const certFixture = issueTailnetCert(serveDir);
      const tailscaleEnv = connectedTailscaleEnv(serveDir, tailnetHost, certFixture);
      await writeConfigWithoutTls(serveDir);

      const serveStdout = await runUntilOutput(
        ["serve"],
        "oppi://connect?",
        serveWithTailscale(serveDir, tailscaleEnv),
        60_000,
      );

      const strippedServe = stripAnsi(serveStdout);
      expect(strippedServe).toContain("First run — TLS mode set to tailscale");
      expect(strippedServe).not.toContain("TLS mode set to self-signed");
      expect(readTlsMode(serveDir)).toBe("tailscale");

      const invite = decodeConnectInvite(serveStdout);
      expect(invite).toMatchObject({ host: tailnetHost, scheme: "https" });
      // Tailscale certificates are publicly trusted; the invite carries no pin.
      expect(invite.tlsCertFingerprint).toBeUndefined();
      const installedCert = readFileSync(join(serveDir, "tls", "tailscale", "server.crt"));
      expect(installedCert.equals(readFileSync(certFixture.certPath))).toBe(true);
    } finally {
      rmSync(serveDir, { recursive: true, force: true });
    }
  }, 90_000);

  it("fresh host: first serve skips the certificate probe when the tailnet reports HTTPS certificates off", async () => {
    const serveDir = makeTempDir("oppi-cli-serve-tailscale-nocert-");

    try {
      await writeConfigWithoutTls(serveDir);

      const serveStdout = await runUntilOutput(
        ["serve"],
        "oppi://connect?",
        serveWithTailscale(serveDir, connectedTailscaleEnv(serveDir, tailnetHost)),
        60_000,
      );

      const strippedServe = stripAnsi(serveStdout);
      // CertDomains is empty: `tailscale cert` could only fail, so nothing waits on it.
      expect(strippedServe).not.toContain("Checking Tailscale HTTPS certificate");
      expect(strippedServe).toContain(
        "Tailscale HTTPS certificates are off (turn on HTTPS Certificates in the Tailscale admin console); using self-signed TLS",
      );
      expect(strippedServe).toContain("First run — TLS mode set to self-signed");
      expect(readTlsMode(serveDir)).toBe("self-signed");
      expect(existsSync(join(serveDir, "tls", "tailscale"))).toBe(false);

      const invite = decodeConnectInvite(serveStdout);
      expect(invite.scheme).toBe("https");
      expect(invite.tlsCertFingerprint).toMatch(/^sha256:/);
    } finally {
      rmSync(serveDir, { recursive: true, force: true });
    }
  }, 90_000);

  it("fresh host: an advertised CertDomains that cannot issue a certificate still falls back with tailscale's reason", async () => {
    const serveDir = makeTempDir("oppi-cli-serve-tailscale-issue-fails-");

    try {
      await writeConfigWithoutTls(serveDir);
      // HTTPS certificates are on for the tailnet, but this node cannot get one.
      const tailscaleEnv = connectedTailscaleEnv(serveDir, tailnetHost, undefined, undefined, [
        tailnetHost,
      ]);

      const serveStdout = await runUntilOutput(
        ["serve"],
        "oppi://connect?",
        serveWithTailscale(serveDir, tailscaleEnv),
        60_000,
      );

      const strippedServe = stripAnsi(serveStdout);
      expect(strippedServe).toContain("Checking Tailscale HTTPS certificate");
      // One short line with tailscale's own reason, not our paths or file names.
      expect(strippedServe).toContain(
        "Tailscale HTTPS not ready (your Tailscale account does not support getting TLS certs); using self-signed TLS",
      );
      expect(strippedServe).not.toContain("certificate not found");
      expect(strippedServe).not.toContain(".tailscale-cert-");
      expect(strippedServe).toContain("First run — TLS mode set to self-signed");
      expect(readTlsMode(serveDir)).toBe("self-signed");
      expect(existsSync(join(serveDir, "tls", "tailscale"))).toBe(false);

      const invite = decodeConnectInvite(serveStdout);
      expect(invite.scheme).toBe("https");
      expect(invite.tlsCertFingerprint).toMatch(/^sha256:/);
    } finally {
      rmSync(serveDir, { recursive: true, force: true });
    }
  }, 90_000);

  /** A first run whose tailnet reports HTTPS certificates off: self-signed, recorded as automatic. */
  function firstRunSelfSigned(dir: string, tailnetHost: string): void {
    const first = run(["pair", "--json"], {
      OPPI_DATA_DIR: dir,
      ...connectedTailscaleEnv(dir, tailnetHost),
    });
    // A default-bind self-signed server has no address the app can pair with.
    expect(first.exitCode).toBe(1);
    expect(readTlsMode(dir)).toBe("self-signed");
    expect(existsSync(autoChosenSelfSignedPath(dir))).toBe(true);
  }

  /** A port for the next `serve`; no `host`, so the config keeps the default bind. */
  async function setServePort(dir: string): Promise<void> {
    setCliConfig(dir, "port", String(await getFreePort()));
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

  it("switches a self-signed first run to Tailscale TLS once certificates are on and no device is paired", async () => {
    const serveDir = makeTempDir("oppi-cli-upgrade-tailscale-");

    try {
      firstRunSelfSigned(serveDir, tailnetHost);
      await setServePort(serveDir);
      const certFixture = issueTailnetCert(serveDir);

      const serveStdout = await runUntilOutput(
        ["serve"],
        "oppi://connect?",
        serveWithTailscale(serveDir, connectedTailscaleEnv(serveDir, tailnetHost, certFixture)),
        60_000,
      );

      const strippedServe = stripAnsi(serveStdout);
      expect(strippedServe).toContain("TLS mode set to tailscale");
      expect(readTlsMode(serveDir)).toBe("tailscale");
      expect(existsSync(autoChosenSelfSignedPath(serveDir))).toBe(false);
      const invite = decodeConnectInvite(serveStdout);
      expect(invite).toMatchObject({ host: tailnetHost, scheme: "https" });
      expect(invite.tlsCertFingerprint).toBeUndefined();
    } finally {
      rmSync(serveDir, { recursive: true, force: true });
    }
  }, 90_000);

  it("never switches a self-signed server that has a paired device", async () => {
    const serveDir = makeTempDir("oppi-cli-upgrade-paired-");

    try {
      firstRunSelfSigned(serveDir, tailnetHost);
      enrollDevice(serveDir);
      await setServePort(serveDir);
      const certFixture = issueTailnetCert(serveDir);

      const serveStdout = await runUntilOutput(
        ["serve"],
        "Data:",
        serveWithTailscale(serveDir, connectedTailscaleEnv(serveDir, tailnetHost, certFixture)),
        60_000,
      );

      // The device paired at the self-signed address; a switch would strand it.
      expect(stripAnsi(serveStdout)).not.toContain("TLS mode set to tailscale");
      // A paired device refuses before the slow certificate check, not after it.
      expect(stripAnsi(serveStdout)).not.toContain("Checking Tailscale HTTPS certificate");
      expect(readTlsMode(serveDir)).toBe("self-signed");
      expect(existsSync(autoChosenSelfSignedPath(serveDir))).toBe(false);
    } finally {
      rmSync(serveDir, { recursive: true, force: true });
    }
  }, 90_000);

  it("keeps a user-set self-signed mode and clears the automatic-choice record", async () => {
    const serveDir = makeTempDir("oppi-cli-upgrade-user-choice-");

    try {
      firstRunSelfSigned(serveDir, tailnetHost);
      setCliConfig(serveDir, "tls.mode", "self-signed");
      expect(existsSync(autoChosenSelfSignedPath(serveDir))).toBe(false);
      await setServePort(serveDir);
      const certFixture = issueTailnetCert(serveDir);

      const serveStdout = await runUntilOutput(
        ["serve"],
        "Data:",
        serveWithTailscale(serveDir, connectedTailscaleEnv(serveDir, tailnetHost, certFixture)),
        60_000,
      );

      expect(stripAnsi(serveStdout)).not.toContain("TLS mode set to tailscale");
      expect(readTlsMode(serveDir)).toBe("self-signed");
    } finally {
      rmSync(serveDir, { recursive: true, force: true });
    }
  }, 90_000);

  it("keeps a user-set host's self-signed mode and the automatic-choice record", async () => {
    const serveDir = makeTempDir("oppi-cli-upgrade-host-");

    try {
      firstRunSelfSigned(serveDir, tailnetHost);
      await setServePort(serveDir);
      // A host the user set chose where phones reach this server; the switch only
      // moves a server on the default bind.
      setCliConfig(serveDir, "host", "127.0.0.1");
      const certFixture = issueTailnetCert(serveDir);

      const serveStdout = await runUntilOutput(
        ["serve"],
        "Data:",
        serveWithTailscale(serveDir, connectedTailscaleEnv(serveDir, tailnetHost, certFixture)),
        60_000,
      );

      expect(stripAnsi(serveStdout)).not.toContain("TLS mode set to tailscale");
      expect(readTlsMode(serveDir)).toBe("self-signed");
      expect(existsSync(autoChosenSelfSignedPath(serveDir))).toBe(true);
    } finally {
      rmSync(serveDir, { recursive: true, force: true });
    }
  }, 90_000);

  it("keeps the automatic choice when a host is set during the certificate probe", async () => {
    const root = makeTempDir("oppi-cli-upgrade-host-race-");

    try {
      const serveDir = join(root, "data");
      const markerPath = join(root, "cert-started");
      firstRunSelfSigned(serveDir, tailnetHost);
      await setServePort(serveDir);
      const env = serveWithTailscale(
        serveDir,
        connectedTailscaleEnv(root, tailnetHost, issueTailnetCert(root), {
          markerPath,
          seconds: 4,
        }),
      );

      const serving = runUntilOutput(["serve"], "Data:", env, 60_000);
      const deadline = Date.now() + 20_000;
      while (!existsSync(markerPath) && Date.now() < deadline) {
        await new Promise((resolveWait) => setTimeout(resolveWait, 50));
      }
      expect(existsSync(markerPath)).toBe(true);

      // The user chose another bind while the probe waited on Tailscale. The
      // switch only moves a server on the default bind.
      setCliConfig(serveDir, "host", "127.0.0.1");
      const served = await serving;

      expect(stripAnsi(served)).not.toContain("TLS mode set to tailscale");
      expect(readTlsMode(serveDir)).toBe("self-signed");
      expect(existsSync(autoChosenSelfSignedPath(serveDir))).toBe(true);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, 90_000);

  it("drops the automatic choice when a publicUrl is set during the certificate probe", async () => {
    const root = makeTempDir("oppi-cli-upgrade-publicurl-race-");

    try {
      const serveDir = join(root, "data");
      const markerPath = join(root, "cert-started");
      firstRunSelfSigned(serveDir, tailnetHost);
      await setServePort(serveDir);
      const env = serveWithTailscale(
        serveDir,
        connectedTailscaleEnv(root, tailnetHost, issueTailnetCert(root), {
          markerPath,
          seconds: 4,
        }),
      );

      const serving = runUntilOutput(["serve"], "Data:", env, 60_000);
      const deadline = Date.now() + 20_000;
      while (!existsSync(markerPath) && Date.now() < deadline) {
        await new Promise((resolveWait) => setTimeout(resolveWait, 50));
      }
      expect(existsSync(markerPath)).toBe(true);

      // A public origin is a user decision about the address; the automatic
      // switch no longer applies, and its marker must not survive.
      setCliConfig(serveDir, "publicUrl", "https://oppi.example.com");
      const served = await serving;

      expect(stripAnsi(served)).not.toContain("TLS mode set to tailscale");
      expect(readTlsMode(serveDir)).toBe("self-signed");
      expect(existsSync(autoChosenSelfSignedPath(serveDir))).toBe(false);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, 90_000);

  it("does not switch for a serve --host outside the tailnet, and keeps the marker", async () => {
    const serveDir = makeTempDir("oppi-cli-upgrade-serve-host-");

    try {
      firstRunSelfSigned(serveDir, tailnetHost);
      await setServePort(serveDir);
      const certFixture = issueTailnetCert(serveDir);

      const serveStdout = await runUntilOutput(
        ["serve", "--host", "127.0.0.1"],
        "Data:",
        serveWithTailscale(serveDir, connectedTailscaleEnv(serveDir, tailnetHost, certFixture)),
        60_000,
      );

      // The invite this start mints names 127.0.0.1 and pins the self-signed
      // certificate; presenting the Tailscale one would break it.
      expect(stripAnsi(serveStdout)).not.toContain("TLS mode set to tailscale");
      expect(readTlsMode(serveDir)).toBe("self-signed");
      expect(existsSync(autoChosenSelfSignedPath(serveDir))).toBe(true);
    } finally {
      rmSync(serveDir, { recursive: true, force: true });
    }
  }, 90_000);

  it("waits for a pending pairing invite, then switches on the next start", async () => {
    const serveDir = makeTempDir("oppi-cli-upgrade-invite-");

    try {
      firstRunSelfSigned(serveDir, tailnetHost);
      await setServePort(serveDir);
      // An `oppi pair --ttl 14d` hand-off pins the self-signed certificate.
      new Storage(serveDir).issuePairingToken(14 * 24 * 60 * 60 * 1000);
      const certFixture = issueTailnetCert(serveDir);
      const env = serveWithTailscale(
        serveDir,
        connectedTailscaleEnv(serveDir, tailnetHost, certFixture),
      );

      const first = await runUntilOutput(["serve"], "Data:", env, 60_000);
      expect(stripAnsi(first)).not.toContain("TLS mode set to tailscale");
      // The pending invite refuses before the slow certificate check.
      expect(stripAnsi(first)).not.toContain("Checking Tailscale HTTPS certificate");
      expect(readTlsMode(serveDir)).toBe("self-signed");
      expect(existsSync(autoChosenSelfSignedPath(serveDir))).toBe(true);

      new Storage(serveDir).clearPairingToken();
      await setServePort(serveDir);
      const second = await runUntilOutput(["serve"], "Data:", env, 60_000);
      expect(stripAnsi(second)).toContain("TLS mode set to tailscale");
      expect(readTlsMode(serveDir)).toBe("tailscale");
      expect(existsSync(autoChosenSelfSignedPath(serveDir))).toBe(false);
    } finally {
      rmSync(serveDir, { recursive: true, force: true });
    }
  }, 90_000);

  it("keeps a hand-edited tls block and drops the automatic-choice record", async () => {
    const serveDir = makeTempDir("oppi-cli-upgrade-hand-edited-tls-");

    try {
      firstRunSelfSigned(serveDir, tailnetHost);
      await setServePort(serveDir);
      const certFixture = issueTailnetCert(serveDir);
      const configPath = join(serveDir, "config.json");
      const config = JSON.parse(readFileSync(configPath, "utf8")) as { tls?: unknown };
      expect(config.tls).toEqual({ mode: "self-signed" });
      // A hand edit does not clear the marker; the automatic choice must not copy
      // paths it never probed into tls.mode=tailscale.
      config.tls = {
        mode: "self-signed",
        certPath: certFixture.certPath,
        keyPath: certFixture.keyPath,
      };
      writeFileSync(configPath, JSON.stringify(config));

      const serveStdout = await runUntilOutput(
        ["serve"],
        "Data:",
        serveWithTailscale(serveDir, connectedTailscaleEnv(serveDir, tailnetHost, certFixture)),
        60_000,
      );

      expect(stripAnsi(serveStdout)).not.toContain("TLS mode set to tailscale");
      expect(JSON.parse(readFileSync(configPath, "utf8"))).toMatchObject({
        tls: { mode: "self-signed" },
      });
      expect(existsSync(autoChosenSelfSignedPath(serveDir))).toBe(false);
    } finally {
      rmSync(serveDir, { recursive: true, force: true });
    }
  }, 90_000);

  it("stops offering the switch after tailscale cannot issue a certificate", async () => {
    const serveDir = makeTempDir("oppi-cli-upgrade-cert-refused-");

    try {
      firstRunSelfSigned(serveDir, tailnetHost);
      await setServePort(serveDir);
      // HTTPS certificates are on for the tailnet, but this node cannot get one.
      const env = serveWithTailscale(
        serveDir,
        connectedTailscaleEnv(serveDir, tailnetHost, undefined, undefined, [tailnetHost]),
      );

      const first = await runUntilOutput(["serve"], "Data:", env, 60_000);
      expect(stripAnsi(first)).toContain("Tailscale HTTPS not ready");
      expect(readTlsMode(serveDir)).toBe("self-signed");
      // Reported CertDomains would otherwise run the slow check on every start.
      expect(existsSync(autoChosenSelfSignedPath(serveDir))).toBe(false);

      await setServePort(serveDir);
      const second = await runUntilOutput(["serve"], "Data:", env, 60_000);
      expect(stripAnsi(second)).not.toContain("Checking Tailscale HTTPS certificate");
      expect(readTlsMode(serveDir)).toBe("self-signed");
    } finally {
      rmSync(serveDir, { recursive: true, force: true });
    }
  }, 90_000);

  it("keeps the automatic choice when a serve --host names another tailnet host and its certificate fails", async () => {
    const serveDir = makeTempDir("oppi-cli-upgrade-serve-host-other-");

    try {
      firstRunSelfSigned(serveDir, tailnetHost);
      await setServePort(serveDir);
      // A one-off invite for another machine's name: the certificate check for it
      // fails, but that says nothing about this node's default-name certificate.
      const env = serveWithTailscale(
        serveDir,
        connectedTailscaleEnv(serveDir, tailnetHost, undefined, undefined, [tailnetHost]),
      );

      const served = await runUntilOutput(
        ["serve", "--host", "other.tail00000.ts.net"],
        "Data:",
        env,
        60_000,
      );

      expect(stripAnsi(served)).toContain("Tailscale HTTPS not ready");
      expect(stripAnsi(served)).not.toContain("TLS mode set to tailscale");
      expect(readTlsMode(serveDir)).toBe("self-signed");
      expect(existsSync(autoChosenSelfSignedPath(serveDir))).toBe(true);
    } finally {
      rmSync(serveDir, { recursive: true, force: true });
    }
  }, 90_000);

  it("keeps a TLS mode written while the certificate probe is still running", async () => {
    const root = makeTempDir("oppi-cli-pair-race-config-");

    try {
      const dataDirForPair = join(root, "data");
      const markerPath = join(root, "cert-started");
      const slowEnv = connectedTailscaleEnv(root, tailnetHost, issueTailnetCert(root), {
        markerPath,
        seconds: 4,
      });

      const pairing = runAsync(["pair", "--json"], { OPPI_DATA_DIR: dataDirForPair, ...slowEnv });
      const deadline = Date.now() + 20_000;
      while (!existsSync(markerPath) && Date.now() < deadline) {
        await new Promise((resolveWait) => setTimeout(resolveWait, 50));
      }
      expect(existsSync(markerPath)).toBe(true);

      // An operator (or another first-run command) decides while `pair` waits on
      // Tailscale. The probe succeeds afterwards; it must not replace this.
      setCliConfig(dataDirForPair, "tls", '{"mode":"self-signed"}');

      const result = await pairing;
      // The written mode wins. A default-bind self-signed server has no address
      // the app can pair with, so this invite is refused; the race is the
      // stored mode and the absence of a first-run write.
      expect(readTlsMode(dataDirForPair)).toBe("self-signed");
      // The marker is written under the same lock as the mode it describes, so a
      // mode someone else stored never gets one.
      expect(existsSync(autoChosenSelfSignedPath(dataDirForPair))).toBe(false);
      expect(stripAnsi(result.stderr)).not.toContain("TLS mode set");
      expect(result.exitCode).toBe(1);
      expect(result.stderr).toContain("Could not determine pairing host");
      expect(result.stderr).toContain("oppi config set host 0.0.0.0");
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, 60_000);

  it("two concurrent first-run pairs end with one stored mode and invites that match it", async () => {
    const root = makeTempDir("oppi-cli-pair-race-two-");

    try {
      const sharedDataDir = join(root, "data");
      // The host without Tailscale pairs over the LAN, which needs an explicit host.
      mkdirSync(sharedDataDir, { recursive: true });
      writeFileSync(join(sharedDataDir, "config.json"), JSON.stringify({ host: "0.0.0.0" }));
      const markerPath = join(root, "cert-started");
      // Slow, certificate-capable Tailscale: would choose tailscale when it finishes.
      const slowEnv = connectedTailscaleEnv(root, tailnetHost, issueTailnetCert(root), {
        markerPath,
        seconds: 4,
      });
      const first = runAsync(["pair", "--json"], { OPPI_DATA_DIR: sharedDataDir, ...slowEnv });
      const deadline = Date.now() + 20_000;
      while (!existsSync(markerPath) && Date.now() < deadline) {
        await new Promise((resolveWait) => setTimeout(resolveWait, 50));
      }
      expect(existsSync(markerPath)).toBe(true);

      // A second host view with no Tailscale finishes first and stores self-signed.
      const second = await runAsync(["pair", "--json"], { OPPI_DATA_DIR: sharedDataDir });
      expect(second.exitCode).toBe(0);
      const firstResult = await first;
      expect(firstResult.exitCode).toBe(0);

      expect(readTlsMode(sharedDataDir)).toBe("self-signed");
      for (const invite of [firstResult, second].map(
        (result) =>
          JSON.parse(result.stdout) as {
            host?: string;
            scheme?: string;
            tlsCertFingerprint?: string;
          },
      )) {
        expect(invite.host).not.toBe(tailnetHost);
        expect(invite.scheme).toBe("https");
        expect(invite.tlsCertFingerprint).toMatch(/^sha256:/);
      }
      expect(stripAnsi(firstResult.stderr)).not.toContain("First run — TLS mode set to tailscale");
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, 60_000);

  it("fresh host: `oppi init` says it is checking Tailscale HTTPS and stays quiet without Tailscale", () => {
    const root = makeTempDir("oppi-cli-init-quiet-");

    try {
      const readyDir = join(root, "ready");
      const ready = run(
        ["init", "--yes", "--data-dir", readyDir],
        connectedTailscaleEnv(root, tailnetHost, issueTailnetCert(root)),
      );
      expect(ready.exitCode).toBe(0);
      expect(stripAnsi(ready.stdout)).toContain("Checking Tailscale HTTPS certificate");

      // The default env is a stopped Tailscale: nothing to check, nothing to say.
      const stoppedDir = join(root, "stopped");
      const stopped = run(["init", "--yes", "--data-dir", stoppedDir]);
      expect(stopped.exitCode).toBe(0);
      const out = stripAnsi(stopped.stdout);
      expect(out).toContain("TLS mode set to self-signed");
      expect(out).not.toContain("Tailscale");
      expect(existsSync(join(stoppedDir, "tls", "tailscale"))).toBe(false);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, 60_000);

  it.each([
    { tls: { mode: "bogus" }, trustedProxy: false, field: "mode" },
    { tls: { mode: "bogus" }, trustedProxy: true, field: "mode" },
    { tls: { mode: "self-signed", certPath: "" }, trustedProxy: false, field: "certPath" },
  ])(
    "refuses to start with an invalid tls block and names the fix: $tls, proxy=$trustedProxy",
    async ({ tls, trustedProxy, field }) => {
      const serveDir = makeTempDir("oppi-cli-serve-invalid-tls-");

      try {
        // Invalid TLS must refuse the network bind, including behind a trusted proxy.
        writeFileSync(
          join(serveDir, "config.json"),
          JSON.stringify({
            port: await getFreePort(),
            host: "0.0.0.0",
            token: "sk_paired_invalid_tls",
            tls,
          }),
        );
        setCliConfig(serveDir, "maxSessionsGlobal", "7");
        if (trustedProxy) {
          setCliConfig(serveDir, "publicUrl", "https://oppi.example.com");
          setCliConfig(serveDir, "proxy.trustedPeers", '["10.0.0.1/32"]');
        }
        expect(JSON.parse(readFileSync(join(serveDir, "config.json"), "utf8")).tls).toEqual(tls);

        // Stop on a listener announcement so a fail-open regression fails on its
        // observed behavior, not on a subprocess timeout.
        const { out, exitCode } = await new Promise<{ out: string; exitCode: number | null }>(
          (resolveRun, rejectRun) => {
            const child = spawn("node", [CLI, "serve"], {
              env: cliProcessEnv({ OPPI_DATA_DIR: serveDir }),
              stdio: ["ignore", "pipe", "pipe"],
            });
            let output = "";
            const timer = setTimeout(() => {
              child.kill("SIGKILL");
              rejectRun(
                new Error(`Invalid-TLS startup did not exit or announce a listener: ${output}`),
              );
            }, 15_000);
            const capture = (chunk: string) => {
              output += chunk;
              if (output.includes('"event":"server.listening"')) child.kill("SIGTERM");
            };
            child.stdout.setEncoding("utf8").on("data", capture);
            child.stderr.setEncoding("utf8").on("data", capture);
            child.once("error", (error) => {
              clearTimeout(timer);
              rejectRun(error);
            });
            child.once("close", (code) => {
              clearTimeout(timer);
              resolveRun({ out: stripAnsi(output), exitCode: code });
            });
          },
        );
        expect(out).not.toContain('"event":"server.listening"');
        expect(out).not.toContain("Listener:");
        expect(exitCode).not.toBe(0);
        expect(out).toContain(`config.tls.${field}`);
        expect(out).toContain("oppi config set tls.mode self-signed");
        expect(out).toContain("The invalid tls block loads as tls.mode=disabled");
      } finally {
        rmSync(serveDir, { recursive: true, force: true });
      }
    },
    60_000,
  );

  it("fresh host: `oppi pair` before any serve picks Tailscale TLS or self-signed from certificate readiness", () => {
    const root = makeTempDir("oppi-cli-pair-fresh-");

    try {
      const readyDir = join(root, "ready");
      const readyEnv = connectedTailscaleEnv(root, tailnetHost, issueTailnetCert(root));
      const ready = run(["pair", "--json"], { OPPI_DATA_DIR: readyDir, ...readyEnv });
      expect(ready.exitCode).toBe(0);
      expect(JSON.parse(ready.stdout)).toMatchObject({ host: tailnetHost, scheme: "https" });
      expect(
        (JSON.parse(ready.stdout) as { tlsCertFingerprint?: string }).tlsCertFingerprint,
      ).toBeUndefined();
      expect(readTlsMode(readyDir)).toBe("tailscale");

      // Without certificates the first run chooses self-signed, and a
      // default-bind invite would name the 100.x IP the app cannot route. It
      // refuses with the exact steps instead.
      const notReadyRoot = join(root, "not-ready");
      mkdirSync(notReadyRoot);
      const notReadyDir = join(notReadyRoot, "data");
      const notReady = run(["pair", "--json"], {
        OPPI_DATA_DIR: notReadyDir,
        ...connectedTailscaleEnv(notReadyRoot, tailnetHost),
      });
      expect(notReady.exitCode).toBe(1);
      expect(notReady.stdout).toBe("");
      expect(notReady.stderr).toContain(
        "Turn on HTTPS Certificates in the Tailscale admin console (https://login.tailscale.com/admin/dns), then run: oppi config set tls.mode tailscale && oppi server restart, then oppi pair",
      );
      expect(notReady.stderr).not.toContain("100.");
      expect(notReady.stderr).not.toContain("oppi://connect?");
      expect(readTlsMode(notReadyDir)).toBe("self-signed");
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, 60_000);

  it("a server with an owner token keeps disabled TLS on the next serve", async () => {
    const serveDir = makeTempDir("oppi-cli-serve-owner-token-");

    try {
      const certFixture = issueTailnetCert(serveDir);
      writeFileSync(
        join(serveDir, "config.json"),
        JSON.stringify({
          port: await getFreePort(),
          host: "127.0.0.1",
          tls: { mode: "disabled" },
        }),
      );
      // A previous serve/pair made the owner token: this is not a first run.
      new Storage(serveDir).ensurePaired();

      const serveStdout = await runUntilOutput(
        ["serve"],
        "Data:",
        serveWithTailscale(serveDir, connectedTailscaleEnv(serveDir, tailnetHost, certFixture)),
        60_000,
      );

      // Even with Tailscale ready to issue a certificate, an existing server
      // keeps a deliberate disabled mode (loopback, a trusted proxy, the E2E lane).
      expect(stripAnsi(serveStdout)).not.toContain("TLS mode set");
      expect(readTlsMode(serveDir)).toBe("disabled");
    } finally {
      rmSync(serveDir, { recursive: true, force: true });
    }
  }, 90_000);

  it("server install with Tailscale down warns and still installs the service", async () => {
    const root = makeTempDir("oppi-cli-server-install-tailscale-down-");

    try {
      const dataDir = join(root, "data");
      mkdirSync(dataDir);
      const bin = join(root, "bin");
      mkdirSync(bin);
      writeFileSync(
        join(dataDir, "config.json"),
        JSON.stringify({
          token: "sk_owner_token",
          port: await getFreePort(),
          tls: { mode: "tailscale" },
          // The CLI applies the configured runtime PATH before it looks for
          // systemctl, so the fakes must be on that PATH.
          runtimePathEntries: [bin, "/usr/bin", "/bin"],
        }),
      );
      // A Linux host with a user manager: the platform override below reaches
      // systemd's install path, and these fakes keep the host untouched.
      writeFileSync(join(bin, "systemctl"), "#!/bin/sh\nexit 0\n", { mode: 0o755 });
      writeFileSync(join(bin, "loginctl"), "#!/bin/sh\necho yes\n", { mode: 0o755 });

      const installed = run(["server", "install"], {
        OPPI_DATA_DIR: dataDir,
        HOME: root,
        XDG_CONFIG_HOME: join(root, "config"),
        XDG_RUNTIME_DIR: root,
        PATH: `${bin}:${process.env.PATH ?? ""}`,
        NODE_OPTIONS:
          "--import=data:text/javascript,Object.defineProperty(process,'platform',{value:'linux'})",
      });

      const out = stripAnsi(installed.stdout);
      expect(installed.exitCode).toBe(0);
      expect(out).toContain("Tailscale is unavailable and existing TLS material is unusable");
      expect(out).toContain("Start Tailscale and run 'oppi server restart' to serve the network.");
      expect(out).toContain("systemd user service oppi.service installed");
      expect(existsSync(join(root, "config", "systemd", "user", "oppi.service"))).toBe(true);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, 60_000);

  it("server install keeps disabled TLS on a server that already has an owner token", async () => {
    const root = makeTempDir("oppi-cli-server-install-owner-token-");

    try {
      const dataDir = join(root, "data");
      mkdirSync(dataDir);
      const bin = join(root, "bin");
      mkdirSync(bin);
      writeFileSync(
        join(dataDir, "config.json"),
        JSON.stringify({
          token: "sk_owner_token",
          port: await getFreePort(),
          tls: { mode: "disabled" },
          runtimePathEntries: [bin, "/usr/bin", "/bin"],
        }),
      );
      writeFileSync(join(bin, "systemctl"), "#!/bin/sh\nexit 0\n", { mode: 0o755 });
      writeFileSync(join(bin, "loginctl"), "#!/bin/sh\necho yes\n", { mode: 0o755 });

      const installed = run(["server", "install"], {
        OPPI_DATA_DIR: dataDir,
        HOME: root,
        XDG_CONFIG_HOME: join(root, "config"),
        XDG_RUNTIME_DIR: root,
        PATH: `${bin}:${process.env.PATH ?? ""}`,
        NODE_OPTIONS:
          "--import=data:text/javascript,Object.defineProperty(process,'platform',{value:'linux'})",
        ...connectedTailscaleEnv(root, tailnetHost, issueTailnetCert(root)),
      });

      expect(installed.exitCode).toBe(0);
      // Tailscale could issue a certificate, but this server is not a first run.
      expect(stripAnsi(installed.stdout)).not.toContain("TLS mode set");
      expect(readTlsMode(dataDir)).toBe("disabled");
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, 60_000);

  it("a paired host with TLS disabled keeps it and names the exact switch command", () => {
    const dir = makeTempDir("oppi-cli-pair-paired-disabled-");

    try {
      writeFileSync(
        join(dir, "config.json"),
        JSON.stringify({ port: 7749, tls: { mode: "disabled" } }),
      );
      const storage = new Storage(dir);
      storage.ensurePaired();
      const { publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
      const enrollment = storage.enrollViaPairing(storage.issuePairingToken(), {
        publicKey: publicKey.export({ format: "jwk" }),
        name: "Phone",
      });
      expect(enrollment).toBeTruthy();

      const env = connectedTailscaleEnv(
        makeTempDir("oppi-cli-pair-paired-disabled-bin-"),
        tailnetHost,
        undefined,
        undefined,
        [tailnetHost],
      );
      // The tailnet says HTTPS is on, but the refusal happens before any certificate.
      const refused = run(["pair", "--json"], { OPPI_DATA_DIR: dir, ...env });
      expect(refused.exitCode).toBe(1);
      expect(refused.stdout).toBe("");
      expect(refused.stderr).toContain(
        "Tailscale HTTPS certificates are available. Run: oppi config set tls.mode tailscale && oppi server restart, then oppi pair.",
      );
      // A paired host is warned that the switch re-pairs every device; the
      // Tailscale VPN app keeps today's address with an explicit 100.x host.
      expect(refused.stderr).toContain("every paired device must pair again");
      expect(refused.stderr).toContain("oppi pair --host 100.64.0.1");
      expect(refused.stderr).toContain("restart it instead of oppi server restart");
      // The paired device keeps the address it paired on.
      expect(JSON.parse(readFileSync(join(dir, "config.json"), "utf8")).tls).toEqual({
        mode: "disabled",
      });
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  }, 60_000);

  it.each([{ mode: "bogus" }, { mode: "self-signed", certPath: "" }])(
    "host with an owner token: `oppi init --yes --force` keeps an explicit tls block: %j",
    (tls) => {
      const initDir = makeTempDir("oppi-cli-init-paired-tls-");

      try {
        writeFileSync(
          join(initDir, "config.json"),
          JSON.stringify({ host: "0.0.0.0", token: "sk_paired_init_tls", tls }),
        );
        const init = run(["init", "--yes", "--force", "--data-dir", initDir]);
        expect(init.exitCode).toBe(0);
        expect(JSON.parse(readFileSync(join(initDir, "config.json"), "utf8")).tls).toEqual(tls);
        expect(stripAnsi(init.stdout)).not.toContain("TLS mode set to");
      } finally {
        rmSync(initDir, { recursive: true, force: true });
      }
    },
  );

  it("init keeps a deliberate disabled TLS mode once an owner token exists, and a paired device's address", () => {
    const root = makeTempDir("oppi-cli-init-disabled-tls-");

    try {
      const existing = join(root, "existing");
      mkdirSync(existing);
      writeFileSync(
        join(existing, "config.json"),
        JSON.stringify({
          host: "0.0.0.0",
          token: "sk_existing_init_tls",
          tls: { mode: "disabled" },
        }),
      );
      const first = run(["init", "--yes", "--force", "--data-dir", existing]);
      expect(first.exitCode).toBe(0);
      // A previous first run (the owner token) owns the mode; init must not flip it.
      expect(stripAnsi(first.stdout)).not.toContain("TLS mode set to");
      expect(readTlsMode(existing)).toBe("disabled");

      // A device paired on the old address keeps its TLS mode through init.
      const paired = join(root, "paired");
      mkdirSync(paired);
      writeFileSync(
        join(paired, "config.json"),
        JSON.stringify({ host: "0.0.0.0", token: "sk_paired_init_tls", tls: { mode: "disabled" } }),
      );
      const storage = new Storage(paired);
      const { publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
      storage.enrollViaPairing(storage.issuePairingToken(), {
        publicKey: publicKey.export({ format: "jwk" }),
        name: "Phone",
      });
      const second = run(["init", "--yes", "--force", "--data-dir", paired]);
      expect(second.exitCode).toBe(0);
      expect(stripAnsi(second.stdout)).not.toContain("TLS mode set to");
      expect(JSON.parse(readFileSync(join(paired, "config.json"), "utf8")).tls).toEqual({
        mode: "disabled",
      });
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, 60_000);

  it("keeps explicit insecure network HTTP on first init and does not call it undecided in doctor", () => {
    const initDir = makeTempDir("oppi-cli-init-insecure-http-");

    try {
      const tls = { mode: "disabled", allowInsecureNetworkHttp: true };
      writeFileSync(join(initDir, "config.json"), JSON.stringify({ tls }));
      const env = { OPPI_DATA_DIR: initDir };
      const doctor = run(["doctor"], env);
      const init = run(["init", "--yes", "--force", "--data-dir", initDir]);
      expect(init.exitCode).toBe(0);
      expect(JSON.parse(readFileSync(join(initDir, "config.json"), "utf8")).tls).toEqual(tls);
      expect(stripAnsi(init.stdout)).not.toContain("TLS mode set to");
      expect(stripAnsi(doctor.stdout)).toContain(
        "TLS disabled while binding to loopback and Tailscale addresses",
      );
      expect(stripAnsi(doctor.stdout)).not.toContain("not chosen yet");
    } finally {
      rmSync(initDir, { recursive: true, force: true });
    }
  });

  it("fresh host: `oppi init` picks Tailscale TLS when a certificate can be issued", () => {
    const root = makeTempDir("oppi-cli-init-fresh-");

    try {
      const initDir = join(root, "data");
      const tailscaleEnv = connectedTailscaleEnv(root, tailnetHost, issueTailnetCert(root));
      const { stdout, exitCode } = run(["init", "--yes", "--data-dir", initDir], tailscaleEnv);
      expect(exitCode).toBe(0);
      expect(stripAnsi(stdout)).toContain("TLS mode set to tailscale");
      expect(readTlsMode(initDir)).toBe("tailscale");
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, 60_000);

  it("does not replace an explicitly configured TLS mode even when Tailscale can issue a certificate", async () => {
    const serveDir = makeTempDir("oppi-cli-serve-explicit-tls-");

    try {
      setCliConfig(serveDir, "tls", '{"mode":"self-signed"}');
      setCliConfig(serveDir, "port", String(await getFreePort()));
      setCliConfig(serveDir, "host", "127.0.0.1");
      const certFixture = issueTailnetCert(serveDir);

      const serveStdout = await runUntilOutput(
        ["serve"],
        "oppi://connect?",
        serveWithTailscale(serveDir, connectedTailscaleEnv(serveDir, tailnetHost, certFixture)),
        60_000,
      );

      const strippedServe = stripAnsi(serveStdout);
      expect(strippedServe).not.toContain("First run — TLS mode set to");
      expect(readTlsMode(serveDir)).toBe("self-signed");
      expect(decodeConnectInvite(serveStdout).tlsCertFingerprint).toMatch(/^sha256:/);
    } finally {
      rmSync(serveDir, { recursive: true, force: true });
    }
  }, 90_000);

  it("preserves disabled TLS for a trusted private-HTTP reverse proxy on first serve", async () => {
    const serveDir = makeTempDir("oppi-cli-serve-proxy-tls-");

    try {
      const freePort = await getFreePort();
      setCliConfig(serveDir, "host", "127.0.0.1");
      setCliConfig(serveDir, "port", String(freePort));
      setCliConfig(serveDir, "tls", '{"mode":"disabled"}');
      setCliConfig(serveDir, "publicUrl", "https://oppi.example.com");
      setCliConfig(serveDir, "proxy.trustedPeers", '["127.0.0.1/32","::1/128"]');
      expect(readTlsMode(serveDir)).toBe("disabled");

      const serveStdout = await runUntilOutput(
        ["serve"],
        "oppi://connect?",
        { OPPI_DATA_DIR: serveDir, ...TERMINAL_STDOUT_ENV },
        60_000,
      );

      const strippedServe = stripAnsi(serveStdout);
      expect(strippedServe).not.toContain("First run — TLS mode set to self-signed");
      expect(strippedServe).toContain("First run — owner token generated");
      expect(strippedServe).toContain("Public:    https://oppi.example.com");
      expect(strippedServe).toContain(
        `Listener:  http://127.0.0.1:${freePort} (tls.mode=disabled)`,
      );
      expect(strippedServe).toContain("Proxy:     trustedPeers 127.0.0.1, ::1");
      expect(strippedServe).toContain("Scan this QR code in Oppi:");
      expect(strippedServe).not.toContain("✓ Paired");
      expect(strippedServe).not.toContain("Waiting for connections...");
      expect(strippedServe).not.toContain("Cert pin:");

      const invite = decodeConnectInvite(serveStdout);
      expect(invite).toMatchObject({
        host: "oppi.example.com",
        port: 443,
        scheme: "https",
      });
      expect(invite.tlsCertFingerprint).toBeUndefined();
      expect(readTlsMode(serveDir)).toBe("disabled");
    } finally {
      rmSync(serveDir, { recursive: true, force: true });
    }
  }, 90_000);

  it("does not preserve disabled TLS when publicUrl is set without trustedPeers", async () => {
    const serveDir = makeTempDir("oppi-cli-serve-publicurl-tls-");

    try {
      const freePort = await getFreePort();
      setCliConfig(serveDir, "host", "127.0.0.1");
      setCliConfig(serveDir, "port", String(freePort));
      setCliConfig(serveDir, "tls", '{"mode":"disabled"}');
      setCliConfig(serveDir, "publicUrl", "https://oppi.example.com");
      expect(readTlsMode(serveDir)).toBe("disabled");

      const serveStdout = await runUntilOutput(
        ["serve"],
        "oppi://connect?",
        serveWithTailscale(serveDir, disconnectedTailscaleEnv(serveDir)),
        60_000,
      );

      const strippedServe = stripAnsi(serveStdout);
      expect(strippedServe).toContain("First run — TLS mode set to self-signed");
      expect(strippedServe).toContain("Public:    https://oppi.example.com");
      expect(strippedServe).toContain(
        `Listener:  https://127.0.0.1:${freePort} (tls.mode=self-signed)`,
      );
      expect(strippedServe).not.toContain("Proxy:     trustedPeers");
      expect(strippedServe).not.toContain("✓ Paired");

      const invite = decodeConnectInvite(serveStdout);
      expect(invite).toMatchObject({
        host: "oppi.example.com",
        port: 443,
        scheme: "https",
      });
      expect(readTlsMode(serveDir)).toBe("self-signed");
    } finally {
      rmSync(serveDir, { recursive: true, force: true });
    }
  }, 90_000);

  it("doctor on Linux skips the LaunchAgent check instead of aborting on a missing launchctl", () => {
    const linuxDir = makeTempDir("oppi-cli-doctor-linux-");
    try {
      // A Linux host: no launchd, and any launchctl on PATH fails as "command not found" (127).
      const bin = join(linuxDir, "bin");
      mkdirSync(bin);
      writeFileSync(join(bin, "launchctl"), "#!/bin/sh\nexit 127\n", { mode: 0o755 });
      const { stdout, stderr } = run(["doctor"], {
        OPPI_DATA_DIR: join(linuxDir, "data"),
        PATH: `${bin}:${process.env.PATH ?? ""}`,
        NODE_OPTIONS:
          "--import=data:text/javascript,Object.defineProperty(process,'platform',{value:'linux'})",
      });
      const out = stripAnsi(stdout + stderr);
      expect(out).toContain("Oppi CLI:");
      expect(out).not.toContain("Fatal error");
      expect(out).not.toContain("LaunchAgent");
    } finally {
      rmSync(linuxDir, { recursive: true, force: true });
    }
  });

  it("doctor on a never-served host reports TLS as not chosen, not as disabled", () => {
    const freshDir = makeTempDir("oppi-cli-doctor-fresh-");
    try {
      const { stdout } = run(["doctor"], { OPPI_DATA_DIR: freshDir });
      const out = stripAnsi(stdout);
      expect(out).toContain("TLS not chosen yet");
      expect(out).not.toContain("TLS disabled while binding");
    } finally {
      rmSync(freshDir, { recursive: true, force: true });
    }
  });

  it("doctor treats publicUrl without trustedPeers as undecided TLS, as the next serve does", () => {
    const publicDir = makeTempDir("oppi-cli-doctor-publicurl-");
    try {
      writeFileSync(
        join(publicDir, "config.json"),
        JSON.stringify({ host: "0.0.0.0", publicUrl: "https://oppi.example.com" }),
      );
      const { stdout } = run(["doctor"], { OPPI_DATA_DIR: publicDir });
      const out = stripAnsi(stdout);
      expect(out).toContain("TLS not chosen yet");
      expect(out).not.toContain("TLS disabled while binding");
    } finally {
      rmSync(publicDir, { recursive: true, force: true });
    }
  });

  it("doctor keeps the TLS-disabled warning once the host has an owner token", () => {
    const pairedDir = makeTempDir("oppi-cli-doctor-paired-");
    try {
      writeFileSync(
        join(pairedDir, "config.json"),
        JSON.stringify({ host: "0.0.0.0", token: "sk_doctor_paired", tls: { mode: "disabled" } }),
      );
      const { stdout } = run(["doctor"], { OPPI_DATA_DIR: pairedDir });
      expect(stripAnsi(stdout)).toContain("TLS disabled while binding to 0.0.0.0");
    } finally {
      rmSync(pairedDir, { recursive: true, force: true });
    }
  });
});
