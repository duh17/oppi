import { gunzipSync } from "node:zlib";

import { describe, expect, it } from "vitest";

import { createRouteHelpers } from "../src/routes/http.js";
import { makeRequest, makeResponse } from "./harness/route-test-helpers.js";

function send(data: unknown, acceptEncoding?: string) {
  const req = makeRequest();
  if (acceptEncoding) req.headers["accept-encoding"] = acceptEncoding;
  const res = makeResponse();
  let raw: Buffer | string = "";
  res.end = (payload?: Buffer | string) => {
    raw = payload ?? "";
  };
  createRouteHelpers().compressedJson(req, res as never, data);
  const bytes = Buffer.isBuffer(raw) ? raw : Buffer.from(raw);
  const decoded = res.headers["Content-Encoding"] === "gzip" ? gunzipSync(bytes) : bytes;
  return { headers: res.headers, body: JSON.parse(decoded.toString("utf8")) as unknown };
}

describe("compressedJson", () => {
  const large = { text: "x".repeat(2048) };

  it("gzips a large body for a gzip client and varies on Accept-Encoding", () => {
    const { headers, body } = send(large, "gzip, deflate");
    expect(headers["Content-Encoding"]).toBe("gzip");
    expect(headers.Vary).toBe("Accept-Encoding");
    expect(body).toEqual(large);
  });

  it("sends the same large body plain to a client without gzip and still varies", () => {
    const { headers, body } = send(large);
    expect(headers["Content-Encoding"]).toBeUndefined();
    expect(headers.Vary).toBe("Accept-Encoding");
    expect(body).toEqual(large);
  });

  it("small body is plain and still carries Vary", () => {
    const { headers, body } = send({ ok: true }, "gzip");
    expect(headers["Content-Encoding"]).toBeUndefined();
    expect(headers.Vary).toBe("Accept-Encoding");
    expect(body).toEqual({ ok: true });
  });

  it("measures the threshold in encoded bytes, not characters", () => {
    // 600 two-byte characters: under 1024 characters, over 1024 UTF-8 bytes.
    const multibyte = { text: "é".repeat(600) };
    const { headers, body } = send(multibyte, "gzip");
    expect(headers["Content-Encoding"]).toBe("gzip");
    expect(body).toEqual(multibyte);
  });
});
