/**
 * The per-device access log: an `auth.ws_admitted` line per admitted WebSocket naming the device,
 * and a throttled `lastUsedAt` so device lists show real last-seen times.
 */
import { generateKeyPairSync } from "node:crypto";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { WebSocket } from "ws";

// Loggers read the level when their module loads; the commit hook runs tests at `error`.
const previousLogLevel = vi.hoisted(() => {
  const previous = process.env.OPPI_LOG_LEVEL;
  process.env.OPPI_LOG_LEVEL = "info";
  return previous;
});
afterAll(() => {
  if (previousLogLevel === undefined) delete process.env.OPPI_LOG_LEVEL;
  else process.env.OPPI_LOG_LEVEL = previousLogLevel;
});

import { Server } from "../src/server.js";
import { Storage } from "../src/storage.js";
import type { DevicePublicKey } from "../src/types.js";

function makeDeviceKey(): DevicePublicKey {
  const { publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const jwk = publicKey.export({ format: "jwk" }) as { x: string; y: string };
  return { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y };
}

function enroll(storage: Storage, name: string): { id: string; token: string } {
  const result = storage.enrollViaPairing(storage.issuePairingToken(60_000), {
    publicKey: makeDeviceKey(),
    name,
  });
  if (!result) throw new Error("enrollment failed");
  return { id: result.deviceId, token: result.accessToken };
}

let dataDir: string;
let storage: Storage;

beforeEach(() => {
  dataDir = mkdtempSync(join(tmpdir(), "oppi-access-log-"));
  storage = new Storage(dataDir);
  storage.ensurePaired();
});

afterEach(() => {
  vi.restoreAllMocks();
  rmSync(dataDir, { recursive: true, force: true });
});

describe("device lastUsedAt", () => {
  it("records ordinary use at most once a minute per device", () => {
    const start = Date.now();
    const clock = vi.spyOn(Date, "now").mockReturnValue(start);
    const device = enroll(storage, "iPhone");
    const lastUsed = () => storage.listDevices().find((d) => d.id === device.id)?.lastUsedAt;
    expect(lastUsed()).toBe(start);

    clock.mockReturnValue(start + 59_000);
    expect(storage.validateAccessToken(device.token).ok).toBe(true);
    expect(lastUsed()).toBe(start);

    clock.mockReturnValue(start + 60_000);
    expect(storage.validateAccessToken(device.token).ok).toBe(true);
    expect(lastUsed()).toBe(start + 60_000);

    clock.mockReturnValue(start + 90_000);
    expect(storage.validateAccessToken(device.token).ok).toBe(true);
    expect(lastUsed()).toBe(start + 60_000);
  });
});

describe("auth.ws_admitted", { timeout: 30_000 }, () => {
  let server: Server;

  afterEach(async () => {
    await server.stop().catch(() => {});
  }, 45_000);

  it("logs the device, its name, the path, and the peer for each admitted socket", async () => {
    storage.mutateConfig(() => ({ port: 0, host: "127.0.0.1", tls: { mode: "self-signed" } }));
    const device = enroll(storage, "Alex's iPad");
    server = new Server(storage);
    await server.start();
    const lines: string[] = [];
    vi.spyOn(process.stderr, "write").mockImplementation((chunk) => {
      lines.push(...String(chunk).split("\n").filter(Boolean));
      return true;
    });

    const ws = new WebSocket(`wss://127.0.0.1:${server.port}/app/events/stream`, {
      headers: { Authorization: `Bearer ${device.token}` },
      rejectUnauthorized: false,
    });
    await new Promise<void>((resolve, reject) => {
      ws.once("open", () => resolve());
      ws.once("error", reject);
    });
    const events = () =>
      lines.flatMap((line) => {
        try {
          return [JSON.parse(line) as Record<string, unknown>];
        } catch {
          return [];
        }
      });
    await vi.waitFor(() =>
      expect(events()).toEqual(
        expect.arrayContaining([
          expect.objectContaining({
            event: "auth.ws_admitted",
            principal: "device",
            deviceRef: device.id.slice(0, 10),
            deviceName: "Alex's iPad",
            path: "/app/events/stream",
            peer: "127.0.0.1",
          }),
          expect.objectContaining({
            event: "ws.app_event_stream_connected",
            deviceRef: device.id.slice(0, 10),
          }),
        ]),
      ),
    );
    ws.terminate();
  });
});
