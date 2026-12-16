import { describe, expect, it } from "vitest";
import { mkdtempSync, rmSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { Storage } from "../src/storage.js";
import { validateStartupSecurityConfig } from "../src/network-listeners.js";
import { Server } from "../src/server.js";

describe("startup security validation", () => {
  it("fails non-loopback bind when token is missing", () => {
    const config = Storage.getDefaultConfig("/tmp/oppi-startup-security-no-token");
    config.host = "0.0.0.0";
    config.token = undefined;

    const error = validateStartupSecurityConfig(config);
    expect(error).toContain("Cannot bind to 0.0.0.0 without a token configured");
  });

  it("allows loopback bind without token", () => {
    const config = Storage.getDefaultConfig("/tmp/oppi-startup-security-loopback");
    config.host = "127.0.0.1";
    config.token = undefined;

    const error = validateStartupSecurityConfig(config);
    expect(error).toBeNull();
  });

  it("allows non-loopback bind with token and TLS", () => {
    const config = Storage.getDefaultConfig("/tmp/oppi-startup-security-token");
    config.host = "0.0.0.0";
    config.token = "sk_test_token";
    config.tls = { mode: "self-signed" };

    const error = validateStartupSecurityConfig(config);
    expect(error).toBeNull();
  });

  it("fails non-loopback HTTP unless explicitly allowed", () => {
    const config = Storage.getDefaultConfig("/tmp/oppi-startup-security-http");
    config.host = "0.0.0.0";
    config.token = "sk_test_token";
    config.tls = { mode: "disabled" };

    const error = validateStartupSecurityConfig(config);
    expect(error).toContain("Cannot bind to 0.0.0.0 with TLS disabled");
  });

  it("allows non-loopback HTTP when publicUrl and trustedPeers are set", () => {
    const config = Storage.getDefaultConfig("/tmp/oppi-startup-security-proxy");
    config.host = "0.0.0.0";
    config.token = "sk_test_token";
    config.tls = { mode: "disabled" };
    config.publicUrl = "https://oppi.example.com";
    config.proxy = { trustedPeers: ["10.0.10.25/32"] };

    const error = validateStartupSecurityConfig(config);
    expect(error).toBeNull();
  });

  it("allows non-loopback HTTP only with the explicit escape hatch", () => {
    const config = Storage.getDefaultConfig("/tmp/oppi-startup-security-http-explicit");
    config.host = "0.0.0.0";
    config.token = "sk_test_token";
    config.tls = { mode: "disabled", allowInsecureNetworkHttp: true };

    const error = validateStartupSecurityConfig(config);
    expect(error).toBeNull();
  });
});

describe("server.start hard bind guard", () => {
  it("throws before startup when non-loopback bind has no token", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "oppi-startup-hard-bind-"));

    try {
      const storage = new Storage(dataDir);
      storage.mutateConfig(() => ({ host: "0.0.0.0", token: undefined }));

      const server = new Server(storage);
      await expect(server.start()).rejects.toThrow(
        "Cannot bind to 0.0.0.0 without a token configured",
      );
    } finally {
      rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("throws before startup when non-loopback bind disables TLS without opt-in", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "oppi-startup-hard-http-"));

    try {
      const storage = new Storage(dataDir);
      storage.mutateConfig(() => ({
        host: "0.0.0.0",
        token: "sk_test_token",
        tls: { mode: "disabled" },
      }));

      const server = new Server(storage);
      await expect(server.start()).rejects.toThrow("Cannot bind to 0.0.0.0 with TLS disabled");
    } finally {
      rmSync(dataDir, { recursive: true, force: true });
    }
  });
});
