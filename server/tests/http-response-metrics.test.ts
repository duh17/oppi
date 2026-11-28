import { describe, expect, it } from "vitest";

import { ServerTelemetry } from "../src/telemetry/server-telemetry.js";
import type { TelemetryEventRecord } from "../src/types.js";
import {
  httpRequestCountEvent,
  httpRequestEvent,
  observeHttpResponse,
  shouldRecordHttpRequestMetric,
} from "../src/http-request-metrics.js";
import type { IncomingMessage, ServerResponse } from "node:http";

function fakeResponse(init?: {
  statusCode?: number;
  headers?: Record<string, string>;
  upgrade?: string;
}): { req: IncomingMessage; res: ServerResponse; writes: unknown[] } {
  const headers = new Map(Object.entries(init?.headers ?? {}));
  const writes: unknown[] = [];
  const res = {
    statusCode: init?.statusCode ?? 200,
    writableEnded: false,
    getHeader: (name: string) => headers.get(name.toLowerCase()),
    write(chunk: unknown) {
      writes.push(chunk);
      return true;
    },
    end(chunk?: unknown) {
      if (chunk !== undefined && typeof chunk !== "function") writes.push(chunk);
      this.writableEnded = true;
      return this;
    },
  };
  return {
    req: { headers: init?.upgrade ? { upgrade: init.upgrade } : {} } as IncomingMessage,
    res: res as unknown as ServerResponse,
    writes,
  };
}

describe("http response metrics", () => {
  it("gates fast routine routes and records duration and bytes as one event", () => {
    const gated = httpRequestEvent({
      method: "GET",
      pathPattern: "/health",
      statusCode: 200,
      durationMs: 1,
      responseBytes: 12,
    });
    expect(gated).toBeUndefined();
    expect(shouldRecordHttpRequestMetric("/health", 200, 1)).toBe(false);

    const recorded = httpRequestEvent({
      method: "GET",
      pathPattern: "/sessions/:sessionId/trace",
      statusCode: 200,
      durationMs: 4,
      responseBytes: 18,
    });
    expect(recorded).toEqual({
      fields: { duration_ms: 4, response_bytes: 18 },
      tags: {
        method: "GET",
        path_pattern: "/sessions/:sessionId/trace",
        status_code: "200",
        response_body: "whole",
      },
    });
  });

  it("marks a body sent in several chunks as streamed and times its first byte as the wait", () => {
    const clock = { now: 1_000 };
    const streamed = fakeResponse();
    const speech = observeHttpResponse(streamed.req, streamed.res, 1_000, () => clock.now);
    clock.now = 1_250;
    streamed.res.write(Buffer.alloc(4_800));
    clock.now = 21_000;
    streamed.res.write(Buffer.alloc(4_800));
    streamed.res.end();
    expect(speech.firstByteMs()).toBe(250);
    expect(speech.streamed()).toBe(true);
    const event = httpRequestEvent({
      method: "POST",
      pathPattern: "/speech",
      statusCode: 200,
      durationMs: 20_000,
      responseBytes: speech.bytes(),
      firstByteMs: speech.firstByteMs(),
      streamed: speech.streamed(),
    });
    expect(event?.fields.first_byte_ms).toBe(250);
    expect(event?.tags.response_body).toBe("streamed");

    // One chunk is a whole body; no body has no first byte.
    const whole = fakeResponse();
    const json = observeHttpResponse(whole.req, whole.res, 0, () => 5);
    whole.res.end('{"ok":true}');
    expect(json.streamed()).toBe(false);
    const empty = fakeResponse({ statusCode: 204 });
    const none = observeHttpResponse(empty.req, empty.res, 0, () => 5);
    empty.res.end();
    expect(none.firstByteMs()).toBeUndefined();
  });

  it("counts every request per route, routine and failed ones included, summed per window", () => {
    const written: TelemetryEventRecord[] = [];
    const metrics = new ServerTelemetry({ write: (_origin, batch) => written.push(...batch) });
    for (const statusCode of [200, 200, 500]) {
      const count = httpRequestCountEvent({ method: "GET", pathPattern: "/health", statusCode });
      metrics.record("server.http_requests", count.fields, count.tags);
    }
    metrics.flush();
    expect(written.map((record) => [record.tags, record.fields])).toEqual([
      [
        { method: "GET", path_pattern: "/health" },
        { requests: 3, errors: 1 },
      ],
    ]);
  });

  it("omits bytes when the count would be garbage, and still records duration", () => {
    const event = httpRequestEvent({
      method: "GET",
      pathPattern: "/sessions/:id",
      statusCode: 101,
      durationMs: 3,
      responseBytes: undefined,
    });
    expect(event?.fields).toEqual({ duration_ms: 3 });
  });

  it("counts bytes actually written, not Content-Length", () => {
    const { req, res } = fakeResponse({ headers: { "content-length": "9999" } });
    const read = observeHttpResponse(req, res, Date.now());
    res.write(Buffer.from("ab"));
    res.end("cd");
    expect(read.bytes()).toBe(4);
  });

  it("does not count a WebSocket upgrade", () => {
    const upgrade = fakeResponse({ upgrade: "websocket" });
    const upgradeBytes = observeHttpResponse(upgrade.req, upgrade.res, Date.now());
    upgrade.res.end("not-http");
    expect(upgradeBytes.bytes()).toBeUndefined();

    const switching = fakeResponse({ statusCode: 101 });
    const switchingBytes = observeHttpResponse(switching.req, switching.res, Date.now());
    switching.res.end();
    expect(switchingBytes.bytes()).toBeUndefined();
  });

  it("drops the sample when a chunk size cannot be measured", () => {
    const { req, res } = fakeResponse();
    const read = observeHttpResponse(req, res, Date.now());
    res.write({ not: "bytes" });
    res.end();
    expect(read.bytes()).toBeUndefined();
  });
});
