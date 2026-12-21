// The only door phones use: a loopback port that passes requests to this plugin's own paths on Pi Roam, and nothing else.
// Tailscale (or another HTTPS front) points here, never at Pi Roam's port: a front's path mapping is no boundary, since a
// path with `..` climbs out of it to Roam's page and sign-in. Roam keeps answering loopback names only.

import { createServer, type IncomingMessage, request as forward, type Server } from "node:http";
import { connect } from "node:net";
import type { Duplex } from "node:stream";

/** What a front adds about the way a request came; Roam refuses a loopback request that says it was forwarded. */
const FRONT_HEADER = /^(forwarded|via|x-forwarded-.*|x-real-ip|tailscale-.*)$/i;

/**
 * Where phone path `url` leads under `base`; undefined for anything but a plain absolute path. Refused rather than
 * cleaned: a path that needs cleaning is none the app sends.
 */
export function gatePath(url: string | undefined, base: string): string | undefined {
  if (url === undefined || !url.startsWith("/")) return undefined;
  const [path = ""] = url.split("?", 1);
  // An empty or dot segment, in any spelling, and what decodes to a separator.
  if (/\\|%2f|%5c|%00/i.test(path)) return undefined;
  const segments = path.slice(1).split("/");
  const last = segments.length - 1;
  if (segments.some((segment, at) => (segment === "" && at !== last) || /^(\.|%2e){1,2}$/i.test(segment))) return undefined;
  return base + url;
}

/** `request`'s headers for Roam at `host`, as name and value pairs in their order. */
function passed(request: IncomingMessage, host: string): [string, string][] {
  const headers: [string, string][] = [["Host", host]];
  for (let at = 0; at < request.rawHeaders.length; at += 2) {
    const name = request.rawHeaders[at] ?? "";
    if (name.toLowerCase() !== "host" && !FRONT_HEADER.test(name)) headers.push([name, request.rawHeaders[at + 1] ?? ""]);
  }
  return headers;
}

/** A gate as its owner holds it: `close` ends what is open through it too, chats included. */
export type Gate = { readonly server: Server; close(): void };

/**
 * A gate to paths below `base` on Roam's port (`roamPort`, asked at each request). Not listening yet. It runs in Roam's own
 * process, so nothing a request does may throw out of a handler: that would end Roam.
 */
export function makeGate(base: string, roamPort: () => number): Gate {
  const upgraded = new Set<Duplex>();
  const server = createServer((request, response) => {
    const fail = (status: number) => (response.headersSent ? response.destroy() : response.writeHead(status).end());
    try {
      const path = gatePath(request.url, base);
      if (path === undefined) return void fail(400);
      const port = roamPort();
      const headers = passed(request, `127.0.0.1:${port}`).flat();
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
      const path = gatePath(request.url, base);
      if (path === undefined || request.method !== "GET")
        return void socket.end("HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n");
      const port = roamPort();
      const lines = passed(request, `127.0.0.1:${port}`).map(([name, value]) => `${name}: ${value}`);
      const up = connect(port, "127.0.0.1", () => {
        up.write(`GET ${path} HTTP/1.1\r\n${lines.join("\r\n")}\r\n\r\n`);
        up.write(head);
        up.pipe(socket);
        socket.pipe(up);
      });
      up.on("error", () => socket.destroy());
      up.on("close", () => socket.destroy());
      socket.on("close", () => up.destroy());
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
