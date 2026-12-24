import { generateKeyPairSync, sign, type KeyObject } from "node:crypto";
import { request as httpRequest } from "node:http";
import { request as httpsRequest } from "node:https";
import { createConnection } from "node:net";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { afterAll, beforeAll, describe, expect, it, vi } from "vitest";
import { WebSocket } from "ws";

import { DevicePairing } from "../src/shared/device-pairing.js";
import { Server } from "../src/server.js";
import { Storage } from "../src/storage.js";
import { REFRESH_AUDIENCE } from "../src/shared/storage/device-auth.js";
import type { DevicePublicKey } from "../src/types.js";

interface DeviceKeyPair {
  publicKey: DevicePublicKey;
  privateKey: KeyObject;
}

function makeDeviceKey(): DeviceKeyPair {
  const { publicKey, privateKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const jwk = publicKey.export({ format: "jwk" }) as { x: string; y: string };
  return {
    publicKey: { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y },
    privateKey,
  };
}

function signChallenge(privateKey: KeyObject, nonce: string): string {
  return sign("sha256", Buffer.from(`${REFRESH_AUDIENCE}.${nonce}`), {
    key: privateKey,
    dsaEncoding: "ieee-p1363",
  }).toString("base64url");
}

function socketRequest(
  socketPath: string,
  path: string,
  options: { method?: string; token?: string; body?: unknown } = {},
): Promise<{ status: number; body: unknown }> {
  return new Promise((resolve, reject) => {
    const payload = options.body === undefined ? undefined : JSON.stringify(options.body);
    const req = httpRequest(
      {
        socketPath,
        path,
        method: options.method ?? "GET",
        headers: {
          ...(options.token ? { Authorization: `Bearer ${options.token}` } : {}),
          ...(payload
            ? {
                "Content-Type": "application/json",
                "Content-Length": Buffer.byteLength(payload),
              }
            : {}),
        },
      },
      (res) => {
        let raw = "";
        res.on("data", (chunk: Buffer) => (raw += chunk.toString("utf8")));
        res.on("end", () => {
          let parsed: unknown = raw;
          try {
            parsed = JSON.parse(raw);
          } catch {
            // keep raw
          }
          resolve({ status: res.statusCode ?? 0, body: parsed });
        });
      },
    );
    req.on("error", reject);
    if (payload) req.write(payload);
    req.end();
  });
}

function plainHttpRequest(
  baseUrl: string,
  path: string,
  options: {
    method?: string;
    token?: string;
    body?: unknown;
    headers?: Record<string, string>;
  } = {},
): Promise<{ status: number; body: unknown }> {
  return new Promise((resolve, reject) => {
    const payload = options.body === undefined ? undefined : JSON.stringify(options.body);
    const req = httpRequest(
      `${baseUrl}${path}`,
      {
        method: options.method ?? "GET",
        headers: {
          ...(options.token ? { Authorization: `Bearer ${options.token}` } : {}),
          ...(payload
            ? {
                "Content-Type": "application/json",
                "Content-Length": Buffer.byteLength(payload),
              }
            : {}),
          ...options.headers,
        },
      },
      (res) => {
        let raw = "";
        res.on("data", (chunk: Buffer) => (raw += chunk.toString("utf8")));
        res.on("end", () => {
          let parsed: unknown = raw;
          try {
            parsed = JSON.parse(raw);
          } catch {
            // keep raw
          }
          resolve({ status: res.statusCode ?? 0, body: parsed });
        });
      },
    );
    req.on("error", reject);
    if (payload) req.write(payload);
    req.end();
  });
}

describe("Mac local pairing (/auth/local-enroll and local-only device scope)", () => {
  let dataDir = "";
  let storage: Storage;
  let server: Server;
  let socketPath = "";
  let httpsBaseUrl = "";
  let ownerToken = "";
  let networkKey: DeviceKeyPair;
  let networkDeviceToken = "";

  beforeAll(async () => {
    dataDir = mkdtempSync(join(tmpdir(), "oppi-local-enroll-"));
    storage = new Storage(dataDir);
    storage.mutateConfig(() => ({
      port: 0,
      host: "127.0.0.1",
      tls: { mode: "self-signed" },
    }));
    ownerToken = storage.ensurePaired();

    networkKey = makeDeviceKey();
    const enrolled = storage.enrollViaPairing(storage.issuePairingToken(), {
      publicKey: networkKey.publicKey,
      name: "iPhone",
    });
    if (!enrolled) throw new Error("network device enrollment failed");
    networkDeviceToken = enrolled.accessToken;

    server = new Server(storage);
    await server.start();
    socketPath = server.socketPath;
    httpsBaseUrl = `https://127.0.0.1:${server.port}`;
  }, 30_000);

  afterAll(async () => {
    await server?.stop().catch(() => {});
    rmSync(dataDir, { recursive: true, force: true });
  }, 45_000);

  function localReq(
    path: string,
    options: { method?: string; token?: string; body?: unknown } = {},
  ): Promise<{ status: number; body: unknown }> {
    return socketRequest(socketPath, path, options);
  }

  function httpsReq(
    path: string,
    options: { method?: string; token?: string; body?: unknown } = {},
  ): Promise<{ status: number; body: unknown }> {
    return new Promise((resolve, reject) => {
      const payload = options.body === undefined ? undefined : JSON.stringify(options.body);
      const req = httpsRequest(
        `${httpsBaseUrl}${path}`,
        {
          method: options.method ?? "GET",
          rejectUnauthorized: false,
          headers: {
            ...(options.token ? { Authorization: `Bearer ${options.token}` } : {}),
            ...(payload
              ? {
                  "Content-Type": "application/json",
                  "Content-Length": Buffer.byteLength(payload),
                }
              : {}),
          },
        },
        (res) => {
          let raw = "";
          res.on("data", (chunk: Buffer) => (raw += chunk.toString("utf8")));
          res.on("end", () => {
            let parsed: unknown = raw;
            try {
              parsed = JSON.parse(raw);
            } catch {
              // keep raw
            }
            resolve({ status: res.statusCode ?? 0, body: parsed });
          });
        },
      );
      req.on("error", reject);
      if (payload) req.write(payload);
      req.end();
    });
  }

  function wsUpgradeOverSocket(path: string, token: string): Promise<number> {
    return new Promise((resolve) => {
      const ws = new WebSocket(`ws://localhost${path}`, {
        headers: { Authorization: `Bearer ${token}` },
        createConnection: () => createConnection(socketPath),
      });
      ws.once("open", () => {
        ws.terminate();
        resolve(101);
      });
      ws.once("unexpected-response", (_req, res) => {
        res.resume();
        resolve(res.statusCode ?? 0);
      });
      ws.once("error", () => resolve(0));
    });
  }

  function wsUpgradeOverHttps(path: string, token: string): Promise<number> {
    return new Promise((resolve) => {
      const ws = new WebSocket(`${httpsBaseUrl.replace(/^https:/, "wss:")}${path}`, {
        headers: { Authorization: `Bearer ${token}` },
        rejectUnauthorized: false,
      });
      ws.once("open", () => {
        ws.terminate();
        resolve(101);
      });
      ws.once("unexpected-response", (_req, res) => {
        res.resume();
        resolve(res.statusCode ?? 0);
      });
      ws.once("error", () => resolve(0));
    });
  }

  it("refuses /auth/local-enroll on the network listener and without owner credentials", async () => {
    const key = makeDeviceKey();
    const payload = { devicePublicKey: key.publicKey, deviceName: "Mac Studio" };

    // Network listener: refused regardless of credentials.
    expect((await httpsReq("/auth/local-enroll", { method: "POST", body: payload })).status).toBe(
      403,
    );
    expect(
      (await httpsReq("/auth/local-enroll", { method: "POST", token: ownerToken, body: payload }))
        .status,
    ).toBe(403);
    expect(
      (
        await httpsReq("/auth/local-enroll", {
          method: "POST",
          token: networkDeviceToken,
          body: payload,
        })
      ).status,
    ).toBe(403);

    // Local socket without token -> 401; with device token -> 403.
    expect((await localReq("/auth/local-enroll", { method: "POST", body: payload })).status).toBe(
      401,
    );
    expect(
      (
        await localReq("/auth/local-enroll", {
          method: "POST",
          token: networkDeviceToken,
          body: payload,
        })
      ).status,
    ).toBe(403);

    // Invalid / missing key -> 400.
    expect(
      (await localReq("/auth/local-enroll", { method: "POST", token: ownerToken, body: {} }))
        .status,
    ).toBe(400);
    expect(
      (
        await localReq("/auth/local-enroll", {
          method: "POST",
          token: ownerToken,
          body: { devicePublicKey: { kty: "RSA" } },
        })
      ).status,
    ).toBe(400);
  });

  it("enrolls over socket with server-derived '(this Mac)' label, refuses at_ and challenge/refresh on network, and refuses /auth/rotate for device tokens", async () => {
    const key = makeDeviceKey();
    const enrollRes = await localReq("/auth/local-enroll", {
      method: "POST",
      token: ownerToken,
      body: { devicePublicKey: key.publicKey, deviceName: "Mac Studio" },
    });
    expect(enrollRes.status).toBe(200);
    const enrolled = enrollRes.body as {
      deviceId: string;
      accessToken: string;
      expiresAt: number;
      refreshChallenge: { nonce: string; audience: string; expiresAt: number };
      serverFingerprint: string;
      serverName: string;
    };
    expect(enrolled.deviceId).toMatch(/^dev_/);
    expect(enrolled.accessToken).toMatch(/^at_/);
    expect(enrolled.refreshChallenge.nonce).toBeTruthy();
    expect(enrolled.serverFingerprint).toMatch(/^sha256:/);
    expect(enrolled.serverName.length).toBeGreaterThan(0);

    // Device appears in device list with method "local" and server-derived "(this Mac)" label.
    const devicesRes = await localReq("/auth/devices", { token: ownerToken });
    expect(devicesRes.status).toBe(200);
    const devices = (
      devicesRes.body as { devices: Array<{ id: string; name: string; pairingMethod?: string }> }
    ).devices;
    const localDevice = devices.find((d) => d.id === enrolled.deviceId);
    expect(localDevice?.pairingMethod).toBe("local");
    expect(localDevice?.name).toBe("Mac Studio (this Mac)");

    // Local device at_ works on Unix socket (HTTP + WS), keeping device scope (not owner).
    expect((await localReq("/me", { token: enrolled.accessToken })).status).toBe(200);
    const infoAsDevice = await localReq("/server/info", { token: enrolled.accessToken });
    expect(infoAsDevice.status).toBe(200);
    expect((infoAsDevice.body as { process?: unknown }).process).toBeUndefined();
    expect(
      (await localReq("/auth/rotate", { method: "POST", token: enrolled.accessToken })).status,
    ).toBe(403);
    expect(
      (
        await localReq("/auth/local-enroll", {
          method: "POST",
          token: enrolled.accessToken,
          body: { devicePublicKey: key.publicKey, deviceName: "Retry" },
        })
      ).status,
    ).toBe(403);
    expect(await wsUpgradeOverSocket("/app/events/stream", enrolled.accessToken)).toBe(101);

    // Network listener refuses the local device's at_ (HTTP + WS), while accepting normal devices.
    expect((await httpsReq("/me", { token: enrolled.accessToken })).status).toBe(401);
    expect(await wsUpgradeOverHttps("/app/events/stream", enrolled.accessToken)).toBe(401);
    expect((await httpsReq("/me", { token: networkDeviceToken })).status).toBe(200);
    expect(await wsUpgradeOverHttps("/app/events/stream", networkDeviceToken)).toBe(101);

    // Challenge + refresh work over the local socket.
    const challengeRes = await localReq("/auth/challenge", {
      method: "POST",
      body: { deviceId: enrolled.deviceId },
    });
    expect(challengeRes.status).toBe(200);
    const challenge = challengeRes.body as { nonce: string };
    const refreshRes = await localReq("/auth/refresh", {
      method: "POST",
      body: {
        deviceId: enrolled.deviceId,
        nonce: challenge.nonce,
        signature: signChallenge(key.privateKey, challenge.nonce),
      },
    });
    expect(refreshRes.status).toBe(200);
    const refreshed = refreshRes.body as { accessToken: string };
    expect(refreshed.accessToken).toMatch(/^at_/);
    expect((await localReq("/me", { token: refreshed.accessToken })).status).toBe(200);
    expect((await httpsReq("/me", { token: refreshed.accessToken })).status).toBe(401);

    // Network challenge AND refresh for a local device are both refused (403).
    expect(
      (
        await httpsReq("/auth/challenge", {
          method: "POST",
          body: { deviceId: enrolled.deviceId },
        })
      ).status,
    ).toBe(403);
    const socketChallengeForNetAttempt = (
      (
        await localReq("/auth/challenge", {
          method: "POST",
          body: { deviceId: enrolled.deviceId },
        })
      ).body as { nonce: string }
    ).nonce;
    expect(
      (
        await httpsReq("/auth/refresh", {
          method: "POST",
          body: {
            deviceId: enrolled.deviceId,
            nonce: socketChallengeForNetAttempt,
            signature: signChallenge(key.privateKey, socketChallengeForNetAttempt),
          },
        })
      ).status,
    ).toBe(403);
  });

  it("keeps /pair* routes refused on the local socket", async () => {
    const key = makeDeviceKey();
    expect(
      (
        await localReq("/pair", {
          method: "POST",
          body: { pairingToken: "pt_test", devicePublicKey: key.publicKey },
        })
      ).status,
    ).toBe(403);
    expect((await localReq("/pair/code", { method: "POST", body: { code: "ABCD" } })).status).toBe(
      403,
    );
    expect(
      (
        await localReq("/pair/approval-status", {
          method: "POST",
          body: { approvalId: "pa_1", pendingToken: "pw_1" },
        })
      ).status,
    ).toBe(403);
    expect((await localReq("/pair/tailscale", { method: "POST", body: {} })).status).toBe(404);
  });

  it("refuses other-method keys with 409, returns no accessToken on re-enroll without key proof, and refuses revoked local keys", async () => {
    // Key already enrolled by another pairing method -> 409 Conflict.
    const conflict = await localReq("/auth/local-enroll", {
      method: "POST",
      token: ownerToken,
      body: { devicePublicKey: networkKey.publicKey, deviceName: "Spoofed iPhone" },
    });
    expect(conflict.status).toBe(409);
    expect(conflict.body).toEqual({ error: "key_enrolled_other_method" });

    const key = makeDeviceKey();
    const first = await localReq("/auth/local-enroll", {
      method: "POST",
      token: ownerToken,
      body: { devicePublicKey: key.publicKey, deviceName: "MacBook Pro" },
    });
    expect(first.status).toBe(200);
    const firstBody = first.body as { deviceId: string; accessToken?: string };
    expect(firstBody.accessToken).toMatch(/^at_/);

    // Re-enrolling the same active local key returns ONLY deviceId + refreshChallenge (NO accessToken).
    const second = await localReq("/auth/local-enroll", {
      method: "POST",
      token: ownerToken,
      body: { devicePublicKey: key.publicKey, deviceName: "MacBook Pro" },
    });
    expect(second.status).toBe(200);
    const secondBody = second.body as {
      deviceId: string;
      accessToken?: string;
      expiresAt?: number;
      refreshChallenge: { nonce: string };
      serverFingerprint: string;
      serverName: string;
    };
    expect(secondBody.deviceId).toBe(firstBody.deviceId);
    expect(secondBody.accessToken).toBeUndefined();
    expect(secondBody.expiresAt).toBeUndefined();
    expect(secondBody.refreshChallenge.nonce).toBeTruthy();

    // Signing that refreshChallenge over the socket proves possession and mints an access token.
    const proven = await localReq("/auth/refresh", {
      method: "POST",
      body: {
        deviceId: secondBody.deviceId,
        nonce: secondBody.refreshChallenge.nonce,
        signature: signChallenge(key.privateKey, secondBody.refreshChallenge.nonce),
      },
    });
    expect(proven.status).toBe(200);
    expect((proven.body as { accessToken: string }).accessToken).toMatch(/^at_/);

    // Revoke the device, then try to re-enroll the same key -> 403 revoked.
    const revokeRes = await localReq(`/auth/devices/${encodeURIComponent(firstBody.deviceId)}`, {
      method: "DELETE",
      token: ownerToken,
    });
    expect(revokeRes.status).toBe(200);

    const revokedRetry = await localReq("/auth/local-enroll", {
      method: "POST",
      token: ownerToken,
      body: { devicePublicKey: key.publicKey, deviceName: "MacBook Pro" },
    });
    expect(revokedRetry.status).toBe(403);
    expect(revokedRetry.body).toEqual({ error: "revoked" });

    // A fresh key enrolls cleanly as a new device.
    const replacementKey = makeDeviceKey();
    const replacement = await localReq("/auth/local-enroll", {
      method: "POST",
      token: ownerToken,
      body: { devicePublicKey: replacementKey.publicKey, deviceName: "MacBook Pro" },
    });
    expect(replacement.status).toBe(200);
    expect((replacement.body as { deviceId: string }).deviceId).not.toBe(firstBody.deviceId);
  });

  it("closes open local WebSockets immediately when the local device is revoked", async () => {
    const key = makeDeviceKey();
    const enrollRes = await localReq("/auth/local-enroll", {
      method: "POST",
      token: ownerToken,
      body: { devicePublicKey: key.publicKey, deviceName: "Mac Mini" },
    });
    expect(enrollRes.status).toBe(200);
    const enrolled = enrollRes.body as { deviceId: string; accessToken: string };

    const ws = new WebSocket("ws://localhost/app/events/stream", {
      headers: { Authorization: `Bearer ${enrolled.accessToken}` },
      createConnection: () => createConnection(socketPath),
    });
    await new Promise<void>((resolve, reject) => {
      ws.once("open", () => resolve());
      ws.once("error", reject);
    });

    const closed = new Promise<{ code: number; reason: string }>((resolve) => {
      ws.once("close", (code, reason) => resolve({ code, reason: reason.toString("utf8") }));
    });

    const revokeRes = await localReq(`/auth/devices/${encodeURIComponent(enrolled.deviceId)}`, {
      method: "DELETE",
      token: ownerToken,
    });
    expect(revokeRes.status).toBe(200);

    const closeEvent = await closed;
    expect(closeEvent.code).toBe(1008);
    expect(closeEvent.reason).toContain("revoked");
  });

  it("preserves pairing.method === 'local' across config reload and validation", async () => {
    const key = makeDeviceKey();
    const enrollRes = await localReq("/auth/local-enroll", {
      method: "POST",
      token: ownerToken,
      body: { devicePublicKey: key.publicKey, deviceName: "Mac Reload Test" },
    });
    expect(enrollRes.status).toBe(200);
    const enrolled = enrollRes.body as { deviceId: string; accessToken: string };

    // Strict config validation accepts pairing.method === "local".
    const validation = Storage.validateConfigFile(storage.getConfigPath(), dataDir, true);
    expect(validation.valid).toBe(true);
    expect(validation.errors).toEqual([]);

    // Reloading Storage from disk keeps pairing.method === "local" and validateAccessToken returns it.
    const reloaded = new Storage(dataDir);
    const device = reloaded.listDevices().find((item) => item.id === enrolled.deviceId);
    expect(device?.pairing?.method).toBe("local");
    const validated = reloaded.validateAccessToken(enrolled.accessToken);
    expect(validated.ok).toBe(true);
    if (validated.ok) {
      expect(validated.pairingMethod).toBe("local");
    }
  });

  it("refuses local devices over Tailscale / trusted-proxy forwarded requests (HTTP + WS + challenge/refresh)", async () => {
    const proxyDir = mkdtempSync(join(tmpdir(), "oppi-local-enroll-proxy-"));
    const proxyStorage = new Storage(proxyDir);
    proxyStorage.mutateConfig(() => ({
      port: 0,
      host: "127.0.0.1",
      tls: { mode: "disabled" },
      publicUrl: "https://mac.tailnet.ts.net",
      proxy: { trustedPeers: ["127.0.0.1/32"] },
    }));
    const proxyOwnerToken = proxyStorage.ensurePaired();

    const phoneKey = makeDeviceKey();
    const phone = proxyStorage.enrollViaPairing(proxyStorage.issuePairingToken(), {
      publicKey: phoneKey.publicKey,
      name: "iPhone",
    });
    if (!phone) throw new Error("phone enroll failed");

    const proxyServer = new Server(proxyStorage);
    await proxyServer.start();
    try {
      const baseUrl = `http://127.0.0.1:${proxyServer.port}`;
      const forwardedHeaders = {
        "X-Forwarded-Proto": "https",
        "X-Forwarded-Host": "mac.tailnet.ts.net",
        "X-Forwarded-For": "100.64.0.10",
        "Tailscale-User-Login": "owner@example.com",
      };

      const macKey = makeDeviceKey();
      const enrolledRes = await socketRequest(proxyServer.socketPath, "/auth/local-enroll", {
        method: "POST",
        token: proxyOwnerToken,
        body: { devicePublicKey: macKey.publicKey, deviceName: "Mac Studio" },
      });
      expect(enrolledRes.status).toBe(200);
      const mac = enrolledRes.body as { deviceId: string; accessToken: string };

      // Sanity: normal phone works through the trusted proxy.
      expect(
        (
          await plainHttpRequest(baseUrl, "/me", {
            token: phone.accessToken,
            headers: forwardedHeaders,
          })
        ).status,
      ).toBe(200);

      // Local device is refused through the trusted proxy on HTTP, WS, challenge, refresh, and local-enroll.
      expect(
        (
          await plainHttpRequest(baseUrl, "/me", {
            token: mac.accessToken,
            headers: forwardedHeaders,
          })
        ).status,
      ).toBe(401);
      expect(
        (
          await plainHttpRequest(baseUrl, "/auth/challenge", {
            method: "POST",
            body: { deviceId: mac.deviceId },
            headers: forwardedHeaders,
          })
        ).status,
      ).toBe(403);
      const socketChallengeForProxyRefresh = (
        (
          await socketRequest(proxyServer.socketPath, "/auth/challenge", {
            method: "POST",
            body: { deviceId: mac.deviceId },
          })
        ).body as { nonce: string }
      ).nonce;
      expect(
        (
          await plainHttpRequest(baseUrl, "/auth/refresh", {
            method: "POST",
            body: {
              deviceId: mac.deviceId,
              nonce: socketChallengeForProxyRefresh,
              signature: signChallenge(macKey.privateKey, socketChallengeForProxyRefresh),
            },
            headers: forwardedHeaders,
          })
        ).status,
      ).toBe(403);
      expect(
        (
          await plainHttpRequest(baseUrl, "/auth/local-enroll", {
            method: "POST",
            token: proxyOwnerToken,
            body: { devicePublicKey: macKey.publicKey, deviceName: "Mac Studio" },
            headers: forwardedHeaders,
          })
        ).status,
      ).toBe(403);

      const wsStatus = await new Promise<number>((resolve) => {
        const ws = new WebSocket(`ws://127.0.0.1:${proxyServer.port}/app/events/stream`, {
          headers: {
            Authorization: `Bearer ${mac.accessToken}`,
            ...forwardedHeaders,
          },
        });
        ws.once("open", () => {
          ws.terminate();
          resolve(101);
        });
        ws.once("unexpected-response", (_req, res) => {
          res.resume();
          resolve(res.statusCode ?? 0);
        });
        ws.once("error", () => resolve(0));
      });
      expect(wsStatus).toBe(401);
    } finally {
      await proxyServer.stop().catch(() => {});
      rmSync(proxyDir, { recursive: true, force: true });
    }
  });

  it("alerts other paired devices via DevicePairing with '(this Mac)' and 'enrolled on this Mac, no approval' on first local enrollment only", () => {
    const sent: Array<{ deviceId: string; title: string; body: string }> = [];
    const pairing = new DevicePairing({
      storage,
      push: {
        registrations: () =>
          storage
            .listDevices()
            .filter((d) => d.revokedAt === undefined)
            .map((d) => ({
              deviceId: d.id,
              keyId: "k1",
              publicKey: "pk",
              sendToken: "st",
              events: ["device_enrolled"],
              suites: ["x25519"],
              registeredAt: Date.now(),
            })),
        send: vi.fn(async (registration, notification) => {
          sent.push({
            deviceId: registration.deviceId,
            title: notification.title,
            body: notification.body,
          });
        }),
      },
    });

    const key = makeDeviceKey();
    const first = pairing.enrollLocal({ publicKey: key.publicKey, name: "Studio" });
    expect(first.kind).toBe("enrolled");
    if (first.kind !== "enrolled") return;
    expect(sent.length).toBeGreaterThan(0);
    expect(sent.every((item) => item.deviceId !== first.result.deviceId)).toBe(true);
    expect(sent[0]?.title).toBe("New Device Paired");
    expect(sent[0]?.body).toContain("Studio (this Mac)");
    expect(sent[0]?.body).toContain("enrolled on this Mac, no approval");

    const countBeforeReuse = sent.length;
    const second = pairing.enrollLocal({ publicKey: key.publicKey, name: "Studio" });
    expect(second.kind).toBe("reused");
    expect(sent.length).toBe(countBeforeReuse);
  });

  it("refuses a local device token in auth_renew over a network WebSocket", async () => {
    const key = makeDeviceKey();
    const enrollRes = await localReq("/auth/local-enroll", {
      method: "POST",
      token: ownerToken,
      body: { devicePublicKey: key.publicKey, deviceName: "Mac Auth Renew" },
    });
    expect(enrollRes.status).toBe(200);
    const localDevice = enrollRes.body as { deviceId: string; accessToken: string };

    // Connect a legitimate network WebSocket using the network device token.
    const ws = new WebSocket(`${httpsBaseUrl.replace(/^https:/, "wss:")}/app/events/stream`, {
      headers: { Authorization: `Bearer ${networkDeviceToken}` },
      rejectUnauthorized: false,
    });
    await new Promise<void>((resolve, reject) => {
      ws.once("open", () => resolve());
      ws.once("error", reject);
    });

    try {
      const reply = await new Promise<{ type: string; ok?: boolean; reason?: string }>(
        (resolve, reject) => {
          const timer = setTimeout(() => reject(new Error("timed out waiting for auth_renew_result")), 5_000);
          ws.on("message", (data) => {
            const parsed = JSON.parse(data.toString("utf8")) as {
              type: string;
              ok?: boolean;
              reason?: string;
            };
            if (parsed.type === "auth_renew_result") {
              clearTimeout(timer);
              resolve(parsed);
            }
          });
          ws.send(JSON.stringify({ type: "auth_renew", token: localDevice.accessToken }));
        },
      );
      expect(reply).toEqual({
        type: "auth_renew_result",
        ok: false,
        reason: "wrong_device",
      });
    } finally {
      ws.terminate();
    }
  });

  it("returns conflict before reuse when a public key appears on both a local and non-local device record", () => {
    const key = makeDeviceKey();
    const first = storage.enrollLocalDevice({ publicKey: key.publicKey, name: "Mac Conflict" });
    expect(first.kind).toBe("enrolled");

    // Simulate a legacy or tampered config where the same public key also exists as a non-local device.
    storage.mutateConfig((config) => ({
      authDevices: [
        ...(config.authDevices ?? []),
        {
          id: "dev_other_method",
          name: "Legacy Phone",
          publicKey: key.publicKey,
          scope: "device",
          createdAt: Date.now(),
          lastUsedAt: Date.now(),
          pairing: { method: "invite" },
        },
      ],
    }));

    const outcome = storage.enrollLocalDevice({ publicKey: key.publicKey, name: "Mac Conflict" });
    expect(outcome).toEqual({ kind: "conflict" });
  });
});
