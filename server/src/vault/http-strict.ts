import type { Duplex } from "node:stream";
import { isPrintableAscii, isSafeRequestPath } from "./routes.js";

const MAX_HEADER_BYTES = 64 * 1024;
const MAX_BODY_BYTES = 64 * 1024 * 1024;
const TOKEN = /^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$/;

export class StrictHttpError extends Error {
  constructor(
    readonly status: number,
    message: string,
  ) {
    super(message);
    this.name = "StrictHttpError";
  }
}

export interface HttpHeader {
  name: string;
  value: string;
}

export interface ParsedRequestHead {
  method: string;
  target: string;
  version: string;
  headers: HttpHeader[];
  host: string;
  body: "none" | "length" | "chunked";
  contentLength: number;
  connection: Set<string>;
  upgrade?: string;
}

export interface ParsedResponseHead {
  version: string;
  status: number;
  reason: string;
  headers: HttpHeader[];
  body: "none" | "length" | "chunked" | "close";
  contentLength: number;
  connection: Set<string>;
  upgrade?: string;
}

function rejectBareNewlines(text: string): void {
  for (let index = 0; index < text.length; index += 1) {
    const code = text.charCodeAt(index);
    if (code === 0) throw new StrictHttpError(400, "NUL in HTTP message");
    if (code === 10 && text.charCodeAt(index - 1) !== 13) {
      throw new StrictHttpError(400, "Bare LF in HTTP message");
    }
    if (code === 13 && text.charCodeAt(index + 1) !== 10) {
      throw new StrictHttpError(400, "Bare CR in HTTP message");
    }
  }
}

function validateHeaderValue(value: string): void {
  for (let index = 0; index < value.length; index += 1) {
    const code = value.charCodeAt(index);
    if ((code < 0x20 && code !== 0x09) || code === 0x7f) {
      throw new StrictHttpError(400, "Control character in HTTP header value");
    }
  }
}

export function parseHeaderLines(lines: readonly string[]): HttpHeader[] {
  const headers: HttpHeader[] = [];
  for (const line of lines) {
    if (line.length === 0) continue;
    if (line.startsWith(" ") || line.startsWith("\t")) {
      throw new StrictHttpError(400, "Folded HTTP header refused");
    }
    const colon = line.indexOf(":");
    if (colon <= 0) throw new StrictHttpError(400, "Malformed HTTP header");
    const name = line.slice(0, colon);
    if (!TOKEN.test(name)) throw new StrictHttpError(400, "Invalid HTTP header name");
    let value = line.slice(colon + 1);
    value = value.replace(/^[ \t]+|[ \t]+$/g, "");
    validateHeaderValue(value);
    headers.push({ name, value });
  }
  return headers;
}

function splitHead(text: string): string[] {
  rejectBareNewlines(text);
  const lines = text.split("\r\n");
  if (lines[lines.length - 1] === "") lines.pop();
  return lines;
}

export function parseConnectHead(text: string): {
  target: string;
  host: string;
  port: number;
  headers: HttpHeader[];
} {
  const lines = splitHead(text);
  const requestLine = lines[0];
  if (!requestLine) throw new StrictHttpError(400, "Empty HTTP request");
  const parts = requestLine.split(" ");
  const [method, target, version] = parts;
  if (parts.length !== 3 || method !== "CONNECT" || !target || !version?.startsWith("HTTP/1.")) {
    throw new StrictHttpError(405, "Only HTTP CONNECT is accepted on the proxy");
  }
  if (version !== "HTTP/1.1") {
    throw new StrictHttpError(400, "Only HTTP/1.1 requests are accepted");
  }
  const headers = parseHeaderLines(lines.slice(1));
  const hosts = headers.filter((header) => header.name.toLowerCase() === "host");
  const onlyHost = hosts.length === 1 ? hosts[0] : undefined;
  if (!onlyHost) throw new StrictHttpError(400, "CONNECT needs exactly one Host header");
  if (!/^[^/@\s]+$/.test(target)) throw new StrictHttpError(400, "Invalid CONNECT target");
  const match = /^([^:]+):(\d{1,5})$/.exec(target);
  if (!match?.[1] || !match[2]) throw new StrictHttpError(400, "CONNECT target must be host:port");
  const host = match[1].toLowerCase();
  const port = Number(match[2]);
  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    throw new StrictHttpError(400, "Invalid CONNECT port");
  }
  const hostHeader = onlyHost.value.toLowerCase();
  const normalizedHostHeader = /:\d+$/.test(hostHeader) ? hostHeader : `${hostHeader}:${port}`;
  if (normalizedHostHeader !== `${host}:${port}`) {
    throw new StrictHttpError(403, "Host header does not match the CONNECT target");
  }
  return { target, host, port, headers };
}

function parseFraming(headers: HttpHeader[]): {
  body: "none" | "length" | "chunked" | "close";
  contentLength: number;
  connection: Set<string>;
  upgrade?: string;
} {
  const contentLengths = headers.filter((header) => header.name.toLowerCase() === "content-length");
  const transferEncodings = headers.filter(
    (header) => header.name.toLowerCase() === "transfer-encoding",
  );
  if (contentLengths.length > 1) throw new StrictHttpError(400, "Duplicate Content-Length refused");
  if (transferEncodings.length > 1)
    throw new StrictHttpError(400, "Duplicate Transfer-Encoding refused");
  if (contentLengths.length > 0 && transferEncodings.length > 0) {
    throw new StrictHttpError(400, "Ambiguous Content-Length and Transfer-Encoding refused");
  }
  let body: "none" | "length" | "chunked" | "close" = "none";
  let contentLength = 0;
  if (contentLengths.length === 1 && contentLengths[0]) {
    const raw = contentLengths[0].value;
    if (!/^\d{1,15}$/.test(raw)) throw new StrictHttpError(400, "Invalid Content-Length");
    contentLength = Number(raw);
    if (!Number.isSafeInteger(contentLength) || contentLength > MAX_BODY_BYTES) {
      throw new StrictHttpError(413, "Request/response body is too large");
    }
    body = "length";
  } else if (transferEncodings.length === 1 && transferEncodings[0]) {
    const raw = transferEncodings[0].value.trim().toLowerCase();
    if (raw !== "chunked") {
      throw new StrictHttpError(400, "Unsupported Transfer-Encoding");
    }
    body = "chunked";
  }
  const connection = new Set<string>();
  let upgrade: string | undefined;
  for (const header of headers) {
    const name = header.name.toLowerCase();
    if (name === "connection") {
      for (const token of header.value.split(",")) {
        const trimmed = token.trim().toLowerCase();
        if (trimmed) connection.add(trimmed);
      }
    } else if (name === "upgrade") {
      upgrade = header.value.trim();
    }
  }
  if (body === "none" && upgrade && connection.has("upgrade")) {
    body = "none";
  }
  return { body, contentLength, connection, ...(upgrade ? { upgrade } : {}) };
}

export function parseRequestHead(text: string): ParsedRequestHead {
  const lines = splitHead(text);
  const requestLine = lines[0];
  if (!requestLine) throw new StrictHttpError(400, "Empty HTTP request");
  const parts = requestLine.split(" ");
  if (parts.length !== 3) throw new StrictHttpError(400, "Malformed HTTP request line");
  const [method, target, version] = parts as [string, string, string];
  if (!/^[A-Z]{2,16}$/.test(method)) throw new StrictHttpError(400, "Invalid HTTP method");
  if (!target.startsWith("/") || !isPrintableAscii(target) || /[#\\]/.test(target)) {
    throw new StrictHttpError(400, "Invalid request target");
  }
  const queryIndex = target.indexOf("?");
  const pathPart = queryIndex >= 0 ? target.slice(0, queryIndex) : target;
  if (!isSafeRequestPath(pathPart)) {
    throw new StrictHttpError(400, "Invalid request path");
  }
  if (version !== "HTTP/1.1") throw new StrictHttpError(400, "Only HTTP/1.1 requests are accepted");
  const headers = parseHeaderLines(lines.slice(1));
  const hosts = headers.filter((header) => header.name.toLowerCase() === "host");
  const onlyHost = hosts.length === 1 ? hosts[0] : undefined;
  if (!onlyHost) throw new StrictHttpError(400, "Request needs exactly one Host header");
  const host = onlyHost.value.trim();
  if (!host || /[/@\s]/.test(host)) throw new StrictHttpError(400, "Invalid Host header");
  const framing = parseFraming(headers);
  return {
    method,
    target,
    version,
    headers,
    host,
    body: framing.body === "close" ? "length" : framing.body,
    contentLength: framing.contentLength,
    connection: framing.connection,
    ...(framing.upgrade ? { upgrade: framing.upgrade } : {}),
  };
}

export function parseResponseHead(text: string, requestMethod: string): ParsedResponseHead {
  try {
    return parseResponseHeadInner(text, requestMethod);
  } catch (error) {
    if (error instanceof StrictHttpError && error.status < 500) {
      throw new StrictHttpError(502, error.message);
    }
    throw error;
  }
}

function parseResponseHeadInner(text: string, requestMethod: string): ParsedResponseHead {
  const lines = splitHead(text);
  const statusLine = lines[0];
  if (!statusLine) throw new StrictHttpError(502, "Empty upstream response");
  const match = /^(HTTP\/1\.[01]) (\d{3})(?: (.*))?$/.exec(statusLine);
  if (!match?.[1] || !match[2]) throw new StrictHttpError(502, "Malformed upstream status line");
  const headers = parseHeaderLines(lines.slice(1));
  const status = Number(match[2]);
  const framing = parseFraming(headers);
  let body: ParsedResponseHead["body"] = framing.body;
  if (
    requestMethod === "HEAD" ||
    status === 204 ||
    status === 304 ||
    (status >= 100 && status < 200 && status !== 101)
  ) {
    body = "none";
  } else if (status === 101) {
    body = "none";
  } else if (body === "none") {
    body =
      framing.contentLength === 0 && headers.some((h) => h.name.toLowerCase() === "content-length")
        ? "length"
        : "close";
  }
  return {
    version: match[1],
    status,
    reason: match[3] ?? "",
    headers,
    body,
    contentLength: framing.contentLength,
    connection: framing.connection,
    ...(framing.upgrade ? { upgrade: framing.upgrade } : {}),
  };
}

export function serializeHeaders(firstLine: string, headers: readonly HttpHeader[]): Buffer {
  const lines = [firstLine];
  for (const header of headers) lines.push(`${header.name}: ${header.value}`);
  return Buffer.from(`${lines.join("\r\n")}\r\n\r\n`, "latin1");
}

/** Buffered reader over a Duplex socket with exact waits and a detach path for raw piping. */
/** Bytes held beyond what the reader asked for, after which the socket is no longer read. */
const READ_AHEAD_BYTES = 64 * 1024;

export class BufferedConnection {
  private buffer = Buffer.alloc(0);
  /** Set while reading stopped because the reader is behind (backpressure to the peer). */
  private paused = false;
  private ended = false;
  private error: Error | undefined;
  private waiter: (() => void) | undefined;
  private readonly onData: (chunk: Buffer | string) => void;
  private readonly onEnd: () => void;
  private readonly onError: (error: Error) => void;

  constructor(private readonly socket: Duplex) {
    this.onData = (chunk) => {
      this.buffer = Buffer.concat([
        this.buffer,
        typeof chunk === "string" ? Buffer.from(chunk, "latin1") : chunk,
      ]);
      if (this.buffer.length >= READ_AHEAD_BYTES && !this.paused) {
        this.paused = true;
        socket.pause();
      }
      this.wake();
    };
    this.onEnd = () => {
      this.ended = true;
      this.wake();
    };
    this.onError = (error) => {
      this.error = error;
      this.wake();
    };
    socket.on("data", this.onData);
    socket.once("end", this.onEnd);
    socket.once("close", this.onEnd);
    socket.once("error", this.onError);
  }

  private wake(): void {
    const waiter = this.waiter;
    this.waiter = undefined;
    waiter?.();
  }

  private async waitMore(): Promise<void> {
    if (this.error) throw this.error;
    if (this.ended) throw new StrictHttpError(400, "Connection closed mid-message");
    this.resumeReading();
    await new Promise<void>((resolve) => {
      this.waiter = resolve;
    });
    if (this.error) throw this.error;
    if (this.ended && this.buffer.length === 0)
      throw new StrictHttpError(400, "Connection closed mid-message");
  }

  private resumeReading(): void {
    if (!this.paused) return;
    this.paused = false;
    this.socket.resume();
  }

  get bufferedBytes(): number {
    return this.buffer.length;
  }

  get isEnded(): boolean {
    return this.ended;
  }

  async readHead(): Promise<string> {
    for (;;) {
      const index = this.buffer.indexOf("\r\n\r\n");
      if (index >= 0) {
        if (index + 4 > MAX_HEADER_BYTES) throw new StrictHttpError(431, "HTTP headers too large");
        const head = this.buffer.subarray(0, index).toString("latin1");
        this.buffer = this.buffer.subarray(index + 4);
        return head;
      }
      if (this.buffer.length > MAX_HEADER_BYTES)
        throw new StrictHttpError(431, "HTTP headers too large");
      await this.waitMore();
    }
  }

  async readExact(length: number): Promise<Buffer> {
    while (this.buffer.length < length) await this.waitMore();
    const result = this.buffer.subarray(0, length);
    this.buffer = this.buffer.subarray(length);
    return result;
  }

  async readLine(maxBytes = 8192): Promise<string> {
    for (;;) {
      const index = this.buffer.indexOf("\r\n");
      if (index >= 0) {
        if (index > maxBytes) throw new StrictHttpError(400, "HTTP line too long");
        const line = this.buffer.subarray(0, index).toString("latin1");
        this.buffer = this.buffer.subarray(index + 2);
        return line;
      }
      if (this.buffer.length > maxBytes) throw new StrictHttpError(400, "HTTP line too long");
      await this.waitMore();
    }
  }

  async readBody(parsed: {
    body: "none" | "length" | "chunked" | "close";
    contentLength: number;
  }): Promise<Buffer> {
    if (parsed.body === "none") return Buffer.alloc(0);
    if (parsed.body === "length") {
      return this.readExact(parsed.contentLength);
    }
    if (parsed.body === "chunked") {
      const pieces: Buffer[] = [];
      let total = 0;
      for (;;) {
        const sizeLine = await this.readLine();
        if (!/^[0-9a-fA-F]{1,8}$/.test(sizeLine)) {
          throw new StrictHttpError(400, "Invalid chunk size");
        }
        const size = Number.parseInt(sizeLine, 16);
        total += size;
        if (total > MAX_BODY_BYTES) throw new StrictHttpError(413, "Chunked body is too large");
        pieces.push(Buffer.from(`${sizeLine}\r\n`, "latin1"));
        if (size === 0) {
          // Trailers until the empty line.
          for (;;) {
            const trailer = await this.readLine();
            pieces.push(Buffer.from(`${trailer}\r\n`, "latin1"));
            if (trailer === "") break;
            const colon = trailer.indexOf(":");
            if (trailer.startsWith(" ") || trailer.startsWith("\t") || colon <= 0) {
              throw new StrictHttpError(400, "Invalid chunk trailer");
            }
            const trailerName = trailer.slice(0, colon).toLowerCase();
            if (
              !TOKEN.test(trailer.slice(0, colon)) ||
              trailerName === "content-length" ||
              trailerName === "transfer-encoding" ||
              trailerName === "host"
            ) {
              throw new StrictHttpError(400, "Forbidden chunk trailer");
            }
            validateHeaderValue(trailer.slice(colon + 1));
          }
          break;
        }
        const data = await this.readExact(size);
        pieces.push(data);
        const ending = await this.readExact(2);
        if (ending.toString("latin1") !== "\r\n") {
          throw new StrictHttpError(400, "Invalid chunk terminator");
        }
        pieces.push(ending);
      }
      return Buffer.concat(pieces);
    }
    // close-delimited: read until the peer closes, bounded by MAX_BODY_BYTES.
    const pieces: Buffer[] = [];
    let total = 0;
    while (!this.ended) {
      if (this.buffer.length > 0) {
        total += this.buffer.length;
        if (total > MAX_BODY_BYTES) throw new StrictHttpError(413, "Body is too large");
        pieces.push(this.buffer);
        this.buffer = Buffer.alloc(0);
        continue;
      }
      await this.waitMore();
    }
    if (this.buffer.length > 0) {
      total += this.buffer.length;
      if (total > MAX_BODY_BYTES) throw new StrictHttpError(413, "Body is too large");
      pieces.push(this.buffer);
    }
    this.buffer = Buffer.alloc(0);
    return Buffer.concat(pieces);
  }

  /** Take remaining bytes and stop consuming the socket so it can be piped raw. */
  detach(): Buffer {
    this.socket.off("data", this.onData);
    this.socket.off("end", this.onEnd);
    this.socket.off("close", this.onEnd);
    this.socket.off("error", this.onError);
    this.resumeReading();
    const rest = this.buffer;
    this.buffer = Buffer.alloc(0);
    return rest;
  }

  async readChunkUntilEnd(onChunk: (chunk: Buffer) => void): Promise<void> {
    while (!this.ended) {
      if (this.buffer.length > 0) {
        const chunk = this.buffer;
        this.buffer = Buffer.alloc(0);
        onChunk(chunk);
        continue;
      }
      await this.waitMore();
    }
    if (this.buffer.length > 0) {
      const chunk = this.buffer;
      this.buffer = Buffer.alloc(0);
      onChunk(chunk);
    }
  }
}

export async function readRequestFrom(
  connection: BufferedConnection,
): Promise<{ head: ParsedRequestHead; body: Buffer }> {
  const head = parseRequestHead(await connection.readHead());
  const body = await connection.readBody(head);
  return { head, body };
}
