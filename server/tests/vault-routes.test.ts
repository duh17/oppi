import { execFileSync } from "node:child_process";
import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { VaultCertificateAuthority } from "../src/vault/ca.js";
import { testVaultPaths, type VaultPaths } from "../src/vault/paths.js";
import {
  approvableRequest,
  approvalCommandFor,
  buildBuiltinRoutes,
  readAdminRoutes,
  routeMatches,
  validateAdminRoute,
  validateRouteMethods,
  validateRouteOrigin,
  validateRoutePathPrefix,
  writeAdminRoutes,
} from "../src/vault/routes.js";

const dirs: string[] = [];

function makePaths(): VaultPaths {
  const dir = mkdtempSync(join(tmpdir(), "vault-routes-"));
  dirs.push(dir);
  return testVaultPaths(join(dir, "vault"));
}

afterEach(() => {
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

describe("vault routes", () => {
  it("builds built-in routes from the pinned pi-ai catalog and named quota/voice endpoints", () => {
    const routes = buildBuiltinRoutes();
    expect(
      routes.some(
        (route) =>
          route.providerId === "anthropic" &&
          route.origin === "https://api.anthropic.com" &&
          route.pathPrefix === "/v1/messages" &&
          route.methods.includes("POST") &&
          route.channel === "built-in",
      ),
    ).toBe(true);
    expect(
      routes.some(
        (route) =>
          route.providerId === "openai-codex" &&
          route.origin === "https://chatgpt.com" &&
          route.pathPrefix === "/backend-api/codex/responses",
      ),
    ).toBe(true);
    expect(
      routes.some(
        (route) =>
          route.providerId === "openai-codex" &&
          route.pathPrefix === "/backend-api/wham/usage" &&
          route.methods.includes("GET"),
      ),
    ).toBe(true);
    expect(
      routes.some(
        (route) =>
          route.providerId === "xai" &&
          route.origin === "https://api.x.ai" &&
          route.pathPrefix === "/v1/realtime",
      ),
    ).toBe(true);
    expect(
      routes.some(
        (route) =>
          route.providerId === "xai" &&
          route.origin === "https://cli-chat-proxy.grok.com" &&
          route.pathPrefix === "/v1/billing",
      ),
    ).toBe(true);
    // Voice / STT / TTS built-in routes
    for (const [providerId, origin, pathPrefix] of [
      ["xai", "https://api.x.ai", "/v1/tts"],
      ["openai", "https://api.openai.com", "/v1/audio/speech"],
      ["openai", "https://api.openai.com", "/v1/audio/transcriptions"],
      ["openrouter", "https://openrouter.ai", "/api/v1/audio/transcriptions"],
    ] as const) {
      expect(
        routes.some(
          (route) =>
            route.providerId === providerId &&
            route.origin === origin &&
            route.pathPrefix === pathPrefix &&
            route.methods.includes("POST"),
        ),
        `${providerId} ${origin}${pathPrefix}`,
      ).toBe(true);
    }
    // OpenRouter key/credits quota endpoints
    for (const path of ["/api/v1/key", "/api/v1/credits"]) {
      const matched = routes.find((route) =>
        routeMatches(route, {
          providerId: "openrouter",
          origin: "https://openrouter.ai",
          method: "GET",
          path,
        }),
      );
      expect(matched?.reason, path).toBe("OpenRouter key quota");
      expect(matched?.channel, path).toBe("built-in");
      expect(matched?.credentialHeaders, path).toEqual(["authorization"]);
      expect(
        routes.some((route) =>
          routeMatches(route, {
            providerId: "openrouter",
            origin: "https://openrouter.ai",
            method: "POST",
            path,
          }),
        ),
        `POST ${path}`,
      ).toBe(false);
    }
    // No templated Cloudflare URLs with literal {VAR} or %7B...%7D
    expect(
      routes.some(
        (route) => /[{}]|%7[bd]/i.test(route.pathPrefix) || /[{}]|%7[bd]/i.test(route.origin),
      ),
    ).toBe(false);
  });

  it("validates route origins strictly", () => {
    expect(validateRouteOrigin("https://Example.COM/")).toBe("https://example.com");
    for (const bad of [
      "http://example.com",
      "https://1.2.3.4",
      "https://[::1]",
      "https://*.example.com",
      "https://user:pass@example.com",
      "https://example.com/v1",
      "https://example.com?x=1",
      "https://example.com:8443",
      "ftp://example.com",
    ]) {
      expect(() => validateRouteOrigin(bad), bad).toThrow();
    }
  });

  it("validates route paths and refuses sign-in, token and traversal paths", () => {
    expect(validateRoutePathPrefix("/v1/chat/completions")).toBe("/v1/chat/completions");
    expect(validateRoutePathPrefix("/api/v1/")).toBe("/api/v1/");
    for (const bad of [
      "v1/chat",
      "/../etc",
      "/%2e%2e/etc",
      "/a/./b",
      "/v1/chat?x=1",
      "/v1/chat#frag",
      "/v1/chat completions",
      "/v1/chat%5c",
      "/login/device/code",
      "/oauth2/token",
      "/v1/sign-in",
      "/v1/tokens",
      "/v1/\u009b2J",
      "/v1/a\u0085b",
      "/v1/caf\u00e9",
      "/v1/\u202emessages",
      "/v1/%C2%9B",
    ]) {
      expect(() => validateRoutePathPrefix(bad), JSON.stringify(bad)).toThrow();
    }
  });

  it("validates route methods", () => {
    expect(validateRouteMethods(["post", "POST", "get"])).toEqual(["POST", "GET"]);
    expect(() => validateRouteMethods([])).toThrow();
    expect(() => validateRouteMethods(["CONNECT"])).toThrow();
  });

  it("round-trips admin routes through the root-owned routes file and ignores non-admin channels", () => {
    const paths = makePaths();
    const route = validateAdminRoute({
      providerId: "anthropic",
      origin: "https://gateway.example.com",
      pathPrefix: "/v1/messages",
      methods: ["POST"],
      reason: "local gateway",
      credentialHeaders: ["authorization"],
      allowPrivate: true,
    });
    expect(route.channel).toBe("admin-cli");
    expect(typeof route.approvedAt).toBe("number");
    writeAdminRoutes(paths, [route]);
    expect(readAdminRoutes(paths)).toEqual([route]);

    writeFileSync(
      paths.routesPath,
      JSON.stringify({
        version: 1,
        routes: [
          { ...route, channel: "copilot-token" },
          { ...route, channel: "built-in" },
          { ...route, pathPrefix: "/login" },
          // An approval that names no credential header, or one the vault does not know.
          { ...route, credentialHeaders: undefined },
          { ...route, credentialHeaders: ["x-evil"] },
        ],
      }),
    );
    expect(readAdminRoutes(paths)).toEqual([]);
  });

  it("matches method, host, provider and path-prefix boundaries", () => {
    const route = validateAdminRoute({
      providerId: "anthropic",
      origin: "https://api.anthropic.com",
      pathPrefix: "/v1/messages",
      methods: ["POST"],
      reason: "test",
      credentialHeaders: ["authorization"],
    });
    expect(
      routeMatches(route, {
        providerId: "anthropic",
        origin: "https://API.anthropic.com",
        method: "post",
        path: "/v1/messages?beta=true",
      }),
    ).toBe(true);
    expect(
      routeMatches(route, {
        providerId: "anthropic",
        origin: "https://api.anthropic.com",
        method: "GET",
        path: "/v1/messages",
      }),
    ).toBe(false);
    expect(
      routeMatches(route, {
        providerId: "openai",
        origin: "https://api.anthropic.com",
        method: "POST",
        path: "/v1/messages",
      }),
    ).toBe(false);
    expect(
      routeMatches(route, {
        providerId: "anthropic",
        origin: "https://api.anthropic.com",
        method: "POST",
        path: "/v1/messagesx",
      }),
    ).toBe(false);
    // Exact path routes never match subpaths unless the route ends with "/"
    expect(
      routeMatches(route, {
        providerId: "anthropic",
        origin: "https://api.anthropic.com",
        method: "POST",
        path: "/v1/messages/extra",
      }),
    ).toBe(false);

    const prefix = { ...route, pathPrefix: "/v1/models/" };
    expect(
      routeMatches(prefix, {
        providerId: "anthropic",
        origin: "https://api.anthropic.com",
        method: "POST",
        path: "/v1/models/foo/bar",
      }),
    ).toBe(true);
    expect(
      routeMatches(prefix, {
        providerId: "anthropic",
        origin: "https://api.anthropic.com",
        method: "POST",
        path: "/v1/modelsx/foo",
      }),
    ).toBe(false);
    // Traversal, encoded traversal, empty segments, backslash, fragment, and DEL are all refused
    for (const traversal of [
      "/v1/messages/../organizations/api_keys",
      "/v1/models/../organizations/api_keys",
      "/v1/models/%2e%2e/organizations/api_keys",
      "/v1/models/%2E%2E/organizations/api_keys",
      "/v1/models/%252e%252e/organizations/api_keys",
      "/v1/models/a%2fb",
      "/v1/models/a%5cb",
      "/v1/models/./foo",
      "/v1/models//foo",
      "/v1/models/foo\\bar",
      "/v1/models/foo#bar",
      "/v1/models/foo\u007fbar",
      "/v1/models/%zz",
    ]) {
      expect(
        routeMatches(prefix, {
          providerId: "anthropic",
          origin: "https://api.anthropic.com",
          method: "POST",
          path: traversal,
        }),
        traversal,
      ).toBe(false);
    }
  });

  it("builds an approval command a shell reads as exactly the approved words", () => {
    const dir = mkdtempSync(join(tmpdir(), "vault-approval-"));
    dirs.push(dir);
    const marker = join(dir, "pwned");
    // What the shell hands the admin binary when the owner pastes the command.
    const wordsOf = (command: string): string[] => {
      expect(command.startsWith("/usr/bin/sudo ")).toBe(true);
      const listed = command.replace(/^\/usr\/bin\/sudo /, "printf '%s\\0' ");
      return execFileSync("/bin/bash", ["-c", listed], { encoding: "utf8" })
        .split("\0")
        .slice(0, -1);
    };

    expect(
      wordsOf(
        approvalCommandFor({
          providerId: "anthropic",
          origin: "https://gateway.example.com",
          method: "post",
          path: "/v1/messages?x=1",
          credentialHeader: "x-api-key",
        }),
      ),
    ).toEqual([
      "/Library/Application Support/OppiVault/bin/oppi-vault-admin",
      "route",
      "add",
      "--provider",
      "anthropic",
      "--origin",
      "https://gateway.example.com",
      "--path",
      "/v1/messages",
      "--methods",
      "POST",
      "--credential-header",
      "x-api-key",
      "--reason",
      "approved for anthropic",
    ]);

    // A path that is a valid route prefix but full of shell syntax stays one literal word.
    const path = `/v1/$(id>${marker})/\`id>${marker}\`;'"`;
    const request = approvableRequest(
      {
        providerId: "anthropic",
        origin: "https://gateway.example.com",
        method: "POST",
        path,
        credentialHeader: "x-api-key",
      },
      new Set(["anthropic"]),
    );
    expect(request?.path).toBe(path);
    const words = wordsOf(approvalCommandFor(request!));
    expect(words[words.indexOf("--path") + 1]).toBe(path);
    expect(existsSync(marker)).toBe(false);
  });

  it("never guesses a wildcard path or credential header in an approval command", () => {
    for (const request of [
      { origin: "https://gateway.example.com" },
      { providerId: "anthropic", origin: "https://gateway.example.com", method: "POST" },
      {
        providerId: "anthropic",
        origin: "https://gateway.example.com",
        method: "POST",
        path: "/v1/messages",
      },
      {
        providerId: "anthropic",
        origin: "https://gateway.example.com",
        credentialHeader: "x-api-key",
      },
      {
        providerId: "anthropic",
        origin: "https://gateway.example.com",
        method: "POST",
        path: "/",
        credentialHeader: "x-api-key",
      },
    ]) {
      const command = approvalCommandFor(request);
      expect(command).not.toContain("route add");
      expect(command).not.toContain("--path /");
      expect(command).not.toContain("--credential-header");
      expect(command).toContain("No command suggested without guessing");
    }
  });

  it("keeps only what an approval may name from a refused request", () => {
    const known = new Set(["anthropic"]);
    const origin = "https://gateway.example.com";
    expect(
      approvableRequest({ providerId: "anthropic; sh -c id #", origin, method: "POST" }, known),
    ).toEqual({ origin, method: "POST" });
    expect(
      approvableRequest({ providerId: "anthropic", origin: "https://a$(id).com" }, known),
    ).toBeUndefined();
    expect(approvableRequest({ origin, method: "POST;id" }, known)).toBeUndefined();
    expect(
      approvableRequest({ origin, method: "POST", credentialHeader: "x-evil; id" }, known),
    ).toEqual({ origin, method: "POST" });
    expect(
      approvableRequest({ origin, method: "POST", credentialHeader: "x-api-key" }, known),
    ).toEqual({ origin, method: "POST", credentialHeader: "x-api-key" });
    expect(approvableRequest({ origin, path: "/oauth/token" }, known)).toBeUndefined();
    expect(approvableRequest({ origin, path: "/v1/../token" }, known)).toBeUndefined();
    // A C1 control such as CSI (U+009B) would reach the owner's terminal raw in the command.
    expect(approvableRequest({ origin, path: "/v1/\u009b2J" }, known)).toBeUndefined();
    expect(approvableRequest({ origin, path: "/v1/caf\u00e9" }, known)).toBeUndefined();
  });
});

describe("vault local CA", () => {
  it("constrains the CA to listed hosts and signs leaves only for them", () => {
    const paths = makePaths();
    const ca = new VaultCertificateAuthority(paths);
    ca.initialize();
    ca.syncPermittedHosts(["api.example.com"]);
    expect(() => ca.leafFor("evil.example.com")).toThrow(/not permitted/);
    const leaf = ca.leafFor("api.example.com");
    expect(leaf.cert).toContain("BEGIN CERTIFICATE");
    expect(leaf.key).toContain("PRIVATE KEY");

    const leafPath = join(paths.caDir, "test-leaf.pem");
    writeFileSync(leafPath, leaf.cert);
    const verified = execFileSync(
      "/usr/bin/openssl",
      ["verify", "-CAfile", paths.caCertPath, leafPath],
      { encoding: "utf8" },
    );
    expect(verified).toContain("OK");

    const before = ca.caCertificate();
    ca.syncPermittedHosts(["api.example.com", "other.example.com"]);
    expect(ca.caCertificate()).not.toBe(before);
    expect(() => ca.leafFor("api.example.com")).not.toThrow();

    // Verify X.509 Name Constraints include both IPv4 and IPv6 IP exclusions
    const caText = execFileSync(
      "/usr/bin/openssl",
      ["x509", "-in", paths.caCertPath, "-noout", "-text"],
      { encoding: "utf8" },
    );
    expect(caText).toContain("Permitted:");
    expect(caText).toContain("DNS:api.example.com");
    expect(caText).toContain("Excluded:");
    expect(caText).toContain("IP:0.0.0.0/0.0.0.0");
    expect(caText).toMatch(/IP:0:0:0:0:0:0:0:0\/0:0:0:0:0:0:0:0|IP:::\/::/);
  });

  it("renews leaf certificates after 24h and the CA certificate after 15d", () => {
    const paths = makePaths();
    let now = 1_700_000_000_000;
    const ca = new VaultCertificateAuthority(paths, { now: () => now });
    ca.initialize();
    ca.syncPermittedHosts(["api.example.com"]);

    const initialCa = ca.caCertificate();
    const initialLeaf = ca.leafFor("api.example.com");
    // Cached within 24h
    now += 12 * 60 * 60 * 1000;
    expect(ca.leafFor("api.example.com").cert).toBe(initialLeaf.cert);

    // Leaf renews after 24h
    now += 13 * 60 * 60 * 1000;
    const renewedLeaf = ca.leafFor("api.example.com");
    expect(renewedLeaf.cert).not.toBe(initialLeaf.cert);
    expect(ca.caCertificate()).toBe(initialCa);

    // CA renews after 15 days even when permitted host set is unchanged
    now += 15 * 24 * 60 * 60 * 1000;
    ca.syncPermittedHosts(["api.example.com"]);
    expect(ca.caCertificate()).not.toBe(initialCa);
    const leafAfterCaRenewal = ca.leafFor("api.example.com");
    expect(leafAfterCaRenewal.cert).not.toBe(renewedLeaf.cert);
  });
});
