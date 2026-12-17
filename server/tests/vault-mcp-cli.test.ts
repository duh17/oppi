import { execFile, execFileSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer as createHttpServer } from "node:http";
import { createServer as createHttpsServer } from "node:https";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { pathToFileURL } from "node:url";
import { afterEach, describe, expect, it } from "vitest";
import { McpCli, resolveVaultChildPreloadPath } from "../src/mcp-cli.js";
import { VaultBroker } from "../src/vault/broker.js";
import type { VaultChildGatewayConfig } from "../src/vault/gateway.js";
import { testVaultPaths, type VaultPaths } from "../src/vault/paths.js";
import { validateAdminRoute, writeAdminRoutes } from "../src/vault/routes.js";
import { resolveModelRuntimeOptions } from "../src/vault/runtime.js";

const dirs: string[] = [];
const cleanups: Array<() => Promise<void> | void> = [];

afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) {
    try {
      await cleanup();
    } catch {
      /* best effort */
    }
  }
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

function makeCert(): { key: string; cert: string } {
  const dir = mkdtempSync(join(tmpdir(), "vault-mcp-cert-"));
  dirs.push(dir);
  const keyPath = join(dir, "key.pem");
  const certPath = join(dir, "cert.pem");
  execFileSync(
    "/usr/bin/openssl",
    [
      "req",
      "-x509",
      "-newkey",
      "rsa:2048",
      "-nodes",
      "-keyout",
      keyPath,
      "-out",
      certPath,
      "-days",
      "1",
      "-subj",
      "/CN=mcp-upstream",
    ],
    { stdio: "ignore" },
  );
  return { key: readFileSync(keyPath, "utf8"), cert: readFileSync(certPath, "utf8") };
}

describe("vault-mode pi mcp child", () => {
  it("routes only placeholder-bearing requests through VaultProxy over the Unix socket and leaves non-vault MCP hosts direct", async () => {
    const dir = mkdtempSync(join(tmpdir(), "vault-mcp-live-"));
    dirs.push(dir);
    const paths: VaultPaths = testVaultPaths(join(dir, "vault"));
    mkdirSync(dirname(paths.markerPath), { recursive: true });
    writeFileSync(paths.markerPath, "installed\n");

    const vaultRequests: Array<{ auth?: string; url?: string }> = [];
    const httpsUpstream = createHttpsServer(makeCert(), (req, res) => {
      vaultRequests.push({ auth: req.headers.authorization, url: req.url });
      res.writeHead(200, { "Content-Type": "application/json", Connection: "close" });
      res.end('{"vault":true}');
    });
    await new Promise<void>((resolve) => httpsUpstream.listen(0, "127.0.0.1", resolve));
    cleanups.push(() => new Promise<void>((resolve) => httpsUpstream.close(() => resolve())));
    const httpsAddr = httpsUpstream.address();
    if (!httpsAddr || typeof httpsAddr === "string") throw new Error("https upstream did not bind");

    const directRequests: string[] = [];
    const plainUpstream = createHttpServer((req, res) => {
      directRequests.push(req.url ?? "");
      res.writeHead(200, { "Content-Type": "application/json", Connection: "close" });
      res.end('{"direct":true}');
    });
    await new Promise<void>((resolve) => plainUpstream.listen(0, "127.0.0.1", resolve));
    cleanups.push(() => new Promise<void>((resolve) => plainUpstream.close(() => resolve())));
    const plainAddr = plainUpstream.address();
    if (!plainAddr || typeof plainAddr === "string") throw new Error("plain upstream did not bind");

    const broker = new VaultBroker({
      paths,
      ownerUid: typeof process.getuid === "function" ? process.getuid() : 0,
      testMode: true,
      testInsecureUpstream: true,
      testUpstreamOverrides: {
        "mcp.example.com": { host: "127.0.0.1", port: httpsAddr.port },
      },
    });
    await broker.start();
    cleanups.push(() => broker.stop());

    const resolved = resolveModelRuntimeOptions({
      authPath: join(dir, "auth.json"),
      modelsPath: join(dir, "models.json"),
      vault: { paths, testMode: true },
    });
    const secret = "xai-MCPCHILDSECRET0123456789abcdef";
    await resolved.vault!.client.put("xai", { type: "api_key", key: secret });
    const fresh = await resolved.vault!.client.ensureFresh("xai");
    const placeholder = fresh?.type === "api_key" ? (fresh.key ?? "") : "";
    expect(placeholder).not.toBe(secret);

    writeAdminRoutes(paths, [
      validateAdminRoute({
        providerId: "xai",
        origin: "https://mcp.example.com",
        pathPrefix: "/mcp",
        methods: ["POST"],
        reason: "MCP server using xai auth.provider",
        credentialHeaders: ["authorization"],
      }),
    ]);

    const configPath = join(dir, "vault-child.json");
    const childConfig: VaultChildGatewayConfig = {
      paths,
      testMode: true,
      placeholders: [{ placeholder, providerId: "xai" }],
    };
    writeFileSync(configPath, JSON.stringify(childConfig), { mode: 0o600 });

    const scriptPath = join(dir, "child-probe.mjs");
    writeFileSync(
      scriptPath,
      [
        `const vaultRes = await fetch("https://mcp.example.com/mcp", {`,
        `  method: "POST",`,
        `  headers: { Authorization: "Bearer ${placeholder}", "Content-Type": "application/json" },`,
        `  body: '{"jsonrpc":"2.0","id":1}',`,
        `});`,
        `const directRes = await fetch("http://127.0.0.1:${plainAddr.port}/mcp", {`,
        `  method: "POST",`,
        `  headers: { Authorization: "Bearer local-non-vault-token" },`,
        `  body: '{"jsonrpc":"2.0","id":2}',`,
        `});`,
        `process.stdout.write(JSON.stringify({`,
        `  vaultStatus: vaultRes.status,`,
        `  vaultBody: await vaultRes.json(),`,
        `  directStatus: directRes.status,`,
        `  directBody: await directRes.json(),`,
        `  hasHttpProxy: Boolean(process.env.HTTP_PROXY || process.env.HTTPS_PROXY),`,
        `}));`,
      ].join("\n"),
    );

    const preloadPath = resolveVaultChildPreloadPath();
    const runtimeArgs = process.versions.bun
      ? ["--preload", preloadPath]
      : ["--import", pathToFileURL(preloadPath).href];

    const stdout = await new Promise<string>((resolve, reject) => {
      execFile(
        process.execPath,
        [...runtimeArgs, scriptPath],
        {
          env: {
            ...process.env,
            OPPI_VAULT_CHILD_CONFIG: configPath,
          },
          timeout: 15_000,
        },
        (error, out, err) => {
          if (error) reject(new Error(`${error.message}\n${err}`));
          else resolve(out);
        },
      );
    });

    const parsed = JSON.parse(stdout) as {
      vaultStatus: number;
      vaultBody: { vault: boolean };
      directStatus: number;
      directBody: { direct: boolean };
      hasHttpProxy: boolean;
    };
    expect(parsed.vaultStatus).toBe(200);
    expect(parsed.vaultBody).toEqual({ vault: true });
    expect(parsed.directStatus).toBe(200);
    expect(parsed.directBody).toEqual({ direct: true });
    expect(parsed.hasHttpProxy).toBe(false);
    expect(vaultRequests).toEqual([{ auth: `Bearer ${secret}`, url: "/mcp" }]);
    expect(directRequests).toEqual(["/mcp"]);
  });

  it("prepares a per-spawn placeholder auth.json preserving extension/managed entries, cleans up on exit, and fails closed on configError", async () => {
    const dir = mkdtempSync(join(tmpdir(), "vault-mcp-cli-"));
    dirs.push(dir);
    const paths: VaultPaths = testVaultPaths(join(dir, "vault"));
    const agentDir = join(dir, "agent");
    mkdirSync(agentDir, { recursive: true });
    writeFileSync(join(agentDir, "mcp.json"), '{"mcpServers":{}}\n');
    writeFileSync(
      join(agentDir, "auth.json"),
      `${JSON.stringify(
        {
          anthropic: { type: "api_key", key: "sk-ant-api03-REALKEY0123456789" },
          xai: { type: "api_key", key: "!printf managed-xai-key" },
          "custom-ext": { type: "api_key", key: "ext-literal-key" },
        },
        null,
        2,
      )}\n`,
    );
    mkdirSync(dirname(paths.markerPath), { recursive: true });
    writeFileSync(paths.markerPath, "installed\n");

    const broker = new VaultBroker({
      paths,
      ownerUid: typeof process.getuid === "function" ? process.getuid() : 0,
      testMode: true,
    });
    await broker.start();
    cleanups.push(() => broker.stop());

    const secret = "sk-ant-api03-CHILDSECRET0123456789";
    const resolved = resolveModelRuntimeOptions({
      authPath: join(agentDir, "auth.json"),
      modelsPath: join(agentDir, "models.json"),
      vault: { paths, testMode: true },
    });
    const vault = resolved.vault!;
    await vault.client.put("anthropic", { type: "api_key", key: secret });

    // 1. configError fails closed immediately without spawning
    const badCli = new McpCli(agentDir, undefined, {
      ...vault,
      configError: "Credential vault unavailable: installed vault config is missing",
    });
    cleanups.push(() => badCli.dispose());
    await expect(badCli.run(["list", "--json"], dir, { timeoutMs: 15_000 })).rejects.toMatchObject({
      status: 503,
    });

    // 2. Real `pi mcp list --json` runs with per-spawn temp agent dir, no HTTP_PROXY/NODE_EXTRA_CA_CERTS, and cleans up
    const cli = new McpCli(agentDir, undefined, vault);
    cleanups.push(() => cli.dispose());
    const prepared = await (
      cli as unknown as {
        prepareVaultSpawn(): Promise<{
          dir: string;
          env: Record<string, string>;
          runtimeArgs: string[];
        }>;
      }
    ).prepareVaultSpawn();
    try {
      expect(prepared.dir).not.toBe(agentDir);
      expect(prepared.env.PI_CODING_AGENT_DIR).toBe(prepared.dir);
      expect(prepared.env.OPPI_VAULT_CHILD_CONFIG).toBe(join(prepared.dir, "vault-child.json"));
      expect(prepared.env.HTTP_PROXY).toBeUndefined();
      expect(prepared.env.HTTPS_PROXY).toBeUndefined();
      expect(prepared.env.NODE_EXTRA_CA_CERTS).toBeUndefined();
      expect(prepared.runtimeArgs).toHaveLength(2);

      const childAuth = JSON.parse(readFileSync(join(prepared.dir, "auth.json"), "utf8")) as Record<
        string,
        { type: string; key?: string }
      >;
      expect(Object.keys(childAuth).sort()).toEqual(["anthropic", "custom-ext", "xai"]);
      expect(childAuth.anthropic?.key).toBeTruthy();
      expect(childAuth.anthropic?.key).not.toBe(secret);
      expect(childAuth.anthropic?.key).not.toBe("sk-ant-api03-REALKEY0123456789");
      expect(JSON.stringify(childAuth)).not.toContain(secret);
      expect(JSON.stringify(childAuth)).not.toContain("REALKEY0123456789");
      expect(childAuth.xai).toEqual({ type: "api_key", key: "!printf managed-xai-key" });
      expect(childAuth["custom-ext"]).toEqual({ type: "api_key", key: "ext-literal-key" });
      expect(readFileSync(join(prepared.dir, "mcp.json"), "utf8")).toBe('{"mcpServers":{}}\n');
    } finally {
      rmSync(prepared.dir, { recursive: true, force: true });
    }
    expect(existsSync(prepared.dir)).toBe(false);
  });
});
