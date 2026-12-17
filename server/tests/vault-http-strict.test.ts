import { PassThrough } from "node:stream";
import { describe, expect, it } from "vitest";
import {
  BufferedConnection,
  parseConnectHead,
  parseRequestHead,
  parseResponseHead,
  readRequestFrom,
  StrictHttpError,
} from "../src/vault/http-strict.js";

function errorStatus(fn: () => unknown): number {
  try {
    fn();
  } catch (error) {
    expect(error).toBeInstanceOf(StrictHttpError);
    return (error as StrictHttpError).status;
  }
  throw new Error("expected a StrictHttpError");
}

describe("strict HTTP parser", () => {
  it("parses CONNECT and requires Host to equal the target", () => {
    const head = parseConnectHead(
      "CONNECT api.example.com:443 HTTP/1.1\r\nHost: api.example.com:443",
    );
    expect(head.host).toBe("api.example.com");
    expect(head.port).toBe(443);
    expect(
      parseConnectHead("CONNECT api.example.com:443 HTTP/1.1\r\nHost: api.example.com").host,
    ).toBe("api.example.com");
    expect(
      errorStatus(() =>
        parseConnectHead("CONNECT api.example.com:443 HTTP/1.1\r\nHost: evil.example.com"),
      ),
    ).toBe(403);
    expect(
      errorStatus(() =>
        parseConnectHead("CONNECT api.example.com:443 HTTP/1.1\r\nHost: api.example.com:8443"),
      ),
    ).toBe(403);
    expect(
      errorStatus(() =>
        parseConnectHead(
          "CONNECT api.example.com:443 HTTP/1.1\r\nHost: api.example.com:443\r\nHost: api.example.com:443",
        ),
      ),
    ).toBe(400);
    expect(
      errorStatus(() =>
        parseConnectHead("CONNECT api.example.com:443 HTTP/1.0\r\nHost: api.example.com:443"),
      ),
    ).toBe(400);
    expect(errorStatus(() => parseConnectHead("GET / HTTP/1.1\r\nHost: api.example.com:443"))).toBe(
      405,
    );
  });

  it("refuses smuggling-shaped requests", () => {
    const base = "POST /v1/messages HTTP/1.1\r\nHost: api.example.com\r\n";
    expect(
      errorStatus(() =>
        parseRequestHead(`${base}Content-Length: 5\r\nTransfer-Encoding: chunked\r\n`),
      ),
    ).toBe(400);
    expect(
      errorStatus(() => parseRequestHead(`${base}Content-Length: 5\r\nContent-Length: 5\r\n`)),
    ).toBe(400);
    expect(
      errorStatus(() =>
        parseRequestHead(`${base}Transfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n`),
      ),
    ).toBe(400);
    expect(errorStatus(() => parseRequestHead(`${base}Transfer-Encoding: identity\r\n`))).toBe(400);
    expect(
      errorStatus(() => parseRequestHead(`${base}Content-Length: 5\r\nX-A: b\r\n folded\r\n`)),
    ).toBe(400);
    expect(errorStatus(() => parseRequestHead(`${base}X-A: b\nContent-Length: 0\r\n`))).toBe(400);
    expect(errorStatus(() => parseRequestHead(`${base}Host: other.example.com\r\n`))).toBe(400);
    expect(errorStatus(() => parseRequestHead(`${base}X-A: b\0c\r\n`))).toBe(400);
    expect(errorStatus(() => parseRequestHead("GET / HTTP/1.0\r\nHost: api.example.com\r\n"))).toBe(
      400,
    );
    expect(
      errorStatus(() => parseRequestHead("GET http://evil/ HTTP/1.1\r\nHost: api.example.com\r\n")),
    ).toBe(400);
    expect(errorStatus(() => parseRequestHead(`${base}Content-Length: 999999999\r\n`))).toBe(413);
    // Heads are read as latin1: a C1 control (CSI) or any non-ASCII byte in the target is refused.
    for (const target of ["/v1/\u009b2J", "/v1/a\u0085b", "/v1/caf\u00e9", "/v1?q=\u00a0"]) {
      expect(
        errorStatus(() => parseRequestHead(`GET ${target} HTTP/1.1\r\nHost: api.example.com\r\n`)),
        JSON.stringify(target),
      ).toBe(400);
    }
  });

  it("reads a chunked body and rejects forbidden chunk trailers", async () => {
    const stream = new PassThrough();
    stream.end(Buffer.from("4\r\nWiki\r\n5\r\npedia\r\n0\r\nX-Checksum: abc\r\n\r\n", "latin1"));
    const connection = new BufferedConnection(stream);
    const body = await connection.readBody({ body: "chunked", contentLength: 0 });
    expect(body.toString("latin1")).toBe("4\r\nWiki\r\n5\r\npedia\r\n0\r\nX-Checksum: abc\r\n\r\n");

    const evil = new PassThrough();
    evil.end(Buffer.from("0\r\nContent-Length: 10\r\n\r\n", "latin1"));
    const evilConnection = new BufferedConnection(evil);
    await expect(
      evilConnection.readBody({ body: "chunked", contentLength: 0 }),
    ).rejects.toMatchObject({ status: 400 });
  });

  it("reads request heads and bodies with exact content lengths", async () => {
    const stream = new PassThrough();
    stream.end(
      Buffer.from(
        "POST /v1/messages HTTP/1.1\r\nHost: api.example.com\r\nContent-Length: 5\r\n\r\nhello",
        "latin1",
      ),
    );
    const { head, body } = await readRequestFrom(new BufferedConnection(stream));
    expect(head.method).toBe("POST");
    expect(head.host).toBe("api.example.com");
    expect(head.body).toBe("length");
    expect(body.toString()).toBe("hello");
  });

  it("parses response framing strictly", () => {
    const chunked = parseResponseHead(
      "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
      "POST",
    );
    expect(chunked.body).toBe("chunked");
    const close = parseResponseHead("HTTP/1.1 200 OK\r\n\r\n", "POST");
    expect(close.body).toBe("close");
    const head = parseResponseHead("HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n", "HEAD");
    expect(head.body).toBe("none");
    const noContent = parseResponseHead("HTTP/1.1 204 No Content\r\n\r\n", "POST");
    expect(noContent.body).toBe("none");
    expect(
      errorStatus(() =>
        parseResponseHead(
          "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n",
          "POST",
        ),
      ),
    ).toBe(502);
    expect(
      errorStatus(() =>
        parseResponseHead(
          "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\n",
          "POST",
        ),
      ),
    ).toBe(502);
  });

  it("rejects control characters inside chunked trailer values", async () => {
    const stream = new PassThrough();
    stream.end(
      Buffer.from(
        "POST /v1/messages HTTP/1.1\r\nHost: api.example.com\r\nTransfer-Encoding: chunked\r\n\r\n0\r\nX-Trailer: bad\u007fvalue\r\n\r\n",
        "latin1",
      ),
    );
    await expect(readRequestFrom(new BufferedConnection(stream))).rejects.toMatchObject({
      status: 400,
    });
  });
});
