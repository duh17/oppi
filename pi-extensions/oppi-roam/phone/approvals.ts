// A yes on the phone that gives an agent more than an answer (`inbox/grants.ts`). An access token isn't enough for it, nor
// is the key the phone is paired by, which the app uses without asking anybody: the yes is signed by a key of its own that
// the app makes so that iOS asks for a face or the passcode at each use. This server can't see that it is such a key; it
// knows only that the phone enrolled it, and lets nobody change it who can't sign with the one before.

import { randomBytes } from "node:crypto";
import type { Ctx } from "@earendil-works/pi-roam/v1";
import type { HttpRequest, HttpResponse } from "@earendil-works/pi-roam/v1/server";
import { type DevicePublicKey, deviceKeyThumbprint, type JsonRecord, parseDevicePublicKey, verifyDeviceSignature } from "../core/oppi.js";
import { type Grant, grantOf } from "../inbox/grants.ts";
import { openRequest } from "../inbox/requests.ts";
import type { Devices } from "./devices.ts";
import type { Kinds } from "./items.ts";

/** How long a challenge waits for its signature: iOS asks for the face in between. */
const CHALLENGE_MS = 2 * 60_000;
const CHALLENGES_A_DEVICE = 4;

/** What a challenge was given for. */
type Purpose = { readonly request: string; readonly version: number; readonly print: string } | "key";
type Challenge = { readonly device: string; readonly purpose: Purpose; readonly expiresAt: number };

type Needs = {
  readonly devices: () => Devices;
  /** The paired phone whose access `request` carries. */
  readonly device: (request: HttpRequest) => string;
  readonly kinds: Pick<Kinds, "kinds">;
  /** A phone enrolled a key. */
  readonly enrolled: () => void;
};
type Answer = (request: HttpRequest, ctx: Ctx) => Promise<HttpResponse | JsonRecord>;

const refuse = (status: number, error: string, more: JsonRecord = {}): HttpResponse => ({ kind: "json", status, value: { error, ...more } as never });
const UNSIGNED = () => refuse(401, "The signature isn't right.");
const LATE = () => refuse(410, "This took too long, or was used already. Try again.");
const CHANGED = ({ card, print }: Grant) => refuse(409, "This request changed. Read it again before you answer.", { card, print });
const NO_KEY = () => refuse(403, "This phone has no key for approvals.");

/** The routes, by method and path. Each is asked only with a paired phone's access, as its person. */
export function approvalRoutes({ devices, device, kinds, enrolled }: Needs): Readonly<Record<string, Answer>> {
  const challenges = new Map<string, Challenge>();
  const challenge = (of: string, purpose: Purpose) => {
    const now = Date.now();
    for (const [nonce, { expiresAt }] of challenges) if (expiresAt <= now) challenges.delete(nonce);
    const own = [...challenges].filter(([, each]) => each.device === of);
    for (const [nonce] of own.slice(0, Math.max(0, own.length - CHALLENGES_A_DEVICE + 1))) challenges.delete(nonce);
    const nonce = randomBytes(32).toString("base64url");
    const expiresAt = now + CHALLENGE_MS;
    challenges.set(nonce, { device: of, purpose, expiresAt });
    return { nonce, person: devices().phone(of)?.person, expiresAt };
  };
  /** What phone `of` got `nonce` for, once. */
  const redeem = (of: string, nonce: unknown): Purpose | undefined => {
    const found = challenges.get(String(nonce));
    if (found?.device !== of) return undefined;
    challenges.delete(String(nonce));
    return found.expiresAt > Date.now() ? found.purpose : undefined;
  };
  const signed = (key: DevicePublicKey | undefined, lines: readonly unknown[], signature: unknown) => {
    const bytes = Buffer.from(typeof signature === "string" ? signature : "", "base64url");
    return key !== undefined && bytes.length === 64 && verifyDeviceSignature(key, Buffer.from(lines.join("\n")), bytes);
  };
  const thumbprint = (key: DevicePublicKey | undefined) => (key ? deviceKeyThumbprint(key) : undefined);
  const bodyOf = async (request: HttpRequest) => ((await request.json()) ?? {}) as JsonRecord;
  /** Request `id` as it is now, still open and the person's to answer, with Roam's own way to answer it. */
  const open = async (id: string, ctx: Ctx) => {
    const { view, respond } = await openRequest(id, ctx);
    const grant = await grantOf(view, kinds, ctx);
    if (grant === undefined) throw new Error("Answer this in Pi Roam on your computer.");
    return { grant, respond };
  };
  const idOf = ({ params }: HttpRequest) => params.request ?? "";

  return {
    "GET /requests/:request/approval": async (request, ctx) => {
      const { card, print } = (await open(idOf(request), ctx)).grant;
      return { card, print, approvalKey: thumbprint(devices().phone(device(request))?.approval?.key) ?? null };
    },
    "POST /requests/:request/approval/challenge": async (request, ctx) => {
      const { print } = await bodyOf(request);
      const { grant } = await open(idOf(request), ctx);
      if (grant.card.blocked) return refuse(403, grant.card.blocked);
      if (print !== grant.print) return CHANGED(grant);
      const of = device(request);
      if (devices().phone(of)?.approval === undefined) return NO_KEY();
      return challenge(of, { request: grant.card.request, version: grant.card.version, print: grant.print });
    },
    "POST /requests/:request/approval": async (request, ctx) => {
      const { nonce, signature } = await bodyOf(request);
      const of = device(request);
      const phone = devices().phone(of);
      const key = phone?.approval?.key;
      if (phone === undefined || key === undefined) return NO_KEY();
      const purpose = redeem(of, nonce);
      if (purpose === undefined || purpose === "key" || purpose.request !== idOf(request)) return LATE();
      const { version, print } = purpose;
      const lines = ["oppi-request-approval-v1", "yes", purpose.request, version, print, phone.person, of, devices().identity.fingerprint, nonce];
      if (!signed(key, lines, signature)) return UNSIGNED();
      const { grant, respond } = await open(purpose.request, ctx);
      // Nothing waits between these checks and Roam's own answer, which takes no condition of ours into its commit.
      if (grant.print !== print || grant.card.blocked) return CHANGED(grant);
      if (thumbprint(devices().phone(of)?.approval?.key) !== thumbprint(key)) return NO_KEY();
      await respond.answer({ answer: grant.answer() }, ctx);
      return { ok: true };
    },
    "POST /auth/approval-key/challenge": async (request) => {
      const of = device(request);
      return { ...challenge(of, "key"), current: thumbprint(devices().phone(of)?.approval?.key) ?? null };
    },
    "PUT /auth/approval-key": async (request) => {
      const { publicKey, nonce, signature, proof, previous } = await bodyOf(request);
      const of = device(request);
      // From here to the key's keeping nothing waits, so no two enrol at once.
      const { key: paired } = devices().paired().find((each) => each.device === of) ?? {};
      const phone = devices().phone(of);
      if (phone === undefined || redeem(of, nonce) !== "key") return LATE();
      const key = parseDevicePublicKey(publicKey);
      if (key === null) return refuse(400, "publicKey must be a P-256 key.");
      const print = deviceKeyThumbprint(key);
      if (devices().paired().some((each) => deviceKeyThumbprint(each.key as DevicePublicKey) === print)) return refuse(400, "A phone's own key can't be its key for approvals.");
      const current = phone.approval?.key;
      const lines = ["oppi-approval-key-v1", of, phone.person, devices().identity.fingerprint, print, thumbprint(current) ?? "none", nonce];
      if (!signed(paired as DevicePublicKey | undefined, lines, signature) || !signed(key, lines, proof)) return UNSIGNED();
      if (current !== undefined && !signed(current, lines, previous))
        return refuse(403, "This phone has another key for approvals. To set a new one, end the phone's sign-in in Pi Roam on your computer, and pair it again.");
      if (thumbprint(current) !== print) {
        devices().approveBy(of, key);
        enrolled();
      }
      return { ok: true, approvalKey: print };
    },
  };
}
