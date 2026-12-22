// The paired phones. Oppi's own device store does the security work (one-use invites, P-256 keys, 10-minute access
// tokens, challenges); behind each phone stands a real Roam sign-in, so a person sees it under their sign-ins, ending it
// there ends the phone, and Roam's own checks (files, for one) accept it.

import { randomBytes, sign } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { PersonId, SignInId } from "@earendil-works/pi-roam/v1";
import {
  type AuthConfig,
  DeviceAuthStore,
  type EnrollResult,
  ensureIdentityMaterial,
  type IdentityMaterial,
  identityConfigForDataDir,
  normalizeDeviceName,
} from "./core/oppi.js";

/** How long an invite can be used. */
export const INVITE_MS = 10 * 60_000;
/** How long a phone may stay unused before it must pair again. */
export const UNUSED_MS = 30 * 24 * 60 * 60_000;

/** Whom a phone acts as, by which Roam sign-in. */
export type Owner = { readonly person: PersonId; readonly name: string };
export type Phone = Owner & { readonly signIn: SignInId };

type Stored = { auth: AuthConfig; phones: Record<string, Phone> };

/** Where phones reach this plugin: an https address leading to `BASE`, and its certificate's pin when self-signed. */
export type Address = { readonly url: string; readonly tlsCertFingerprint?: string };

/** The paired phones of one Pi, kept in `folder` (private to the owner). */
export class Devices {
  readonly identity: IdentityMaterial;
  readonly #file: string;
  readonly #store: DeviceAuthStore;
  #stored: Stored;

  constructor(folder: string) {
    mkdirSync(folder, { recursive: true, mode: 0o700 });
    chmodSync(folder, 0o700);
    this.#file = join(folder, "devices.json");
    this.#stored = existsSync(this.#file)
      ? (JSON.parse(readFileSync(this.#file, "utf8")) as Stored)
      : { auth: {}, phones: {} };
    this.identity = ensureIdentityMaterial(identityConfigForDataDir(folder));
    this.#store = new DeviceAuthStore({
      getConfig: () => this.#stored.auth,
      mutate: (change) => {
        const changed = change(this.#stored.auth);
        if (Object.keys(changed).length === 0) return;
        this.#save({ ...this.#stored, auth: { ...this.#stored.auth, ...changed } });
      },
    });
  }

  #save(stored: Stored): void {
    const temporary = `${this.#file}.tmp`;
    writeFileSync(temporary, JSON.stringify(stored), { mode: 0o600 });
    renameSync(temporary, this.#file);
    this.#stored = stored;
  }

  /** A signed one-use invite (`oppi://connect…`) for a phone to pair at `address`; an earlier unused one stops working. */
  invite(address: Address, name: string): { url: string; expiresAt: number } {
    const at = new URL(address.url);
    const pairingToken = `pt_${randomBytes(24).toString("base64url")}`;
    const expiresAt = Date.now() + INVITE_MS;
    this.#save({
      ...this.#stored,
      auth: { ...this.#stored.auth, pairingToken, pairingTokenExpiresAt: expiresAt },
    });
    const payload = Buffer.from(
      JSON.stringify({
        v: 3,
        host: at.hostname,
        port: Number(at.port || 443),
        scheme: "https",
        token: "",
        pairingToken,
        name,
        ...(address.tlsCertFingerprint ? { tlsCertFingerprint: address.tlsCertFingerprint } : {}),
        fingerprint: this.identity.fingerprint,
      }),
    );
    const envelope = {
      v: 3,
      signedPayload: payload.toString("base64url"),
      publicKey: this.identity.publicKeyRaw,
      signature: sign(null, payload, this.identity.privateKeyPem).toString("base64url"),
    };
    const invite = Buffer.from(JSON.stringify(envelope)).toString("base64url");
    return { url: `oppi://connect?${new URLSearchParams({ v: "3", invite })}`, expiresAt };
  }

  /**
   * Pairs a phone with an invite's token, its Roam sign-in made by `signIn`; undefined for an invite that is wrong, used
   * or expired. A phone whose sign-in can't be made is not paired.
   */
  async pair(
    request: { pairingToken: string; devicePublicKey: unknown; deviceName: unknown },
    signIn: (device: { id: string; name: string }) => Promise<Phone>,
  ): Promise<EnrollResult | undefined> {
    const name = normalizeDeviceName(request.deviceName);
    const enrolled = this.#store.enrollViaPairing(request.pairingToken, {
      publicKey: request.devicePublicKey,
      name,
    });
    if (enrolled === null) return undefined;
    try {
      const phone = await signIn({ id: enrolled.deviceId, name });
      this.#save({ ...this.#stored, phones: { ...this.#stored.phones, [enrolled.deviceId]: phone } });
      return enrolled;
    } catch (error) {
      this.revoke(enrolled.deviceId);
      throw error;
    }
  }

  /**
   * Whether phone `deviceId` was last used more than `UNUSED_MS` ago. Its access tokens last minutes, so a phone away that
   * long can only come back through `challenge` and `refresh`, which are asked this first.
   */
  unused(deviceId: string, now = Date.now()): boolean {
    const device = this.#stored.auth.authDevices?.find(({ id }) => id === deviceId);
    return device !== undefined && now - (device.lastUsedAt ?? device.createdAt) > UNUSED_MS;
  }

  challenge(deviceId: string) {
    return this.#store.issueChallenge(deviceId);
  }

  refresh(input: { deviceId: string; nonce: string; signature: unknown }) {
    return this.#store.refresh(input);
  }

  /** The device an access token belongs to now, and until when; undefined for one unknown, expired or of a revoked phone. */
  access(token: string | undefined): { readonly device: string; readonly expiresAt: number } | undefined {
    const found = token === undefined ? undefined : this.#store.validateAccessToken(token);
    return found?.ok ? { device: found.deviceId, expiresAt: found.expiresAt } : undefined;
  }

  /** Paired phone `deviceId`, if it is. */
  phone(deviceId: string): Phone | undefined {
    return Object.hasOwn(this.#stored.phones, deviceId) ? this.#stored.phones[deviceId] : undefined;
  }

  /** The device ids of the phones paired now, by their Roam sign-in. */
  bySignIn(): ReadonlyMap<SignInId, string> {
    return new Map(Object.entries(this.#stored.phones).map(([id, phone]) => [phone.signIn, id]));
  }

  /** Unpairs a phone: its key and its tokens are refused from now on. */
  revoke(deviceId: string): void {
    const { [deviceId]: _gone, ...phones } = this.#stored.phones;
    const authDevices = (this.#stored.auth.authDevices ?? []).map((device) =>
      device.id === deviceId ? { ...device, revokedAt: Date.now() } : device,
    );
    this.#save({ auth: { ...this.#stored.auth, authDevices }, phones });
  }
}
