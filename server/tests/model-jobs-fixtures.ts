import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import resolvePath from "node:path";

import { listModelJobs, type ModelJobsHost, type VoiceSettings } from "../src/model-jobs.js";
import type {
  ModelInfo,
  ModelJobsCapability,
  ModelJobsResponse,
  PutModelJobRequest,
} from "../src/shared/types/protocol.js";
import type { LiveVoiceBackend } from "../src/types/config.js";
import type { VoiceBackendHealthEntry } from "../src/voice-backend-health.js";
import { PROTOCOL_DIR } from "./protocol-fixtures.js";

/**
 * `protocol/model-jobs.json`: `capabilities.modelJobs`, a `GET /model-jobs` answer and
 * `PUT /model-jobs/{id}` bodies. The answer is the real job registry's (`src/model-jobs.ts`) over
 * fixed models and settings: every section, `single`, `multi` and `info` jobs, a set value with
 * its destination, "Mixed", an empty list, destinations on this host, at a cloud service, and
 * forwarded by one ("OpenRouter → Google"), and the voice jobs with a ready-only Live Voice on
 * Yuwp that speaks through Read Aloud's cloud service.
 *
 * Only this serializer defines the bytes. The server test rebuilds it in memory and compares
 * against the committed file; `npm run protocol:fixtures:update` is what writes it.
 */

export const MODEL_JOBS_SNAPSHOT_FILE = resolvePath.join(PROTOCOL_DIR, "model-jobs.json");

const MODEL_JOBS_FIXTURE_DESCRIPTION =
  "capabilities.modelJobs, a GET /model-jobs answer from the real job registry over fixed models and settings, and PUT /model-jobs/{id} bodies (answered with the updated job). Built by server/tests/model-jobs-fixtures.ts; server/tests/model-jobs-fixtures.test.ts fails when the committed bytes differ.";

interface ModelJobsFixturePayload {
  capability: ModelJobsCapability;
  response: ModelJobsResponse;
  putRequests: PutModelJobRequest[];
}

const CONNECTED: ModelInfo[] = [
  {
    id: "anthropic/claude-sonnet-5-5",
    name: "Claude Sonnet 5.5",
    provider: "anthropic",
    destination: { kind: "cloud", name: "Anthropic" },
  },
  {
    id: "anthropic/claude-haiku-5-5",
    name: "Claude Haiku 5.5",
    provider: "anthropic",
    destination: { kind: "cloud", name: "Anthropic" },
  },
  {
    id: "anthropic/claude-opus-5-5",
    name: "Claude Opus 5.5",
    provider: "anthropic",
    destination: { kind: "cloud", name: "Anthropic" },
  },
  {
    id: "openrouter/google/gemini-3-flash",
    name: "Google: Gemini 3 Flash",
    provider: "openrouter",
    destination: { kind: "cloud", name: "OpenRouter", forwardsTo: "modelHost" },
  },
  {
    id: "omlx/qwen4-35b-a3b",
    name: "Qwen4 35B A3B",
    provider: "omlx",
    authKind: "local",
    destination: { kind: "host", name: "This server" },
  },
];

/** Providers' names as Pi's runtime gives them. */
const PROVIDER_NAMES: Record<string, string> = {
  anthropic: "Anthropic",
  omlx: "oMLX",
  openai: "OpenAI",
  openrouter: "OpenRouter",
  xai: "xAI",
};

const ENABLED_MODELS = ["anthropic/claude-sonnet-5-5", "anthropic/claude-haiku-5-5"];

/** Dictation on this Mac's Yuwp, read aloud through OpenRouter, Live Voice on Yuwp. */
const VOICE: VoiceSettings = {
  asr: { provider: "http", sttEndpoint: "http://127.0.0.1:7936", liveVoiceBackend: "yuwp" },
  tts: {
    provider: "openai",
    modelProvider: "openrouter",
    model: "microsoft/mai-voice-2.1-flash",
    voice: "en-US-Harper:MAI-Voice-2.1-Flash",
  },
};

/** Yuwp, xAI's Grok Voice and OpenRouter are ready; Fish Realtime is not running. */
const LIVE_VOICE_HEALTH: Record<LiveVoiceBackend, VoiceBackendHealthEntry> = {
  yuwp: {
    feature: "liveVoice",
    label: "Live Voice",
    state: "ready",
    target: "http://127.0.0.1:7936",
  },
  "fish-realtime": {
    feature: "liveVoice",
    label: "Live Voice",
    state: "unreachable",
    target: "http://127.0.0.1:7939",
  },
  "grok-voice": { feature: "liveVoice", label: "Live Voice", state: "ready", target: "xAI" },
  openrouter: { feature: "liveVoice", label: "Live Voice", state: "ready", target: "OpenRouter" },
};

async function buildModelJobsFixture(): Promise<ModelJobsFixturePayload> {
  const agentDir = mkdtempSync(resolvePath.join(tmpdir(), "oppi-model-jobs-fixture-"));
  try {
    // Titles name a model and suggestions name none: the row reads "Mixed".
    writeFileSync(
      resolvePath.join(agentDir, "auto-name.json"),
      JSON.stringify({ model: "anthropic/claude-haiku-5-5" }),
    );
    const host: ModelJobsHost = {
      pi: {
        agentDir,
        getPiGlobalSettings: () => ({
          defaultProvider: "anthropic",
          defaultModel: "claude-sonnet-5-5",
          defaultThinkingLevel: "high",
          enabledModels: ENABLED_MODELS,
        }),
        setPiDefaultModel: () => Promise.reject(new Error("read-only fixture")),
        editPiGlobalSettings: () => Promise.reject(new Error("read-only fixture")),
      },
      localDestination: "On this Mac",
      providerName: (providerId) => PROVIDER_NAMES[providerId] ?? providerId,
      // `enabledModels` names Anthropic, so its Opus is left out; other providers stay whole.
      pickerModels: () => CONNECTED.filter((model) => model.id !== "anthropic/claude-opus-5-5"),
      connectedModels: () => CONNECTED,
      modelsOfType: async (type) =>
        type === "image"
          ? [
              { id: "gpt-image-2", name: "GPT Image 2", provider: "openai" },
              {
                id: "google/gemini-3-pro-image",
                name: "Google: Gemini 3 Pro Image",
                provider: "openrouter",
              },
            ]
          : [],
      voice: {
        read: () => VOICE,
        write: () => {
          throw new Error("read-only fixture");
        },
        health: {
          liveVoiceHealthIf: async (backend) => LIVE_VOICE_HEALTH[backend],
          speechJobsHealth: async () => ({
            dictation: { feature: "dictation", label: "Dictation", state: "ready" },
            speech: { feature: "speech", label: "Read aloud", state: "ready" },
          }),
          answers: async () => false,
          hasCredential: async () => true,
        },
      },
    };
    return {
      capability: { version: 1 },
      response: await listModelJobs(host),
      putRequests: [
        { value: "anthropic/claude-haiku-5-5" },
        { value: ENABLED_MODELS },
        { value: "automatic" },
        { value: "openrouter/openai/whisper-large-v3-turbo" },
      ],
    };
  } finally {
    rmSync(agentDir, { recursive: true, force: true });
  }
}

export async function serializeModelJobsFixture(): Promise<string> {
  const payload = await buildModelJobsFixture();
  return (
    JSON.stringify(
      {
        _meta: {
          description: MODEL_JOBS_FIXTURE_DESCRIPTION,
          source: "server/src/shared/types/protocol.ts, server/src/model-jobs.ts",
        },
        ...payload,
      },
      null,
      2,
    ) + "\n"
  );
}
