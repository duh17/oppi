/**
 * Read-aloud (`tts`) config parsing and its one-time version 5 migration.
 *
 * Version 5 renamed the OpenAI-compatible read-aloud adapter from `http` to `openai` and
 * made its endpoint the OpenAI-style base URL including `/v1`, keeping the old adapter's
 * WAV response as `responseFormat: "wav"`. The migration rewrites the raw `tts` object before
 * parsing, so a loaded config is rewritten once and `http` is never read afterwards.
 */

import { httpOrigin } from "../http-origin.js";
import type { ServerConfig } from "../types.js";

type TtsConfig = NonNullable<ServerConfig["tts"]>;

/** The old read-aloud inference: an `api.x.ai` endpoint was xai, everything else OpenAI-style. */
function isXaiEndpoint(endpoint: string): boolean {
  try {
    return new URL(endpoint).hostname.toLowerCase() === "api.x.ai";
  } catch {
    return false;
  }
}

/** An OpenAI-style base URL ends at its version; add `/v1` once to an endpoint that lacks one. */
function withOpenAiVersion(endpoint: string): string {
  const trimmed = endpoint.trim().replace(/\/+$/, "");
  return /\/v\d+$/i.test(trimmed) ? trimmed : `${trimmed}/v1`;
}

/**
 * A pre-version-5 `tts` object rewritten as a new object. An old endpoint-only config
 * inferred `http` too, so it gets the same base URL; an `api.x.ai` endpoint inferred xai and
 * stays. The old adapter asked for a WAV body and took its rate from the header, so a migrated
 * config keeps that behaviour unless it already names a `responseFormat`.
 */
export function migrateReadAloudConfig(tts: Record<string, unknown>): Record<string, unknown> {
  const endpoint = typeof tts.endpoint === "string" ? tts.endpoint.trim() : "";
  const inferredXai = tts.provider === undefined && endpoint !== "" && isXaiEndpoint(endpoint);
  if (tts.provider !== "http" && (tts.provider !== undefined || inferredXai)) return tts;
  return {
    ...tts,
    ...(tts.provider === "http" ? { provider: "openai" } : {}),
    ...(endpoint !== ""
      ? { endpoint: withOpenAiVersion(endpoint), responseFormat: tts.responseFormat ?? "wav" }
      : {}),
  };
}

export interface ParsedReadAloudConfig {
  config?: TtsConfig;
  errors: string[];
  changed: boolean;
}

/** Validate one `tts` object. An invalid provider, endpoint, or rate never enables a backend. */
export function parseReadAloudConfig(
  tts: Record<string, unknown>,
  strictUnknown: boolean,
): ParsedReadAloudConfig {
  const errors: string[] = [];
  let changed = false;
  const allowedTtsKeys = new Set([
    "provider",
    "modelProvider",
    "endpoint",
    "model",
    "voice",
    "language",
    "sampleRate",
    "responseFormat",
  ]);
  if (strictUnknown) {
    for (const key of Object.keys(tts)) {
      if (!allowedTtsKeys.has(key)) errors.push(`config.tts.${key}: unknown key`);
    }
  }
  const ttsConfig: TtsConfig = {};
  let validTts = true;
  if ("provider" in tts && tts.provider !== undefined) {
    if (tts.provider === "openai" || tts.provider === "yuwp" || tts.provider === "xai") {
      ttsConfig.provider = tts.provider;
    } else {
      errors.push("config.tts.provider: expected openai, yuwp, or xai");
      changed = true;
      validTts = false;
    }
  }
  if (typeof tts.modelProvider === "string") {
    if (tts.modelProvider.trim().length > 0) {
      ttsConfig.modelProvider = tts.modelProvider.trim();
    }
  } else if (tts.modelProvider !== undefined) {
    errors.push("config.tts.modelProvider: expected string");
    changed = true;
    validTts = false;
  }
  if (tts.sampleRate !== undefined) {
    if (
      typeof tts.sampleRate === "number" &&
      Number.isInteger(tts.sampleRate) &&
      tts.sampleRate >= 8_000 &&
      tts.sampleRate <= 48_000
    ) {
      ttsConfig.sampleRate = tts.sampleRate;
    } else {
      errors.push("config.tts.sampleRate: expected an integer from 8000 to 48000");
      changed = true;
      validTts = false;
    }
  }
  if (tts.responseFormat !== undefined) {
    if (tts.responseFormat === "pcm" || tts.responseFormat === "wav") {
      ttsConfig.responseFormat = tts.responseFormat;
    } else {
      errors.push("config.tts.responseFormat: expected pcm or wav");
      changed = true;
      validTts = false;
    }
  }
  for (const key of ["endpoint", "model", "voice", "language"] as const) {
    const value = tts[key];
    if (typeof value === "string") {
      if (value.trim().length > 0) ttsConfig[key] = value.trim();
    } else if (value !== undefined) {
      errors.push(`config.tts.${key}: expected string`);
      changed = true;
    }
  }
  // A bare `host:port` parses as a URL of another scheme.
  if (ttsConfig.endpoint && !httpOrigin(ttsConfig.endpoint)) {
    errors.push("config.tts.endpoint: expected http(s) URL");
    changed = true;
    validTts = false;
  }
  if (ttsConfig.provider === "yuwp" && !ttsConfig.endpoint) {
    errors.push("config.tts.endpoint: required for provider yuwp");
    changed = true;
    validTts = false;
  }
  if (ttsConfig.provider === "openai" && !ttsConfig.endpoint && !ttsConfig.modelProvider) {
    errors.push("config.tts.endpoint: required for provider openai without modelProvider");
    changed = true;
    validTts = false;
  }
  if (!validTts || Object.keys(ttsConfig).length === 0) return { errors, changed };
  return { config: ttsConfig, errors, changed };
}
