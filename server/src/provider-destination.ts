// Display names and destinations of model providers. Node-free: the on-device bundle imports it too.
import { isLoopbackHostname } from "./loopback-host.js";
import type { ModelDestination, ModelDestinationForwarding } from "./types/protocol.js";

const PROVIDER_NAME_OVERRIDES: Record<string, string> = {
  anthropic: "Anthropic",
  "openai-codex": "ChatGPT (Codex)",
  "github-copilot": "GitHub Copilot",
  "google-gemini-cli": "Google Gemini CLI",
  "google-antigravity": "Google Antigravity",
  "google-ai-ultra": "Google AI Ultra",
  openai: "OpenAI",
  google: "Google",
  deepseek: "DeepSeek",
  mistral: "Mistral",
  groq: "Groq",
  xai: "xAI",
  openrouter: "OpenRouter",
  zai: "Z.ai",
};

export function prettifyProviderName(providerId: string): string {
  const override = PROVIDER_NAME_OVERRIDES[providerId];
  if (override) return override;

  return providerId
    .split(/[-_]/g)
    .filter((part) => part.length > 0)
    .map((part) => part[0].toUpperCase() + part.slice(1))
    .join(" ");
}

export function isLoopbackBaseUrl(baseUrl: string | undefined): boolean {
  if (!baseUrl) return false;
  try {
    return isLoopbackHostname(new URL(baseUrl).hostname);
  } catch {
    return false;
  }
}

/** Server-side data mapping of routing providers whose requests forward to the model's host. */
const FORWARDING_PROVIDERS: Readonly<Record<string, ModelDestinationForwarding>> = {
  openrouter: "modelHost",
};

/**
 * Classifies where text sent to a server-hosted provider or model goes:
 * loopback endpoints stay on this host; everything else goes to a cloud service.
 */
export function destinationForProvider(
  providerId: string,
  options?: { providerName?: string; baseUrl?: string },
): ModelDestination {
  if (isLoopbackBaseUrl(options?.baseUrl)) {
    return { kind: "host", name: "This server" };
  }
  const trimmedName = options?.providerName?.trim();
  const displayName = trimmedName || prettifyProviderName(providerId);
  const forwardsTo = FORWARDING_PROVIDERS[providerId];
  return forwardsTo
    ? { kind: "cloud", name: displayName, forwardsTo }
    : { kind: "cloud", name: displayName };
}
