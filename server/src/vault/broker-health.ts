import { modelCandidatesFromModelInfo, resolveModelRequest } from "../model-resolution.js";
import type { ModelInfo } from "../types/protocol.js";
import type { VaultBrokerClient } from "./client.js";
import { isCredentialVaultUnavailableMessage } from "./errors.js";

/** How often the server checks whether a down vault broker has come back. */
export const VAULT_BROKER_HEALTH_POLL_INTERVAL_MS = 5_000;

export interface VaultBrokerHealthWatcherOptions {
  pollIntervalMs?: number;
  /**
   * Seed the previous health state from startup (for example `false` when startup migration or
   * model refresh already failed against a down broker) so a broker that comes up before the
   * first poll still triggers recovery.
   */
  initialHealthy?: boolean;
}

/**
 * Watches the vault broker's health and calls `onRecovered` once each time it comes back after
 * being unavailable. Polling is periodic (not tight) and the timer does not keep Node alive.
 */
export class VaultBrokerHealthWatcher {
  private readonly pollIntervalMs: number;
  private timer: ReturnType<typeof setInterval> | undefined;
  private inFlight: Promise<boolean> | undefined;
  private lastHealthy: boolean | undefined;
  private stopped = false;

  constructor(
    private readonly client: Pick<VaultBrokerClient, "health">,
    private readonly onRecovered: () => void | Promise<void>,
    options: VaultBrokerHealthWatcherOptions = {},
  ) {
    this.pollIntervalMs = Math.max(
      50,
      options.pollIntervalMs ?? VAULT_BROKER_HEALTH_POLL_INTERVAL_MS,
    );
    this.lastHealthy = options.initialHealthy;
  }

  /** Last observed broker health (`undefined` before the first poll if unseeded). */
  get lastHealthyState(): boolean | undefined {
    return this.lastHealthy;
  }

  /** Observe the initial state, then poll on the interval until stopped. */
  async start(): Promise<void> {
    if (this.stopped || this.timer) return;
    await this.poll();
    if (this.stopped || this.timer) return;
    this.timer = setInterval(() => {
      void this.poll();
    }, this.pollIntervalMs);
    this.timer.unref();
  }

  stop(): void {
    this.stopped = true;
    if (this.timer) {
      clearInterval(this.timer);
      this.timer = undefined;
    }
  }

  /**
   * Run one serialized health check and return whether the broker is currently healthy;
   * a down broker becoming healthy triggers recovery before resolving.
   */
  poll(): Promise<boolean> {
    if (this.stopped) return Promise.resolve(false);
    if (this.inFlight) return this.inFlight;
    const run = this.pollOnce().finally(() => {
      if (this.inFlight === run) this.inFlight = undefined;
    });
    this.inFlight = run;
    return run;
  }

  private async isHealthy(): Promise<boolean> {
    try {
      return await this.client.health();
    } catch {
      return false;
    }
  }

  private async pollOnce(): Promise<boolean> {
    const healthy = await this.isHealthy();
    if (this.stopped) return false;
    const recovered = healthy && this.lastHealthy === false;
    this.lastHealthy = healthy;
    if (recovered) {
      try {
        await this.onRecovered();
      } catch {
        /* the callback logs its own failure; health polling continues */
      }
    }
    return healthy;
  }
}

export interface VaultModelsFreshnessResult {
  vaultUnavailable: boolean;
  refreshed: boolean;
  error?: string;
}

export interface EnsureVaultModelsFreshDeps {
  configError?: string;
  checkHealth: () => Promise<boolean>;
  lastHealthy?: () => boolean | undefined;
  getCatalog: () => readonly ModelInfo[];
  getRuntimeError: () => string | undefined;
  settled: () => Promise<void>;
  refreshCatalog: () => Promise<void>;
}

/**
 * On-demand broker health check + settled model refresh for vault mode. Runs only when the
 * watcher last saw the broker unavailable or the model runtime reports the vault unavailable —
 * never merely because the catalog is empty or a requested model is missing while healthy.
 */
export async function ensureVaultModelsFresh(
  deps: EnsureVaultModelsFreshDeps,
  options: { requestedModel?: string } = {},
): Promise<VaultModelsFreshnessResult> {
  if (deps.configError) {
    return { vaultUnavailable: true, refreshed: false, error: deps.configError };
  }
  const runtimeUnavailable = isCredentialVaultUnavailableMessage(deps.getRuntimeError());
  const watcherUnhealthy = deps.lastHealthy?.() === false;
  if (!runtimeUnavailable && !watcherUnhealthy) {
    return { vaultUnavailable: false, refreshed: false };
  }

  const healthy = await deps.checkHealth().catch(() => false);
  if (!healthy) {
    return {
      vaultUnavailable: true,
      refreshed: false,
      error: "Credential vault unavailable",
    };
  }

  // Broker is healthy. Wait for any in-flight refresh (e.g. from recovery or startup); if the
  // catalog is still empty, still missing the requested model, or still holds a stale
  // vault-unavailable error, do one fresh pass and wait for it to settle before answering.
  await deps.settled();
  const afterSettle = deps.getCatalog();
  const requested = options.requestedModel?.trim();
  const stillMissing =
    requested !== undefined &&
    requested.length > 0 &&
    !resolveModelRequest(requested, modelCandidatesFromModelInfo(afterSettle));
  let refreshed = false;
  if (
    afterSettle.length === 0 ||
    stillMissing ||
    isCredentialVaultUnavailableMessage(deps.getRuntimeError())
  ) {
    await deps.refreshCatalog();
    await deps.settled();
    refreshed = true;
  }

  if (isCredentialVaultUnavailableMessage(deps.getRuntimeError())) {
    return {
      vaultUnavailable: true,
      refreshed,
      error: "Credential vault unavailable",
    };
  }
  return { vaultUnavailable: false, refreshed: refreshed || watcherUnhealthy };
}
