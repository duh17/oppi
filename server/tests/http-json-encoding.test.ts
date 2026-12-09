import { createServer, request, type IncomingHttpHeaders, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { brotliDecompressSync, gunzipSync } from "node:zlib";

import { afterAll, beforeAll, describe, expect, it } from "vitest";

import { createRouteHelpers } from "../src/routes/http.js";

const bodies: Record<string, unknown> = {
  "/small": { ok: true },
  // Over 1 KiB.
  "/large": { rows: Array.from({ length: 40 }, (_, i) => ({ id: i, name: `session ${i}` })) },
  // A page of over 100 KB.
  "/huge": {
    rows: Array.from({ length: 4000 }, (_, i) => ({ id: i, text: `tool output line ${i}` })),
  },
  // 600 two-byte characters: under 1024 characters, over 1024 UTF-8 bytes.
  "/multibyte": { text: "é".repeat(600) },
};

let server: Server;
let port: number;

beforeAll(async () => {
  const helpers = createRouteHelpers();
  server = createServer((req, res) => {
    helpers.json(res, bodies[req.url ?? ""], 200, { "Cache-Control": "no-store" });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  port = (server.address() as AddressInfo).port;
});

afterAll(async () => {
  await new Promise<void>((resolve) => server.close(() => resolve()));
});

function get(
  path: string,
  acceptEncoding?: string,
  method = "GET",
): Promise<{ headers: IncomingHttpHeaders; raw: Buffer }> {
  return new Promise((resolve, reject) => {
    const req = request(
      {
        host: "127.0.0.1",
        port,
        path,
        method,
        headers: acceptEncoding === undefined ? {} : { "accept-encoding": acceptEncoding },
      },
      (res) => {
        const chunks: Buffer[] = [];
        res.on("data", (chunk: Buffer) => chunks.push(chunk));
        res.on("end", () => resolve({ headers: res.headers, raw: Buffer.concat(chunks) }));
        res.on("error", reject);
      },
    );
    req.on("error", reject);
    req.end();
  });
}

function decoded({ headers, raw }: { headers: IncomingHttpHeaders; raw: Buffer }): unknown {
  const encoding = headers["content-encoding"];
  const bytes =
    encoding === "br" ? brotliDecompressSync(raw) : encoding === "gzip" ? gunzipSync(raw) : raw;
  return JSON.parse(bytes.toString("utf8"));
}

function expectExactLength(headers: IncomingHttpHeaders, raw: Buffer): void {
  expect(headers["transfer-encoding"]).toBeUndefined();
  expect(headers["content-length"]).toBe(String(raw.length));
}

describe("json response encoding", () => {
  it.each(["/large", "/huge"])("sends %s as Brotli to an Apple client", async (path) => {
    const response = await get(path, "gzip, deflate, br");
    expect(response.headers["content-encoding"]).toBe("br");
    expect(response.headers.vary).toBe("Accept-Encoding");
    expect(response.headers["cache-control"]).toBe("no-store");
    expectExactLength(response.headers, response.raw);
    expect(response.raw.length).toBeLessThan(JSON.stringify(bodies[path]).length / 2);
    expect(decoded(response)).toEqual(bodies[path]);
  });

  it("sends gzip when Brotli is refused or not offered", async () => {
    for (const acceptEncoding of ["gzip", "br;q=0, gzip"]) {
      const response = await get("/huge", acceptEncoding);
      expect(response.headers["content-encoding"]).toBe("gzip");
      expectExactLength(response.headers, response.raw);
      expect(decoded(response)).toEqual(bodies["/huge"]);
    }
  });

  it.each([undefined, "br;q=0, gzip;q=0", "identity"])(
    "sends plain JSON for Accept-Encoding %s",
    async (acceptEncoding) => {
      const response = await get("/large", acceptEncoding);
      expect(response.headers["content-encoding"]).toBeUndefined();
      expect(response.headers.vary).toBe("Accept-Encoding");
      expectExactLength(response.headers, response.raw);
      expect(response.raw.toString("utf8")).toBe(JSON.stringify(bodies["/large"]));
    },
  );

  it("sends a body under 1 KiB plain", async () => {
    const response = await get("/small", "gzip, deflate, br");
    expect(response.headers["content-encoding"]).toBeUndefined();
    expectExactLength(response.headers, response.raw);
    expect(response.raw.toString("utf8")).toBe('{"ok":true}');
  });

  it("honours relative q between Brotli and gzip", async () => {
    const cases: [string, string][] = [
      ["gzip;q=1, br;q=0.1", "gzip"],
      ["br;q=0.5, gzip;q=0.5", "br"],
      ["gzip, br;q=0.9", "gzip"],
    ];
    for (const [acceptEncoding, coding] of cases) {
      const response = await get("/large", acceptEncoding);
      expect(response.headers["content-encoding"]).toBe(coding);
      expect(decoded(response)).toEqual(bodies["/large"]);
    }
  });

  it("refuses only the coding whose q is malformed or out of range", async () => {
    const cases: [string, string][] = [
      ["br;q=0.5, gzip;q=abc", "br"],
      ["br;q=2, gzip;q=0.1", "gzip"],
    ];
    for (const [acceptEncoding, coding] of cases) {
      const response = await get("/large", acceptEncoding);
      expect(response.headers["content-encoding"]).toBe(coding);
      expect(decoded(response)).toEqual(bodies["/large"]);
    }
  });

  it("answers HEAD with the plain body's headers and no body", async () => {
    const response = await get("/huge", "gzip, deflate, br", "HEAD");
    expect(response.headers["content-encoding"]).toBeUndefined();
    expect(response.headers["content-length"]).toBe(String(JSON.stringify(bodies["/huge"]).length));
    expect(response.raw.length).toBe(0);
  });

  it("measures the threshold in encoded bytes, not characters", async () => {
    const response = await get("/multibyte", "br");
    expect(response.headers["content-encoding"]).toBe("br");
    expect(decoded(response)).toEqual(bodies["/multibyte"]);
  });
});
