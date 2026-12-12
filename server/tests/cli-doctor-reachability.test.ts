/**
 * `oppi doctor` names when no address a phone can use exists. The app routes
 * Tailscale names, never IP literals, through its in-app node, so a default
 * bind without Tailscale HTTPS TLS or a publicUrl cannot pair.
 */
import { execFileSync } from "node:child_process";
import { generateKeyPairSync } from "node:crypto";
import { mkdirSync, rmSync } from "node:fs";
import { join } from "node:path";

import { describe, expect, it } from "vitest";

import { Storage } from "../src/storage.js";
import { cliSpawnEnv, CLI } from "./harness/cli-process.js";
import {
  connectedTailscaleEnv,
  generateDoctorCertificate,
  stripAnsi,
} from "./harness/cli-test-env.js";
import { makeTempDir } from "./harness/temp-dir.js";

function doctor(dir: string, env: Record<string, string> = {}): { out: string; exitCode: number } {
  const root = join(dir, "home");
  mkdirSync(join(root, "agent"), { recursive: true });
  try {
    const stdout = execFileSync("node", [CLI, "doctor"], {
      encoding: "utf-8",
      timeout: 30_000,
      env: {
        ...cliSpawnEnv(),
        OPPI_DATA_DIR: dir,
        HOME: root,
        PI_CODING_AGENT_DIR: join(root, "agent"),
        ...env,
      },
    });
    return { out: stripAnsi(stdout), exitCode: 0 };
  } catch (err: unknown) {
    const failure = err as { stdout?: string; status?: number };
    return { out: stripAnsi(failure.stdout ?? ""), exitCode: failure.status ?? 1 };
  }
}

/** A config with the owner token paired setup leaves, plus `extra`. */
function prepare(dir: string, extra: Record<string, unknown> = {}): void {
  const storage = new Storage(dir);
  storage.ensurePaired();
  storage.mutateConfig(() => extra as never);
}

function enroll(dir: string): void {
  const storage = new Storage(dir);
  const { publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const enrollment = storage.enrollViaPairing(storage.issuePairingToken(), {
    publicKey: publicKey.export({ format: "jwk" }),
    name: "Phone",
  });
  if (!enrollment) throw new Error("pairing failed");
}

describe("doctor phone reachability", () => {
  it("fails a default bind without Tailscale TLS or publicUrl, naming the exact steps", () => {
    const dir = makeTempDir("oppi-doctor-reach-");
    try {
      prepare(dir);
      const result = doctor(dir);

      expect(result.exitCode).toBe(1);
      expect(result.out).toContain("no address a phone can use");
      expect(result.out).toContain("https://login.tailscale.com/admin/dns");
      expect(result.out).toContain(
        "oppi config set tls.mode tailscale && oppi server restart, then oppi pair",
      );
      expect(result.out).toContain(
        "oppi config set host 0.0.0.0 && oppi server restart, then oppi pair",
      );
    } finally {
      rmTempDir(dir);
    }
  });

  it("warns instead of failing when devices are paired and no automatic invite address exists", () => {
    const dir = makeTempDir("oppi-doctor-reach-paired-");
    try {
      prepare(dir);
      enroll(dir);

      // Phones already paired at 100.x through the Tailscale VPN app keep working,
      // even though no automatic invite can name an address the app can route.
      const result = doctor(dir, connectedTailscaleEnv(dir, "node.tail00000.ts.net"));
      expect(result.exitCode).toBe(0);
      expect(result.out).toContain(
        "paired devices keep their address; pairing a new device needs one step",
      );
      expect(result.out).toContain("every paired device must pair again");
      expect(result.out).toContain("oppi pair --host 100.64.0.1");
    } finally {
      rmTempDir(dir);
    }
  });

  it("does not claim a tailnet name on a loopback bind", () => {
    const dir = makeTempDir("oppi-doctor-reach-loopback-");
    const tailnetHost = "node.tail00000.ts.net";
    try {
      const certDir = join(dir, "issued");
      mkdirSync(certDir, { recursive: true });
      const certPath = join(certDir, "server.crt");
      const keyPath = join(certDir, "server.key");
      generateDoctorCertificate(certPath, keyPath, tailnetHost);
      prepare(dir, { host: "127.0.0.1", tls: { mode: "tailscale", certPath, keyPath } });

      const result = doctor(dir, connectedTailscaleEnv(dir, tailnetHost));
      expect(result.out).not.toContain(`phones reach this server at https://${tailnetHost}`);
      expect(result.exitCode).toBe(1);
      expect(result.out).toContain("no address a phone can use");
      // Tailscale is running: "start Tailscale" would name the wrong fix, and the
      // mode is already tailscale, so the config command would be a no-op.
      expect(result.out).toContain(
        `no address a phone can use: remove host or set it to 0.0.0.0, then oppi server restart; or oppi pair --host ${tailnetHost}`,
      );
      expect(result.out).not.toContain("Start Tailscale to obtain a certificate");
      expect(result.out).not.toContain("oppi config set tls.mode tailscale");
    } finally {
      rmTempDir(dir);
    }
  });

  it("points at the TLS check when the Tailscale certificate does not match", () => {
    const dir = makeTempDir("oppi-doctor-reach-bad-cert-");
    const tailnetHost = "node.tail00000.ts.net";
    try {
      const certDir = join(dir, "issued");
      mkdirSync(certDir, { recursive: true });
      const certPath = join(certDir, "server.crt");
      const keyPath = join(certDir, "server.key");
      generateDoctorCertificate(certPath, keyPath, "other.tail00000.ts.net");
      prepare(dir, { tls: { mode: "tailscale", certPath, keyPath } });

      const result = doctor(dir, connectedTailscaleEnv(dir, tailnetHost));
      expect(result.exitCode).toBe(1);
      expect(result.out).toContain("Tailscale TLS material is unusable");
      expect(result.out).toContain(
        "no address a phone can use: the Tailscale certificate above is unusable; fix the TLS check above",
      );
      expect(result.out).not.toContain("oppi config set tls.mode tailscale");
    } finally {
      rmTempDir(dir);
    }
  });

  it("passes a local-network bind and a publicUrl", () => {
    const lan = makeTempDir("oppi-doctor-reach-lan-");
    const publicDir = makeTempDir("oppi-doctor-reach-public-");
    try {
      prepare(lan, { host: "0.0.0.0" });
      const lanResult = doctor(lan);
      expect(lanResult.out).toContain("phones on the same network reach this server at");
      expect(lanResult.out).not.toContain("no address a phone can use");

      prepare(publicDir, { publicUrl: "https://oppi.example.com" });
      const publicResult = doctor(publicDir);
      expect(publicResult.out).not.toContain("no address a phone can use");
    } finally {
      rmTempDir(lan);
      rmTempDir(publicDir);
    }
  });

  it("passes the MagicDNS name with valid Tailscale TLS, and fails it while Tailscale is down", () => {
    const dir = makeTempDir("oppi-doctor-reach-tailscale-");
    const tailnetHost = "node.tail00000.ts.net";
    try {
      const certDir = join(dir, "issued");
      mkdirSync(certDir, { recursive: true });
      const certPath = join(certDir, "server.crt");
      const keyPath = join(certDir, "server.key");
      generateDoctorCertificate(certPath, keyPath, tailnetHost);
      prepare(dir, { tls: { mode: "tailscale", certPath, keyPath } });

      const connected = doctor(dir, connectedTailscaleEnv(dir, tailnetHost));
      expect(connected.out).toContain(`phones reach this server at https://${tailnetHost}:`);
      expect(connected.out).not.toContain("no address a phone can use");

      // The certificate is still valid, but no phone resolves the name without the tailnet.
      const stopped = doctor(dir);
      expect(stopped.exitCode).toBe(1);
      expect(stopped.out).toContain(
        "no address a phone can use: Start Tailscale to obtain a certificate, or pass --host <this machine's MagicDNS name>",
      );
    } finally {
      rmTempDir(dir);
    }
  });

  it("tells an existing Tailscale TLS server to start Tailscale, not to set the mode again", () => {
    const dir = makeTempDir("oppi-doctor-reach-tailscale-paired-down-");
    const tailnetHost = "node.tail00000.ts.net";
    try {
      const certDir = join(dir, "issued");
      mkdirSync(certDir, { recursive: true });
      const certPath = join(certDir, "server.crt");
      const keyPath = join(certDir, "server.key");
      generateDoctorCertificate(certPath, keyPath, tailnetHost);
      prepare(dir, { tls: { mode: "tailscale", certPath, keyPath } });
      enroll(dir);

      // Tailscale stopped: the mode is right and the devices keep their address.
      const result = doctor(dir);
      expect(result.exitCode).toBe(0);
      expect(result.out).toContain(
        "Start Tailscale to obtain a certificate, or pass --host <this machine's MagicDNS name>",
      );
      expect(result.out).not.toContain("oppi config set tls.mode tailscale");
      expect(result.out).not.toContain("must pair again");
    } finally {
      rmTempDir(dir);
    }
  });
});

function rmTempDir(dir: string): void {
  rmSync(dir, { recursive: true, force: true });
}
