/**
 * Voice backend health: one owner decides, per voice feature, whether its backend can serve.
 *
 * `/server/info` maps each feature's state to `capabilities.<feature>` (present only when
 * `ready`) and lists every feature in `voiceBackends` for About This Server → Voice.
 *
 * - xAI and OpenRouter backends are cloud services: a credential (xAI sign-in, stored key,
 *   `XAI_API_KEY` or `OPENROUTER_API_KEY`) is `ready`, with no network probe.
 * - HTTP backends are probed with one request to the endpoint origin. Any HTTP response is
 *   reachable (a 404 from a wrong path still answers); a network error or timeout is
 *   `unreachable`. Results are cached per probed URL and stay fresh for `ttlMs`.
 * - Fish Realtime is a local ws(s) socket: its origin gets the same HTTP probe, so a server that
 *   is not running reads `unreachable` with how to start it.
 * - Local Live Voice listens on Yuwp's realtime route, which Yuwp added after its dictation
 *   API, so its ASR probe is a plain GET of that route instead of the origin: a Yuwp that has
 *   it answers 426 (upgrade required), one from before it answers 404 and is not ready.
 * - Reading state never waits on the network: a cold or stale URL starts one background
 *   probe (concurrent readers share it) and reads `checking` until a first result exists.
 *   The server warms the cache once at start; there is no timer.
 * - Real read-aloud and Live Voice TTS requests report back (`SpeechBackendObserver`): a
 *   connect failure marks the origin `unreachable` at once, a success marks it `ready`, and an
 *   HTTP error from a backend that answered keeps it `ready` with the failure as `detail`
 *   until the next successful request.
 */

import { hasVoiceProviderCredential, type SttGetAuth } from "./create-stt-provider.js";
import {
  isDictationStreamEnabled,
  liveVoiceYuwpEndpoint,
  resolveAsrProvider,
} from "./dictation-types.js";
import {
  FISH_REALTIME_DEFAULT_ENDPOINT,
  FISH_REALTIME_LABEL,
  FISH_REALTIME_START_COMMAND,
} from "./grok-live-voice.js";
import { httpOrigin } from "./http-origin.js";
import { OPENROUTER_PROVIDER } from "./openrouter-live-voice.js";
import { realtimeTranscriptionRoute } from "./realtime-transcription.js";
import {
  isSpeechEnabled,
  resolveTtsProvider,
  type SpeechBackendObserver,
} from "./speech-synthesis.js";
import type { ServerConfig } from "./types.js";
import type { LiveVoiceBackend } from "./types/config.js";

export type VoiceFeature = "dictation" | "speech" | "liveVoice";

export type VoiceBackendState =
  "not_configured" | "needs_credentials" | "checking" | "unreachable" | "ready";

/** One `voiceBackends` entry in `GET /server/info`. */
export interface VoiceBackendHealthEntry {
  feature: VoiceFeature;
  /** Display label; the app shows it as sent. */
  label: string;
  state: VoiceBackendState;
  /**
   * Where the audio goes: an endpoint or model provider origin (`http://127.0.0.1:8000`,
   * `https://openrouter.ai`), or a provider name. The app shows it and keys AI-sharing consent
   * on it, so it never carries a model or credentials.
   */
  target?: string;
  /** Short reason for a non-ready state, or the last failed request of a ready backend. */
  detail?: string;
  /** Epoch ms of the last reachability result for an HTTP backend. */
  checkedAt?: number;
}

type VoiceConfig = Pick<ServerConfig, "asr" | "tts">;

export interface VoiceBackendHealthDeps {
  /** Config the server loaded: dictation and read aloud use it. */
  loadedConfig: () => VoiceConfig;
  /** Voice settings on disk now: each Live Voice call reads them. */
  voiceConfig: () => VoiceConfig;
  getAuth?: SttGetAuth;
  /** A Pi model provider's base URL, as the runtime resolves models.json over its defaults. */
  providerBaseUrl?: (providerId: string) => string | undefined;
  fetchFn?: typeof globalThis.fetch;
  now?: () => number;
  /** How long a reachability result stays fresh. */
  ttlMs?: number;
  /** Probe request timeout. */
  timeoutMs?: number;
}

export const VOICE_BACKEND_TTL_MS = 15_000;
export const VOICE_BACKEND_PROBE_TIMEOUT_MS = 1_500;

const LABELS: Record<VoiceFeature, string> = {
  dictation: "Dictation",
  speech: "Read aloud",
  liveVoice: "Live Voice",
};
const XAI_TARGET = "xAI";
const OPENROUTER_TARGET = "OpenRouter";
const INVALID_ENDPOINT = "Endpoint is not a valid http(s) URL";
const NO_REALTIME_ROUTE = "This Yuwp has no Live Voice endpoint (/v1/realtime). Update Yuwp.";

interface Reachability {
  reachable: boolean;
  /** HTTP status the probe got; absent for a result a real request reported. */
  status?: number;
  /** Network error for an unreachable origin. */
  detail?: string;
  /** Failed request against a reachable origin, cleared by the next success. */
  lastRequestFailure?: string;
  checkedAt: number;
}

/** Health of one backend before it is attached to a feature. */
interface BackendHealth {
  state: VoiceBackendState;
  target?: string;
  detail?: string;
  checkedAt?: number;
}

export class VoiceBackendHealth implements SpeechBackendObserver {
  private readonly results = new Map<string, Reachability>();
  private readonly probes = new Map<string, Promise<void>>();
  private readonly now: () => number;
  private readonly ttlMs: number;
  private readonly timeoutMs: number;
  private readonly fetchFn: typeof globalThis.fetch;

  constructor(private readonly deps: VoiceBackendHealthDeps) {
    this.now = deps.now ?? Date.now;
    this.ttlMs = deps.ttlMs ?? VOICE_BACKEND_TTL_MS;
    this.timeoutMs = deps.timeoutMs ?? VOICE_BACKEND_PROBE_TIMEOUT_MS;
    this.fetchFn = deps.fetchFn ?? globalThis.fetch;
  }

  /**
   * Every feature's state from cached reachability. Starts a background probe for each
   * configured HTTP origin that is cold or stale; never waits for one.
   */
  async entries(): Promise<VoiceBackendHealthEntry[]> {
    const loaded = this.deps.loadedConfig();
    const voice = this.deps.voiceConfig();
    const [dictation, speech, liveVoice] = await Promise.all([
      this.dictationHealth(loaded.asr),
      this.speechHealth(loaded.tts),
      this.liveVoiceHealth(voice),
    ]);
    return [entry("dictation", dictation), entry("speech", speech), entry("liveVoice", liveVoice)];
  }

  /**
   * Probe every configured HTTP origin that is cold or stale and wait for the results.
   * The server calls this once at start so the first `/server/info` rarely reads `checking`.
   */
  async refresh(): Promise<void> {
    const loaded = this.deps.loadedConfig();
    const probes = [
      rootProbeUrl(httpAsrEndpoint(loaded.asr)),
      rootProbeUrl(httpTtsEndpoint(loaded.tts)),
      ...liveVoiceProbeUrls(this.deps.voiceConfig()),
    ];
    const urls = new Set(probes.flatMap((url) => url ?? []));
    await Promise.all([...urls].map((url) => this.ensureFresh(url)));
  }

  /**
   * Live Voice's health were `backend` chosen, over the voice settings on disk; waits for the
   * probes it needs. The Models page offers only the backends that read `ready`.
   */
  async liveVoiceHealthIf(backend: LiveVoiceBackend): Promise<VoiceBackendHealthEntry> {
    const current = this.deps.voiceConfig();
    const voice = { asr: { ...current.asr, liveVoiceBackend: backend }, tts: current.tts };
    const urls = liveVoiceProbeUrls(voice).flatMap((url) => url ?? []);
    await Promise.all(urls.map((url) => this.ensureFresh(url)));
    return entry("liveVoice", await this.liveVoiceHealth(voice));
  }

  /**
   * Dictation's and read aloud's health over `voice` (the Models page's settings on disk);
   * waits for the probes they need.
   */
  async speechJobsHealth({ asr, tts }: VoiceConfig): Promise<{
    dictation: VoiceBackendHealthEntry;
    speech: VoiceBackendHealthEntry;
  }> {
    const urls = [rootProbeUrl(httpAsrEndpoint(asr)), rootProbeUrl(httpTtsEndpoint(tts))];
    await Promise.all(urls.flatMap((url) => (url ? [this.ensureFresh(url)] : [])));
    const [dictation, speech] = await Promise.all([
      this.dictationHealth(asr),
      this.speechHealth(tts),
    ]);
    return { dictation: entry("dictation", dictation), speech: entry("speech", speech) };
  }

  /** Whether anything answers HTTP at `endpoint`'s origin; waits for a cold or stale probe. */
  async answers(endpoint: string): Promise<boolean> {
    const url = rootProbeUrl(endpoint);
    if (!url) return false;
    await this.ensureFresh(url);
    return this.results.get(url)?.reachable === true;
  }

  /** Whether `providerId` has a voice credential, as the features that use it resolve one. */
  hasCredential(providerId: string): Promise<boolean> {
    return hasVoiceProviderCredential(providerId, this.deps.getAuth);
  }

  // ─── SpeechBackendObserver: real read-aloud and Live Voice TTS requests ───

  requestSucceeded(endpoint: string): void {
    const url = rootProbeUrl(endpoint);
    if (url) this.results.set(url, { reachable: true, checkedAt: this.now() });
  }

  requestFailed(endpoint: string, message: string): void {
    const url = rootProbeUrl(endpoint);
    if (!url) return;
    this.results.set(url, {
      reachable: true,
      lastRequestFailure: `Last request failed: ${message}`,
      checkedAt: this.now(),
    });
  }

  connectFailed(endpoint: string, error: unknown): void {
    const url = rootProbeUrl(endpoint);
    if (!url) return;
    this.results.set(url, {
      reachable: false,
      detail: networkErrorDetail(error),
      checkedAt: this.now(),
    });
  }

  // ─── Features ───

  private async dictationHealth(asr: VoiceConfig["asr"]): Promise<BackendHealth> {
    const provider = resolveAsrProvider(asr);
    if (!provider || !isDictationStreamEnabled(asr)) return { state: "not_configured" };
    if (provider === "xai") return this.xaiHealth();
    if (provider === "openai") {
      return this.openAiHealth({ modelProvider: asr?.modelProvider, endpoint: asr?.sttEndpoint });
    }
    return this.httpHealth(asr?.sttEndpoint ?? "");
  }

  private async speechHealth(tts: VoiceConfig["tts"]): Promise<BackendHealth> {
    const provider = resolveTtsProvider(tts);
    if (!provider || !isSpeechEnabled(tts)) return { state: "not_configured" };
    if (provider === "xai") return this.xaiHealth();
    if (provider === "openai") {
      const modelProvider = tts?.modelProvider?.trim();
      // A cloud host rejects every request without a model; a keyless local server may
      // choose its own, so only the provider-backed case needs one here.
      const missingModel =
        modelProvider && !tts?.model?.trim()
          ? `Set tts.model for ${modelProvider} read aloud`
          : undefined;
      return this.openAiHealth({
        modelProvider: tts?.modelProvider,
        endpoint: tts?.endpoint,
        ...(missingModel ? { missingModel } : {}),
      });
    }
    return this.httpHealth(tts?.endpoint ?? "");
  }

  /**
   * OpenAI-compatible backends: a `modelProvider` is a cloud service, ready when its base URL
   * and credential resolve; a provider the runtime does not know is `not_configured`, because
   * no request could reach it. An endpoint-only backend is a local server and gets the
   * reachability probe. The target is the origin audio goes to, which About This Server shows
   * and AI-sharing consent reads to tell the server's own machine from a third party.
   */
  private async openAiHealth(opts: {
    modelProvider?: string;
    endpoint?: string;
    /** Cloud read aloud needs a model; its detail when one is missing. */
    missingModel?: string;
  }): Promise<BackendHealth> {
    const modelProvider = opts.modelProvider?.trim();
    if (modelProvider) {
      const baseUrl = this.deps.providerBaseUrl?.(modelProvider)?.trim();
      const origin = httpOrigin(baseUrl);
      // Without an http(s) base URL, the provider's name; never its raw string.
      const target = origin ?? modelProvider;
      if (!origin) {
        return {
          state: "not_configured",
          target,
          detail: baseUrl
            ? `Model provider ${modelProvider} has no http(s) base URL`
            : `Unknown model provider ${modelProvider}`,
        };
      }
      if (opts.missingModel) {
        return { state: "not_configured", target, detail: opts.missingModel };
      }
      const credentialed = await hasVoiceProviderCredential(modelProvider, this.deps.getAuth);
      return credentialed
        ? { state: "ready", target }
        : {
            state: "needs_credentials",
            target,
            detail: `Set an API key for ${modelProvider}`,
          };
    }
    return this.httpHealth(opts.endpoint ?? "");
  }

  /**
   * `grok-voice` needs an xAI credential, `openrouter` an OpenRouter one. `yuwp` (the default)
   * needs its Yuwp server (`liveVoiceYuwpEndpoint`) to serve the realtime route and, when `tts`
   * is configured, the voice reachable too; without `tts` a call runs silent, so the voice is
   * not required.
   */
  private async liveVoiceHealth({ asr, tts }: VoiceConfig): Promise<BackendHealth> {
    const backend = asr?.liveVoiceBackend ?? "yuwp";
    if (backend === "grok-voice") return this.xaiHealth();
    if (backend === "fish-realtime") return this.fishRealtimeHealth(asr);
    if (backend === "openrouter") return this.openRouterHealth();
    if (backend !== "yuwp") {
      return { state: "not_configured", detail: `Unknown Live Voice backend "${String(backend)}"` };
    }
    const endpoint = liveVoiceYuwpEndpoint(asr);
    if (!endpoint) return { state: "not_configured" };
    const listening = this.realtimeHealth(endpoint);
    if (listening.state !== "ready" || !isSpeechEnabled(tts)) return listening;
    const voice = await this.speechHealth(tts);
    if (voice.state === "ready") {
      return { ...listening, detail: voice.detail ? `Voice: ${voice.detail}` : listening.detail };
    }
    const voiceTarget = voice.target ? ` at ${voice.target}` : "";
    return {
      state: voice.state,
      target: listening.target,
      detail: `Voice${voiceTarget}: ${voice.detail ?? stateReason(voice.state)}`,
      checkedAt: voice.checkedAt,
    };
  }

  private async xaiHealth(): Promise<BackendHealth> {
    const credentialed = await hasVoiceProviderCredential("xai", this.deps.getAuth);
    return credentialed
      ? { state: "ready", target: XAI_TARGET }
      : {
          state: "needs_credentials",
          target: XAI_TARGET,
          detail: "Sign in to xAI or set an API key",
        };
  }

  /** Yuwp's local realtime socket: reachable when anything answers HTTP on its origin. */
  private fishRealtimeHealth(asr: VoiceConfig["asr"]): BackendHealth {
    const health = this.httpHealth(fishRealtimeHttpEndpoint(asr));
    if (health.state !== "unreachable" || !health.target) return health;
    return {
      ...health,
      detail: `${FISH_REALTIME_LABEL} is not running at ${health.target} (${health.detail}). Start it with \`${FISH_REALTIME_START_COMMAND}\`.`,
    };
  }

  /** OpenRouter's key: each half uses its voice job's OpenRouter model, else a default. */
  private async openRouterHealth(): Promise<BackendHealth> {
    const credentialed = await hasVoiceProviderCredential(OPENROUTER_PROVIDER, this.deps.getAuth);
    return credentialed
      ? { state: "ready", target: OPENROUTER_TARGET }
      : {
          state: "needs_credentials",
          target: OPENROUTER_TARGET,
          detail: "Set an OpenRouter API key",
        };
  }

  // ─── Reachability ───

  private httpHealth(endpoint: string): BackendHealth {
    const origin = httpOrigin(endpoint);
    // No target: an unparsed string may carry credentials (`ws://user:token@host`).
    if (!origin) return { state: "unreachable", detail: INVALID_ENDPOINT };
    return this.probedHealth(`${origin}/`, origin);
  }

  /** Local Live Voice's ears: Yuwp's realtime route, which a Yuwp from before it 404s. */
  private realtimeHealth(endpoint: string): BackendHealth {
    const origin = httpOrigin(endpoint);
    const url = realtimeProbeUrl(endpoint);
    if (!origin || !url) return { state: "unreachable", detail: INVALID_ENDPOINT };
    const health = this.probedHealth(url, origin);
    if (health.state === "ready" && this.results.get(url)?.status === 404) {
      return { ...health, state: "unreachable", detail: NO_REALTIME_ROUTE };
    }
    return health;
  }

  /** Cached result of probing `url`, shown as `target`; starts a probe when cold or stale. */
  private probedHealth(url: string, target: string): BackendHealth {
    void this.ensureFresh(url);
    const result = this.results.get(url);
    if (!result) return { state: "checking", target };
    return {
      state: result.reachable ? "ready" : "unreachable",
      target,
      detail: result.reachable ? result.lastRequestFailure : result.detail,
      checkedAt: result.checkedAt,
    };
  }

  /** One probe per URL at a time; nothing when the cached result is fresh. */
  private ensureFresh(url: string): Promise<void> {
    const cached = this.results.get(url);
    if (cached && this.now() - cached.checkedAt < this.ttlMs) return Promise.resolve();
    const inFlight = this.probes.get(url);
    if (inFlight) return inFlight;
    const probe = this.probe(url).finally(() => this.probes.delete(url));
    this.probes.set(url, probe);
    return probe;
  }

  private async probe(url: string): Promise<void> {
    const previous = this.results.get(url);
    let outcome: Pick<Reachability, "reachable" | "status" | "detail">;
    try {
      const response = await this.fetchFn(url, {
        method: "GET",
        signal: AbortSignal.timeout(this.timeoutMs),
      });
      // Any status means the backend answered; the body is not needed.
      await response.body?.cancel().catch(() => undefined);
      outcome = { reachable: true, status: response.status };
    } catch (error) {
      outcome = {
        reachable: false,
        detail: isTimeout(error)
          ? `No answer within ${this.timeoutMs} ms`
          : networkErrorDetail(error),
      };
    }
    // A real request that finished while this probe ran is newer evidence.
    if (this.results.get(url) !== previous) return;
    this.results.set(url, {
      ...outcome,
      // A request failure stays until a request succeeds, while the backend keeps answering.
      lastRequestFailure:
        outcome.reachable && previous?.reachable ? previous.lastRequestFailure : undefined,
      checkedAt: this.now(),
    });
  }
}

/** Features whose state is `ready`: `/server/info` advertises exactly these. */
export function readyVoiceFeatures(entries: VoiceBackendHealthEntry[]): Set<VoiceFeature> {
  return new Set(entries.filter((e) => e.state === "ready").map((e) => e.feature));
}

function entry(feature: VoiceFeature, health: BackendHealth): VoiceBackendHealthEntry {
  return {
    feature,
    label: LABELS[feature],
    state: health.state,
    ...(health.target ? { target: health.target } : {}),
    ...(health.detail ? { detail: health.detail } : {}),
    ...(health.checkedAt !== undefined ? { checkedAt: health.checkedAt } : {}),
  };
}

function stateReason(state: VoiceBackendState): string {
  switch (state) {
    case "checking":
      return "checking";
    case "needs_credentials":
      return "needs credentials";
    case "unreachable":
      return "not reachable";
    default:
      return "not set up";
  }
}

function httpAsrEndpoint(asr: VoiceConfig["asr"]): string | undefined {
  const provider = resolveAsrProvider(asr);
  if (!isDictationStreamEnabled(asr)) return undefined;
  if (provider === "http") return asr?.sttEndpoint;
  if (provider === "openai" && !asr?.modelProvider?.trim()) return asr?.sttEndpoint;
  return undefined;
}

function httpTtsEndpoint(tts: VoiceConfig["tts"]): string | undefined {
  if (!isSpeechEnabled(tts)) return undefined;
  const provider = resolveTtsProvider(tts);
  if (provider === "yuwp") return tts?.endpoint;
  if (provider === "openai" && !tts?.modelProvider?.trim()) return tts?.endpoint;
  return undefined;
}

/** The probes Live Voice's health reads on its chosen backend. */
function liveVoiceProbeUrls(voice: VoiceConfig): (string | undefined)[] {
  const backend = voice.asr?.liveVoiceBackend ?? "yuwp";
  if (backend === "yuwp") {
    return [
      realtimeProbeUrl(liveVoiceYuwpEndpoint(voice.asr)),
      rootProbeUrl(httpTtsEndpoint(voice.tts)),
    ];
  }
  return backend === "fish-realtime" ? [rootProbeUrl(fishRealtimeHttpEndpoint(voice.asr))] : [];
}

/** Fish Realtime's ws(s) socket as the http(s) URL its server also answers on. */
function fishRealtimeHttpEndpoint(asr: VoiceConfig["asr"]): string {
  // Config loading keeps only a valid ws(s) URL.
  const url = new URL(asr?.fishRealtimeEndpoint ?? FISH_REALTIME_DEFAULT_ENDPOINT);
  url.protocol = url.protocol === "wss:" ? "https:" : "http:";
  return url.toString();
}

/** The origin probe for an http(s) endpoint; the cache key real requests report under. */
function rootProbeUrl(endpoint: string | undefined): string | undefined {
  const origin = httpOrigin(endpoint);
  return origin ? `${origin}/` : undefined;
}

/** Yuwp's realtime route under an http(s) ASR endpoint, without any credentials it carries. */
function realtimeProbeUrl(endpoint: string | undefined): string | undefined {
  if (!endpoint || !httpOrigin(endpoint)) return undefined;
  const url = realtimeTranscriptionRoute(endpoint);
  url.username = "";
  url.password = "";
  return url.toString();
}

function isTimeout(error: unknown): boolean {
  return error instanceof Error && (error.name === "TimeoutError" || error.name === "AbortError");
}

/** `fetch failed` hides the reason in `cause` (e.g. `connect ECONNREFUSED 127.0.0.1:7938`). */
export function networkErrorDetail(error: unknown): string {
  const cause = error instanceof Error ? (error.cause as unknown) : undefined;
  if (cause instanceof Error && cause.message) return cause.message;
  if (cause && typeof cause === "object" && "code" in cause) return String(cause.code);
  return error instanceof Error ? error.message : String(error);
}
