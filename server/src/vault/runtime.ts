import type { CredentialStore } from "@earendil-works/pi-ai";
import type { CreateModelRuntimeOptions } from "@earendil-works/pi-coding-agent";
import { AuthJsonCredentialStore } from "./auth-json-store.js";
import { VaultBrokerClient } from "./client.js";
import { VaultCredentialStore } from "./combined-store.js";
import {
  productionVaultPaths,
  readVaultInstalledConfig,
  vaultConfigFileTrusted,
  vaultMarkerPresent,
  type VaultPaths,
} from "./paths.js";

export interface VaultModeOptions {
  /** Explicit test layout. Production never passes this. */
  paths?: VaultPaths;
  /** Explicit test-only switch: the broker runs as the current user in a temp folder. */
  testMode?: boolean;
  brokerClient?: VaultBrokerClient;
  expectedPeerUid?: number;
}

export interface VaultRuntimeHandle {
  mode: "vault";
  paths: VaultPaths;
  authPath: string;
  client: VaultBrokerClient;
  credentials: VaultCredentialStore & CredentialStore;
  expectedPeerUid?: number;
  testMode?: boolean;
  configError?: string;
}

export interface ResolvedModelRuntimeOptions {
  options: CreateModelRuntimeOptions;
  /** Present only when the root-owned installed marker turns vault mode on. */
  vault?: VaultRuntimeHandle;
}

function vaultBrokerClient(
  paths: VaultPaths,
  options: VaultModeOptions,
  expectedPeerUid: number | undefined,
): VaultBrokerClient {
  if (options.brokerClient) return options.brokerClient;
  const testMode = options.testMode === true && paths.mode === "test";
  return new VaultBrokerClient({
    socketPath: paths.controlSocketPath,
    paths,
    ...(expectedPeerUid !== undefined ? { expectedPeerUid } : {}),
    ...(testMode ? { testMode: true } : {}),
  });
}

/**
 * Build ModelRuntime.create options for one construction site. Standard mode returns exactly
 * today's authPath/modelsPath. With the root-owned marker present, returns the combined
 * CredentialStore (broker for known providers, auth.json for extension providers); any broker or
 * config failure makes the store fail closed with "Credential vault unavailable". The experimental
 * flag is deliberately not a gate here: config.json is owner-writable, so once the marker is
 * installed vault mode stays on and fails closed even if the flag is off or removed.
 */
export function resolveModelRuntimeOptions(input: {
  authPath: string;
  modelsPath: string;
  vault?: VaultModeOptions;
}): ResolvedModelRuntimeOptions {
  const options = input.vault ?? {};
  const paths = options.paths ?? productionVaultPaths();
  if (!vaultMarkerPresent(paths)) {
    return { options: { authPath: input.authPath, modelsPath: input.modelsPath } };
  }

  let configError: string | undefined;
  let expectedPeerUid = options.expectedPeerUid;
  const installed = readVaultInstalledConfig(paths);
  if (paths.mode === "production") {
    if (!vaultConfigFileTrusted(paths) || !installed) {
      configError =
        "Credential vault unavailable: installed vault config is missing or not root-owned";
    } else {
      expectedPeerUid = installed.roleUid;
    }
  } else if (expectedPeerUid === undefined && installed) {
    expectedPeerUid = installed.roleUid;
  }

  const testMode = options.testMode === true && paths.mode === "test";
  const client = vaultBrokerClient(paths, options, expectedPeerUid);
  const credentials = new VaultCredentialStore({
    broker: client,
    authJson: new AuthJsonCredentialStore(input.authPath),
    proxyTarget: {
      paths,
      ...(expectedPeerUid !== undefined ? { expectedPeerUid } : {}),
      ...(testMode ? { testMode: true } : {}),
    },
    ...(configError ? { configError } : {}),
  });
  return {
    options: { credentials, modelsPath: input.modelsPath },
    vault: {
      mode: "vault",
      paths,
      authPath: input.authPath,
      client,
      credentials,
      ...(expectedPeerUid !== undefined ? { expectedPeerUid } : {}),
      ...(testMode ? { testMode: true } : {}),
      ...(configError ? { configError } : {}),
    },
  };
}
