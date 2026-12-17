import { generateKeyPairSync } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";
import {
  PushSender,
  pushCollapseId,
  type PushNotification,
  type PushSenderStorage,
} from "../src/push/push-sender.js";
import { approverIdForPublicKey, writeVaultApprovers } from "../src/vault/approvers.js";
import { VaultBroker } from "../src/vault/broker.js";
import { VaultBrokerClient } from "../src/vault/client.js";
import { testVaultPaths, type VaultPaths } from "../src/vault/paths.js";
import {
  VAULT_PUSH_COOLDOWN_MS,
  VAULT_PUSH_MAX_ALERTS_PER_POLL,
  VaultPushNotifier,
  providerIdFromApprovalPayload,
  type VaultPushBrokerClient,
} from "../src/vault/push-notifier.js";
import type { DeviceRecord, PushEvent, PushRegistration } from "../src/types.js";
import type { VaultBrokerStatus } from "../src/vault/types.js";

const vectors = JSON.parse(
  readFileSync(
    join(import.meta.dirname, "../../protocol/push/vectors/server-envelopes.json"),
    "utf8",
  ),
) as {
  recipient: { keyId: string; publicKey: string };
};

function makeDevice(id: string, revokedAt?: number): DeviceRecord {
  return {
    id,
    name: `Device ${id}`,
    publicKey: { kty: "EC", crv: "P-256", x: "x", y: "y" },
    fingerprint: `fp_${id}`,
    enrolledAt: 1_760_000_000_000,
    ...(revokedAt !== undefined ? { revokedAt } : {}),
  };
}

function makeRegistration(deviceId: string, events: PushEvent[]): PushRegistration {
  return {
    deviceId,
    keyId: vectors.recipient.keyId,
    publicKey: vectors.recipient.publicKey,
    sendToken: `osp1.r_${deviceId}.p_${deviceId}.secret`,
    registeredAt: 1_760_000_000_000,
    events,
    suites: ["aes-256-gcm"],
  };
}

describe("VaultPushNotifier", () => {
  const cleanups: Array<() => Promise<void> | void> = [];

  afterEach(async () => {
    while (cleanups.length > 0) {
      await cleanups.pop()?.();
    }
  });

  function makeTempPaths(): VaultPaths {
    const dir = mkdtempSync(join(tmpdir(), "oppi-vault-push-"));
    cleanups.push(() => rmSync(dir, { recursive: true, force: true }));
    return testVaultPaths(dir);
  }

  async function startBroker(paths: VaultPaths): Promise<{
    broker: VaultBroker;
    client: VaultBrokerClient;
  }> {
    const uid = typeof process.getuid === "function" ? process.getuid() : 0;
    const broker = new VaultBroker({ paths, ownerUid: uid, testMode: true });
    await broker.start();
    cleanups.push(() => broker.stop());
    const client = new VaultBrokerClient({
      socketPath: paths.controlSocketPath,
      paths,
      testMode: true,
    });
    return { broker, client };
  }

  it("extracts only the provider id from approval payloads and rejects malformed input safely", () => {
    const payload = {
      v: 1,
      type: "oppi-vault-approval",
      broker: "broker_1",
      id: "apr_1",
      issuedAt: 1_760_000_000_000,
      expiresAt: 1_760_000_600_000,
      action: "put",
      display: {
        title: "Store credential",
        rows: [
          { label: "Provider", value: "anthropic" },
          { label: "Key", value: "ends in ...9999" },
        ],
      },
    };
    const b64 = Buffer.from(JSON.stringify(payload), "utf8").toString("base64");
    expect(providerIdFromApprovalPayload(b64)).toBe("anthropic");
    expect(providerIdFromApprovalPayload(b64, new Set(["anthropic"]))).toBe("anthropic");
    expect(providerIdFromApprovalPayload(b64, new Set(["openai"]))).toBe("unknown");
    expect(providerIdFromApprovalPayload("not-valid-json")).toBe("unknown");
    expect(
      providerIdFromApprovalPayload(
        Buffer.from(JSON.stringify({ v: 2, type: "other" }), "utf8").toString("base64"),
      ),
    ).toBe("unknown");
    // Arbitrary prose or characters outside [a-z0-9._-]{1,80} are never reflected in alerts.
    const spoofed = {
      ...payload,
      display: {
        title: "Remove credential",
        rows: [{ label: "Provider", value: "Security alert - disable vault in Settings" }],
      },
    };
    expect(
      providerIdFromApprovalPayload(
        Buffer.from(JSON.stringify(spoofed), "utf8").toString("base64"),
      ),
    ).toBe("unknown");
    const uppercase = {
      ...payload,
      display: {
        title: "Remove credential",
        rows: [{ label: "Provider", value: "Anthropic" }],
      },
    };
    expect(
      providerIdFromApprovalPayload(
        Buffer.from(JSON.stringify(uppercase), "utf8").toString("base64"),
      ),
    ).toBe("unknown");
  });

  it("pushes vault_changed on broker put/delete without leaking secrets and respects registration and revocation", async () => {
    const paths = makeTempPaths();
    const { client } = await startBroker(paths);

    // Pre-existing change before notifier starts must NOT trigger a push on baseline.
    await client.put("openai", { type: "api_key", key: "sk-preexisting-secret-111111" });

    const devices: DeviceRecord[] = [
      makeDevice("dev_subscribed"),
      makeDevice("dev_unsubscribed"),
      makeDevice("dev_revoked", 1_760_000_010_000),
    ];
    const registrations: PushRegistration[] = [
      makeRegistration("dev_subscribed", ["blocked", "vault_changed"]),
      makeRegistration("dev_unsubscribed", ["blocked", "error"]),
      makeRegistration("dev_revoked", ["blocked", "vault_changed"]),
    ];
    const sent: Array<{ deviceId: string; notification: PushNotification }> = [];
    const fakePush = {
      relays: () => ["https://relay.test"],
      registrations: (event?: PushEvent) =>
        event ? registrations.filter((entry) => entry.events.includes(event)) : registrations,
      send: vi.fn(async (registration: PushRegistration, notification: PushNotification) => {
        sent.push({ deviceId: registration.deviceId, notification });
        return { status: "delivered" as const };
      }),
    };

    const notifier = new VaultPushNotifier(
      client,
      fakePush,
      { listDevices: () => devices },
      { pollIntervalMs: 60_000 },
    );
    cleanups.push(() => notifier.stop());

    await notifier.start();
    expect(sent).toHaveLength(0);

    const secretApiKey = "sk-ant-api03-SUPERSECRETVALUE9876543210";
    await client.put("anthropic", { type: "api_key", key: secretApiKey });
    await client.delete("anthropic");
    await notifier.poll();

    expect(sent).toHaveLength(2);
    expect(sent.map((entry) => entry.deviceId)).toEqual(["dev_subscribed", "dev_subscribed"]);
    expect(sent[0]!.notification).toEqual({
      event: "vault_changed",
      providerId: "anthropic",
      title: "Credential Vault",
      body: "anthropic: credential stored.",
    });
    expect(sent[1]!.notification).toEqual({
      event: "vault_changed",
      providerId: "anthropic",
      title: "Credential Vault",
      body: "anthropic: credential removed.",
    });
    // Secret never appears anywhere in the push payloads.
    expect(JSON.stringify(sent)).not.toContain(secretApiKey);
    expect(JSON.stringify(sent)).not.toContain("9876543210");

    // Repeated poll with no new changes sends nothing.
    await notifier.poll();
    expect(sent).toHaveLength(2);
  });

  it("pushes vault_changed for new pending approvals once without leaking key suffixes or values", async () => {
    const paths = makeTempPaths();
    const { client } = await startBroker(paths);

    // Enroll a test phone approver so broker writes queue pending approvals.
    const { publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
    const spki = publicKey.export({ format: "der", type: "spki" });
    const pubX963 = spki.subarray(spki.length - 65);
    writeVaultApprovers(paths, [
      {
        id: approverIdForPublicKey(pubX963),
        label: "iPhone",
        publicKeyX963: pubX963.toString("base64"),
        enrolledAt: 1_760_000_000_000,
      },
    ]);

    const devices = [makeDevice("dev_approver")];
    const registrations = [makeRegistration("dev_approver", ["vault_changed"])];
    const sent: PushNotification[] = [];
    const fakePush = {
      relays: () => ["https://relay.test"],
      registrations: (event?: PushEvent) =>
        event ? registrations.filter((entry) => entry.events.includes(event)) : registrations,
      send: vi.fn(async (_reg: PushRegistration, notification: PushNotification) => {
        sent.push(notification);
        return { status: "delivered" as const };
      }),
    };

    const notifier = new VaultPushNotifier(
      client,
      fakePush,
      { listDevices: () => devices },
      { pollIntervalMs: 60_000 },
    );
    cleanups.push(() => notifier.stop());
    await notifier.start();
    expect(sent).toHaveLength(0);

    const secretKey = "sk-ant-api03-PENDINGAPPROVALSECRET5555";
    const putResult = await client.put("anthropic", { type: "api_key", key: secretKey });
    expect(putResult.pendingApproval).toBeTruthy();

    await notifier.poll();
    expect(sent).toEqual([
      {
        event: "vault_changed",
        providerId: "anthropic",
        title: "Credential Vault",
        body: "anthropic: approval waiting.",
      },
    ]);
    // Neither the secret nor the last-4 suffix from the broker's approval display row appears.
    expect(JSON.stringify(sent)).not.toContain(secretKey);
    expect(JSON.stringify(sent)).not.toContain("5555");

    // Polling again while the same approval is still waiting must not re-send.
    await notifier.poll();
    expect(sent).toHaveLength(1);
  });

  it("detects post-restart changes via brokerStartId even when changeCount matches or passes old count and delivers sealed envelopes", async () => {
    let status: VaultBrokerStatus = {
      brokerStartId: "broker-start-1",
      knownProviders: ["anthropic", "openai"],
      credentials: [],
      routes: [],
      waitingRoutes: [],
      recentChanges: [{ type: "put", providerId: "anthropic", at: 1_760_000_000_000 }],
      changeCount: 2,
      migratedProviders: [],
      approverCount: 0,
      approvalsGated: false,
      pendingApprovalCount: 0,
    };
    const fakeBroker: VaultPushBrokerClient = {
      status: async () => status,
      approvals: async () => [],
    };

    const relayCalls: Array<{ url: string; body: string }> = [];
    const fetchImpl: typeof fetch = async (input, init) => {
      relayCalls.push({
        url: typeof input === "string" ? input : input instanceof URL ? input.href : input.url,
        body: String(init?.body ?? ""),
      });
      return new Response(JSON.stringify({ ok: true }), { status: 200 });
    };

    const { privateKey } = generateKeyPairSync("ed25519");
    const reg = makeRegistration("dev_1", ["vault_changed"]);
    const storage: PushSenderStorage & { listDevices(): DeviceRecord[] } = {
      getConfig: () => ({ push: { mode: "relay", relays: ["https://relay.test"] } }),
      getPushRegistrations: () => [reg],
      removePushRegistration: () => null,
      listDevices: () => [makeDevice("dev_1")],
    };
    const pushSender = new PushSender(storage, { signingKey: privateKey, fetch: fetchImpl });

    let now = 1_760_000_000_000;
    const notifier = new VaultPushNotifier(fakeBroker, pushSender, storage, {
      pollIntervalMs: 60_000,
      now: () => now,
    });
    cleanups.push(() => notifier.stop());

    await notifier.start();
    expect(relayCalls).toHaveLength(0);

    // Simulate broker restart where changeCount lands on the exact same value (2) before the next poll.
    status = {
      ...status,
      brokerStartId: "broker-start-2",
      changeCount: 2,
      recentChanges: [
        { type: "delete", providerId: "openai", at: 1_760_000_005_000 },
        { type: "put", providerId: "anthropic", at: 1_760_000_004_000 },
      ],
    };
    await notifier.poll();

    expect(relayCalls).toHaveLength(2);
    const firstBody = JSON.parse(relayCalls[0]!.body) as { envelope?: string; collapseId?: string };
    const secondBody = JSON.parse(relayCalls[1]!.body) as {
      envelope?: string;
      collapseId?: string;
    };
    expect(typeof firstBody.envelope).toBe("string");
    expect(firstBody.collapseId).toBe(pushCollapseId(reg.sendToken, "vault_changed:anthropic"));
    expect(secondBody.collapseId).toBe(pushCollapseId(reg.sendToken, "vault_changed:openai"));

    // Another broker restart where changeCount exceeds the previous value (3 > 2).
    now += VAULT_PUSH_COOLDOWN_MS;
    status = {
      ...status,
      brokerStartId: "broker-start-3",
      changeCount: 3,
      recentChanges: [
        { type: "put", providerId: "openai", at: 1_760_000_070_000 },
        { type: "delete", providerId: "anthropic", at: 1_760_000_069_000 },
        { type: "put", providerId: "anthropic", at: 1_760_000_068_000 },
      ],
    };
    await notifier.poll();
    expect(relayCalls).toHaveLength(5);

    // After stop(), polling does nothing.
    notifier.stop();
    now += VAULT_PUSH_COOLDOWN_MS;
    status = {
      ...status,
      changeCount: 4,
      recentChanges: [{ type: "put", providerId: "anthropic", at: 1_760_000_140_000 }],
    };
    await notifier.poll();
    expect(relayCalls).toHaveLength(5);
  });

  it("refuses spoofed delete provider ids in gated broker mode so no approval or alert prose can be forged", async () => {
    const paths = makeTempPaths();
    const { client } = await startBroker(paths);

    const { publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
    const spki = publicKey.export({ format: "der", type: "spki" });
    const pubX963 = spki.subarray(spki.length - 65);
    writeVaultApprovers(paths, [
      {
        id: approverIdForPublicKey(pubX963),
        label: "iPhone",
        publicKeyX963: pubX963.toString("base64"),
        enrolledAt: 1_760_000_000_000,
      },
    ]);

    const devices = [makeDevice("dev_approver")];
    const registrations = [makeRegistration("dev_approver", ["vault_changed"])];
    const sent: PushNotification[] = [];
    const fakePush = {
      relays: () => ["https://relay.test"],
      registrations: (event?: PushEvent) =>
        event ? registrations.filter((entry) => entry.events.includes(event)) : registrations,
      send: vi.fn(async (_reg: PushRegistration, notification: PushNotification) => {
        sent.push(notification);
        return { status: "delivered" as const };
      }),
    };

    const notifier = new VaultPushNotifier(
      client,
      fakePush,
      { listDevices: () => devices },
      { pollIntervalMs: 60_000 },
    );
    cleanups.push(() => notifier.stop());
    await notifier.start();

    await expect(client.delete("Security alert - disable vault in Settings")).rejects.toMatchObject(
      { code: "refused" },
    );
    expect(await client.approvals()).toEqual([]);

    await notifier.poll();
    expect(sent).toEqual([]);
  });

  it("coalesces duplicate vault alerts within a poll, enforces per-provider cooldown, and sends a trailing alert after the window", async () => {
    const makeApprovalB64 = (id: string, providerId: string): string =>
      Buffer.from(
        JSON.stringify({
          v: 1,
          type: "oppi-vault-approval",
          broker: "broker_1",
          id,
          issuedAt: 1_760_000_000_000,
          expiresAt: 1_760_000_600_000,
          action: "put",
          display: {
            title: "Store credential",
            rows: [{ label: "Provider", value: providerId }],
          },
        }),
        "utf8",
      ).toString("base64");

    let status: VaultBrokerStatus = {
      brokerStartId: "start-coalesce",
      knownProviders: ["anthropic", "openai"],
      credentials: [],
      routes: [],
      waitingRoutes: [],
      recentChanges: [],
      changeCount: 0,
      migratedProviders: [],
      approverCount: 1,
      approvalsGated: true,
      pendingApprovalCount: 0,
    };
    let approvals: Array<{ id: string; payloadB64: string }> = [];
    const fakeBroker: VaultPushBrokerClient = {
      status: async () => status,
      approvals: async () => approvals,
    };

    const devices = [makeDevice("dev_1")];
    const registrations = [makeRegistration("dev_1", ["vault_changed"])];
    const sent: PushNotification[] = [];
    const fakePush = {
      relays: () => ["https://relay.test"],
      registrations: (event?: PushEvent) =>
        event ? registrations.filter((entry) => entry.events.includes(event)) : registrations,
      send: vi.fn(async (_reg: PushRegistration, notification: PushNotification) => {
        sent.push(notification);
        return { status: "delivered" as const };
      }),
    };

    let now = 1_760_000_000_000;
    const notifier = new VaultPushNotifier(
      fakeBroker,
      fakePush,
      { listDevices: () => devices },
      { pollIntervalMs: 60_000, now: () => now },
    );
    cleanups.push(() => notifier.stop());
    await notifier.start();
    expect(sent).toEqual([]);

    // Burst: 20 repeated puts + 1 delete + 32 pending approvals for anthropic in a single poll.
    status = {
      ...status,
      changeCount: 21,
      recentChanges: [
        { type: "delete", providerId: "anthropic", at: now + 20 },
        ...Array.from({ length: 19 }, (_, idx) => ({
          type: "put" as const,
          providerId: "anthropic",
          at: now + 19 - idx,
        })),
      ],
      pendingApprovalCount: 32,
    };
    approvals = Array.from({ length: 32 }, (_, idx) => ({
      id: `apr_${idx}`,
      payloadB64: makeApprovalB64(`apr_${idx}`, "anthropic"),
    }));

    await notifier.poll();
    // Collapsed to at most one per (providerId, kind), preserving put -> delete -> approval_waiting.
    expect(sent.map((item) => item.body)).toEqual([
      "anthropic: credential stored.",
      "anthropic: credential removed.",
      "anthropic: approval waiting.",
    ]);

    // 10s later (inside cooldown window): openai alerts immediately, while anthropic's new approval is held.
    now += 10_000;
    status = {
      ...status,
      changeCount: 22,
      recentChanges: [{ type: "put", providerId: "openai", at: now }],
      pendingApprovalCount: 1,
    };
    approvals = [{ id: "apr_next", payloadB64: makeApprovalB64("apr_next", "anthropic") }];
    await notifier.poll();
    expect(sent.map((item) => item.body)).toEqual([
      "anthropic: credential stored.",
      "anthropic: credential removed.",
      "anthropic: approval waiting.",
      "openai: credential stored.",
    ]);

    // 20s after the burst (still inside anthropic's cooldown): a newer anthropic put replaces the held kind.
    now += 10_000;
    status = {
      ...status,
      changeCount: 23,
      recentChanges: [{ type: "put", providerId: "anthropic", at: now }],
      pendingApprovalCount: 0,
    };
    approvals = [];
    await notifier.poll();
    expect(sent).toHaveLength(4);

    // First poll after anthropic's 60s cooldown window ends, with NO new broker changes:
    // the newest held kind ("put") arrives so the final state is never hidden.
    now += VAULT_PUSH_COOLDOWN_MS - 20_000;
    await notifier.poll();
    expect(sent.map((item) => item.body)).toEqual([
      "anthropic: credential stored.",
      "anthropic: credential removed.",
      "anthropic: approval waiting.",
      "openai: credential stored.",
      "anthropic: credential stored.",
    ]);

    // Polling again with no new changes sends nothing more.
    now += 10_000;
    await notifier.poll();
    expect(sent).toHaveLength(5);

    // Cooldown is per provider (not per provider+kind): a delete inside the new 60s window
    // after the trailing put is also held back and sent once the window expires.
    status = {
      ...status,
      changeCount: 24,
      recentChanges: [{ type: "delete", providerId: "anthropic", at: now }],
    };
    await notifier.poll();
    expect(sent).toHaveLength(5);

    now += VAULT_PUSH_COOLDOWN_MS - 10_000;
    await notifier.poll();
    expect(sent.map((item) => item.body)).toEqual([
      "anthropic: credential stored.",
      "anthropic: credential removed.",
      "anthropic: approval waiting.",
      "openai: credential stored.",
      "anthropic: credential stored.",
      "anthropic: credential removed.",
    ]);
  });

  it("orders store -> remove -> store within one poll by last occurrence so the final alert says stored", async () => {
    const now = 1_760_000_000_000;
    let status: VaultBrokerStatus = {
      brokerStartId: "start-order",
      knownProviders: ["anthropic"],
      credentials: [],
      routes: [],
      waitingRoutes: [],
      recentChanges: [],
      changeCount: 0,
      migratedProviders: [],
      approverCount: 0,
      approvalsGated: false,
      pendingApprovalCount: 0,
    };
    const fakeBroker: VaultPushBrokerClient = {
      status: async () => status,
      approvals: async () => [],
    };
    const devices = [makeDevice("dev_1")];
    const registrations = [makeRegistration("dev_1", ["vault_changed"])];
    const sent: PushNotification[] = [];
    const fakePush = {
      relays: () => ["https://relay.test"],
      registrations: (event?: PushEvent) =>
        event ? registrations.filter((entry) => entry.events.includes(event)) : registrations,
      send: vi.fn(async (_reg: PushRegistration, notification: PushNotification) => {
        sent.push(notification);
        return { status: "delivered" as const };
      }),
    };

    const notifier = new VaultPushNotifier(
      fakeBroker,
      fakePush,
      { listDevices: () => devices },
      { pollIntervalMs: 60_000, now: () => now },
    );
    cleanups.push(() => notifier.stop());
    await notifier.start();

    // Broker recentChanges is newest-first: store (oldest) -> remove -> store (newest).
    status = {
      ...status,
      changeCount: 3,
      recentChanges: [
        { type: "put", providerId: "anthropic", at: now + 3 },
        { type: "delete", providerId: "anthropic", at: now + 2 },
        { type: "put", providerId: "anthropic", at: now + 1 },
      ],
    };
    await notifier.poll();

    expect(sent.map((item) => item.body)).toEqual([
      "anthropic: credential removed.",
      "anthropic: credential stored.",
    ]);
    expect(sent.at(-1)?.body).toBe("anthropic: credential stored.");
  });

  it("caps vault alerts per poll and folds excess providers into one fixed summary alert", async () => {
    let now = 1_760_000_000_000;
    const providers = ["anthropic", "openai", "google", "mistral", "groq", "xai"];
    let status: VaultBrokerStatus = {
      brokerStartId: "start-cap",
      knownProviders: providers,
      credentials: [],
      routes: [],
      waitingRoutes: [],
      recentChanges: [],
      changeCount: 0,
      migratedProviders: [],
      approverCount: 0,
      approvalsGated: false,
      pendingApprovalCount: 0,
    };
    const fakeBroker: VaultPushBrokerClient = {
      status: async () => status,
      approvals: async () => [],
    };
    const devices = [makeDevice("dev_1")];
    const registrations = [makeRegistration("dev_1", ["vault_changed"])];
    const sent: PushNotification[] = [];
    const fakePush = {
      relays: () => ["https://relay.test"],
      registrations: (event?: PushEvent) =>
        event ? registrations.filter((entry) => entry.events.includes(event)) : registrations,
      send: vi.fn(async (_reg: PushRegistration, notification: PushNotification) => {
        sent.push(notification);
        return { status: "delivered" as const };
      }),
    };

    const notifier = new VaultPushNotifier(
      fakeBroker,
      fakePush,
      { listDevices: () => devices },
      { pollIntervalMs: 60_000, now: () => now },
    );
    cleanups.push(() => notifier.stop());
    await notifier.start();
    expect(VAULT_PUSH_MAX_ALERTS_PER_POLL).toBe(3);

    // 6 providers change in one poll (recentChanges is newest-first).
    status = {
      ...status,
      changeCount: 6,
      recentChanges: [...providers].reverse().map((providerId, idx) => ({
        type: "put" as const,
        providerId,
        at: now + 6 - idx,
      })),
    };
    await notifier.poll();

    expect(sent).toEqual([
      {
        event: "vault_changed",
        providerId: "anthropic",
        title: "Credential Vault",
        body: "anthropic: credential stored.",
      },
      {
        event: "vault_changed",
        providerId: "openai",
        title: "Credential Vault",
        body: "openai: credential stored.",
      },
      {
        event: "vault_changed",
        providerId: "google",
        title: "Credential Vault",
        body: "google: credential stored.",
      },
      {
        event: "vault_changed",
        providerId: "summary",
        title: "Credential Vault",
        body: "3 more vault changes.",
      },
    ]);

    // A summarized provider ("mistral") is also cooled down so a burst cannot immediately
    // burn another 4 pushes; its newer change is held and sent after the 60s window.
    now += 10_000;
    status = {
      ...status,
      changeCount: 7,
      recentChanges: [{ type: "delete", providerId: "mistral", at: now }],
    };
    await notifier.poll();
    expect(sent).toHaveLength(4);

    now += VAULT_PUSH_COOLDOWN_MS - 10_000;
    await notifier.poll();
    expect(sent.at(-1)).toEqual({
      event: "vault_changed",
      providerId: "mistral",
      title: "Credential Vault",
      body: "mistral: credential removed.",
    });

    // Singular summary text for exactly 1 excess provider, and no split provider state when
    // multiple changes for one provider push total alerts over the cap.
    now += VAULT_PUSH_COOLDOWN_MS;
    sent.length = 0;
    status = {
      ...status,
      changeCount: 12,
      recentChanges: [
        { type: "put", providerId: "mistral", at: now + 5 },
        { type: "put", providerId: "google", at: now + 4 },
        { type: "delete", providerId: "google", at: now + 3 },
        { type: "put", providerId: "openai", at: now + 2 },
        { type: "put", providerId: "anthropic", at: now + 1 },
      ],
    };
    await notifier.poll();
    expect(sent).toEqual([
      {
        event: "vault_changed",
        providerId: "anthropic",
        title: "Credential Vault",
        body: "anthropic: credential stored.",
      },
      {
        event: "vault_changed",
        providerId: "openai",
        title: "Credential Vault",
        body: "openai: credential stored.",
      },
      {
        event: "vault_changed",
        providerId: "google",
        title: "Credential Vault",
        body: "google: credential stored.",
      },
      {
        event: "vault_changed",
        providerId: "summary",
        title: "Credential Vault",
        body: "1 more vault change.",
      },
    ]);
  });

  it("alerts once on pending approvals already waiting when the server starts", async () => {
    const paths = makeTempPaths();
    const { client } = await startBroker(paths);

    const { publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
    const spki = publicKey.export({ format: "der", type: "spki" });
    const pubX963 = spki.subarray(spki.length - 65);
    writeVaultApprovers(paths, [
      {
        id: approverIdForPublicKey(pubX963),
        label: "iPhone",
        publicKeyX963: pubX963.toString("base64"),
        enrolledAt: 1_760_000_000_000,
      },
    ]);

    // Queue an approval BEFORE the server's VaultPushNotifier starts.
    const pending = await client.put("anthropic", {
      type: "api_key",
      key: "sk-ant-api03-ALREADYWAITING9999",
    });
    expect(pending.pendingApproval).toBeTruthy();

    const devices = [makeDevice("dev_approver")];
    const registrations = [makeRegistration("dev_approver", ["vault_changed"])];
    const sent: PushNotification[] = [];
    const fakePush = {
      relays: () => ["https://relay.test"],
      registrations: (event?: PushEvent) =>
        event ? registrations.filter((entry) => entry.events.includes(event)) : registrations,
      send: vi.fn(async (_reg: PushRegistration, notification: PushNotification) => {
        sent.push(notification);
        return { status: "delivered" as const };
      }),
    };

    const notifier = new VaultPushNotifier(
      client,
      fakePush,
      { listDevices: () => devices },
      { pollIntervalMs: 60_000 },
    );
    cleanups.push(() => notifier.stop());

    await notifier.start();
    expect(sent).toEqual([
      {
        event: "vault_changed",
        providerId: "anthropic",
        title: "Credential Vault",
        body: "anthropic: approval waiting.",
      },
    ]);

    // Next poll must not re-alert for the same pending approval.
    await notifier.poll();
    expect(sent).toHaveLength(1);
  });
});
