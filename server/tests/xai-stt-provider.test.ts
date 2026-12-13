import { afterEach, describe, expect, it, vi } from "vitest";
import { SttSessionCreateError, type SttTranscriptUpdate } from "../src/stt-provider.js";
import {
  joinXaiTranscript,
  mergeXaiStreamingTranscript,
  xaiDoneText,
  XaiSttProvider,
  type SttWebSocket,
} from "../src/xai-stt-provider.js";

const SENTINEL = "ReviewSyntheticVocabulary";

class FakeSttSocket implements SttWebSocket {
  readonly url: string;
  readonly headers: Record<string, string>;
  readyState = 0;
  sent: Array<Buffer | string> = [];
  private readonly handlers = new Map<string, Array<(...args: unknown[]) => void>>();

  constructor(url: string, headers: Record<string, string>) {
    this.url = url;
    this.headers = headers;
  }

  on(event: "open" | "message" | "error" | "close", listener: (...args: unknown[]) => void): void {
    const list = this.handlers.get(event) ?? [];
    list.push(listener);
    this.handlers.set(event, list);
  }

  send(data: Buffer | string): void {
    this.sent.push(data);
  }

  close(): void {
    this.readyState = 3;
    this.emit("close");
  }

  open(): void {
    this.readyState = 1;
    this.emit("open");
  }

  emit(event: string, ...args: unknown[]): void {
    for (const listener of this.handlers.get(event) ?? []) listener(...args);
  }

  emitJson(body: unknown): void {
    this.emit("message", JSON.stringify(body));
  }
}

function makeProvider(
  sockets: FakeSttSocket[],
  resolveApiKey: () => string | undefined | Promise<string | undefined> = () => "xai-test",
  endpoint = "https://api.x.ai",
): XaiSttProvider {
  return new XaiSttProvider({
    endpoint,
    resolveApiKey,
    createWebSocket: (url, headers) => {
      const socket = new FakeSttSocket(url, headers);
      sockets.push(socket);
      queueMicrotask(() => {
        socket.open();
        socket.emitJson({ type: "transcript.created" });
      });
      return socket;
    },
  });
}

async function flush(): Promise<void> {
  for (let i = 0; i < 12; i++) await Promise.resolve();
}

describe("xAI transcript accumulation", () => {
  it.each([
    ["", "hello", "hello"],
    ["hello", "hello world", "hello world"],
    ["hello world this is a test", "testing now", "hello world this is a test testing now"],
    ["hello world this is a test", "this is a test", "hello world this is a test"],
  ] as const)("joinXaiTranscript(%j, %j)", (stable, piece, expected) => {
    expect(joinXaiTranscript(stable, piece)).toBe(expected);
  });

  it("keeps committed text while an interim starts a new utterance", () => {
    expect(
      mergeXaiStreamingTranscript({
        committed: "hello world this is a test",
        volatile: "",
        incoming: "testing now",
        isFinal: false,
        speechFinal: false,
      }),
    ).toEqual({
      committed: "hello world this is a test",
      volatile: "testing now",
      text: "hello world this is a test testing now",
      snap: false,
      utteranceBase: "",
    });
  });

  it("keeps a short utterance whose letters start or end the next one", () => {
    expect(joinXaiTranscript("So.", "Something else.")).toBe("So. Something else.");
    expect(joinXaiTranscript("I'm going home.", "Me.")).toBe("I'm going home. Me.");
    expect(joinXaiTranscript("你好", "世界")).toBe("你好世界");
    expect(joinXaiTranscript("我用", "Python 写")).toBe("我用 Python 写");
  });

  it("replaces a later utterance's chunk finals with its stitched speech_final", () => {
    let state = { committed: "", volatile: "", utteranceBase: "" };
    const texts: string[] = [];
    const event = (incoming: string, isFinal: boolean, speechFinal: boolean) => {
      const merged = mergeXaiStreamingTranscript({ ...state, incoming, isFinal, speechFinal });
      state = {
        committed: merged.committed,
        volatile: merged.volatile,
        utteranceBase: merged.utteranceBase,
      };
      texts.push(merged.text);
    };
    event("Hello there.", true, true);
    event("so the next thing", false, false);
    event("so the next thing is", true, false);
    event("we should fix", true, false);
    event("So the next thing is, we should fix it.", true, true);
    expect(texts.at(-1)).toBe("Hello there. So the next thing is, we should fix it.");
    expect(state.utteranceBase).toBe("Hello there. So the next thing is, we should fix it.");
  });

  it("replaces chunk finals whose words the utterance final corrects", () => {
    let state = { committed: "", volatile: "", utteranceBase: "" };
    const event = (incoming: string, isFinal: boolean, speechFinal: boolean) => {
      const merged = mergeXaiStreamingTranscript({ ...state, incoming, isFinal, speechFinal });
      state = {
        committed: merged.committed,
        volatile: merged.volatile,
        utteranceBase: merged.utteranceBase,
      };
      return merged.text;
    };
    event("No.", true, true);
    event("nobody knows", true, false);
    expect(event("Nobody knows why.", true, true)).toBe("No. Nobody knows why.");
    event("hello word this", true, false);
    event("is a test", true, false);
    expect(event("Hello world, this is a test.", true, true)).toBe(
      "No. Nobody knows why. Hello world, this is a test.",
    );
    event("今天先修", true, false);
    expect(event("今天先修这个问题。", true, true)).toBe(
      "No. Nobody knows why. Hello world, this is a test. 今天先修这个问题。",
    );
  });

  it("replaces chunk finals whose first word the utterance final corrects", async () => {
    const sockets: FakeSttSocket[] = [];
    const provider = makeProvider(sockets);
    await provider.start();
    await flush();
    const partial = (text: string, speechFinal: boolean) =>
      sockets[0]?.emitJson({
        type: "transcript.partial",
        text,
        is_final: true,
        speech_final: speechFinal,
      });
    partial("ok so let's", false);
    partial("ship it", false);
    partial("Okay, so let's ship it.", true);
    const stopPromise = provider.stop();
    await flush();
    sockets[0]?.emitJson({ type: "transcript.done", text: "Okay, so let's ship it." });
    await expect(stopPromise).resolves.toEqual({ text: "Okay, so let's ship it." });
  });

  it.each([
    [
      "Hello world, this is a test.",
      "hello world this is a test",
      "hello world this is a test",
      "Hello world, this is a test.",
    ],
    [
      "testing now",
      "hello world this is a test testing now",
      "testing now",
      "hello world this is a test testing now",
    ],
    // A shorter done that is not the last utterance is a correction: it wins.
    ["this is a test.", "So this is a test.", "So this is a test.", "this is a test."],
    ["Completely rewritten.", "hello world", "hello world", "Completely rewritten."],
    ["", "hello", "hello", "hello"],
  ] as const)("xaiDoneText(%j, %j, %j)", (done, stitched, lastUtterance, expected) => {
    expect(xaiDoneText(done, stitched, lastUtterance)).toBe(expected);
  });
});

describe("XaiSttProvider", () => {
  afterEach(() => {
    vi.useRealTimers();
  });

  it("connects the official streaming STT WebSocket with bearer auth", async () => {
    const sockets: FakeSttSocket[] = [];
    const provider = makeProvider(sockets);
    const started = await provider.start();
    expect(started.contextApplied).toBe(false);
    expect(sockets).toHaveLength(1);
    const socket = sockets[0];
    expect(socket?.headers.Authorization).toBe("Bearer xai-test");
    expect(socket?.url.startsWith("wss://api.x.ai/v1/stt?")).toBe(true);
    const url = new URL(socket?.url ?? "");
    expect(url.searchParams.get("sample_rate")).toBe("16000");
    expect(url.searchParams.get("encoding")).toBe("pcm");
    expect(url.searchParams.get("interim_results")).toBe("true");
    expect(socket?.url).not.toContain("/audio/transcriptions");
    await provider.dispose();
  });

  it("forwards live partials from transcript.partial and returns transcript.done on stop", async () => {
    const sockets: FakeSttSocket[] = [];
    const provider = makeProvider(sockets);
    const tokens: string[] = [];
    provider.onToken((update) => tokens.push(update.text));
    await provider.start();
    await flush();

    const pcm = Buffer.from([1, 0, 2, 0]);
    provider.feedAudio(pcm);
    expect(sockets[0]?.sent.some((chunk) => Buffer.isBuffer(chunk) && chunk.equals(pcm))).toBe(
      true,
    );

    sockets[0]?.emitJson({
      type: "transcript.partial",
      text: "hello",
      is_final: false,
      speech_final: false,
    });
    sockets[0]?.emitJson({
      type: "transcript.partial",
      text: "hello world",
      is_final: true,
      speech_final: false,
    });
    expect(tokens).toEqual(["hello", "hello world"]);

    const stopPromise = provider.stop();
    await flush();
    const doneFrame = sockets[0]?.sent.find(
      (chunk) => typeof chunk === "string" && chunk.includes("audio.done"),
    );
    expect(doneFrame).toBe('{"type":"audio.done"}');
    sockets[0]?.emitJson({ type: "transcript.done", text: "hello world final", duration: 1.2 });
    await expect(stopPromise).resolves.toEqual({ text: "hello world final" });
  });

  it("keeps the stitched take when done carries only its last utterance", async () => {
    const sockets: FakeSttSocket[] = [];
    const provider = makeProvider(sockets);
    const tokens: Array<{ text: string; snap?: boolean }> = [];
    provider.onToken((update) => tokens.push({ text: update.text, snap: update.snap }));
    await provider.start();
    await flush();

    sockets[0]?.emitJson({
      type: "transcript.partial",
      text: "hello world this is a test",
      is_final: false,
      speech_final: false,
    });
    sockets[0]?.emitJson({
      type: "transcript.partial",
      text: "hello world this is a test",
      is_final: true,
      speech_final: true,
    });
    sockets[0]?.emitJson({
      type: "transcript.partial",
      text: "testing now",
      is_final: false,
      speech_final: false,
    });
    sockets[0]?.emitJson({
      type: "transcript.partial",
      text: "testing now",
      is_final: true,
      speech_final: true,
    });

    expect(tokens.map((token) => token.text)).toEqual([
      "hello world this is a test",
      "hello world this is a test",
      "hello world this is a test testing now",
      "hello world this is a test testing now",
    ]);
    expect(tokens[1]?.snap).toBe(true);
    expect(tokens[3]?.snap).toBe(true);

    const stopPromise = provider.stop();
    await flush();
    sockets[0]?.emitJson({ type: "transcript.done", text: "testing now" });
    await expect(stopPromise).resolves.toEqual({
      text: "hello world this is a test testing now",
    });
  });

  it.each(["Hello, corrected world.", "Completely rewritten."])(
    "replaces committed and active partials with corrected final %j",
    async (text) => {
      const sockets: FakeSttSocket[] = [];
      const provider = makeProvider(sockets);
      await provider.start();
      sockets[0]?.emitJson({ type: "transcript.partial", text: "hello wrong", is_final: true });
      sockets[0]?.emitJson({ type: "transcript.partial", text: "unfinished", is_final: false });
      const stopped = provider.stop();
      await flush();
      sockets[0]?.emitJson({ type: "transcript.done", text });
      await expect(stopped).resolves.toEqual({ text });
    },
  );

  it("stitches non-cumulative chunk finals and retains them on empty done", async () => {
    const sockets: FakeSttSocket[] = [];
    const provider = makeProvider(sockets);
    const tokens: string[] = [];
    provider.onToken((update) => tokens.push(update.text));
    await provider.start();
    await flush();

    sockets[0]?.emitJson({
      type: "transcript.partial",
      text: "hello world",
      is_final: true,
      speech_final: false,
    });
    sockets[0]?.emitJson({
      type: "transcript.partial",
      text: "this is a test",
      is_final: true,
      speech_final: false,
    });
    sockets[0]?.emitJson({
      type: "transcript.partial",
      text: "hello world this is a test",
      is_final: true,
      speech_final: true,
    });

    expect(tokens).toEqual([
      "hello world",
      "hello world this is a test",
      "hello world this is a test",
    ]);

    const stopPromise = provider.stop();
    await flush();
    sockets[0]?.emitJson({ type: "transcript.done", text: "" });
    await expect(stopPromise).resolves.toEqual({ text: "hello world this is a test" });
  });

  it("maps vocabulary to documented keyterm query params and reports contextApplied", async () => {
    const sockets: FakeSttSocket[] = [];
    const provider = makeProvider(sockets);
    const started = await provider.start({
      contextualStrings: ["Understand The Universe", "Oppi"],
    });
    expect(started.contextApplied).toBe(true);
    const url = new URL(sockets[0]?.url ?? "");
    expect(url.searchParams.getAll("keyterm")).toEqual(["Understand The Universe", "Oppi"]);
    await provider.dispose();
  });

  it("omits keyterms longer than the documented 50-character limit", async () => {
    const sockets: FakeSttSocket[] = [];
    const provider = makeProvider(sockets);
    const tooLong = "x".repeat(51);
    const started = await provider.start({ contextualStrings: [tooLong, "Oppi"] });
    expect(started.contextApplied).toBe(true);
    const url = new URL(sockets[0]?.url ?? "");
    expect(url.searchParams.getAll("keyterm")).toEqual(["Oppi"]);
    await provider.dispose();
  });

  it("returns the last partial, marked as missing audio, if the socket closes mid-take", async () => {
    const sockets: FakeSttSocket[] = [];
    const provider = makeProvider(sockets);
    await provider.start();
    await flush();
    sockets[0]?.emitJson({
      type: "transcript.partial",
      text: "hello",
      is_final: false,
      speech_final: false,
    });
    sockets[0]?.close();
    // Audio after the drop reaches nobody, so it is not queued for a socket that is gone.
    provider.feedAudio(Buffer.alloc(3_200));
    await expect(provider.stop()).resolves.toEqual({ text: "hello", incomplete: "stt_audio_lost" });
  });

  it("uses an async Pi auth resolver as the bearer token", async () => {
    const sockets: FakeSttSocket[] = [];
    const provider = makeProvider(sockets, async () => "xai-oauth-access");
    await provider.start();
    expect(sockets[0]?.headers.Authorization).toBe("Bearer xai-oauth-access");
    await provider.dispose();
  });

  it("throws auth on start when the xAI key is missing", async () => {
    const sockets: FakeSttSocket[] = [];
    const provider = makeProvider(sockets, () => undefined);
    await expect(provider.start()).rejects.toBeInstanceOf(SttSessionCreateError);
    await expect(provider.start()).rejects.toMatchObject({ category: "auth" });
    expect(sockets).toHaveLength(0);
  });

  it("keeps upstream WS error payloads out of thrown errors", async () => {
    const sockets: FakeSttSocket[] = [];
    const provider = new XaiSttProvider({
      endpoint: "https://api.x.ai",
      resolveApiKey: () => "xai-test",
      createWebSocket: (url, headers) => {
        const socket = new FakeSttSocket(url, headers);
        sockets.push(socket);
        queueMicrotask(() => {
          socket.open();
          socket.emitJson({ type: "error", message: `bad ${SENTINEL}` });
        });
        return socket;
      },
    });
    await expect(provider.start()).rejects.toBeInstanceOf(SttSessionCreateError);
    try {
      await provider.start();
    } catch (err) {
      expect(err instanceof Error ? err.message : String(err)).not.toContain(SENTINEL);
    }
  });

  it.each([
    ["close", (socket: FakeSttSocket) => socket.emit("close")],
    ["error", (socket: FakeSttSocket) => socket.emit("error", new Error("late take-1"))],
  ] as const)("ignores delayed take-1 %s while take 2 is starting", async (_label, fire) => {
    const sockets: FakeSttSocket[] = [];
    const provider = new XaiSttProvider({
      endpoint: "https://api.x.ai",
      resolveApiKey: () => "xai-test",
      createWebSocket: (url, headers) => {
        const socket = new FakeSttSocket(url, headers);
        sockets.push(socket);
        return socket;
      },
    });

    const start1 = provider.start();
    await flush();
    sockets[0]?.open();
    sockets[0]?.emitJson({ type: "transcript.created" });
    await start1;

    const start2 = provider.start();
    await flush();
    expect(sockets).toHaveLength(2);
    fire(sockets[0]!);

    sockets[1]?.open();
    sockets[1]?.emitJson({ type: "transcript.created" });
    await expect(start2).resolves.toEqual({ contextApplied: false });

    fire(sockets[0]!);
    const pcm = Buffer.from([1, 0, 2, 0]);
    provider.feedAudio(pcm);
    expect(sockets[1]?.sent.some((chunk) => Buffer.isBuffer(chunk) && chunk.equals(pcm))).toBe(
      true,
    );
    await provider.dispose();
  });

  it.each([
    ["empty string", { type: "transcript.done", text: "" }],
    ["missing text", { type: "transcript.done" }],
  ])("keeps lastText when transcript.done has %s", async (_label, doneEvent) => {
    const sockets: FakeSttSocket[] = [];
    const provider = makeProvider(sockets);
    await provider.start();
    await flush();
    sockets[0]?.emitJson({
      type: "transcript.partial",
      text: "hello",
      is_final: false,
      speech_final: false,
    });

    const stopPromise = provider.stop();
    await flush();
    sockets[0]?.emitJson(doneEvent);
    await expect(stopPromise).resolves.toEqual({ text: "hello" });
  });

  it("forwards committedText and activeText splits in tokenCb updates", async () => {
    const sockets: FakeSttSocket[] = [];
    const provider = makeProvider(sockets);
    const updates: SttTranscriptUpdate[] = [];
    provider.onToken((update) => updates.push(update));
    await provider.start();
    await flush();

    sockets[0]?.emitJson({
      type: "transcript.partial",
      text: "hello",
      is_final: false,
      speech_final: false,
    });
    sockets[0]?.emitJson({
      type: "transcript.partial",
      text: "hello world",
      is_final: true,
      speech_final: false,
    });
    sockets[0]?.emitJson({
      type: "transcript.partial",
      text: "testing",
      is_final: false,
      speech_final: false,
    });

    expect(updates).toEqual([
      { text: "hello", committedText: "", activeText: "hello" },
      { text: "hello world", snap: true, committedText: "hello world", activeText: "" },
      { text: "hello world testing", committedText: "hello world", activeText: "testing" },
    ]);
    await provider.dispose();
  });

  it.each([
    ["connecting (readyState=0)", false],
    ["open before transcript.created (readyState=1)", true],
  ])(
    "stop() while %s settles start() immediately instead of hanging 10 s",
    async (_label, openSocket) => {
      vi.useFakeTimers();
      const sockets: FakeSttSocket[] = [];
      const provider = new XaiSttProvider({
        endpoint: "https://api.x.ai",
        resolveApiKey: () => "xai-test",
        createWebSocket: (url, headers) => {
          const socket = new FakeSttSocket(url, headers);
          sockets.push(socket);
          if (openSocket) socket.open();
          return socket;
        },
      });

      const startPromise = provider.start();
      const startRejection = expect(startPromise).rejects.toMatchObject({
        constructor: SttSessionCreateError,
        category: "network",
      });
      await flush();
      expect(sockets).toHaveLength(1);

      // Must settle both stop() and start() without advancing the 10 s start timer.
      await expect(provider.stop()).resolves.toEqual({ text: "" });
      await startRejection;
      expect(sockets[0]?.readyState).toBe(3);
    },
  );

  it("stop() while resolveApiKey is pending fails start() cleanly without opening a socket", async () => {
    let releaseKey!: (key: string | undefined) => void;
    const sockets: FakeSttSocket[] = [];
    const provider = new XaiSttProvider({
      endpoint: "https://api.x.ai",
      resolveApiKey: () =>
        new Promise<string | undefined>((resolve) => {
          releaseKey = resolve;
        }),
      createWebSocket: (url, headers) => {
        const socket = new FakeSttSocket(url, headers);
        sockets.push(socket);
        return socket;
      },
    });

    const startPromise = provider.start();
    const startRejection = expect(startPromise).rejects.toMatchObject({
      constructor: SttSessionCreateError,
      category: "network",
    });
    await expect(provider.stop()).resolves.toEqual({ text: "" });
    releaseKey("xai-test");
    await startRejection;
    expect(sockets).toHaveLength(0);
  });

  it("marks stop() incomplete when waiting for transcript.done times out", async () => {
    vi.useFakeTimers();
    const sockets: FakeSttSocket[] = [];
    const provider = makeProvider(sockets);
    await provider.start();
    await flush();

    sockets[0]?.emitJson({
      type: "transcript.partial",
      text: "partial words",
      is_final: false,
      speech_final: false,
    });

    const stopPromise = provider.stop();
    await vi.advanceTimersByTimeAsync(10_000);
    await expect(stopPromise).resolves.toEqual({
      text: "partial words",
      incomplete: "stt_final_incomplete",
    });
  });

  it.each([
    ["socket closes mid-stop", (socket: FakeSttSocket) => socket.close()],
    ["socket errors mid-stop", (socket: FakeSttSocket) => socket.emit("error", new Error("reset"))],
    [
      "xAI sends an error frame mid-stop",
      (socket: FakeSttSocket) => socket.emitJson({ type: "error", message: "upstream failure" }),
    ],
  ] as const)("marks stop() incomplete when %s", async (_label, trigger) => {
    const sockets: FakeSttSocket[] = [];
    const provider = makeProvider(sockets);
    await provider.start();
    await flush();

    sockets[0]?.emitJson({
      type: "transcript.partial",
      text: "hello wor",
      is_final: false,
      speech_final: false,
    });

    const stopPromise = provider.stop();
    await flush();
    trigger(sockets[0]!);
    await expect(stopPromise).resolves.toEqual({
      text: "hello wor",
      incomplete: "stt_final_incomplete",
    });
  });
});
