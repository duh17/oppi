import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  SttSessionCreateError,
  StreamingSttProvider,
  type SttTranscriptUpdate,
} from "../src/stt-provider.js";

const BASE = "http://localhost:9999";
const STREAM_URL = `${BASE}/v1/audio/transcriptions/stream`;
const INFO_URL = `${BASE}/v1/info`;
const FIXTURE_DIR = join(import.meta.dirname, "fixtures", "yuwp-asr-stream");

interface JsonSchema {
  $defs?: Record<string, JsonSchema>;
  $ref?: string;
  type?: string;
  enum?: unknown[];
  oneOf?: JsonSchema[];
  properties?: Record<string, JsonSchema>;
  required?: string[];
  additionalProperties?: boolean | JsonSchema;
  items?: JsonSchema;
  minimum?: number;
  maximum?: number;
  minLength?: number;
  maxItems?: number;
}

const SCHEMA = readFixture<JsonSchema>("schema.json");

function readFixture<T = unknown>(name: string): T {
  return JSON.parse(readFileSync(join(FIXTURE_DIR, name), "utf8")) as T;
}

function resolveRef(node: JsonSchema): JsonSchema {
  if (!node.$ref) return node;
  const prefix = "#/$defs/";
  if (!node.$ref.startsWith(prefix)) {
    throw new Error(`unsupported schema $ref: ${node.$ref}`);
  }
  const target = SCHEMA.$defs?.[node.$ref.slice(prefix.length)];
  if (!target) throw new Error(`unresolved schema $ref: ${node.$ref}`);
  return target;
}

function typeMatches(type: string, value: unknown): boolean {
  switch (type) {
    case "object":
      return typeof value === "object" && value !== null && !Array.isArray(value);
    case "array":
      return Array.isArray(value);
    case "string":
      return typeof value === "string";
    case "boolean":
      return typeof value === "boolean";
    case "integer":
      return typeof value === "number" && Number.isInteger(value);
    case "number":
      return typeof value === "number" && Number.isFinite(value);
    default:
      throw new Error(`unsupported schema type: ${type}`);
  }
}

/** The subset of JSON Schema the pinned yuwp-asr stream schema uses. */
function validateSchema(node: JsonSchema, value: unknown, path = "$"): string[] {
  const schema = resolveRef(node);
  if (schema.oneOf) {
    const passing = schema.oneOf.filter(
      (branch) => validateSchema(branch, value, path).length === 0,
    );
    return passing.length === 1
      ? []
      : [`${path}: must match exactly one oneOf branch (matched ${passing.length})`];
  }
  const errors: string[] = [];
  if (schema.enum && !schema.enum.some((entry) => entry === value)) {
    errors.push(`${path}: ${JSON.stringify(value)} is not one of ${JSON.stringify(schema.enum)}`);
  }
  if (schema.type && !typeMatches(schema.type, value)) {
    errors.push(`${path}: expected ${schema.type}, got ${JSON.stringify(value)}`);
    return errors;
  }
  if (schema.type === "object" && typeMatches("object", value)) {
    const record = value as Record<string, unknown>;
    for (const key of schema.required ?? []) {
      if (!Object.hasOwn(record, key)) errors.push(`${path}.${key}: required`);
    }
    for (const [key, child] of Object.entries(record)) {
      const property = schema.properties?.[key];
      if (property) {
        errors.push(...validateSchema(property, child, `${path}.${key}`));
      } else if (schema.additionalProperties === false) {
        errors.push(`${path}.${key}: additional property not allowed`);
      } else if (
        typeof schema.additionalProperties === "object" &&
        schema.additionalProperties !== null
      ) {
        errors.push(...validateSchema(schema.additionalProperties, child, `${path}.${key}`));
      }
    }
  }
  if (schema.type === "array" && Array.isArray(value)) {
    if (schema.maxItems !== undefined && value.length > schema.maxItems) {
      errors.push(`${path}: expected at most ${schema.maxItems} items, got ${value.length}`);
    }
    const items = schema.items;
    if (items) {
      value.forEach((item, index) => {
        errors.push(...validateSchema(items, item, `${path}[${index}]`));
      });
    }
  }
  if (typeof value === "number") {
    if (schema.minimum !== undefined && value < schema.minimum) {
      errors.push(`${path}: ${value} is below minimum ${schema.minimum}`);
    }
    if (schema.maximum !== undefined && value > schema.maximum) {
      errors.push(`${path}: ${value} is above maximum ${schema.maximum}`);
    }
  }
  if (typeof value === "string" && schema.minLength !== undefined) {
    if (value.length < schema.minLength) {
      errors.push(`${path}: shorter than minLength ${schema.minLength}`);
    }
  }
  return errors;
}

function expectSchemaValid(definition: string, value: unknown): void {
  const schema = SCHEMA.$defs?.[definition];
  expect(schema, `schema definition ${definition}`).toBeDefined();
  if (!schema) return;
  expect(validateSchema(schema, value), `${definition}: ${JSON.stringify(value)}`).toEqual([]);
}

function schemaDefinitionForFixture(file: string): string {
  if (/^create-request-.*\.json$/.test(file)) return "CreateRequest";
  if (/^create-response.*\.json$/.test(file)) return "CreateResponse";
  if (/^update-.*\.json$/.test(file) || file === "delete-final-response.json") return "Update";
  if (file === "delete-discard-response.json") return "DiscardResponse";
  if (/^error-.*\.json$/.test(file)) return "ErrorResponse";
  throw new Error(`unclassified yuwp-asr-stream fixture: ${file}`);
}

interface FetchCall {
  url: string;
  method: string;
  jsonBody?: unknown;
}

function okJson(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

function mockFetch(
  handler: (url: string, method: string) => Response | Promise<Response> | undefined,
): { fetchFn: typeof globalThis.fetch; calls: FetchCall[] } {
  const calls: FetchCall[] = [];
  const fetchFn = (async (input: string | URL | Request, init?: RequestInit) => {
    const url =
      typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    const method = init?.method ?? "GET";
    let jsonBody: unknown;
    if (typeof init?.body === "string") {
      jsonBody = JSON.parse(init.body) as unknown;
    }
    calls.push({ url, method, jsonBody });
    const response = handler(url, method);
    if (response === undefined) throw new Error(`Unexpected fetch request: ${method} ${url}`);
    return await response;
  }) as typeof globalThis.fetch;
  return { fetchFn, calls };
}

function makeProvider(fetchFn: typeof globalThis.fetch): StreamingSttProvider {
  return new StreamingSttProvider({ endpoint: BASE, model: "test-model" }, fetchFn, 100);
}

async function flush(): Promise<void> {
  for (let i = 0; i < 10; i++) {
    vi.advanceTimersByTime(0);
    await Promise.resolve();
  }
}

const isDelete = (call: FetchCall): boolean => call.method === "DELETE";
const isCreate = (call: FetchCall): boolean => call.method === "POST" && call.url === STREAM_URL;

describe("pinned yuwp-asr-stream fixtures", () => {
  beforeEach(() => {
    vi.useFakeTimers();
  });

  afterEach(() => {
    vi.useRealTimers();
  });

  it("every pinned fixture conforms to the pinned schema", () => {
    const files = readdirSync(FIXTURE_DIR)
      .filter((name) => name.endsWith(".json") && name !== "schema.json")
      .sort();
    expect(files).toEqual([
      "create-request-full.json",
      "create-request-minimal.json",
      "create-response-minimal.json",
      "create-response.json",
      "delete-discard-response.json",
      "delete-final-response.json",
      "error-invalid-request.json",
      "error-string.json",
      "update-endpointing.json",
      "update-partial-preview.json",
      "update-partial.json",
      "update-pause-pass-cjk.json",
      "update-pause-pass-emoji.json",
      "update-segment-commit.json",
    ]);
    for (const file of files) {
      expectSchemaValid(schemaDefinitionForFixture(file), readFixture(file));
    }
  });

  it("the schema validator rejects missing required keys and wrong types", () => {
    const update = SCHEMA.$defs?.Update;
    const createRequest = SCHEMA.$defs?.CreateRequest;
    const createResponse = SCHEMA.$defs?.CreateResponse;
    expect(update && validateSchema(update, { text: "only text" }).length > 0).toBe(true);
    expect(
      createRequest &&
        validateSchema(createRequest, {
          model: "ok",
          stream_config: { contextual_strings: [7] },
        }).length > 0,
    ).toBe(true);
    expect(
      createResponse &&
        validateSchema(createResponse, {
          session_id: "",
          context_applied: "yes",
          endpointing_applied: true,
        }).length > 0,
    ).toBe(true);
  });

  describe("create responses", () => {
    it.each([
      { file: "create-response.json", sessionId: "a1b2c3d4e5f6", contextApplied: true },
      {
        file: "create-response-minimal.json",
        sessionId: "0f9e8d7c6b5a",
        contextApplied: false,
      },
    ])("parses $file and targets its session", async ({ file, sessionId, contextApplied }) => {
      const fixture = readFixture(file);
      const finalFixture = readFixture("delete-final-response.json");
      const { fetchFn, calls } = mockFetch((url, method) => {
        if (method === "GET" && url === INFO_URL) return new Response("", { status: 404 });
        if (method === "POST" && url === STREAM_URL) return okJson(fixture);
        if (method === "POST" && url === `${STREAM_URL}/${sessionId}`) {
          return okJson(readFixture("update-partial.json"));
        }
        if (method === "DELETE" && url === `${STREAM_URL}/${sessionId}`) {
          return okJson(finalFixture);
        }
        return undefined;
      });
      const provider = makeProvider(fetchFn);
      const started = await provider.start({ contextualStrings: ["Yuwp"] });
      expect(started).toEqual({ contextApplied });

      provider.feedAudio(Buffer.from([1, 2]));
      vi.advanceTimersByTime(100);
      await flush();
      expect(calls.some((c) => c.method === "POST" && c.url === `${STREAM_URL}/${sessionId}`)).toBe(
        true,
      );

      const result = await provider.stop();
      expect(result).toEqual({
        text: "And so my fellow Americans, ask not what your country can do for you.",
        committedText: "And so my fellow Americans, ask not what your country can do for you.",
        activeText: "",
      });
      expect(calls.filter(isDelete).map((c) => c.url)).toEqual([`${STREAM_URL}/${sessionId}`]);
    });
  });

  describe("update responses", () => {
    it.each([
      {
        file: "update-partial.json",
        expected: {
          text: "And so my fellow Americans ask not",
          committedText: "And so my fellow Americans",
          activeText: "ask not",
        } satisfies SttTranscriptUpdate,
      },
      {
        file: "update-partial-preview.json",
        expected: {
          text: "And so my fellow",
          committedText: "",
          activeText: "And so my fellow",
        } satisfies SttTranscriptUpdate,
      },
      {
        file: "update-segment-commit.json",
        expected: {
          text: "And so my fellow Americans, ask not what your country can do for you.",
          committedText: "And so my fellow Americans, ask not what your country can do for you.",
          activeText: "",
          snap: true,
        } satisfies SttTranscriptUpdate,
      },
      {
        file: "update-endpointing.json",
        expected: {
          text: "Ask what you can do for your country.",
          committedText: "Ask what you can do for your country.",
          activeText: "",
        } satisfies SttTranscriptUpdate,
      },
      {
        file: "update-pause-pass-cjk.json",
        expected: {
          text: "我们今天去调试接口然后继续",
          committedText: "我们今天去调试接口",
          activeText: "然后继续",
          snap: true,
        } satisfies SttTranscriptUpdate,
      },
      {
        file: "update-pause-pass-emoji.json",
        expected: {
          text: "👍 Great work on the linker next",
          committedText: "👍 Great work on the linker",
          activeText: "next",
          snap: true,
        } satisfies SttTranscriptUpdate,
      },
    ])("parses $file into its preview and snap fields", async ({ file, expected }) => {
      const fixture = readFixture(file);
      const { fetchFn } = mockFetch((url, method) => {
        if (method === "GET" && url === INFO_URL) return new Response("", { status: 404 });
        if (method === "POST" && url === STREAM_URL) {
          return okJson(readFixture("create-response.json"));
        }
        if (method === "POST" && url === `${STREAM_URL}/a1b2c3d4e5f6`) return okJson(fixture);
        if (method === "DELETE" && url.startsWith(`${STREAM_URL}/`)) {
          return okJson(readFixture("delete-final-response.json"));
        }
        return undefined;
      });
      const provider = makeProvider(fetchFn);
      const updates: SttTranscriptUpdate[] = [];
      provider.onToken((update) => updates.push(update));
      await provider.start();
      provider.feedAudio(Buffer.from([1, 2]));
      vi.advanceTimersByTime(100);
      await flush();

      expect(updates).toEqual([expected]);
      await provider.stop();
    });

    it("ignores unknown additive fields on create, updates and final", async () => {
      const create = { ...readFixture<Record<string, unknown>>("create-response.json"), future: 1 };
      const update = {
        ...readFixture<Record<string, unknown>>("update-partial.json"),
        future_update: { nested: true },
        words: [{ word: "future", start: 0, end: 1 }],
      };
      const final = {
        ...readFixture<Record<string, unknown>>("delete-final-response.json"),
        words: [],
        future_final: "ignored",
      };
      const { fetchFn } = mockFetch((url, method) => {
        if (method === "GET" && url === INFO_URL) return new Response("", { status: 404 });
        if (method === "POST" && url === STREAM_URL) return okJson(create);
        if (method === "POST" && url.endsWith("/a1b2c3d4e5f6")) return okJson(update);
        if (method === "DELETE" && url.endsWith("/a1b2c3d4e5f6")) return okJson(final);
        return undefined;
      });
      const provider = makeProvider(fetchFn);
      const updates: SttTranscriptUpdate[] = [];
      provider.onToken((u) => updates.push(u));
      await provider.start();
      provider.feedAudio(Buffer.from([1, 2]));
      vi.advanceTimersByTime(100);
      await flush();
      expect(updates).toEqual([
        {
          text: "And so my fellow Americans ask not",
          committedText: "And so my fellow Americans",
          activeText: "ask not",
        },
      ]);
      await expect(provider.stop()).resolves.toEqual({
        text: "And so my fellow Americans, ask not what your country can do for you.",
        committedText: "And so my fellow Americans, ask not what your country can do for you.",
        activeText: "",
      });
    });
  });

  it("parses delete-final-response on the real stop DELETE", async () => {
    const fixture = readFixture("delete-final-response.json");
    const { fetchFn, calls } = mockFetch((url, method) => {
      if (method === "GET" && url === INFO_URL) return new Response("", { status: 404 });
      if (method === "POST" && url === STREAM_URL) {
        return okJson(readFixture("create-response.json"));
      }
      if (method === "DELETE" && url === `${STREAM_URL}/a1b2c3d4e5f6`) return okJson(fixture);
      return undefined;
    });
    const provider = makeProvider(fetchFn);
    await provider.start();
    const result = await provider.stop();
    expect(result).toEqual({
      text: "And so my fellow Americans, ask not what your country can do for you.",
      committedText: "And so my fellow Americans, ask not what your country can do for you.",
      activeText: "",
    });
    expect(calls.filter(isDelete).map((c) => c.url)).toEqual([`${STREAM_URL}/a1b2c3d4e5f6`]);
  });

  it("accepts delete-discard-response on abandoned sessions and sends ?discard=true", async () => {
    const discard = readFixture("delete-discard-response.json");
    const { fetchFn, calls } = mockFetch((url, method) => {
      if (method === "GET" && url === INFO_URL) return new Response("", { status: 404 });
      if (method === "POST" && url === STREAM_URL) {
        return okJson(readFixture("create-response.json"));
      }
      if (method === "DELETE" && url === `${STREAM_URL}/a1b2c3d4e5f6?discard=true`) {
        return okJson(discard);
      }
      return undefined;
    });
    const provider = makeProvider(fetchFn);
    await provider.start();
    await expect(provider.dispose()).resolves.toBeUndefined();
    expect(calls.filter(isDelete).map((c) => c.url)).toEqual([
      `${STREAM_URL}/a1b2c3d4e5f6?discard=true`,
    ]);
  });

  describe("error responses", () => {
    it.each([
      {
        file: "error-invalid-request.json",
        status: 400,
        detail: "stream_config.endpointing_ms must be an integer from 0 to 5000.",
      },
      { file: "error-string.json", status: 404, detail: "session not found" },
    ])(
      "handles $file on create and final stop without echoing the body",
      async ({ file, status, detail }) => {
        const errorBody = readFixture(file);
        const createMock = mockFetch((url, method) => {
          if (method === "GET" && url === INFO_URL) return new Response("", { status: 404 });
          if (method === "POST" && url === STREAM_URL) return okJson(errorBody, status);
          return undefined;
        });
        const createError = await makeProvider(createMock.fetchFn)
          .start({ contextualStrings: ["Yuwp"] })
          .then(
            () => undefined,
            (err: unknown) => err,
          );
        expect(createError).toBeInstanceOf(SttSessionCreateError);
        expect(createError).toMatchObject({ category: "http_error", status });
        expect((createError as Error).message).not.toContain(detail);

        const stopMock = mockFetch((url, method) => {
          if (method === "GET" && url === INFO_URL) return new Response("", { status: 404 });
          if (method === "POST" && url === STREAM_URL) {
            return okJson(readFixture("create-response.json"));
          }
          if (method === "POST" && url === `${STREAM_URL}/a1b2c3d4e5f6`) {
            return okJson(readFixture("update-partial.json"));
          }
          if (method === "DELETE" && url === `${STREAM_URL}/a1b2c3d4e5f6`) {
            return okJson(errorBody, status);
          }
          return undefined;
        });
        const provider = makeProvider(stopMock.fetchFn);
        const updates: SttTranscriptUpdate[] = [];
        provider.onToken((update) => updates.push(update));
        await provider.start();
        provider.feedAudio(Buffer.from([1, 2]));
        vi.advanceTimersByTime(100);
        await flush();
        expect(updates).toHaveLength(1);
        await expect(provider.stop()).resolves.toEqual({
          text: "And so my fellow Americans ask not",
          incomplete: "stt_final_incomplete",
        });
      },
    );
  });

  it("builds create requests conforming to the schema CreateRequest", async () => {
    const { fetchFn, calls } = mockFetch((url, method) => {
      if (method === "GET" && url === INFO_URL) return new Response("", { status: 404 });
      if (method === "POST" && url === STREAM_URL) {
        return okJson(readFixture("create-response.json"));
      }
      if (method === "DELETE" && url.startsWith(`${STREAM_URL}/`)) {
        return okJson(readFixture("delete-final-response.json"));
      }
      return undefined;
    });
    const provider = makeProvider(fetchFn);
    await provider.start();
    await provider.stop();
    await provider.start({ contextualStrings: ["Yuwp", "Qwen3-ASR"] });
    await provider.stop();

    const bodies = calls.filter(isCreate).map((c) => c.jsonBody);
    expect(bodies).toEqual([
      { model: "test-model" },
      { model: "test-model", stream_config: { contextual_strings: ["Yuwp", "Qwen3-ASR"] } },
    ]);
    for (const body of bodies) {
      expectSchemaValid("CreateRequest", body);
    }
  });
});
