import assert from "node:assert/strict";
import { generateKeyPairSync, sign } from "node:crypto";
import { mkdtempSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, describe, it } from "node:test";
import { Devices, type Phone } from "../devices.ts";

const folder = mkdtempSync(join(tmpdir(), "oppi-roam-"));
after(() => rmSync(folder, { recursive: true }));

const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
const { kty, crv, x, y } = publicKey.export({ format: "jwk" });
const devicePublicKey = { kty, crv, x, y };
const phone = { person: "p1", name: "Ann", signIn: "s1" } as unknown as Phone;
const tokenOf = (url: string) => {
  const envelope = JSON.parse(Buffer.from(new URL(url).searchParams.get("invite") ?? "", "base64url").toString());
  return JSON.parse(Buffer.from(envelope.signedPayload, "base64url").toString()).pairingToken as string;
};
const answer = (nonce: string) =>
  sign("sha256", Buffer.from(`oppi:refresh:v1.${nonce}`), { key: privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");

describe("paired phones", () => {
  const devices = new Devices(folder);
  const pair = (pairingToken: string) => devices.pair({ pairingToken, devicePublicKey, deviceName: "Phone" }, async () => phone);

  it("pair once with an invite, across a restart, until revoked", async () => {
    const replaced = tokenOf(devices.invite({ url: "https://pi.example:8443" }, "Pi").url);
    const token = tokenOf(devices.invite({ url: "https://pi.example:8443" }, "Pi").url);
    assert.equal(await pair(replaced), undefined);
    const paired = await pair(token);
    assert.ok(paired);
    assert.equal(await pair(token), undefined);
    assert.equal(statSync(join(folder, "devices.json")).mode & 0o777, 0o600);

    const restarted = new Devices(folder);
    assert.equal(restarted.access(paired.accessToken)?.device, paired.deviceId);
    const nonce = restarted.challenge(paired.deviceId)?.nonce ?? "";
    assert.equal(restarted.refresh({ deviceId: paired.deviceId, nonce, signature: answer("another nonce") }).ok, false);
    const next = restarted.challenge(paired.deviceId)?.nonce ?? "";
    assert.equal(restarted.refresh({ deviceId: paired.deviceId, nonce: next, signature: answer(next) }).ok, true);

    restarted.revoke(paired.deviceId);
    assert.deepEqual([restarted.access(paired.accessToken), restarted.challenge(paired.deviceId), restarted.phone(paired.deviceId)], [undefined, null, undefined]);
  });

  it("must pair again after 30 days unused", async () => {
    const devices = new Devices(folder);
    const pairingToken = tokenOf(devices.invite({ url: "https://pi.example" }, "Pi").url);
    const paired = await devices.pair({ pairingToken, devicePublicKey, deviceName: "Phone" }, async () => phone);
    const day = 24 * 60 * 60_000;
    assert.equal(devices.unused(paired?.deviceId ?? "", Date.now() + 29 * day), false);
    assert.equal(devices.unused(paired?.deviceId ?? "", Date.now() + 31 * day), true);
    devices.revoke(paired?.deviceId ?? "");
  });

  it("are not paired when their Roam sign-in can't be made", async () => {
    const devices = new Devices(folder);
    const pairingToken = tokenOf(devices.invite({ url: "https://pi.example" }, "Pi").url);
    const failing = devices.pair({ pairingToken, devicePublicKey, deviceName: "Phone" }, () => Promise.reject(new Error("no")));
    await assert.rejects(failing, /no/);
    assert.equal(devices.bySignIn().size, 0);
  });
});
