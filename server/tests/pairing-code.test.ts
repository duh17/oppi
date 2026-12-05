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

import { DevicePairing } from "../src/device-pairing.js";
import { mintPairingCode } from "../src/invite.js";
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
  pairing = new DevicePairing({ storage });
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
