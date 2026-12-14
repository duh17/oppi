/**
 * Relay API v1 behavior shared by every adapter (protocol/push/spec.md §3). Each adapter's
 * test file supplies a harness; adapter-only cases (clock control, a test App Attest root)
 * live next to the harness.
 */

import { randomBytes } from "node:crypto";
import { connect } from "node:net";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { DEFAULT_QUOTA_LIMITS } from "../../src/core/store.js";

export interface CapturedApnsRequest {
  host: string;
  path: string;
  headers: Record<string, string>;
  payload: string;
}

export interface ApnsAnswer {
  status: number;
  reason?: string;
}

export interface RelayHarness {
  url: string;
  apnsRequests: CapturedApnsRequest[];
  /** How the mock APNs answers; 200 by default. */
  respondApns(handler: (request: CapturedApnsRequest) => ApnsAnswer | Promise<ApnsAnswer>): void;
  /** Everything the relay persisted, as text: what its operator could read. */
  storageText(): Promise<string>;
  logs: string[];
  close(): Promise<void>;
}

export const APP_ID = "TESTTEAM01.dev.chenda.Oppi";
export const BUNDLE_ID = "dev.chenda.Oppi";

let addressCounter = 0;
/** A distinct client address per call keeps the per-address limits out of unrelated tests. */
export function nextAddress(): string {
  addressCounter += 1;
  return `198.51.100.${addressCounter % 250}:${addressCounter}`;
}

export async function call(
  harness: RelayHarness,
  method: string,
  path: string,
  options: { body?: unknown; rawBody?: string; bearer?: string; headers?: Record<string, string>; address?: string } = {},
): Promise<{ status: number; json: Record<string, unknown>; headers: Headers }> {
  const address = options.address ?? nextAddress();
  const response = await fetch(`${harness.url}${path}`, {
    method,
    headers: {
      "x-forwarded-for": address,
      "cf-connecting-ip": address,
      ...(options.bearer ? { authorization: `Bearer ${options.bearer}` } : {}),
      ...(options.body !== undefined || options.rawBody !== undefined
        ? { "content-type": "application/json" }
        : {}),
      ...options.headers,
    },
    ...(options.rawBody !== undefined
      ? { body: options.rawBody }
      : options.body !== undefined
        ? { body: JSON.stringify(options.body) }
        : {}),
  });
  const text = await response.text();
  return {
    status: response.status,
    json: text ? (JSON.parse(text) as Record<string, unknown>) : {},
    headers: response.headers,
  };
}

export function fakeEnvelope(suite = 0x02, length = 641): string {
  const bytes = randomBytes(length);
  bytes[0] = suite;
  return bytes.toString("base64url");
}

export const APNS_TOKEN = "a".repeat(64);

export async function registerUnattested(
  harness: RelayHarness,
  environment: "sandbox" | "production" = "sandbox",
  apnsToken = APNS_TOKEN,
): Promise<{ registrationId: string; registrationSecret: string }> {
  const address = nextAddress();
  const challenge = await call(harness, "POST", "/v1/challenge", { address });
  const registration = await call(harness, "POST", "/v1/registrations", {
    address,
    body: { challenge: challenge.json.challenge, apnsToken, environment, attestation: null },
  });
  expect(registration.status).toBe(201);
  return registration.json as { registrationId: string; registrationSecret: string };
}

export async function mintSendToken(
  harness: RelayHarness,
  registration: { registrationId: string; registrationSecret: string },
): Promise<string> {
  const response = await call(harness, "POST", `/v1/registrations/${registration.registrationId}/permissions`, {
    bearer: registration.registrationSecret,
    body: {},
  });
  expect(response.status).toBe(201);
  return response.json.sendToken as string;
}

export const SLOT = "S".repeat(22);
export const START_TOKEN = "5".repeat(160);
export const ACTIVITY_TOKEN = "e".repeat(160);

/** The phone's entry for one server's card, naming the permission that may drive it. */
export function card(
  sendToken: string,
  options: { token?: string | null; dismissed?: boolean; slot?: string } = {},
): { permissionId: string; slot: string; token: string | null; dismissed: boolean } {
  return {
    permissionId: sendToken.split(".")[2] ?? "",
    slot: options.slot ?? SLOT,
    token: options.token ?? null,
    dismissed: options.dismissed ?? false,
  };
}

export async function putLiveActivity(
  harness: RelayHarness,
  registration: { registrationId: string; registrationSecret: string },
  body: unknown,
): Promise<number> {
  return (
    await call(harness, "PUT", `/v1/registrations/${registration.registrationId}/live-activity`, {
      bearer: registration.registrationSecret,
      body,
    })
  ).status;
}

export function liveActivity(
  harness: RelayHarness,
  sendToken: string,
  body: Record<string, unknown>,
): ReturnType<typeof call> {
  return call(harness, "POST", "/v1/live-activity", { bearer: sendToken, body });
}

/** A phone with a start token that lists one server's permission for the card `SLOT`. */
export async function liveActivityPhone(
  harness: RelayHarness,
  apnsToken = APNS_TOKEN,
): Promise<{ registration: { registrationId: string; registrationSecret: string }; sendToken: string }> {
  const registration = await registerUnattested(harness, "sandbox", apnsToken);
  const sendToken = await mintSendToken(harness, registration);
  expect(await putLiveActivity(harness, registration, { startToken: START_TOKEN, activities: [card(sendToken)] })).toBe(204);
  return { registration, sendToken };
}

export function defineRelaySuite(name: string, start: () => Promise<RelayHarness>): void {
  describe(`relay API v1 (${name})`, () => {
    let harness: RelayHarness;

    beforeEach(async () => {
      harness = await start();
    });
    afterEach(async () => {
      await harness.close();
    });

    it("reports its API version", async () => {
      expect(await call(harness, "GET", "/v1/version")).toMatchObject({ status: 200, json: { api: 1 } });
    });

    it("accepts a challenge it made until it expires, and no altered or made-up one", async () => {
      const issued = await call(harness, "POST", "/v1/challenge");
      const challenge = issued.json.challenge as string;
      expect(challenge).toMatch(/^[A-Za-z0-9_-]{43}$/);
      expect(issued.json.expiresAt).toBeGreaterThan(Date.now() + 290_000);
      const register = (value: string, apnsToken = APNS_TOKEN) =>
        call(harness, "POST", "/v1/registrations", {
          body: { challenge: value, apnsToken, environment: "sandbox", attestation: null },
        });
      expect((await register(challenge)).status).toBe(201);
      // Not single use: the relay keeps no record of it (spec \u00a73.1).
      expect((await register(challenge, "b".repeat(64))).status).toBe(201);

      const altered = (index: number) => {
        const bytes = Buffer.from(challenge, "base64url");
        bytes[index]! ^= 0x01;
        return bytes.toString("base64url");
      };
      // Expiry (a later one), nonce, and tag each count.
      for (const value of [altered(0), altered(5), altered(10), altered(31), "x".repeat(43), challenge.slice(0, 42), `${challenge}AA`]) {
        expect(await register(value), value).toMatchObject({ status: 400, json: { error: "challenge_invalid" } });
      }
    });

    it("refuses a production registration without App Attest", async () => {
      const address = nextAddress();
      const challenge = (await call(harness, "POST", "/v1/challenge", { address })).json.challenge;
      const body = { challenge, apnsToken: APNS_TOKEN, environment: "production", attestation: null };
      expect(await call(harness, "POST", "/v1/registrations", { address, body })).toMatchObject({
        status: 401,
        json: { error: "attestation_required" },
      });
      // The refusal spends no challenge, and the same phone may still register in sandbox.
      expect(
        (await call(harness, "POST", "/v1/registrations", { address, body: { ...body, environment: "sandbox" } }))
          .status,
      ).toBe(201);
    });

    it("registers a sandbox device without App Attest with the lower daily limit", async () => {
      const address = nextAddress();
      const challenge = (await call(harness, "POST", "/v1/challenge", { address })).json.challenge;
      const response = await call(harness, "POST", "/v1/registrations", {
        address,
        body: { challenge, apnsToken: APNS_TOKEN, environment: "sandbox", attestation: null },
      });
      expect(response.status).toBe(201);
      expect(response.json).toMatchObject({
        attested: false,
        limits: { pushesPerDay: DEFAULT_QUOTA_LIMITS.unattestedPerDay },
      });
      expect(response.json.registrationId).toMatch(/^r_[A-Za-z0-9_-]{22}$/);
      expect(response.json.registrationSecret).toMatch(/^[A-Za-z0-9_-]{43}$/);
    });

    it("rejects unknown fields, malformed tokens, and oversized bodies", async () => {
      const challenge = (await call(harness, "POST", "/v1/challenge")).json.challenge;
      const base = { challenge, apnsToken: APNS_TOKEN, environment: "sandbox", attestation: null };
      expect((await call(harness, "POST", "/v1/registrations", { body: { ...base, extra: 1 } })).json.error).toBe(
        "unknown_field",
      );
      expect(
        (await call(harness, "POST", "/v1/registrations", { body: { ...base, apnsToken: "XYZ" } })).json.error,
      ).toBe("bad_request");
      expect(
        (await call(harness, "POST", "/v1/registrations", { rawBody: JSON.stringify({ ...base, pad: "x".repeat(9000) }) }))
          .status,
      ).toBe(413);
    });

    it("refuses a body without a length once it passes 8 KiB, without reading the rest", async () => {
      // Chunked, no Content-Length, and the final chunk never comes: only a capped read can
      // answer. A raw socket, so nothing keeps uploading after the answer.
      const { hostname, port } = new URL(harness.url);
      const address = nextAddress();
      const socket = connect(Number(port), hostname);
      try {
        const head = await new Promise<string>((resolve, reject) => {
          let received = "";
          socket.on("data", (data: Buffer) => {
            received += data.toString("latin1");
            if (received.includes("\r\n\r\n")) resolve(received);
          });
          socket.on("error", reject);
          const chunk = " ".repeat(1024);
          socket.write(
            `POST /v1/push HTTP/1.1\r\nHost: ${hostname}\r\nContent-Type: application/json\r\n` +
              `X-Forwarded-For: ${address}\r\nCF-Connecting-IP: ${address}\r\n` +
              `Transfer-Encoding: chunked\r\n\r\n` +
              // Past the Node adapter's 16 KiB read limit as well as the 8 KiB body cap.
              `${chunk.length.toString(16)}\r\n${chunk}\r\n`.repeat(24),
          );
        });
        expect(head).toMatch(/^HTTP\/1\.1 413 /);
      } finally {
        socket.destroy();
      }
    });

    it("mints send permissions only with the registration secret, up to 16", async () => {
      const registration = await registerUnattested(harness);
      const path = `/v1/registrations/${registration.registrationId}/permissions`;
      expect((await call(harness, "POST", path, { body: {} })).status).toBe(401);
      expect((await call(harness, "POST", path, { body: {}, bearer: "wrong" })).status).toBe(401);
      expect(
        (await call(harness, "POST", `/v1/registrations/r_${"A".repeat(22)}/permissions`, { body: {}, bearer: "x" }))
          .status,
      ).toBe(410);

      const tokens = [];
      for (let index = 0; index < 16; index += 1) tokens.push(await mintSendToken(harness, registration));
      expect(new Set(tokens).size).toBe(16);
      expect(tokens[0]).toMatch(
        new RegExp(`^osp1\\.${registration.registrationId}\\.p_[A-Za-z0-9_-]{22}\\.[A-Za-z0-9_-]{43}$`),
      );
      expect(await call(harness, "POST", path, { body: {}, bearer: registration.registrationSecret })).toMatchObject({
        status: 409,
        json: { error: "too_many_permissions" },
      });
    });

    it("sends the fixed APNs template around the envelope", async () => {
      const registration = await registerUnattested(harness);
      const sendToken = await mintSendToken(harness, registration);
      const envelope = fakeEnvelope();
      const before = Math.floor(Date.now() / 1000);
      const response = await call(harness, "POST", "/v1/push", {
        bearer: sendToken,
        body: { envelope, collapseId: "c".repeat(22), ttl: 600 },
      });

      expect(response).toMatchObject({ status: 200, json: { ok: true } });
      expect(harness.apnsRequests).toHaveLength(1);
      const [sent] = harness.apnsRequests;
      expect(sent?.host).toBe("api.sandbox.push.apple.com");
      expect(sent?.path).toBe(`/3/device/${APNS_TOKEN}`);
      expect(sent?.headers).toMatchObject({
        "apns-push-type": "alert",
        "apns-priority": "10",
        "apns-topic": BUNDLE_ID,
        "apns-collapse-id": "c".repeat(22),
      });
      const expiration = Number(sent?.headers["apns-expiration"]);
      expect(expiration).toBeGreaterThanOrEqual(before + 600);
      expect(expiration).toBeLessThanOrEqual(before + 602);
      expect(JSON.parse(sent?.payload ?? "{}")).toEqual({
        aps: { alert: { title: "Oppi", body: "You have a new notification." }, "mutable-content": 1 },
        e: envelope,
      });
    });

    it("routes sandbox registrations to the sandbox host with the default TTL", async () => {
      const registration = await registerUnattested(harness, "sandbox");
      const sendToken = await mintSendToken(harness, registration);
      expect((await call(harness, "POST", "/v1/push", { bearer: sendToken, body: { envelope: fakeEnvelope() } })).status).toBe(200);
      const [sent] = harness.apnsRequests;
      expect(sent?.host).toBe("api.sandbox.push.apple.com");
      expect(sent?.headers).not.toHaveProperty("apns-collapse-id");
      expect(Number(sent?.headers["apns-expiration"])).toBeGreaterThanOrEqual(Math.floor(Date.now() / 1000) + 3590);
    });

    it("relays each suite's envelope at that suite's length", async () => {
      // 0x01 was sealed before the server moved to AES-256-GCM and must still reach the phone;
      // 0x03 is the X-Wing suite, whose push body (collapse ID and TTL included) is the largest.
      const sendToken = await mintSendToken(harness, await registerUnattested(harness));
      for (const [suite, length] of [[0x01, 641], [0x02, 641], [0x03, 1729]] as const) {
        const envelope = fakeEnvelope(suite, length);
        const response = await call(harness, "POST", "/v1/push", {
          bearer: sendToken,
          body: { envelope, collapseId: "c".repeat(22), ttl: 3600 },
        });
        expect(response, `suite ${suite}`).toMatchObject({ status: 200, json: { ok: true } });
        expect(JSON.parse(harness.apnsRequests.at(-1)?.payload ?? "{}").e).toBe(envelope);
      }
      expect(harness.apnsRequests).toHaveLength(3);
    });

    it("refuses an envelope at another suite's length, of an unknown suite, or not base64url", async () => {
      const sendToken = await mintSendToken(harness, await registerUnattested(harness));
      const push = (envelope: string) => call(harness, "POST", "/v1/push", { bearer: sendToken, body: { envelope } });
      const size = { status: 413, json: { error: "envelope_size" } };
      const bad = { status: 400, json: { error: "bad_envelope" } };
      // A known suite byte at the other suite's length.
      for (const [suite, length] of [[0x01, 1729], [0x02, 1729], [0x03, 641]] as const) {
        expect(await push(fakeEnvelope(suite, length)), `suite ${suite}, ${length} bytes`).toMatchObject(size);
      }
      // A string no suite has the length of: one byte either side of each, empty, and an unknown
      // suite byte too (length is checked first).
      for (const [suite, length] of [[0x02, 640], [0x02, 642], [0x03, 1728], [0x03, 1730], [0x04, 700]] as const) {
        expect(await push(fakeEnvelope(suite, length)), `suite ${suite}, ${length} bytes`).toMatchObject(size);
      }
      expect(await push("")).toMatchObject(size);
      // A suite byte the relay does not know, at either length.
      for (const suite of [0x00, 0x04, 0xff]) {
        for (const length of [641, 1729]) {
          expect(await push(fakeEnvelope(suite, length)), `suite ${suite}, ${length} bytes`).toMatchObject(bad);
        }
      }
      // The right number of characters, but not all base64url.
      expect(await push(`+${fakeEnvelope(0x02, 641).slice(1)}`)).toMatchObject(bad);
      expect(await push(`${fakeEnvelope(0x03, 1729).slice(0, -1)}=`)).toMatchObject(bad);
      expect(harness.apnsRequests).toHaveLength(0);
    });

    it("accepts only known fields", async () => {
      const sendToken = await mintSendToken(harness, await registerUnattested(harness));
      const push = (body: unknown) => call(harness, "POST", "/v1/push", { bearer: sendToken, body });
      expect((await push({ envelope: fakeEnvelope(), title: "plaintext" })).json.error).toBe("unknown_field");
      expect((await push({ envelope: fakeEnvelope(), ttl: 3601 })).status).toBe(400);
      expect((await push({ envelope: fakeEnvelope(), collapseId: "session-1" })).status).toBe(400);
      expect(harness.apnsRequests).toHaveLength(0);
    });

    it("answers 401 for a missing or malformed send token and 410 for an unknown one", async () => {
      const body = { envelope: fakeEnvelope() };
      expect((await call(harness, "POST", "/v1/push", { body })).status).toBe(401);
      expect((await call(harness, "POST", "/v1/push", { body, bearer: "osp1.nope" })).status).toBe(401);
      const unknown = `osp1.r_${"A".repeat(22)}.p_${"B".repeat(22)}.${"C".repeat(43)}`;
      expect(await call(harness, "POST", "/v1/push", { body, bearer: unknown })).toMatchObject({
        status: 410,
        json: { error: "gone" },
      });
      const registration = await registerUnattested(harness);
      const real = await mintSendToken(harness, registration);
      const wrongSecret = `${real.slice(0, real.lastIndexOf("."))}.${"D".repeat(43)}`;
      expect((await call(harness, "POST", "/v1/push", { body, bearer: wrongSecret })).status).toBe(410);
    });

    it.each([
      [410, "Unregistered"],
      [400, "BadDeviceToken"],
      [400, "DeviceTokenNotForTopic"],
    ])("forgets the registration when APNs answers %i %s", async (status, reason) => {
      const registration = await registerUnattested(harness);
      const sendToken = await mintSendToken(harness, registration);
      harness.respondApns(() => ({ status, reason }));
      expect(await call(harness, "POST", "/v1/push", { bearer: sendToken, body: { envelope: fakeEnvelope() } })).toMatchObject({
        status: 410,
        json: { error: "gone" },
      });
      harness.respondApns(() => ({ status: 200 }));
      expect((await call(harness, "POST", "/v1/push", { bearer: sendToken, body: { envelope: fakeEnvelope() } })).status).toBe(410);
      expect(
        (await call(harness, "POST", `/v1/registrations/${registration.registrationId}/permissions`, {
          bearer: registration.registrationSecret,
          body: {},
        })).status,
      ).toBe(410);
    });

    it.each([
      [500, "InternalServerError"],
      [429, "TooManyRequests"],
      [403, "InvalidProviderToken"],
    ])("answers 502 and keeps the registration when APNs answers %i", async (status, reason) => {
      const sendToken = await mintSendToken(harness, await registerUnattested(harness));
      harness.respondApns(() => ({ status, reason }));
      const push = () => call(harness, "POST", "/v1/push", { bearer: sendToken, body: { envelope: fakeEnvelope() } });
      expect(await push()).toMatchObject({ status: 502, json: { error: "apns_unavailable" } });
      harness.respondApns(() => ({ status: 200 }));
      expect((await push()).status).toBe(200);
    });

    it("keeps one registration per APNs token, carrying its counts to the new one", async () => {
      const first = await mintSendToken(harness, await registerUnattested(harness));
      const push = (sendToken: string) =>
        call(harness, "POST", "/v1/push", { bearer: sendToken, body: { envelope: fakeEnvelope() } });
      for (let index = 0; index < 6; index += 1) expect((await push(first)).status).toBe(200);

      const second = await mintSendToken(harness, await registerUnattested(harness));
      // The earlier registration and its send tokens are gone.
      expect((await push(first)).status).toBe(410);
      // Registering again did not reset the minute's count: 6 + 4 reaches the limit.
      for (let index = 0; index < DEFAULT_QUOTA_LIMITS.perMinute - 6; index += 1) {
        expect((await push(second)).status).toBe(200);
      }
      expect((await push(second)).status).toBe(429);

      // A different phone's token is its own registration.
      const other = await mintSendToken(harness, await registerUnattested(harness, "sandbox", "b".repeat(64)));
      expect((await push(other)).status).toBe(200);
    });

    it("limits a registration's pushes per minute with Retry-After", async () => {
      const perMinute = DEFAULT_QUOTA_LIMITS.perMinute;
      const sendToken = await mintSendToken(harness, await registerUnattested(harness));
      for (let index = 0; index < perMinute; index += 1) {
        expect((await call(harness, "POST", "/v1/push", { bearer: sendToken, body: { envelope: fakeEnvelope() } })).status).toBe(200);
      }
      const limited = await call(harness, "POST", "/v1/push", { bearer: sendToken, body: { envelope: fakeEnvelope() } });
      expect(limited).toMatchObject({ status: 429, json: { error: "quota_exceeded" } });
      const retryAfter = Number(limited.headers.get("retry-after"));
      expect(retryAfter).toBeGreaterThanOrEqual(1);
      expect(retryAfter).toBeLessThanOrEqual(60);
      expect(harness.apnsRequests).toHaveLength(perMinute);
    });

    it("lets a server release its own permission, idempotently", async () => {
      const registration = await registerUnattested(harness);
      const kept = await mintSendToken(harness, registration);
      const released = await mintSendToken(harness, registration);
      expect((await call(harness, "DELETE", "/v1/permission", { bearer: released })).status).toBe(204);
      expect((await call(harness, "DELETE", "/v1/permission", { bearer: released })).status).toBe(204);
      expect((await call(harness, "POST", "/v1/push", { bearer: released, body: { envelope: fakeEnvelope() } })).status).toBe(410);
      expect((await call(harness, "POST", "/v1/push", { bearer: kept, body: { envelope: fakeEnvelope() } })).status).toBe(200);
    });

    it("lets the app revoke one permission or the whole registration", async () => {
      const registration = await registerUnattested(harness);
      const first = await mintSendToken(harness, registration);
      const second = await mintSendToken(harness, registration);
      const permissionId = first.split(".")[2];
      expect(
        (await call(harness, "DELETE", `/v1/registrations/${registration.registrationId}/permissions/${permissionId}`, {
          bearer: registration.registrationSecret,
        })).status,
      ).toBe(204);
      expect((await call(harness, "POST", "/v1/push", { bearer: first, body: { envelope: fakeEnvelope() } })).status).toBe(410);
      expect((await call(harness, "POST", "/v1/push", { bearer: second, body: { envelope: fakeEnvelope() } })).status).toBe(200);

      expect(
        (await call(harness, "DELETE", `/v1/registrations/${registration.registrationId}`, { bearer: "wrong" })).status,
      ).toBe(401);
      expect(
        (await call(harness, "DELETE", `/v1/registrations/${registration.registrationId}`, {
          bearer: registration.registrationSecret,
        })).status,
      ).toBe(204);
      expect((await call(harness, "POST", "/v1/push", { bearer: second, body: { envelope: fakeEnvelope() } })).status).toBe(410);
    });

    it("starts, updates, and ends a Live Activity from the fixed template", async () => {
      const { registration, sendToken } = await liveActivityPhone(harness);
      const before = Math.floor(Date.now() / 1000);
      const timestampOf = (index: number) =>
        (JSON.parse(harness.apnsRequests[index]?.payload ?? "{}") as { aps: { timestamp: number } }).aps.timestamp;

      expect(await liveActivity(harness, sendToken, { event: "start", running: 3, needsYou: 1 })).toMatchObject({
        status: 200,
        json: { ok: true },
      });
      const [start] = harness.apnsRequests;
      expect(start?.host).toBe("api.sandbox.push.apple.com");
      expect(start?.path).toBe(`/3/device/${START_TOKEN}`);
      expect(start?.headers).toMatchObject({
        "apns-push-type": "liveactivity",
        "apns-topic": `${BUNDLE_ID}.push-type.liveactivity`,
        "apns-priority": "10",
      });
      expect(start?.headers).not.toHaveProperty("apns-collapse-id");
      // The relay stamps the event's time.
      const timestamp = timestampOf(0);
      expect(timestamp).toBeGreaterThanOrEqual(before);
      expect(timestamp).toBeLessThanOrEqual(Math.floor(Date.now() / 1000));
      expect(JSON.parse(start?.payload ?? "{}")).toEqual({
        aps: {
          timestamp,
          event: "start",
          "content-state": { running: 3, needsYou: 1 },
          // Among the phone's cards, one with something waiting on the person leads.
          "relevance-score": 100,
          "attributes-type": "OppiActivityAttributes",
          attributes: { slot: SLOT },
          "input-push-token": 1,
          alert: { title: "Oppi", body: "Agents are working." },
        },
      });

      // No update token until the phone reports the started activity's.
      expect(await liveActivity(harness, sendToken, { event: "update", running: 2, needsYou: 1 })).toMatchObject({
        status: 409,
        json: { error: "no_activity" },
      });
      expect(
        await putLiveActivity(harness, registration, {
          startToken: START_TOKEN,
          activities: [card(sendToken, { token: ACTIVITY_TOKEN })],
        }),
      ).toBe(204);

      expect((await liveActivity(harness, sendToken, { event: "update", running: 2, needsYou: 0 })).status).toBe(200);
      const update = harness.apnsRequests[1];
      expect(update?.path).toBe(`/3/device/${ACTIVITY_TOKEN}`);
      expect(update?.headers["apns-priority"]).toBe("5");
      expect(timestampOf(1)).toBeGreaterThan(timestamp);
      expect(JSON.parse(update?.payload ?? "{}")).toEqual({
        aps: {
          timestamp: timestampOf(1),
          event: "update",
          "content-state": { running: 2, needsYou: 0 },
          "relevance-score": 50,
        },
      });

      expect((await liveActivity(harness, sendToken, { event: "end", running: 0, needsYou: 0 })).status).toBe(200);
      const end = harness.apnsRequests[2];
      expect(end?.path).toBe(`/3/device/${ACTIVITY_TOKEN}`);
      expect(end?.headers["apns-priority"]).toBe("10");
      expect(timestampOf(2)).toBeGreaterThan(timestampOf(1));
      expect(JSON.parse(end?.payload ?? "{}")).toEqual({
        aps: {
          timestamp: timestampOf(2),
          event: "end",
          "content-state": { running: 0, needsYou: 0 },
          "dismissal-date": timestampOf(2) + 30,
        },
      });
      // The ended activity takes no more updates.
      expect((await liveActivity(harness, sendToken, { event: "update", running: 1, needsYou: 0 })).status).toBe(409);
      expect(harness.apnsRequests).toHaveLength(3);
    });

    it("accepts only the fixed Live Activity schema", async () => {
      const { sendToken } = await liveActivityPhone(harness);
      const send = (body: Record<string, unknown>) => liveActivity(harness, sendToken, body);
      for (const body of [
        { event: "pause", running: 1, needsYou: 0 },
        { event: "start", running: 100, needsYou: 0 },
        { event: "start", running: -1, needsYou: 2 },
        { event: "start", running: 1.5, needsYou: 0 },
        { event: "start", running: "1", needsYou: 0 },
        { event: "start", running: 1 },
        { event: "start", running: 0, needsYou: 0 },
        { event: "update", running: 0, needsYou: 0 },
        { event: "update", running: 0, needsYou: 0, finished: 0 },
        { event: "end", running: 1, needsYou: 0 },
        // Only an update may show nothing but what finished.
        { event: "start", running: 0, needsYou: 0, finished: 2 },
        { event: "start", running: 1, needsYou: 0, finished: 100 },
        { event: "update", running: 1, needsYou: 0, since: 1_000 },
        { event: "update", running: 1, needsYou: 0, since: 1_800_000_000.5 },
        { event: "update", running: 1, needsYou: 0, urgent: 1 },
        { event: "update", running: 1, needsYou: 0, staleAfter: 30 },
        { event: "update", running: 1, needsYou: 0, staleAfter: 8 * 3600 + 1 },
        // A top line names what waits on the person: never without a needs-you count.
        { event: "update", running: 1, needsYou: 0, top: fakeEnvelope() },
        { event: "end", running: 0, needsYou: 0, top: fakeEnvelope() },
        { event: "update", running: 0, needsYou: 1, top: 7 },
      ]) {
        expect((await send(body)).json.error, JSON.stringify(body)).toBe("bad_request");
      }
      // The relay stamps the time itself: a server-sent timestamp is an unknown field.
      for (const extra of [
        { alert: { title: "Approve the deploy" } },
        { title: "x" },
        { slot: SLOT },
        { priority: 10 },
        { timestamp: Math.floor(Date.now() / 1000) },
      ]) {
        const response = await send({ event: "start", running: 1, needsYou: 0, ...extra });
        expect(response).toMatchObject({ status: 400, json: { error: "unknown_field" } });
      }
      // The top line is an envelope's shape and nothing else: text never reaches APNs.
      expect((await send({ event: "update", running: 0, needsYou: 1, top: "Approve the deploy" })).json.error).toBe(
        "envelope_size",
      );
      expect((await send({ event: "update", running: 0, needsYou: 1, top: fakeEnvelope(0x07) })).json.error).toBe(
        "bad_envelope",
      );
      expect(harness.apnsRequests).toHaveLength(0);
      expect((await call(harness, "POST", "/v1/live-activity", { body: { event: "end", running: 0, needsYou: 0 } })).status).toBe(401);
    });

    it("carries the card's finished count, timer, sealed top line, and stale date, urgent at priority 10", async () => {
      const { registration, sendToken } = await liveActivityPhone(harness);
      expect(
        await putLiveActivity(harness, registration, {
          startToken: START_TOKEN,
          activities: [card(sendToken, { token: ACTIVITY_TOKEN })],
        }),
      ).toBe(204);
      const top = fakeEnvelope();
      const payload = (index: number) =>
        JSON.parse(harness.apnsRequests[index]?.payload ?? "{}") as { aps: Record<string, unknown> };

      // Something started waiting on the person: the card moves at once, but never alerts.
      expect(
        (
          await liveActivity(harness, sendToken, {
            event: "update",
            running: 2,
            needsYou: 1,
            finished: 3,
            since: 1_800_000_000,
            top,
            urgent: true,
            staleAfter: 3600,
          })
        ).status,
      ).toBe(200);
      expect(harness.apnsRequests[0]?.headers["apns-priority"]).toBe("10");
      const urgent = payload(0).aps;
      expect(urgent).toEqual({
        timestamp: urgent.timestamp,
        event: "update",
        "content-state": { running: 2, needsYou: 1, finished: 3, since: 1_800_000_000, top },
        "stale-date": (urgent.timestamp as number) + 3600,
        "relevance-score": 100,
      });

      // All done: an update may show only what finished, at the routine priority.
      expect(
        (await liveActivity(harness, sendToken, { event: "update", running: 0, needsYou: 0, finished: 4, urgent: false }))
          .status,
      ).toBe(200);
      expect(harness.apnsRequests[1]?.headers["apns-priority"]).toBe("5");
      expect(payload(1).aps["content-state"]).toEqual({ running: 0, needsYou: 0, finished: 4 });

      expect((await liveActivity(harness, sendToken, { event: "end", running: 0, needsYou: 0, finished: 4 })).status).toBe(
        200,
      );
      const end = payload(2).aps;
      expect(end["content-state"]).toEqual({ running: 0, needsYou: 0, finished: 4 });
      expect(end).not.toHaveProperty("stale-date");
      expect(end).not.toHaveProperty("alert");
    });

    it("answers 409 without charging when there is no token to push to", async () => {
      const registration = await registerUnattested(harness);
      const sendToken = await mintSendToken(harness, registration);
      // The phone has sent no Live Activity state yet.
      expect((await liveActivity(harness, sendToken, { event: "start", running: 1, needsYou: 0 })).json.error).toBe("no_activity");
      // A card listed, but no start token or update token.
      expect(await putLiveActivity(harness, registration, { startToken: null, activities: [card(sendToken)] })).toBe(204);
      for (const event of ["start", "update"]) {
        expect((await liveActivity(harness, sendToken, { event, running: 1, needsYou: 0 })).status).toBe(409);
      }
      expect((await liveActivity(harness, sendToken, { event: "end", running: 0, needsYou: 0 })).status).toBe(409);
      expect(harness.apnsRequests).toHaveLength(0);

      // None of those spent the Live Activity quota.
      expect(await putLiveActivity(harness, registration, { startToken: START_TOKEN, activities: [card(sendToken)] })).toBe(204);
      for (let index = 0; index < DEFAULT_QUOTA_LIMITS.liveActivityPerMinute; index += 1) {
        expect((await liveActivity(harness, sendToken, { event: "start", running: 1, needsYou: 0 })).status).toBe(200);
      }
    });

    it("lets only the permission the phone lists drive that server's card", async () => {
      const registration = await registerUnattested(harness);
      const older = await mintSendToken(harness, registration);
      const current = await mintSendToken(harness, registration);
      const state = (activities: unknown[]) =>
        putLiveActivity(harness, registration, { startToken: START_TOKEN, activities });
      const send = (sendToken: string, event: string) =>
        liveActivity(harness, sendToken, event === "end" ? { event, running: 0, needsYou: 0 } : { event, running: 1, needsYou: 0 });

      expect(await state([card(current, { token: ACTIVITY_TOKEN })])).toBe(204);
      // A permission the phone minted before, which its server may still hold, drives nothing.
      for (const event of ["start", "update", "end"]) {
        expect((await send(older, event)).json.error, event).toBe("no_activity");
      }
      expect(harness.apnsRequests).toHaveLength(0);
      expect((await send(current, "update")).status).toBe(200);

      // The person turned this server's card off: the phone lists it no more, and the same
      // permission can no longer start, update, or end a card.
      expect(await state([])).toBe(204);
      for (const event of ["start", "update", "end"]) {
        expect((await send(current, event)).json.error, event).toBe("no_activity");
      }
      expect(harness.apnsRequests).toHaveLength(1);
      // Its alerts are untouched.
      expect((await call(harness, "POST", "/v1/push", { bearer: current, body: { envelope: fakeEnvelope() } })).status).toBe(200);

      // Turned back on: the same permission drives the card again.
      expect(await state([card(current)])).toBe(204);
      expect((await send(current, "start")).status).toBe(200);
    });

    it("counts Live Activity pushes apart from alerts each minute", async () => {
      const { sendToken } = await liveActivityPhone(harness);
      const start = () => liveActivity(harness, sendToken, { event: "start", running: 1, needsYou: 0 });
      const alert = () => call(harness, "POST", "/v1/push", { bearer: sendToken, body: { envelope: fakeEnvelope() } });
      for (let index = 0; index < DEFAULT_QUOTA_LIMITS.liveActivityPerMinute; index += 1) {
        expect((await start()).status).toBe(200);
      }
      const limited = await start();
      expect(limited).toMatchObject({ status: 429, json: { error: "quota_exceeded" } });
      expect(Number(limited.headers.get("retry-after"))).toBeGreaterThanOrEqual(1);
      // A Live Activity at its minute's limit leaves every alert that minute.
      for (let index = 0; index < DEFAULT_QUOTA_LIMITS.perMinute; index += 1) {
        expect((await alert()).status).toBe(200);
      }
      expect((await alert()).status).toBe(429);

      // And alerts at their limit leave the Live Activity's own count alone.
      const other = await liveActivityPhone(harness, "b".repeat(64));
      for (let index = 0; index < DEFAULT_QUOTA_LIMITS.perMinute; index += 1) {
        expect((await call(harness, "POST", "/v1/push", { bearer: other.sendToken, body: { envelope: fakeEnvelope() } })).status).toBe(200);
      }
      expect((await liveActivity(harness, other.sendToken, { event: "start", running: 1, needsYou: 0 })).status).toBe(200);
    });

    it("keeps a phone's Live Activity counts when it registers again", async () => {
      const first = await liveActivityPhone(harness);
      const start = (sendToken: string) => liveActivity(harness, sendToken, { event: "start", running: 1, needsYou: 0 });
      for (let index = 0; index < DEFAULT_QUOTA_LIMITS.liveActivityPerMinute; index += 1) {
        expect((await start(first.sendToken)).status).toBe(200);
      }
      const second = await liveActivityPhone(harness);
      expect((await start(second.sendToken)).status).toBe(429);
    });

    it.each([
      [410, "Unregistered"],
      [400, "BadDeviceToken"],
    ])("forgets only the Live Activity token when APNs answers %i %s", async (status, reason) => {
      const { registration, sendToken } = await liveActivityPhone(harness);
      expect(
        await putLiveActivity(harness, registration, {
          startToken: START_TOKEN,
          activities: [card(sendToken, { token: ACTIVITY_TOKEN })],
        }),
      ).toBe(204);
      harness.respondApns(() => ({ status, reason }));
      expect(await liveActivity(harness, sendToken, { event: "update", running: 1, needsYou: 0 })).toMatchObject({
        status: 409,
        json: { error: "no_activity" },
      });
      harness.respondApns(() => ({ status: 200 }));
      expect((await liveActivity(harness, sendToken, { event: "update", running: 1, needsYou: 0 })).status).toBe(409);
      // The start token and the alert registration still work.
      expect((await liveActivity(harness, sendToken, { event: "start", running: 1, needsYou: 0 })).status).toBe(200);
      expect((await call(harness, "POST", "/v1/push", { bearer: sendToken, body: { envelope: fakeEnvelope() } })).status).toBe(200);
    });

    it("keeps the card's update token until APNs accepts the start that replaces it", async () => {
      const { registration, sendToken } = await liveActivityPhone(harness);
      const tokens = (activityToken: string) =>
        putLiveActivity(harness, registration, {
          startToken: START_TOKEN,
          activities: [card(sendToken, { token: activityToken })],
        });
      expect(await tokens(ACTIVITY_TOKEN)).toBe(204);

      // APNs refuses the start: the card on the phone can still be updated and ended.
      harness.respondApns(() => ({ status: 503, reason: "ServiceUnavailable" }));
      expect((await liveActivity(harness, sendToken, { event: "start", running: 1, needsYou: 0 })).status).toBe(502);
      harness.respondApns(() => ({ status: 200 }));
      expect((await liveActivity(harness, sendToken, { event: "update", running: 2, needsYou: 0 })).status).toBe(200);
      expect(harness.apnsRequests.at(-1)?.path).toBe(`/3/device/${ACTIVITY_TOKEN}`);

      // Accepted: the old card's token goes, since a new card is coming.
      expect((await liveActivity(harness, sendToken, { event: "start", running: 1, needsYou: 0 })).status).toBe(200);
      expect((await liveActivity(harness, sendToken, { event: "update", running: 2, needsYou: 0 })).json.error).toBe("no_activity");
    });

    it("keeps a new card's update token that arrives while its start is in flight", async () => {
      const { registration, sendToken } = await liveActivityPhone(harness);
      const tokens = (activityToken: string) =>
        putLiveActivity(harness, registration, {
          startToken: START_TOKEN,
          activities: [card(sendToken, { token: activityToken })],
        });
      const newCard = "f".repeat(160);
      expect(await tokens(ACTIVITY_TOKEN)).toBe(204);
      harness.respondApns(async () => {
        expect(await tokens(newCard)).toBe(204);
        return { status: 200 };
      });
      expect((await liveActivity(harness, sendToken, { event: "start", running: 1, needsYou: 0 })).status).toBe(200);
      harness.respondApns(() => ({ status: 200 }));
      expect((await liveActivity(harness, sendToken, { event: "update", running: 3, needsYou: 0 })).status).toBe(200);
      expect(harness.apnsRequests.at(-1)?.path).toBe(`/3/device/${newCard}`);
    });

    it("starts no card for a dismissed slot until a server ends it", async () => {
      const { registration, sendToken } = await liveActivityPhone(harness);
      const state = (dismissed: boolean) =>
        putLiveActivity(harness, registration, { startToken: START_TOKEN, activities: [card(sendToken, { dismissed })] });
      const start = () => liveActivity(harness, sendToken, { event: "start", running: 1, needsYou: 0 });
      const end = () => liveActivity(harness, sendToken, { event: "end", running: 0, needsYou: 0 });

      expect(await state(true)).toBe(204);
      expect((await start()).json.error).toBe("no_activity");
      expect(harness.apnsRequests).toHaveLength(0);
      // Counts reached zero: the dismissed card has no token, but the dismissal is over.
      expect((await end()).json.error).toBe("no_activity");
      // The phone listing the card as dismissed again, from before it learned that, changes nothing.
      expect(await state(true)).toBe(204);
      expect((await start()).status).toBe(200);

      // A new dismissal: the phone stopped listing the card as dismissed, then listed it again.
      expect(await state(false)).toBe(204);
      expect(await state(true)).toBe(204);
      expect((await start()).json.error).toBe("no_activity");
      // The phone clears the dismissal (it saw the counts reach zero): starts go again.
      expect(await state(false)).toBe(204);
      expect((await start()).status).toBe(200);
      // None of the refusals spent the Live Activity quota.
      expect((await start()).status).toBe(200);
      expect((await start()).status).toBe(429);
    });

    it("takes the phone's Live Activity tokens only in the fixed shape, with its secret", async () => {
      const registration = await registerUnattested(harness);
      const put = (body: unknown) => putLiveActivity(harness, registration, body);
      const entry = { permissionId: `p_${"P".repeat(22)}`, slot: SLOT, token: ACTIVITY_TOKEN, dismissed: false };
      const other = { permissionId: `p_${"Q".repeat(22)}`, slot: "D".repeat(22), token: null, dismissed: false };
      expect(await put({ startToken: START_TOKEN, activities: [entry, other] })).toBe(204);
      const { token: _token, ...withoutToken } = entry;
      for (const body of [
        { startToken: START_TOKEN },
        { activities: [] },
        { startToken: "XYZ", activities: [] },
        { startToken: START_TOKEN, activities: [{ ...entry, slot: "short" }] },
        { startToken: START_TOKEN, activities: [{ ...entry, permissionId: "p_short" }] },
        { startToken: START_TOKEN, activities: [{ ...entry, token: "nothex" }] },
        { startToken: START_TOKEN, activities: [{ ...entry, dismissed: "no" }] },
        { startToken: START_TOKEN, activities: [withoutToken] },
        { startToken: START_TOKEN, activities: [entry, { ...other, slot: SLOT }] },
        { startToken: START_TOKEN, activities: [entry, { ...other, permissionId: entry.permissionId }] },
        { startToken: START_TOKEN, activities: Array.from({ length: 17 }, (_, index) => ({ ...entry, permissionId: `p_${String(index).padStart(22, "P")}`, slot: `${String(index).padStart(2, "0")}${"S".repeat(20)}` })) },
        // A dismissed card has no update token.
        { startToken: START_TOKEN, activities: [{ ...entry, dismissed: true }] },
      ]) {
        expect(await put(body), JSON.stringify(body).slice(0, 80)).toBe(400);
      }
      expect(await put({ startToken: null, activities: [{ ...entry, name: "x" }] })).toBe(400);
      expect(await put({ startToken: null, activities: [], dismissed: [] })).toBe(400);
      expect(
        (await call(harness, "PUT", `/v1/registrations/${registration.registrationId}/live-activity`, {
          bearer: "wrong",
          body: { startToken: null, activities: [] },
        })).status,
      ).toBe(401);
      // A permission names no card: the phone's state does.
      expect(
        (await call(harness, "POST", `/v1/registrations/${registration.registrationId}/permissions`, {
          bearer: registration.registrationSecret,
          body: { liveActivitySlot: SLOT },
        })).json.error,
      ).toBe("unknown_field");
    });

    it("stores and logs no envelope, send token, or client address", async () => {
      const address = "203.0.113.77";
      const registration = await registerUnattested(harness);
      const sendToken = await mintSendToken(harness, registration);
      const envelope = fakeEnvelope();
      expect((await call(harness, "POST", "/v1/push", { bearer: sendToken, body: { envelope }, address })).status).toBe(200);

      const stored = await harness.storageText();
      const logged = harness.logs.join("\n");
      expect(stored).toContain(registration.registrationId);
      expect(logged).toContain("relay.push_delivered");
      for (const secret of [envelope, envelope.slice(100, 140), sendToken.split(".")[3] ?? "", registration.registrationSecret, address]) {
        expect(stored).not.toContain(secret);
        expect(logged).not.toContain(secret);
      }
    });
  });
}
