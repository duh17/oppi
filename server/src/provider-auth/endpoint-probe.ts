// Whether a configured provider's own OpenAI-compatible endpoint answers, for Model Providers.
// The key Pi resolves for the provider goes only to that provider's base URL, never into a
// result, a log, or an error.
import { readFile } from "node:fs/promises";

import type { Api, Model } from "@earendil-works/pi-ai";
import {
  getBuiltinModels,
  getBuiltinProviders,
  type BuiltinProvider,
} from "@earendil-works/pi-ai/providers/all";
import type { ModelRuntime } from "@earendil-works/pi-coding-agent";

import type { ProviderEndpointProbing, ProviderEndpointStatus } from "./types.js";

/** How long a probe result stays fresh. */
export const ENDPOINT_PROBE_TTL_MS = 15_000;
/** The probe's whole budget: key resolution and `GET /models`. */
export const ENDPOINT_PROBE_TIMEOUT_MS = 1_500;
/** How long a status read waits for a probe before it answers `checking` (or the last result). */
export const ENDPOINT_STATUS_WAIT_MS = 250;

const OPENAI_COMPATIBLE_APIS = new Set<string>(["openai-completions", "openai-responses"]);
const MAX_UNLISTED_MODEL_IDS = 20;

type ProbeRuntime = Pick<
  ModelRuntime,
  "getModels" | "getAuth" | "getProviderAuthStatus" | "getRegisteredProviderConfig"
>;

export interface ProviderEndpointProbeOptions {
  /** Pi's `models.json`, read for `!command` header values; none means it has none. */
  modelsPath?: string;
  fetchFn?: typeof globalThis.fetch;
  now?: () => number;
  ttlMs?: number;
  timeoutMs?: number;
  waitMs?: number;
}

interface ProbeTarget {
  providerId: string;
  key: string;
  model: Model<Api>;
  baseUrl: string;
  modelIds: ReadonlySet<string>;
}

interface ProbeResult {
  /** Undefined when Pi resolved no key for the probe to use. */
  status: ProviderEndpointStatus | undefined;
  at: number;
}

/**
 * The `ProviderAuthManager` option that probes endpoints, or none in vault mode: there keys live
 * with the broker, and a status read must not ask it for one.
 */
export function endpointProbeOption(
  runtime: ProbeRuntime,
  vaultMode: boolean,
  modelsPath: string,
): { endpointProbe?: ProviderEndpointProbing } {
  if (vaultMode) return {};
  return { endpointProbe: new ProviderEndpointProbe(runtime, { modelsPath }) };
}

/** A value Pi resolves by running it as a shell command (`resolve-config-value`). */
function isCommandValue(value: unknown): boolean {
  return typeof value === "string" && value.startsWith("!");
}

/** Whether a provider config (models.json or an extension's) has a `!command` header value. */
function hasCommandHeader(config: unknown): boolean {
  if (typeof config !== "object" || config === null) return false;
  const { headers, models, modelOverrides } = config as {
    headers?: unknown;
    models?: unknown;
    modelOverrides?: unknown;
  };
  const headerSets = [
    headers,
    ...(Array.isArray(models)
      ? models.map((model) => (model as { headers?: unknown })?.headers)
      : []),
    ...(typeof modelOverrides === "object" && modelOverrides !== null
      ? Object.values(modelOverrides).map(
          (override) => (override as { headers?: unknown })?.headers,
        )
      : []),
  ];
  return headerSets.some(
    (set) => typeof set === "object" && set !== null && Object.values(set).some(isCommandValue),
  );
}

/** Pi's models.json reading: `//` comments and trailing commas are allowed (`stripJsonComments`). */
function parseModelsJson(content: string): unknown {
  const stripped = content
    .replace(/^\uFEFF/, "")
    .replace(/"(?:\\.|[^"\\])*"|\/\/[^\n]*/g, (match) => (match[0] === '"' ? match : ""))
    .replace(
      /"(?:\\.|[^"\\])*"|,(\s*[}\]])/g,
      (match, tail: string | undefined) => tail ?? (match[0] === '"' ? match : ""),
    );
  return JSON.parse(stripped);
}

function trimBaseUrl(baseUrl: string): string {
  return baseUrl.replace(/\/+$/, "");
}

let builtinBaseUrls: Map<string, Set<string>> | undefined;

/** Each built-in provider's own base URLs: a provider still on one is not probed. */
function builtinBaseUrlsOf(providerId: string): ReadonlySet<string> | undefined {
  builtinBaseUrls ??= new Map(
    getBuiltinProviders().map((id) => [
      id,
      new Set(getBuiltinModels(id as BuiltinProvider).map((model) => trimBaseUrl(model.baseUrl))),
    ]),
  );
  return builtinBaseUrls.get(providerId);
}

function modelIdsOf(body: unknown): string[] | undefined {
  if (typeof body !== "object" || body === null) return undefined;
  const data = (body as { data?: unknown }).data;
  if (!Array.isArray(data)) return undefined;
  return data.flatMap((entry: unknown) => {
    const id = typeof entry === "object" && entry !== null ? (entry as { id?: unknown }).id : null;
    return typeof id === "string" ? [id] : [];
  });
}

/**
 * Probes `GET <baseUrl>/models` for providers whose models all use one OpenAI-compatible API at
 * one base URL that is not the provider's built-in one (a `models.json` provider, or a built-in
 * one pointed elsewhere). Results are cached briefly; a read waits a moment for a running probe
 * and otherwise answers the last result or `checking`, so the providers list stays fast.
 */
export class ProviderEndpointProbe implements ProviderEndpointProbing {
  private readonly results = new Map<string, ProbeResult>();
  private readonly inFlight = new Map<string, Promise<ProbeResult>>();
  /** Bumped by `invalidate()`: a probe started before it stores no result. */
  private generation = 0;
  private readonly modelsPath: string | undefined;
  private readonly fetchFn: typeof globalThis.fetch;
  private readonly now: () => number;
  private readonly ttlMs: number;
  private readonly timeoutMs: number;
  private readonly waitMs: number;

  constructor(
    private readonly runtime: ProbeRuntime,
    options: ProviderEndpointProbeOptions = {},
  ) {
    this.modelsPath = options.modelsPath;
    this.fetchFn = options.fetchFn ?? globalThis.fetch;
    this.now = options.now ?? Date.now;
    this.ttlMs = options.ttlMs ?? ENDPOINT_PROBE_TTL_MS;
    this.timeoutMs = options.timeoutMs ?? ENDPOINT_PROBE_TIMEOUT_MS;
    this.waitMs = options.waitMs ?? ENDPOINT_STATUS_WAIT_MS;
  }

  /** The provider's endpoint status, or undefined for a provider this does not probe. */
  async status(providerId: string): Promise<ProviderEndpointStatus | undefined> {
    const target = this.target(providerId);
    if (!target) return undefined;
    const cached = this.results.get(target.key);
    if (cached && this.now() - cached.at < this.ttlMs) return cached.status;

    let probe = this.inFlight.get(target.key);
    if (!probe) {
      const generation = this.generation;
      const started: Promise<ProbeResult> = this.probe(target)
        .then((status) => {
          const result = { status, at: this.now() };
          if (generation === this.generation) this.results.set(target.key, result);
          return result;
        })
        .finally(() => {
          if (this.inFlight.get(target.key) === started) this.inFlight.delete(target.key);
        });
      probe = started;
      this.inFlight.set(target.key, probe);
    }

    let stopWaiting = (): void => {};
    const waited = new Promise<undefined>((resolve) => {
      const timer = setTimeout(() => resolve(undefined), this.waitMs);
      stopWaiting = () => clearTimeout(timer);
    });
    try {
      const settled = await Promise.race([probe, waited]);
      if (settled) return settled.status;
    } finally {
      stopWaiting();
    }
    return cached ? cached.status : { state: "checking" };
  }

  invalidate(): void {
    this.generation += 1;
    this.results.clear();
    this.inFlight.clear();
  }

  private target(providerId: string): ProbeTarget | undefined {
    // Pi runs a `!command` key with a synchronous exec, which would stall the whole server.
    if (this.runtime.getProviderAuthStatus(providerId).source === "models_json_command") {
      return undefined;
    }
    const models = this.runtime.getModels(providerId);
    const first = models[0];
    if (!first?.baseUrl) return undefined;
    const baseUrl = trimBaseUrl(first.baseUrl);
    const uniform = models.every(
      (model) => OPENAI_COMPATIBLE_APIS.has(model.api) && trimBaseUrl(model.baseUrl) === baseUrl,
    );
    if (!uniform || builtinBaseUrlsOf(providerId)?.has(baseUrl)) return undefined;
    return {
      providerId,
      key: `${providerId}\0${baseUrl}`,
      model: first,
      baseUrl,
      modelIds: new Set(models.map((model) => model.id)),
    };
  }

  /**
   * Whether resolving the provider's headers would run a `!command` (synchronously, like a
   * `!command` key). An unreadable models.json counts as one: the probe cannot tell.
   */
  private async runsHeaderCommand(providerId: string): Promise<boolean> {
    if (hasCommandHeader(this.runtime.getRegisteredProviderConfig(providerId))) return true;
    if (!this.modelsPath) return false;
    let content: string;
    try {
      content = await readFile(this.modelsPath, "utf-8");
    } catch (error) {
      return (error as NodeJS.ErrnoException).code !== "ENOENT";
    }
    try {
      const config = parseModelsJson(content) as { providers?: Record<string, unknown> };
      return hasCommandHeader(config.providers?.[providerId]);
    } catch {
      return true;
    }
  }

  private async probe(target: ProbeTarget): Promise<ProviderEndpointStatus | undefined> {
    if (await this.runsHeaderCommand(target.providerId)) return undefined;
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), this.timeoutMs);
    try {
      // Pi's own resolution: auth.json, then models.json (literal, $ENV, !command), then the
      // environment, with the provider's configured headers.
      let auth: { apiKey?: string; headers?: Record<string, string | null>; baseUrl?: string };
      try {
        const resolution = await this.runtime.getAuth(target.model, { signal: controller.signal });
        if (!resolution) return undefined;
        auth = resolution.auth;
      } catch {
        return undefined;
      }
      // As Pi sends them: the bearer key, then the provider's headers, which override it
      // case-insensitively (an `authHeader` provider's own Authorization, or a custom one).
      const headers = new Headers({ accept: "application/json" });
      if (auth.apiKey) headers.set("authorization", `Bearer ${auth.apiKey}`);
      for (const [name, value] of Object.entries(auth.headers ?? {})) {
        if (value === null) headers.delete(name);
        else headers.set(name, value);
      }
      const baseUrl = trimBaseUrl(auth.baseUrl ?? target.baseUrl);
      let response: Response;
      try {
        // A redirect is an answer, not a hop: the key never follows it to another origin.
        response = await this.fetchFn(`${baseUrl}/models`, {
          headers,
          redirect: "manual",
          signal: controller.signal,
        });
      } catch {
        return { state: "unreachable", checkedAt: this.now() };
      }
      const failed = (): ProviderEndpointStatus => ({
        state: "error",
        httpStatus: response.status,
        checkedAt: this.now(),
      });
      if (!response.ok) {
        await response.body?.cancel().catch(() => {});
        return failed();
      }
      let body: unknown;
      try {
        body = await response.json();
      } catch {
        return controller.signal.aborted
          ? { state: "unreachable", checkedAt: this.now() }
          : failed();
      }
      const ids = modelIdsOf(body);
      if (!ids) return failed();
      const unlisted = ids
        .filter((id) => !target.modelIds.has(id))
        .slice(0, MAX_UNLISTED_MODEL_IDS);
      return {
        state: "running",
        modelCount: ids.length,
        ...(unlisted.length > 0 ? { unlistedModelIds: unlisted } : {}),
        checkedAt: this.now(),
      };
    } finally {
      clearTimeout(timer);
    }
  }
}
