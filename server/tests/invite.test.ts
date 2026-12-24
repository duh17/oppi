import { createHash, createPublicKey, generateKeyPairSync, verify } from "node:crypto";
import { writeFileSync } from "node:fs";
import { join } from "node:path";

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { TAILSCALE_SAAS_SUFFIXES } from "../src/tailnet-names.js";
import { makeTempDir } from "./harness/temp-dir.js";

const {
  mockEnsureIdentityMaterial,
  mockIdentityConfigForDataDir,
  mockPrepareTlsForServer,
  mockReadCertificateFingerprint,
  mockReadValidTailnetDnsName,
  mockResolveTlsConfig,
  mockValidateTailscaleMaterial,
  mockLookUpHostNames,
  mockGetLocalIp,
  mockGetTailscaleIp,
} = vi.hoisted(() => ({
  mockLookUpHostNames: vi.fn(),
  mockGetLocalIp: vi.fn(),
  mockGetTailscaleIp: vi.fn(),
  mockEnsureIdentityMaterial: vi.fn(),
  mockIdentityConfigForDataDir: vi.fn(),
  mockPrepareTlsForServer: vi.fn(),
  mockReadCertificateFingerprint: vi.fn(),
  mockReadValidTailnetDnsName: vi.fn(),
  mockResolveTlsConfig: vi.fn(),
  mockValidateTailscaleMaterial: vi.fn(),
}));

vi.mock("../src/shared/security.js", () => ({
  ensureIdentityMaterial: (...args: unknown[]) => mockEnsureIdentityMaterial(...args),
  identityConfigForDataDir: (...args: unknown[]) => mockIdentityConfigForDataDir(...args),
}));

vi.mock("../src/tls.js", () => ({
  prepareTlsForServer: (...args: unknown[]) => mockPrepareTlsForServer(...args),
  readCertificateFingerprint: (...args: unknown[]) => mockReadCertificateFingerprint(...args),
  readValidTailnetDnsName: (...args: unknown[]) => mockReadValidTailnetDnsName(...args),
  resolveTlsConfig: (...args: unknown[]) => mockResolveTlsConfig(...args),
  validateTailscaleMaterial: (...args: unknown[]) => mockValidateTailscaleMaterial(...args),
}));

vi.mock("../src/cli/status.js", () => ({
  getLocalHostname: () => null,
  getLocalIp: () => mockGetLocalIp(),
  getTailscaleIp: () => mockGetTailscaleIp(),
  lookUpHostNames: () => mockLookUpHostNames(),
}));

import {
  deviceHostForPlugins,
  generateInvite,
  pairingHostSteps,
  resolveInviteHost,
  serveDeviceHostToPlugins,
} from "../src/invite.js";
import type { Storage } from "../src/storage.js";

function fingerprintForPublicKeyRaw(publicKeyRaw: string): string {
  const raw = Buffer.from(publicKeyRaw, "base64url");
  const digest = createHash("sha256").update(raw).digest("base64url");
  return `sha256:${digest}`;
}

function makeIdentity() {
  const { privateKey, publicKey } = generateKeyPairSync("ed25519");
  const privateKeyPem = privateKey.export({ type: "pkcs8", format: "pem" }).toString();
  const publicKeyPem = publicKey.export({ type: "spki", format: "pem" }).toString();
  const jwk = publicKey.export({ format: "jwk" }) as { x: string };
  const publicKeyRaw = jwk.x;
  return {
    keyId: "srv-default",
    algorithm: "ed25519" as const,
    privateKeyPem,
    publicKeyPem,
    publicKeyRaw,
    fingerprint: fingerprintForPublicKeyRaw(publicKeyRaw),
  };
}

function makeStorage(config: {
  port: number;
  host: string;
  tls?: { mode?: "disabled" | "self-signed" | "tailscale" | "manual" };
  publicUrl?: string;
  pairingTokenExpiresAt?: number;
  paired?: boolean;
}) {
  return {
    getConfig: vi.fn(() => config),
    isPaired: vi.fn(() => config.paired === true),
    ensurePaired: vi.fn(() => "server-token"),
    getDataDir: vi.fn(() => "/tmp/oppi-test"),
    issuePairingToken: vi.fn((ttlMs?: number) => {
      config.pairingTokenExpiresAt = Date.now() + (ttlMs ?? 90_000);
      return `pair-${ttlMs ?? 90_000}`;
    }),
  } as unknown as Pick<
    Storage,
    "getConfig" | "isPaired" | "ensurePaired" | "getDataDir" | "issuePairingToken"
  >;
}

function decodeInvite(urlString: string) {
  const url = new URL(urlString);
  const invite = url.searchParams.get("invite");
  expect(invite).toBeTruthy();

  const envelope = JSON.parse(Buffer.from(invite!, "base64url").toString("utf-8")) as {
    v: number;
    alg?: string;
    signedPayload: string;
    publicKey: string;
    signature: string;
  };
  const signedPayloadJson = Buffer.from(envelope.signedPayload, "base64url").toString("utf-8");
  const signedPayload = JSON.parse(signedPayloadJson) as Record<string, unknown>;

  return { envelope, signedPayloadJson, signedPayload };
}

/** Point OPPI_TAILSCALE_BIN at a fake whose `status --json` prints `status` (else it is stopped). */
function useFakeTailscale(status?: object): void {
  const bin = join(makeTempDir("oppi-invite-tailscale-"), "tailscale");
  const statusBranch = status
    ? `if [ "$1" = "status" ]; then\n  cat <<'EOF'\n${JSON.stringify(status)}\nEOF\n  exit 0\nfi\n`
    : "";
  writeFileSync(bin, `#!/bin/sh\n${statusBranch}echo stopped >&2\nexit 1\n`, { mode: 0o755 });
  process.env.OPPI_TAILSCALE_BIN = bin;
}

function headscaleStatus(magicDNSEnabled: boolean): object {
  return {
    Self: { DNSName: magicDNSEnabled ? "mac.oppi.test." : "mac." },
    CurrentTailnet: {
      Name: "oppi.test",
      MagicDNSSuffix: "oppi.test",
      MagicDNSEnabled: magicDNSEnabled,
    },
  };
}

describe("generateInvite", () => {
  const previousTailscaleBin = process.env.OPPI_TAILSCALE_BIN;

  afterEach(() => {
    if (previousTailscaleBin === undefined) delete process.env.OPPI_TAILSCALE_BIN;
    else process.env.OPPI_TAILSCALE_BIN = previousTailscaleBin;
  });

  beforeEach(() => {
    vi.clearAllMocks();
    useFakeTailscale();
    mockIdentityConfigForDataDir.mockReturnValue({ keyId: "srv-default" });
    mockPrepareTlsForServer.mockReturnValue({ enabled: false, mode: "disabled" });
    mockReadCertificateFingerprint.mockReturnValue("sha256:cert-fingerprint");
    mockReadValidTailnetDnsName.mockReturnValue("cert-host.tail00000.ts.net");
    mockResolveTlsConfig.mockReturnValue({
      enabled: true,
      mode: "tailscale",
      certPath: "/tmp/oppi-test/tls/tailscale/server.crt",
      keyPath: "/tmp/oppi-test/tls/tailscale/server.key",
    });
    mockValidateTailscaleMaterial.mockReturnValue("cert-host.tail00000.ts.net");
    mockEnsureIdentityMaterial.mockReturnValue(makeIdentity());
  });

  it("names the exact Tailscale and same-Wi-Fi steps when no host can be named", () => {
    const storage = makeStorage({ port: 7777, host: "0.0.0.0" });
    const attempt = () =>
      generateInvite(
        storage as Storage,
        () => null,
        () => "unused",
      );

    expect(attempt).toThrowError(/^Could not determine pairing host\. Tailscale is not connected/);
    expect(attempt).toThrowError(
      /oppi config set tls\.mode tailscale && oppi server restart, then oppi pair/,
    );
    expect(attempt).toThrowError(/https:\/\/login\.tailscale\.com\/admin\/dns/);
    expect(attempt).toThrowError(
      /Or pair over the same Wi-Fi: oppi config set host 0\.0\.0\.0 && oppi server restart, then oppi pair/,
    );
  });

  it("names the Tailscale-TLS switch when the tailnet has HTTPS certificates on", () => {
    useFakeTailscale({
      Self: { DNSName: "mac.tail00000.ts.net." },
      CertDomains: ["mac.tail00000.ts.net"],
    });
    const storage = makeStorage({ port: 7777, host: "0.0.0.0", tls: { mode: "self-signed" } });

    expect(() =>
      generateInvite(
        storage as Storage,
        () => null,
        () => "unused",
      ),
    ).toThrowError(
      "Could not determine pairing host. Tailscale HTTPS certificates are available. " +
        "Run: oppi config set tls.mode tailscale && oppi server restart, then oppi pair. " +
        "Or pair over the same Wi-Fi: oppi config set host 0.0.0.0 && oppi server restart, then oppi pair. " +
        "If you run oppi serve in a terminal, restart it instead of oppi server restart.",
    );
  });

  it("warns a paired host that every device pairs again, and offers the Tailscale VPN app", () => {
    useFakeTailscale({
      Self: { DNSName: "mac.tail00000.ts.net." },
      CertDomains: ["mac.tail00000.ts.net"],
    });
    mockGetTailscaleIp.mockReturnValue("100.64.0.7");
    const storage = makeStorage({
      port: 7777,
      host: "0.0.0.0",
      tls: { mode: "self-signed" },
      paired: true,
    });

    expect(() =>
      generateInvite(
        storage as Storage,
        () => null,
        () => "unused",
      ),
    ).toThrowError(
      "Tailscale HTTPS certificates are available. " +
        "Run: oppi config set tls.mode tailscale && oppi server restart, then oppi pair. " +
        "Switching to Tailscale HTTPS means every paired device must pair again. " +
        "To keep the current address, pair through the Tailscale VPN app: oppi pair --host 100.64.0.7. " +
        "Or pair over the same Wi-Fi: oppi config set host 0.0.0.0 && oppi server restart, then oppi pair. " +
        "If you run oppi serve in a terminal, restart it instead of oppi server restart.",
    );
  });

  it("keeps re-pair warnings out of an unpaired host's steps", () => {
    expect(
      pairingHostSteps({ tailnetUp: true, tailnetHttps: true, tailscaleIp: "100.64.0.7" }),
    ).not.toContain("pair again");
    expect(pairingHostSteps({ tailnetUp: true, tailnetHttps: true, paired: true })).toContain(
      "oppi pair --host <tailscale-ip>",
    );
  });

  it("recovers the pairing hostname from an existing Tailnet certificate SAN", () => {
    const storage = makeStorage({
      port: 7777,
      host: "0.0.0.0",
      tls: { mode: "tailscale" },
    });
    mockPrepareTlsForServer.mockReturnValue({
      enabled: true,
      mode: "tailscale",
      certPath: "/tmp/oppi-test/tls/tailscale/server.crt",
    });

    const invite = generateInvite(
      storage as Storage,
      () => null,
      (host) => host.split(".")[0] ?? host,
    );

    expect(invite.host).toBe("cert-host.tail00000.ts.net");
    expect(invite.scheme).toBe("https");
    expect(mockReadValidTailnetDnsName).toHaveBeenCalledWith(
      "/tmp/oppi-test/tls/tailscale/server.crt",
      TAILSCALE_SAAS_SUFFIXES,
    );
    expect(mockPrepareTlsForServer).toHaveBeenCalledWith(
      expect.anything(),
      "/tmp/oppi-test",
      expect.objectContaining({
        additionalHosts: ["cert-host.tail00000.ts.net", "0.0.0.0"],
      }),
    );
  });

  it("fails with renewal guidance when discovery and existing certificate recovery fail", () => {
    const storage = makeStorage({
      port: 7777,
      host: "0.0.0.0",
      tls: { mode: "tailscale" },
    });
    mockReadValidTailnetDnsName.mockImplementation(() => {
      throw new Error("Tailscale TLS certificate is expired: /tmp/server.crt");
    });

    expect(() =>
      generateInvite(
        storage as Storage,
        () => null,
        () => "unused",
      ),
    ).toThrowError(/Could not determine pairing host.*certificate is expired.*Start Tailscale/);
    expect(mockPrepareTlsForServer).not.toHaveBeenCalled();
  });

  it("rejects non-tailnet hosts in tailscale TLS mode before TLS setup", () => {
    const storage = makeStorage({
      port: 7777,
      host: "0.0.0.0",
      tls: { mode: "tailscale" },
    });

    expect(() =>
      generateInvite(
        storage as Storage,
        () => "example.local",
        () => "unused",
      ),
    ).toThrow();
    expect(mockPrepareTlsForServer).not.toHaveBeenCalled();
    expect((storage as Storage).issuePairingToken).not.toHaveBeenCalled();
  });

  it.each(["self-signed", "manual"] as const)(
    "rejects a *.ts.net host in %s TLS mode, where iOS ATS would refuse the pinned leaf",
    (mode) => {
      const storage = makeStorage({ port: 7777, host: "0.0.0.0", tls: { mode } });

      expect(() =>
        generateInvite(
          storage as Storage,
          () => "my-server.tail00000.ts.net",
          () => "unused",
        ),
      ).toThrowError(/requires tls\.mode=tailscale.*oppi config set tls\.mode tailscale/);
      expect(mockPrepareTlsForServer).not.toHaveBeenCalled();
      expect((storage as Storage).issuePairingToken).not.toHaveBeenCalled();
    },
  );

  it("generates a signed https invite with trimmed requested name and cert pin", () => {
    const storage = makeStorage({
      port: 7777,
      host: "0.0.0.0",
      tls: { mode: "self-signed" },
    });
    const identity = makeIdentity();
    mockEnsureIdentityMaterial.mockReturnValue(identity);
    mockPrepareTlsForServer.mockReturnValue({
      enabled: true,
      mode: "self-signed",
      certPath: "/tmp/server.crt",
    });

    const invite = generateInvite(
      storage as Storage,
      () => "server.local",
      () => "Fallback Label",
      { requestedName: "  My Work Mac  ", pairingTokenTtlMs: 12_345 },
    );

    expect(invite).toMatchObject({
      host: "server.local",
      port: 7777,
      scheme: "https",
      name: "My Work Mac",
      pairingToken: "pair-12345",
      fingerprint: identity.fingerprint,
      tlsCertFingerprint: "sha256:cert-fingerprint",
    });
    expect(new Date(invite.expiresAt).getTime()).toBe(storage.getConfig().pairingTokenExpiresAt);
    expect((storage as Storage).ensurePaired).toHaveBeenCalledOnce();
    expect((storage as Storage).issuePairingToken).toHaveBeenCalledWith(12_345, undefined);
    expect(mockReadCertificateFingerprint).toHaveBeenCalledWith("/tmp/server.crt");
    expect(mockIdentityConfigForDataDir).toHaveBeenCalledWith("/tmp/oppi-test");

    const { envelope, signedPayload, signedPayloadJson } = decodeInvite(invite.inviteURL);
    expect(envelope.v).toBe(3);
    expect(envelope.publicKey).toBe(identity.publicKeyRaw);
    expect(signedPayload).toMatchObject({
      v: 3,
      host: "server.local",
      port: 7777,
      scheme: "https",
      token: "",
      pairingToken: "pair-12345",
      name: "My Work Mac",
      tlsCertFingerprint: "sha256:cert-fingerprint",
      fingerprint: identity.fingerprint,
    });
    expect(
      verify(
        null,
        Buffer.from(signedPayloadJson, "utf-8"),
        createPublicKey(identity.publicKeyPem),
        Buffer.from(envelope.signature, "base64url"),
      ),
    ).toBe(true);
  });

  it("omits a rotating leaf cert pin for tailscale invites and uses the short host label", () => {
    const storage = makeStorage({
      port: 7777,
      host: "0.0.0.0",
      tls: { mode: "tailscale" },
    });

    mockPrepareTlsForServer.mockReturnValue({
      enabled: true,
      mode: "tailscale",
      certPath: "/tmp/tailscale.crt",
    });

    const invite = generateInvite(
      storage as Storage,
      () => "my-server.tail00000.ts.net",
      () => "Tailnet Mac",
      { requestedName: "   " },
    );

    expect(invite.scheme).toBe("https");
    expect(invite.name).toBe("Tailnet Mac");
    expect(invite.tlsCertFingerprint).toBeUndefined();
    expect((storage as Storage).issuePairingToken).toHaveBeenCalledWith(90_000, undefined);
    expect(mockReadCertificateFingerprint).not.toHaveBeenCalled();

    const { signedPayload } = decodeInvite(invite.inviteURL);
    expect(signedPayload).toMatchObject({
      host: "my-server.tail00000.ts.net",
      scheme: "https",
      name: "Tailnet Mac",
      pairingToken: "pair-90000",
    });
    expect(signedPayload.tlsCertFingerprint).toBeUndefined();
  });

  it("advertises publicUrl host/port/scheme and omits the origin leaf pin", () => {
    const storage = makeStorage({
      port: 7750,
      host: "127.0.0.1",
      tls: { mode: "disabled" },
      publicUrl: "https://oppi.example.com/",
    });

    const invite = generateInvite(
      storage as Storage,
      () => "should-not-be-used.local",
      () => "Fallback",
    );

    expect(invite).toMatchObject({
      host: "oppi.example.com",
      port: 443,
      scheme: "https",
    });
    expect(invite.tlsCertFingerprint).toBeUndefined();
    expect(mockPrepareTlsForServer).not.toHaveBeenCalled();
    expect(mockReadCertificateFingerprint).not.toHaveBeenCalled();

    const { signedPayload } = decodeInvite(invite.inviteURL);
    expect(signedPayload).toMatchObject({
      host: "oppi.example.com",
      port: 443,
      scheme: "https",
      fingerprint: invite.fingerprint,
    });
    expect(signedPayload.tlsCertFingerprint).toBeUndefined();
  });

  it("advertises a custom public port from publicUrl", () => {
    const storage = makeStorage({
      port: 7750,
      host: "127.0.0.1",
      publicUrl: "https://oppi.example.com:8443",
    });
    const invite = generateInvite(
      storage as Storage,
      () => "unused",
      () => "unused",
    );
    expect(invite.port).toBe(8443);
    expect(invite.host).toBe("oppi.example.com");
  });

  it("rejects a host override that conflicts with publicUrl", () => {
    const storage = makeStorage({
      port: 7750,
      host: "127.0.0.1",
      publicUrl: "https://oppi.example.com",
    });
    expect(() =>
      generateInvite(
        storage as Storage,
        () => "other.example.com",
        () => "unused",
        { hostOverride: "other.example.com" },
      ),
    ).toThrow(/conflicts with publicUrl/);
    expect(mockPrepareTlsForServer).not.toHaveBeenCalled();
  });

  it("can ignore publicUrl so same-user Tailscale invites advertise the MagicDNS host", () => {
    const storage = makeStorage({
      port: 7749,
      host: "127.0.0.1",
      tls: { mode: "tailscale" },
      publicUrl: "https://oppi.example.com",
    });
    mockPrepareTlsForServer.mockReturnValue({
      enabled: true,
      mode: "tailscale",
      certPath: "/tmp/tailscale.crt",
    });

    const invite = generateInvite(
      storage as Storage,
      (override) => override ?? null,
      (host) => host,
      {
        hostOverride: "mac-studio.tail1234.ts.net",
        ignorePublicUrl: true,
        pairingTokenTtlMs: 90_000,
      },
    );

    expect(invite.host).toBe("mac-studio.tail1234.ts.net");
    expect(invite.port).toBe(7749);
    expect(invite.scheme).toBe("https");
    expect(invite.tlsCertFingerprint).toBeUndefined();
    expect((storage as Storage).issuePairingToken).toHaveBeenCalledWith(90_000, undefined);
  });

  it("skipRenewal validates existing tailscale material without prepareTlsForServer", () => {
    const storage = makeStorage({
      port: 7749,
      host: "127.0.0.1",
      tls: { mode: "tailscale" },
    });

    const invite = generateInvite(
      storage as Storage,
      (override) => override ?? null,
      (host) => host,
      {
        hostOverride: "mac-studio.tail1234.ts.net",
        skipRenewal: true,
        pairingTokenTtlMs: 90_000,
      },
    );

    expect(invite).toMatchObject({
      host: "mac-studio.tail1234.ts.net",
      port: 7749,
      scheme: "https",
      pairingToken: "pair-90000",
    });
    expect(invite.tlsCertFingerprint).toBeUndefined();
    expect(mockPrepareTlsForServer).not.toHaveBeenCalled();
    expect(mockValidateTailscaleMaterial).toHaveBeenCalledWith(
      expect.objectContaining({
        mode: "tailscale",
        certPath: "/tmp/oppi-test/tls/tailscale/server.crt",
        keyPath: "/tmp/oppi-test/tls/tailscale/server.key",
      }),
      TAILSCALE_SAAS_SUFFIXES,
      "mac-studio.tail1234.ts.net",
    );
    expect((storage as Storage).issuePairingToken).toHaveBeenCalledWith(90_000, undefined);
  });

  it("skipRenewal throws when existing tailscale material is missing or invalid", () => {
    mockValidateTailscaleMaterial.mockImplementation(() => {
      throw new Error("Tailscale TLS certificate not found: /tmp/missing.crt");
    });
    const storage = makeStorage({
      port: 7749,
      host: "127.0.0.1",
      tls: { mode: "tailscale" },
    });

    expect(() =>
      generateInvite(
        storage as Storage,
        () => "mac-studio.tail1234.ts.net",
        () => "unused",
        { skipRenewal: true },
      ),
    ).toThrow(/certificate not found/);
    expect(mockPrepareTlsForServer).not.toHaveBeenCalled();
    expect((storage as Storage).issuePairingToken).not.toHaveBeenCalled();
  });

  describe("on a Headscale tailnet (mac.oppi.test)", () => {
    const headscaleSuffixes = [...TAILSCALE_SAAS_SUFFIXES, ".oppi.test"];

    it("recovers the pairing host from a certificate SAN under the learned suffix", () => {
      useFakeTailscale(headscaleStatus(true));
      mockReadValidTailnetDnsName.mockReturnValue("mac.oppi.test");
      mockPrepareTlsForServer.mockReturnValue({
        enabled: true,
        mode: "tailscale",
        certPath: "/tmp/oppi-test/tls/tailscale/server.crt",
      });
      const storage = makeStorage({ port: 7777, host: "0.0.0.0", tls: { mode: "tailscale" } });

      const invite = generateInvite(
        storage as Storage,
        () => null,
        (host) => host,
      );

      expect(mockReadValidTailnetDnsName).toHaveBeenCalledWith(
        "/tmp/oppi-test/tls/tailscale/server.crt",
        headscaleSuffixes,
      );
      expect(invite.host).toBe("mac.oppi.test");
      expect(invite.tlsCertFingerprint).toBeUndefined();
    });

    it("accepts the MagicDNS name in tailscale TLS mode, like a *.ts.net host", () => {
      useFakeTailscale(headscaleStatus(true));
      const storage = makeStorage({ port: 7749, host: "127.0.0.1", tls: { mode: "tailscale" } });

      const invite = generateInvite(
        storage as Storage,
        (override) => override ?? null,
        (host) => host,
        { hostOverride: "mac.oppi.test", skipRenewal: true },
      );

      expect(invite).toMatchObject({ host: "mac.oppi.test", scheme: "https" });
      expect(invite.tlsCertFingerprint).toBeUndefined();
      expect(mockValidateTailscaleMaterial).toHaveBeenCalledWith(
        expect.objectContaining({ mode: "tailscale" }),
        headscaleSuffixes,
        "mac.oppi.test",
      );
    });

    it("refuses the name in tailscale TLS mode when MagicDNS is off", () => {
      useFakeTailscale(headscaleStatus(false));
      const storage = makeStorage({ port: 7749, host: "127.0.0.1", tls: { mode: "tailscale" } });

      expect(() =>
        generateInvite(
          storage as Storage,
          () => "mac.oppi.test",
          () => "unused",
        ),
      ).toThrow();
      expect((storage as Storage).issuePairingToken).not.toHaveBeenCalled();
    });

    it.each(["self-signed", "manual"] as const)(
      "keeps the pinned %s invite rules for the name",
      (mode) => {
        useFakeTailscale(headscaleStatus(true));
        mockPrepareTlsForServer.mockReturnValue({
          enabled: true,
          mode,
          certPath: "/tmp/server.crt",
        });
        const storage = makeStorage({ port: 7777, host: "0.0.0.0", tls: { mode } });

        const invite = generateInvite(
          storage as Storage,
          () => "mac.oppi.test",
          (host) => host,
        );

        expect(invite).toMatchObject({
          host: "mac.oppi.test",
          scheme: "https",
          tlsCertFingerprint: "sha256:cert-fingerprint",
        });
      },
    );
  });
});

describe("the host an implicit invite names", () => {
  const previousTailscaleBin = process.env.OPPI_TAILSCALE_BIN;

  beforeEach(() => {
    vi.clearAllMocks();
    useFakeTailscale();
    mockGetLocalIp.mockReturnValue("192.168.1.20");
  });

  afterEach(() => {
    if (previousTailscaleBin === undefined) delete process.env.OPPI_TAILSCALE_BIN;
    else process.env.OPPI_TAILSCALE_BIN = previousTailscaleBin;
  });

  it("refuses a default-bind invite without Tailscale TLS, instead of the 100.x IP", () => {
    // The app routes tailnet names through its in-app node and refuses IP
    // literals, so a 100.x invite cannot pair. Only an explicit host can.
    for (const tls of [undefined, { mode: "self-signed" }, { mode: "manual" }] as const) {
      expect(resolveInviteHost({ port: 7777, ...(tls ? { tls } : {}) })).toBeNull();
    }
    expect(resolveInviteHost({ port: 7777, host: "0.0.0.0" })).toBe("192.168.1.20");
    expect(resolveInviteHost({ port: 7777 }, "phone.example.com")).toBe("phone.example.com");
  });

  it("keeps a publicUrl and names the MagicDNS name in tailscale TLS mode", () => {
    expect(resolveInviteHost({ port: 7777, publicUrl: "https://oppi.example.com" })).toBe(
      "oppi.example.com",
    );

    useFakeTailscale({ Self: { DNSName: "mac.tail00000.ts.net." } });
    expect(resolveInviteHost({ port: 7777, tls: { mode: "tailscale" } })).toBe(
      "mac.tail00000.ts.net",
    );
  });
});

describe("the host a device reaches this server at, for plugins", () => {
  type Config = Parameters<typeof serveDeviceHostToPlugins>[0] extends (() => infer C) | undefined
    ? C
    : never;
  const names = {
    tailscaleHostname: "mac.tail0.ts.net",
    tailscaleIp: "100.64.0.7",
    localHostname: "Mac-Studio.local",
  };

  beforeEach(() => {
    vi.clearAllMocks();
    mockLookUpHostNames.mockResolvedValue(names);
    mockGetLocalIp.mockReturnValue("192.168.1.20");
  });

  it("is the invite's host: publicUrl first, without looking anything up", async () => {
    serveDeviceHostToPlugins(() => ({ publicUrl: "https://oppi.example.com" }) as Config);
    expect(await deviceHostForPlugins()).toBe("oppi.example.com");
    expect(mockLookUpHostNames).not.toHaveBeenCalled();
  });

  it("follows the TLS mode and the bind, as the invite does", async () => {
    serveDeviceHostToPlugins(() => ({ tls: { mode: "tailscale" } }) as Config);
    expect(await deviceHostForPlugins()).toBe("mac.tail0.ts.net");
    // Default listeners serve Tailscale, not the local network.
    serveDeviceHostToPlugins(() => ({}) as Config);
    expect(await deviceHostForPlugins()).toBe("100.64.0.7");
    // An explicit bind serves the local network: its name first.
    serveDeviceHostToPlugins(() => ({ host: "0.0.0.0" }) as Config);
    expect(await deviceHostForPlugins()).toBe("Mac-Studio.local");
  });

  it("draws without a host while a slow lookup runs, and names it once the lookup answers", async () => {
    let answer!: (found: typeof names) => void;
    mockLookUpHostNames.mockReturnValue(new Promise((resolve) => (answer = resolve)));
    serveDeviceHostToPlugins(() => ({}) as Config);
    expect(await deviceHostForPlugins()).toBeUndefined();
    answer(names);
    expect(await deviceHostForPlugins()).toBe("100.64.0.7");
    expect(mockLookUpHostNames).toHaveBeenCalledTimes(1);
  });

  it("names nothing when the server cannot, or outside a server", async () => {
    mockLookUpHostNames.mockResolvedValue({
      tailscaleHostname: null,
      tailscaleIp: null,
      localHostname: null,
    });
    serveDeviceHostToPlugins(() => ({}) as Config);
    expect(await deviceHostForPlugins()).toBeUndefined();
    serveDeviceHostToPlugins(undefined);
    expect(await deviceHostForPlugins()).toBeUndefined();
  });
});
