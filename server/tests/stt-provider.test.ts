import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { DictationManager } from "../src/dictation-manager.js";
import type { DictationServerMessage } from "../src/dictation-types.js";
import {
  computeStopDeadlineMs,
  SttSessionCreateError,
  StreamingSttProvider,
  type SttTranscriptUpdate,
} from "../src/stt-provider.js";

const BASE = "http://localhost:9999";
const STREAM_URL = `${BASE}/v1/audio/transcriptions/stream`;

interface FetchCall {
  url: string;
  method: string;
  bodyLength?: number;
  body?: Buffer;
  jsonBody?: unknown;
}

type ResponseFactory = () => Response | Promise<Response>;

function jsonResponse(body: unknown, status = 200): ResponseFactory {
  return () =>
    new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });
}

function errorResponse(status: number): ResponseFactory {
  return () => new Response("", { status });
}

function createMockFetch(
  handlers: Array<{ match: (url: string, method: string) => boolean; response: ResponseFactory }>,
): { fetchFn: typeof globalThis.fetch; calls: FetchCall[] } {
  const calls: FetchCall[] = [];

  const fetchFn = async (input: string | URL | Request, init?: RequestInit): Promise<Response> => {
    const url =
      typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    const method = init?.method ?? "GET";
    const rawBody = init?.body;
    let body: Buffer | undefined;
    if (rawBody instanceof Uint8Array) {
      body = Buffer.from(rawBody);
    } else if (rawBody instanceof ArrayBuffer) {
      body = Buffer.from(rawBody);
    }
    const bodyLength = body?.length;
    let jsonBody: unknown;
    if (typeof rawBody === "string") {
      try {
        jsonBody = JSON.parse(rawBody) as unknown;
      } catch {
        jsonBody = undefined;
      }
    }
    calls.push({ url, method, bodyLength, body, jsonBody });

    for (const h of handlers) {
      if (h.match(url, method)) return h.response();
    }
    throw new Error(`Unexpected fetch request: ${method} ${url}`);
  };

  return { fetchFn: fetchFn as typeof globalThis.fetch, calls };
}

const isCreate = (url: string, method: string): boolean => method === "POST" && url === STREAM_URL;
const isFeed = (url: string, method: string): boolean =>
  method === "POST" && url.startsWith(STREAM_URL + "/");
const isDelete = (url: string, method: string): boolean =>
  method === "DELETE" && url.startsWith(STREAM_URL + "/");

async function flush(): Promise<void> {
  for (let i = 0; i < 10; i++) {
    vi.advanceTimersByTime(0);
    await Promise.resolve();
  }
}

function makeProvider(
  fetchFn: typeof globalThis.fetch,
  feedIntervalMs = 100,
): StreamingSttProvider {
  return new StreamingSttProvider({ endpoint: BASE, model: "test-model" }, fetchFn, feedIntervalMs);
}

function createBodies(calls: FetchCall[]): unknown[] {
  return calls.filter((c) => isCreate(c.url, c.method)).map((c) => c.jsonBody);
}

/** s16le 16kHz mono: 200ms = 6400 bytes, 0.9s = 28800, 1.2s = 38400, 1.5s = 48000, 6s = 192000. */
const STARTUP_FEED_BYTES = 6400;
const PREVIEW_JUMP_BYTES = 48_000;
const STARTUP_MAX_AUDIO_BYTES = 6 * 32_000;
const STARTUP_MAX_DURATION_MS = 6_000;
const PREVIEW_MIN_BYTES = 28_800;
const PREVIEW_MAX_BYTES = 38_400;

function patternPcm(bytes: number, start = 0): Buffer {
  const buf = Buffer.alloc(bytes);
  for (let i = 0; i < bytes; i++) buf[i] = (start + i) % 256;
  return buf;
}

function feedPcmCalls(calls: FetchCall[]): FetchCall[] {
  return calls.filter((c) => isFeed(c.url, c.method));
}

function pcmFromInit(init?: RequestInit): Buffer {
  const rawBody = init?.body;
  if (rawBody instanceof Uint8Array) return Buffer.from(rawBody);
  if (rawBody instanceof ArrayBuffer) return Buffer.from(rawBody);
  return Buffer.alloc(0);
}

async function waitUntil(predicate: () => boolean, label: string): Promise<void> {
  for (let i = 0; i < 200; i++) {
    if (predicate()) return;
    await Promise.resolve();
  }
  throw new Error(`waitUntil timed out: ${label}`);
}

function expectPreviewWindowVisited(sizes: number[]): void {
  let cumulative = 0;
  let visited = false;
  for (const size of sizes) {
    if (!visited) {
      expect(size).toBeLessThan(PREVIEW_JUMP_BYTES);
    }
    cumulative += size;
    if (cumulative > PREVIEW_MIN_BYTES && cumulative <= PREVIEW_MAX_BYTES) {
      visited = true;
    }
  }
  expect(visited).toBe(true);
}

function concatFeedBodies(calls: FetchCall[]): Buffer {
  return Buffer.concat(feedPcmCalls(calls).map((c) => c.body ?? Buffer.alloc(0)));
}

describe("StreamingSttProvider", () => {
  beforeEach(() => {
    vi.useFakeTimers();
  });

  afterEach(() => {
    vi.useRealTimers();
  });

  it("does not create a session until start()", async () => {
    const { fetchFn, calls } = createMockFetch([
      { match: isCreate, response: jsonResponse({ session_id: "s1" }) },
      { match: isDelete, response: jsonResponse({ text: "" }) },
    ]);

    const provider = makeProvider(fetchFn);
    await flush();
    expect(calls).toHaveLength(0);

    await provider.start();
    expect(calls.filter((c) => isCreate(c.url, c.method))).toHaveLength(1);
    await provider.dispose();
  });

  it("start -> feedAudio -> stop: correct API sequence", async () => {
    let sessionCounter = 0;
    const { fetchFn, calls } = createMockFetch([
      { match: isCreate, response: () => jsonResponse({ session_id: `s${++sessionCounter}` })() },
      { match: isFeed, response: jsonResponse({ text: "hello world" }) },
      { match: isDelete, response: jsonResponse({ text: "hello world final" }) },
    ]);

    const provider = makeProvider(fetchFn);
    const tokens: string[] = [];
    provider.onToken((update) => tokens.push(update.text));
    await provider.start();

    expect(calls.filter((c) => isCreate(c.url, c.method))).toHaveLength(1);

    provider.feedAudio(Buffer.from([1, 2, 3, 4]));
    vi.advanceTimersByTime(100);
    await flush();

    expect(calls.filter((c) => isFeed(c.url, c.method)).length).toBeGreaterThanOrEqual(1);
    expect(tokens).toEqual(["hello world"]);

    const result = await provider.stop();
    expect(result.text).toBe("hello world final");
    expect(calls.some((c) => isDelete(c.url, c.method) && c.url === `${STREAM_URL}/s1`)).toBe(true);
  });

  it("emits a segment commit even when the visible text does not change", async () => {
    let feedCount = 0;
    const { fetchFn } = createMockFetch([
      { match: isCreate, response: jsonResponse({ session_id: "s1" }) },
      {
        match: isFeed,
        response: () => {
          feedCount += 1;
          if (feedCount === 1) {
            return jsonResponse({
              text: "hello world",
              committed_text: "",
              active_text: "hello world",
            })();
          }
          return jsonResponse({
            text: "hello world",
            committed_text: "hello world",
            active_text: "",
            batch_corrected: true,
          })();
        },
      },
      { match: isDelete, response: jsonResponse({ text: "hello world" }) },
    ]);

    const provider = makeProvider(fetchFn);
    const updates: Array<{ text: string; snap: boolean }> = [];
    provider.onToken((update) => updates.push({ text: update.text, snap: update.snap === true }));
    await provider.start();

    provider.feedAudio(Buffer.from([1, 2]));
    vi.advanceTimersByTime(100);
    await flush();

    provider.feedAudio(Buffer.from([3, 4]));
    vi.advanceTimersByTime(100);
    await flush();

    expect(updates).toEqual([
      { text: "hello world", snap: false },
      { text: "hello world", snap: true },
    ]);

    await provider.stop();
  });

  it("start() called twice: first session is DELETE'd", async () => {
    let sessionCounter = 0;
    const { fetchFn, calls } = createMockFetch([
      { match: isCreate, response: () => jsonResponse({ session_id: `s${++sessionCounter}` })() },
      { match: isFeed, response: jsonResponse({ text: "hi" }) },
      { match: isDelete, response: jsonResponse({ text: "done" }) },
    ]);

    const provider = makeProvider(fetchFn);
    await provider.start();
    await provider.start();
    await flush();

    expect(
      calls.some((c) => isDelete(c.url, c.method) && c.url === `${STREAM_URL}/s1?discard=true`),
    ).toBe(true);
    await provider.stop();
  });

  it("stop without start does not throw", async () => {
    const { fetchFn, calls } = createMockFetch([
      { match: isDelete, response: jsonResponse({ text: "" }) },
    ]);

    const provider = makeProvider(fetchFn);
    const result = await provider.stop();
    expect(result.text).toBe("");
    expect(calls).toHaveLength(0);
  });

  it("handles 404 on feed by recreating session with the same take context", async () => {
    let sessionCounter = 0;
    let feedStatus = 200;
    const { fetchFn, calls } = createMockFetch([
      { match: isCreate, response: () => jsonResponse({ session_id: `s${++sessionCounter}` })() },
      {
        match: isFeed,
        response: () => {
          if (feedStatus === 404) return errorResponse(404)();
          return jsonResponse({ text: "recovered" })();
        },
      },
      { match: isDelete, response: jsonResponse({ text: "done" }) },
    ]);

    const provider = makeProvider(fetchFn);
    const updates: SttTranscriptUpdate[] = [];
    provider.onToken((update) => updates.push(update));
    await provider.start({ contextualStrings: ["Yuwp"] });

    provider.feedAudio(Buffer.from([1, 2]));
    vi.advanceTimersByTime(100);
    await flush();
    expect(updates).toEqual([{ text: "recovered" }]);

    feedStatus = 404;
    provider.feedAudio(Buffer.from([3, 4]));
    vi.advanceTimersByTime(100);
    await flush();

    feedStatus = 200;
    provider.feedAudio(Buffer.from([5, 6]));
    vi.advanceTimersByTime(100);
    await flush();
    // The new session only heard audio from the recreate on: the lost session's text leads it,
    // and its first text shows even when it repeats the old one.
    expect(updates).toEqual([{ text: "recovered" }, { text: "recovered recovered" }]);
    // The chunk the stale session refused is replayed into the new one, ahead of later audio.
    const s2Feeds = calls.filter((c) => isFeed(c.url, c.method) && c.url === `${STREAM_URL}/s2`);
    expect(Buffer.concat(s2Feeds.map((c) => c.body ?? Buffer.alloc(0)))).toEqual(
      Buffer.from([3, 4, 5, 6]),
    );

    const creates = createBodies(calls);
    expect(creates.length).toBeGreaterThanOrEqual(2);
    for (const body of creates) {
      expect(body).toEqual({
        model: "test-model",
        stream_config: { contextual_strings: ["Yuwp"] },
      });
    }

    // The final keeps the lost session's text, flagged because that part has no backend final.
    await expect(provider.stop()).resolves.toEqual({
      text: "recovered done",
      incomplete: "stt_final_incomplete",
    });
  });

  it("dispose discards the active session without a final pass", async () => {
    const { fetchFn, calls } = createMockFetch([
      { match: isCreate, response: jsonResponse({ session_id: "s1" }) },
      { match: isDelete, response: jsonResponse({ session_id: "s1", discarded: true }) },
    ]);

    const provider = makeProvider(fetchFn);
    await provider.start();
    await provider.dispose();

    expect(
      calls.some((c) => isDelete(c.url, c.method) && c.url === `${STREAM_URL}/s1?discard=true`),
    ).toBe(true);
  });

  it("dispose with no active session does not fetch", async () => {
    const { fetchFn, calls } = createMockFetch([]);
    const provider = makeProvider(fetchFn);
    await provider.dispose();
    expect(calls).toHaveLength(0);
  });

  describe("a canceled take's slow cleanup", () => {
    /** Engine whose DELETEs of the first session hang until `releaseFirstDelete()`. */
    function slowFirstDeleteEngine() {
      let sessionCounter = 0;
      const heldDeletes: Array<() => void> = [];
      const engine = {
        /** The next feed answers 404 (session gone), once. */
        loseNextSession: false,
        releaseFirstDelete: () => heldDeletes.splice(0).forEach((release) => release()),
      };
      const mock = createMockFetch([
        { match: isCreate, response: () => jsonResponse({ session_id: `s${++sessionCounter}` })() },
        {
          match: isFeed,
          response: () => {
            if (!engine.loseNextSession) return jsonResponse({ text: "next" })();
            engine.loseNextSession = false;
            return errorResponse(404)();
          },
        },
        {
          match: (url, method) => isDelete(url, method) && url === `${STREAM_URL}/s1?discard=true`,
          response: () =>
            new Promise<Response>((resolve) => {
              heldDeletes.push(() => resolve(new Response("")));
            }),
        },
        { match: isDelete, response: jsonResponse({ text: "next final" }) },
      ]);
      return { ...mock, engine };
    }

    it("leaves the next take's session in place once it finishes", async () => {
      const { fetchFn, calls, engine } = slowFirstDeleteEngine();
      const provider = makeProvider(fetchFn);
      await provider.start();

      const disposing = provider.dispose();
      await provider.start();
      engine.releaseFirstDelete();
      await disposing;

      provider.feedAudio(Buffer.from([1, 2]));
      vi.advanceTimersByTime(100);
      await flush();
      const s2Feeds = calls.filter((c) => isFeed(c.url, c.method) && c.url === `${STREAM_URL}/s2`);
      expect(Buffer.concat(s2Feeds.map((c) => c.body ?? Buffer.alloc(0)))).toEqual(
        Buffer.from([1, 2]),
      );

      expect(await provider.stop()).toEqual({ text: "next final" });
      expect(calls.filter((c) => isDelete(c.url, c.method)).map((c) => c.url)).toEqual([
        `${STREAM_URL}/s1?discard=true`,
        `${STREAM_URL}/s2`,
      ]);
    });

    it("leaves the next take's hints for a mid-take session recreate", async () => {
      const { fetchFn, calls, engine } = slowFirstDeleteEngine();
      const provider = makeProvider(fetchFn);
      await provider.start({ contextualStrings: ["Yuwp"] });

      const disposing = provider.dispose();
      await provider.start({ contextualStrings: ["Oppi"] });
      engine.releaseFirstDelete();
      await disposing;

      engine.loseNextSession = true;
      provider.feedAudio(Buffer.from([1, 2]));
      vi.advanceTimersByTime(100);
      await flush();

      expect(createBodies(calls)).toEqual([
        { model: "test-model", stream_config: { contextual_strings: ["Yuwp"] } },
        { model: "test-model", stream_config: { contextual_strings: ["Oppi"] } },
        { model: "test-model", stream_config: { contextual_strings: ["Oppi"] } },
      ]);
      await provider.stop();
    });
  });

  it("start throws when backend is down", async () => {
    const { fetchFn } = createMockFetch([{ match: isCreate, response: errorResponse(500) }]);
    const provider = makeProvider(fetchFn);
    await expect(provider.start()).rejects.toThrow();
    await provider.dispose();
  });

  it("start throws when fetch fails entirely", async () => {
    const { fetchFn } = createMockFetch([
      {
        match: isCreate,
        response: () => {
          throw new Error("fetch failed");
        },
      },
    ]);
    const provider = makeProvider(fetchFn);
    await expect(provider.start()).rejects.toThrow(SttSessionCreateError);
    await expect(provider.start()).rejects.toMatchObject({ category: "network" });
  });

  it("tells the user what to do when the speech service dies after the health check", async () => {
    const { fetchFn } = createMockFetch([
      {
        match: isCreate,
        response: () => {
          throw new Error("fetch failed");
        },
      },
    ]);
    const provider = makeProvider(fetchFn);
    const error = await provider.start().then(
      () => undefined,
      (e: unknown) => e as Error,
    );
    // This message is what the phone shows: no provider jargon or error-category tags.
    expect(error?.message).toBeTruthy();
    expect(error?.message).not.toMatch(/\((network|auth|http_error|invalid_response)\)/);
  });

  it("after startup, feed timer concatenates multiple queued chunks into one request", async () => {
    const { fetchFn, calls } = createMockFetch([
      { match: isCreate, response: jsonResponse({ session_id: "s1" }) },
      { match: isFeed, response: jsonResponse({ text: "concat" }) },
      { match: isDelete, response: jsonResponse({ text: "done" }) },
    ]);

    const provider = makeProvider(fetchFn);
    await provider.start();

    provider.feedAudio(Buffer.from([9, 9]));
    await flush();
    const afterStartupFeeds = feedPcmCalls(calls).length;
    expect(afterStartupFeeds).toBeGreaterThanOrEqual(1);

    provider.feedAudio(Buffer.from([1, 2]));
    provider.feedAudio(Buffer.from([3, 4]));
    provider.feedAudio(Buffer.from([5, 6]));
    expect(feedPcmCalls(calls).length).toBe(afterStartupFeeds);

    vi.advanceTimersByTime(100);
    await Promise.resolve();
    expect(feedPcmCalls(calls).length).toBe(afterStartupFeeds + 1);
    expect(
      feedPcmCalls(calls)
        .at(-1)
        ?.body?.equals(Buffer.from([1, 2, 3, 4, 5, 6])),
    ).toBe(true);

    await provider.stop();
  });

  it("stop waits for in-flight feed and drains queued audio before deleting the session", async () => {
    let releaseFirstFeed: (() => void) | null = null;
    let nonEmptyFeedCount = 0;
    const callOrder: string[] = [];

    const fetchFn = (async (
      input: string | URL | Request,
      init?: RequestInit,
    ): Promise<Response> => {
      const url =
        typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      const method = init?.method ?? "GET";

      if (method === "POST" && url === STREAM_URL) {
        callOrder.push("create");
        return new Response(JSON.stringify({ session_id: "s1" }), {
          status: 200,
          headers: { "Content-Type": "application/json" },
        });
      }

      if (method === "POST" && url === `${STREAM_URL}/s1`) {
        nonEmptyFeedCount += 1;
        callOrder.push(`feed-${nonEmptyFeedCount}`);
        if (nonEmptyFeedCount === 1) {
          await new Promise<void>((resolve) => {
            releaseFirstFeed = resolve;
          });
        }
        return new Response(JSON.stringify({ text: `chunk ${nonEmptyFeedCount}` }), {
          status: 200,
          headers: { "Content-Type": "application/json" },
        });
      }

      if (method === "DELETE" && url === `${STREAM_URL}/s1`) {
        callOrder.push("delete");
        return new Response(JSON.stringify({ text: "done" }), {
          status: 200,
          headers: { "Content-Type": "application/json" },
        });
      }

      return new Response("Not found", { status: 404 });
    }) as typeof globalThis.fetch;

    const provider = makeProvider(fetchFn);
    await provider.start();

    provider.feedAudio(Buffer.from([1]));
    vi.advanceTimersByTime(100);
    await Promise.resolve();
    expect(callOrder).toContain("feed-1");

    provider.feedAudio(Buffer.from([2]));
    const stopPromise = provider.stop();
    await Promise.resolve();

    expect(callOrder).not.toContain("delete");
    releaseFirstFeed?.();

    await stopPromise;
    expect(callOrder.slice(0, 4)).toEqual(["create", "feed-1", "feed-2", "delete"]);
  });

  it("stop during a pending create releases the new session instead of feeding it", async () => {
    let releaseCreate: () => void = () => {};
    const { fetchFn, calls } = createMockFetch([
      {
        match: isCreate,
        response: async () => {
          await new Promise<void>((resolve) => (releaseCreate = resolve));
          return jsonResponse({ session_id: "s1" })();
        },
      },
      { match: isFeed, response: jsonResponse({ text: "" }) },
      { match: isDelete, response: jsonResponse({ text: "" }) },
    ]);
    const provider = makeProvider(fetchFn);

    const starting = provider.start();
    provider.feedAudio(Buffer.from([1, 2, 3]));
    await provider.stop();
    releaseCreate();
    await starting;
    await flush();
    vi.advanceTimersByTime(1000);
    await flush();

    expect(calls.filter((c) => isDelete(c.url, c.method)).map((c) => c.url)).toEqual([
      `${STREAM_URL}/s1?discard=true`,
    ]);
    expect(calls.some((c) => isFeed(c.url, c.method))).toBe(false);
  });

  it("handles 404 on feed when session recreation also fails", async () => {
    let sessionCounter = 0;
    let createShouldFail = false;
    const { fetchFn, calls } = createMockFetch([
      {
        match: isCreate,
        response: () => {
          if (createShouldFail) return errorResponse(500)();
          return jsonResponse({ session_id: `s${++sessionCounter}` })();
        },
      },
      { match: isFeed, response: errorResponse(404) },
      { match: isDelete, response: jsonResponse({ text: "done" }) },
    ]);

    const provider = makeProvider(fetchFn);
    await provider.start();
    createShouldFail = true;
    provider.feedAudio(Buffer.from([1, 2]));
    vi.advanceTimersByTime(100);
    await flush();
    expect(calls.filter((c) => isCreate(c.url, c.method)).length).toBeGreaterThanOrEqual(1);
    // The refused chunk has no session left to reach, so the take must not finish as if whole.
    await expect(provider.stop()).resolves.toEqual({ text: "", incomplete: "stt_audio_lost" });
  });

  it("replays a chunk whose upload failed once the backend recovers", async () => {
    let feedShouldThrow = false;
    const { fetchFn, calls } = createMockFetch([
      { match: isCreate, response: jsonResponse({ session_id: "s1" }) },
      {
        match: isFeed,
        response: () => {
          if (feedShouldThrow) throw new Error("network timeout");
          return jsonResponse({ text: "ok" })();
        },
      },
      { match: isDelete, response: jsonResponse({ text: "done" }) },
    ]);

    const provider = makeProvider(fetchFn);
    const tokens: string[] = [];
    provider.onToken((update) => tokens.push(update.text));
    await provider.start();

    provider.feedAudio(Buffer.from([1, 2]));
    vi.advanceTimersByTime(100);
    await flush();
    expect(tokens).toEqual(["ok"]);

    feedShouldThrow = true;
    provider.feedAudio(Buffer.from([3, 4]));
    vi.advanceTimersByTime(100);
    await flush();
    expect(tokens).toEqual(["ok"]);

    feedShouldThrow = false;
    provider.feedAudio(Buffer.from([5, 6]));
    vi.advanceTimersByTime(100);
    await flush();

    const feeds = feedPcmCalls(calls);
    expect(feeds.at(-2)?.body).toEqual(Buffer.from([3, 4]));
    expect(feeds.at(-1)?.body).toEqual(Buffer.from([3, 4, 5, 6]));
    expect(provider.audioRetries).toBe(1);
    await expect(provider.stop()).resolves.toEqual({ text: "done" });
  });

  it("marks the take incomplete, keeping the backend's final, once a chunk exhausts its retries", async () => {
    const { fetchFn, calls } = createMockFetch([
      { match: isCreate, response: jsonResponse({ session_id: "s1" }) },
      { match: isFeed, response: errorResponse(503) },
      { match: isDelete, response: jsonResponse({ text: "partial" }) },
    ]);

    const provider = makeProvider(fetchFn);
    await provider.start();
    provider.feedAudio(Buffer.from([1, 2]));
    for (let i = 0; i < 6; i++) await vi.advanceTimersByTimeAsync(100);

    // One upload plus three retries, then the take stops feeding.
    expect(feedPcmCalls(calls)).toHaveLength(4);
    expect(feedPcmCalls(calls).every((c) => c.body?.equals(Buffer.from([1, 2])))).toBe(true);
    provider.feedAudio(Buffer.from([3, 4]));
    await vi.advanceTimersByTimeAsync(300);
    expect(feedPcmCalls(calls)).toHaveLength(4);

    await expect(provider.stop()).resolves.toEqual({
      text: "partial",
      incomplete: "stt_audio_lost",
    });
    expect(provider.audioRetries).toBe(3);
    expect(calls.some((c) => isDelete(c.url, c.method))).toBe(true);
  });

  it("stop retries an unsent chunk a bounded number of times, then marks the take incomplete", async () => {
    const { fetchFn, calls } = createMockFetch([
      { match: isCreate, response: jsonResponse({ session_id: "s1" }) },
      { match: isFeed, response: jsonResponse({ text: "hello" }) },
      { match: isDelete, response: jsonResponse({ text: "hello" }) },
    ]);
    let feedsDown = false;
    const flaky = (async (input: string | URL | Request, init?: RequestInit) => {
      const method = init?.method ?? "GET";
      if (feedsDown && method === "POST" && String(input).startsWith(`${STREAM_URL}/`)) {
        calls.push({ url: String(input), method });
        throw new Error("ECONNRESET");
      }
      return fetchFn(input, init);
    }) as typeof globalThis.fetch;

    const provider = makeProvider(flaky);
    await provider.start();
    provider.feedAudio(Buffer.from([1, 2]));
    await vi.advanceTimersByTimeAsync(100);

    feedsDown = true;
    provider.feedAudio(Buffer.from([3, 4]));
    const stopped = provider.stop();
    const outcome = expect(stopped).resolves.toEqual({
      text: "hello",
      incomplete: "stt_audio_lost",
    });
    await vi.advanceTimersByTimeAsync(1_000);
    await outcome;
    // One delivered chunk, then the unsent one tried four times.
    expect(feedPcmCalls(calls)).toHaveLength(5);
  });

  it.each([
    ["times out", () => Promise.reject(new DOMException("timed out", "TimeoutError"))],
    ["answers with an error", () => Promise.resolve(new Response("", { status: 500 }))],
    ["lost the session", () => Promise.resolve(new Response("", { status: 404 }))],
  ])("keeps the last partial but marks it incomplete when the stop %s", async (_, del) => {
    const { fetchFn } = createMockFetch([
      { match: isCreate, response: jsonResponse({ session_id: "s1" }) },
      { match: isFeed, response: jsonResponse({ text: "hello wor" }) },
      { match: isDelete, response: del },
    ]);

    const provider = makeProvider(fetchFn);
    const tokens: string[] = [];
    provider.onToken((update) => tokens.push(update.text));
    await provider.start();
    provider.feedAudio(Buffer.from([1, 2]));
    await vi.advanceTimersByTimeAsync(100);
    expect(tokens).toEqual(["hello wor"]);

    await expect(provider.stop()).resolves.toEqual({
      text: "hello wor",
      incomplete: "stt_final_incomplete",
    });
  });

  describe("stop on a stalled engine", () => {
    /** Engine that accepts the create and then answers the requests `stalls` picks only by aborting. */
    function stallingEngine(stalls: (url: string, method: string, feedIndex: number) => boolean) {
      const open = new Set<string>();
      const seen: string[] = [];
      let feeds = 0;
      const fetchFn = (async (input: string | URL | Request, init?: RequestInit) => {
        const url = String(input);
        const method = init?.method ?? "GET";
        if (isFeed(url, method)) feeds += 1;
        const label = `${method} ${url.slice(STREAM_URL.length) || "/"}`;
        seen.push(label);
        if (isCreate(url, method)) return jsonResponse({ session_id: "s1" })();
        if (!stalls(url, method, feeds)) {
          if (isFeed(url, method)) return jsonResponse({ text: "hello wor" })();
          if (isDelete(url, method)) return jsonResponse({ text: "hello world" })();
          return errorResponse(404)();
        }
        const id = `${label}#${seen.length}`;
        open.add(id);
        return new Promise<Response>((_, reject) => {
          const signal = init?.signal;
          signal?.addEventListener("abort", () => {
            open.delete(id);
            reject(signal.reason);
          });
        });
      }) as typeof globalThis.fetch;
      return { fetchFn, open, seen };
    }

    async function startWithPartial(
      fetchFn: typeof globalThis.fetch,
    ): Promise<StreamingSttProvider> {
      const provider = makeProvider(fetchFn);
      await provider.start();
      provider.feedAudio(Buffer.from([1, 2]));
      await vi.advanceTimersByTimeAsync(100);
      return provider;
    }

    /** Advance the clock until `stop` settles; returns the fake milliseconds it took, or null. */
    async function settleWithin(stop: Promise<unknown>, capMs: number): Promise<number | null> {
      let settled = false;
      void stop.finally(() => (settled = true));
      for (let elapsed = 0; elapsed <= capMs; elapsed += 50) {
        await vi.advanceTimersByTimeAsync(elapsed === 0 ? 0 : 50);
        if (settled) return elapsed;
      }
      return null;
    }

    it("ends within 3 s with the text so far, marked incomplete, when audio uploads hang", async () => {
      const engine = stallingEngine(
        (url, method, feedIndex) => isFeed(url, method) && feedIndex > 1,
      );
      const provider = await startWithPartial(engine.fetchFn);

      provider.feedAudio(Buffer.from([3, 4]));
      const stopped = provider.stop();
      const elapsed = await settleWithin(stopped, 3_100);

      expect(elapsed).not.toBeNull();
      await expect(stopped).resolves.toEqual({
        text: "hello wor",
        incomplete: "stt_final_incomplete",
      });
      // The hung upload was released and the upstream session is discarded without a final pass.
      expect(engine.open.size).toBe(0);
      expect(engine.seen.filter((s) => s.startsWith("DELETE"))).toEqual([
        "DELETE /s1?discard=true",
      ]);
    });

    it("ends within 3 s with the text so far, marked incomplete, when the final hangs", async () => {
      const engine = stallingEngine((url, method) => isDelete(url, method));
      const provider = await startWithPartial(engine.fetchFn);

      const stopped = provider.stop();
      const elapsed = await settleWithin(stopped, 3_100);

      expect(elapsed).not.toBeNull();
      await expect(stopped).resolves.toEqual({
        text: "hello wor",
        incomplete: "stt_final_incomplete",
      });
      expect(engine.open.size).toBe(0);
    });

    it("lets a slow but answering engine finish its full final inside the cap", async () => {
      const { fetchFn } = createMockFetch([
        { match: isCreate, response: jsonResponse({ session_id: "s1" }) },
        { match: isFeed, response: jsonResponse({ text: "hello wor" }) },
        {
          match: isDelete,
          response: async () => {
            await new Promise((resolve) => setTimeout(resolve, 2_500));
            return jsonResponse({ text: "hello world" })();
          },
        },
      ]);
      const provider = await startWithPartial(fetchFn);

      const stopped = provider.stop();
      expect(await settleWithin(stopped, 3_100)).not.toBeNull();
      await expect(stopped).resolves.toEqual({ text: "hello world" });
    });

    it("ignores an upload that answers after its take was cut off", async () => {
      // Some transports answer despite the abort; that late answer must not reach the next take.
      let lateFeed: (() => void) | null = null;
      let takeTwo = false;
      const fetchFn = (async (input: string | URL | Request, init?: RequestInit) => {
        const url = String(input);
        const method = init?.method ?? "GET";
        if (isCreate(url, method)) return jsonResponse({ session_id: takeTwo ? "s2" : "s1" })();
        if (isDelete(url, method)) {
          return takeTwo
            ? jsonResponse({ text: "second take" })()
            : new Promise<Response>(() => {});
        }
        if (isFeed(url, method) && !takeTwo && lateFeed === null) {
          return new Promise<Response>((resolve) => {
            lateFeed = () => resolve(jsonResponse({ text: "ghost" })());
          });
        }
        return jsonResponse({ text: takeTwo ? "second" : "first" })();
      }) as typeof globalThis.fetch;

      const provider = makeProvider(fetchFn);
      const tokens: string[] = [];
      provider.onToken((update) => tokens.push(update.text));
      await provider.start();
      provider.feedAudio(Buffer.from([1, 2]));
      await vi.advanceTimersByTimeAsync(0);
      const first = provider.stop();
      expect(await settleWithin(first, 3_100)).not.toBeNull();
      await expect(first).resolves.toEqual({ text: "", incomplete: "stt_final_incomplete" });

      takeTwo = true;
      await provider.start();
      const release = lateFeed as (() => void) | null;
      release?.();
      await vi.advanceTimersByTimeAsync(0);
      provider.feedAudio(Buffer.from([3, 4]));
      await vi.advanceTimersByTimeAsync(100);

      await expect(provider.stop()).resolves.toEqual({ text: "second take" });
      expect(tokens).toEqual(["second"]);
    });

    it("scales the stop deadline with take length (3 s floor, 60 s cap)", () => {
      expect(computeStopDeadlineMs(0)).toBe(3_000);
      expect(computeStopDeadlineMs(-100)).toBe(3_000);
      // 30 s of 16 kHz mono s16le PCM -> 3 s + 6 s = 9 s
      expect(computeStopDeadlineMs(30 * 32_000)).toBe(9_000);
      // 60 s -> 3 s + 12 s = 15 s
      expect(computeStopDeadlineMs(60 * 32_000)).toBe(15_000);
      // 10 min -> capped at 60 s
      expect(computeStopDeadlineMs(600 * 32_000)).toBe(60_000);
    });

    it("lets a long take finish a slow final pass beyond 3 s and 10 s without marking it incomplete", async () => {
      const { fetchFn } = createMockFetch([
        { match: isCreate, response: jsonResponse({ session_id: "s1" }) },
        { match: isFeed, response: jsonResponse({ text: "long partial" }) },
        {
          match: isDelete,
          response: async () => {
            // 11 s exceeds both the old 3 s stop deadline and the old 10 s DELETE timeout,
            // but fits inside a 60 s take's 15 s scaled deadline.
            await new Promise((resolve) => setTimeout(resolve, 11_000));
            return jsonResponse({ text: "long complete final" })();
          },
        },
      ]);
      const provider = makeProvider(fetchFn);
      await provider.start();
      // Feed 60 s of 16 kHz mono s16le PCM (60 * 32_000 bytes).
      provider.feedAudio(Buffer.alloc(60 * 32_000));
      await vi.advanceTimersByTimeAsync(1_000);

      const stopped = provider.stop();
      expect(await settleWithin(stopped, 12_000)).not.toBeNull();
      await expect(stopped).resolves.toEqual({ text: "long complete final" });
    });

    it("resets the scaled stop deadline back to the 3 s floor on a subsequent short take", async () => {
      let takeIndex = 0;
      const engine = stallingEngine((url, method) => takeIndex === 2 && isDelete(url, method));
      const provider = makeProvider(engine.fetchFn);

      takeIndex = 1;
      await provider.start();
      provider.feedAudio(Buffer.alloc(60 * 32_000));
      await vi.advanceTimersByTimeAsync(1_000);
      await expect(provider.stop()).resolves.toEqual({ text: "hello world" });

      takeIndex = 2;
      await provider.start();
      provider.feedAudio(Buffer.from([1, 2]));
      await vi.advanceTimersByTimeAsync(100);
      const stopped = provider.stop();
      const elapsed = await settleWithin(stopped, 3_100);
      expect(elapsed).not.toBeNull();
      await expect(stopped).resolves.toEqual({
        text: "hello wor",
        incomplete: "stt_final_incomplete",
      });
    });
  });

  describe("model label", () => {
    const INFO_URL = `${BASE}/v1/info`;

    it("reports the engine's own model id while still requesting the configured one", async () => {
      let infoModel: string | undefined = "mlx-community--Confucius4-R2T2-8bit";
      const { fetchFn, calls } = createMockFetch([
        {
          match: (url, method) => method === "GET" && url === INFO_URL,
          response: () =>
            infoModel === undefined
              ? errorResponse(503)()
              : jsonResponse({ status: "ready", model: infoModel })(),
        },
        { match: isCreate, response: jsonResponse({ session_id: "s1" }) },
        { match: isDelete, response: jsonResponse({ text: "" }) },
      ]);

      const provider = makeProvider(fetchFn);
      expect(provider.model).toBe("test-model");
      const manager = new DictationManager(provider);
      const sent: DictationServerMessage[] = [];
      manager.handleControlMessage({ type: "dictation_start" }, (msg) => sent.push(msg));
      await flush();

      expect(sent).toContainEqual(
        expect.objectContaining({
          type: "dictation_ready",
          sttModel: "mlx-community--Confucius4-R2T2-8bit",
        }),
      );
      expect(createBodies(calls)).toEqual([{ model: "test-model" }]);
      manager.handleControlMessage({ type: "dictation_stop" }, (msg) => sent.push(msg));
      await flush();

      // A failed info read keeps the last id the engine reported.
      infoModel = undefined;
      await provider.start();
      expect(provider.model).toBe("mlx-community--Confucius4-R2T2-8bit");
      await provider.dispose();
    });

    it("keeps the configured id for an engine without /v1/info", async () => {
      const { fetchFn } = createMockFetch([
        { match: isCreate, response: jsonResponse({ session_id: "s1" }) },
        { match: isDelete, response: jsonResponse({ text: "" }) },
      ]);
      const provider = makeProvider(fetchFn);
      await provider.start();
      expect(provider.model).toBe("test-model");
      await provider.dispose();
    });

    it("caches /v1/info within the 15 s TTL across takes and across provider instances", async () => {
      let infoCalls = 0;
      const { fetchFn } = createMockFetch([
        {
          match: (url, method) => method === "GET" && url === INFO_URL,
          response: () => {
            infoCalls += 1;
            return jsonResponse({ status: "ready", model: "yuwp-cached-v1" })();
          },
        },
        { match: isCreate, response: jsonResponse({ session_id: "s1" }) },
        { match: isDelete, response: jsonResponse({ text: "" }) },
      ]);

      const first = makeProvider(fetchFn);
      await first.start();
      expect(first.model).toBe("yuwp-cached-v1");
      expect(infoCalls).toBe(1);
      await first.stop();

      // Within 15 s TTL, even a brand-new StreamingSttProvider (new /dictation/stream WS)
      // reuses the cached model id without issuing another GET /v1/info.
      vi.advanceTimersByTime(10_000);
      const second = makeProvider(fetchFn);
      await second.start();
      expect(second.model).toBe("yuwp-cached-v1");
      expect(infoCalls).toBe(1);
      await second.stop();
    });

    it("refreshes a stale /v1/info entry in the background without blocking start()", async () => {
      let infoCalls = 0;
      let releaseSecondInfo: (() => void) | undefined;
      const { fetchFn } = createMockFetch([
        {
          match: (url, method) => method === "GET" && url === INFO_URL,
          response: () => {
            infoCalls += 1;
            if (infoCalls === 1) {
              return jsonResponse({ status: "ready", model: "yuwp-v1" })();
            }
            return new Promise<Response>((resolve) => {
              releaseSecondInfo = () =>
                resolve(jsonResponse({ status: "ready", model: "yuwp-v2" })());
            });
          },
        },
        { match: isCreate, response: jsonResponse({ session_id: "s1" }) },
        { match: isDelete, response: jsonResponse({ text: "" }) },
      ]);

      const provider = makeProvider(fetchFn);
      await provider.start();
      expect(provider.model).toBe("yuwp-v1");
      await provider.stop();

      // Expire the 15 s TTL: start() must resolve immediately on createSession()
      // even though the refreshed GET /v1/info is still pending.
      vi.advanceTimersByTime(15_000);
      let startSettled = false;
      const secondStart = provider.start().then(() => {
        startSettled = true;
      });
      await flush();
      expect(startSettled).toBe(true);
      expect(infoCalls).toBe(2);
      expect(provider.model).toBe("yuwp-v1");
      await secondStart;

      // Once the background refresh finishes, the updated model id is adopted.
      releaseSecondInfo?.();
      await flush();
      expect(provider.model).toBe("yuwp-v2");
      await provider.stop();
    });

    it("caches a failed /v1/info probe for the TTL so an engine without it does not stall every take", async () => {
      let infoCalls = 0;
      const { fetchFn } = createMockFetch([
        {
          match: (url, method) => method === "GET" && url === INFO_URL,
          response: () => {
            infoCalls += 1;
            return errorResponse(404)();
          },
        },
        { match: isCreate, response: jsonResponse({ session_id: "s1" }) },
        { match: isDelete, response: jsonResponse({ text: "" }) },
      ]);

      const first = makeProvider(fetchFn);
      await first.start();
      expect(first.model).toBe("test-model");
      expect(infoCalls).toBe(1);
      await first.stop();

      vi.advanceTimersByTime(5_000);
      const second = makeProvider(fetchFn);
      await second.start();
      expect(second.model).toBe("test-model");
      expect(infoCalls).toBe(1);
      await second.stop();
    });
  });

  it("dispose handles network errors gracefully", async () => {
    const { fetchFn } = createMockFetch([
      { match: isCreate, response: jsonResponse({ session_id: "s1" }) },
      {
        match: isDelete,
        response: () => {
          throw new Error("ECONNREFUSED");
        },
      },
    ]);

    const provider = makeProvider(fetchFn);
    await provider.start();
    await expect(provider.dispose()).resolves.toBeUndefined();
  });

  describe("startup feed policy", () => {
    function createRecordingFetch(opts?: {
      feedText?: (seq: number) => string;
      gate?: (seq: number, body: Buffer) => Promise<void>;
      failSeq?: number;
      notFoundSeq?: number;
    }): {
      fetchFn: typeof globalThis.fetch;
      calls: FetchCall[];
      methodOrder: string[];
      maxFeedInFlight: () => number;
    } {
      const calls: FetchCall[] = [];
      const methodOrder: string[] = [];
      let createSeq = 0;
      let feedSeq = 0;
      let feedInFlight = 0;
      let maxFeedInFlight = 0;

      const fetchFn = (async (
        input: string | URL | Request,
        init?: RequestInit,
      ): Promise<Response> => {
        const url =
          typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        const method = init?.method ?? "GET";
        const body = pcmFromInit(init);
        let jsonBody: unknown;
        if (typeof init?.body === "string") {
          try {
            jsonBody = JSON.parse(init.body) as unknown;
          } catch {
            jsonBody = undefined;
          }
        }
        const rec: FetchCall = {
          url,
          method,
          body: isFeed(url, method) ? body : undefined,
          bodyLength: isFeed(url, method) ? body.length : undefined,
          jsonBody,
        };
        calls.push(rec);

        if (isCreate(url, method)) {
          createSeq += 1;
          methodOrder.push("create");
          return new Response(JSON.stringify({ session_id: `s${createSeq}` }), {
            status: 200,
            headers: { "Content-Type": "application/json" },
          });
        }
        if (isFeed(url, method)) {
          feedSeq += 1;
          const seq = feedSeq;
          methodOrder.push(`feed-${seq}`);
          feedInFlight += 1;
          maxFeedInFlight = Math.max(maxFeedInFlight, feedInFlight);
          try {
            if (opts?.failSeq === seq) {
              throw new Error("feed failed");
            }
            if (opts?.notFoundSeq === seq) {
              return new Response("", { status: 404 });
            }
            if (opts?.gate) await opts.gate(seq, body);
            const text = opts?.feedText?.(seq) ?? "";
            return new Response(JSON.stringify({ text }), {
              status: 200,
              headers: { "Content-Type": "application/json" },
            });
          } finally {
            feedInFlight -= 1;
          }
        }
        if (isDelete(url, method)) {
          methodOrder.push("delete");
          return new Response(JSON.stringify({ text: "done" }), {
            status: 200,
            headers: { "Content-Type": "application/json" },
          });
        }
        throw new Error(`Unexpected fetch request: ${method} ${url}`);
      }) as typeof globalThis.fetch;

      return {
        fetchFn,
        calls,
        methodOrder,
        maxFeedInFlight: () => maxFeedInFlight,
      };
    }

    it("flushes the first nonempty audio immediately", async () => {
      const { fetchFn, calls } = createRecordingFetch();
      const provider = makeProvider(fetchFn);
      await provider.start();

      const pcm = patternPcm(32);
      provider.feedAudio(pcm);
      await waitUntil(() => feedPcmCalls(calls).length === 1, "first immediate feed");

      expect(feedPcmCalls(calls)[0]?.body?.equals(pcm)).toBe(true);
      await provider.stop();
    });

    it("caps startup POSTs at 6400 bytes and keeps leftover PCM queued in order", async () => {
      const { fetchFn, calls, maxFeedInFlight } = createRecordingFetch();
      const provider = makeProvider(fetchFn);
      await provider.start();

      const burst = patternPcm(STARTUP_FEED_BYTES + 100);
      provider.feedAudio(burst);
      await waitUntil(() => feedPcmCalls(calls).length >= 1, "first startup slice");
      expect(feedPcmCalls(calls)[0]?.bodyLength).toBe(STARTUP_FEED_BYTES);
      expect(feedPcmCalls(calls)[0]?.body?.equals(burst.subarray(0, STARTUP_FEED_BYTES))).toBe(
        true,
      );

      await waitUntil(() => feedPcmCalls(calls).length === 2, "leftover drained immediately");
      expect(feedPcmCalls(calls)[1]?.body?.equals(burst.subarray(STARTUP_FEED_BYTES))).toBe(true);
      expect(concatFeedBodies(calls).equals(burst)).toBe(true);
      expect(maxFeedInFlight()).toBe(1);
      await provider.stop();
    });

    it("drains queued startup slices immediately after each response without waiting 200ms", async () => {
      let releaseFirst: (() => void) | undefined;
      const firstGate = new Promise<void>((resolve) => {
        releaseFirst = resolve;
      });
      const { fetchFn, calls, maxFeedInFlight } = createRecordingFetch({
        gate: async (seq) => {
          if (seq === 1) await firstGate;
        },
      });
      const provider = makeProvider(fetchFn);
      await provider.start();

      const burst = patternPcm(STARTUP_FEED_BYTES * 3);
      provider.feedAudio(burst);
      await waitUntil(() => feedPcmCalls(calls).length === 1, "first in-flight startup POST");
      expect(feedPcmCalls(calls)[0]?.bodyLength).toBe(STARTUP_FEED_BYTES);
      expect(maxFeedInFlight()).toBe(1);

      releaseFirst?.();
      await waitUntil(() => feedPcmCalls(calls).length === 3, "startup backlog drain");
      expect(feedPcmCalls(calls).map((c) => c.bodyLength)).toEqual([
        STARTUP_FEED_BYTES,
        STARTUP_FEED_BYTES,
        STARTUP_FEED_BYTES,
      ]);
      expect(concatFeedBodies(calls).equals(burst)).toBe(true);
      expect(maxFeedInFlight()).toBe(1);
      await provider.stop();
    });

    it("splits a pre-ready burst in 6400 B slices, visits (0.9s, 1.2s], and exits at the 6s audio cap", async () => {
      const { fetchFn, calls, maxFeedInFlight } = createRecordingFetch();
      const provider = makeProvider(fetchFn);
      await provider.start();

      const burst = patternPcm(STARTUP_MAX_AUDIO_BYTES + 16_000);
      provider.feedAudio(burst);
      await waitUntil(
        () => concatFeedBodies(calls).length >= STARTUP_MAX_AUDIO_BYTES,
        "startup 6s audio cap forwarded",
      );

      const startupSizes = feedPcmCalls(calls).map((c) => c.bodyLength ?? 0);
      expect(startupSizes.every((size) => size <= STARTUP_FEED_BYTES)).toBe(true);
      expectPreviewWindowVisited(startupSizes);
      expect(maxFeedInFlight()).toBe(1);

      const forwarded = concatFeedBodies(calls);
      const leftover = burst.subarray(forwarded.length);
      expect(leftover.length).toBeGreaterThan(0);
      const feedsAfterBudget = feedPcmCalls(calls).length;

      await flush();
      expect(feedPcmCalls(calls).length).toBe(feedsAfterBudget);

      vi.advanceTimersByTime(100);
      await waitUntil(
        () => feedPcmCalls(calls).length === feedsAfterBudget + 1,
        "post-startup coalesce of leftover",
      );
      expect(feedPcmCalls(calls).at(-1)?.body?.equals(leftover)).toBe(true);
      expect(concatFeedBodies(calls).equals(burst)).toBe(true);
      await provider.stop();
    });

    it("paces startup audio immediately and still visits the preview window", async () => {
      const { fetchFn, calls, maxFeedInFlight } = createRecordingFetch();
      const provider = makeProvider(fetchFn);
      await provider.start();

      const paced = patternPcm(STARTUP_FEED_BYTES * 6);
      for (let i = 0; i < 6; i++) {
        const slice = paced.subarray(i * STARTUP_FEED_BYTES, (i + 1) * STARTUP_FEED_BYTES);
        provider.feedAudio(Buffer.from(slice));
        await waitUntil(() => feedPcmCalls(calls).length === i + 1, `paced feed ${i + 1}`);
      }

      const sizes = feedPcmCalls(calls).map((c) => c.bodyLength ?? 0);
      expect(sizes).toEqual(Array(6).fill(STARTUP_FEED_BYTES));
      expectPreviewWindowVisited(sizes);
      expect(concatFeedBodies(calls).equals(paced)).toBe(true);
      expect(maxFeedInFlight()).toBe(1);
      await provider.stop();
    });

    it("exits startup after nonempty Yuwp text and restores coalesce", async () => {
      const { fetchFn, calls } = createRecordingFetch({
        feedText: (seq) => (seq === 1 ? "hello" : "hello world"),
      });
      const provider = new StreamingSttProvider({ endpoint: BASE, model: "test-model" }, fetchFn);
      await provider.start();

      provider.feedAudio(patternPcm(16, 0));
      await waitUntil(() => feedPcmCalls(calls).length === 1, "startup text exit");

      provider.feedAudio(patternPcm(8, 16));
      provider.feedAudio(patternPcm(8, 24));
      await flush();
      expect(feedPcmCalls(calls).length).toBe(1);

      vi.advanceTimersByTime(199);
      await flush();
      expect(feedPcmCalls(calls).length).toBe(1);

      vi.advanceTimersByTime(1);
      await waitUntil(() => feedPcmCalls(calls).length === 2, "default 200ms coalesce");
      expect(feedPcmCalls(calls)[1]?.body?.equals(patternPcm(16, 16))).toBe(true);
      await provider.stop();
    });

    it("keeps immediate-forward active past 1.5s until first nonempty text arrives", async () => {
      // 2.5 s of 100 ms chunks (3200 B each) before text appears on chunk 25 — well past
      // the old 48,000 B (1.5 s) exit threshold.
      const chunkBytes = 3200;
      const textSeq = 25;
      const { fetchFn, calls } = createRecordingFetch({
        feedText: (seq) => (seq >= textSeq ? "hello" : ""),
      });
      const provider = new StreamingSttProvider({ endpoint: BASE, model: "test-model" }, fetchFn);
      await provider.start();

      for (let i = 0; i < textSeq; i++) {
        provider.feedAudio(patternPcm(chunkBytes, i * chunkBytes));
        // Must forward immediately without advancing the 200ms coalesce timer.
        await waitUntil(() => feedPcmCalls(calls).length === i + 1, `immediate feed ${i + 1}`);
        vi.advanceTimersByTime(100);
      }
      expect(concatFeedBodies(calls).length).toBe(textSeq * chunkBytes);
      expect(concatFeedBodies(calls).length).toBeGreaterThan(PREVIEW_JUMP_BYTES);

      // Once first non-empty text arrived, subsequent chunks coalesce on the 200ms timer.
      const tail1 = patternPcm(64, textSeq * chunkBytes);
      const tail2 = patternPcm(64, textSeq * chunkBytes + 64);
      provider.feedAudio(tail1);
      provider.feedAudio(tail2);
      await flush();
      expect(feedPcmCalls(calls).length).toBe(textSeq);

      vi.advanceTimersByTime(200);
      await waitUntil(() => feedPcmCalls(calls).length === textSeq + 1, "post-text coalesce");
      expect(
        feedPcmCalls(calls)
          .at(-1)
          ?.body?.equals(Buffer.concat([tail1, tail2])),
      ).toBe(true);
      await provider.stop();
    });

    it("exits startup after the 6s wall-clock cap when text stays empty", async () => {
      const { fetchFn, calls } = createRecordingFetch();
      const provider = new StreamingSttProvider({ endpoint: BASE, model: "test-model" }, fetchFn);
      await provider.start();

      // At 5.9 s with empty text, startup immediate-forward is still active.
      vi.advanceTimersByTime(STARTUP_MAX_DURATION_MS - 100);
      provider.feedAudio(patternPcm(3200, 0));
      await waitUntil(() => feedPcmCalls(calls).length === 1, "immediate feed before 6s cap");

      // At 6.0 s with empty text, startup exits and subsequent audio coalesces on the 200ms timer.
      vi.advanceTimersByTime(100);
      const feedsBeforeCap = feedPcmCalls(calls).length;
      const tail = patternPcm(64, 3200);
      provider.feedAudio(tail);
      await flush();
      expect(feedPcmCalls(calls).length).toBe(feedsBeforeCap);

      vi.advanceTimersByTime(200);
      await waitUntil(
        () => feedPcmCalls(calls).length === feedsBeforeCap + 1,
        "coalesced feed after 6s cap",
      );
      expect(feedPcmCalls(calls).at(-1)?.body?.equals(tail)).toBe(true);
      await provider.stop();
    });

    it("exits startup after 6s of successfully forwarded empty-text audio", async () => {
      const { fetchFn, calls } = createRecordingFetch();
      const provider = makeProvider(fetchFn);
      await provider.start();

      const silence = patternPcm(STARTUP_MAX_AUDIO_BYTES);
      provider.feedAudio(silence);
      await waitUntil(
        () => concatFeedBodies(calls).length >= STARTUP_MAX_AUDIO_BYTES,
        "silence 6s startup cap",
      );
      expect(concatFeedBodies(calls).equals(silence)).toBe(true);
      const feedsAfterExit = feedPcmCalls(calls).length;
      expect(feedPcmCalls(calls).every((c) => (c.bodyLength ?? 0) <= STARTUP_FEED_BYTES)).toBe(
        true,
      );
      expectPreviewWindowVisited(feedPcmCalls(calls).map((c) => c.bodyLength ?? 0));

      const tail = patternPcm(64, STARTUP_MAX_AUDIO_BYTES);
      provider.feedAudio(tail);
      await flush();
      expect(feedPcmCalls(calls).length).toBe(feedsAfterExit);

      vi.advanceTimersByTime(100);
      await waitUntil(
        () => feedPcmCalls(calls).length === feedsAfterExit + 1,
        "silence tail coalesce",
      );
      expect(feedPcmCalls(calls).at(-1)?.body?.equals(tail)).toBe(true);
      await provider.stop();
    });

    it("keeps one in-flight POST while a delayed feed accumulates backlog", async () => {
      let releaseFirst: (() => void) | undefined;
      const firstGate = new Promise<void>((resolve) => {
        releaseFirst = resolve;
      });
      const { fetchFn, calls, maxFeedInFlight } = createRecordingFetch({
        gate: async (seq) => {
          if (seq === 1) await firstGate;
        },
      });
      const provider = makeProvider(fetchFn);
      await provider.start();

      provider.feedAudio(patternPcm(STARTUP_FEED_BYTES, 0));
      await waitUntil(() => feedPcmCalls(calls).length === 1, "delayed first POST");
      provider.feedAudio(patternPcm(STARTUP_FEED_BYTES * 2, STARTUP_FEED_BYTES));
      await flush();
      expect(feedPcmCalls(calls).length).toBe(1);
      expect(maxFeedInFlight()).toBe(1);

      releaseFirst?.();
      await waitUntil(() => feedPcmCalls(calls).length === 3, "backlog slices after delay");
      expect(feedPcmCalls(calls).every((c) => c.bodyLength === STARTUP_FEED_BYTES)).toBe(true);
      expect(concatFeedBodies(calls).equals(patternPcm(STARTUP_FEED_BYTES * 3))).toBe(true);
      expect(maxFeedInFlight()).toBe(1);
      await provider.stop();
    });

    it("stop awaits in-flight feed then drains remaining PCM unsliced before DELETE", async () => {
      let releaseFirst: (() => void) | undefined;
      const firstGate = new Promise<void>((resolve) => {
        releaseFirst = resolve;
      });
      const { fetchFn, calls, methodOrder, maxFeedInFlight } = createRecordingFetch({
        gate: async (seq) => {
          if (seq === 1) await firstGate;
        },
      });
      const provider = makeProvider(fetchFn);
      await provider.start();

      const burst = patternPcm(STARTUP_FEED_BYTES + 2500);
      provider.feedAudio(burst);
      await waitUntil(() => feedPcmCalls(calls).length === 1, "in-flight startup slice");
      expect(feedPcmCalls(calls)[0]?.bodyLength).toBe(STARTUP_FEED_BYTES);

      const stopPromise = provider.stop();
      await flush();
      expect(methodOrder).not.toContain("delete");

      releaseFirst?.();
      await stopPromise;

      expect(methodOrder[0]).toBe("create");
      expect(methodOrder.at(-1)).toBe("delete");
      expect(methodOrder.indexOf("delete")).toBeGreaterThan(methodOrder.lastIndexOf("feed-2"));
      expect(feedPcmCalls(calls).map((c) => c.bodyLength)).toEqual([STARTUP_FEED_BYTES, 2500]);
      expect(concatFeedBodies(calls).equals(burst)).toBe(true);
      expect(maxFeedInFlight()).toBe(1);
    });

    it("resets the startup window when a 404 recreates the Yuwp session", async () => {
      const { fetchFn, calls } = createRecordingFetch({ notFoundSeq: 2 });
      const provider = makeProvider(fetchFn);
      await provider.start();

      // Advance past the 6s wall-clock cap so startupFeed is off before the 404 hits.
      provider.feedAudio(patternPcm(STARTUP_FEED_BYTES));
      await waitUntil(() => feedPcmCalls(calls).length === 1, "initial startup slice");
      vi.advanceTimersByTime(STARTUP_MAX_DURATION_MS);

      provider.feedAudio(patternPcm(STARTUP_FEED_BYTES, STARTUP_FEED_BYTES));
      await vi.advanceTimersByTimeAsync(100);
      await waitUntil(
        () => calls.filter((c) => isCreate(c.url, c.method)).length === 2,
        "session recreate after 404",
      );

      const feedsBeforeBurst = feedPcmCalls(calls).length;
      const burst = patternPcm(PREVIEW_JUMP_BYTES, STARTUP_FEED_BYTES * 2);
      provider.feedAudio(burst);
      // The refused slice is retried on the next tick, ahead of the burst, and startup
      // slicing is active again on the recreated session.
      await vi.advanceTimersByTimeAsync(100);
      await waitUntil(
        () =>
          feedPcmCalls(calls).length >= feedsBeforeBurst + PREVIEW_JUMP_BYTES / STARTUP_FEED_BYTES,
        "post-recreate startup slices",
      );

      const postRecreate = feedPcmCalls(calls).slice(feedsBeforeBurst);
      expect(postRecreate.every((c) => (c.bodyLength ?? 0) <= STARTUP_FEED_BYTES)).toBe(true);
      expect(postRecreate.some((c) => c.bodyLength === STARTUP_FEED_BYTES)).toBe(true);
      await provider.stop();
    });

    it("replays a failed startup slice on the next tick, before the rest of the burst", async () => {
      const { fetchFn, calls, maxFeedInFlight } = createRecordingFetch({ failSeq: 1 });
      const provider = makeProvider(fetchFn);
      await provider.start();

      const burst = patternPcm(STARTUP_FEED_BYTES + 40);
      provider.feedAudio(burst);
      await waitUntil(() => feedPcmCalls(calls).length === 1, "failed slice");
      await vi.advanceTimersByTimeAsync(100);
      await waitUntil(() => feedPcmCalls(calls).length === 3, "replayed slice then remainder");

      const bodies = feedPcmCalls(calls).map((c) => c.body);
      expect(bodies[0]).toEqual(burst.subarray(0, STARTUP_FEED_BYTES));
      expect(bodies[1]).toEqual(burst.subarray(0, STARTUP_FEED_BYTES));
      expect(bodies[2]).toEqual(burst.subarray(STARTUP_FEED_BYTES));
      expect(maxFeedInFlight()).toBe(1);
      await expect(provider.stop()).resolves.toEqual({ text: "done" });
    });
  });

  describe("per-take contextual strings", () => {
    it("omits stream_config when the take has no hints", async () => {
      const { fetchFn, calls } = createMockFetch([
        { match: isCreate, response: jsonResponse({ session_id: "s1" }) },
        { match: isDelete, response: jsonResponse({ text: "" }) },
      ]);
      const provider = makeProvider(fetchFn);
      const result = await provider.start();
      expect(result.contextApplied).toBe(false);
      expect(createBodies(calls)).toEqual([{ model: "test-model" }]);
      await provider.stop();
    });

    it("sends stream_config.contextual_strings and reports context_applied", async () => {
      const { fetchFn, calls } = createMockFetch([
        {
          match: isCreate,
          response: jsonResponse({ session_id: "s1", context_applied: true }),
        },
        { match: isDelete, response: jsonResponse({ text: "" }) },
      ]);
      const provider = makeProvider(fetchFn);
      const result = await provider.start({ contextualStrings: ["Foo Bar", "Yuwp"] });
      expect(result.contextApplied).toBe(true);
      expect(createBodies(calls)).toEqual([
        {
          model: "test-model",
          stream_config: { contextual_strings: ["Foo Bar", "Yuwp"] },
        },
      ]);
      await provider.stop();
    });

    it("does not treat a missing context_applied acknowledgement as applied", async () => {
      const { fetchFn } = createMockFetch([
        { match: isCreate, response: jsonResponse({ session_id: "s1" }) },
        { match: isDelete, response: jsonResponse({ text: "" }) },
      ]);
      const provider = makeProvider(fetchFn);
      const result = await provider.start({ contextualStrings: ["Yuwp"] });
      expect(result.contextApplied).toBe(false);
      await provider.stop();
    });

    it("does not treat context_applied false as applied", async () => {
      const { fetchFn } = createMockFetch([
        {
          match: isCreate,
          response: jsonResponse({ session_id: "s1", context_applied: false }),
        },
        { match: isDelete, response: jsonResponse({ text: "" }) },
      ]);
      const provider = makeProvider(fetchFn);
      const result = await provider.start({ contextualStrings: ["Yuwp"] });
      expect(result.contextApplied).toBe(false);
      await provider.stop();
    });

    it("isolates take A then B then empty create bodies", async () => {
      const { fetchFn, calls } = createMockFetch([
        { match: isCreate, response: jsonResponse({ session_id: "s1", context_applied: true }) },
        { match: isDelete, response: jsonResponse({ text: "" }) },
      ]);
      const provider = makeProvider(fetchFn);

      await provider.start({ contextualStrings: ["Alpha"] });
      await provider.stop();
      await provider.start({ contextualStrings: ["Beta Token"] });
      await provider.stop();
      await provider.start();
      await provider.stop();

      expect(createBodies(calls)).toEqual([
        { model: "test-model", stream_config: { contextual_strings: ["Alpha"] } },
        { model: "test-model", stream_config: { contextual_strings: ["Beta Token"] } },
        { model: "test-model" },
      ]);
    });

    it("never sends system_prompt", async () => {
      const { fetchFn, calls } = createMockFetch([
        { match: isCreate, response: jsonResponse({ session_id: "s1", context_applied: true }) },
        { match: isDelete, response: jsonResponse({ text: "" }) },
      ]);
      const provider = makeProvider(fetchFn);
      await provider.start({ contextualStrings: ["Yuwp"] });
      const body = createBodies(calls)[0] as Record<string, unknown>;
      expect(body.stream_config).toEqual({ contextual_strings: ["Yuwp"] });
      expect(JSON.stringify(body)).not.toContain("system_prompt");
      await provider.stop();
    });
  });

  describe("create failures never echo upstream bodies", () => {
    const SENTINEL = "ReviewSyntheticVocabulary";

    function collectStderr(): { lines: string[]; restore: () => void } {
      const lines: string[] = [];
      const spy = vi.spyOn(process.stderr, "write").mockImplementation((chunk) => {
        lines.push(String(chunk));
        return true;
      });
      return {
        lines,
        restore() {
          spy.mockRestore();
        },
      };
    }

    function expectNoSentinel(haystack: string): void {
      expect(haystack).not.toContain(SENTINEL);
    }

    it("keeps 422 bodies out of thrown errors, logs, and dictation_error frames", async () => {
      const { fetchFn } = createMockFetch([
        {
          match: isCreate,
          response: () =>
            new Response(JSON.stringify({ error: `unknown phrase ${SENTINEL}` }), {
              status: 422,
              headers: { "Content-Type": "application/json" },
            }),
        },
      ]);
      const stderr = collectStderr();
      const provider = makeProvider(fetchFn);
      const sent: DictationServerMessage[] = [];
      const manager = new DictationManager(provider);

      await expect(provider.start({ contextualStrings: [SENTINEL] })).rejects.toBeInstanceOf(
        SttSessionCreateError,
      );
      try {
        await provider.start({ contextualStrings: [SENTINEL] });
      } catch (err) {
        expectNoSentinel(err instanceof Error ? err.message : String(err));
      }

      manager.handleControlMessage(
        { type: "dictation_start", contextualStrings: [SENTINEL] },
        (msg) => sent.push(msg),
      );
      for (let i = 0; i < 20; i++) await Promise.resolve();

      expectNoSentinel(JSON.stringify(sent));
      expectNoSentinel(stderr.lines.join(""));
      const errors = sent.filter((m) => m.type === "dictation_error");
      expect(errors.length).toBeGreaterThan(0);
      expect(errors[0]?.error).toMatch(/HTTP 422/);
      stderr.restore();
    });

    it("keeps malformed JSON excerpts out of thrown errors", async () => {
      const { fetchFn } = createMockFetch([
        {
          match: isCreate,
          response: () =>
            new Response(`{"session_id":"s1","leak":"${SENTINEL}"`, {
              status: 200,
              headers: { "Content-Type": "application/json" },
            }),
        },
      ]);
      const stderr = collectStderr();
      const provider = makeProvider(fetchFn);
      await expect(provider.start({ contextualStrings: [SENTINEL] })).rejects.toBeInstanceOf(
        SttSessionCreateError,
      );
      try {
        await provider.start({ contextualStrings: [SENTINEL] });
      } catch (err) {
        expectNoSentinel(err instanceof Error ? err.message : String(err));
        expect(err instanceof SttSessionCreateError && err.category === "invalid_response").toBe(
          true,
        );
      }
      expectNoSentinel(stderr.lines.join(""));
      stderr.restore();
    });

    it("rejects numeric session_id and non-boolean context_applied without echoing hints", async () => {
      const { fetchFn } = createMockFetch([
        {
          match: isCreate,
          response: jsonResponse({
            session_id: 17,
            context_applied: true,
            leak: SENTINEL,
          }),
        },
      ]);
      const stderr = collectStderr();
      const provider = makeProvider(fetchFn);
      await expect(provider.start({ contextualStrings: [SENTINEL] })).rejects.toMatchObject({
        category: "invalid_response",
      });
      try {
        await provider.start({ contextualStrings: [SENTINEL] });
      } catch (err) {
        expectNoSentinel(err instanceof Error ? err.message : String(err));
      }
      expectNoSentinel(stderr.lines.join(""));
      stderr.restore();
    });

    it("rejects non-boolean context_applied on an otherwise valid session_id", async () => {
      const { fetchFn } = createMockFetch([
        {
          match: isCreate,
          response: jsonResponse({
            session_id: "s1",
            context_applied: "true",
            leak: SENTINEL,
          }),
        },
      ]);
      const provider = makeProvider(fetchFn);
      await expect(provider.start({ contextualStrings: [SENTINEL] })).rejects.toMatchObject({
        category: "invalid_response",
      });
    });
  });
});
