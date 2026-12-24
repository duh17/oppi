/**
 * Test-only receiver for push envelope v1: what the phone does, written with the server's
 * HPKE code so server tests can check sealed output. Production server code never opens
 * envelopes.
 */

import { verify, type KeyObject } from "node:crypto";
import {
  PUSH_ENVELOPE_LAYOUTS,
  PUSH_HEADER_BYTES,
  PUSH_HPKE_INFO,
  pushEnvelopeSuite,
  type PushPlaintext,
} from "../../src/shared/push/envelope.js";
import { hpkeOpen, hpkeOpenXWing } from "../../src/shared/push/hpke.js";

const SIGNATURE_LABEL = Buffer.from("oppi-push-envelope-v1-sig\0", "utf8");

/**
 * Opens an envelope of a suite the server seals. `recipientPrivateKey` is the key for the suite
 * byte 0 names: the 32-byte X25519 key for 0x02, the 32-byte X-Wing seed for 0x03.
 */
export async function openPushEnvelopeForTest(
  envelope: string,
  keys: { recipientPrivateKey: Uint8Array; serverPublicKey: KeyObject },
): Promise<PushPlaintext> {
  const bytes = Buffer.from(envelope, "base64url");
  const suite = pushEnvelopeSuite(bytes[0]);
  if (suite !== "aes-256-gcm" && suite !== "xwing-aes-256-gcm") throw new Error("suite");
  const layout = PUSH_ENVELOPE_LAYOUTS[suite];
  if (bytes.length !== layout.envelopeBytes) throw new Error("size");
  const signed = bytes.subarray(0, layout.signedBytes);
  const signature = bytes.subarray(layout.signedBytes);
  if (!verify(null, Buffer.concat([SIGNATURE_LABEL, signed]), keys.serverPublicKey, signature)) {
    throw new Error("signature");
  }
  const hpke = {
    recipientPrivateKey: keys.recipientPrivateKey,
    info: PUSH_HPKE_INFO,
    aad: bytes.subarray(0, PUSH_HEADER_BYTES),
    enc: bytes.subarray(PUSH_HEADER_BYTES, layout.ciphertextOffset),
    ciphertext: bytes.subarray(layout.ciphertextOffset, layout.signedBytes),
  };
  const padded = suite === "xwing-aes-256-gcm" ? await hpkeOpenXWing(hpke) : hpkeOpen(hpke);
  const length = padded.readUInt16BE(0);
  return JSON.parse(padded.subarray(2, 2 + length).toString("utf8")) as PushPlaintext;
}
