// The only door phones use: a loopback port that passes requests to this plugin's own paths on Pi Roam, to what Roam's
// pages ask for from a phone that opened one (`pages.ts`), and to nothing else.
// Tailscale (or another HTTPS front) points here, never at Pi Roam's port: a front's path mapping is no boundary, since a
// path with `..` climbs out of it to Roam's page and sign-in. Roam keeps answering loopback names only.

import { createServer, type IncomingMessage, request as forward, type Server, type ServerResponse } from "node:http";
import { isIP } from "node:net";
import type { Duplex } from "node:stream";

/**
 * What a front adds about the way a request came; Roam refuses a loopback request that says it was forwarded. And trace
 * headers, which Roam believes of a relay.
 */
const FRONT_HEADER = /^(forwarded|via|x-forwarded-.*|x-real-ip|x-oppi-from|tailscale-.*|traceparent|tracestate)$/i;
/** In their place, the address the front says a request came from: the last one of its list, or the socket peer if absent. */
export const FROM = "x-oppi-from";
const cleanIP = (raw: string | undefined) => {
  const trimmed = (raw ?? "").trim();
  return trimmed.startsWith("::ffff:") ? trimmed.slice(7) : trimmed;
};
const fromOf = (request: IncomingMessage) =>
  cleanIP(String(request.headers["x-forwarded-for"] ?? "").split(",").at(-1)) || cleanIP(request.socket?.remoteAddress);

/** The addresses Roam's page shows itself at: home, a home app's, a workspace's and its arrival address. */
const PAGE_ADDRESS = /^\/(-\/.*|(at\/)?w\/.+)?$/;
/** What Roam's page asks for, `PAGE_ADDRESS` aside. Not its sign-in, invite and sign-out routes (`/_pi-roam/…`). */
const PAGE_PATHS = [
  /^\/chord$/, // its live link, a WebSocket
  /^\/_chord\/web\/./, // its code, and every plugin's
  /^\/_pi-roam\/signed-in$/, // whether its token still counts, asked before it reconnects
  /^\/(tokens\.css|sw\.js|(fonts|icons)\/.+)$/,
  /^\/x\/[a-z0-9.-]+\/./, // plugins' own routes: files, HTML widgets, terminals. Never this plugin's (`gatePath`)
];
/** Plugin paths that accept a WebSocket upgrade (before `base`). */
const OWN_SOCKET_PATH = /^\/(app\/events|screens|workspaces\/[^/]+\/sessions\/[^/]+)\/stream$/;
/** Roam page paths that accept a WebSocket upgrade (`pages.ts`). */
const PAGE_SOCKET_PATHS = [/^\/chord$/, /^\/x\/[a-z0-9.-]+\/./];

/** Whether `path` (already validated by `gatePath`) is a real WebSocket endpoint. */
function isSocketPath(path: string, base: string, page: boolean): boolean {
  const [pathname = ""] = path.split("?", 1);
  if (page) return PAGE_SOCKET_PATHS.some((rule) => rule.test(pathname));
  return pathname.startsWith(base) && OWN_SOCKET_PATH.test(pathname.slice(base.length));
}

/**
 * The path of `url`; undefined for anything but a plain absolute one. Refused rather than cleaned: a path that needs
 * cleaning is none the app sends.
 */
function plainPath(url: string | undefined): string | undefined {
  if (url === undefined || !url.startsWith("/")) return undefined;
  const [path = ""] = url.split("?", 1);
  // An empty or dot segment, in any spelling, and what decodes to a separator.
  if (/\\|%2f|%5c|%00/i.test(path)) return undefined;
  const segments = path.slice(1).split("/");
  const last = segments.length - 1;
  if (segments.some((segment, at) => (segment === "" && at !== last) || /^(\.|%2e){1,2}$/i.test(segment))) return undefined;
  return path;
}

/** Whether `url` is the address of an item's own page (`itemPage`), all the app may ask to open: this one form, letter for letter. */
export function isItemAddress(url: string): boolean {
  return /^\/at\/w\/[\w-]+\/t\/[\w-]+\?app=oppi\.mobile\.thing$/.test(url);
}

/** The one path that is open while the owner's page tries an address nobody saved yet (`pairing/reach.ts`). */
export const REACH_PATH = /^\/reach\/[\w-]{43}$/;

/** Whether Roam's page asks for `path` (as it is written, without a query): the only paths its token counts on, and none of ours. */
export const isPagePath = (path: string, base: string): boolean => !path.startsWith(`${base}/`) && [PAGE_ADDRESS, ...PAGE_PATHS].some((rule) => rule.test(path));

/** Where phone path `url` leads: below `base`, or with a page session (`paged`) to what Roam's page asks for. */
export function gatePath(url: string | undefined, base: string, paged = false): string | undefined {
  const path = plainPath(url);
  if (path === undefined) return undefined;
  return paged && isPagePath(path, base) ? url : base + url;
}

/** Roam's own pages, while the gate passes them (`pages.ts`). */
export type GatePages = {
  /** The page session a request's `Cookie` header names. */
  session(cookie: string | undefined): { readonly open: Set<{ destroy(): unknown }> } | undefined;
  /** The header by which Roam knows a request came by this gate, so from the phones' address: a `FRONT_HEADER`. */
  readonly mark: readonly [string, string];
};

/** `request`'s headers for Roam at `host`, as name and value pairs in their order. A cookie is the gate's alone. */
function passed(request: IncomingMessage, host: string, pages: GatePages | undefined): [string, string][] {
  const headers: [string, string][] = [["Host", host]];
  for (let at = 0; at < request.rawHeaders.length; at += 2) {
    const name = request.rawHeaders[at] ?? "";
    if (/^host$/i.test(name) || FRONT_HEADER.test(name) || /^cookie$/i.test(name)) continue;
    headers.push([name, request.rawHeaders[at + 1] ?? ""]);
  }
  const from = fromOf(request);
  if (isIP(from)) headers.push([FROM, from]);
  if (pages) headers.push([...pages.mark]);
  return headers;
}

/** A gate as its owner holds it: `close` ends what is open through it too, chats included. */
export type Gate = { readonly server: Server; close(): void };

/**
 * A gate to paths below `base` on Roam's port (`roamPort`, asked at each request). Not listening yet. It runs in Roam's own
 * process, so nothing a request does may throw out of a handler: that would end Roam. `pagesNow` is asked at each request
 * too: undefined while Roam's own pages stay closed. So is `saved`: until an address is, only `REACH_PATH` leads anywhere.
 */
export function makeGate(base: string, roamPort: () => number, pagesNow: () => GatePages | undefined = () => undefined, saved: () => boolean = () => true): Gate {
  const upgraded = new Set<Duplex>();
  const closed = (request: IncomingMessage) => !saved() && !(request.headers.upgrade === undefined && REACH_PATH.test(request.url ?? ""));
  /** Where `request` leads; what a page opens (`its`) ends with its page session. */
  const placed = (request: IncomingMessage, its: Duplex | ServerResponse) => {
    const pages = pagesNow();
    const session = pages?.session(request.headers.cookie);
    const path = gatePath(request.url, base, session !== undefined);
    const page = session !== undefined && path === request.url;
    if (page) {
      session.open.add(its);
      its.on("close", () => session.open.delete(its));
    }
    return { path, pages, page };
  };
  const server = createServer((request, response) => {
    const fail = (status: number) => (response.headersSent ? response.destroy() : response.writeHead(status).end());
    try {
      if (closed(request)) return void fail(404);
      const { path, pages } = placed(request, response);
      if (path === undefined) return void fail(400);
      const port = roamPort();
      const headers = passed(request, `127.0.0.1:${port}`, pages).flat();
      const up = forward({ host: "127.0.0.1", port, method: request.method, path, headers, setHost: false }, (answer) => {
        try {
          response.writeHead(answer.statusCode ?? 502, answer.rawHeaders);
        } catch {
          return void fail(502);
        }
        answer.pipe(response);
        // An answer cut short ends the phone's too, instead of leaving it waiting.
        answer.on("close", () => answer.complete || response.destroy());
      });
      up.on("error", () => fail(502));
      response.on("error", () => up.destroy());
      response.on("close", () => up.destroy());
      request.on("error", () => up.destroy());
      request.pipe(up);
    } catch {
      // Roam is still starting, or the request has a header Node won't send on.
      fail(502);
    }
  });
  server.on("upgrade", (request, socket, head) => {
    upgraded.add(socket);
    socket.on("error", () => socket.destroy());
    socket.on("close", () => upgraded.delete(socket));
    try {
      if (closed(request)) return void socket.destroy();
      const { path, pages, page } = placed(request, socket);
      const isWebSocket = (request.headers.upgrade ?? "").toLowerCase() === "websocket";
      const hasBody = request.headers["content-length"] !== undefined || request.headers["transfer-encoding"] !== undefined;
      if (path === undefined || request.method !== "GET" || !isWebSocket || hasBody || !isSocketPath(path, base, page))
        return void socket.destroy();
      const port = roamPort();
      const headers = passed(request, `127.0.0.1:${port}`, pages).flat();
      let piped = false;
      const up = forward({ host: "127.0.0.1", port, method: "GET", path, headers, setHost: false, agent: false });
      up.on("upgrade", (answer, upSocket, upHead) => {
        if (answer.statusCode !== 101 || (answer.headers.upgrade ?? "").toLowerCase() !== "websocket" || socket.destroyed) {
          upSocket.destroy();
          socket.destroy();
          return;
        }
        piped = true;
        const lines = [`HTTP/1.1 101 ${answer.statusMessage || "Switching Protocols"}`];
        for (let at = 0; at < answer.rawHeaders.length; at += 2) lines.push(`${answer.rawHeaders[at]}: ${answer.rawHeaders[at + 1]}`);
        socket.write(`${lines.join("\r\n")}\r\n\r\n`);
        if (upHead.length > 0) socket.write(upHead);
        if (head.length > 0) upSocket.write(head);
        upSocket.pipe(socket);
        socket.pipe(upSocket);
        upSocket.on("error", () => socket.destroy());
        upSocket.on("close", () => socket.destroy());
        socket.on("close", () => upSocket.destroy());
      });
      up.on("response", (answer) => {
        answer.destroy();
        up.destroy();
        socket.destroy();
      });
      up.on("error", () => socket.destroy());
      up.on("close", () => {
        if (!piped) socket.destroy();
      });
      socket.on("close", () => {
        if (!piped) up.destroy();
      });
      up.end();
    } catch {
      socket.destroy();
    }
  });
  return {
    server,
    close: () => {
      server.close();
      server.closeAllConnections();
      for (const socket of upgraded) socket.destroy();
    },
  };
}
