import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import type { IncomingMessage, ServerResponse } from "node:http";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { Readable } from "node:stream";
import { afterEach, describe, expect, it, vi } from "vitest";
import { ModelRuntime } from "@earendil-works/pi-coding-agent";
import { cmdVault } from "../src/cli/commands/vault.js";
import { localApiRequest } from "../src/cli/local-api-client.js";
import { captureCliOutput } from "../src/cli/output.js";
import { runCli } from "../src/cli/runner.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { createIdentityRoutes } from "../src/routes/identity.js";
import { RouteHandler } from "../src/routes/index.js";
import { apiRouteSpecs } from "../src/routes/registry.js";
import type { RouteContext } from "../src/routes/types.js";
import { credentialVaultFlagOn } from "../src/settings/config-settings.js";
import { Storage } from "../src/storage.js";
import {
  CREDENTIAL_VAULT_FLAG_OFF_MESSAGE,
  credentialVaultServerEnabled,
} from "../src/vault/feature.js";
import { testVaultPaths, type VaultPaths } from "../src/vault/paths.js";
import { resolveModelRuntimeOptions } from "../src/vault/runtime.js";
import { readVaultStatus } from "../src/vault/status.js";
import {
  makeResponse,
  makeRouteSessions,
  makeUnconfiguredVoiceBackendHealth,
} from "./harness/route-test-helpers.js";

const productionPathsOverride = vi.hoisted(() => ({
  current: null as VaultPaths | null,
}));

vi.mock("../src/vault/paths.js", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../src/vault/paths.js")>();
  return {
    ...actual,
    productionVaultPaths: () =>
      productionPathsOverride.current ?? actual.productionVaultPaths(),
  };
});

vi.mock("../src/cli/local-api-client.js", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../src/cli/local-api-client.js")>();
  return { ...actual, localApiRequest: vi.fn() };
});

const localApiRequestMock = vi.mocked(localApiRequest);
const dirs: string[] = [];

afterEach(() => {
  productionPathsOverride.current = null;
  localApiRequestMock.mockReset();
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

function makeTemp(prefix: string): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  dirs.push(dir);
  return dir;
}

function makePaths(root: string): VaultPaths {
  return testVaultPaths(join(root, "vault"));
}

function installMarker(paths: VaultPaths): void {
  mkdirSync(dirname(paths.markerPath), { recursive: true });
  writeFileSync(paths.markerPath, "installed\n");
}

function mockResponse(): {
  res: ServerResponse;
  status: () => number;
  body: () => Record<string, unknown>;
} {
  let status = 200;
  let raw = "";
  const res = {
    req: { method: "GET", headers: {} },
    writeHead(code: number) {
      status = code;
      return this;
    },
    end(chunk?: string | Buffer) {
      if (chunk) raw += chunk.toString();
    },
  } as unknown as ServerResponse;
  return {
    res,
    status: () => status,
    body: () => JSON.parse(raw) as Record<string, unknown>,
  };
}

function request(body?: unknown): IncomingMessage {
  const payload = body === undefined ? "" : JSON.stringify(body);
  const req = Readable.from(payload ? [Buffer.from(payload, "utf8")] : []) as IncomingMessage;
  req.method = "POST";
  req.headers = { "content-type": "application/json" };
  return req;
}

describe("experimental credential vault flag", () => {
  it("defaults off and validates experimental.credentialVault as a boolean", () => {
    const dir = makeTemp("vault-flag-config-");
    expect(credentialVaultFlagOn(Storage.getDefaultConfig(dir))).toBe(false);
    expect(Storage.getDefaultConfig(dir).experimental?.credentialVault).toBeUndefined();

    for (const credentialVault of [true, false]) {
      const result = Storage.validateConfig(
        { ...Storage.getDefaultConfig(dir), experimental: { credentialVault } },
        dir,
        true,
      );
      expect(result.valid).toBe(true);
      expect(result.config?.experimental?.credentialVault).toBe(credentialVault);
    }

    for (const credentialVault of ["true", 1, null, {}]) {
      const result = Storage.validateConfig(
        { ...Storage.getDefaultConfig(dir), experimental: { credentialVault } },
        dir,
        true,
      );
      expect(result.valid).toBe(false);
      expect(result.errors).toContain("config.experimental.credentialVault: expected boolean");
    }
  });

  it("sets experimental.credentialVault through oppi config set with a restart hint", async () => {
    const dataDir = makeTemp("vault-flag-cli-config-");
    const options = { dataDir, captureHuman: true, forceJson: true } as const;
    const key = "experimental.credentialVault";

    const before = await runCli(["config", "get", key], options);
    expect(before.ok).toBe(false);
    expect(before.error?.message).toContain("unset");
    const set = await runCli(["config", "set", key, "true"], options);
    expect(set.ok).toBe(true);
    expect(set.json).toMatchObject({
      ok: true,
      data: {
        key,
        value: true,
        restartHint: "Restart the Oppi server for this change to take effect.",
      },
    });
    expect(credentialVaultFlagOn({ experimental: { credentialVault: true } })).toBe(true);
    expect((await runCli(["config", "get", key], options)).json).toMatchObject({
      ok: true,
      data: { key, value: true },
    });
    expect((await runCli(["config", "set", key, "maybe"], options)).ok).toBe(false);
  });

  it("runs no broker or combined store with the flag off and no marker; standard auth.json still works", async () => {
    const root = makeTemp("vault-flag-standard-");
    const paths = makePaths(root);
    const authPath = join(root, "agent", "auth.json");
    const modelsPath = join(root, "agent", "models.json");
    mkdirSync(dirname(authPath), { recursive: true });
    writeFileSync(
      authPath,
      JSON.stringify({ anthropic: { type: "api_key", key: "sk-ant-api03-FLAGOFF0123456789" } }),
    );

    expect(credentialVaultServerEnabled({}, paths)).toBe(false);
    expect(credentialVaultServerEnabled({ experimental: { credentialVault: false } }, paths)).toBe(
      false,
    );
    expect(credentialVaultServerEnabled({ experimental: { credentialVault: true } }, paths)).toBe(
      true,
    );

    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    expect(resolved.vault).toBeUndefined();
    expect(resolved.options).toEqual({ authPath, modelsPath });
    const runtime = await ModelRuntime.create(resolved.options);
    expect((await runtime.getAuth("anthropic"))?.auth.apiKey).toBe(
      "sk-ant-api03-FLAGOFF0123456789",
    );
  });

  it("keeps vault mode and fails closed with the marker present even when the flag is off or removed", async () => {
    const root = makeTemp("vault-flag-marker-");
    const paths = makePaths(root);
    const authPath = join(root, "agent", "auth.json");
    const modelsPath = join(root, "agent", "models.json");
    installMarker(paths);

    const offConfig = { experimental: { credentialVault: false } };
    expect(credentialVaultServerEnabled(offConfig, paths)).toBe(true);
    expect(credentialVaultServerEnabled({}, paths)).toBe(true);

    const resolved = resolveModelRuntimeOptions({
      authPath,
      modelsPath,
      vault: { paths, testMode: true },
    });
    expect(resolved.vault?.mode).toBe("vault");
    await expect(resolved.vault!.credentials.read("anthropic")).rejects.toThrow(
      "Credential vault unavailable",
    );

    const status = await readVaultStatus({ vault: resolved.vault! });
    expect(status.mode).toBe("vault");
    expect(status.available).toBe(false);
    expect(status.error).toBe("Credential vault unavailable");

    // Status still reports the installed vault through the central route gate even though the
    // flag is off.
    const handler = new RouteHandler({
      credentialVaultEnabled: credentialVaultServerEnabled(offConfig, paths),
      vaultStatus: async () => status,
      sessions: { ...makeRouteSessions(), durableOnly: false },
    } as unknown as RouteContext);
    const response = mockResponse();
    await handler.dispatch(
      "GET",
      "/vault/status",
      new URL("http://localhost/vault/status"),
      request(),
      response.res,
      { kind: "owner" },
    );
    expect(response.status()).toBe(200);
    expect(response.body()).toMatchObject({
      mode: "vault",
      available: false,
      error: "Credential vault unavailable",
    });
  });

  it("keeps oppi vault status working with the marker present and the flag off", async () => {
    const root = makeTemp("vault-flag-cli-marker-");
    const paths = makePaths(root);
    installMarker(paths);
    productionPathsOverride.current = paths;
    const offConfig = { experimental: { credentialVault: false } };
    expect(credentialVaultServerEnabled(offConfig)).toBe(true);

    const status = {
      mode: "vault",
      available: false,
      error: "Credential vault unavailable",
      providers: [],
      routes: [],
      waitingRoutes: [],
    };
    localApiRequestMock.mockResolvedValueOnce(status);
    const connection = {
      getConfig: () => offConfig,
      getToken: () => "sk_test",
      getDataDir: () => root,
    };
    const captured = await captureCliOutput(() =>
      cmdVault(connection, "status", [], { json: "true" }),
    );
    expect(captured.exitCode).toBe(0);
    expect(localApiRequestMock).toHaveBeenCalledTimes(1);
    expect(localApiRequestMock.mock.calls[0]?.[1]).toBe("/vault/status");
    expect(JSON.parse(captured.stdout)).toMatchObject({
      ok: true,
      data: { vault: { mode: "vault", error: "Credential vault unavailable" } },
    });
  });

  it("advertises capabilities.credentialVault while the flag is on or the marker is present", async () => {
    async function capabilities(config: Record<string, unknown>, credentialVaultEnabled: boolean) {
      const ctx = {
        storage: {
          getConfig: () => ({ configVersion: 2, ...config }),
          listWorkspaces: () => [],
          listSessions: () => [],
        },
        credentialVaultEnabled,
        sessions: { durableSessionsAvailable: () => false, pluginViews: async () => undefined },
        sessionRuntimes: { getActiveSessionIds: () => new Set() },
        skillRegistry: { list: () => [] },
        getModelCatalog: () => [],
        voiceBackendHealth: makeUnconfiguredVoiceBackendHealth(),
        serverStartedAt: Date.now(),
        serverVersion: "test",
        piVersion: "test",
      } as unknown as RouteContext;
      const res = makeResponse();
      await createIdentityRoutes(
        ctx,
        createRouteHelpers(),
      )({
        method: "GET",
        path: "/server/info",
        url: new URL("http://localhost/server/info"),
        req: {} as never,
        res: res as never,
      });
      expect(res.statusCode).toBe(200);
      return (JSON.parse(res.body) as { capabilities: Record<string, unknown> }).capabilities;
    }

    const cleanPaths = makePaths(makeTemp("vault-flag-capability-clean-"));
    const markerPaths = makePaths(makeTemp("vault-flag-capability-marker-"));
    installMarker(markerPaths);
    const offConfig = { experimental: { credentialVault: false } };
    const onConfig = { experimental: { credentialVault: true } };

    expect(await capabilities({}, credentialVaultServerEnabled({}, cleanPaths))).not.toHaveProperty(
      "credentialVault",
    );
    expect(
      await capabilities(offConfig, credentialVaultServerEnabled(offConfig, cleanPaths)),
    ).not.toHaveProperty("credentialVault");
    expect(
      await capabilities(onConfig, credentialVaultServerEnabled(onConfig, cleanPaths)),
    ).toMatchObject({ credentialVault: { version: 1 } });
    expect(
      await capabilities(offConfig, credentialVaultServerEnabled(offConfig, markerPaths)),
    ).toMatchObject({ credentialVault: { version: 1 } });
  });

  it("refuses every registered /vault/* route with the flag off and never touches vault state", async () => {
    const vaultRows = apiRouteSpecs.filter((route) => route.path.startsWith("/vault/"));
    expect(vaultRows.map((route) => `${route.method} ${route.path}`)).toEqual(
      expect.arrayContaining([
        "GET /vault/status",
        "GET /vault/broker-key",
        "POST /vault/approvers/candidates",
        "GET /vault/approvals",
        "POST /vault/approvals/route",
        "POST /vault/sealed-put",
        "POST /vault/approvals/approve",
        "POST /vault/routes/remove",
      ]),
    );

    const vaultStatus = vi.fn(async () => {
      throw new Error("status must not be read with the flag off");
    });
    const relayCall = (name: string) =>
      vi.fn(async () => {
        throw new Error(`${name} must not run with the flag off`);
      });
    const vaultRelay = {
      brokerKey: relayCall("brokerKey"),
      enrollCandidate: relayCall("enrollCandidate"),
      approvals: relayCall("approvals"),
      requestRouteApproval: relayCall("requestRouteApproval"),
      sealedPut: relayCall("sealedPut"),
      approve: relayCall("approve"),
      removeRoute: relayCall("removeRoute"),
    };
    const ctx = {
      credentialVaultEnabled: false,
      vaultStatus,
      vaultRelay,
      sessions: { ...makeRouteSessions(), durableOnly: false },
    } as unknown as RouteContext;

    const handler = new RouteHandler(ctx);
    for (const row of vaultRows) {
      const path = row.path.replace(/\{[^}]+\}/g, "placeholder");
      const req = request();
      const response = mockResponse();
      await handler.dispatch(
        row.method,
        path,
        new URL(`http://localhost${path}`),
        req,
        response.res,
        { kind: "owner" },
      );
      expect(response.status(), `${row.method} ${row.path}`).toBe(404);
      expect(response.body()).toEqual({ error: CREDENTIAL_VAULT_FLAG_OFF_MESSAGE });
    }


    expect(vaultStatus).not.toHaveBeenCalled();
    for (const call of Object.values(vaultRelay)) expect(call).not.toHaveBeenCalled();
  });

  it("refuses every oppi vault subcommand with one line naming the flag", async () => {
    const dataDir = makeTemp("vault-flag-cli-");
    const connection = {
      getConfig: () => ({}),
      getToken: () => "sk_test",
      getDataDir: () => dataDir,
    };
    const cases: Array<[string | undefined, string[], Record<string, string>]> = [
      ["status", [], {}],
      [undefined, [], {}],
      ["enable", [], { package: "/tmp/OppiVault.pkg" }],
      ["disable", [], {}],
      ["disable", [], { "restore-credentials": "true" }],
      ["route", ["list"], {}],
      [
        "route",
        ["add"],
        {
          provider: "anthropic",
          origin: "https://gateway.example.com",
          path: "/v1/messages",
          methods: "POST",
          "credential-header": "x-api-key",
          reason: "local gateway",
        },
      ],
      ["route", ["remove"], { provider: "anthropic" }],
      ["approver", ["list"], {}],
      ["approver", ["add"], {}],
      ["approver", ["remove"], {}],
      ["unknown", [], {}],
    ];

    for (const [action, positional, flags] of cases) {
      const captured = await captureCliOutput(() =>
        cmdVault(connection, action, positional, { ...flags, json: "true" }),
      );
      expect(captured.exitCode, action ?? "default").toBe(1);
      const parsed = JSON.parse(captured.stdout) as {
        ok: boolean;
        error: { message: string };
      };
      expect(parsed.ok).toBe(false);
      expect(parsed.error.message).toBe(CREDENTIAL_VAULT_FLAG_OFF_MESSAGE);
      expect(parsed.error.message).not.toContain("/usr/bin/sudo");
      expect(parsed.error.message).not.toContain("oppi-vault-admin");
    }

    const human = await captureCliOutput(
      () => cmdVault(connection, "status", [], { json: "true" }),
      { includeHuman: true },
    );
    expect(human.exitCode).toBe(1);
    expect(human.humanStdout).toContain(CREDENTIAL_VAULT_FLAG_OFF_MESSAGE);
    expect(human.humanStdout.trim().split("\n")).toHaveLength(1);

    const viaRunner = await runCli(["vault", "status"], {
      dataDir,
      captureHuman: true,
      forceJson: true,
    });
    expect(viaRunner.ok).toBe(false);
    expect(viaRunner.error?.message).toBe(CREDENTIAL_VAULT_FLAG_OFF_MESSAGE);
    expect(viaRunner.humanOutput).toContain(CREDENTIAL_VAULT_FLAG_OFF_MESSAGE);
  });
});
