/**
 * Push envelope v1 (protocol/push/spec.md §2): HPKE (the KEM and AEAD that byte 0 names, with
 * HKDF-SHA256) encryption to the phone's push key, signed with the server's Ed25519 identity
 * key.
 *
 * `SealedPushEnvelope` is the only thing the relay client sends, and only
 * `sealPushEnvelope` makes one. There is no plaintext push path.
 */

import { createHash, sign as signEd25519, type KeyObject } from "node:crypto";
import type { ProgramStatusKind, PushSuite, SessionPushEvent } from "../types.js";
import {
  HPKE_TAG_BYTES,
  HPKE_X25519_KEY_BYTES,
  XWING_ENC_BYTES,
  XWING_PUBLIC_KEY_BYTES,
  hpkeSeal,
  hpkeSealXWing,
} from "./hpke.js";
import type { PushSealSuite } from "./suites.js";

/**
 * Envelope byte 0: the HPKE suite (spec §2.1). The signature covers this byte, so nothing on
 * the way can swap a suite.
 */
export const PUSH_ENVELOPE_SUITE_BYTES: Record<PushSuite, number> = {
  "chacha20-poly1305": 0x01,
  "aes-256-gcm": 0x02,
  "xwing-aes-256-gcm": 0x03,
};
export const PUSH_KEY_ID_BYTES = 16;
/** The raw X25519 push public key (`publicKey`), for suites 0x01 and 0x02. */
export const PUSH_PUBLIC_KEY_BYTES = HPKE_X25519_KEY_BYTES;
/** The raw X-Wing push public key (`pqPublicKey`), for suite 0x03. */
export const PUSH_PQ_PUBLIC_KEY_BYTES = XWING_PUBLIC_KEY_BYTES;
export const PUSH_PADDED_PLAINTEXT_BYTES = 512;
export const PUSH_MAX_PLAINTEXT_JSON_BYTES = PUSH_PADDED_PLAINTEXT_BYTES - 2;
const PUSH_CIPHERTEXT_BYTES = PUSH_PADDED_PLAINTEXT_BYTES + HPKE_TAG_BYTES;
const PUSH_SIGNATURE_BYTES = 64;
export const PUSH_HEADER_BYTES = 1 + PUSH_KEY_ID_BYTES;

/** One suite's `suite || kid || enc || ct || sig`: only `enc` and the key differ by suite. */
export interface PushEnvelopeLayout {
  /** The raw push public key a phone registers for the suite. */
  publicKeyBytes: number;
  /** `enc` runs from `PUSH_HEADER_BYTES` to here, then `ct`. */
  ciphertextOffset: number;
  /** Everything before `sig`: what it signs. */
  signedBytes: number;
  envelopeBytes: number;
}

function envelopeLayout(publicKeyBytes: number, encBytes: number): PushEnvelopeLayout {
  const ciphertextOffset = PUSH_HEADER_BYTES + encBytes;
  const signedBytes = ciphertextOffset + PUSH_CIPHERTEXT_BYTES;
  return {
    publicKeyBytes,
    ciphertextOffset,
    signedBytes,
    envelopeBytes: signedBytes + PUSH_SIGNATURE_BYTES,
  };
}

const X25519_LAYOUT = envelopeLayout(HPKE_X25519_KEY_BYTES, HPKE_X25519_KEY_BYTES);

/**
 * Every envelope of a suite has that suite's exact length: 641 bytes for the X25519 suites,
 * whose AEADs both append a 16-byte tag, and 1,729 for X-Wing, whose `enc` is 1,120 bytes.
 */
export const PUSH_ENVELOPE_LAYOUTS: Record<PushSuite, PushEnvelopeLayout> = {
  "chacha20-poly1305": X25519_LAYOUT,
  "aes-256-gcm": X25519_LAYOUT,
  "xwing-aes-256-gcm": envelopeLayout(XWING_PUBLIC_KEY_BYTES, XWING_ENC_BYTES),
};

/** The suite an envelope's byte 0 names, if any. */
export function pushEnvelopeSuite(versionByte: number | undefined): PushSuite | undefined {
  return (Object.keys(PUSH_ENVELOPE_SUITE_BYTES) as PushSuite[]).find(
    (suite) => PUSH_ENVELOPE_SUITE_BYTES[suite] === versionByte,
  );
}

export const PUSH_HPKE_INFO = Buffer.from("oppi-push-envelope-v1", "utf8");
const SIGNATURE_LABEL = Buffer.from("oppi-push-envelope-v1-sig\0", "utf8");

declare const sealedPushEnvelope: unique symbol;

/** Base64url of a sealed, signed v1 envelope. Only `sealPushEnvelope` constructs one. */
export type SealedPushEnvelope = string & { readonly [sealedPushEnvelope]: true };

/** Decrypted push content (spec §2.4). */
export type PushPlaintext = {
  v: 1;
  ts: number;
  title: string;
  subtitle?: string;
  body: string;
} & PushSubject;

/** What a push is about. Server and pairing events carry no `sessionId`. */
export type PushSubject =
  | {
      event: SessionPushEvent;
      kind?: ProgramStatusKind;
      sessionId: string;
      workspaceId?: string;
      /** The sessions above a subagent's, nearest first: a lock on one hides the alert too. */
      parentSessionIds?: string[];
      /** The page a tap opens instead of the session (`oppi://`, `protocol/links.json`). */
      link?: string;
    }
  | { event: "pairing_approval"; approvalId: string }
  | { event: "device_enrolled"; deviceId: string }
  | { event: "plugin_disabled"; plugin: string };

/** `kid`: the first 16 bytes of SHA-256 of the raw push public key, base64url. */
export function pushKeyId(publicKey: Uint8Array): string {
  return createHash("sha256")
    .update(publicKey)
    .digest()
    .subarray(0, PUSH_KEY_ID_BYTES)
    .toString("base64url");
}

function truncateCodePoints(value: string, maxCodePoints: number): string {
  const points = Array.from(value);
  return points.length <= maxCodePoints ? value : points.slice(0, maxCodePoints).join("");
}

/**
 * The plaintext JSON bytes, at most 510. A long session name (subtitle) shrinks first, then a
 * long body; the subtitle is dropped when nothing else fits.
 */
export function encodePushPlaintextJSON(plaintext: PushPlaintext): Buffer {
  let candidate: PushPlaintext = { ...plaintext };
  const encode = (value: PushPlaintext): Buffer => Buffer.from(JSON.stringify(value), "utf8");
  let bytes = encode(candidate);
  while (bytes.length > PUSH_MAX_PLAINTEXT_JSON_BYTES) {
    const subtitlePoints = candidate.subtitle ? Array.from(candidate.subtitle).length : 0;
    const bodyPoints = Array.from(candidate.body).length;
    if (subtitlePoints > 1) {
      candidate = {
        ...candidate,
        subtitle: truncateCodePoints(candidate.subtitle ?? "", subtitlePoints - 1),
      };
    } else if (candidate.subtitle !== undefined) {
      const { subtitle: _dropped, ...rest } = candidate;
      candidate = rest as PushPlaintext;
    } else if (bodyPoints > 1) {
      candidate = { ...candidate, body: truncateCodePoints(candidate.body, bodyPoints - 1) };
    } else {
      throw new Error("push plaintext does not fit the v1 envelope");
    }
    bytes = encode(candidate);
  }
  return bytes;
}

/**
 * A body of `head + tail` where `head` gives way first: the longest prefix of `head` (then of
 * `tail`) whose plaintext fits the 510 bytes at any `ts`, so the server never has to cut the
 * fixed facts at the end of a body (for pairing pushes: method and source).
 */
export function fitPushBody(
  /** Every plaintext field except `v`, `ts`, and `body`. */
  plaintext: Record<string, unknown>,
  head: string,
  tail: string,
): string {
  const fits = (body: string): boolean =>
    Buffer.byteLength(
      JSON.stringify({ v: 1, ts: Number.MAX_SAFE_INTEGER, ...plaintext, body }),
      "utf8",
    ) <= PUSH_MAX_PLAINTEXT_JSON_BYTES;
  const headPoints = Array.from(head);
  for (let keep = headPoints.length; keep >= 0; keep -= 1) {
    const body = `${headPoints.slice(0, keep).join("")}${tail}`;
    if (fits(body)) return body;
  }
  const tailPoints = Array.from(tail);
  for (let keep = tailPoints.length - 1; keep > 0; keep -= 1) {
    const body = tailPoints.slice(0, keep).join("");
    if (fits(body)) return body;
  }
  return "";
}

/** `uint16 length || JSON || zero padding` to 512 bytes (spec §2.3). */
export function padPushPlaintext(json: Uint8Array): Buffer {
  if (json.length > PUSH_MAX_PLAINTEXT_JSON_BYTES) {
    throw new Error("push plaintext JSON exceeds 510 bytes");
  }
  const padded = Buffer.alloc(PUSH_PADDED_PLAINTEXT_BYTES);
  padded.writeUInt16BE(json.length, 0);
  padded.set(json, 2);
  return padded;
}

export interface SealPushEnvelopeInput {
  /** The suite byte 0 names. */
  suite: PushSealSuite;
  /**
   * The raw push public key the phone registered for that suite: X25519 (32 bytes) for
   * `aes-256-gcm`, X-Wing (1,216) for `xwing-aes-256-gcm`.
   */
  recipientPublicKey: Uint8Array;
  plaintext: PushPlaintext;
  /** The server's Ed25519 identity private key. */
  signingKey: KeyObject;
}

/** Encrypt, sign, and encode one push. Throws on a malformed key; never falls back. */
export function sealPushEnvelope(input: SealPushEnvelopeInput): Promise<SealedPushEnvelope> {
  return sealPaddedPlaintext({
    suite: input.suite,
    recipientPublicKey: input.recipientPublicKey,
    paddedPlaintext: padPushPlaintext(encodePushPlaintextJSON(input.plaintext)),
    signingKey: input.signingKey,
  });
}

/**
 * Seal exact padded bytes. Exported for the vector generator, which also needs envelopes with
 * deliberately invalid padding; production code calls `sealPushEnvelope`.
 */
export async function sealPaddedPlaintext(input: {
  suite: PushSealSuite;
  recipientPublicKey: Uint8Array;
  paddedPlaintext: Uint8Array;
  signingKey: KeyObject;
}): Promise<SealedPushEnvelope> {
  const { suite, recipientPublicKey, paddedPlaintext, signingKey } = input;
  const layout = PUSH_ENVELOPE_LAYOUTS[suite];
  if (recipientPublicKey.length !== layout.publicKeyBytes) {
    throw new Error(`${suite} needs a ${layout.publicKeyBytes}-byte push public key`);
  }
  if (paddedPlaintext.length !== PUSH_PADDED_PLAINTEXT_BYTES) {
    throw new Error("padded push plaintext must be 512 bytes");
  }

  const header = Buffer.alloc(PUSH_HEADER_BYTES);
  header[0] = PUSH_ENVELOPE_SUITE_BYTES[suite];
  Buffer.from(pushKeyId(recipientPublicKey), "base64url").copy(header, 1);

  const hpkeInput = {
    recipientPublicKey,
    info: PUSH_HPKE_INFO,
    aad: header,
    plaintext: paddedPlaintext,
  };
  const { enc, ciphertext } =
    suite === "xwing-aes-256-gcm" ? await hpkeSealXWing(hpkeInput) : hpkeSeal(hpkeInput);
  if (
    PUSH_HEADER_BYTES + enc.length !== layout.ciphertextOffset ||
    ciphertext.length !== PUSH_CIPHERTEXT_BYTES
  ) {
    throw new Error("unexpected HPKE output size");
  }

  const signed = Buffer.concat([header, enc, ciphertext]);
  const signature = signEd25519(null, Buffer.concat([SIGNATURE_LABEL, signed]), signingKey);
  if (signature.length !== PUSH_SIGNATURE_BYTES) {
    throw new Error("push signing key must be Ed25519");
  }
  return Buffer.concat([signed, signature]).toString("base64url") as SealedPushEnvelope;
}
