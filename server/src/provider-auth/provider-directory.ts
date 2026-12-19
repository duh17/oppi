// What the Providers page shows beyond each provider's auth status: what a connected provider
// offers (capability tags), the few providers Add Provider suggests, and the voice services on the
// server's own machine. Server only; the on-device host answers the bare status.
import { resolveAsrProvider } from "../dictation-types.js";
import { FISH_REALTIME_LABEL } from "../grok-live-voice.js";
import { isLoopbackBaseUrl } from "../provider-destination.js";
import { resolveTtsProvider } from "../speech-synthesis.js";
import type { ServerConfig } from "../types.js";
import type { VoiceBackendHealthEntry, VoiceBackendState } from "../voice-backend-health.js";
import type {
  ProviderAuthProviderStatus,
  ProviderAuthStatusResponse,
  ProviderCapabilityKind,
  ProviderCapabilityTag,
  ProviderLocalService,
} from "./types.js";

const TAGS: Record<ProviderCapabilityKind, ProviderCapabilityTag> = {
  chat: { kind: "chat", label: "Chat" },
  image: { kind: "image", label: "Image" },
  classifier: { kind: "classifier", label: "Classifier" },
  voice: { kind: "voice", label: "Voice" },
};

/** The few providers Add Provider lists first, by name. */
const SUGGESTED_PROVIDER_IDS = new Set([
  "anthropic",
  "openai-codex",
  "openai",
  "google",
  "openrouter",
]);

/**
 * Providers Oppi's voice adapters serve by credential alone: xAI (speech to text, read aloud, Grok
 * Live Voice) and OpenRouter (Live Voice). Any provider `asr`/`tts.modelProvider` names serves too.
 */
const VOICE_PROVIDER_IDS = ["xai", "openrouter"];

const YUWP_LABEL = "Yuwp";

/** Worst first: a service shows the state of the feature that is least ready. */
const STATE_RANK: Record<VoiceBackendState, number> = {
  unreachable: 0,
  needs_credentials: 1,
  not_configured: 2,
  checking: 3,
  ready: 4,
};

type VoiceConfig = Pick<ServerConfig, "asr" | "tts">;

export interface ProviderDirectorySources {
  /** Connected chat models, before `enabledModels` scopes the picker. */
  chatModels(): readonly { provider: string }[];
  /**
   * Image or classifier models Pi lists as available, as the Models page reads them: a provider
   * signed in one way (OpenAI through ChatGPT) may not reach the models another way serves.
   */
  availableOfType(type: "image" | "classifier"): Promise<readonly { provider: string }[]>;
  /** Config the server loaded: dictation and read aloud use it. */
  loadedVoiceConfig(): VoiceConfig;
  /** Voice settings on disk: Live Voice reads them per call. */
  voiceConfig(): VoiceConfig;
  voiceHealth(): Promise<VoiceBackendHealthEntry[]>;
  /** Where the server's own machine is, in words ("On this Mac"). */
  localTitle: string;
}

/** The status read with capability tags, suggestions and the server's local voice services. */
export async function describeProviders(
  providers: ProviderAuthProviderStatus[],
  sources: ProviderDirectorySources,
): Promise<ProviderAuthStatusResponse> {
  const loaded = sources.loadedVoiceConfig();
  const disk = sources.voiceConfig();
  const [health, imageModels, classifierModels] = await Promise.all([
    sources.voiceHealth(),
    sources.availableOfType("image"),
    sources.availableOfType("classifier"),
  ]);
  const offering: Record<ProviderCapabilityKind, Set<string>> = {
    chat: providerIds(sources.chatModels()),
    image: providerIds(imageModels),
    classifier: providerIds(classifierModels),
    voice: new Set(
      [
        ...VOICE_PROVIDER_IDS,
        loaded.asr?.modelProvider,
        loaded.tts?.modelProvider,
        disk.asr?.modelProvider,
        disk.tts?.modelProvider,
      ].flatMap((id) => id?.trim() || []),
    ),
  };
  const kinds = Object.keys(TAGS) as ProviderCapabilityKind[];
  return {
    providers: providers.map((provider) => {
      const capabilities = provider.authenticated
        ? kinds.filter((kind) => offering[kind].has(provider.id)).map((kind) => TAGS[kind])
        : [];
      return {
        ...provider,
        ...(capabilities.length > 0 ? { capabilities } : {}),
        ...(SUGGESTED_PROVIDER_IDS.has(provider.id) ? { suggested: true } : {}),
      };
    }),
    local: {
      title: sources.localTitle,
      services: localVoiceServices(health, { loaded, disk }),
    },
  };
}

function providerIds(models: readonly { provider: string }[]): Set<string> {
  return new Set(models.map((model) => model.provider));
}

/**
 * One service per loopback origin among the voice features' targets, named by the backend each
 * feature's config picks; an origin no feature names is a voice server at its host and port.
 */
export function localVoiceServices(
  entries: readonly VoiceBackendHealthEntry[],
  config: { loaded: VoiceConfig; disk: VoiceConfig },
): ProviderLocalService[] {
  const byOrigin = new Map<string, { name?: string; entries: VoiceBackendHealthEntry[] }>();
  for (const entry of entries) {
    if (!entry.target || !isLoopbackBaseUrl(entry.target)) continue;
    const group = byOrigin.get(entry.target) ?? { entries: [] };
    group.name ??= backendName(entry.feature, config);
    group.entries.push(entry);
    byOrigin.set(entry.target, group);
  }
  return [...byOrigin].map(([origin, group]) => {
    const worst = group.entries.reduce((a, b) =>
      STATE_RANK[b.state] < STATE_RANK[a.state] ? b : a,
    );
    const detail =
      group.entries.find((entry) => entry.state !== "ready" && entry.detail)?.detail ??
      group.entries.find((entry) => entry.detail)?.detail;
    return {
      id: origin,
      name: group.name ?? `Voice server at ${new URL(origin).host}`,
      state: worst.state,
      serves: group.entries.map((entry) => entry.label),
      ...(detail ? { detail } : {}),
      capabilities: [TAGS.voice],
    };
  });
}

function backendName(
  feature: VoiceBackendHealthEntry["feature"],
  { loaded, disk }: { loaded: VoiceConfig; disk: VoiceConfig },
): string | undefined {
  switch (feature) {
    case "dictation":
      return resolveAsrProvider(loaded.asr) === "http" ? YUWP_LABEL : undefined;
    case "speech":
      return resolveTtsProvider(loaded.tts) === "yuwp" ? YUWP_LABEL : undefined;
    case "liveVoice": {
      const backend = disk.asr?.liveVoiceBackend ?? "yuwp";
      if (backend === "yuwp") return YUWP_LABEL;
      return backend === "fish-realtime" ? FISH_REALTIME_LABEL : undefined;
    }
  }
}
