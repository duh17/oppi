/**
 * Server side of the push test vectors (protocol/push/spec.md §7). Run only through
 * protocol/push/scripts/generate-vectors.sh, after the CryptoKit vectors exist: the recipient
 * public keys come from CryptoKit, so generation itself checks key compatibility.
 *
 * Writes envelopes sealed and signed by the production sealing code with test keys. Apple
 * tests verify and open them; the negative cases must fail with the named reason. The top
 * level holds suite 0x02 (X25519, AES-256-GCM) cases; `xwing` holds suite 0x03 (X-Wing,
 * AES-256-GCM) cases, so an app that opens only 0x01 and 0x02 still passes the top level.
 */

import { createHash, createPrivateKey, createPublicKey, sign, type KeyObject } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
  PUSH_ENVELOPE_LAYOUTS,
  PUSH_ENVELOPE_SUITE_BYTES,
  PUSH_HEADER_BYTES,
  PUSH_PADDED_PLAINTEXT_BYTES,
  encodePushPlaintextJSON,
  padPushPlaintext,
  pushKeyId,
  sealPaddedPlaintext,
  sealPushEnvelope,
  type PushPlaintext,
} from "../src/push/envelope.js";
import { xwingPublicKey } from "../src/push/hpke.js";
import type { PushSealSuite } from "../src/push/suites.js";

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const vectorsDir = path.join(repoRoot, "protocol/push/vectors");

interface TestKey {
  privateKey: string;
  publicKey: string;
  keyId: string;
}

interface CryptoKitVectors {
  recipient: TestKey;
  other: TestKey;
  xwing: { recipient: TestKey; other: TestKey };
}

const cryptokit = JSON.parse(
  readFileSync(path.join(vectorsDir, "cryptokit-hpke.json"), "utf8"),
) as CryptoKitVectors;
const publicKeyOf = (key: TestKey) => Buffer.from(key.publicKey, "base64url");
const recipientPublicKey = publicKeyOf(cryptokit.recipient);
const otherPublicKey = publicKeyOf(cryptokit.other);
const xwingRecipientPublicKey = publicKeyOf(cryptokit.xwing.recipient);
const xwingOtherPublicKey = publicKeyOf(cryptokit.xwing.other);
for (const key of [cryptokit.recipient, cryptokit.xwing.recipient]) {
  if (pushKeyId(publicKeyOf(key)) !== key.keyId) {
    throw new Error("server keyId disagrees with CryptoKit keyId");
  }
}
const derivedXWing = await xwingPublicKey(
  Buffer.from(cryptokit.xwing.recipient.privateKey, "base64url"),
);
if (!derivedXWing.equals(xwingRecipientPublicKey)) {
  throw new Error("server X-Wing public key from the seed disagrees with CryptoKit's");
}

function ed25519FromSeed(seed: Buffer): KeyObject {
  const pkcs8 = Buffer.concat([Buffer.from("302e020100300506032b657004220420", "hex"), seed]);
  return createPrivateKey({ key: pkcs8, format: "der", type: "pkcs8" });
}

function rawPublicKey(privateKey: KeyObject): Buffer {
  const jwk = createPublicKey(privateKey).export({ format: "jwk" });
  return Buffer.from(jwk.x as string, "base64url");
}

// Test-only signing keys.
const serverSeed = Buffer.alloc(32, 0x42);
const serverKey = ed25519FromSeed(serverSeed);
const serverPublicKey = rawPublicKey(serverKey);
const impostorKey = ed25519FromSeed(Buffer.alloc(32, 0x24));

/** Fixed receiver clock for every case. */
const NOW = 1_760_000_000_000;
const SIGNATURE_BYTES = 64;
const SIGNATURE_LABEL = Buffer.from("oppi-push-envelope-v1-sig\0", "utf8");
/** Signs everything before the last 64 bytes again, whatever byte 0 now says. */
function resign(envelope: Buffer, key: KeyObject = serverKey): Buffer {
  const signed = envelope.subarray(0, envelope.length - SIGNATURE_BYTES);
  return Buffer.concat([signed, sign(null, Buffer.concat([SIGNATURE_LABEL, signed]), key)]);
}

/** A copy with byte 0 set to `suite`'s byte and `kid` replaced, signed again. */
function relabel(envelope: Buffer, label: { suite?: PushSealSuite; keyId?: string }): Buffer {
  const copy = Buffer.from(envelope);
  if (label.suite) copy[0] = PUSH_ENVELOPE_SUITE_BYTES[label.suite];
  if (label.keyId) Buffer.from(label.keyId, "base64url").copy(copy, 1);
  return resign(copy);
}

function base(overrides: Partial<PushPlaintext> = {}): PushPlaintext {
  return {
    v: 1,
    ts: NOW - 5_000,
    event: "blocked",
    kind: "permission",
    sessionId: "s_vector",
    workspaceId: "w_vector",
    title: "Needs Approval",
    subtitle: "Fix the flaky test",
    body: "Waiting for your approval.",
    ...overrides,
  };
}

const pairingApproval: PushPlaintext = {
  v: 1,
  ts: NOW - 5_000,
  event: "pairing_approval",
  approvalId: "pa_vector",
  title: "Approve New Device?",
  body: "iPad wants to pair (invite, 100.64.0.7).",
};

async function seal(
  plaintext: PushPlaintext,
  to: Buffer = recipientPublicKey,
  suite: PushSealSuite = "aes-256-gcm",
): Promise<Buffer> {
  const sealed = await sealPushEnvelope({
    suite,
    recipientPublicKey: to,
    plaintext,
    signingKey: serverKey,
  });
  return Buffer.from(sealed, "base64url");
}

async function sealPadded(padded: Buffer): Promise<Buffer> {
  const sealed = await sealPaddedPlaintext({
    suite: "aes-256-gcm",
    recipientPublicKey,
    paddedPlaintext: padded,
    signingKey: serverKey,
  });
  return Buffer.from(sealed, "base64url");
}

type Valid = { name: string; envelope: string; plaintext: unknown };
type Invalid = { name: string; envelope: string; reason: string };

function validCase(name: string, plaintext: PushPlaintext, envelope: Buffer): Valid {
  return {
    name,
    envelope: envelope.toString("base64url"),
    plaintext: JSON.parse(encodePushPlaintextJSON(plaintext).toString("utf8")),
  };
}

function invalidCase(name: string, envelope: Buffer, reason: string): Invalid {
  return { name, envelope: envelope.toString("base64url"), reason };
}

// Suite 0x02: X25519 and AES-256-GCM.

const valid: Valid[] = [];
async function addValid(name: string, plaintext: PushPlaintext): Promise<Buffer> {
  const envelope = await seal(plaintext);
  valid.push(validCase(name, plaintext, envelope));
  return envelope;
}

const blocked = await addValid("blocked-permission", base());
await addValid(
  "notify-no-workspace",
  base({
    event: "notify",
    kind: undefined,
    workspaceId: undefined,
    title: "Push relay fix landed",
    body: "Read the summary in the session.",
  }),
);
await addValid(
  "long-subtitle-shortened",
  base({
    kind: "question",
    title: "Question",
    subtitle: "名".repeat(400),
    body: "Waiting for your answer.",
  }),
);
await addValid(
  "blocked-auth",
  base({ kind: "auth", title: "Sign-in Needed", body: "Waiting for you to sign in." }),
);
// Non-session events carry no sessionId.
await addValid("pairing-approval", pairingApproval);
await addValid("device-enrolled", {
  v: 1,
  ts: NOW - 5_000,
  event: "device_enrolled",
  deviceId: "dev_vector",
  title: "New Device Paired",
  body: "iPad paired (tailscale, alex@example.com).",
});
await addValid("plugin-disabled", {
  v: 1,
  ts: NOW - 5_000,
  event: "plugin_disabled",
  plugin: "flaky-plugin",
  title: "Plugin Disabled",
  body: "flaky-plugin crashed the server: boom — turned off. Fix it, then run oppi extensions enable flaky-plugin.",
});
await addValid("vault-changed", {
  v: 1,
  ts: NOW - 5_000,
  event: "vault_changed",
  providerId: "anthropic",
  title: "Credential Vault",
  body: "anthropic: approval waiting.",
});

const x25519Layout = PUSH_ENVELOPE_LAYOUTS["aes-256-gcm"];
const invalid: Invalid[] = [];
function addInvalid(name: string, envelope: Buffer, reason: string): void {
  invalid.push(invalidCase(name, envelope, reason));
}

const flipped = Buffer.from(blocked);
flipped[x25519Layout.ciphertextOffset + 10] ^= 0x01;
addInvalid("tampered-ciphertext", flipped, "signature");

const badSig = Buffer.from(blocked);
badSig[x25519Layout.envelopeBytes - 1] ^= 0x01;
addInvalid("tampered-signature", badSig, "signature");

addInvalid("resigned-tampered-ciphertext", resign(flipped), "decrypt");
addInvalid("wrong-signer", resign(blocked, impostorKey), "signature");
addInvalid("other-recipient-key", await seal(base(), otherPublicKey), "unknownKey");

addInvalid(
  "other-recipient-key-relabelled",
  relabel(await seal(base(), otherPublicKey), { keyId: cryptokit.recipient.keyId }),
  "decrypt",
);

addInvalid("stale", await seal(base({ ts: NOW - 3_901_000 })), "stale");
addInvalid("future", await seal(base({ ts: NOW + 301_000 })), "stale");
addInvalid("oversize", Buffer.concat([blocked, Buffer.alloc(1)]), "size");
addInvalid("truncated", blocked.subarray(0, x25519Layout.envelopeBytes - 1), "size");

// Byte 0 names the suite (0x01 ChaCha20-Poly1305, 0x02 AES-256-GCM, 0x03 X-Wing); 0x04 is none.
const unknownSuite = Buffer.from(blocked);
unknownSuite[0] = 0x04;
addInvalid("unknown-suite", resign(unknownSuite), "version");

const nonzeroPadding = padPushPlaintext(encodePushPlaintextJSON(base()));
nonzeroPadding[PUSH_PADDED_PLAINTEXT_BYTES - 1] = 0x01;
addInvalid("nonzero-padding", await sealPadded(nonzeroPadding), "plaintext");

const overlongLength = Buffer.alloc(PUSH_PADDED_PLAINTEXT_BYTES);
overlongLength.writeUInt16BE(511, 0);
addInvalid("length-over-510", await sealPadded(overlongLength), "plaintext");

addInvalid(
  "not-json",
  await sealPadded(padPushPlaintext(Buffer.from("not json", "utf8"))),
  "plaintext",
);
addInvalid(
  "plaintext-version-2",
  await sealPadded(padPushPlaintext(Buffer.from(JSON.stringify({ ...base(), v: 2 }), "utf8"))),
  "plaintext",
);

// Suite 0x03: X-Wing and AES-256-GCM, sealed to the CryptoKit X-Wing recipient.

const xwingLayout = PUSH_ENVELOPE_LAYOUTS["xwing-aes-256-gcm"];
const sealXWing = (plaintext: PushPlaintext, to: Buffer = xwingRecipientPublicKey) =>
  seal(plaintext, to, "xwing-aes-256-gcm");

const xwingBlocked = await sealXWing(base());
const xwingValid: Valid[] = [validCase("xwing-blocked-permission", base(), xwingBlocked)];
const xwingNotify = base({
  event: "notify",
  kind: undefined,
  workspaceId: undefined,
  title: "Push relay fix landed",
  body: "Read the summary in the session.",
});
xwingValid.push(validCase("xwing-notify-no-workspace", xwingNotify, await sealXWing(xwingNotify)));
xwingValid.push(
  validCase("xwing-pairing-approval", pairingApproval, await sealXWing(pairingApproval)),
);

const xwingInvalid: Invalid[] = [];
function addXWingInvalid(name: string, envelope: Buffer, reason: string): void {
  xwingInvalid.push(invalidCase(name, envelope, reason));
}

// `enc` is the ML-KEM-768 ciphertext (1,088 bytes), then the X25519 one (32): one flip in each.
const mlKemFlipped = Buffer.from(xwingBlocked);
mlKemFlipped[PUSH_HEADER_BYTES + 10] ^= 0x01;
addXWingInvalid("xwing-tampered-mlkem-ciphertext", mlKemFlipped, "signature");
addXWingInvalid("xwing-resigned-tampered-mlkem-ciphertext", resign(mlKemFlipped), "decrypt");
const x25519Flipped = Buffer.from(xwingBlocked);
x25519Flipped[xwingLayout.ciphertextOffset - 5] ^= 0x01;
addXWingInvalid("xwing-resigned-tampered-x25519-ciphertext", resign(x25519Flipped), "decrypt");
const xwingCtFlipped = Buffer.from(xwingBlocked);
xwingCtFlipped[xwingLayout.ciphertextOffset + 10] ^= 0x01;
addXWingInvalid("xwing-resigned-tampered-ciphertext", resign(xwingCtFlipped), "decrypt");

addXWingInvalid("xwing-wrong-signer", resign(xwingBlocked, impostorKey), "signature");
addXWingInvalid(
  "xwing-other-recipient-key",
  await sealXWing(base(), xwingOtherPublicKey),
  "unknownKey",
);
addXWingInvalid(
  "xwing-other-recipient-key-relabelled",
  relabel(await sealXWing(base(), xwingOtherPublicKey), {
    keyId: cryptokit.xwing.recipient.keyId,
  }),
  "decrypt",
);
addXWingInvalid("xwing-stale", await sealXWing(base({ ts: NOW - 3_901_000 })), "stale");
addXWingInvalid("xwing-oversize", Buffer.concat([xwingBlocked, Buffer.alloc(1)]), "size");
addXWingInvalid("xwing-truncated", xwingBlocked.subarray(0, xwingLayout.envelopeBytes - 1), "size");
// Size follows byte 0: each suite's byte on the other suite's length.
addXWingInvalid(
  "xwing-byte-on-x25519-length",
  relabel(blocked, { suite: "xwing-aes-256-gcm" }),
  "size",
);
addXWingInvalid(
  "x25519-byte-on-xwing-length",
  relabel(xwingBlocked, { suite: "aes-256-gcm" }),
  "size",
);
// A kid the phone holds, of the other kind of key: no key of the kind byte 0 names.
addXWingInvalid(
  "xwing-naming-x25519-key",
  relabel(xwingBlocked, { keyId: cryptokit.recipient.keyId }),
  "unknownKey",
);
addXWingInvalid(
  "x25519-naming-xwing-key",
  relabel(blocked, { keyId: cryptokit.xwing.recipient.keyId }),
  "unknownKey",
);

// Registration signature input (spec §5): Apple tests build the same bytes.
const registrationInput = {
  deviceId: "dev_vector",
  serverFingerprint: `sha256:${createHash("sha256").update(serverPublicKey).digest("base64url")}`,
  keyId: cryptokit.recipient.keyId,
  publicKey: cryptokit.recipient.publicKey,
  sendToken: "osp1.r_vector.p_vector.secret",
  relay: "https://push.example.test",
  issuedAt: NOW,
};
const registrationMessage = [
  "oppi-push-registration-v1",
  registrationInput.deviceId,
  registrationInput.serverFingerprint,
  registrationInput.keyId,
  createHash("sha256").update(recipientPublicKey).digest("base64url"),
  createHash("sha256").update(registrationInput.sendToken, "utf8").digest("base64url"),
  registrationInput.relay,
  String(registrationInput.issuedAt),
].join("\n");

// The second signature, over the X-Wing key (spec §5): Apple tests build the same bytes.
const registrationPqInput = {
  ...registrationInput,
  pqKeyId: cryptokit.xwing.recipient.keyId,
  pqPublicKey: cryptokit.xwing.recipient.publicKey,
};
const registrationPqMessage = [
  "oppi-push-registration-pq-v1",
  registrationPqInput.deviceId,
  registrationPqInput.serverFingerprint,
  registrationPqInput.pqKeyId,
  createHash("sha256").update(xwingRecipientPublicKey).digest("base64url"),
  registrationPqInput.keyId,
  createHash("sha256").update(registrationPqInput.sendToken, "utf8").digest("base64url"),
  registrationPqInput.relay,
  String(registrationPqInput.issuedAt),
].join("\n");

const output = {
  _meta: {
    description:
      "Push envelope v1 vectors sealed and signed by server/src/push/envelope.ts. The top-level valid and invalid envelopes use byte 0 = 0x02 (X25519, AES-256-GCM) and the top-level recipient; xwing holds 0x03 (X-Wing, AES-256-GCM) envelopes sealed to its own recipient, whose privateKey is the 32-byte X-Wing seed. A phone holding both recipients' keys rejects every invalid case of either section for its reason. The app still opens 0x01 (ChaCha20-Poly1305) envelopes captured before the switch in canary-capture.json. Test keys only.",
    generator: "server/scripts/generate-push-vectors.ts",
    reasons: {
      size: `not exactly the length byte 0's suite has: ${x25519Layout.envelopeBytes} bytes for 0x01 and 0x02, ${xwingLayout.envelopeBytes} for 0x03`,
      version: "byte 0 names no suite this app opens",
      unknownKey: "no push key with this kid, of the kind byte 0's suite uses",
      signature: "Ed25519 signature does not verify",
      decrypt: "HPKE open fails",
      plaintext: "padding, JSON, or v invalid",
      stale: "ts more than 3900 s before now or more than 300 s after",
      replay:
        "message id already accepted for this kid within 4200 s (maxAge + maxClockSkew): enc for 0x01 and 0x02, SHA-256(enc) for 0x03; stateful, build from valid cases",
    },
  },
  now: NOW,
  recipient: cryptokit.recipient,
  server: {
    seed: serverSeed.toString("base64url"),
    publicKey: serverPublicKey.toString("base64url"),
    fingerprint: `sha256:${createHash("sha256").update(serverPublicKey).digest("base64url")}`,
  },
  valid,
  invalid,
  xwing: {
    recipient: cryptokit.xwing.recipient,
    valid: xwingValid,
    invalid: xwingInvalid,
  },
  registrationSignature: {
    input: registrationInput,
    message: Buffer.from(registrationMessage, "utf8").toString("base64url"),
  },
  registrationPqSignature: {
    input: registrationPqInput,
    message: Buffer.from(registrationPqMessage, "utf8").toString("base64url"),
  },
};

writeFileSync(
  path.join(vectorsDir, "server-envelopes.json"),
  `${JSON.stringify(output, null, 2)}\n`,
);
console.log(
  `wrote ${valid.length} valid and ${invalid.length} invalid 0x02 envelopes, ${xwingValid.length} valid and ${xwingInvalid.length} invalid 0x03 envelopes`,
);
