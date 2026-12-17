#!/usr/bin/env bun
import { existsSync, readFileSync, realpathSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import type { Credential } from "@earendil-works/pi-ai";
import { VaultBroker } from "./broker.js";
import { VaultError } from "./errors.js";
import {
  productionVaultPaths,
  testVaultPaths,
  vaultConfigFileTrusted,
  vaultMarkerPresent,
} from "./paths.js";
import { createLogger } from "../logger.js";

const log = createLogger({ base: { component: "vault_broker_main" } });

interface TestConfig {
  ownerUid?: number;
  roleUid?: number;
  upstreamOverrides?: Record<string, { host: string; port: number }>;
  testInsecureUpstream?: boolean;
  oauthRefresh?: Record<string, Array<{ access: string; refresh?: string; expiresInMs?: number }>>;
}

function parseArgs(argv: string[]): {
  testMode: boolean;
  root?: string;
  ownerUid?: number;
  roleUid?: number;
  testConfigPath?: string;
} {
  const args: {
    testMode: boolean;
    root?: string;
    ownerUid?: number;
    roleUid?: number;
    testConfigPath?: string;
  } = { testMode: false };
  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index];
    if (arg === "--test-mode") args.testMode = true;
    else if (arg === "--root") args.root = argv[++index];
    else if (arg === "--owner-uid") args.ownerUid = Number(argv[++index]);
    else if (arg === "--role-uid") args.roleUid = Number(argv[++index]);
    else if (arg === "--test-config") args.testConfigPath = argv[++index];
  }
  return args;
}

function simulatedRefresh(
  config: TestConfig | undefined,
): ((providerId: string, credential: Credential) => Promise<Credential>) | undefined {
  const table = config?.oauthRefresh;
  if (!table) return undefined;
  return async (providerId, credential) => {
    const queue = table[providerId];
    if (!queue || queue.length === 0) {
      throw new VaultError("sign_in_again", "Sign in again");
    }
    const next = queue.length > 1 ? queue.shift() : queue[0];
    if (!next) {
      throw new VaultError("sign_in_again", "Sign in again");
    }
    if (credential.type !== "oauth") {
      throw new VaultError("bad_request", "Only OAuth credentials can refresh");
    }
    return {
      ...credential,
      access: next.access,
      refresh: next.refresh ?? credential.refresh,
      expires: Date.now() + (next.expiresInMs ?? 3_600_000),
    };
  };
}

async function main(): Promise<void> {
  const args = parseArgs(process.argv.slice(2));
  const paths = args.testMode
    ? testVaultPaths(args.root ?? join(process.cwd(), ".vault-test"))
    : productionVaultPaths();
  if (!args.testMode) {
    // OAuth callback servers inside the broker must always bind loopback only,
    // and OAuth endpoints must never be redirected by environment overrides.
    delete process.env.PI_OAUTH_CALLBACK_HOST;
    delete process.env.KIMI_CODE_OAUTH_HOST;
    delete process.env.KIMI_OAUTH_HOST;
    if (!vaultMarkerPresent(paths)) {
      throw new Error("Vault is not installed: the root-owned marker is missing");
    }
    if (!vaultConfigFileTrusted(paths)) {
      throw new Error("Vault config is not a root-owned non-writable file");
    }
  }
  let config: TestConfig | undefined;
  if (args.testMode) {
    const configPath = args.testConfigPath ?? join(paths.persistentRoot, "test-config.json");
    if (existsSync(configPath)) {
      config = JSON.parse(readFileSync(configPath, "utf8")) as TestConfig;
    }
  }
  const currentUid = typeof process.getuid === "function" ? process.getuid() : 0;
  const ownerUid =
    args.ownerUid ??
    config?.ownerUid ??
    (args.testMode ? currentUid : readInstalledConfigUid(paths.configPath, "ownerUid"));
  const refresh = args.testMode ? simulatedRefresh(config) : undefined;
  const broker = new VaultBroker({
    paths,
    ownerUid,
    ...(args.roleUid !== undefined || config?.roleUid !== undefined
      ? { roleUid: args.roleUid ?? config?.roleUid }
      : {}),
    ...(args.testMode ? { testMode: true } : {}),
    ...(refresh ? { oauthRefresh: refresh } : {}),
    ...(config?.upstreamOverrides ? { testUpstreamOverrides: config.upstreamOverrides } : {}),
    ...(config?.testInsecureUpstream ? { testInsecureUpstream: true } : {}),
  });
  await broker.start();
  const shutdown = (): void => {
    void broker.stop().finally(() => process.exit(0));
  };
  process.on("SIGTERM", shutdown);
  process.on("SIGINT", shutdown);
  log.info("vault.broker_ready", { socket: paths.controlSocketPath });
}

function readInstalledConfigUid(configPath: string, key: "ownerUid"): number {
  try {
    const parsed = JSON.parse(readFileSync(configPath, "utf8")) as Record<string, unknown>;
    const value = parsed[key];
    if (typeof value !== "number" || !Number.isInteger(value)) {
      throw new Error(`Vault config is missing ${key}`);
    }
    return value;
  } catch (error) {
    throw new Error(
      `Vault installed config ${configPath} is unreadable: ${error instanceof Error ? error.message : String(error)}`,
      { cause: error },
    );
  }
}

function isMainModule(): boolean {
  const entry = process.argv[1];
  if (!entry) return false;
  try {
    return realpathSync(fileURLToPath(import.meta.url)) === realpathSync(entry);
  } catch {
    return false;
  }
}

if (isMainModule()) {
  main().catch((error: unknown) => {
    log.error("vault.broker_fatal", {
      error: error instanceof Error ? error.message : String(error),
    });
    process.exit(1);
  });
}
