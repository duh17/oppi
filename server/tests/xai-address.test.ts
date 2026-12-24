/** What the server remembers about an address set for xAI, and when it asks again. */
import { createServer, type Server, type ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { startSpeech } from "../src/speech-synthesis.js";
import type { ServerConfig } from "../src/types.js";
import { VoiceBackendHealth } from "../src/voice-backend-health.js";
import { xaiAddressRefusal, yuwpAnswer } from "../src/xai-address.js";
import { waitForCondition } from "./harness/async.js";

type Reply = (res: ServerResponse) => void;

function json(status: number, body: string): Reply {
  return (res) => {
    res.writeHead(status, { "Content-Type": "application/json" });
    res.end(body);
  };
}

const YUWP = json(200, '{"status":"ready","service":"yuwp-tts"}');
const NOT_FOUND = json(404, '{"error":"not found"}');
const SILENT: Reply = () => {};

let server: Server;
let url: string;
let reply: Reply;
let asked: number;
let credentials: number;
let clock: number;
/** Its own path per test, since answers are remembered and a port can come back. */
let test = 0;

async function listen(port = 0): Promise<void> {
  server = createServer((req, res) => {
    if (req.headers.authorization) credentials += 1;
    if (req.url?.endsWith("/v1/info")) {
      asked += 1;
      reply(res);
    } else {
      res.end(Buffer.alloc(4));
    }
  });
  await new Promise<void>((resolve) => server.listen(port, "127.0.0.1", resolve));
  url = `http://127.0.0.1:${(server.address() as AddressInfo).port}/${test}`;
}

async function close(): Promise<void> {
  server.closeAllConnections();
  await new Promise<void>((resolve) => server.close(() => resolve()));
}

beforeEach(async () => {
  test += 1;
  asked = 0;
  credentials = 0;
  reply = NOT_FOUND;
  clock = performance.now();
  vi.spyOn(performance, "now").mockImplementation(() => clock);
  await listen();
});
afterEach(async () => {
  vi.restoreAllMocks();
  if (server.listening) await close();
});

const tts = (): NonNullable<ServerConfig["tts"]> => ({ provider: "xai", endpoint: url });
const refusal = (): Promise<string | undefined> => xaiAddressRefusal("tts", { tts: tts() }, fetch);
/** The outcome of a use that waits for no request; fails when it does wait. */
async function refusalAtOnce(): Promise<string | undefined> {
  const waited = new Promise<never>((_resolve, reject) =>
    setTimeout(() => reject(new Error("waited for the address")), 0),
  );
  return Promise.race([refusal(), waited]);
}
/** Let the background ask of an answer that is no longer fresh end. */
async function askAgain(): Promise<void> {
  clock += 16_000;
  await yuwpAnswer(url, fetch).asking;
}
async function healthState(): Promise<string | undefined> {
  const health = new VoiceBackendHealth({
    loadedConfig: () => ({ tts: tts() }),
    voiceConfig: () => ({ tts: tts() }),
    getAuth: async () => ({ auth: { apiKey: "xai-test-key" } }),
  });
  return (await health.entries()).find((entry) => entry.feature === "speech")?.state;
}

describe("an address set for xAI", () => {
  it("stays refused once known as Yuwp, until something else answers in full", async () => {
    reply = YUWP;
    expect(await refusal()).toContain("is Yuwp's address");

    const broken: [string, Reply][] = [
      ["silent", SILENT],
      ["a proxy in front of a stopped Yuwp", json(502, "bad gateway")],
      ["cut short", json(200, '{"status":"ready","serv')],
      ["too large", json(200, JSON.stringify({ pad: "x".repeat(70_000) }))],
    ];
    for (const [name, answer] of broken) {
      reply = answer;
      const before = asked;
      await askAgain();
      expect(asked, name).toBe(before + 1);
      expect(await refusalAtOnce(), name).toContain("is Yuwp's address");
      expect(await healthState(), name).toBe("not_configured");
    }

    reply = NOT_FOUND;
    await askAgain();
    expect(await refusalAtOnce()).toBeUndefined();
    expect(await healthState()).toBe("ready");
  });

  it("makes only the first use of a silent proxy wait", async () => {
    reply = SILENT;
    const started = Date.now();
    // Uses at the same time share one request.
    expect(await Promise.all([refusal(), refusal()])).toEqual([undefined, undefined]);
    expect(Date.now() - started).toBeGreaterThan(1_000);
    expect(asked).toBe(1);
    expect(await refusalAtOnce()).toBeUndefined();
    expect(asked).toBe(1);

    // No longer fresh: still used at once, and asked again meanwhile.
    clock += 16_000;
    expect(await refusalAtOnce()).toBeUndefined();
    reply = YUWP;
    await yuwpAnswer(url, fetch).asking;
    expect(asked).toBe(2);
    await askAgain();
    expect(await refusalAtOnce()).toContain("is Yuwp's address");
  });

  it("waits for a new answer after ten minutes without one", async () => {
    expect(await refusal()).toBeUndefined();
    reply = YUWP;
    clock += 11 * 60_000;
    expect(await refusal()).toContain("is Yuwp's address");
  });

  it.each([
    ["a server error", async () => void (reply = json(503, "starting"))],
    ["a refused connection", close],
  ])("asks again on the next use after %s", async (_name, fail) => {
    await fail();
    expect(await refusal()).toBeUndefined();
    if (!server.listening) await listen(Number(new URL(url).port));
    reply = YUWP;
    expect(await refusal()).toContain("is Yuwp's address");
  });

  it("does not read an answer without end", async () => {
    let closed = false;
    reply = (res) => {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.on("close", () => (closed = true));
      const write = (): void => {
        while (!res.destroyed && res.write("x".repeat(16_384)));
        if (!res.destroyed) res.once("drain", write);
      };
      write();
    };
    expect(await refusal()).toBeUndefined();
    await waitForCondition(() => closed, { description: "the download to stop" });
  });

  it("lets a listener who talks over the reply go at once, and sends nothing", async () => {
    reply = SILENT;
    const listener = new AbortController();
    const speech = startSpeech(tts(), "Hi.", listener.signal, {
      resolveApiKey: async () => "xai-test-key",
    });
    await waitForCondition(() => asked === 1, { description: "the address to be asked" });
    listener.abort(new Error("barge-in"));
    await expect(speech).rejects.toThrow("barge-in");
    // The address is still being asked, for the next reply.
    expect(yuwpAnswer(url, fetch).asking).toBeDefined();
    expect(credentials).toBe(0);
  });
});
