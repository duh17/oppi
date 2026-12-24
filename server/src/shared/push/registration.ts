/**
 * `PUT /me/push-registration` checks (protocol/push/spec.md §5). The phone's enrolled P-256
 * device key signs its push keys and send token, so a TLS-terminating proxy on the paired
 * channel cannot substitute any of them.
 */

import { createHash } from "node:crypto";
import { verifyDeviceSignature } from "../storage/device-auth.js";
import type { DevicePublicKey, PushEvent, PushRegistrationRequest, PushSuite } from "../types.js";
import { PUSH_PQ_PUBLIC_KEY_BYTES, PUSH_PUBLIC_KEY_BYTES, pushKeyId } from "./envelope.js";
import { SettingValidationError } from "../settings/validation-error.js";
import {
  validatePushEvents,
  validatePushLiveActivity,
  validatePushSuites,
} from "./registration-settings.js";

/** How far `issuedAt` may be from the server clock. */
export const PUSH_REGISTRATION_MAX_SKEW_MS = 10 * 60 * 1000;
const MAX_SEND_TOKEN_LENGTH = 512;

export type PushRegistrationCheck =
  | {
      ok: true;
      keyId: string;
      publicKey: string;
      sendToken: string;
      liveActivity: boolean;
      events: PushEvent[];
      suites: PushSuite[];
      /** The X-Wing key, when the phone registered one: base64url, and its `kid`. */
      pq?: { keyId: string; publicKey: string };
    }
  | { ok: false; status: 400 | 401 | 409; error: string };

/** The exact bytes the device key signs. */
export function pushRegistrationMessage(input: {
  deviceId: string;
  serverFingerprint: string;
  keyId: string;
  publicKey: Uint8Array;
  sendToken: string;
  relay: string;
  issuedAt: number;
}): Buffer {
  return Buffer.from(
    [
      "oppi-push-registration-v1",
      input.deviceId,
      input.serverFingerprint,
      input.keyId,
      createHash("sha256").update(input.publicKey).digest("base64url"),
      createHash("sha256").update(input.sendToken, "utf8").digest("base64url"),
      input.relay,
      String(input.issuedAt),
    ].join("\n"),
    "utf8",
  );
}

/**
 * The exact bytes the device key signs for its X-Wing push key, in `pqSignature`. A message of
 * its own, not a line in the first: an older server rebuilds the first message exactly and would
 * refuse one with more lines. It names the X25519 key and the send token too, so the two
 * signatures cover one registration.
 */
export function pushRegistrationPqMessage(input: {
  deviceId: string;
  serverFingerprint: string;
  pqKeyId: string;
  pqPublicKey: Uint8Array;
  keyId: string;
  sendToken: string;
  relay: string;
  issuedAt: number;
}): Buffer {
  return Buffer.from(
    [
      "oppi-push-registration-pq-v1",
      input.deviceId,
      input.serverFingerprint,
      input.pqKeyId,
      createHash("sha256").update(input.pqPublicKey).digest("base64url"),
      input.keyId,
      createHash("sha256").update(input.sendToken, "utf8").digest("base64url"),
      input.relay,
      String(input.issuedAt),
    ].join("\n"),
    "utf8",
  );
}

export function checkPushRegistration(input: {
  body: Partial<Record<keyof PushRegistrationRequest, unknown>>;
  deviceId: string;
  devicePublicKey: DevicePublicKey;
  serverFingerprint: string;
  primaryRelay: string;
  now: number;
}): PushRegistrationCheck {
  const { body } = input;
  const { keyId, publicKey, sendToken, relay, issuedAt, signature } = body;
  const { pqKeyId, pqPublicKey, pqSignature } = body;
  let liveActivity: boolean;
  let events: PushEvent[];
  let suites: PushSuite[];
  try {
    liveActivity = validatePushLiveActivity(body.liveActivity);
    events = validatePushEvents(body.events);
    suites = validatePushSuites(body.suites);
  } catch (error) {
    if (!(error instanceof SettingValidationError)) throw error;
    return { ok: false, status: 400, error: error.message };
  }
  if (
    typeof keyId !== "string" ||
    typeof publicKey !== "string" ||
    typeof sendToken !== "string" ||
    typeof relay !== "string" ||
    typeof signature !== "string" ||
    typeof issuedAt !== "number" ||
    !Number.isSafeInteger(issuedAt)
  ) {
    return {
      ok: false,
      status: 400,
      error: "keyId, publicKey, sendToken, relay, issuedAt, signature required",
    };
  }
  const publicKeyBytes = Buffer.from(publicKey, "base64url");
  if (publicKeyBytes.length !== PUSH_PUBLIC_KEY_BYTES) {
    return { ok: false, status: 400, error: "publicKey must be a 32-byte X25519 key" };
  }
  if (pushKeyId(publicKeyBytes) !== keyId) {
    return { ok: false, status: 400, error: "keyId does not match publicKey" };
  }
  // The X-Wing key is optional, but one that is present and wrong fails the request, like a
  // wrong `publicKey`: a phone that sent it expects post-quantum pushes.
  let pq: { keyId: string; publicKey: Buffer; signature: Buffer } | undefined;
  if (pqKeyId !== undefined || pqPublicKey !== undefined || pqSignature !== undefined) {
    if (
      typeof pqKeyId !== "string" ||
      typeof pqPublicKey !== "string" ||
      typeof pqSignature !== "string"
    ) {
      return { ok: false, status: 400, error: "pqKeyId, pqPublicKey, pqSignature go together" };
    }
    const pqPublicKeyBytes = Buffer.from(pqPublicKey, "base64url");
    if (pqPublicKeyBytes.length !== PUSH_PQ_PUBLIC_KEY_BYTES) {
      return { ok: false, status: 400, error: "pqPublicKey must be a 1216-byte X-Wing key" };
    }
    if (pushKeyId(pqPublicKeyBytes) !== pqKeyId) {
      return { ok: false, status: 400, error: "pqKeyId does not match pqPublicKey" };
    }
    pq = {
      keyId: pqKeyId,
      publicKey: pqPublicKeyBytes,
      signature: Buffer.from(pqSignature, "base64url"),
    };
  }
  if (sendToken.length === 0 || sendToken.length > MAX_SEND_TOKEN_LENGTH || /\s/.test(sendToken)) {
    return { ok: false, status: 400, error: "sendToken invalid" };
  }
  if (Math.abs(input.now - issuedAt) > PUSH_REGISTRATION_MAX_SKEW_MS) {
    return { ok: false, status: 401, error: "issuedAt outside the allowed clock skew" };
  }
  const signatureBytes = Buffer.from(signature, "base64url");
  const message = pushRegistrationMessage({
    deviceId: input.deviceId,
    serverFingerprint: input.serverFingerprint,
    keyId,
    publicKey: publicKeyBytes,
    sendToken,
    relay,
    issuedAt,
  });
  if (
    signatureBytes.length !== 64 ||
    !verifyDeviceSignature(input.devicePublicKey, message, signatureBytes)
  ) {
    return { ok: false, status: 401, error: "bad_signature" };
  }
  // Unsigned, a proxy could swap in its own X-Wing key and read every 0x03 push.
  if (
    pq &&
    (pq.signature.length !== 64 ||
      !verifyDeviceSignature(
        input.devicePublicKey,
        pushRegistrationPqMessage({
          deviceId: input.deviceId,
          serverFingerprint: input.serverFingerprint,
          pqKeyId: pq.keyId,
          pqPublicKey: pq.publicKey,
          keyId,
          sendToken,
          relay,
          issuedAt,
        }),
        pq.signature,
      ))
  ) {
    return { ok: false, status: 401, error: "bad_signature" };
  }
  // Checked after the signature, so only the device learns the server's relay changed.
  if (relay !== input.primaryRelay) {
    return { ok: false, status: 409, error: "relay_mismatch" };
  }
  // `liveActivity`, `events`, and `suites` are outside the signature on purpose: flipping the
  // card on gets refused at the relay, which holds the real tokens, and dropping the card, an
  // event, or a suite only withholds pushes, which a proxy could already do by dropping the
  // request. A proxy that strips `xwing-aes-256-gcm` or all three `pq` fields only downgrades
  // pushes to 0x02, the classical suite; noticing that would need a statement the phone checks.
  return {
    ok: true,
    keyId,
    publicKey: publicKeyBytes.toString("base64url"),
    sendToken,
    liveActivity,
    events,
    suites,
    ...(pq ? { pq: { keyId: pq.keyId, publicKey: pq.publicKey.toString("base64url") } } : {}),
  };
}
