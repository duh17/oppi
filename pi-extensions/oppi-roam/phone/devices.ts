// The paired phones. Oppi's own device store does the security work (one-use invites, P-256 keys, 10-minute access
// tokens, challenges); behind each phone stands a real Roam sign-in, so a person sees it under their sign-ins, ending it
// there ends the phone, and Roam's own checks (files, for one) accept it.

import { generateKeyPairSync, randomBytes, sign } from "node:crypto";
import { chmodSync, closeSync, fsyncSync, mkdirSync, openSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { PersonId, SignInId } from "@earendil-works/pi-roam/v1";
import {
  type Admitted,
  type ApprovalStatus,
  type AuthConfig,
  DeviceAuthStore,
  DevicePairing,
  type DevicePublicKey,
  type DeviceRecord,
  ensureIdentityMaterial,
  type IdentityMaterial,
  identityConfigForDataDir,
  normalizeDeviceName,
  pairingApprovalMessage,
  type PairingApproval,
  type PairingEvents,
  parseDevicePublicKey,
} from "../core/oppi.js";

/** How long an invite can be used. */
export const INVITE_MS = 10 * 60_000;
/** How long a phone may stay unused before it must pair again. */
export const UNUSED_MS = 30 * 24 * 60 * 60_000;

/** Whom a phone acts as, by which Roam sign-in. */
export type Owner = { readonly person: PersonId; readonly name: string };
export type Phone = Owner & {
  readonly signIn: SignInId;
  /** Up to when its person has seen, on this phone, which devices were paired. */
  readonly seen?: number;
  /** The key that signs its approvals (`approvals.ts`), and since when. It goes with the pairing. */
  readonly approval?: { readonly key: DevicePublicKey; readonly at: number };
};
/** A device paired lately, and when. */
export type PairedDevice = { readonly device: string; readonly name: string; readonly at: number };
type SignInFor = (device: { id: string; name: string }) => Promise<Phone>;

/** The approver that is no phone: the owner at the desktop. */
const DESKTOP = "desktop";

/** How long a yes waits for its device to collect it (Oppi's `PAIRING_APPROVAL_CLAIM_MS`). */
const COLLECT_MS = 60_000;
const RETRY_MS = 500;
const RETRY_MAX_MS = 30_000;

type Stored = {
  auth: AuthConfig;
  phones: Record<string, Phone>;
  /** Since when alerts tell of paired devices: the first start that could. */
  alertsFrom?: number;
  /** Since when Roam's Inbox tells of each (`pairing/notices.ts`): the first start that could. */
  noticesFrom?: number;
};

/** Where phones reach this plugin: an https address leading to `BASE`, and its certificate's pin when self-signed. */
export type Address = { readonly url: string; readonly tlsCertFingerprint?: string };

/** Shortens device ids in log context to `dev_` + 6 chars, matching Oppi's server logs. */
const shortIds = (context: Record<string, unknown> | undefined) =>
  Object.fromEntries(
    Object.entries(context ?? {}).map(([key, value]) => [
      key,
      typeof value === "string" && (key === "device" || key === "deviceId" || key === "approvedBy" || value.startsWith("dev_"))
        ? value.slice(0, 10)
        : value,
    ]),
  );

/** The paired phones of one Pi, kept in `folder` (private to the owner). */
export class Devices {
  readonly identity: IdentityMaterial;
  readonly #file: string;
  readonly #store: DeviceAuthStore;
  /**
   * What a yes at the desktop signs with, as a phone signs its own. It is in this process's memory only: no file has it
   * and no command uses it, so nothing but an answered request (`approveAtDesktop`) can give that yes.
   */
  readonly #desktop = generateKeyPairSync("ec", { namedCurve: "P-256" });
  /** Oppi's own: who must wait, for how long, and whose yes counts. */
  readonly pairing: DevicePairing;
  /** The devices that wait for a yes or have one to collect, each until when at most. */
  readonly #waiting = new Map<string, number>();
  /** The devices let in whose Roam sign-in is being made, each until that is done or failed. */
  readonly #signingIn = new Map<string, Promise<void>>();
  readonly #log: (words: string) => void;
  #stored: Stored;
  #dirty = false;
  #retry: NodeJS.Timeout | undefined;
  #waitMs = RETRY_MS;
  #stopped = false;

  constructor(folder: string, { events, log = () => {} }: { events?: PairingEvents; log?: (words: string) => void } = {}) {
    this.#log = log;
    this.#file = join(folder, "devices.json");
    try {
      this.#stored = JSON.parse(readFileSync(this.#file, "utf8")) as Stored;
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
      this.#stored = { auth: {}, phones: {} };
    }
    mkdirSync(folder, { recursive: true, mode: 0o700 });
    chmodSync(folder, 0o700);
    this.identity = ensureIdentityMaterial(identityConfigForDataDir(folder));
    this.#store = new DeviceAuthStore({
      getConfig: () => this.#stored.auth,
      mutate: (change) => {
        const changed = change(this.#stored.auth);
        if (Object.keys(changed).length === 0) return;
        this.#save({ ...this.#stored, auth: { ...this.#stored.auth, ...changed } });
      },
    });
    // Cut off between its key and its sign-in: nobody can use it, and it would keep the next device waiting.
    for (const { id, revokedAt } of this.#devices) if (revokedAt === undefined && this.phone(id) === undefined) this.#drop(id);
    if (this.#stored.alertsFrom === undefined || this.#stored.noticesFrom === undefined)
      this.#save({ ...this.#stored, alertsFrom: this.#stored.alertsFrom ?? Date.now(), noticesFrom: this.#stored.noticesFrom ?? Date.now() });
    // An invite ends with the run that made it: nobody knows of it any more, and its page says that it is gone. Below the
    // saves that can fail this start: tried again after that, it would put this start's list over a newer one.
    const { pairingToken, pairingTokenExpiresAt: _until, pairingTokenOrigin: _origin, ...auth } = this.#stored.auth;
    if (pairingToken !== undefined) {
      this.#stored = { ...this.#stored, auth };
      this.#saveSoon();
    }
    this.pairing = new DevicePairing({
      storage: {
        consumePairingToken: (token, admit, key) => {
          // Oppi lets an invite that lives under 90 seconds through without a yes. Here every further device waits.
          const origin = { method: "invite", ttlMs: Number.POSITIVE_INFINITY } as const;
          const { status } = this.#store.consumePairingToken(token, () => admit(origin, this.#approvers().length), key);
          return status === "invalid" ? { status } : { status, origin };
        },
        enrollDevice: (device) => this.#store.enrollDevice(device),
        listDevices: () => this.#approvers(),
      },
      events: {
        emitPairingApprovalRequested: (approval) => {
          this.#waiting.set(approval.id, approval.expiresAt + COLLECT_MS);
          events?.emitPairingApprovalRequested(approval);
        },
        emitPairingApprovalSettled: (id, outcome) => {
          if (outcome !== "approved") this.#waiting.delete(id);
          events?.emitPairingApprovalSettled(id, outcome);
        },
      },
      log: { info: () => {}, warn: (event, context) => log(`${event} ${JSON.stringify(shortIds(context))}`) },
    });
  }

  get #devices(): readonly DeviceRecord[] {
    return this.#stored.auth.authDevices ?? [];
  }

  /** Whether a device was ever paired, one that ended too. */
  get everPaired(): boolean {
    return this.#devices.length > 0;
  }

  /**
   * Whose yes lets another device in: every paired one, and the desktop. Nobody while none is paired and none waits: the
   * first needs none. One that waits goes on waiting for the desktop when the last phone, a lost one, is unpaired.
   */
  #approvers(): DeviceRecord[] {
    const paired = this.#devices.filter(({ revokedAt }) => revokedAt === undefined);
    if (paired.length === 0 && ![...this.#waiting.values()].some((until) => Date.now() < until)) return [];
    return [...paired, { id: DESKTOP, name: "Pi Roam", publicKey: this.#desktop.publicKey.export({ format: "jwk" }) as DevicePublicKey, createdAt: 0 }];
  }

  /** The owner said yes to `approval` at the desktop. */
  approveAtDesktop({ id, keyThumbprint }: PairingApproval): void {
    const key = { key: this.#desktop.privateKey, dsaEncoding: "ieee-p1363" } as const;
    const answer = this.pairing.approve(id, DESKTOP, sign("sha256", pairingApprovalMessage(id, keyThumbprint), key).toString("base64url"));
    if (answer !== "approved") this.#log(`a yes at the desktop came to nothing: ${answer}`);
  }

  /** Ends pending pairing timers and any deferred write retries, making one last attempt if dirty. */
  dispose(): void {
    this.#stopped = true;
    clearTimeout(this.#retry);
    this.#retry = undefined;
    if (this.#dirty) {
      try {
        this.#write(this.#stored);
      } catch (error) {
        this.#log(`saving paired devices: ${error instanceof Error ? error.message : String(error)}`);
      }
    }
    this.pairing.dispose();
  }

  #write(stored: Stored): void {
    const temporary = `${this.#file}.${randomBytes(6).toString("hex")}.tmp`;
    const fd = openSync(temporary, "wx", 0o600);
    try {
      writeFileSync(fd, JSON.stringify(stored), "utf8");
      fsyncSync(fd);
    } catch (error) {
      closeSync(fd);
      try { unlinkSync(temporary); } catch {}
      throw error;
    }
    closeSync(fd);
    try {
      renameSync(temporary, this.#file);
    } catch (error) {
      try { unlinkSync(temporary); } catch {}
      throw error;
    }
    this.#dirty = false;
    this.#waitMs = RETRY_MS;
    clearTimeout(this.#retry);
    this.#retry = undefined;
  }

  #scheduleRetry(): void {
    if (this.#stopped || this.#retry !== undefined) return;
    const delay = this.#waitMs;
    this.#waitMs = Math.min(RETRY_MAX_MS, this.#waitMs * 2);
    this.#retry = setTimeout(() => {
      this.#retry = undefined;
      if (this.#stopped || !this.#dirty) return;
      try {
        this.#write(this.#stored);
      } catch (error) {
        this.#log(`saving paired devices: ${error instanceof Error ? error.message : String(error)}`);
        this.#scheduleRetry();
      }
    }, delay);
    this.#retry.unref?.();
  }

  /** Writes what already counts in memory, later when it can't be written now. */
  #saveSoon(): void {
    this.#dirty = true;
    try {
      this.#write(this.#stored);
    } catch (error) {
      this.#log(`saving paired devices: ${error instanceof Error ? error.message : String(error)}`);
      this.#scheduleRetry();
    }
  }

  #save(stored: Stored): void {
    this.#write(stored);
    this.#stored = stored;
  }

  /**
   * A signed one-use invite (`oppi://connect…`) for a phone to pair at `address`; an earlier unused one stops working,
   * and so does this one when the plugin starts anew. `open`: whether nobody used it yet and no other took its place.
   */
  invite(address: Address, name: string): { url: string; expiresAt: number; open(): boolean } {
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
    return { url: `oppi://connect?${new URLSearchParams({ v: "3", invite })}`, expiresAt, open: () => this.#stored.auth.pairingToken === pairingToken };
  }

  /**
   * Pairs a device with an invite's token, its Roam sign-in made by `signIn`; when a phone is paired already it must wait
   * for a yes. `from`: what the one who says it reads about where it comes from.
   */
  async pair(request: { pairingToken: string; devicePublicKey: unknown; deviceName: unknown; from?: string }, signIn: SignInFor): Promise<Admitted> {
    const publicKey = parseDevicePublicKey(request.devicePublicKey);
    if (publicKey === null) return { kind: "invalid" };
    // Quotes set the name off where the desktop is asked (`pair-request.ts`): one in it could end it early.
    const name = normalizeDeviceName(typeof request.deviceName === "string" ? request.deviceName.replaceAll(/[“”]/g, " ") : undefined);
    return this.#signedIn(this.pairing.pairWithInvite(request.pairingToken, { publicKey, name }, request.from), signIn);
  }

  /** What became of a device that waits, asked by itself: the first time after a yes pairs it. */
  async waited(approvalId: string, pendingToken: string, signIn: SignInFor): Promise<ApprovalStatus> {
    const outcome = this.pairing.status(approvalId, pendingToken);
    if (outcome.kind !== "pending" && outcome.kind !== "unknown") this.#waiting.delete(approvalId);
    const signedIn = this.#signedIn(outcome, signIn);
    if (outcome.kind === "enrolled") {
      const { deviceId } = outcome.result;
      const done = () => void this.#signingIn.delete(deviceId);
      this.#signingIn.set(deviceId, signedIn.then(done, done));
    }
    return signedIn;
  }

  /**
   * A device that waits takes its request back. Returns the phone it became meanwhile, by an answer it gave up: the caller
   * unpairs it, and its Roam sign-in with it, which is why one still being made is waited for.
   */
  async withdraw(approvalId: string, pendingToken: string): Promise<string | undefined> {
    const device = this.pairing.withdraw(approvalId, pendingToken);
    if (device !== undefined) await this.#signingIn.get(device);
    return device;
  }

  /** Gives a device just enrolled its Roam sign-in. One whose sign-in can't be made is not paired. */
  async #signedIn<T extends Admitted | ApprovalStatus>(outcome: T, signIn: SignInFor): Promise<T> {
    if (outcome.kind !== "enrolled") return outcome;
    const id = outcome.result.deviceId;
    try {
      const phone = await signIn({ id, name: this.#devices.find((device) => device.id === id)?.name ?? "" });
      this.#save({ ...this.#stored, phones: { ...this.#stored.phones, [id]: phone } });
      return outcome;
    } catch (error) {
      this.#drop(id);
      throw error;
    }
  }

  /** Forgets a device that never became a phone. */
  #drop(deviceId: string): void {
    this.#save({ ...this.#stored, auth: { ...this.#stored.auth, authDevices: this.#devices.filter(({ id }) => id !== deviceId) } });
  }

  /**
   * The devices paired in the last `UNUSED_MS`, one unpaired since too: that it was here is still news. A phone away
   * longer than that must pair again itself.
   */
  lately(now = Date.now()): PairedDevice[] {
    return this.#devices.flatMap(({ id, name, createdAt }) => (now - createdAt < UNUSED_MS ? [{ device: id, name, at: createdAt }] : []));
  }

  /** Those of them alerts tell of: not what was paired before there were such alerts, which the app's own page shows. */
  newly(): PairedDevice[] {
    return this.lately().filter(({ at }) => at > (this.#stored.alertsFrom ?? 0));
  }

  /** The devices paired since phone `deviceId` was, or since its person last saw them there (`see`). */
  unseen(deviceId: string): PairedDevice[] {
    const since = this.phone(deviceId)?.seen ?? this.#devices.find(({ id }) => id === deviceId)?.createdAt ?? Number.POSITIVE_INFINITY;
    return this.lately().filter(({ device, at }) => device !== deviceId && at > since);
  }

  /** Phone `deviceId` showed its person the devices paired up to `at`. */
  see(deviceId: string, at: number): void {
    const phone = this.phone(deviceId);
    if (phone) this.#save({ ...this.#stored, phones: { ...this.#stored.phones, [deviceId]: { ...phone, seen: at } } });
  }

  /** Phone `deviceId` signs its approvals by `key` from now on. */
  approveBy(deviceId: string, key: DevicePublicKey): void {
    const phone = this.phone(deviceId);
    if (phone) this.#save({ ...this.#stored, phones: { ...this.#stored.phones, [deviceId]: { ...phone, approval: { key, at: Date.now() } } } });
  }

  /** The paired phones that can approve, and since when. */
  approving(): PairedDevice[] {
    return this.#devices.flatMap(({ id, name }) => {
      const at = this.phone(id)?.approval?.at;
      return at === undefined ? [] : [{ device: id, name, at }];
    });
  }

  /**
   * Whether phone `deviceId` was last used more than `UNUSED_MS` ago. Its access tokens last minutes, so a phone away that
   * long can only come back through `challenge` and `refresh`, which are asked this first.
   */
  unused(deviceId: string, now = Date.now()): boolean {
    const device = this.#devices.find(({ id }) => id === deviceId);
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

  /**
   * The phones paired now, each with the key it paired with, the device's own name, since when, its last use, and whether
   * the Inbox is to tell of it (`fresh`).
   */
  paired(): readonly (Phone & { readonly device: string; readonly key: unknown; readonly called: string; readonly at: number; readonly used: number; readonly fresh: boolean })[] {
    return this.#devices.flatMap(({ id, publicKey, name, createdAt, lastUsedAt }) => {
      const phone = this.phone(id);
      return phone ? [{ ...phone, device: id, key: publicKey, called: name, at: createdAt, used: lastUsedAt ?? createdAt, fresh: createdAt >= (this.#stored.noticesFrom ?? 0) }] : [];
    });
  }

  /** Unpairs a phone: its key and its tokens are refused from now on. */
  revoke(deviceId: string, afterDrop?: () => void): void {
    const { [deviceId]: _gone, ...phones } = this.#stored.phones;
    const authDevices = this.#devices.map((device) =>
      device.id === deviceId ? { ...device, revokedAt: Date.now() } : device,
    );
    this.#stored = { ...this.#stored, auth: { ...this.#stored.auth, authDevices }, phones };
    this.#dirty = true;
    afterDrop?.();
    this.#saveSoon();
  }
}
