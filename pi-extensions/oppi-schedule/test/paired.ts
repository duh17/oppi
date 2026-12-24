// A paired phone at the gate of the real Oppi plugin, beside this one.

import assert from "node:assert/strict";
import { generateKeyPairSync } from "node:crypto";
import { existsSync, writeFileSync } from "node:fs";
import { type AddressInfo, createServer } from "node:net";
import { join } from "node:path";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/pi-roam/v1";
import { ServerCommands, ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { eventually, ROOT, type Roam } from "./roam.ts";

/** Its folder, to start a Roam with. */
export const OPPI = join(ROOT, "../oppi-roam");
/** Why tests with it can't run. */
export const skip = !existsSync(join(OPPI, "core/oppi.js")) && "the Oppi plugin isn't built beside this one (npm run build there)";

/** Writes one of Roam's settings files, and has it read. */
export const setting = async (r: Roam, name: string, value: object): Promise<void> => {
  writeFileSync(join(r.data, name), JSON.stringify(value), { mode: 0o600 });
  await (await r.server.host.registry(ServerRuntime, context)).value.config.check(context);
};

/** Pairs a phone of Ann's with `r`. */
export async function paired(r: Roam) {
  const free = createServer().listen(0, "127.0.0.1");
  await new Promise((resolve) => free.once("listening", resolve));
  const gate = (free.address() as AddressInfo).port;
  await new Promise((resolve) => free.close(resolve));
  let token = "";
  const ask = async (method: string, path: string, body?: unknown) => {
    const answer = await fetch(`http://127.0.0.1:${gate}${path}`, {
      method,
      headers: { "content-type": "application/json", ...(token ? { authorization: `Bearer ${token}` } : {}) },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    });
    return { status: answer.status, json: (await answer.json()) as any };
  };
  await setting(r, "oppi.mobile.json", { url: "https://pi.example", port: gate });
  const command = (await r.server.host.registry(ServerCommands, context)).value.get("oppi-pair");
  const { url } = await eventually("an address", async () => (await command?.run(context).catch(() => undefined)) as { url: string } | undefined);
  const { signedPayload } = JSON.parse(Buffer.from(new URL(url).searchParams.get("invite") ?? "", "base64url").toString());
  const { pairingToken } = JSON.parse(Buffer.from(signedPayload, "base64url").toString());
  const { kty, crv, x, y } = generateKeyPairSync("ec", { namedCurve: "P-256" }).publicKey.export({ format: "jwk" });
  const answer = await eventually("the gate", () => ask("POST", "/pair", { pairingToken, deviceName: "Ann's iPhone", devicePublicKey: { kty, crv, x, y } }).catch(() => undefined));
  assert.equal(answer.status, 200);
  token = answer.json.accessToken;
  return { gate, token, ask };
}
