import { afterEach, describe, expect, it, vi } from "vitest";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import type { LiveVoiceTtsPort } from "../src/continuous-voice-media.js";
import { Server } from "../src/server.js";
import { Storage } from "../src/storage.js";

const tempDirs: string[] = [];

afterEach(() => {
  vi.unstubAllGlobals();
  for (const dir of tempDirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

type ServerLiveVoiceInternals = {
  modelRuntime: unknown;
  createLiveVoiceMediaAdapter: (callId: string, sessionId: string) => { tts?: LiveVoiceTtsPort };
  searchIndex: { close: () => void } | null;
};

describe("Live Voice with read aloud through a model provider", () => {
  it("speaks with the provider's base URL and key, as voice health says it can", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "oppi-live-voice-provider-"));
    tempDirs.push(dataDir);
    const storage = new Storage(dataDir);
    storage.mutateConfig(() => ({
      host: "127.0.0.1",
      port: 0,
      tls: { mode: "disabled" },
      asr: { liveVoiceBackend: "yuwp", sttEndpoint: "http://127.0.0.1:7936" },
      tts: { provider: "openai", modelProvider: "openrouter", model: "voice-model", voice: "v" },
    }));
    const requests: Array<{ url: string; authorization: string | null }> = [];
    vi.stubGlobal("fetch", async (url: string, init: RequestInit) => {
      requests.push({ url, authorization: new Headers(init.headers).get("authorization") });
      return new Response(Buffer.alloc(4_800));
    });

    const server = new Server(storage) as unknown as ServerLiveVoiceInternals;
    try {
      server.modelRuntime = {
        getAuth: async () => ({ auth: { apiKey: "sk-or-test" } }),
        getProvider: (id: string) =>
          id === "openrouter" ? { baseUrl: "https://openrouter.test/api/v1" } : undefined,
      };
      const tts = server.createLiveVoiceMediaAdapter("call-1", "session-1").tts;
      const chunks: Buffer[] = [];
      for await (const pcm of tts!.speak(
        "Three sessions are running.",
        AbortSignal.timeout(5_000),
      )) {
        chunks.push(pcm);
      }

      expect(Buffer.concat(chunks).length).toBeGreaterThan(0);
      expect(requests).toEqual([
        {
          url: "https://openrouter.test/api/v1/audio/speech",
          authorization: "Bearer sk-or-test",
        },
      ]);
    } finally {
      server.searchIndex?.close();
    }
  });
});
