// A push relay that keeps what it gets instead of sending it on, and a phone's end of it: a registration signed by its
// device key, and the app's checks of an envelope (`protocol/push/spec.md` §2.5), proven on the vectors the app's own
// tests open.

import { createHash, createPublicKey, type KeyObject, sign, verify } from "node:crypto";
import { readFileSync } from "node:fs";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { hpkeOpen, hpkeOpenXWing } from "../../../server/src/shared/push/hpke.ts";
import type { JsonRecord } from "../core/oppi.js";

const bytes = (words: string) => Buffer.from(words, "base64url");
const hash = (value: string | Uint8Array) => createHash("sha256").update(value).digest("base64url");
type Recipient = { keyId: string; privateKey: string; publicKey: string };
type Vectors = {
  now: number;
  recipient: Recipient;
  server: { publicKey: string };
  valid: { name: string; envelope: string; plaintext: JsonRecord }[];
  invalid: { name: string; envelope: string; reason: string }[];
  xwing: { recipient: Recipient; valid: Vectors["valid"]; invalid: Vectors["invalid"] };
};
export const VECTORS = JSON.parse(readFileSync(new URL("../../../protocol/push/vectors/server-envelopes.json", import.meta.url), "utf8")) as Vectors;

const INFO = Buffer.from("oppi-push-envelope-v1");
const LABEL = Buffer.from("oppi-push-envelope-v1-sig\0");
/** `enc`'s length by the envelope's first byte. The server seals no 0x01. */
const ENC: Readonly<Record<number, number>> = { 2: 32, 3: 1120 };

/** What the phone reads in `envelope`, or throws the reason it would show its fixed text for. */
export async function openPush(envelope: string, serverPublicKey: string, now = Date.now()): Promise<JsonRecord> {
  const sealed = bytes(envelope);
  const enc = ENC[sealed[0] ?? 0];
  if (enc === undefined) throw new Error("version");
  const signed = 17 + enc + 528;
  if (sealed.length !== signed + 64) throw new Error("size");
  const key = sealed[0] === 3 ? VECTORS.xwing.recipient : VECTORS.recipient;
  if (sealed.subarray(1, 17).toString("base64url") !== key.keyId) throw new Error("unknownKey");
  const server = createPublicKey({ key: { kty: "OKP", crv: "Ed25519", x: serverPublicKey }, format: "jwk" });
  if (!verify(null, Buffer.concat([LABEL, sealed.subarray(0, signed)]), server, sealed.subarray(signed))) throw new Error("signature");
  const input = { recipientPrivateKey: bytes(key.privateKey), enc: sealed.subarray(17, 17 + enc), info: INFO, aad: sealed.subarray(0, 17), ciphertext: sealed.subarray(17 + enc, signed) };
  let padded: Buffer;
  try {
    padded = sealed[0] === 3 ? await hpkeOpenXWing(input) : hpkeOpen(input);
  } catch {
    throw new Error("decrypt");
  }
  const length = padded.readUInt16BE(0);
  let words: JsonRecord;
  try {
    if (length > 510 || padded.subarray(2 + length).some((byte) => byte !== 0)) throw new Error();
    words = JSON.parse(padded.subarray(2, 2 + length).toString("utf8")) as JsonRecord;
    if (words.v !== 1) throw new Error();
  } catch {
    throw new Error("plaintext");
  }
  const age = now - Number(words.ts);
  if (age > 3_900_000 || age < -300_000) throw new Error("stale");
  return words;
}

/** The body of `PUT /me/push-registration` as the app makes it, with the vectors' keys. */
export function registration({ device, key, fingerprint, relay, sendToken }: { device: string; key: KeyObject; fingerprint: string; relay: string; sendToken: string }): JsonRecord {
  const { recipient, xwing } = VECTORS;
  const issuedAt = Date.now();
  const signature = (...lines: string[]) => sign("sha256", Buffer.from(lines.join("\n")), { key, dsaEncoding: "ieee-p1363" }).toString("base64url");
  const tail = [hash(sendToken), relay, String(issuedAt)];
  return {
    keyId: recipient.keyId,
    publicKey: recipient.publicKey,
    sendToken,
    relay,
    issuedAt,
    signature: signature("oppi-push-registration-v1", device, fingerprint, recipient.keyId, hash(bytes(recipient.publicKey)), ...tail),
    pqKeyId: xwing.recipient.keyId,
    pqPublicKey: xwing.recipient.publicKey,
    pqSignature: signature("oppi-push-registration-pq-v1", device, fingerprint, xwing.recipient.keyId, hash(bytes(xwing.recipient.publicKey)), recipient.keyId, ...tail),
    liveActivity: false,
    events: ["blocked", "error", "notify", "live_stream_started", "pairing_approval", "device_enrolled", "plugin_disabled"],
    suites: ["chacha20-poly1305", "aes-256-gcm", "xwing-aes-256-gcm"],
  };
}

export type Pushed = { readonly token: string; readonly collapseId: string; readonly envelope: string; readonly at: number };
/** `slow`: how long it takes to answer; `status`: what it answers a push. */
export async function standInRelay(port = 0) {
  const pushed: Pushed[] = [];
  const released: string[] = [];
  const how = { slow: 0, status: 200 };
  const server = createServer(async (request, response) => {
    const token = String(request.headers.authorization).replace(/^Bearer /, "");
    const chunks: Buffer[] = [];
    for await (const chunk of request) chunks.push(chunk as Buffer);
    if (request.method === "DELETE") {
      released.push(token);
      return void response.writeHead(204).end();
    }
    if (request.url === "/v1/push" && how.status === 200) {
      const { envelope, collapseId } = JSON.parse(Buffer.concat(chunks).toString()) as Pushed;
      pushed.push({ token, collapseId, envelope, at: Date.now() });
    }
    setTimeout(() => response.writeHead(how.status, { "content-type": "application/json" }).end(how.status === 200 ? '{"ok":true}' : '{"error":"gone"}'), how.slow);
  });
  await new Promise<void>((resolve) => server.listen(port, "127.0.0.1", resolve));
  // One that a failed test leaves open must not keep the test file running.
  server.unref();
  return {
    origin: `http://127.0.0.1:${(server.address() as AddressInfo).port}`,
    pushed,
    released,
    how,
    close: () => {
      server.closeAllConnections();
      return new Promise((resolve) => server.close(resolve));
    },
  };
}
