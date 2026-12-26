/** The few providers Add Provider lists first, by Pi's id. */
const SUGGESTED_PROVIDER_IDS = new Set([
  "anthropic",
  "openai-codex",
  "openai",
  "google",
  "openrouter",
]);

export function isSuggestedProvider(providerId: string): boolean {
  return SUGGESTED_PROVIDER_IDS.has(providerId);
}
