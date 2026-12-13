import { createServer, type IncomingMessage, type Server, type ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";
import { afterEach, describe, expect, it } from "vitest";

import { DictationManager } from "../src/dictation-manager.js";
import type { DictationServerMessage } from "../src/dictation-types.js";
import { OpenAiSttProvider } from "../src/openai-stt-provider.js";
import { SttSessionCreateError } from "../src/stt-provider.js";
import { waitForCondition } from "./harness/async.js";

const servers = new Set<Server>();
afterEach(async () => {
  for (const server of servers) {
    server.closeAllConnections();
    await new Promise<void>((resolve) => server.close(() => resolve()));
  }
  servers.clear();
});

interface Recorded {
  path: string;
  authorization: string | undefined;
  contentType: string | undefined;
  body: string;
}

type Reply = (res: ServerResponse) => void;

/** Plays an OpenAI-compatible `/audio/transcriptions` host and records each request. */
async function fakeTranscription(
  replies: Reply[],
): Promise<{ baseUrl: string; requests: Recorded[] }> {
  const requests: Recorded[] = [];
  const server = createServer((req: IncomingMessage, res: ServerResponse) => {
    const chunks: Buffer[] = [];
    req.on("data", (chunk: Buffer) => chunks.push(chunk));
    req.on("end", () => {
      requests.push({
        path: req.url ?? "",
        authorization: req.headers.authorization,
        contentType: req.headers["content-type"],
        body: Buffer.concat(chunks).toString("latin1"),
      });
      const reply = replies[Math.min(requests.length - 1, replies.length - 1)];
      if (reply) reply(res);
      else res.writeHead(200, { "Content-Type": "application/json" }).end('{"text":""}');
    });
  });
  servers.add(server);
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address() as AddressInfo;
  return { baseUrl: `http://127.0.0.1:${port}/v1`, requests };
}

/** `ms` of 16 kHz mono PCM: a loud tone (speech to the detector) or digital silence. */
function pcm(ms: number, amplitude = 0): Buffer {
  const samples = (16_000 * ms) / 1_000;
  const out = Buffer.alloc(samples * 2);
  for (let i = 0; i < samples; i++) {
    out.writeInt16LE(Math.round(amplitude * Math.sin((2 * Math.PI * 220 * i) / 16_000)), i * 2);
  }
  return out;
}
const speech = (ms: number) => pcm(ms, 8_000);
const silence = (ms: number) => pcm(ms);

/** Feeds audio the way the phone does: small frames whose sizes do not line up with 20 ms. */
function feed(target: { feedAudio(pcm: Buffer): void }, audio: Buffer): void {
  for (let offset = 0; offset < audio.length; offset += 1_234) {
    target.feedAudio(audio.subarray(offset, offset + 1_234));
  }
}

function json(res: ServerResponse, status: number, body: unknown): void {
  res.writeHead(status, { "Content-Type": "application/json" }).end(JSON.stringify(body));
}

describe("OpenAI-compatible dictation", () => {
  it("uploads each paused segment as WAV and grows committedText", async () => {
    const api = await fakeTranscription([
      (res) => json(res, 200, { text: " Run the tests. " }),
      (res) => json(res, 200, { text: "Then ship it. " }),
    ]);
    const provider = new OpenAiSttProvider({
      baseUrl: api.baseUrl,
      model: "whisper-test",
      language: "en",
      resolveApiKey: async () => "sk-host-test",
    });
    const updates: Array<{ text: string; committedText?: string }> = [];
    provider.onToken((update) => updates.push(update));

    const starting = provider.start({ contextualStrings: ["Kubernetes", "Oppi"] });
    // The phone can start sending before the credential resolves; that audio is kept.
    feed(provider, speech(400));
    await expect(starting).resolves.toEqual({ contextApplied: true });
    feed(provider, silence(900));
    feed(provider, speech(400));
    feed(provider, silence(900));
    await waitForCondition(() => updates.length === 2, { description: "two committed segments" });

    expect(updates).toEqual([
      { text: "Run the tests.", committedText: "Run the tests." },
      { text: "Run the tests. Then ship it.", committedText: "Run the tests. Then ship it." },
    ]);
    await expect(provider.stop()).resolves.toEqual({
      text: "Run the tests. Then ship it.",
      committedText: "Run the tests. Then ship it.",
    });

    expect(api.requests).toHaveLength(2);
    for (const request of api.requests) {
      expect(request.path).toBe("/v1/audio/transcriptions");
      expect(request.authorization).toBe("Bearer sk-host-test");
      expect(request.contentType).toMatch(/^multipart\/form-data; boundary=/);
      expect(request.body).toContain('name="file"; filename="audio.wav"');
      expect(request.body).toContain("RIFF");
      expect(request.body).toContain('name="model"');
      expect(request.body).toContain("whisper-test");
      expect(request.body).toContain('name="language"');
      expect(request.body).toContain("en");
      expect(request.body).toContain('name="prompt"');
      expect(request.body).toContain("Kubernetes, Oppi");
    }
  });

  it("keeps a second take's opening audio while its credential resolves", async () => {
    const api = await fakeTranscription([
      (res) => json(res, 200, { text: "First take." }),
      (res) => json(res, 200, { text: "Second take." }),
    ]);
    let releaseKey!: (key: string | undefined) => void;
    let keyCalls = 0;
    const provider = new OpenAiSttProvider({
      baseUrl: api.baseUrl,
      model: "whisper-test",
      resolveApiKey: () => {
        keyCalls += 1;
        if (keyCalls === 1) return Promise.resolve("sk-host-test");
        return new Promise<string | undefined>((resolve) => {
          releaseKey = resolve;
        });
      },
    });

    await provider.start();
    feed(provider, speech(400));
    feed(provider, silence(900));
    await waitForCondition(() => api.requests.length === 1, { description: "take 1 upload" });
    await expect(provider.stop()).resolves.toMatchObject({ text: "First take." });

    // The app reuses one provider per WebSocket: take 2 must not feed the old segmenter.
    const second = provider.start();
    feed(provider, speech(400));
    releaseKey("sk-host-test");
    await second;
    feed(provider, silence(900));
    await waitForCondition(() => api.requests.length === 2, { description: "take 2 upload" });
    await expect(provider.stop()).resolves.toMatchObject({ text: "Second take." });

    expect(api.requests).toHaveLength(2);
    for (const request of api.requests) expect(request.body).toContain("RIFF");
  });

  it("uploads nothing from a take stopped while its credential resolves", async () => {
    const api = await fakeTranscription([(res) => json(res, 200, { text: "Too late." })]);
    let releaseKey!: (key: string | undefined) => void;
    const provider = new OpenAiSttProvider({
      baseUrl: api.baseUrl,
      model: "whisper-test",
      resolveApiKey: () =>
        new Promise<string | undefined>((resolve) => {
          releaseKey = resolve;
        }),
    });

    const starting = provider.start();
    feed(provider, speech(400));
    feed(provider, silence(900));
    await expect(provider.stop()).resolves.toMatchObject({ text: "" });
    releaseKey("sk-host-test");
    await starting;
    // What a stale start leaves behind is cleaned up the way DictationManager does it.
    await provider.stop();

    expect(api.requests).toHaveLength(0);
  });

  it("retries a segment after a 503 and a dropped connection, then commits its text", async () => {
    const api = await fakeTranscription([
      (res) => json(res, 503, { error: "busy" }),
      (res) => res.socket?.destroy(),
      (res) => json(res, 200, { text: "Third time lucky." }),
    ]);
    const provider = new OpenAiSttProvider({
      baseUrl: api.baseUrl,
      model: "whisper-test",
      resolveApiKey: async () => "sk-host-test",
      uploadRetryBaseMs: 5,
    });
    await provider.start();
    feed(provider, speech(400));
    await expect(provider.stop()).resolves.toEqual({
      text: "Third time lucky.",
      committedText: "Third time lucky.",
    });
    expect(api.requests).toHaveLength(3);
    expect(provider.audioRetries).toBe(2);
  });

  it("does not retry an upload that timed out", async () => {
    let requests = 0;
    const fetchFn = (async (_input: RequestInfo | URL, init?: RequestInit) => {
      requests += 1;
      return new Promise<Response>((_resolve, reject) => {
        const signal = init?.signal;
        signal?.addEventListener("abort", () => reject(signal.reason), { once: true });
      });
    }) as typeof fetch;
    const provider = new OpenAiSttProvider({
      baseUrl: "https://host.test/v1",
      model: "whisper-test",
      resolveApiKey: async () => "sk-host-test",
      fetchFn,
      transcriptionTimeoutMs: 20,
      uploadRetryBaseMs: 5,
    });
    await provider.start();
    feed(provider, speech(400));
    await expect(provider.stop()).resolves.toEqual({
      text: "",
      committedText: "",
      incomplete: "stt_audio_lost",
    });
    expect(requests).toBe(1);
    expect(provider.audioRetries).toBe(0);
  });

  it("does not retry a 400, and marks the segment's audio as lost", async () => {
    const api = await fakeTranscription([(res) => json(res, 400, { error: "bad audio" })]);
    const provider = new OpenAiSttProvider({
      baseUrl: api.baseUrl,
      model: "whisper-test",
      resolveApiKey: async () => "sk-host-test",
      uploadRetryBaseMs: 5,
    });
    await provider.start();
    feed(provider, speech(400));
    await expect(provider.stop()).resolves.toEqual({
      text: "",
      committedText: "",
      incomplete: "stt_audio_lost",
    });
    expect(api.requests).toHaveLength(1);
  });

  it("gives up after its retries and keeps the rest of the take", async () => {
    const api = await fakeTranscription([
      (res) => json(res, 200, { text: "First part." }),
      (res) => json(res, 500, {}),
    ]);
    const provider = new OpenAiSttProvider({
      baseUrl: api.baseUrl,
      model: "whisper-test",
      resolveApiKey: async () => "sk-host-test",
      uploadRetryBaseMs: 5,
      maxUploadRetries: 1,
    });
    await provider.start();
    feed(provider, speech(400));
    feed(provider, silence(900));
    await waitForCondition(() => api.requests.length === 1, { description: "first upload" });
    feed(provider, speech(400));
    await expect(provider.stop()).resolves.toEqual({
      text: "First part.",
      committedText: "First part.",
      incomplete: "stt_audio_lost",
    });
    // The first segment and the second one's two attempts.
    expect(api.requests).toHaveLength(3);
  });

  it("leads each upload's prompt with the hints, then the text heard so far", async () => {
    const api = await fakeTranscription([
      (res) => json(res, 200, { text: "We moved the router into Oppi server." }),
      (res) => json(res, 200, { text: "Next, the tests." }),
    ]);
    const provider = new OpenAiSttProvider({
      baseUrl: api.baseUrl,
      model: "whisper-test",
      resolveApiKey: async () => "sk-host-test",
    });
    const updates: string[] = [];
    provider.onToken((update) => updates.push(update.text));
    await provider.start({ contextualStrings: ["Oppi", "Yuwp"] });
    feed(provider, speech(400));
    feed(provider, silence(900));
    await waitForCondition(() => updates.length === 1, { description: "first segment" });
    feed(provider, speech(400));
    await provider.stop();

    expect(api.requests).toHaveLength(2);
    const prompt = (body: string) => /name="prompt"\r\n\r\n([^\r]*)\r\n/.exec(body)?.[1];
    expect(prompt(api.requests[0]?.body ?? "")).toBe("Oppi, Yuwp");
    expect(prompt(api.requests[1]?.body ?? "")).toBe(
      "Oppi, Yuwp. We moved the router into Oppi server.",
    );
  });

  it("joins Chinese segments without a space", async () => {
    const api = await fakeTranscription([
      (res) => json(res, 200, { text: "今天先修这个问题" }),
      (res) => json(res, 200, { text: "然后再跑测试。" }),
    ]);
    const provider = new OpenAiSttProvider({
      baseUrl: api.baseUrl,
      model: "whisper-test",
      resolveApiKey: async () => "sk-host-test",
    });
    await provider.start();
    feed(provider, speech(400));
    feed(provider, silence(900));
    feed(provider, speech(400));
    await expect(provider.stop()).resolves.toMatchObject({
      text: "今天先修这个问题然后再跑测试。",
    });
  });

  it("flushes the open tail on stop", async () => {
    const api = await fakeTranscription([(res) => json(res, 200, { text: "Last words." })]);
    const provider = new OpenAiSttProvider({
      baseUrl: api.baseUrl,
      model: "whisper-test",
      resolveApiKey: async () => "sk-host-test",
    });
    const updates: string[] = [];
    provider.onToken((update) => updates.push(update.text));
    await provider.start();

    feed(provider, speech(400));
    await expect(provider.stop()).resolves.toMatchObject({ text: "Last words." });

    expect(api.requests).toHaveLength(1);
    expect(updates).toEqual(["Last words."]);
  });

  it("aborts an in-flight upload on cancel", async () => {
    let releaseRequest!: () => void;
    const requestStarted = new Promise<void>((resolve) => (releaseRequest = resolve));
    let aborted = false;
    const fetchFn = ((_input: RequestInfo | URL, init?: RequestInit) => {
      releaseRequest();
      return new Promise<Response>((_resolve, reject) => {
        init?.signal?.addEventListener(
          "abort",
          () => {
            aborted = true;
            reject(new DOMException("Aborted", "AbortError"));
          },
          { once: true },
        );
      });
    }) as typeof fetch;
    const provider = new OpenAiSttProvider({
      baseUrl: "https://host.test/v1",
      model: "whisper-test",
      resolveApiKey: async () => "sk-host-test",
      fetchFn,
    });
    const updates: string[] = [];
    provider.onToken((update) => updates.push(update.text));
    await provider.start();
    feed(provider, speech(400));
    feed(provider, silence(900));
    await requestStarted;

    await provider.dispose();
    await waitForCondition(() => aborted, { description: "upload abort" });
    expect(updates).toEqual([]);
  });

  it("turns a 401 from the host into a fatal dictation error", async () => {
    const api = await fakeTranscription([
      (res) => json(res, 401, { error: { message: "invalid api key" } }),
    ]);
    const provider = new OpenAiSttProvider({
      baseUrl: api.baseUrl,
      model: "whisper-test",
      resolveApiKey: async () => "bad-key",
    });
    const manager = new DictationManager(provider);
    const sent: DictationServerMessage[] = [];
    const send = (message: DictationServerMessage): void => {
      sent.push(message);
    };

    manager.handleControlMessage({ type: "dictation_start" }, send);
    await waitForCondition(() => sent.some((message) => message.type === "dictation_ready"), {
      description: "dictation_ready",
    });
    manager.handleAudioData(speech(400));
    manager.handleAudioData(silence(900));
    await waitForCondition(() => api.requests.length === 1, { description: "one upload" });
    manager.handleControlMessage({ type: "dictation_stop" }, send);
    await waitForCondition(() => sent.some((message) => message.type === "dictation_error"), {
      description: "dictation_error",
    });

    expect(sent.at(-1)).toMatchObject({
      type: "dictation_error",
      error:
        "Speech recognition was not accepted by the speech service. Check its credentials, then try again.",
      fatal: true,
    });
  });

  it("refuses to start without the model provider's credential", async () => {
    const provider = new OpenAiSttProvider({
      baseUrl: "https://openrouter.ai/api/v1",
      model: "whisper-test",
      resolveApiKey: async () => undefined,
    });
    await expect(provider.start()).rejects.toBeInstanceOf(SttSessionCreateError);
  });

  it("transcribes a short one-word take (<200 ms speech) on stop without uploading pure silence", async () => {
    const api = await fakeTranscription([(res) => json(res, 200, { text: "Yes" })]);
    const provider = new OpenAiSttProvider({
      baseUrl: api.baseUrl,
      model: "whisper-test",
      resolveApiKey: async () => "sk-host-test",
    });
    await provider.start();
    // 120 ms speech + 100 ms trailing pause before Stop stays under minSpeechMs (200 ms).
    feed(provider, Buffer.concat([speech(120), silence(100)]));
    await expect(provider.stop()).resolves.toEqual({
      text: "Yes",
      committedText: "Yes",
    });
    expect(api.requests).toHaveLength(1);

    // Pure silence on the next take must not upload anything.
    await provider.start();
    feed(provider, silence(600));
    await expect(provider.stop()).resolves.toEqual({
      text: "",
      committedText: "",
    });
    expect(api.requests).toHaveLength(1);
  });

  it("uploads paused segments concurrently while committing updates in spoken order", async () => {
    const resolvers: Array<() => void> = [];
    let inFlight = 0;
    let maxInFlight = 0;
    let requestIndex = 0;
    const fetchFn = (async () => {
      requestIndex += 1;
      const index = requestIndex;
      inFlight += 1;
      maxInFlight = Math.max(maxInFlight, inFlight);
      try {
        if (index === 1) {
          await new Promise<void>((resolve) => {
            resolvers.push(resolve);
          });
          return new Response(JSON.stringify({ text: "First." }), {
            status: 200,
            headers: { "Content-Type": "application/json" },
          });
        }
        return new Response(JSON.stringify({ text: "Second." }), {
          status: 200,
          headers: { "Content-Type": "application/json" },
        });
      } finally {
        inFlight -= 1;
      }
    }) as typeof fetch;

    const provider = new OpenAiSttProvider({
      baseUrl: "https://host.test/v1",
      model: "whisper-test",
      resolveApiKey: async () => "sk-host-test",
      fetchFn,
    });
    const updates: string[] = [];
    provider.onToken((update) => updates.push(update.text));
    await provider.start();

    feed(provider, speech(400));
    feed(provider, silence(900));
    feed(provider, speech(400));
    feed(provider, silence(900));

    // Segment 2 starts uploading while Segment 1 is still in flight, and waits to commit.
    await waitForCondition(() => requestIndex === 2, { description: "both uploads started" });
    expect(maxInFlight).toBe(2);
    expect(updates).toEqual([]);

    resolvers[0]?.();
    await waitForCondition(() => updates.length === 2, { description: "in-order commit" });
    expect(updates).toEqual(["First.", "First. Second."]);
    await expect(provider.stop()).resolves.toEqual({
      text: "First. Second.",
      committedText: "First. Second.",
    });
  });

  it("bounds stop() drain and marks the transcript incomplete when an upload hangs", async () => {
    let requestIndex = 0;
    let hungAborted = false;
    const fetchFn = (async (_input: RequestInfo | URL, init?: RequestInit) => {
      requestIndex += 1;
      if (requestIndex === 1) {
        return new Response(JSON.stringify({ text: "Committed part." }), {
          status: 200,
          headers: { "Content-Type": "application/json" },
        });
      }
      return new Promise<Response>((_resolve, reject) => {
        init?.signal?.addEventListener(
          "abort",
          () => {
            hungAborted = true;
            reject(new DOMException("Aborted", "AbortError"));
          },
          { once: true },
        );
      });
    }) as typeof fetch;

    const provider = new OpenAiSttProvider({
      baseUrl: "https://host.test/v1",
      model: "whisper-test",
      resolveApiKey: async () => "sk-host-test",
      fetchFn,
      stopDrainTimeoutMs: 60,
    });
    await provider.start();

    feed(provider, speech(400));
    feed(provider, silence(900));
    await waitForCondition(() => requestIndex === 1, { description: "first segment uploaded" });
    feed(provider, speech(400));

    const result = await provider.stop();
    expect(result).toEqual({
      text: "Committed part.",
      committedText: "Committed part.",
      incomplete: "stt_final_incomplete",
    });
    expect(hungAborted).toBe(true);
  });

  it("does not hang stop() or reject unhandled when onToken throws", async () => {
    let releaseFirst!: () => void;
    let requestIndex = 0;
    const fetchFn = (async () => {
      requestIndex += 1;
      if (requestIndex === 1) {
        await new Promise<void>((resolve) => {
          releaseFirst = resolve;
        });
        return new Response(JSON.stringify({ text: "First." }), {
          status: 200,
          headers: { "Content-Type": "application/json" },
        });
      }
      return new Response(JSON.stringify({ text: "Second." }), {
        status: 200,
        headers: { "Content-Type": "application/json" },
      });
    }) as typeof fetch;

    const provider = new OpenAiSttProvider({
      baseUrl: "https://host.test/v1",
      model: "whisper-test",
      resolveApiKey: async () => "sk-host-test",
      fetchFn,
      stopDrainTimeoutMs: 100,
    });
    let cbCalls = 0;
    provider.onToken(() => {
      cbCalls += 1;
      throw new Error("downstream send failed");
    });
    await provider.start();

    feed(provider, speech(400));
    feed(provider, silence(900));
    feed(provider, speech(400));
    await waitForCondition(() => requestIndex === 1, { description: "first upload started" });

    const stopping = provider.stop();
    await waitForCondition(() => requestIndex === 2, { description: "second upload started" });
    // Let segment 2 settle in pending before segment 1 finishes so deliver() handles both.
    await Promise.resolve();
    releaseFirst();

    await expect(stopping).resolves.toEqual({
      text: "First. Second.",
      committedText: "First. Second.",
    });
    expect(cbCalls).toBe(2);
  });
});
