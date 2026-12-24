import { EventEmitter } from "node:events";
import type { IncomingMessage } from "node:http";
import { PassThrough, Readable } from "node:stream";
import { MobileRendererRegistry } from "../../src/shared/mobile-renderer.js";
import { VoiceBackendHealth } from "../../src/voice-backend-health.js";

/**
 * The editor's tag: a hash of the bytes it may write over. Every file read also
 * names a version in `ETag`; only this form makes a file editable.
 */
export const EDIT_TAG = /^"sha256-[0-9a-f]{64}"$/;

/** Mounted route fixtures need the same required registry contract as SessionManager. */
export function makeRouteSessions(): {
  mobileRenderer: MobileRendererRegistry;
  durableSessionsAvailable: () => boolean;
  reloadDurableExtensions: () => Promise<unknown>;
} {
  return {
    mobileRenderer: new MobileRendererRegistry(),
    durableSessionsAvailable: () => false,
    reloadDurableExtensions: async () => ({}),
  };
}

/** A real voice backend owner with no `asr` or `tts`: every feature `not_configured`, no probes. */
export function makeUnconfiguredVoiceBackendHealth(): VoiceBackendHealth {
  return new VoiceBackendHealth({ loadedConfig: () => ({}), voiceConfig: () => ({}) });
}

/**
 * The response's own request (`res.req`): `json()` reads its method and `Accept-Encoding`, and
 * Node's stream cleanup listens on it, so it is an emitter as on a real response.
 */
type ResponseRequest = EventEmitter & { method: string; headers: Record<string, string> };

function responseRequest(): ResponseRequest {
  return Object.assign(new EventEmitter(), { method: "GET", headers: {} });
}

export interface MockResponse {
  req: ResponseRequest;
  statusCode: number;
  headers: Record<string, string>;
  body: string;
  writeHead: (status: number, headers: Record<string, string>) => MockResponse;
  end: (payload?: Buffer | string) => void;
}

export function makeResponse(): MockResponse {
  return {
    req: responseRequest(),
    statusCode: 0,
    headers: {},
    body: "",
    writeHead(status: number, headers: Record<string, string>): MockResponse {
      this.statusCode = status;
      this.headers = headers;
      return this;
    },
    end(payload?: Buffer | string): void {
      this.body = payload === undefined ? "" : payload.toString();
    },
  };
}

export function makeRequest(body?: unknown): IncomingMessage {
  const text = body === undefined ? "" : JSON.stringify(body);
  const req = Readable.from(text ? [text] : []) as unknown as IncomingMessage & {
    socket?: { remoteAddress?: string };
  };
  req.socket = { remoteAddress: "127.0.0.1" };
  req.headers = {};
  return req;
}

export function makeRawRequest(body: Buffer | string): IncomingMessage {
  const req = Readable.from([body]) as unknown as IncomingMessage & {
    socket?: EventEmitter & { remoteAddress?: string; setTimeout: () => unknown };
  };
  // An idle socket: upload content routes arm and clear an idle timeout on it.
  req.socket = Object.assign(new EventEmitter(), {
    remoteAddress: "127.0.0.1",
    setTimeout() {
      return this;
    },
  });
  req.headers = {};
  return req;
}

export class MockWritableResponse extends PassThrough {
  req = responseRequest();
  statusCode = 0;
  headers: Record<string, string> = {};
  body = Buffer.alloc(0);

  constructor() {
    super();
    this.on("data", (chunk) => {
      const buffer = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
      this.body = Buffer.concat([this.body, buffer]);
    });
  }

  writeHead(statusCode: number, headers: Record<string, string | number> = {}): this {
    this.statusCode = statusCode;
    this.headers = Object.fromEntries(
      Object.entries(headers).map(([key, value]) => [key, String(value)]),
    );
    return this;
  }
}
