import { EventEmitter } from "node:events";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { WebSocket } from "ws";

import type { RequestPrincipal } from "../src/request-principal.js";
import { WsConnectionRegistry } from "../src/ws-connection-registry.js";

class FakeSocket extends EventEmitter {
  readyState = 1;
  close(code: number): void {
    if (this.readyState === 3) return;
    this.readyState = 3;
    this.emit("close", code);
  }
}

const device = (deviceId: string): RequestPrincipal => ({
  kind: "device",
  deviceId,
  tokenClass: "at_",
});

function makeRegistry() {
  const presenceChanged = vi.fn<(deviceId: string) => void>();
  const deviceLeft =
    vi.fn<(deviceId: string, leave: { heardAt: number; dropped: boolean }) => void>();
  const registry = new WsConnectionRegistry({
    validateAccessToken: () => ({ ok: false, code: "unknown_token" }),
    gate: async () => ({ allow: true }),
    metrics: { record: () => {} } as never,
    presenceChanged,
    deviceLeft,
    dictation: { isRecording: () => false, markAuthExpired: () => {}, extendAccess: () => {} },
    holdsLiveVoiceCall: () => false,
  });
  const open = (principal: RequestPrincipal): FakeSocket => {
    const ws = new FakeSocket();
    registry.admit(ws as unknown as WebSocket, principal);
    registry.notePresence(ws as unknown as WebSocket);
    return ws;
  };
  return { registry, presenceChanged, deviceLeft, open };
}

describe("WsConnectionRegistry presence", () => {
  beforeEach(() => {
    vi.useFakeTimers();
    vi.setSystemTime(1_000);
  });
  afterEach(() => {
    vi.useRealTimers();
  });

  it("keeps a device present until its last presence socket closes", () => {
    const { registry, presenceChanged, deviceLeft, open } = makeRegistry();
    const first = open(device("d1"));
    const second = open(device("d1"));
    expect(registry.isDevicePresent("d1")).toBe(true);
    expect(presenceChanged).toHaveBeenCalledTimes(1);

    first.close(1000);
    expect(registry.isDevicePresent("d1")).toBe(true);
    expect(deviceLeft).not.toHaveBeenCalled();

    vi.setSystemTime(5_000);
    second.emit("pong");
    vi.setSystemTime(9_000);
    second.close(1000);
    expect(registry.isDevicePresent("d1")).toBe(false);
    expect(presenceChanged).toHaveBeenCalledTimes(2);
    expect(deviceLeft).toHaveBeenCalledWith("d1", { heardAt: 5_000, dropped: false });
  });

  it("reports a close without a close frame (1006) as a drop", () => {
    const { deviceLeft, open } = makeRegistry();
    open(device("d1")).close(1006);
    expect(deviceLeft).toHaveBeenCalledWith("d1", { heardAt: 1_000, dropped: true });
  });

  it("never counts an owner socket as a present device", () => {
    const { registry, presenceChanged, deviceLeft, open } = makeRegistry();
    open({ kind: "owner" }).close(1000);
    open(device("d2"));
    expect(registry.isDevicePresent("d2")).toBe(true);
    expect(presenceChanged).toHaveBeenCalledExactlyOnceWith("d2");
    expect(deviceLeft).not.toHaveBeenCalled();
  });
});
