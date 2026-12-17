import { promises as dns } from "node:dns";
import { chmodSync, existsSync, rmSync } from "node:fs";
import { createServer, isIP, type Server, type Socket } from "node:net";
import { createSecureContext, TLSSocket, connect as tlsConnect } from "node:tls";
import type { VaultCertificateAuthority } from "./ca.js";
import { VaultError } from "./errors.js";
import {
  BufferedConnection,
  parseConnectHead,
  parseRequestHead,
  parseResponseHead,
  serializeHeaders,
  StrictHttpError,
  type HttpHeader,
} from "./http-strict.js";
import type { VaultPaths } from "./paths.js";
import { peerUidOfSocket } from "./peer-credentials.js";
import {
  credentialHeaderValue,
  isSafeRequestPath,
  routeMatches,
  validateRouteOrigin,
  type RefusedRequest,
} from "./routes.js";
import { SecretScrubber } from "./secret-scrubber.js";
import type { VaultStore } from "./store.js";
import type { VaultRoute, VaultWaitingRoute } from "./types.js";

const CONNECT_PREAMBLE_MAX_MS = 10_000;
const TLS_HANDSHAKE_MAX_MS = 15_000;
// eslint-disable-next-line no-control-regex
const HEADER_CONTROL_CHARS = /[\u0000-\u001f\u007f]/;

export interface VaultProxyOptions {
  paths: VaultPaths;
  store: VaultStore;
  ca: VaultCertificateAuthority;
  ownerUid: number;
  testMode?: boolean;
  routes: () => VaultRoute[];
  /** Records a refused request; answers it with its approval command when it can be approved. */
  onWaitingRoute: (request: RefusedRequest) => VaultWaitingRoute | undefined;
  /** Test-only: route a listed host to a local upstream server and skip DNS/private refusal. */
  testUpstreamOverrides?: Record<string, { host: string; port: number }>;
  /** Test-only: override only the upstream TCP port while still performing real DNS + allowPrivate checks. */
  testUpstreamPortOverrides?: Record<string, number>;
  testInsecureUpstream?: boolean;
}

function hostnameOfAuthority(authority: string): { host: string; port: number } | undefined {
  const trimmed = authority.trim().toLowerCase();
  const bracketed = /^\[([^\]]+)\](?::(\d+))?$/.exec(trimmed);
  if (bracketed?.[1]) {
    return { host: bracketed[1], port: bracketed[2] ? Number(bracketed[2]) : 443 };
  }
  const match = /^([^:]+)(?::(\d+))?$/.exec(trimmed);
  if (!match?.[1]) return undefined;
  const port = match[2] ? Number(match[2]) : 443;
  if (!Number.isInteger(port) || port < 1 || port > 65535) return undefined;
  return { host: match[1].toLowerCase(), port };
}

function isPrivateIPv4Bytes(a: number, b: number, c: number, d: number): boolean {
  if (
    !Number.isInteger(a) ||
    !Number.isInteger(b) ||
    !Number.isInteger(c) ||
    !Number.isInteger(d) ||
    a < 0 ||
    a > 255 ||
    b < 0 ||
    b > 255 ||
    c < 0 ||
    c > 255 ||
    d < 0 ||
    d > 255
  ) {
    return true;
  }
  return (
    a === 0 ||
    a === 10 ||
    a === 127 ||
    (a === 100 && b >= 64 && b <= 127) ||
    (a === 169 && b === 254) ||
    (a === 172 && b >= 16 && b <= 31) ||
    (a === 192 && b === 168) ||
    (a === 192 && b === 0) ||
    (a === 198 && (b === 18 || b === 19)) ||
    a >= 224
  );
}

function isPrivateIPv4(address: string): boolean {
  const parts = address.split(".").map(Number);
  if (parts.length !== 4) return true;
  const [a = -1, b = -1, c = -1, d = -1] = parts;
  return isPrivateIPv4Bytes(a, b, c, d);
}

function parseIPv6Bytes(raw: string): Uint8Array | undefined {
  const zoneIndex = raw.indexOf("%");
  const address = (zoneIndex >= 0 ? raw.slice(0, zoneIndex) : raw).toLowerCase();
  if (!address) return undefined;

  const halves = address.split("::");
  if (halves.length > 2) return undefined;

  const parseGroups = (part: string, allowIpv4Tail: boolean): number[] | undefined => {
    if (part === "") return [];
    const tokens = part.split(":");
    const groups: number[] = [];
    for (let index = 0; index < tokens.length; index += 1) {
      const token = tokens[index] ?? "";
      if (token.includes(".")) {
        if (!allowIpv4Tail || index !== tokens.length - 1) return undefined;
        const octets = token.split(".").map((entry) => {
          if (!/^\d{1,3}$/.test(entry)) return Number.NaN;
          return Number(entry);
        });
        const [o0, o1, o2, o3] = octets;
        if (
          octets.length !== 4 ||
          o0 === undefined ||
          o1 === undefined ||
          o2 === undefined ||
          o3 === undefined ||
          octets.some((n) => !Number.isInteger(n) || n < 0 || n > 255)
        ) {
          return undefined;
        }
        groups.push(((o0 << 8) | o1) >>> 0);
        groups.push(((o2 << 8) | o3) >>> 0);
      } else {
        if (!/^[0-9a-f]{1,4}$/.test(token)) return undefined;
        groups.push(Number.parseInt(token, 16));
      }
    }
    return groups;
  };

  let words: number[];
  if (halves.length === 1) {
    const parsed = parseGroups(halves[0] ?? "", true);
    if (!parsed || parsed.length !== 8) return undefined;
    words = parsed;
  } else {
    const left = parseGroups(halves[0] ?? "", false);
    const right = parseGroups(halves[1] ?? "", true);
    if (!left || !right) return undefined;
    const missing = 8 - (left.length + right.length);
    if (missing < 1) return undefined;
    words = [...left, ...new Array<number>(missing).fill(0), ...right];
  }

  const bytes = new Uint8Array(16);
  for (let index = 0; index < 8; index += 1) {
    const word = words[index] ?? 0;
    bytes[index * 2] = (word >>> 8) & 0xff;
    bytes[index * 2 + 1] = word & 0xff;
  }
  return bytes;
}

function isPrivateIPv6(address: string): boolean {
  const bytes = parseIPv6Bytes(address);
  if (!bytes) return true;
  const b = (index: number): number => bytes[index] ?? 0;
  const allZeroThrough = (endExclusive: number): boolean => {
    for (let i = 0; i < endExclusive; i += 1) {
      if (b(i) !== 0) return false;
    }
    return true;
  };

  // ::/128 (unspecified) and ::1/128 (loopback)
  if (allZeroThrough(15) && (b(15) === 0 || b(15) === 1)) return true;
  // ::ffff:0:0/96 (IPv4-mapped)
  if (allZeroThrough(10) && b(10) === 0xff && b(11) === 0xff) {
    return isPrivateIPv4Bytes(b(12), b(13), b(14), b(15));
  }
  // ::ffff:0:0:0/96 (IPv4-translated, RFC 2765)
  if (allZeroThrough(8) && b(8) === 0xff && b(9) === 0xff && b(10) === 0 && b(11) === 0) {
    return true;
  }
  // ::/96 (deprecated IPv4-compatible)
  if (allZeroThrough(12)) return true;
  // 64:ff9b::/96 (NAT64 well-known) and 64:ff9b:1::/48 (NAT64 local-use)
  if (b(0) === 0x00 && b(1) === 0x64 && b(2) === 0xff && b(3) === 0x9b) {
    if (
      b(4) === 0 &&
      b(5) === 0 &&
      b(6) === 0 &&
      b(7) === 0 &&
      b(8) === 0 &&
      b(9) === 0 &&
      b(10) === 0 &&
      b(11) === 0
    ) {
      return true;
    }
    if (b(4) === 0 && b(5) === 1) return true;
  }
  // 100::/64 (discard-only)
  if (
    b(0) === 0x01 &&
    b(1) === 0x00 &&
    b(2) === 0 &&
    b(3) === 0 &&
    b(4) === 0 &&
    b(5) === 0 &&
    b(6) === 0 &&
    b(7) === 0
  ) {
    return true;
  }
  // 2001::/32 (Teredo), 2001:2::/48 (benchmarking), 2001:db8::/32 (documentation)
  if (b(0) === 0x20 && b(1) === 0x01) {
    if (b(2) === 0x00 && b(3) === 0x00) return true;
    if (b(2) === 0x00 && b(3) === 0x02 && b(4) === 0x00 && b(5) === 0x00) return true;
    if (b(2) === 0x0d && b(3) === 0xb8) return true;
  }
  // 2002::/16 (6to4 embedding IPv4 in bytes 2..5)
  if (b(0) === 0x20 && b(1) === 0x02) {
    return isPrivateIPv4Bytes(b(2), b(3), b(4), b(5));
  }
  // fc00::/7 (unique local)
  if ((b(0) & 0xfe) === 0xfc) return true;
  // fe80::/10 (link-local)
  if (b(0) === 0xfe && (b(1) & 0xc0) === 0x80) return true;
  // fec0::/10 (site-local, deprecated)
  if (b(0) === 0xfe && (b(1) & 0xc0) === 0xc0) return true;
  // ff00::/8 (multicast)
  if (b(0) === 0xff) return true;
  return false;
}

export function isPrivateAddress(address: string): boolean {
  const zoneIndex = address.indexOf("%");
  const bare = zoneIndex >= 0 ? address.slice(0, zoneIndex) : address;
  const family = isIP(bare);
  if (family === 4) return isPrivateIPv4(bare);
  if (family === 6) return isPrivateIPv6(address);
  return true;
}

function writeRawHttpError(socket: Socket | TLSSocket, status: number, message: string): void {
  const text = `${message}\n`;
  const reason: Record<number, string> = {
    400: "Bad Request",
    401: "Unauthorized",
    403: "Forbidden",
    405: "Method Not Allowed",
    413: "Payload Too Large",
    431: "Request Header Fields Too Large",
    502: "Bad Gateway",
    503: "Service Unavailable",
  };
  const body = Buffer.from(text, "utf8");
  const head = `HTTP/1.1 ${status} ${reason[status] ?? "Error"}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: ${body.length}\r\nConnection: close\r\n\r\n`;
  try {
    socket.write(Buffer.concat([Buffer.from(head, "latin1"), body]));
  } catch {
    /* socket already closed */
  }
  try {
    socket.end();
  } catch {
    /* already ended */
  }
}

function routeNotApprovedMessage(waiting: VaultWaitingRoute | undefined): string {
  if (!waiting) return "Route not approved, and this request cannot be approved";
  return waiting.approvalCommand.startsWith("/usr/bin/sudo ")
    ? `Route not approved. Approve with: ${waiting.approvalCommand}`
    : `Route not approved. ${waiting.approvalCommand}`;
}

function singleConnectHeader(headers: readonly HttpHeader[], name: string): string | undefined {
  const matches = headers.filter((header) => header.name.toLowerCase() === name);
  return matches.length === 1 ? matches[0]?.value : undefined;
}

function isUpgradeRequest(head: ReturnType<typeof parseRequestHead>): boolean {
  return head.upgrade !== undefined && head.connection.has("upgrade");
}

/** A response head as relayed: every copy of the secret masked. */
function scrubbedHead(headText: string, scrubber: SecretScrubber): Buffer {
  return scrubber.scrub(Buffer.from(`${headText}\r\n\r\n`, "latin1"));
}

/**
 * The proxy asks for `accept-encoding: identity`; a body that comes back encoded anyway could
 * hide the secret from the scan, so it is refused, never relayed.
 */
function assertScannableBody(
  response: ReturnType<typeof parseResponseHead>,
  upstreamSocket: TLSSocket,
): void {
  if (response.body === "none") return;
  const encoded = response.headers.some(
    (header) =>
      header.name.toLowerCase() === "content-encoding" &&
      header.value.trim().toLowerCase() !== "identity",
  );
  if (!encoded) return;
  upstreamSocket.destroy();
  throw new StrictHttpError(
    502,
    "Upstream sent an encoded response the vault cannot scan for its credential",
  );
}

const CRLF = Buffer.from("\r\n", "latin1");

function writeChunk(client: Socket | TLSSocket, data: Buffer): void {
  if (data.length === 0) return;
  client.write(
    Buffer.concat([Buffer.from(`${data.length.toString(16)}\r\n`, "latin1"), data, CRLF]),
  );
}

/**
 * Relays a chunked body with the secret masked. The relay sizes its own chunks, since a copy
 * split across two upstream chunks waits for the second; upstream chunk extensions are dropped.
 */
async function relayChunkedBody(
  upstream: BufferedConnection,
  client: Socket | TLSSocket,
  scrubber: SecretScrubber,
): Promise<void> {
  for (;;) {
    const sizeLine = await upstream.readLine();
    // Allow optional RFC 9112 chunk extensions and OWS on upstream responses only.
    const match = /^([0-9a-fA-F]{1,8})(?:[ \t]*;[^\r\n]*)?[ \t]*$/.exec(sizeLine);
    if (!match?.[1]) {
      throw new StrictHttpError(502, "Invalid upstream chunk size");
    }
    const size = Number.parseInt(match[1], 16);
    if (size === 0) {
      writeChunk(client, scrubber.end());
      client.write(Buffer.from("0\r\n", "latin1"));
      for (;;) {
        const trailer = await upstream.readLine();
        client.write(scrubber.scrub(Buffer.from(`${trailer}\r\n`, "latin1")));
        if (trailer === "") return;
      }
    }
    const data = await upstream.readExact(size);
    const ending = await upstream.readExact(2);
    if (ending.toString("latin1") !== "\r\n") {
      throw new StrictHttpError(502, "Invalid upstream chunk terminator");
    }
    writeChunk(client, scrubber.push(data));
  }
}

/** Relays a response body of any framing with the secret masked. */
async function relayBody(
  upstream: BufferedConnection,
  client: TLSSocket,
  response: ReturnType<typeof parseResponseHead>,
  scrubber: SecretScrubber,
): Promise<void> {
  if (response.body === "length") {
    // Same-length masking keeps Content-Length true.
    client.write(scrubber.scrub(await upstream.readExact(response.contentLength)));
  } else if (response.body === "chunked") {
    await relayChunkedBody(upstream, client, scrubber);
  } else if (response.body === "close") {
    await upstream.readChunkUntilEnd((chunk) => {
      const safe = scrubber.push(chunk);
      if (safe.length > 0) client.write(safe);
    });
    const rest = scrubber.end();
    if (rest.length > 0) client.write(rest);
  }
}

const MAX_INTERIM_RESPONSES = 8;

async function relayResponse(
  upstream: BufferedConnection,
  upstreamSocket: TLSSocket,
  client: TLSSocket,
  requestMethod: string,
  scrubber: SecretScrubber,
): Promise<{ closeClient: boolean }> {
  let response: ReturnType<typeof parseResponseHead>;
  let interimCount = 0;
  for (;;) {
    const headText = await upstream.readHead();
    response = parseResponseHead(headText, requestMethod);
    if (response.status === 101) {
      upstreamSocket.destroy();
      throw new StrictHttpError(502, "Unexpected 101 Switching Protocols on non-upgrade request");
    }
    const interim = response.status >= 100 && response.status < 200;
    if (!interim) assertScannableBody(response, upstreamSocket);
    client.write(scrubbedHead(headText, scrubber));
    if (interim) {
      interimCount += 1;
      if (interimCount > MAX_INTERIM_RESPONSES) {
        upstreamSocket.destroy();
        throw new StrictHttpError(502, "Too many 1xx interim responses from upstream");
      }
      continue;
    }
    break;
  }
  await relayBody(upstream, client, response, scrubber);
  upstreamSocket.destroy();
  // A close-delimited response ends only when upstream closes, so the client connection must too.
  return { closeClient: response.body === "close" || response.connection.has("close") };
}

const MAX_WEBSOCKET_FRAME_BYTES = 64 * 1024 * 1024;

function webSocketFrame(firstByte: number, payload: Buffer): Buffer {
  const length = payload.length;
  let head: Buffer;
  if (length < 126) {
    head = Buffer.from([firstByte, length]);
  } else if (length < 65_536) {
    head = Buffer.alloc(4);
    head[1] = 126;
    head.writeUInt16BE(length, 2);
  } else {
    head = Buffer.alloc(10);
    head[1] = 127;
    head.writeBigUInt64BE(BigInt(length), 2);
  }
  head[0] = firstByte;
  return Buffer.concat([head, payload]);
}

/**
 * Relays upstream WebSocket frames with the secret masked in every payload. A copy split across
 * the frames of one message waits for the next frame, so data frames are resized; a frame with
 * an extension bit (compression) or a mask, which a server never sends, ends the connection.
 */
export async function relayWebSocketFrames(
  upstream: Pick<BufferedConnection, "readExact" | "isEnded" | "bufferedBytes">,
  client: Pick<TLSSocket, "destroyed" | "write" | "once" | "off">,
  scrubber: SecretScrubber,
): Promise<void> {
  for (;;) {
    let first: Buffer;
    try {
      first = await upstream.readExact(2);
    } catch (error) {
      if (upstream.isEnded && upstream.bufferedBytes === 0) return;
      throw error;
    }
    const firstByte = first[0] ?? 0;
    const secondByte = first[1] ?? 0;
    if ((firstByte & 0x70) !== 0 || (secondByte & 0x80) !== 0) {
      throw new StrictHttpError(502, "Upstream WebSocket frame the vault cannot scan");
    }
    let length = secondByte & 0x7f;
    if (length === 126) {
      length = (await upstream.readExact(2)).readUInt16BE(0);
    } else if (length === 127) {
      const long = (await upstream.readExact(8)).readBigUInt64BE(0);
      if (long > BigInt(MAX_WEBSOCKET_FRAME_BYTES)) {
        throw new StrictHttpError(502, "Upstream WebSocket frame is too large");
      }
      length = Number(long);
    }
    const payload = await upstream.readExact(length);
    const control = (firstByte & 0x08) !== 0;
    const final = (firstByte & 0x80) !== 0;
    let out: Buffer;
    if (control) out = scrubber.scrub(payload);
    else if (final) out = Buffer.concat([scrubber.push(payload), scrubber.end()]);
    else out = scrubber.push(payload);
    if (client.destroyed) return;
    // A slow client holds the next upstream read, so a fast upstream cannot grow memory.
    if (!client.write(webSocketFrame(firstByte, out))) {
      await drainedOrClosed(client);
      if (client.destroyed) return;
    }
  }
}

function drainedOrClosed(socket: Pick<TLSSocket, "destroyed" | "once" | "off">): Promise<void> {
  if (socket.destroyed) return Promise.resolve();
  return new Promise((resolve) => {
    const done = (): void => {
      socket.off("drain", done);
      socket.off("close", done);
      resolve();
    };
    socket.once("drain", done);
    socket.once("close", done);
  });
}

export class VaultProxy {
  private server: Server | undefined;
  private readonly sockets = new Set<Socket>();

  constructor(private readonly options: VaultProxyOptions) {}

  async start(): Promise<void> {
    const { paths } = this.options;
    const runDir = paths.runDir;
    await import("node:fs").then(({ mkdirSync }) => {
      mkdirSync(runDir, { recursive: true, mode: paths.mode === "test" ? 0o700 : 0o750 });
    });
    if (existsSync(paths.proxySocketPath)) {
      try {
        rmSync(paths.proxySocketPath, { force: true });
      } catch {
        /* stale socket may belong to a previous role process */
      }
    }
    const server = createServer((socket) => {
      this.sockets.add(socket);
      socket.once("close", () => this.sockets.delete(socket));
      socket.on("error", () => socket.destroy());
      void this.accept(socket).catch(() => socket.destroy());
    });
    this.server = server;
    server.on("error", () => undefined);
    await new Promise<void>((resolve, reject) => {
      server.once("error", reject);
      server.listen(paths.proxySocketPath, () => {
        server.off("error", reject);
        try {
          chmodSync(paths.proxySocketPath, paths.mode === "test" ? 0o600 : 0o660);
        } catch {
          /* socket mode stays umask-derived */
        }
        resolve();
      });
    });
  }

  async stop(): Promise<void> {
    for (const socket of this.sockets) socket.destroy();
    this.sockets.clear();
    const server = this.server;
    this.server = undefined;
    if (!server) return;
    await new Promise<void>((resolve) => server.close(() => resolve()));
    try {
      rmSync(this.options.paths.proxySocketPath, { force: true });
    } catch {
      /* socket already gone */
    }
  }

  private async verifyPeer(socket: Socket): Promise<boolean> {
    const uid = await peerUidOfSocket(socket, this.options.paths, {
      testMode: this.options.testMode === true,
    });
    return uid !== undefined && uid === this.options.ownerUid;
  }

  /**
   * Request facts for a refused CONNECT to an unlisted origin. Uses only explicit request hints
   * sent by the gateway; a hint-less CONNECT records only the origin (and provider hint, if
   * present) without guessing a path, method or credential header.
   */
  private requestForUnlistedConnect(
    origin: string,
    providerHint: string | undefined,
    headers: readonly HttpHeader[],
  ): RefusedRequest {
    const pathHint = singleConnectHeader(headers, "x-oppi-vault-path");
    const methodHint = singleConnectHeader(headers, "x-oppi-vault-method");
    const headerHint = singleConnectHeader(headers, "x-oppi-vault-credential-header");
    return {
      ...(providerHint ? { providerId: providerHint } : {}),
      origin,
      ...(methodHint ? { method: methodHint } : {}),
      ...(pathHint ? { path: pathHint } : {}),
      ...(headerHint ? { credentialHeader: headerHint } : {}),
    };
  }

  private async accept(socket: Socket): Promise<void> {
    if (!(await this.verifyPeer(socket))) {
      writeRawHttpError(socket, 403, "Forbidden");
      return;
    }
    socket.setTimeout(CONNECT_PREAMBLE_MAX_MS, () => socket.destroy());
    const connection = new BufferedConnection(socket);
    let connectHead: ReturnType<typeof parseConnectHead>;
    try {
      const text = await connection.readHead();
      connectHead = parseConnectHead(text);
    } catch (error) {
      if (socket.destroyed) return;
      const status = error instanceof StrictHttpError ? error.status : 400;
      writeRawHttpError(socket, status, error instanceof Error ? error.message : "Bad request");
      return;
    }
    socket.setTimeout(0);
    const leftover = connection.detach();
    if (leftover.length > 0) socket.unshift(leftover);
    if (
      isIP(connectHead.host) !== 0 ||
      connectHead.host.includes(":") ||
      connectHead.host.startsWith("[")
    ) {
      writeRawHttpError(socket, 403, "IP address targets are refused");
      return;
    }
    if (connectHead.port !== 443) {
      writeRawHttpError(socket, 403, "Only port 443 is allowed");
      return;
    }
    let origin: string;
    try {
      origin = validateRouteOrigin(`https://${connectHead.host}`);
    } catch {
      writeRawHttpError(socket, 400, "Invalid CONNECT host");
      return;
    }
    const providerHint = singleConnectHeader(connectHead.headers, "x-oppi-vault-provider");
    const routes = this.options.routes();
    const listed = routes.some((route) => route.origin.toLowerCase() === origin);
    if (!listed) {
      const waiting = this.options.onWaitingRoute(
        this.requestForUnlistedConnect(origin, providerHint, connectHead.headers),
      );
      writeRawHttpError(socket, 403, routeNotApprovedMessage(waiting));
      return;
    }
    await this.mitm(socket, connectHead.host, connectHead.port);
  }

  private async mitm(socket: Socket, host: string, port: number): Promise<void> {
    const routes = this.options.routes();
    this.options.ca.syncPermittedHosts(routes.map((route) => new URL(route.origin).hostname));
    const leaf = this.options.ca.leafFor(host);
    // The client waits for CONNECT 200 before its TLS handshake starts.
    socket.write("HTTP/1.1 200 Connection Established\r\n\r\n");
    const secure = new TLSSocket(socket, {
      isServer: true,
      secureContext: createSecureContext({ key: leaf.key, cert: leaf.cert }),
      requestCert: false,
      ALPNProtocols: ["http/1.1"],
    });
    const handshakeTimer = setTimeout(() => secure.destroy(), TLS_HANDSHAKE_MAX_MS);
    handshakeTimer.unref();
    try {
      await new Promise<void>((resolve, reject) => {
        secure.once("secure", () => resolve());
        secure.once("error", reject);
        secure.once("_tlsError", reject);
      });
    } catch {
      clearTimeout(handshakeTimer);
      return;
    }
    clearTimeout(handshakeTimer);
    secure.on("error", () => secure.destroy());
    const client = new BufferedConnection(secure);
    let upgraded = false;
    try {
      for (;;) {
        if (secure.destroyed) return;
        if (client.isEnded && client.bufferedBytes === 0) return;
        let head;
        try {
          head = parseRequestHead(await client.readHead());
        } catch (error) {
          if (secure.destroyed || (client.isEnded && client.bufferedBytes === 0)) return;
          throw error;
        }
        const body = await client.readBody(head);
        const outcome = await this.handleRequest(secure, client, host, port, head, body);
        if (outcome === "upgraded") {
          upgraded = true;
          break;
        }
        if (outcome === "close" || secure.destroyed) break;
      }
    } catch (error) {
      if (!secure.destroyed) {
        const status = error instanceof StrictHttpError ? error.status : 502;
        writeRawHttpError(secure, status, error instanceof Error ? error.message : "Proxy error");
      }
    } finally {
      if (!upgraded && !secure.destroyed) secure.end();
    }
  }

  private requestOrigin(host: string): string {
    return `https://${host}`;
  }

  private async handleRequest(
    clientSocket: TLSSocket,
    client: BufferedConnection,
    tunnelHost: string,
    tunnelPort: number,
    head: ReturnType<typeof parseRequestHead>,
    body: Buffer,
  ): Promise<"keep-alive" | "close" | "upgraded"> {
    const routes = this.options.routes();
    const hostAuthority = hostnameOfAuthority(head.host);
    if (
      !hostAuthority ||
      hostAuthority.host !== tunnelHost ||
      (hostAuthority.port !== 443 && hostAuthority.port !== tunnelPort)
    ) {
      throw new StrictHttpError(403, "Host header does not match the CONNECT target");
    }
    if (head.method === "CONNECT")
      throw new StrictHttpError(405, "CONNECT is not allowed inside the tunnel");
    const origin = this.requestOrigin(tunnelHost);
    const path = head.target.split("?")[0] ?? head.target;
    if (!isSafeRequestPath(path)) {
      throw new StrictHttpError(400, "Invalid request path");
    }
    // The real secret goes only into the one header that carries the credential, in exactly the
    // shape the API sends it: a placeholder anywhere else could make the provider echo it back.
    let carrier:
      { index: number; name: string; placeholder: string; providerId: string } | undefined;
    for (const entry of this.options.store.activePlaceholders()) {
      for (const [index, header] of head.headers.entries()) {
        if (!header.value.includes(entry.placeholder)) continue;
        const name = header.name.toLowerCase();
        if (credentialHeaderValue(name, header.value) !== entry.placeholder) {
          throw new StrictHttpError(
            403,
            "Vault placeholders are allowed only as the whole value of a credential header",
          );
        }
        if (carrier && carrier.index !== index) {
          throw new StrictHttpError(
            403,
            "Requests can carry a vault placeholder in one header only",
          );
        }
        carrier = { index, name, placeholder: entry.placeholder, providerId: entry.providerId };
      }
    }
    if (!carrier) {
      throw new StrictHttpError(403, "Request does not carry a vault placeholder");
    }
    // Some upstreams join repeated headers into `<real>, <junk>`, which they may echo back.
    const { index: carrierIndex, name: carrierName } = carrier;
    if (
      head.headers.some(
        (header, index) => index !== carrierIndex && header.name.toLowerCase() === carrierName,
      )
    ) {
      throw new StrictHttpError(403, `Requests can carry the ${carrierName} header once only`);
    }
    const { providerId } = carrier;
    // Several routes may cover one request, each approved for its own header.
    const route = routes.find(
      (candidate) =>
        routeMatches(candidate, { providerId, origin, method: head.method, path }) &&
        (candidate.credentialHeaders as readonly string[]).includes(carrierName),
    );
    if (!route) {
      const waiting = this.options.onWaitingRoute({
        providerId,
        origin,
        method: head.method,
        path,
        credentialHeader: carrierName,
      });
      throw new StrictHttpError(403, routeNotApprovedMessage(waiting));
    }
    const allowPrivate = route.allowPrivate === true;
    try {
      await this.options.store.ensureFresh(providerId, 0);
    } catch (error) {
      if (error instanceof VaultError && error.code === "sign_in_again") {
        throw new StrictHttpError(401, error.message);
      }
      throw error;
    }
    const real = this.options.store.realSecretForPlaceholder(carrier.placeholder);
    if (!real) throw new StrictHttpError(401, "Sign in again");
    if (HEADER_CONTROL_CHARS.test(real.secret)) {
      throw new StrictHttpError(502, "Stored credential contains invalid header characters");
    }
    const { placeholder } = carrier;
    // The answer is scanned for the secret before it is relayed, so ask for it uncompressed, and
    // keep WebSocket compression (an extension) from being negotiated.
    const upgrade = isUpgradeRequest(head);
    const swapped: HttpHeader[] = [];
    for (const [index, header] of head.headers.entries()) {
      const name = header.name.toLowerCase();
      if (name === "accept-encoding" || (upgrade && name === "sec-websocket-extensions")) continue;
      swapped.push(
        index === carrierIndex
          ? { name: header.name, value: header.value.replace(placeholder, () => real.secret) }
          : header,
      );
    }
    swapped.push({ name: "accept-encoding", value: "identity" });
    const scrubber = new SecretScrubber(real.secret);
    let upstreamTarget: { host: string; port: number; family?: number };
    const override = this.options.testUpstreamOverrides?.[tunnelHost];
    if (override) {
      upstreamTarget = { host: override.host, port: override.port };
    } else {
      const addresses = await dns.lookup(tunnelHost, { all: true }).catch(() => []);
      if (addresses.length === 0) throw new StrictHttpError(502, "Provider host did not resolve");
      if (!allowPrivate && addresses.some((entry) => isPrivateAddress(entry.address))) {
        throw new StrictHttpError(403, "Provider host resolves to a private or loopback address");
      }
      // Pin the exact verified address + family to prevent DNS rebinding TOCTOU.
      const chosen = addresses[0];
      if (!chosen) throw new StrictHttpError(502, "Provider host did not resolve");
      const portOverride = this.options.testUpstreamPortOverrides?.[tunnelHost];
      upstreamTarget = {
        host: chosen.address,
        port: portOverride ?? tunnelPort,
        family: chosen.family,
      };
    }
    const upstream = await this.connectUpstream(tunnelHost, upstreamTarget);
    const upstreamSocket = upstream.socket;
    const upstreamConnection = new BufferedConnection(upstreamSocket);
    const requestHead = serializeHeaders(`${head.method} ${head.target} HTTP/1.1`, swapped);
    upstreamSocket.write(requestHead);
    if (body.length > 0) upstreamSocket.write(body);
    if (upgrade) {
      const responseHeadText = await upstreamConnection.readHead();
      const response = parseResponseHead(responseHeadText, head.method);
      if (response.status === 101) {
        if (
          response.headers.some(
            (header) => header.name.toLowerCase() === "sec-websocket-extensions",
          )
        ) {
          upstreamSocket.destroy();
          throw new StrictHttpError(
            502,
            "Upstream negotiated a WebSocket extension the vault cannot scan",
          );
        }
        clientSocket.write(scrubbedHead(responseHeadText, scrubber));
        const clientRest = client.detach();
        if (clientRest.length > 0) upstreamSocket.write(clientRest);
        clientSocket.pipe(upstreamSocket);
        clientSocket.once("close", () => upstreamSocket.destroy());
        void relayWebSocketFrames(upstreamConnection, clientSocket, scrubber).then(
          () => clientSocket.end(),
          () => {
            upstreamSocket.destroy();
            clientSocket.destroy();
          },
        );
        return "upgraded";
      }
      // Non-101 answer to an upgrade request: relay it as a normal response, then close.
      assertScannableBody(response, upstreamSocket);
      clientSocket.write(scrubbedHead(responseHeadText, scrubber));
      await relayBody(upstreamConnection, clientSocket, response, scrubber);
      upstreamSocket.destroy();
      if (response.body === "none" && !response.connection.has("close")) return "keep-alive";
      return "close";
    }
    const relayed = await relayResponse(
      upstreamConnection,
      upstreamSocket,
      clientSocket,
      head.method,
      scrubber,
    );
    const closeClient = relayed.closeClient || head.connection.has("close");
    return closeClient ? "close" : "keep-alive";
  }

  private async connectUpstream(
    servername: string,
    target: { host: string; port: number; family?: number },
  ): Promise<{ socket: TLSSocket }> {
    return new Promise((resolve, reject) => {
      const socket = tlsConnect({
        host: target.host,
        port: target.port,
        ...(target.family === 4 || target.family === 6 ? { family: target.family } : {}),
        servername,
        rejectUnauthorized: this.options.testInsecureUpstream !== true,
        ALPNProtocols: ["http/1.1"],
      });
      const timer = setTimeout(() => {
        socket.destroy();
        reject(new StrictHttpError(502, "Upstream connection timed out"));
      }, TLS_HANDSHAKE_MAX_MS);
      timer.unref();
      socket.once("secureConnect", () => {
        clearTimeout(timer);
        socket.setNoDelay?.(true);
        resolve({ socket });
      });
      socket.once("error", (error) => {
        clearTimeout(timer);
        reject(new StrictHttpError(502, `Upstream connection failed: ${error.message}`));
      });
    });
  }
}
