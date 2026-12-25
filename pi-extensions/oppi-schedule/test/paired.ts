// A paired phone at the gate of the real Oppi plugin, beside this one.

import assert from "node:assert/strict";
import { generateKeyPairSync } from "node:crypto";
import { existsSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { BACKGROUND_CONTEXT as context, plugin } from "@earendil-works/pi-roam/v1";
import { ServerCommands, ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { openGate } from "../../oppi-roam/test/port.ts";
import { eventually, ROOT, type Roam } from "./roam.ts";

/** What it says of its gate, where phones come in (`oppi-roam/phone/phones.ts`). */
type Side = { readonly gate: { readonly value: { readonly port: number; readonly open: boolean } | undefined } };
const PhoneSide = plugin("oppi.mobile").registry<Side, Side | undefined>("phone-side", { version: 1 });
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
  const side = await r.server.host.registry(PhoneSide, context);
  const gate = await openGate((port) => setting(r, "oppi.mobile.json", { url: "https://pi.example", port }), () => side.value?.gate.value);
  let token = "";
  const ask = async (method: string, path: string, body?: unknown) => {
    const answer = await fetch(`http://127.0.0.1:${gate}${path}`, {
      method,
      headers: { "content-type": "application/json", ...(token ? { authorization: `Bearer ${token}` } : {}) },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    });
    return { status: answer.status, json: (await answer.json()) as any };
  };
  const command = (await r.server.host.registry(ServerCommands, context)).value.get("oppi-pair");
  const { url } = await eventually("an address", async () => (await command?.run(context).catch(() => undefined)) as { url: string } | undefined);
  const { signedPayload } = JSON.parse(Buffer.from(new URL(url).searchParams.get("invite") ?? "", "base64url").toString());
  const { pairingToken } = JSON.parse(Buffer.from(signedPayload, "base64url").toString());
  const { kty, crv, x, y } = generateKeyPairSync("ec", { namedCurve: "P-256" }).publicKey.export({ format: "jwk" });
  const answer = await eventually("the gate", () => ask("POST", "/pair", { pairingToken, deviceName: "Ann's iPhone", devicePublicKey: { kty, crv, x, y } }).catch(() => undefined));
  assert.equal(answer.status, 200);
  token = answer.json.accessToken;
  /** The phone's Inbox, held open as the app that draws cards holds it. */
  const inbox = async () => {
    const socket = new WebSocket(`ws://127.0.0.1:${gate}/screens/stream`, { headers: { authorization: `Bearer ${token}` } } as never);
    const frames: any[] = [];
    socket.addEventListener("message", ({ data }) => void frames.push(JSON.parse(String(data))));
    await new Promise((resolve, reject) => {
      socket.addEventListener("open", resolve, { once: true });
      socket.addEventListener("error", reject, { once: true });
    });
    let calls = 0;
    socket.send(JSON.stringify({ type: "watch", watch: "inbox", entry: "oppi.inbox", scope: "server", page: "list", draws: ["cards"], v: 1 }));
    /** Every state of the page so far. */
    const pages = (): any[] => frames.filter(({ type }) => type === "value").map(({ value }) => value);
    const cardIn = (page: any, words: string) => page?.sections.find((section: any) => section.card && section.rows[0].title.includes(words));
    return {
      pages,
      cardIn,
      /** The card whose question has `words` in it. */
      card: (words: string): Promise<any> => eventually(`a card with ${words}`, () => cardIn(pages().at(-1), words)),
      gone: (words: string) => eventually(`no card with ${words}`, () => cardIn(pages().at(-1), words) === undefined),
      past: (words: string): Promise<any> => eventually(`${words} in the history`, () => pages().at(-1)?.sections.find(({ id }: any) => id === "history")?.rows.find(({ title }: any) => title.includes(words))),
      /** Taps `title` on `card`, saying with it what the person allowed. */
      tap: async (card: any, title: string, sharing?: unknown): Promise<any> => {
        const call = `c${(calls += 1)}`;
        socket.send(JSON.stringify({ type: "act", watch: "inbox", call, action: "answer", row: card.rows.find((row: any) => row.title === title).id, values: [], ...(sharing === undefined ? {} : { sharing }) }));
        return eventually(`what came of ${title}`, () => frames.find((frame) => frame.type === "result" && frame.call === call));
      },
      close: () => socket.close(),
    };
  };
  return { gate, token, ask, inbox };
}
