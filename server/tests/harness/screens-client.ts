import { EventEmitter } from "node:events";
import { applyImmutable, type Op } from "@earendil-works/chord/delta";
import { expect, vi } from "vitest";
import type { ScreensStreamMux } from "../../src/screens-stream.js";
import type { ScreensClientMessage, ScreensServerMessage } from "../../src/types.js";

/** A `WS /screens/stream` socket as the mux sees one: it records every frame the server sends. */
export class FakeScreensSocket extends EventEmitter {
  readonly OPEN = 1;
  readyState = 1;
  readonly sent: ScreensServerMessage[] = [];
  /** Whether the app answers pings; a socket the network dropped answers none. */
  answersPings = true;
  pings = 0;
  send(text: string): void {
    this.sent.push(JSON.parse(text) as ScreensServerMessage);
  }
  ping(): void {
    this.pings += 1;
    if (this.answersPings) queueMicrotask(() => this.emit("pong"));
  }
  terminate(): void {
    if (this.readyState !== this.OPEN) return;
    this.readyState = 3;
    this.emit("close", 1006);
  }
}

/** An app on `mux`: what it sends, the frames it got, and the page it holds per watch. */
export function screensClient(mux: ScreensStreamMux) {
  const ws = new FakeScreensSocket();
  mux.handleWebSocket(ws as never);
  const send = (message: ScreensClientMessage): void => {
    ws.emit("message", Buffer.from(JSON.stringify(message)), false);
  };
  /** The next frame of `type` after the `seen` first ones. */
  const frame = async <T extends ScreensServerMessage["type"]>(
    type: T,
    seen = 0,
  ): Promise<Extract<ScreensServerMessage, { type: T }>> =>
    vi.waitFor(() => {
      const found = ws.sent.slice(seen).find((message) => message.type === type);
      if (!found) throw new Error(`no ${type} frame yet`);
      return found as Extract<ScreensServerMessage, { type: T }>;
    });
  /** What the app holds for `id`: the first value with every ops frame applied, in order. */
  const replica = (id = "w1"): unknown => {
    let value: unknown;
    for (const message of ws.sent) {
      if (message.type === "value" && message.watch === id) value = message.value;
      if (message.type === "ops" && message.watch === id)
        value = applyImmutable(value, message.ops as Op[]);
    }
    return value;
  };
  const settled = (id: string, expected: unknown) =>
    vi.waitFor(() => expect(replica(id)).toEqual(expected));
  /** The frame that ended watch `id`, once one did. */
  const ended = (id: string) =>
    vi.waitFor(() => {
      const found = ws.sent.find((message) => message.type === "ended" && message.watch === id);
      if (!found) throw new Error(`watch ${id} has not ended`);
      return found;
    });
  return { ws, send, frame, replica, settled, ended };
}
