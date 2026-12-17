import { createHash, generateKeyPairSync, sign as cryptoSign, type KeyObject } from "node:crypto";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import type { IncomingMessage, ServerResponse } from "node:http";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { Readable } from "node:stream";
import { afterEach, describe, expect, it } from "vitest";
import type { Credential, Provider } from "@earendil-works/pi-ai";
import { hpkeOpenXWing, xwingPublicKey } from "../src/push/hpke.js";
import { ProviderAuthManager } from "../src/provider-auth/provider-auth-manager.js";
import { ProviderAuthError } from "../src/provider-auth/types.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { registeredMethodsForPath } from "../src/routes/registry.js";
import type { RouteContext } from "../src/routes/types.js";
import { createVaultRoutes } from "../src/routes/vault.js";
import {
  addVaultAdminRoute,
  addVaultApprover,
  disableVault,
  listVaultApprovers,
  removeVaultApprover,
} from "../src/vault/admin.js";
import { runVaultAdminCli } from "../src/vault/admin-main.js";
import type { VaultApprovalPayload } from "../src/types/vault.js";
import { MAX_PENDING_APPROVALS, PENDING_APPROVAL_TTL_MS } from "../src/vault/approvals.js";
import {
  ENROLLMENT_CANDIDATE_TTL_MS,
  MAX_ENROLLMENT_CANDIDATES,
  approverIdForPublicKey,
  brokerKeyIdForPublicKey,
  computeEnrollmentCode,
  normalizeEnrollmentCode,
  readApproverCandidates,
  readBrokerPublicKeyFile,
  readVaultApprovers,
  writeVaultApprovers,
} from "../src/vault/approvers.js";
import { VaultBroker, type VaultBrokerOptions } from "../src/vault/broker.js";
import { VaultBrokerClient } from "../src/vault/client.js";
import { VaultCredentialStore } from "../src/vault/combined-store.js";
import { migrateAuthJsonToVault } from "../src/vault/migration.js";
import { testVaultPaths, type VaultPaths } from "../src/vault/paths.js";
import {
  computeSealedDigest,
  openSealedApiKey,
  sealApiKeyForBroker,
  vaultSealAad,
  vaultSealInfo,
} from "../src/vault/sealed.js";

const dirs: string[] = [];
const cleanups: Array<() => Promise<void> | void> = [];

afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) {
    try {
      await cleanup();
    } catch {
      /* best effort */
    }
  }
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

function makePaths(): VaultPaths {
  const dir = mkdtempSync(join(tmpdir(), "vault-s3-"));
  dirs.push(dir);
  const paths = testVaultPaths(join(dir, "vault"));
  mkdirSync(dirname(paths.markerPath), { recursive: true });
  writeFileSync(paths.markerPath, "installed\n");
  return paths;
}

interface TestPhoneKey {
  privateKey: KeyObject;
  publicKeyX963: Buffer;
  publicKeyX963B64: string;
  approverId: string;
  sign(payloadBytes: Buffer): string;
}

function makePhoneKey(): TestPhoneKey {
  const { publicKey, privateKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const spki = publicKey.export({ format: "der", type: "spki" });
  // P-256 SPKI DER ends with the 65-byte uncompressed X9.63 point (0x04 || x || y).
  const publicKeyX963 = spki.subarray(spki.length - 65);
  const publicKeyX963B64 = publicKeyX963.toString("base64");
  const approverId = approverIdForPublicKey(publicKeyX963);
  return {
    privateKey,
    publicKeyX963,
    publicKeyX963B64,
    approverId,
    sign(payloadBytes: Buffer): string {
      const sig = cryptoSign("sha256", payloadBytes, {
        key: privateKey,
        dsaEncoding: "ieee-p1363",
      });
      return sig.toString("base64");
    },
  };
}

async function startBroker(
  paths: VaultPaths,
  extra: Partial<VaultBrokerOptions> = {},
): Promise<{ broker: VaultBroker; client: VaultBrokerClient }> {
  const ownerUid = typeof process.getuid === "function" ? process.getuid() : 0;
  const broker = new VaultBroker({
    paths,
    ownerUid,
    testMode: true,
    ...extra,
  });
  await broker.start();
  cleanups.push(() => broker.stop());
  const client = new VaultBrokerClient({
    socketPath: paths.controlSocketPath,
    paths,
    testMode: true,
  });
  return { broker, client };
}

async function enrollPhone(
  paths: VaultPaths,
  client: VaultBrokerClient,
  phone: TestPhoneKey,
  label = "Owner iPhone",
  now: () => number = Date.now,
): Promise<{ brokerKeyId: string; brokerPublicKey: Buffer; code: string }> {
  const brokerKey = await client.brokerKey();
  const brokerPublicKey = Buffer.from(brokerKey.publicKeyB64, "base64");
  await client.enrollCandidate(phone.publicKeyX963B64, label);
  const code = computeEnrollmentCode(brokerPublicKey, phone.publicKeyX963);
  addVaultApprover(paths, code, { now });
  return { brokerKeyId: brokerKey.brokerKeyId, brokerPublicKey, code };
}

function decodePayload(payloadB64: string): { bytes: Buffer; payload: VaultApprovalPayload } {
  const bytes = Buffer.from(payloadB64, "base64");
  return { bytes, payload: JSON.parse(bytes.toString("utf8")) as VaultApprovalPayload };
}

describe("vault slice 3: enrollment, broker key, and approver CLI", () => {
  it("persists a long-lived X-Wing broker key, writes 0600 public key file, and enrolls via 80-bit Crockford code", async () => {
    const paths = makePaths();
    const { broker, client } = await startBroker(paths);

    const key1 = await client.brokerKey();
    expect(key1.brokerKeyId).toMatch(/^[0-9a-f]{32}$/);
    const pub1 = Buffer.from(key1.publicKeyB64, "base64");
    expect(pub1.length).toBe(1216);
    expect(brokerKeyIdForPublicKey(pub1)).toBe(key1.brokerKeyId);
    expect(statSync(paths.brokerPublicKeyPath).mode & 0o777).toBe(0o600);
    expect(readBrokerPublicKeyFile(paths).brokerKeyId).toBe(key1.brokerKeyId);

    // Restart broker: same X-Wing key persists from the encrypted store.
    await broker.stop();
    const restarted = await startBroker(paths);
    const key2 = await restarted.client.brokerKey();
    expect(key2).toEqual(key1);

    const phone = makePhoneKey();
    const candidateRes = await restarted.client.enrollCandidate(
      phone.publicKeyX963B64,
      "Personal iPad",
    );
    expect(candidateRes.id).toBe(phone.approverId);
    expect(statSync(paths.candidatesPath).mode & 0o777).toBe(0o600);

    const code = computeEnrollmentCode(pub1, phone.publicKeyX963);
    expect(code).toMatch(/^[0-9A-HJKMNP-TV-Z]{4}(-[0-9A-HJKMNP-TV-Z]{4}){3}$/);
    // Crockford normalization: lowercase, no dashes, I/L->1, O->0.
    expect(normalizeEnrollmentCode(code.toLowerCase().replace(/-/g, ""))).toBe(code);

    const addCli = await runVaultAdminCli(["approver", "add", code], {
      paths,
      allowNonRoot: true,
    });
    expect(addCli.exitCode).toBe(0);
    expect(addCli.stdout).toContain(phone.approverId);

    const listCli = await runVaultAdminCli(["approver", "list"], { paths, allowNonRoot: true });
    expect(listCli.exitCode).toBe(0);
    expect(listCli.stdout).toContain("Personal iPad");

    // Removing the last approver removes approvers.json and prints "approvals off".
    const removeCli = await runVaultAdminCli(
      ["approver", "remove", phone.approverId.slice(0, 12)],
      { paths, allowNonRoot: true },
    );
    expect(removeCli.exitCode).toBe(0);
    expect(removeCli.stdout).toContain("approvals off");
    expect(existsSync(paths.approversPath)).toBe(false);
    expect(listVaultApprovers(paths).status).toBe("none");
  });

  it("refuses a matching code computed with the wrong broker key, and refuses two matching candidates", async () => {
    const paths = makePaths();
    const { client } = await startBroker(paths);
    const phone = makePhoneKey();
    await client.enrollCandidate(phone.publicKeyX963B64, "Phone A");

    // Attacker substituted a fake broker key B' on the server: phone shows code(B', P).
    const fakeBrokerKey = await xwingPublicKey(Buffer.alloc(32, 0x77));
    const wrongBrokerCode = computeEnrollmentCode(fakeBrokerKey, phone.publicKeyX963);
    expect(() => addVaultApprover(paths, wrongBrokerCode)).toThrow(
      /No active enrollment candidate/,
    );

    // Two matching candidates in the candidates file are refused.
    const realBroker = readBrokerPublicKeyFile(paths);
    const realCode = computeEnrollmentCode(realBroker.publicKey, phone.publicKeyX963);
    const now = Date.now();
    writeFileSync(
      paths.candidatesPath,
      JSON.stringify({
        version: 1,
        candidates: [
          {
            publicKeyX963B64: phone.publicKeyX963B64,
            label: "Phone 1",
            createdAt: now,
            expiresAt: now + ENROLLMENT_CANDIDATE_TTL_MS,
          },
          {
            publicKeyX963B64: phone.publicKeyX963B64,
            label: "Phone 2",
            createdAt: now + 1,
            expiresAt: now + ENROLLMENT_CANDIDATE_TTL_MS,
          },
        ],
      }),
    );
    expect(() => addVaultApprover(paths, realCode)).toThrow(/Multiple enrollment candidates/);
  });

  it("caps enrollment candidates at 8, expires them after 10 minutes, and removes approvers.json in disableVault", async () => {
    const paths = makePaths();
    let now = 1_800_000_000_000;
    const { client } = await startBroker(paths, { now: () => now });

    const phones: TestPhoneKey[] = [];
    for (let i = 0; i < MAX_ENROLLMENT_CANDIDATES + 3; i += 1) {
      now += 1000;
      const phone = makePhoneKey();
      phones.push(phone);
      await client.enrollCandidate(phone.publicKeyX963B64, `Phone ${i}`);
    }
    const candidates = readApproverCandidates(paths, () => now);
    expect(candidates).toHaveLength(MAX_ENROLLMENT_CANDIDATES);
    expect(candidates.some((c) => c.publicKeyX963B64 === phones[0]?.publicKeyX963B64)).toBe(false);
    expect(candidates.some((c) => c.publicKeyX963B64 === phones[10]?.publicKeyX963B64)).toBe(true);

    // Enroll the latest phone, then advance past TTL so all remaining candidates expire.
    const brokerPub = readBrokerPublicKeyFile(paths).publicKey;
    const latestPhone = phones[phones.length - 1]!;
    addVaultApprover(paths, computeEnrollmentCode(brokerPub, latestPhone.publicKeyX963), {
      now: () => now,
    });
    expect(existsSync(paths.approversPath)).toBe(true);

    now += ENROLLMENT_CANDIDATE_TTL_MS + 1;
    expect(readApproverCandidates(paths, () => now)).toEqual([]);

    // disableVault removes approvers.json along with the rest of the vault.
    await disableVault({ paths, authPath: "" });
    expect(existsSync(paths.approversPath)).toBe(false);
  });
});

describe("vault slice 3: single write gate, verification, generation numbers, and fail-closed approvers", () => {
  it("gates every store write operation (put, migrationPut, delete, signIn completion) while an approver exists, and bypasses only on broker OAuth refresh", async () => {
    const paths = makePaths();
    let refreshedCount = 0;
    const now = 1_800_000_000_000;
    const { client } = await startBroker(paths, {
      now: () => now,
      oauthRefresh: async (_providerId, credential) => {
        refreshedCount += 1;
        if (credential.type !== "oauth") throw new Error("expected oauth");
        return {
          ...credential,
          access: `refreshed-token-${refreshedCount}`,
          expires: now + 3_600_000,
        };
      },
      providerLogin: async () => ({
        type: "oauth",
        access: `hdr.${Buffer.from(JSON.stringify({ email: "owner@example.com" })).toString("base64url")}.sig`,
        refresh: "refresh-secret-value",
        expires: now + 60_000, // expires within 5 min -> triggers refresh on ensureFresh
      }),
    });

    const phone = makePhoneKey();
    await enrollPhone(paths, client, phone, "iPhone", () => now);

    // 1. Plain put is gated and leaves store empty until approved.
    const putRes = await client.put("anthropic", {
      type: "api_key",
      key: "sk-ant-api03-TESTKEY1234567890abcd",
    });
    expect(putRes.pendingApproval).toMatch(/^[0-9a-f]{32}$/);
    expect(await client.list()).toEqual([]);

    // Verify display row includes "ends in ...abcd" and replaces description.
    const pendingAfterPut = await client.approvals();
    expect(pendingAfterPut).toHaveLength(1);
    const putDecoded = decodePayload(pendingAfterPut[0]!.payloadB64);
    expect(putDecoded.payload.action).toBe("put");
    expect(putDecoded.payload.display.rows).toContainEqual({
      label: "Key",
      value: "ends in ...abcd",
    });
    expect(putDecoded.payload.display.rows).toContainEqual({
      label: "Change",
      value: "None (new credential)",
    });

    // 2. migrationPut is gated.
    const migHash = createHash("sha256").update("src").digest("hex");
    const migRes = await client.migrationPut(
      "openai",
      { type: "api_key", key: "sk-proj-MIGRATIONKEY0123456789wxyz" },
      migHash,
    );
    expect(migRes.pendingApproval).toMatch(/^[0-9a-f]{32}$/);
    expect(await client.list()).toEqual([]);

    // 3. signIn completion is gated and reports account identity from JWT.
    const signInRes = await client.signIn({
      providerId: "anthropic",
      method: "oauth",
      interaction: {
        notify: () => {},
        prompt: async () => "",
      },
    });
    expect(signInRes.pendingApproval).toMatch(/^[0-9a-f]{32}$/);
    expect(await client.list()).toEqual([]);

    const approvalsBeforeSignInApprove = await client.approvals();
    const signInItem = approvalsBeforeSignInApprove.find(
      (a) => a.id === signInRes.pendingApproval,
    )!;
    const signInDecoded = decodePayload(signInItem.payloadB64);
    expect(signInDecoded.payload.action).toBe("sign_in");
    expect(signInDecoded.payload.display.rows).toContainEqual({
      label: "Account",
      value: "owner@example.com",
    });

    // Approve the sign-in request: credential is stored.
    const approveSignIn = await client.approve({
      id: signInItem.id,
      approverId: phone.approverId,
      signature: phone.sign(signInDecoded.bytes),
    });
    expect(approveSignIn).toEqual({
      approved: true,
      id: signInItem.id,
      action: "sign_in",
      providerId: "anthropic",
    });
    expect((await client.list()).map((c) => c.providerId)).toEqual(["anthropic"]);

    // 4. delete is gated while approver exists; approving after an OAuth refresh STILL succeeds
    // because refresh does NOT bump the per-provider generation number!
    const delRes = await client.delete("anthropic");
    expect(delRes.pendingApproval).toMatch(/^[0-9a-f]{32}$/);
    expect((await client.list()).map((c) => c.providerId)).toEqual(["anthropic"]);

    // Trigger broker OAuth refresh (bypasses approval gate and keeps generation intact).
    const freshPlaceholder = await client.ensureFresh("anthropic", 300_000);
    expect(freshPlaceholder?.type).toBe("oauth");
    expect(refreshedCount).toBe(1);

    // Approving the queued delete still succeeds because refresh didn't bump generation.
    const delItem = (await client.approvals()).find((a) => a.id === delRes.pendingApproval)!;
    const delDecoded = decodePayload(delItem.payloadB64);
    await client.approve({
      id: delItem.id,
      approverId: phone.approverId,
      signature: phone.sign(delDecoded.bytes),
    });
    expect(await client.list()).toEqual([]);
  });

  it("refuses signature replay, expiry, wrong broker id, changed generation, and clears pending on broker restart", async () => {
    const paths = makePaths();
    let now = 1_800_000_000_000;
    const { broker, client } = await startBroker(paths, { now: () => now });
    const phone = makePhoneKey();
    await enrollPhone(paths, client, phone, "iPhone", () => now);

    // Create two pending puts for the same provider (same generation 0).
    const put1 = await client.put("anthropic", {
      type: "api_key",
      key: "sk-ant-api03-FIRSTKEY000000000001",
    });
    const put2 = await client.put("anthropic", {
      type: "api_key",
      key: "sk-ant-api03-SECONDKEY00000000002",
    });
    const allPending = await client.approvals();
    const item1 = allPending.find((a) => a.id === put1.pendingApproval)!;
    const item2 = allPending.find((a) => a.id === put2.pendingApproval)!;
    const decoded1 = decodePayload(item1.payloadB64);
    const decoded2 = decodePayload(item2.payloadB64);

    // Approve put1 -> succeeds and bumps anthropic generation 0 -> 1.
    const sig1 = phone.sign(decoded1.bytes);
    await client.approve({ id: item1.id, approverId: phone.approverId, signature: sig1 });

    // 1. Signature replay refused.
    await expect(
      client.approve({ id: item1.id, approverId: phone.approverId, signature: sig1 }),
    ).rejects.toMatchObject({ code: "not_found" });

    // 2. Changed generation refused (put2 was created at generation 0, now generation is 1).
    await expect(
      client.approve({
        id: item2.id,
        approverId: phone.approverId,
        signature: phone.sign(decoded2.bytes),
      }),
    ).rejects.toMatchObject({ code: "refused" });

    // 3. Expiry refused against broker clock.
    const putExp = await client.put("openai", {
      type: "api_key",
      key: "sk-proj-EXPIRINGKEY00000000000001",
    });
    const expItem = (await client.approvals()).find((a) => a.id === putExp.pendingApproval)!;
    const expDecoded = decodePayload(expItem.payloadB64);
    now += PENDING_APPROVAL_TTL_MS + 1;
    await expect(
      client.approve({
        id: expItem.id,
        approverId: phone.approverId,
        signature: phone.sign(expDecoded.bytes),
      }),
    ).rejects.toMatchObject({ code: "timeout" });

    // 4. Wrong broker id bound in approvers.json refused.
    const putWrongBroker = await client.put("openai", {
      type: "api_key",
      key: "sk-proj-WRONGBROKER0000000000001",
    });
    const wbItem = (await client.approvals()).find((a) => a.id === putWrongBroker.pendingApproval)!;
    const wbDecoded = decodePayload(wbItem.payloadB64);
    const approversDoc = JSON.parse(readFileSync(paths.approversPath, "utf8")) as {
      version: number;
      approvers: Array<{ brokerKeyId: string }>;
    };
    const originalBrokerId = approversDoc.approvers[0]!.brokerKeyId;
    approversDoc.approvers[0]!.brokerKeyId = "00000000000000000000000000000000";
    writeFileSync(paths.approversPath, JSON.stringify(approversDoc));
    await expect(
      client.approve({
        id: wbItem.id,
        approverId: phone.approverId,
        signature: phone.sign(wbDecoded.bytes),
      }),
    ).rejects.toMatchObject({ code: "forbidden" });
    // Restore real broker id.
    approversDoc.approvers[0]!.brokerKeyId = originalBrokerId;
    writeFileSync(paths.approversPath, JSON.stringify(approversDoc));

    // 5. Pending requests are in memory only and gone after a broker restart.
    expect(await client.approvals()).toHaveLength(1);
    await broker.stop();
    const restarted = await startBroker(paths, { now: () => now });
    expect(await restarted.client.approvals()).toEqual([]);
    await expect(
      restarted.client.approve({
        id: wbItem.id,
        approverId: phone.approverId,
        signature: phone.sign(wbDecoded.bytes),
      }),
    ).rejects.toMatchObject({ code: "not_found" });
  });

  it("caps pending requests at 32 and fails closed when approvers.json is corrupt or untrusted", async () => {
    const paths = makePaths();
    const { client } = await startBroker(paths);
    const phone = makePhoneKey();
    await enrollPhone(paths, client, phone);

    // Fill 32 pending requests; 33rd is refused.
    for (let i = 0; i < MAX_PENDING_APPROVALS; i += 1) {
      const res = await client.put("anthropic", {
        type: "api_key",
        key: `sk-ant-api03-CAPTEST00000000000${String(i).padStart(2, "0")}`,
      });
      expect(res.pendingApproval).toBeTruthy();
    }
    await expect(
      client.put("anthropic", {
        type: "api_key",
        key: "sk-ant-api03-CAPTEST0000000000033",
      }),
    ).rejects.toMatchObject({ code: "refused" });

    // Corrupt approvers.json: gates everything and accepts NO approvals.
    const existingPending = (await client.approvals())[0]!;
    const existingDecoded = decodePayload(existingPending.payloadB64);
    writeFileSync(paths.approversPath, "{not valid json");
    expect(readVaultApprovers(paths).status).toBe("untrusted");
    expect(readVaultApprovers(paths).gated).toBe(true);
    await expect(
      client.approve({
        id: existingPending.id,
        approverId: phone.approverId,
        signature: phone.sign(existingDecoded.bytes),
      }),
    ).rejects.toMatchObject({ code: "forbidden" });
    expect((await client.status()).approvalsGated).toBe(true);
    expect((await client.status()).approversError).toBeTruthy();

    // Symlink approvers.json: also untrusted and fail-closed.
    rmSync(paths.approversPath);
    const target = join(dirname(paths.approversPath), "target.json");
    writeFileSync(target, JSON.stringify({ version: 1, approvers: [] }));
    symlinkSync(target, paths.approversPath);
    expect(readVaultApprovers(paths).status).toBe("untrusted");
    expect(readVaultApprovers(paths).gated).toBe(true);

    // Production mode non-root-owned approvers.json: untrusted and fail-closed.
    rmSync(paths.approversPath);
    writeFileSync(paths.approversPath, JSON.stringify({ version: 1, approvers: [] }));
    chmodSync(paths.approversPath, 0o666);
    const productionPaths: VaultPaths = { ...paths, mode: "production" };
    if (typeof process.getuid === "function" && process.getuid() !== 0) {
      expect(readVaultApprovers(productionPaths).status).toBe("untrusted");
      expect(readVaultApprovers(productionPaths).gated).toBe(true);
    }
  });

  it("supports phone route approval (forbidding allowPrivate) and phone-only route removal", async () => {
    const paths = makePaths();
    const { broker, client } = await startBroker(paths);
    const phone = makePhoneKey();
    await enrollPhone(paths, client, phone);

    // Add an admin-cli route that removeRoute must NEVER touch.
    addVaultAdminRoute(paths, {
      providerId: "anthropic",
      origin: "https://admin-gateway.example.com",
      pathPrefix: "/v1/messages",
      methods: ["POST"],
      reason: "admin approved",
      credentialHeaders: ["x-api-key"],
    });

    // Simulate a refused request recorded in broker's waiting list.
    const internalRecordWaiting = (
      broker as unknown as {
        recordWaiting(req: {
          providerId: string;
          origin: string;
          method: string;
          path: string;
          credentialHeader: string;
        }): { waitingKey?: string } | undefined;
      }
    ).recordWaiting({
      providerId: "anthropic",
      origin: "https://custom-gateway.example.com",
      method: "POST",
      path: "/v1/messages",
      credentialHeader: "x-api-key",
    });
    const waitingKey = internalRecordWaiting?.waitingKey;
    expect(waitingKey).toBeTruthy();

    // Before a route approval is requested, the waiting route has no pendingApprovalId.
    const statusBeforeRequest = await client.status();
    const waitingBefore = statusBeforeRequest.waitingRoutes.find(
      (r) => r.waitingKey === waitingKey,
    );
    expect(waitingBefore?.pendingApprovalId).toBeUndefined();

    // Request phone approval for the waiting route.
    const created = await client.requestRouteApproval(waitingKey!);
    const statusWhilePending = await client.status();
    const waitingWhilePending = statusWhilePending.waitingRoutes.find(
      (r) => r.waitingKey === waitingKey,
    );
    expect(waitingWhilePending?.pendingApprovalId).toBe(created.pendingApproval);
    const decoded = decodePayload(created.payloadB64);
    expect(decoded.payload.action).toBe("route_add");
    expect(decoded.payload.display.rows).toContainEqual({
      label: "Origin",
      value: "https://custom-gateway.example.com",
    });
    expect(decoded.payload.display.rows).toContainEqual({
      label: "Host warning",
      value: "Not a built-in host for this provider",
      warn: true,
    });
    expect(decoded.payload.display.rows).toContainEqual({
      label: "Credential header",
      value: "x-api-key",
    });
    expect(decoded.payload.display.rows).toContainEqual({
      label: "Private network",
      value: "Disallowed (sudo only)",
    });

    // Approve with Face ID signature.
    await client.approve({
      id: created.pendingApproval,
      approverId: phone.approverId,
      signature: phone.sign(decoded.bytes),
    });
    const statusAfterApprove = await client.status();
    const phoneRoute = statusAfterApprove.routes.find(
      (r) => r.origin === "https://custom-gateway.example.com",
    );
    expect(phoneRoute).toMatchObject({
      providerId: "anthropic",
      origin: "https://custom-gateway.example.com",
      pathPrefix: "/v1/messages",
      channel: "phone",
      approverId: phone.approverId,
    });
    expect(phoneRoute?.allowPrivate).toBeUndefined();

    // removeRoute removes ONLY phone routes, never admin-cli routes.
    const removeAdminAttempt = await client.removeRoute({
      providerId: "anthropic",
      origin: "https://admin-gateway.example.com",
    });
    expect(removeAdminAttempt.removed).toBe(0);

    const removePhoneRes = await client.removeRoute({
      providerId: "anthropic",
      origin: "https://custom-gateway.example.com",
    });
    expect(removePhoneRes.removed).toBe(1);
    const statusAfterRemove = await client.status();
    expect(
      statusAfterRemove.routes.some((r) => r.origin === "https://custom-gateway.example.com"),
    ).toBe(false);
    expect(
      statusAfterRemove.routes.some((r) => r.origin === "https://admin-gateway.example.com"),
    ).toBe(true);
  });
});

describe("vault slice 3: X-Wing sealed put, HPKE vector interoperability, and server relay routes", () => {
  it("round-trips X-Wing sealing against the published HPKE X-Wing vector seed and binds info and aad", async () => {
    // Published HPKE working group X-Wing vector seed (same seed checked in push-hpke.test.ts).
    const vectorSeed = Buffer.from(
      "7f9c2ba4e88f827d616045507605853ed73b8093f6efbc88eb1a6eacfa66ef26",
      "hex",
    );
    const vectorPub = await xwingPublicKey(vectorSeed);
    const vectorBrokerId = brokerKeyIdForPublicKey(vectorPub);
    // Cross-language enrollment code vector checked byte-for-byte in Apple VaultApprovalCryptoTests.
    const p256Generator = Buffer.from(
      "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5",
      "hex",
    );
    expect(vectorBrokerId).toBe("2e816deebcd76c5c80d0cd2d17447887");
    expect(approverIdForPublicKey(p256Generator)).toBe("698bea63dc44a344663ff1429aea1084");
    expect(computeEnrollmentCode(vectorPub, p256Generator)).toBe("S9XE-DTBP-95JH-E8RM");

    const sealed = await sealApiKeyForBroker({
      brokerPublicKey: vectorPub,
      providerId: "anthropic",
      apiKey: "sk-ant-api03-VECTORKEY0123456789",
    });
    const opened = await openSealedApiKey({
      brokerSeed: vectorSeed,
      brokerKeyId: vectorBrokerId,
      providerId: "anthropic",
      encB64: sealed.enc,
      ctB64: sealed.ct,
    });
    expect(opened.apiKey).toBe("sk-ant-api03-VECTORKEY0123456789");
    expect(opened.sealedDigest).toBe(sealed.sealedDigest);

    // Direct hpkeOpenXWing check with info & aad matches.
    const rawPlain = await hpkeOpenXWing({
      recipientPrivateKey: vectorSeed,
      enc: Buffer.from(sealed.enc, "base64"),
      info: vaultSealInfo(vectorBrokerId),
      aad: vaultSealAad("anthropic"),
      ciphertext: Buffer.from(sealed.ct, "base64"),
    });
    expect(JSON.parse(rawPlain.toString("utf8"))).toEqual({
      v: 1,
      key: "sk-ant-api03-VECTORKEY0123456789",
    });

    // Wrong providerId (AAD) fails to open.
    await expect(
      openSealedApiKey({
        brokerSeed: vectorSeed,
        brokerKeyId: vectorBrokerId,
        providerId: "openai",
        encB64: sealed.enc,
        ctB64: sealed.ct,
      }),
    ).rejects.toMatchObject({ code: "bad_request" });

    // Wrong brokerKeyId (info) fails to open.
    await expect(
      openSealedApiKey({
        brokerSeed: vectorSeed,
        brokerKeyId: "00000000000000000000000000000000",
        providerId: "anthropic",
        encB64: sealed.enc,
        ctB64: sealed.ct,
      }),
    ).rejects.toMatchObject({ code: "bad_request" });
  });

  it("opens sealedPut in broker, refuses non-literal/placeholder keys, verifies sealedDigest, and rejects unsealed setApiKey when gated", async () => {
    const paths = makePaths();
    const { client } = await startBroker(paths);
    const phone = makePhoneKey();
    const { brokerPublicKey, brokerKeyId } = await enrollPhone(paths, client, phone);

    // Non-literal (!cmd) sealed key is refused before creating a pending request.
    const badSealed = await sealApiKeyForBroker({
      brokerPublicKey,
      providerId: "anthropic",
      apiKey: "!op read op://vault/anthropic/key",
    });
    await expect(
      client.sealedPut({ providerId: "anthropic", enc: badSealed.enc, ct: badSealed.ct }),
    ).rejects.toMatchObject({ code: "refused" });

    // Valid sealed API key creates a pending approval with matching sealedDigest.
    const sealed = await sealApiKeyForBroker({
      brokerPublicKey,
      providerId: "anthropic",
      apiKey: "sk-ant-api03-SEALEDSECRET9876543210",
    });
    const pending = await client.sealedPut({
      providerId: "anthropic",
      enc: sealed.enc,
      ct: sealed.ct,
    });
    const decoded = decodePayload(pending.payloadB64);
    expect(decoded.payload.broker).toBe(brokerKeyId);
    expect(decoded.payload.action).toBe("sealed_put");
    expect(decoded.payload.sealedDigest).toBe(sealed.sealedDigest);

    // A tampered ciphertext has a different digest (and fails decryption).
    const encBuf = Buffer.from(sealed.enc, "base64");
    const ctBuf = Buffer.from(sealed.ct, "base64");
    ctBuf[0] = (ctBuf[0] ?? 0) ^ 0xff;
    expect(computeSealedDigest(encBuf, ctBuf)).not.toBe(sealed.sealedDigest);
    await expect(
      client.sealedPut({
        providerId: "anthropic",
        enc: sealed.enc,
        ct: ctBuf.toString("base64"),
      }),
    ).rejects.toMatchObject({ code: "bad_request" });

    // Approve sealed_put -> credential is stored in broker.
    await client.approve({
      id: pending.pendingApproval,
      approverId: phone.approverId,
      signature: phone.sign(decoded.bytes),
    });
    const placeholder = await client.ensureFresh("anthropic");
    expect(placeholder?.type).toBe("api_key");
    expect(placeholder?.type === "api_key" ? placeholder.key : "").not.toBe(
      "sk-ant-api03-SEALEDSECRET9876543210",
    );

    // Placeholder echo inside sealedPut is refused.
    const placeholderKey = placeholder?.type === "api_key" ? (placeholder.key ?? "") : "";
    const echoSealed = await sealApiKeyForBroker({
      brokerPublicKey,
      providerId: "anthropic",
      apiKey: placeholderKey,
    });
    await expect(
      client.sealedPut({ providerId: "anthropic", enc: echoSealed.enc, ct: echoSealed.ct }),
    ).rejects.toMatchObject({ code: "refused" });

    // ProviderAuthManager.setApiKey refuses unsealed keys while approvalsGated is true.
    const fakeProvider: Provider = {
      id: "anthropic",
      name: "Anthropic",
      baseUrl: "https://api.anthropic.com",
      auth: {
        apiKey: { login: async () => ({ type: "api_key", key: "unused" }) },
      },
      getModels: () => [],
    } as unknown as Provider;
    const manager = new ProviderAuthManager({
      modelRuntime: {
        getProviders: () => [fakeProvider],
        getProvider: (id) => (id === "anthropic" ? fakeProvider : undefined),
        login: async () => ({ type: "api_key", key: "unused" }) as Credential,
        logout: async () => {},
        listCredentials: async () => [],
      },
      vault: { client },
    });
    await expect(
      manager.setApiKey("anthropic", "sk-ant-api03-UNSEALEDREJECTED123456"),
    ).rejects.toBeInstanceOf(ProviderAuthError);
    await expect(
      manager.setApiKey("anthropic", "sk-ant-api03-UNSEALEDREJECTED123456"),
    ).rejects.toMatchObject({ status: 409 });

    // Once the last approver is removed, approvals are off again.
    removeVaultApprover(paths, phone.approverId);
    await manager.setApiKey("anthropic", "sk-ant-api03-UNGATEDALLOWED1234567");
  });

  it("relays vault enrollment, approvals, sealed-put, approve, and remove-route through HTTP RouteHandler", async () => {
    const paths = makePaths();
    const { client } = await startBroker(paths);
    const phone = makePhoneKey();

    const dispatchVault = createVaultRoutes(
      {
        credentialVaultEnabled: true,
        vaultStatus: async () => ({
          mode: "vault",
          available: true,
          providers: [],
          routes: [],
          waitingRoutes: [],
        }),
        vaultRelay: {
          brokerKey: () => client.brokerKey(),
          enrollCandidate: (input) => client.enrollCandidate(input.publicKeyX963, input.label),
          approvals: () => client.approvals(),
          requestRouteApproval: (input) => client.requestRouteApproval(input.waitingKey),
          sealedPut: (input) => client.sealedPut(input),
          approve: (input) => client.approve(input),
          removeRoute: (input) => client.removeRoute(input),
        },
      } as unknown as RouteContext,
      createRouteHelpers(),
    );

    const invoke = async (
      method: string,
      path: string,
      body?: unknown,
    ): Promise<{ status: number; json: Record<string, unknown> }> => {
      // Every route must also be registered in routes/registry.ts.
      expect(registeredMethodsForPath(path)?.has(method)).toBe(true);
      const payload = body !== undefined ? JSON.stringify(body) : "";
      const req = Readable.from(payload ? [Buffer.from(payload, "utf8")] : []) as IncomingMessage;
      req.method = method;
      req.headers = { "content-type": "application/json" };
      let status = 200;
      let raw = "";
      const res = {
        req,
        writeHead(code: number) {
          status = code;
          return this;
        },
        end(chunk?: string | Buffer) {
          if (chunk) raw += chunk.toString();
        },
      } as unknown as ServerResponse;
      const handled = await dispatchVault({
        method,
        path,
        url: new URL(`http://localhost${path}`),
        req,
        res,
        principal: { kind: "owner" },
      });
      expect(handled).toBe(true);
      return { status, json: JSON.parse(raw) as Record<string, unknown> };
    };

    const keyRes = await invoke("GET", "/vault/broker-key");
    expect(keyRes.status).toBe(200);
    const brokerPub = Buffer.from(String(keyRes.json.publicKeyB64), "base64");

    const candRes = await invoke("POST", "/vault/approvers/candidates", {
      publicKeyX963: phone.publicKeyX963B64,
      label: "Relay Phone",
    });
    expect(candRes.status).toBe(201);
    expect(candRes.json.id).toBe(phone.approverId);

    addVaultApprover(paths, computeEnrollmentCode(brokerPub, phone.publicKeyX963));

    const sealed = await sealApiKeyForBroker({
      brokerPublicKey: brokerPub,
      providerId: "anthropic",
      apiKey: "sk-ant-api03-RELAYSEALED0123456789",
    });
    const sealedRes = await invoke("POST", "/vault/sealed-put", {
      providerId: "anthropic",
      enc: sealed.enc,
      ct: sealed.ct,
    });
    expect(sealedRes.status).toBe(201);
    const pendingId = String(sealedRes.json.pendingApproval);

    const listRes = await invoke("GET", "/vault/approvals");
    expect(listRes.status).toBe(200);
    const approvals = listRes.json.approvals as Array<{ id: string; payloadB64: string }>;
    expect(approvals).toHaveLength(1);
    const decoded = decodePayload(approvals[0]!.payloadB64);

    const approveRes = await invoke("POST", "/vault/approvals/approve", {
      id: pendingId,
      approverId: phone.approverId,
      signature: phone.sign(decoded.bytes),
    });
    expect(approveRes.status).toBe(200);
    expect(approveRes.json).toEqual({
      approved: true,
      id: pendingId,
      action: "sealed_put",
      providerId: "anthropic",
    });

    const removeRes = await invoke("POST", "/vault/routes/remove", {
      providerId: "anthropic",
      origin: "https://none.example.com",
    });
    expect(removeRes.status).toBe(200);
    expect(removeRes.json).toEqual({ removed: 0 });
  });
});

describe("vault slice 3: store and approval concurrency guards", () => {
  it("discards in-flight OAuth ensureFresh when credential is deleted or replaced during refresh", async () => {
    const paths = makePaths();
    const now = 1_800_000_000_000;
    let releaseRefresh: (() => void) | undefined;
    let refreshStarted!: () => void;
    let refreshStartedPromise = new Promise<void>((resolve) => {
      refreshStarted = resolve;
    });

    const { broker, client } = await startBroker(paths, {
      now: () => now,
      oauthRefresh: async (_providerId, credential) => {
        if (credential.type !== "oauth") throw new Error("expected oauth");
        refreshStarted();
        await new Promise<void>((resolve) => {
          releaseRefresh = resolve;
        });
        return {
          ...credential,
          access: "stale-refreshed-access-token",
          expires: now + 3_600_000,
        };
      },
    });

    // Store initial expiring OAuth credential before enrolling approver.
    await client.put("anthropic", {
      type: "oauth",
      access: "initial-access",
      refresh: "initial-refresh",
      expires: now + 60_000,
    });

    const phone = makePhoneKey();
    await enrollPhone(paths, client, phone, "iPhone", () => now);

    // 1. Race ensureFresh against an approved delete.
    const refreshPromise1 = client.ensureFresh("anthropic", 300_000);
    await refreshStartedPromise;

    const delPending = await client.delete("anthropic");
    const delItem = (await client.approvals()).find((a) => a.id === delPending.pendingApproval)!;
    const delDecoded = decodePayload(delItem.payloadB64);
    await client.approve({
      id: delItem.id,
      approverId: phone.approverId,
      signature: phone.sign(delDecoded.bytes),
    });
    expect(await client.list()).toEqual([]);

    // Release the in-flight refresh; it must NOT resurrect the deleted credential.
    releaseRefresh?.();
    const afterDeleteFresh = await refreshPromise1;
    expect(afterDeleteFresh).toBeUndefined();
    expect(await client.list()).toEqual([]);

    // 2. Race ensureFresh against an approved put replacing the credential.
    refreshStartedPromise = new Promise<void>((resolve) => {
      refreshStarted = resolve;
    });
    const seedPending = await client.put("anthropic", {
      type: "oauth",
      access: "old-account-access",
      refresh: "old-account-refresh",
      expires: now + 60_000,
    });
    const seedItem = (await client.approvals()).find((a) => a.id === seedPending.pendingApproval)!;
    const seedDecoded = decodePayload(seedItem.payloadB64);
    await client.approve({
      id: seedItem.id,
      approverId: phone.approverId,
      signature: phone.sign(seedDecoded.bytes),
    });

    const refreshPromise2 = client.ensureFresh("anthropic", 300_000);
    await refreshStartedPromise;

    const replacePending = await client.put("anthropic", {
      type: "api_key",
      key: "sk-ant-api03-NEWREPLACEMENTKEY1234",
    });
    const replaceItem = (await client.approvals()).find(
      (a) => a.id === replacePending.pendingApproval,
    )!;
    const replaceDecoded = decodePayload(replaceItem.payloadB64);
    await client.approve({
      id: replaceItem.id,
      approverId: phone.approverId,
      signature: phone.sign(replaceDecoded.bytes),
    });

    releaseRefresh?.();
    const afterReplaceFresh = await refreshPromise2;
    expect(afterReplaceFresh?.type).toBe("api_key");
    expect(await client.list()).toEqual([{ providerId: "anthropic", type: "api_key" }]);

    // Verify stored real credential is the newly approved API key, not the stale refresh.
    const internalStore = (
      broker as unknown as { store: { realCredential(id: string): Credential | undefined } }
    ).store;
    expect(internalStore.realCredential("anthropic")).toEqual({
      type: "api_key",
      key: "sk-ant-api03-NEWREPLACEMENTKEY1234",
    });
  });

  it("serializes concurrent approvals for the same provider so generation check is atomic", async () => {
    const paths = makePaths();
    const { client } = await startBroker(paths);
    const phone = makePhoneKey();
    await enrollPhone(paths, client, phone);

    const put1 = await client.put("anthropic", {
      type: "api_key",
      key: "sk-ant-api03-CONCURRENT10000000000",
    });
    const put2 = await client.put("anthropic", {
      type: "api_key",
      key: "sk-ant-api03-CONCURRENT20000000000",
    });
    const pending = await client.approvals();
    const item1 = pending.find((a) => a.id === put1.pendingApproval)!;
    const item2 = pending.find((a) => a.id === put2.pendingApproval)!;
    const decoded1 = decodePayload(item1.payloadB64);
    const decoded2 = decodePayload(item2.payloadB64);

    const results = await Promise.allSettled([
      client.approve({
        id: item1.id,
        approverId: phone.approverId,
        signature: phone.sign(decoded1.bytes),
      }),
      client.approve({
        id: item2.id,
        approverId: phone.approverId,
        signature: phone.sign(decoded2.bytes),
      }),
    ]);

    const fulfilled = results.filter((r) => r.status === "fulfilled");
    const rejected = results.filter((r) => r.status === "rejected");
    expect(fulfilled).toHaveLength(1);
    expect(rejected).toHaveLength(1);
    expect((rejected[0] as PromiseRejectedResult).reason).toMatchObject({ code: "refused" });
  });
});

describe("vault slice 3: root CLI file trust, display labels, migration dedupe, and coverage gaps", () => {
  it("refuses untrusted broker-public-key.json and approver-candidates.json in root CLI (symlink, mode, owner)", async () => {
    const paths = makePaths();
    const { client } = await startBroker(paths);
    const phone = makePhoneKey();
    await client.enrollCandidate(phone.publicKeyX963B64, "Owner iPhone");
    const brokerKey = readBrokerPublicKeyFile(paths);
    const code = computeEnrollmentCode(brokerKey.publicKey, phone.publicKeyX963);

    // 1. Wrong expected role UID refused on broker public key and candidates.
    const currentUid = typeof process.getuid === "function" ? process.getuid() : 0;
    expect(() => addVaultApprover(paths, code, { expectedRoleUid: currentUid + 999 })).toThrow(
      /untrusted/i,
    );

    // 2. Group/world readable approver-candidates.json refused.
    chmodSync(paths.candidatesPath, 0o644);
    expect(() => addVaultApprover(paths, code)).toThrow(/Approver candidates file is untrusted/);
    chmodSync(paths.candidatesPath, 0o600);

    // 3. Symlink approver-candidates.json refused.
    const candCopy = join(paths.persistentRoot, "cand-copy.json");
    writeFileSync(candCopy, readFileSync(paths.candidatesPath), { mode: 0o600 });
    rmSync(paths.candidatesPath);
    symlinkSync(candCopy, paths.candidatesPath);
    expect(() => addVaultApprover(paths, code)).toThrow(/Approver candidates file is untrusted/);
    rmSync(paths.candidatesPath);
    writeFileSync(paths.candidatesPath, readFileSync(candCopy), { mode: 0o600 });

    // 4. Group/world readable broker-public-key.json refused.
    chmodSync(paths.brokerPublicKeyPath, 0o644);
    expect(() => addVaultApprover(paths, code)).toThrow(/Broker public key file is untrusted/);
    chmodSync(paths.brokerPublicKeyPath, 0o600);

    // 5. Symlink broker-public-key.json refused.
    const keyCopy = join(paths.persistentRoot, "key-copy.json");
    writeFileSync(keyCopy, readFileSync(paths.brokerPublicKeyPath), { mode: 0o600 });
    rmSync(paths.brokerPublicKeyPath);
    symlinkSync(keyCopy, paths.brokerPublicKeyPath);
    expect(() => addVaultApprover(paths, code)).toThrow(/Broker public key file is untrusted/);
    rmSync(paths.brokerPublicKeyPath);
    writeFileSync(paths.brokerPublicKeyPath, readFileSync(keyCopy), { mode: 0o600 });

    // 6. Valid mode + matching owner succeeds and writes approvers.json with target permissions.
    const enrolled = addVaultApprover(paths, code, { expectedRoleUid: currentUid });
    expect(enrolled.id).toBe(phone.approverId);
    expect(statSync(paths.approversPath).mode & 0o777).toBe(0o600);

    // Confirm writeVaultApprovers honors 0o644 in production mode without failing.
    const prodPaths: VaultPaths = { ...paths, mode: "production" };
    writeVaultApprovers(prodPaths, [enrolled]);
    expect(statSync(prodPaths.approversPath).mode & 0o777).toBe(0o644);
  });

  it("refuses forged ECDSA signatures with forbidden while leaving the pending request intact for the real approver", async () => {
    const paths = makePaths();
    const { client } = await startBroker(paths);
    const realPhone = makePhoneKey();
    const attackerPhone = makePhoneKey();
    await enrollPhone(paths, client, realPhone);

    const pending = await client.put("anthropic", {
      type: "api_key",
      key: "sk-ant-api03-FORGETEST000000000001",
    });
    const item = (await client.approvals()).find((a) => a.id === pending.pendingApproval)!;
    const decoded = decodePayload(item.payloadB64);

    // Forged signature (signed by wrong key) fails with forbidden.
    await expect(
      client.approve({
        id: item.id,
        approverId: realPhone.approverId,
        signature: attackerPhone.sign(decoded.bytes),
      }),
    ).rejects.toMatchObject({ code: "forbidden" });

    // Pending request is still intact and can be approved by the real phone.
    expect((await client.approvals()).some((a) => a.id === item.id)).toBe(true);
    const approved = await client.approve({
      id: item.id,
      approverId: realPhone.approverId,
      signature: realPhone.sign(decoded.bytes),
    });
    expect(approved.approved).toBe(true);
    expect((await client.list()).map((c) => c.providerId)).toEqual(["anthropic"]);
  });

  it("labels Mac put/migration_put OAuth accounts as unverified, shows Copilot extra origin, and falls back to account not reported", async () => {
    const paths = makePaths();
    const now = 1_800_000_000_000;
    const { client } = await startBroker(paths, {
      now: () => now,
      providerLogin: async () => ({
        type: "oauth",
        access: "tid=1;proxy-ep=proxy.enterprise.githubcopilot.com;exp=9999999999",
        refresh: "copilot-refresh-token",
        expires: now + 3_600_000,
      }),
    });
    const phone = makePhoneKey();
    await enrollPhone(paths, client, phone, "iPhone", () => now);

    // 1. Mac put with claimed email JWT + Copilot extra origin.
    const fakeJwt = `hdr.${Buffer.from(JSON.stringify({ email: "spoof@example.com" })).toString("base64url")}.sig`;
    const putOAuth = await client.put("anthropic", {
      type: "oauth",
      access: fakeJwt,
      refresh: "r1",
      expires: now + 3_600_000,
    });
    const putCopilot = await client.put("github-copilot", {
      type: "oauth",
      access: "tid=1;proxy-ep=proxy.acme.githubcopilot.com;exp=9999999999",
      refresh: "r2",
      expires: now + 3_600_000,
    });
    const migHash = createHash("sha256").update("mig-oauth").digest("hex");
    const migOAuth = await client.migrationPut(
      "openai",
      {
        type: "oauth",
        access: fakeJwt,
        refresh: "r3",
        expires: now + 3_600_000,
      },
      migHash,
    );
    const signInCopilot = await client.signIn({
      providerId: "github-copilot",
      method: "oauth",
      interaction: { notify: () => {}, prompt: async () => "" },
    });

    const approvals = await client.approvals();
    const putOAuthPayload = decodePayload(
      approvals.find((a) => a.id === putOAuth.pendingApproval)!.payloadB64,
    ).payload;
    expect(putOAuthPayload.display.rows).toContainEqual({
      label: "Account",
      value: "spoof@example.com (claimed by Mac, unverified)",
      warn: true,
    });

    const migOAuthPayload = decodePayload(
      approvals.find((a) => a.id === migOAuth.pendingApproval)!.payloadB64,
    ).payload;
    expect(migOAuthPayload.display.rows).toContainEqual({
      label: "Account",
      value: "spoof@example.com (claimed by Mac, unverified)",
      warn: true,
    });

    const putCopilotPayload = decodePayload(
      approvals.find((a) => a.id === putCopilot.pendingApproval)!.payloadB64,
    ).payload;
    expect(putCopilotPayload.display.rows).toContainEqual({
      label: "Account",
      value: "account not reported",
    });
    expect(putCopilotPayload.display.rows).toContainEqual({
      label: "Extra Copilot host",
      value: "https://api.acme.githubcopilot.com",
      warn: true,
    });

    const signInCopilotPayload = decodePayload(
      approvals.find((a) => a.id === signInCopilot.pendingApproval)!.payloadB64,
    ).payload;
    expect(signInCopilotPayload.display.rows).toContainEqual({
      label: "Account",
      value: "account not reported",
    });
    expect(signInCopilotPayload.display.rows).toContainEqual({
      label: "Extra Copilot host",
      value: "https://api.enterprise.githubcopilot.com",
      warn: true,
    });
  });

  it("deduplicates repeated migrationPut while gated and keeps auth.json and placeholders intact on gated migration and VaultCredentialStore writes", async () => {
    const paths = makePaths();
    const { client } = await startBroker(paths);

    // Pre-seed one credential before enrolling approver so VaultCredentialStore has a placeholder.
    await client.put("openai", {
      type: "api_key",
      key: "sk-proj-EXISTINGKEY00000000000001",
    });

    const phone = makePhoneKey();
    await enrollPhone(paths, client, phone);

    // Set up an auth.json with a known provider to migrate.
    const authDir = mkdtempSync(join(tmpdir(), "vault-s3-auth-"));
    dirs.push(authDir);
    const authPath = join(authDir, "auth.json");
    const authContent = {
      anthropic: { type: "api_key", key: "sk-ant-api03-MIGRATEKEY00000000001" },
    };
    writeFileSync(authPath, `${JSON.stringify(authContent, null, 2)}\n`, { mode: 0o600 });

    // Run migration twice (simulating server restarts): must NOT create duplicate pending approvals.
    const mig1 = await migrateAuthJsonToVault({ authPath, broker: client });
    expect(mig1.moved).toEqual([]);
    expect(mig1.failed).toHaveLength(1);
    const pendingAfterFirst = await client.approvals();
    expect(pendingAfterFirst).toHaveLength(1);

    const mig2 = await migrateAuthJsonToVault({ authPath, broker: client });
    expect(mig2.moved).toEqual([]);
    expect(mig2.failed).toHaveLength(1);
    const pendingAfterSecond = await client.approvals();
    expect(pendingAfterSecond).toHaveLength(1);
    expect(pendingAfterSecond[0]!.id).toBe(pendingAfterFirst[0]!.id);

    // auth.json is untouched and migration was NOT marked complete.
    expect(JSON.parse(readFileSync(authPath, "utf8"))).toEqual(authContent);
    expect((await client.migrationState()).completed).toBe(false);

    // VaultCredentialStore.modify and delete when gated keep placeholders & auth.json untouched.
    const authRecords = new Map<string, unknown>([
      ["openai", { type: "api_key", key: "old-local-copy" }],
    ]);
    let authModified = 0;
    let authDeleted = 0;
    const fakeAuthJson = {
      rawCredential: (id: string) => authRecords.get(id),
      read: async (id: string) => authRecords.get(id) as Credential | undefined,
      list: async () =>
        [...authRecords.entries()].map(([providerId, cred]) => ({
          providerId,
          type: (cred as Credential).type,
        })),
      modify: async (
        id: string,
        fn: (current: Credential | undefined) => Promise<Credential | undefined>,
      ) => {
        authModified += 1;
        const next = await fn(authRecords.get(id) as Credential | undefined);
        if (next) authRecords.set(id, next);
        return next;
      },
      delete: async (id: string) => {
        authDeleted += 1;
        authRecords.delete(id);
      },
    };
    const combined = new VaultCredentialStore({ broker: client, authJson: fakeAuthJson });
    const initialPlaceholder = await combined.read("openai");
    expect(initialPlaceholder?.type).toBe("api_key");

    const modifiedResult = await combined.modify("openai", async () => ({
      type: "api_key",
      key: "sk-proj-REPLACEMENT00000000000002",
    }));
    expect(modifiedResult).toEqual(initialPlaceholder);
    await combined.delete("openai");
    expect(authModified).toBe(0);
    expect(authDeleted).toBe(0);
    expect(await combined.read("openai")).toEqual(initialPlaceholder);
    expect((await client.list()).map((c) => c.providerId)).toEqual(["openai"]);
  });

  it("gates put and delete into pendingApproval under corrupt approvers.json while below the 32-request cap", async () => {
    const paths = makePaths();
    const { client } = await startBroker(paths);
    await client.put("anthropic", {
      type: "api_key",
      key: "sk-ant-api03-BEFORECRPT00000000001",
    });

    // Write corrupt approvers.json directly: broker fails closed and gates writes.
    writeFileSync(paths.approversPath, "{corrupt json");
    const putRes = await client.put("openai", {
      type: "api_key",
      key: "sk-proj-UNDERCORRUPT0000000000001",
    });
    expect(putRes.pendingApproval).toMatch(/^[0-9a-f]{32}$/);

    const delRes = await client.delete("anthropic");
    expect(delRes.pendingApproval).toMatch(/^[0-9a-f]{32}$/);

    // Neither write took effect.
    expect((await client.list()).map((c) => c.providerId)).toEqual(["anthropic"]);
    expect(await client.approvals()).toHaveLength(2);
  });

  it("deduplicates migrationPut by broker-computed canonical credential hash, never trusting caller sourceHash", async () => {
    const paths = makePaths();
    const { client } = await startBroker(paths);
    const phone = makePhoneKey();
    await enrollPhone(paths, client, phone);

    const authDir = mkdtempSync(join(tmpdir(), "vault-s3-mig-spoof-"));
    dirs.push(authDir);
    const authPath = join(authDir, "auth.json");
    const realCred = { type: "api_key" as const, key: "sk-ant-api03-REALMIGRATE0000000002" };
    writeFileSync(authPath, `${JSON.stringify({ anthropic: realCred }, null, 2)}\n`, {
      mode: 0o600,
    });

    // Attacker pre-submits a fake migrationPut claiming the exact sourceHash of the real auth.json entry.
    const realSourceHash = createHash("sha256")
      .update(JSON.stringify(realCred), "utf8")
      .digest("hex");
    const spoofedRes = await client.migrationPut(
      "anthropic",
      { type: "api_key", key: "sk-ant-api03-SPOOFEDKEY00000000001" },
      realSourceHash,
    );
    expect(spoofedRes.pendingApproval).toMatch(/^[0-9a-f]{32}$/);

    // Real auth.json migration must NOT collapse onto the spoofed pending approval.
    await migrateAuthJsonToVault({ authPath, broker: client });
    const approvals = await client.approvals();
    expect(approvals).toHaveLength(2);
    const realPending = approvals.find((item) => item.id !== spoofedRes.pendingApproval);
    expect(realPending).toBeDefined();
    expect(decodePayload(realPending!.payloadB64).payload.display.rows).toContainEqual({
      label: "Key",
      value: "ends in ...0002",
    });

    // Repeating migrationPut with the same credential in different key order (and a different
    // caller sourceHash) deduplicates onto the real pending approval via canonical JSON hashing.
    const reorderedCred = { key: realCred.key, type: realCred.type };
    const differentSourceHash = createHash("sha256").update("unrelated-caller-hash").digest("hex");
    const dedupedRes = await client.migrationPut("anthropic", reorderedCred, differentSourceHash);
    expect(dedupedRes.pendingApproval).toBe(realPending!.id);
    expect(await client.approvals()).toHaveLength(2);
  });

  it("returns 409 on all 7 vault relay routes in standard mode when vaultRelay is undefined", async () => {
    const dispatchVault = createVaultRoutes(
      {
        credentialVaultEnabled: true,
        vaultStatus: async () => ({
          mode: "standard",
          available: false,
          providers: [],
          routes: [],
          waitingRoutes: [],
        }),
        vaultRelay: undefined,
      } as unknown as RouteContext,
      createRouteHelpers(),
    );

    const routes: Array<[string, string, unknown?]> = [
      ["GET", "/vault/broker-key"],
      ["POST", "/vault/approvers/candidates", { publicKeyX963: "", label: "Phone" }],
      ["GET", "/vault/approvals"],
      ["POST", "/vault/approvals/route", { waitingKey: "abc" }],
      ["POST", "/vault/sealed-put", { providerId: "anthropic", enc: "", ct: "" }],
      ["POST", "/vault/approvals/approve", { id: "a", approverId: "b", signature: "c" }],
      ["POST", "/vault/routes/remove", { providerId: "anthropic" }],
    ];

    for (const [method, path, body] of routes) {
      expect(registeredMethodsForPath(path)?.has(method)).toBe(true);
      const payload = body !== undefined ? JSON.stringify(body) : "";
      const req = Readable.from(payload ? [Buffer.from(payload, "utf8")] : []) as IncomingMessage;
      req.method = method;
      req.headers = { "content-type": "application/json" };
      let status = 200;
      let raw = "";
      const res = {
        req,
        writeHead(code: number) {
          status = code;
          return this;
        },
        end(chunk?: string | Buffer) {
          if (chunk) raw += chunk.toString();
        },
      } as unknown as ServerResponse;
      const handled = await dispatchVault({
        method,
        path,
        url: new URL(`http://localhost${path}`),
        req,
        res,
        principal: { kind: "owner" },
      });
      expect(handled).toBe(true);
      expect(status).toBe(409);
      expect(JSON.parse(raw)).toMatchObject({ error: expect.stringContaining("not enabled") });
    }
  });
});
