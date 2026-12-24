/**
 * Which voice service gets a credential, for every pairing of a voice job's provider and
 * address. One real server on 127.0.0.1 loads each config file as a person would have written
 * it and is used through its own routes; the voice services are fakes that accept whatever
 * they get and record the credentials that reach them.
 */
import { generateKeyPairSync } from "node:crypto";
import { rmSync, writeFileSync } from "node:fs";
import { createServer, type Server as HttpServer } from "node:http";
import { request as httpsRequest } from "node:https";
import type { AddressInfo } from "node:net";
import { join } from "node:path";

import { afterAll, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { WebSocket, WebSocketServer } from "ws";

import { Server } from "../src/server.js";
import { Storage } from "../src/storage.js";
import type { ServerConfig } from "../src/types.js";
import type { VoiceBackendHealthEntry } from "../src/voice-backend-health.js";
import {
  isSetForYuwp,
  providerChangeRefusal,
  xaiAddressRefusal,
  type VoiceConfig,
} from "../src/xai-address.js";
import { dataDir as cliDataDir, run, useCliDataDir } from "./harness/cli-test-env.js";
import { makeTempDir } from "./harness/temp-dir.js";

const XAI = "Bearer xai-test-key";
const OPENROUTER = "Bearer openrouter-test-key";
/** `GET /v1/info` as Yuwp's two servers answer it. */
const YUWP_ASR_INFO = { status: "ready", model: "qwen", sample_rate: 16_000, chunk_sec: 2 };
const YUWP_TTS_INFO = { status: "ready", service: "yuwp-tts", model: "tts", sample_rate: 24_000 };

const FAKES = {
  yuwpAsr: YUWP_ASR_INFO,
  yuwpTts: YUWP_TTS_INFO,
  /** Speaks Yuwp's API without its `/v1/info`. */
  yuwpCompatible: undefined,
  /** The person's own proxy to xAI. */
  xaiProxy: undefined,
  /** The same, never answering a path it does not know. */
  slowXaiProxy: "hangs",
  keylessServer: undefined,
  openRouter: undefined,
} as const;
type FakeName = keyof typeof FAKES;

interface Fake {
  url: string;
  credentials: string[];
  requests: number;
  close: () => Promise<void>;
}

async function startFake(info: (typeof FAKES)[FakeName]): Promise<Fake> {
  const fake: Fake = { url: "", credentials: [], requests: 0, close: async () => {} };
  const record = (authorization: string | undefined): void => {
    fake.requests += 1;
    if (authorization) fake.credentials.push(authorization);
  };
  const http: HttpServer = createServer((req, res) => {
    record(req.headers.authorization);
    const chunks: Buffer[] = [];
    req.on("data", (chunk: Buffer) => chunks.push(chunk));
    req.on("end", () => {
      const path = (req.url ?? "/").split("?")[0] ?? "/";
      const json = (body: unknown, status = 200): void => {
        res.writeHead(status, { "Content-Type": "application/json" });
        res.end(JSON.stringify(body));
      };
      if (path === "/v1/info") {
        if (info === "hangs") return;
        return json(info ?? { error: "not found" }, info ? 200 : 404);
      }
      // Yuwp and xAI both refuse a plain GET of their realtime route this way.
      if (path === "/v1/realtime") return json({ error: "upgrade required" }, 426);
      if (path.startsWith("/v1/audio/transcriptions/stream")) {
        return json(req.method === "POST" ? { session_id: "take" } : { text: "hello" });
      }
      if (path === "/v1/audio/transcriptions") return json({ text: "hello" });
      if (path === "/v1/tts") return void res.end(Buffer.alloc(4));
      if (path === "/v1/audio/speech") {
        const body = JSON.parse(Buffer.concat(chunks).toString("utf8")) as { stream?: boolean };
        if (!body.stream) return void res.end(Buffer.alloc(4));
        const format = { format: "pcm_s16le", encoding: "base64", sample_rate: 24_000 };
        return void res.end(
          [
            { event: "metadata", ...format, channels: 1 },
            { event: "audio", audio: "AAAA" },
            { event: "done" },
          ]
            .map((line) => `${JSON.stringify(line)}\n`)
            .join(""),
        );
      }
      return json({ error: "not found" }, 404);
    });
  });
  const wss = new WebSocketServer({ server: http });
  wss.on("connection", (socket, req) => {
    record(req.headers.authorization);
    socket.send(JSON.stringify({ type: "transcript.created" }));
    socket.on("message", (data, isBinary) => {
      if (!isBinary && String(data).includes("audio.done")) {
        socket.send(JSON.stringify({ type: "transcript.done", text: "hello" }));
      }
    });
  });
  await new Promise<void>((resolve) => http.listen(0, "127.0.0.1", resolve));
  fake.url = `http://127.0.0.1:${(http.address() as AddressInfo).port}`;
  fake.close = async () => {
    for (const client of wss.clients) client.terminate();
    wss.close();
    http.closeAllConnections();
    await new Promise<void>((resolve) => http.close(() => resolve()));
  };
  return fake;
}

let fakes: Record<FakeName, Fake>;
let dir: string;
let storage: Storage;
let server: Server;
let token: string;
let stderr: string[] = [];

/** The file as a person edits it, whatever `oppi config set` would accept. */
function handEdit(voice: VoiceConfig): void {
  const { asr: _asr, tts: _tts, ...rest } = storage.getConfig();
  writeFileSync(storage.getConfigPath(), JSON.stringify({ ...rest, ...voice }));
}

beforeAll(async () => {
  // No model-list refresh: the only credentials sent anywhere are the voice jobs'.
  vi.stubEnv("PI_OFFLINE", "1");
  vi.stubEnv("XAI_API_KEY", "xai-test-key");
  vi.stubEnv("OPENROUTER_API_KEY", "openrouter-test-key");
  vi.spyOn(process.stderr, "write").mockImplementation((line) => {
    stderr.push(String(line));
    return true;
  });
  const started = await Promise.all(
    Object.entries(FAKES).map(async ([name, info]) => [name, await startFake(info)] as const),
  );
  fakes = Object.fromEntries(started) as Record<FakeName, Fake>;
  const agentDir = makeTempDir("oppi-voice-address-pi-");
  vi.stubEnv("PI_CODING_AGENT_DIR", agentDir);
  writeFileSync(
    join(agentDir, "models.json"),
    JSON.stringify({ providers: { openrouter: { baseUrl: `${fakes.openRouter.url}/v1` } } }),
  );

  dir = makeTempDir("oppi-voice-address-");
  storage = new Storage(dir);
  storage.mutateConfig(() => ({ port: 0, host: "127.0.0.1", tls: { mode: "self-signed" } }));
  storage.ensurePaired();
  handEdit({
    asr: { provider: "xai", sttEndpoint: fakes.yuwpAsr.url },
    tts: { provider: "xai", endpoint: fakes.yuwpTts.url },
  });
  storage = new Storage(dir);
  server = new Server(storage);
  await server.start();

  const { publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const jwk = publicKey.export({ format: "jwk" }) as { x: string; y: string };
  const enrolled = storage.enrollViaPairing(storage.issuePairingToken(60_000), {
    publicKey: { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y },
    name: "Voice address test",
  });
  if (!enrolled) throw new Error("enrollment failed");
  token = enrolled.accessToken;
}, 60_000);

afterAll(async () => {
  await server?.stop().catch(() => {});
  await Promise.all(Object.values(fakes ?? {}).map((fake) => fake.close()));
  if (dir) rmSync(dir, { recursive: true, force: true });
  vi.restoreAllMocks();
  vi.unstubAllEnvs();
}, 60_000);

function call(
  method: string,
  path: string,
  body?: unknown,
): Promise<{ status: number; body: Buffer }> {
  return new Promise((resolve, reject) => {
    const req = httpsRequest(
      `https://127.0.0.1:${server.port}${path}`,
      { method, headers: { Authorization: `Bearer ${token}` }, rejectUnauthorized: false },
      (res) => {
        const chunks: Buffer[] = [];
        res.on("data", (chunk: Buffer) => chunks.push(chunk));
        res.on("end", () => resolve({ status: res.statusCode ?? 0, body: Buffer.concat(chunks) }));
        res.on("error", reject);
      },
    );
    req.on("error", reject);
    req.end(body === undefined ? undefined : JSON.stringify(body));
  });
}

/** About This Server's Voice rows, once no probe is outstanding. */
async function voiceStates(): Promise<Record<string, VoiceBackendHealthEntry>> {
  for (;;) {
    const { body } = await call("GET", "/server/info");
    const { voiceBackends } = JSON.parse(body.toString("utf8")) as {
      voiceBackends: VoiceBackendHealthEntry[];
    };
    if (voiceBackends.every((entry) => entry.state !== "checking")) {
      return Object.fromEntries(voiceBackends.map((entry) => [entry.feature, entry]));
    }
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
}

/** One spoken take; resolves to the transcript or the error the phone shows. */
function dictate(): Promise<{ text?: string; error?: string }> {
  const ws = new WebSocket(`wss://127.0.0.1:${server.port}/dictation/stream`, {
    headers: { Authorization: `Bearer ${token}` },
    rejectUnauthorized: false,
  });
  const second = Buffer.alloc(32_000);
  for (let i = 0; i < second.length / 2; i++) {
    second.writeInt16LE(Math.round(12_000 * Math.sin(i / 8)), i * 2);
  }
  return new Promise((resolve, reject) => {
    ws.on("error", reject);
    ws.on("open", () => ws.send(JSON.stringify({ type: "dictation_start" })));
    ws.on("message", (data) => {
      const message = JSON.parse(String(data)) as { type: string; text?: string; error?: string };
      if (message.type === "dictation_ready") {
        ws.send(second);
        ws.send(JSON.stringify({ type: "dictation_stop" }));
      } else if (message.type === "dictation_final" || message.type === "dictation_error") {
        resolve({ text: message.text, error: message.error });
        ws.terminate();
      }
    });
  });
}

type Url = Record<FakeName, string>;
/** The credentials each fake got, in the shape a row expects: fakes without any are absent. */
type Received = Partial<Record<FakeName, string>>;

const WORKING: [name: string, voice: (url: Url) => VoiceConfig, received: Received][] = [
  ["Yuwp dictation", (url) => ({ asr: { provider: "http", sttEndpoint: url.yuwpAsr } }), {}],
  ["Yuwp dictation, no provider", (url) => ({ asr: { sttEndpoint: url.yuwpAsr } }), {}],
  [
    "Yuwp for all three jobs",
    (url) => ({
      asr: { provider: "http", sttEndpoint: url.yuwpAsr, liveVoiceBackend: "yuwp" },
      tts: { provider: "yuwp", endpoint: url.yuwpTts },
    }),
    {},
  ],
  [
    "dictation on the person's xAI proxy",
    (url) => ({ asr: { provider: "xai", sttEndpoint: url.xaiProxy } }),
    { xaiProxy: XAI },
  ],
  [
    "dictation on an xAI proxy named with ws and /v1",
    (url) => ({
      asr: { provider: "xai", sttEndpoint: `${url.xaiProxy.replace("http", "ws")}/v1` },
    }),
    { xaiProxy: XAI },
  ],
  [
    "read aloud on the person's xAI proxy, dictation on Yuwp",
    (url) => ({
      asr: { sttEndpoint: url.yuwpAsr },
      tts: { provider: "xai", endpoint: `${url.xaiProxy}/`, voice: "eve" },
    }),
    { xaiProxy: XAI },
  ],
  [
    "both jobs on an xAI proxy that never answers an unknown path",
    (url) => ({
      asr: { provider: "xai", sttEndpoint: url.slowXaiProxy },
      tts: { provider: "xai", endpoint: url.slowXaiProxy },
    }),
    { slowXaiProxy: XAI },
  ],
  [
    "keyless OpenAI-compatible servers",
    (url) => ({
      asr: { provider: "openai", sttEndpoint: `${url.keylessServer}/v1` },
      tts: { provider: "openai", endpoint: `${url.keylessServer}/v1` },
    }),
    {},
  ],
  ["read aloud, no provider", (url) => ({ tts: { endpoint: `${url.keylessServer}/v1` } }), {}],
  [
    "a model provider, with Yuwp's address kept for Live Voice",
    (url) => ({
      asr: {
        provider: "openai",
        modelProvider: "openrouter",
        sttEndpoint: url.yuwpAsr,
        liveVoiceBackend: "yuwp",
      },
      tts: { provider: "openai", modelProvider: "openrouter", model: "m", endpoint: url.yuwpTts },
    }),
    { openRouter: OPENROUTER },
  ],
  // Nothing tells these two addresses from a person's own proxy, so they are let through.
  [
    "xAI at an address that does not say what it is",
    (url) => ({ asr: { provider: "xai", sttEndpoint: url.yuwpCompatible } }),
    { yuwpCompatible: XAI },
  ],
  [
    "xAI read aloud at the keyless server dictation uses",
    (url) => ({
      asr: { provider: "openai", sttEndpoint: `${url.keylessServer}/v1` },
      tts: { provider: "xai", endpoint: url.keylessServer },
    }),
    { keylessServer: XAI },
  ],
];

const REFUSED: [
  name: string,
  voice: (url: Url) => VoiceConfig,
  refused: { dictation?: string; speech?: string },
][] = [
  [
    "Yuwp's address left when dictation went to xAI",
    (url) => ({
      asr: { sttEndpoint: url.yuwpAsr, provider: "xai", liveVoiceBackend: "grok-voice" },
    }),
    { dictation: `oppi config set asr '{"provider":"xai","liveVoiceBackend":"grok-voice"}'` },
  ],
  [
    "the same address as ws with /v1",
    (url) => ({ asr: { provider: "xai", sttEndpoint: `${url.yuwpAsr.replace("http", "ws")}/v1` } }),
    { dictation: `oppi config set asr '{"provider":"xai"}'` },
  ],
  [
    "Yuwp's address left when read aloud went to xAI",
    (url) => ({ tts: { provider: "xai", endpoint: url.yuwpTts, voice: "eve" } }),
    { speech: `oppi config set tts '{"provider":"xai","voice":"eve"}'` },
  ],
  [
    "xAI dictation at read aloud's Yuwp-compatible address",
    (url) => ({
      asr: { provider: "xai", sttEndpoint: url.yuwpCompatible },
      tts: { provider: "yuwp", endpoint: `${url.yuwpCompatible}/` },
    }),
    { dictation: `oppi config set asr '{"provider":"xai"}'` },
  ],
  [
    "xAI read aloud at dictation's Yuwp-compatible address",
    (url) => ({
      asr: { sttEndpoint: url.yuwpCompatible },
      tts: { provider: "xai", endpoint: url.yuwpCompatible },
    }),
    { speech: `oppi config set tts '{"provider":"xai"}'` },
  ],
];

describe("credentials of a voice job", () => {
  beforeEach(() => {
    stderr = [];
    for (const fake of Object.values(fakes)) fake.credentials = [];
  });

  /** Load the file as the server does, then use every job it sets. */
  async function use(voice: (url: Url) => VoiceConfig) {
    const urls = Object.fromEntries(
      Object.entries(fakes).map(([name, fake]) => [name, fake.url]),
    ) as Url;
    const config = voice(urls);
    handEdit(config);
    expect(Storage.validateConfigFile(storage.getConfigPath(), dir, true)).toMatchObject({
      valid: true,
      errors: [],
    });
    // Reads the file again before it writes nothing.
    storage.mutateConfig(() => ({}));
    expect(storage.getConfig()).toMatchObject(config);

    const states = await voiceStates();
    const dictation = config.asr ? await dictate() : undefined;
    const speech = config.tts ? await call("POST", "/speech", { text: "Hi." }) : undefined;
    const received = Object.fromEntries(
      Object.entries(fakes).flatMap(([name, fake]) =>
        fake.credentials.length ? [[name, [...new Set(fake.credentials)].join()]] : [],
      ),
    );
    return { config, states, dictation, speech, received };
  }

  it.each(WORKING)("%s works as before", async (_name, voice, expected) => {
    const { config, states, dictation, speech, received } = await use(voice);
    if (config.asr) {
      expect(states.dictation).toMatchObject({ state: "ready" });
      expect(dictation).toEqual({ text: "hello", error: undefined });
    }
    if (config.tts) {
      expect(states.speech).toMatchObject({ state: "ready" });
      expect(speech?.status, speech?.body.toString("utf8")).toBe(200);
    }
    if (config.asr?.liveVoiceBackend === "yuwp") {
      expect(states.liveVoice).toMatchObject({ state: "ready" });
    }
    expect(received).toEqual(expected);
  });

  it.each(REFUSED)("refuses %s", async (_name, voice, refused) => {
    const { config, states, dictation, speech, received } = await use(voice);
    const reads = (address: string | undefined, command: string): string =>
      `(${address}) is Yuwp's address, not xAI's, so your xAI sign-in is not sent there. Run: ${command}`;
    if (refused.dictation) {
      const message = `asr.sttEndpoint ${reads(config.asr?.sttEndpoint, refused.dictation)}`;
      expect(states.dictation).toMatchObject({ state: "not_configured", detail: message });
      expect(dictation).toEqual({ text: undefined, error: message });
    }
    if (refused.speech) {
      const message = `tts.endpoint ${reads(config.tts?.endpoint, refused.speech)}`;
      expect(states.speech).toMatchObject({ state: "not_configured", detail: message });
      expect(speech?.status).toBe(503);
      expect(JSON.parse(speech?.body.toString("utf8") ?? "")).toMatchObject({ error: message });
    }
    expect(received).toEqual({});
  });

  it("says it once in the log, and in Live Voice when a call would speak that way", async () => {
    // A combination no other row used: the log keeps what it said for the process's life.
    const voice = (url: Url): VoiceConfig => ({
      asr: { provider: "http", sttEndpoint: url.yuwpAsr },
      tts: { provider: "xai", endpoint: url.yuwpTts, voice: "rex" },
    });
    const { states } = await use(voice);
    await use(voice);
    expect(states.liveVoice).toMatchObject({
      state: "not_configured",
      detail: expect.stringContaining(`oppi config set tts '{"provider":"xai","voice":"rex"}'`),
    });
    const lines = stderr
      .join("")
      .split("\n")
      .filter((line) => line.includes("rex"));
    const refusals = lines.map((line) => JSON.parse(line) as Record<string, unknown>);
    expect(refusals.filter((line) => line.event === "voice.xai_address_refused")).toEqual([
      expect.objectContaining({ level: "warn", job: "tts", message: states.speech?.detail }),
    ]);
    // What the fix does: the address is gone, so nothing is refused or asked any more.
    const before = fakes.yuwpTts.requests;
    handEdit({ asr: { provider: "xai" }, tts: { provider: "xai", voice: "rex" } });
    storage.mutateConfig(() => ({}));
    const fixed = await voiceStates();
    expect(fixed.dictation).toMatchObject({ state: "ready", target: "xAI" });
    expect(fixed.speech).toMatchObject({ state: "ready", target: "xAI" });
    expect(fakes.yuwpTts.requests).toBe(before);
  });
});

describe("an address another job uses as Yuwp", () => {
  const LIVE = { provider: "xai", liveVoiceBackend: "yuwp" } as const;
  it.each<[string, string, VoiceConfig, boolean]>([
    ["Live Voice's default Yuwp", "http://127.0.0.1:7936", { asr: LIVE }, true],
    ["a default Yuwp nobody named", "http://127.0.0.1:7936", { asr: { provider: "xai" } }, false],
    [
      "another path on the same host",
      "https://voice.example/xai",
      { tts: { provider: "yuwp", endpoint: "https://voice.example/yuwp" } },
      false,
    ],
    [
      "an unused address beside a model provider",
      "https://voice.example",
      { asr: { provider: "openai", modelProvider: "groq", sttEndpoint: "https://voice.example" } },
      false,
    ],
  ])("%s", (_name, address, voice, expected) => {
    expect(isSetForYuwp(address, voice)).toBe(expected);
  });
});

describe("oppi config set <job>.provider", () => {
  const YUWP = "http://127.0.0.1:7936";
  const PROXY = "https://xai.example";
  it.each<[string, VoiceConfig, string, string | undefined]>([
    [
      "asr",
      { asr: { sttEndpoint: YUWP, sttModel: "qwen" } },
      "xai",
      '{"provider":"xai","liveVoiceBackend":"yuwp"}',
    ],
    [
      "asr",
      { asr: { provider: "http", sttEndpoint: PROXY, liveVoiceBackend: "grok-voice" } },
      "xai",
      '{"provider":"xai","liveVoiceBackend":"grok-voice"}',
    ],
    ["asr", { asr: { provider: "openai", sttEndpoint: PROXY } }, "xai", '{"provider":"xai"}'],
    ["tts", { tts: { provider: "yuwp", endpoint: YUWP, voice: "e" } }, "xai", '{"provider":"xai"}'],
    ["tts", { tts: { endpoint: `${YUWP}/v1` } }, "xai", '{"provider":"xai"}'],
    [
      "asr",
      { asr: { provider: "xai", sttEndpoint: PROXY } },
      "http",
      '{"provider":"http","sttEndpoint":"<address>"}',
    ],
    [
      "tts",
      { tts: { provider: "xai", endpoint: PROXY, voice: "eve" } },
      "yuwp",
      '{"provider":"yuwp","endpoint":"<address>"}',
    ],
    [
      "tts",
      { tts: { provider: "xai", endpoint: PROXY, modelProvider: "openrouter", model: "m" } },
      "openai",
      '{"provider":"openai","modelProvider":"openrouter","model":"m"}',
    ],
    // Nothing of another service stays, or xAI is on neither side.
    ["asr", { asr: { provider: "xai", sttEndpoint: PROXY } }, "xai", undefined],
    ["asr", { asr: { provider: "http", sttEndpoint: "https://api.x.ai" } }, "xai", undefined],
    ["asr", { asr: { provider: "http", sttEndpoint: YUWP } }, "openai", undefined],
    ["tts", { tts: { provider: "openai", modelProvider: "openrouter" } }, "xai", undefined],
    ["tts", {}, "xai", undefined],
    ["asr", { asr: { provider: "xai", sttEndpoint: PROXY } }, "bogus", undefined],
  ])("%s %j to %s", (job, voice, provider, value) => {
    const refusal = providerChangeRefusal(job as "asr" | "tts", voice, provider);
    if (value === undefined) expect(refusal).toBeUndefined();
    else expect(refusal).toContain(`\n    oppi config set ${job} '${value}'`);
    expect(refusal ?? "").not.toContain("without its login");
  });

  it.each([undefined, "yuwp"] as const)(
    "says that Live Voice (%s) stops when it uses the address too",
    (liveVoiceBackend) => {
      const asr = {
        provider: "http",
        sttEndpoint: "http://studio.lan:7936",
        liveVoiceBackend,
      } as const;
      const refusal = providerChangeRefusal("asr", { asr }, "xai");
      expect(refusal).toContain(`oppi config set asr '{"provider":"xai"}'\n`);
      expect(refusal).toContain("this command turns Live Voice off");
      expect(refusal).toContain('add "liveVoiceBackend":"grok-voice"');
    },
  );

  it("says nothing of Live Voice when it does not change", () => {
    const asr = { provider: "http", sttEndpoint: PROXY, liveVoiceBackend: "openrouter" } as const;
    expect(providerChangeRefusal("asr", { asr }, "xai")).not.toContain("Live Voice");
    expect(providerChangeRefusal("asr", { asr: { sttEndpoint: YUWP } }, "xai")).not.toContain(
      "Live Voice",
    );
  });

  it("says that Live Voice moves with dictation off xAI", () => {
    const asr = { provider: "xai", sttEndpoint: PROXY, liveVoiceBackend: "yuwp" } as const;
    expect(providerChangeRefusal("asr", { asr }, "http")).toContain(
      "Live Voice moves from http://localhost:7936 to that address too",
    );
  });

  it.each([
    "ws://me:hunter2@fish.example/v1/realtime",
    "wss://fish.example/v1/realtime?token=hunter2",
  ])("leaves the secret of %s to the person", async (fishRealtimeEndpoint) => {
    const command = `{"provider":"xai","liveVoiceBackend":"fish-realtime","fishRealtimeEndpoint":"<your Fish Realtime address>"}`;
    const live = { liveVoiceBackend: "fish-realtime", fishRealtimeEndpoint } as const;
    const messages = [
      providerChangeRefusal(
        "asr",
        { asr: { sttEndpoint: `${PROXY}?key=hunter2`, ...live } },
        "xai",
      ),
      await xaiAddressRefusal(
        "asr",
        {
          asr: { provider: "xai", sttEndpoint: "https://me:hunter2@tts.example", ...live },
          tts: { provider: "yuwp", endpoint: "https://tts.example" },
        },
        () => Promise.reject(new Error("asked an address the settings already name")),
      ),
    ];
    for (const message of messages) {
      expect(message).toContain(`oppi config set asr '${command}'`);
      expect(message).toContain("with your own address in place of <your Fish Realtime address>");
      expect(message).not.toContain("hunter2");
      expect(message).toContain("shown without its login");
    }
    // Pasted as it is, the placeholder is refused rather than saved.
    const pasted = Storage.validateConfig(
      { ...Storage.getDefaultConfig("/tmp/unused"), asr: JSON.parse(command) as unknown },
      "/tmp/unused",
      true,
    );
    expect(pasted.errors).toEqual([expect.stringContaining("config.asr.fishRealtimeEndpoint")]);
  });

  describe("in the CLI", () => {
    useCliDataDir();
    const saved = (): ServerConfig => new Storage(cliDataDir).getConfig();

    it("changes nothing, and names the command that does", () => {
      run(["config", "set", "asr", `{"provider":"http","sttEndpoint":"${YUWP}"}`]);
      const refused = run(["config", "set", "asr.provider", "xai"]);
      expect(refused.exitCode).toBe(1);
      expect(refused.stdout).toContain(`asr.sttEndpoint is still ${YUWP}`);
      expect(refused.stdout).toContain("your xAI sign-in would be sent there");
      expect(saved().asr).toEqual({ provider: "http", sttEndpoint: YUWP });

      const value = /oppi config set asr '(.*)'/.exec(refused.stdout)?.[1] ?? "";
      expect(run(["config", "set", "asr", value]).exitCode).toBe(0);
      expect(saved().asr).toEqual({ provider: "xai", liveVoiceBackend: "yuwp" });

      // An address given in the same change is the person's own.
      const own = { provider: "xai", sttEndpoint: YUWP };
      expect(run(["config", "set", "asr", JSON.stringify(own)]).exitCode).toBe(0);
      expect(saved().asr).toEqual(own);
      // Other keys of a pair that is already there can still change.
      expect(run(["config", "set", "asr.language", "en"]).exitCode).toBe(0);
    }, 60_000);
  });
});
