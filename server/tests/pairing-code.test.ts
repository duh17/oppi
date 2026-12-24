import { execFileSync } from "node:child_process";
import { generateKeyPairSync } from "node:crypto";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from "vitest";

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

import { DevicePairing } from "../src/shared/device-pairing.js";
import { mintPairingCode } from "../src/invite.js";
import { createLogger } from "../src/logger.js";
import { normalizePairingCode } from "../src/pairing-code.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { createIdentityRoutes } from "../src/routes/identity.js";
import type { RouteContext } from "../src/routes/types.js";
import { Storage } from "../src/storage.js";
import type { DevicePublicKey, ServerConfig, SignedInviteEnvelopeV3 } from "../src/types.js";
import { makeRequest, makeResponse } from "./harness/route-test-helpers.js";

function devicePublicKey(): DevicePublicKey {
  const { publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const jwk = publicKey.export({ format: "jwk" }) as { x: string; y: string };
  return { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y };
}

let dataDir: string;
let storage: Storage;
let pairing: DevicePairing;
let dispatch: ReturnType<typeof createIdentityRoutes>;
let stderr: string[];

beforeEach(() => {
  dataDir = mkdtempSync(join(tmpdir(), "oppi-pairing-code-"));
  storage = new Storage(dataDir);
  storage.ensurePaired();
  storage.mutateConfig(() => ({ publicUrl: "https://oppi.example.com" }));
  pairing = new DevicePairing({
    storage,
    log: createLogger({ base: { component: "device_pairing" } }),
  });
  dispatch = createIdentityRoutes(
    { storage, pairing } as unknown as RouteContext,
    createRouteHelpers(),
  );
  stderr = [];
  vi.spyOn(process.stderr, "write").mockImplementation((chunk) => {
    stderr.push(String(chunk));
    return true;
  });
});

afterEach(() => {
  pairing.dispose();
  vi.restoreAllMocks();
  rmSync(dataDir, { recursive: true, force: true });
});

function mint(opts: Parameters<typeof mintPairingCode>[3] = {}) {
  return mintPairingCode(
    storage,
    () => null,
    (host) => host,
    opts,
  );
}

async function call(
  path: string,
  body: unknown,
  ip = "198.51.100.7",
): Promise<{ status: number; body: Record<string, unknown> }> {
  const req = makeRequest(body);
  (req.socket as { remoteAddress?: string }).remoteAddress = ip;
  const res = makeResponse();
  expect(
    await dispatch({
      method: "POST",
      path,
      url: new URL(`https://oppi.example.com${path}`),
      req,
      res: res as never,
    }),
  ).toBe(true);
  return { status: res.statusCode, body: res.body ? JSON.parse(res.body) : {} };
}

function pairingTokenOf(invite: string): string {
  const envelope = JSON.parse(
    Buffer.from(invite, "base64url").toString("utf8"),
  ) as SignedInviteEnvelopeV3;
  const payload = JSON.parse(Buffer.from(envelope.signedPayload, "base64url").toString("utf8"));
  expect(payload).toMatchObject({ v: 3, host: "oppi.example.com", port: 443, scheme: "https" });
  return payload.pairingToken as string;
}

async function enrollWithCode(code: string, deviceName = "iPad") {
  const claimed = await call("/pair/code", { code });
  expect(claimed.status).toBe(200);
  return call("/pair", {
    pairingToken: pairingTokenOf(claimed.body.invite as string),
    devicePublicKey: devicePublicKey(),
    deviceName,
  });
}

const INVALID = { status: 404, body: { error: "invalid_code" } };

describe("pairing by code", () => {
  it("mints a grouped code, hands out the invite until enrollment, then refuses it", async () => {
    const minted = mint();
    expect(minted).toEqual({
      code: expect.stringMatching(
        /^[0-9A-HJKMNP-TV-Z]{4}-[0-9A-HJKMNP-TV-Z]{4}-[0-9A-HJKMNP-TV-Z]{4}$/,
      ),
      address: "oppi.example.com",
      expiresAt: expect.any(String),
      preapproved: false,
      maxUses: 1,
    });
    expect(JSON.stringify(storage.getConfig())).not.toContain(minted.code.replaceAll("-", ""));

    // As typed on a phone: lower case, spaces instead of dashes. A retry gets the same invite.
    const typed = minted.code.toLowerCase().replaceAll("-", " ");
    const first = await call("/pair/code", { code: typed });
    const retry = await call("/pair/code", { code: minted.code });
    expect(first.status).toBe(200);
    expect(retry.body).toEqual(first.body);
    // The same envelope an `oppi://connect` link carries.
    expect(pairingTokenOf(first.body.invite as string)).toMatch(/^pt_/);

    const enrolled = await call("/pair", {
      pairingToken: pairingTokenOf(first.body.invite as string),
      devicePublicKey: devicePublicKey(),
      deviceName: "iPad",
    });
    expect(enrolled.status).toBe(200);
    expect(storage.listDevices()[0]).toMatchObject({
      name: "iPad",
      pairing: { method: "code", source: "198.51.100.7" },
    });
    expect(await call("/pair/code", { code: minted.code })).toEqual(INVALID);
  });

  it("prints the address the claimed invite names: host, and :port only when it is not 443", async () => {
    for (const [publicUrl, address] of [
      ["https://oppi.example.com", "oppi.example.com"],
      ["https://oppi.example.com:8443", "oppi.example.com:8443"],
    ] as const) {
      storage.mutateConfig(() => ({ publicUrl }));
      const minted = mint();
      expect(minted.address).toBe(address);
      const claimed = await call("/pair/code", { code: minted.code });
      const envelope = JSON.parse(
        Buffer.from(claimed.body.invite as string, "base64url").toString("utf8"),
      ) as SignedInviteEnvelopeV3;
      const payload = JSON.parse(
        Buffer.from(envelope.signedPayload, "base64url").toString("utf8"),
      ) as { host: string; port: number };
      expect(payload.port === 443 ? payload.host : `${payload.host}:${payload.port}`).toBe(
        minted.address,
      );
    }
  });

  it("refuses a code on a self-signed server without publicUrl, and allows a manual one", () => {
    const withoutPublicUrl = (tls: NonNullable<ServerConfig["tls"]>) => {
      const bare = new Storage(join(dataDir, `bare-${tls.mode}`));
      bare.ensurePaired();
      bare.mutateConfig(() => ({ port: 7750, tls }));
      return bare;
    };
    const selfSigned = withoutPublicUrl({ mode: "self-signed" });
    const mintOn = (target: Storage) => mintPairingCode(target, () => "oppi.lan", (h) => h);
    expect(() => mintOn(selfSigned)).toThrow(/CA-trusted HTTPS origin/);
    expect(selfSigned.getConfig().pairingCode).toBeUndefined();

    selfSigned.mutateConfig(() => ({ publicUrl: "https://oppi.example.com" }));
    expect(mintOn(selfSigned).address).toBe("oppi.example.com");

    const certPath = join(dataDir, "manual.crt");
    const keyPath = join(dataDir, "manual.key");
    execFileSync(
      "openssl",
      ["req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes"]
        .concat(["-keyout", keyPath, "-out", certPath, "-days", "1", "-subj", "/CN=oppi.lan"]),
      { stdio: "ignore" },
    );
    const manual = mintOn(withoutPublicUrl({ mode: "manual", certPath, keyPath }));
    expect(manual.address).toBe("oppi.lan:7750");
  });

  it("keeps the code and the invite link in separate slots", async () => {
    const minted = mint();
    const inviteToken = storage.issuePairingToken();
    mint({ label: "ignored" }); // replaces the first code, not the invite
    expect(await call("/pair/code", { code: minted.code })).toEqual(INVALID);
    expect(storage.getConfig().pairingToken).toBe(inviteToken);

    const second = mint();
    const fromInvite = await call("/pair", {
      pairingToken: inviteToken,
      devicePublicKey: devicePublicKey(),
    });
    expect(fromInvite.status).toBe(200);
    expect((await call("/pair/code", { code: second.code })).status).toBe(200);
  });

  it("answers the same 404 for wrong, malformed, missing, expired, revoked, and rotated codes", async () => {
    const now = Date.now();
    const minted = mint({ ttlMs: 1_000 });
    const ips = ["203.0.113.1", "203.0.113.2", "203.0.113.3", "203.0.113.4"];
    expect(await call("/pair/code", { code: "0000-0000-0000" }, ips[0])).toEqual(INVALID);
    expect(await call("/pair/code", { code: "not a code" }, ips[0])).toEqual(INVALID);
    expect(await call("/pair/code", {}, ips[1])).toEqual(INVALID);
    vi.spyOn(Date, "now").mockReturnValue(now + 2_000);
    expect(await call("/pair/code", { code: minted.code }, ips[1])).toEqual(INVALID);
    vi.mocked(Date.now).mockRestore();

    const revoked = mint();
    expect(storage.clearPairingCode()).toBe(true);
    expect(await call("/pair/code", { code: revoked.code }, ips[2])).toEqual(INVALID);

    const rotated = mint();
    storage.rotateToken();
    expect(await call("/pair/code", { code: rotated.code }, ips[3])).toEqual(INVALID);
  });

  it("reads the Crockford look-alikes as digits", () => {
    expect(normalizePairingCode("oOiI-lL01 -abcd")).toBe("001111" + "01ABCD");
    expect(normalizePairingCode("ABCD-EFGH-JKMU")).toBeUndefined();
    expect(normalizePairingCode("ABCD-EFGH-JKM")).toBeUndefined();
  });

  it("locks a source out after five wrong codes, and caps every source at ten tries a minute", async () => {
    const minted = mint();
    for (let attempt = 0; attempt < 5; attempt += 1) {
      expect(await call("/pair/code", { code: "0000-0000-0000" }, "203.0.113.9")).toEqual(INVALID);
    }
    expect(await call("/pair/code", { code: minted.code }, "203.0.113.9")).toEqual({
      status: 429,
      body: { error: "Too many pairing attempts. Try again later." },
    });

    for (let attempt = 0; attempt < 10; attempt += 1) {
      expect((await call("/pair/code", { code: minted.code }, "203.0.113.10")).status).toBe(200);
    }
    expect((await call("/pair/code", { code: minted.code }, "203.0.113.10")).status).toBe(429);
    // Another source is unaffected, and nothing burned the code.
    expect((await call("/pair/code", { code: minted.code }, "203.0.113.11")).status).toBe(200);
  });

  it("enrolls a preapproved code without approval while another device is paired", async () => {
    storage.enrollViaPairing(storage.issuePairingToken(), {
      publicKey: devicePublicKey(),
      name: "iPhone",
    });
    const minted = mint({ ttlMs: 14 * 86_400_000, preapproved: true, label: "App Review" });
    expect(minted.preapproved).toBe(true);

    const enrolled = await enrollWithCode(minted.code, "Reviewer iPad");
    expect(enrolled.status).toBe(200);
    expect(enrolled.body.accessToken).toMatch(/^at_/);
    expect(storage.listDevices()[1]).toMatchObject({
      name: "App Review",
      pairing: {
        method: "code",
        source: "198.51.100.7",
        preapproved: true,
        label: "App Review",
        deviceName: "Reviewer iPad",
      },
    });
  });

  it("holds a long-lived code for approval when it is not preapproved, and uses it up", async () => {
    storage.enrollViaPairing(storage.issuePairingToken(), {
      publicKey: devicePublicKey(),
      name: "iPhone",
    });
    const minted = mint({ ttlMs: 14 * 86_400_000 });
    const pending = await enrollWithCode(minted.code);
    expect(pending.status).toBe(202);
    expect(pending.body.status).toBe("approval_required");
    expect(pairing.list()).toEqual([
      expect.objectContaining({ method: "code", deviceName: "iPad" }),
    ]);
    expect(storage.getConfig().pairingCode).toBeUndefined();
  });

  it("pairs N devices with --max-uses N, each with its own identity, and refuses the next", async () => {
    storage.enrollViaPairing(storage.issuePairingToken(), {
      publicKey: devicePublicKey(),
      name: "iPhone",
    });
    const minted = mint({ ttlMs: 7 * 86_400_000, preapproved: true, maxUses: 3, label: "Review" });
    expect(minted.maxUses).toBe(3);
    const token = pairingTokenOf(
      (await call("/pair/code", { code: minted.code })).body.invite as string,
    );

    const enrolled = [];
    for (const [index, ip] of ["203.0.113.21", "203.0.113.22", "203.0.113.23"].entries()) {
      const result = await call(
        "/pair",
        { pairingToken: token, devicePublicKey: devicePublicKey(), deviceName: `iPad ${index}` },
        ip,
      );
      expect(result.status).toBe(200);
      enrolled.push(result.body);
      expect(storage.getConfig().pairingCode?.usesLeft).toBe(2 - index || undefined);
    }
    const deviceIds = enrolled.map((body) => body.deviceId);
    expect(new Set(deviceIds).size).toBe(3);
    expect(new Set(enrolled.map((body) => body.accessToken)).size).toBe(3);
    expect(storage.listDevices().filter((d) => deviceIds.includes(d.id))).toEqual(
      [0, 1, 2].map((index) =>
        expect.objectContaining({
          name: "Review",
          pairing: expect.objectContaining({ preapproved: true, deviceName: `iPad ${index}` }),
        }),
      ),
    );

    expect(storage.getConfig().pairingCode).toBeUndefined();
    expect(await call("/pair/code", { code: minted.code })).toEqual(INVALID);
    const fourth = await call(
      "/pair",
      { pairingToken: token, devicePublicKey: devicePublicKey() },
      "203.0.113.24",
    );
    expect(fourth.status).toBe(401);
    expect(storage.listDevices()).toHaveLength(4);
  });

  it("never pairs more than N devices when they pair at once, even across processes", async () => {
    const minted = mint({ ttlMs: 60_000, preapproved: true, maxUses: 3 });
    const token = pairingTokenOf(
      (await call("/pair/code", { code: minted.code })).body.invite as string,
    );
    // A second Storage on the same data dir stands in for another process sharing config.json.
    const other = new Storage(dataDir);
    const otherPairing = new DevicePairing({ storage: other });
    const otherDispatch = createIdentityRoutes(
      { storage: other, pairing: otherPairing } as unknown as RouteContext,
      createRouteHelpers(),
    );
    const pairVia = async (target: typeof dispatch, ip: string) => {
      const req = makeRequest({ pairingToken: token, devicePublicKey: devicePublicKey() });
      (req.socket as { remoteAddress?: string }).remoteAddress = ip;
      const res = makeResponse();
      const path = "/pair";
      await target({
        method: "POST",
        path,
        url: new URL(`https://oppi.example.com${path}`),
        req,
        res: res as never,
      });
      return res.statusCode;
    };
    try {
      const statuses = await Promise.all(
        Array.from({ length: 8 }, (_, index) =>
          pairVia(index % 2 === 0 ? dispatch : otherDispatch, `203.0.113.${40 + index}`),
        ),
      );
      expect(statuses.filter((status) => status === 200)).toHaveLength(3);
      expect(statuses.filter((status) => status === 401)).toHaveLength(5);
      expect(new Storage(dataDir).listDevices()).toHaveLength(3);
      expect(new Storage(dataDir).getConfig().pairingCode).toBeUndefined();
    } finally {
      otherPairing.dispose();
    }
  });

  it("keeps a default code single use", async () => {
    const minted = mint();
    expect(minted.maxUses).toBe(1);
    expect(storage.getConfig().pairingCode).toMatchObject({ usesLeft: 1 });
    expect(storage.getConfig().pairingCode?.origin.maxUses).toBeUndefined();
    const token = pairingTokenOf(
      (await call("/pair/code", { code: minted.code })).body.invite as string,
    );
    const pair = (ip: string) =>
      call("/pair", { pairingToken: token, devicePublicKey: devicePublicKey() }, ip);
    expect((await pair("203.0.113.31")).status).toBe(200);
    expect((await pair("203.0.113.32")).status).toBe(401);
    expect(storage.listDevices()).toHaveLength(1);
  });

  it("stops a multi-use code at its expiry or revocation and keeps the devices it paired", async () => {
    const now = Date.now();
    const expiring = mint({ ttlMs: 60_000, preapproved: true, maxUses: 3 });
    const expiringToken = pairingTokenOf(
      (await call("/pair/code", { code: expiring.code })).body.invite as string,
    );
    const pair = (token: string, ip: string) =>
      call("/pair", { pairingToken: token, devicePublicKey: devicePublicKey() }, ip);
    expect((await pair(expiringToken, "203.0.113.51")).status).toBe(200);
    vi.spyOn(Date, "now").mockReturnValue(now + 61_000);
    expect(await call("/pair/code", { code: expiring.code }, "203.0.113.52")).toEqual(INVALID);
    expect((await pair(expiringToken, "203.0.113.53")).status).toBe(401);
    vi.mocked(Date.now).mockRestore();

    const revoked = mint({ ttlMs: 60_000, preapproved: true, maxUses: 3 });
    const revokedToken = pairingTokenOf(
      (await call("/pair/code", { code: revoked.code }, "203.0.113.54")).body.invite as string,
    );
    expect((await pair(revokedToken, "203.0.113.55")).status).toBe(200);
    expect(storage.clearPairingCode()).toBe(true);
    expect(await call("/pair/code", { code: revoked.code }, "203.0.113.56")).toEqual(INVALID);
    expect((await pair(revokedToken, "203.0.113.57")).status).toBe(401);

    const devices = storage.listDevices();
    expect(devices).toHaveLength(2);
    expect(devices.every((device) => device.revokedAt === undefined)).toBe(true);
  });

  it("refuses a use count outside 1 to 10 and drops a stored code whose count is malformed", () => {
    for (const maxUses of [0, 11, 1.5]) {
      expect(() => mint({ maxUses })).toThrow(/1 to 10/);
    }
    expect(storage.getConfig().pairingCode).toBeUndefined();
    mint({ maxUses: 10 });
    const slot = storage.getConfig().pairingCode!;
    expect(slot).toMatchObject({ usesLeft: 10, origin: { maxUses: 10 } });
    // A slot stored before codes had uses reads as single use.
    const { usesLeft: _left, ...legacy } = slot;
    const { maxUses: _max, ...legacyOrigin } = slot.origin;
    storage.mutateConfig(() => ({
      pairingCode: { ...legacy, origin: legacyOrigin } as typeof slot,
    }));
    const loaded = new Storage(dataDir).getConfig().pairingCode!;
    expect(loaded.usesLeft).toBe(1);
    expect(loaded.origin.maxUses).toBeUndefined();
    for (const malformed of [
      { ...slot, usesLeft: 11 },
      { ...slot, origin: { ...slot.origin, maxUses: 11 } },
      { ...slot, usesLeft: 3, origin: { ...slot.origin, maxUses: 2 } },
    ]) {
      storage.mutateConfig(() => ({ pairingCode: malformed }));
      expect(new Storage(dataDir).getConfig().pairingCode).toBeUndefined();
    }
  });

  it("clears a live code when a device it paired is revoked, so its holder cannot pair again", async () => {
    const older = mint({ ttlMs: 60_000, preapproved: true, maxUses: 3 });
    const olderToken = pairingTokenOf(
      (await call("/pair/code", { code: older.code })).body.invite as string,
    );
    const fromOlder = await call(
      "/pair",
      { pairingToken: olderToken, devicePublicKey: devicePublicKey() },
      "203.0.113.61",
    );
    expect(fromOlder.status).toBe(200);
    expect(storage.listDevices()[0]?.pairing?.codeId).toMatch(/^pc_/);

    // A device an earlier code paired leaves the current code alone.
    const current = mint({ ttlMs: 60_000, preapproved: true, maxUses: 3 });
    expect(storage.revokeDevice(fromOlder.body.deviceId as string)).toEqual({
      pairingCodeRevoked: false,
    });
    const token = pairingTokenOf(
      (await call("/pair/code", { code: current.code }, "203.0.113.62")).body.invite as string,
    );
    const keptKey = devicePublicKey();
    const paired = await call(
      "/pair",
      { pairingToken: token, devicePublicKey: keptKey },
      "203.0.113.63",
    );
    expect(paired.status).toBe(200);
    const other = await call(
      "/pair",
      { pairingToken: token, devicePublicKey: devicePublicKey() },
      "203.0.113.64",
    );
    expect(other.status).toBe(200);

    const revokeRes = makeResponse();
    const path = `/auth/devices/${paired.body.deviceId as string}`;
    await dispatch({
      method: "DELETE",
      path,
      url: new URL(`https://oppi.example.com${path}`),
      req: makeRequest(),
      res: revokeRes as never,
    });
    expect(JSON.parse(revokeRes.body)).toEqual({ ok: true, pairingCodeRevoked: true });
    expect(storage.getConfig().pairingCode).toBeUndefined();

    // Neither the code nor the saved invite pairs again, for the revoked key or a new one.
    expect(await call("/pair/code", { code: current.code }, "203.0.113.65")).toEqual(INVALID);
    for (const [key, ip] of [
      [keptKey, "203.0.113.66"],
      [devicePublicKey(), "203.0.113.67"],
    ] as const) {
      const again = await call("/pair", { pairingToken: token, devicePublicKey: key }, ip);
      expect(again.status).toBe(401);
    }
    // The other device the code paired stays paired.
    expect(
      storage.listDevices().find((device) => device.id === other.body.deviceId)?.revokedAt,
    ).toBeUndefined();
  });

  it("queues every device after the first for approval on a short code that is not preapproved", async () => {
    const minted = mint({ ttlMs: 60_000, maxUses: 3 });
    const token = pairingTokenOf((await call("/pair/code", { code: minted.code })).body.invite as string);
    const pair = (ip: string) =>
      call("/pair", { pairingToken: token, devicePublicKey: devicePublicKey() }, ip);
    // No device can approve the first one, so it pairs, as with any invite.
    expect((await pair("203.0.113.71")).status).toBe(200);
    const second = await pair("203.0.113.72");
    expect(second.status).toBe(202);
    expect(second.body.status).toBe("approval_required");
    expect(pairing.list()).toEqual([expect.objectContaining({ method: "code" })]);
    expect(storage.listDevices()).toHaveLength(1);
    expect(storage.getConfig().pairingCode?.usesLeft).toBe(1);
  });

  it("refuses a key the code already paired without spending a use or adding a record", async () => {
    const minted = mint({ ttlMs: 60_000, preapproved: true, maxUses: 3 });
    const token = pairingTokenOf((await call("/pair/code", { code: minted.code })).body.invite as string);
    const key = devicePublicKey();
    const first = await call("/pair", { pairingToken: token, devicePublicKey: key }, "203.0.113.81");
    expect(first.status).toBe(200);
    expect(storage.getConfig().pairingCode?.usesLeft).toBe(2);

    const replay = await call("/pair", { pairingToken: token, devicePublicKey: key }, "203.0.113.82");
    expect(replay).toEqual({
      status: 401,
      body: { error: "Invalid or expired pairing token" },
    });
    expect(storage.getConfig().pairingCode?.usesLeft).toBe(2);
    expect(storage.listDevices()).toHaveLength(1);
  });

  it("logs claims and refusals by source and never the code", async () => {
    const minted = mint({ label: "Alex" });
    await call("/pair/code", { code: "0000-0000-0000" });
    const enrolled = await enrollWithCode(minted.code.toLowerCase());
    expect(enrolled.status).toBe(200);

    const lines = stderr.join("").split("\n").filter(Boolean);
    const events = lines.map((line) => JSON.parse(line) as Record<string, unknown>);
    expect(events).toEqual(
      expect.arrayContaining([
        expect.objectContaining({
          event: "auth.code_refused",
          source: "peer:198.51.100.7",
          reason: "unknown",
        }),
        expect.objectContaining({
          event: "auth.code_claimed",
          source: "peer:198.51.100.7",
          label: "Alex",
        }),
        expect.objectContaining({ event: "auth.device_enrolled", method: "code", name: "Alex" }),
      ]),
    );
    const bare = minted.code.replaceAll("-", "");
    for (const line of lines) {
      expect(line.toUpperCase()).not.toContain(bare);
      expect(line.toUpperCase()).not.toContain(minted.code);
    }
  });
});
