// What a phone signs once: a nonce of this Pi's for one purpose, and the check of the signature. For a yes to a request
// (`approvals.ts`) and for a page of Roam's (`server.ts`), each with challenges of its own.

import { randomBytes } from "node:crypto";
import { type DevicePublicKey, verifyDeviceSignature } from "../core/oppi.js";

/** How many of one kind wait for a phone's signature at a time: the oldest goes for a new one. */
const CHALLENGES_A_DEVICE = 4;

/** Nonces, each for one phone and one `Purpose`, once and for `lasts` milliseconds. In memory only. */
export class Challenges<Purpose> {
  readonly #open = new Map<string, { readonly device: string; readonly purpose: Purpose; readonly expiresAt: number }>();
  readonly #lasts: number;

  constructor(lasts: number) {
    this.#lasts = lasts;
  }

  give(device: string, purpose: Purpose): { nonce: string; expiresAt: number } {
    const now = Date.now();
    for (const [nonce, { expiresAt }] of this.#open) if (expiresAt <= now) this.#open.delete(nonce);
    const own = [...this.#open].filter(([, each]) => each.device === device);
    for (const [nonce] of own.slice(0, Math.max(0, own.length - CHALLENGES_A_DEVICE + 1))) this.#open.delete(nonce);
    const nonce = randomBytes(32).toString("base64url");
    const expiresAt = now + this.#lasts;
    this.#open.set(nonce, { device, purpose, expiresAt });
    return { nonce, expiresAt };
  }

  /** What phone `device` got `nonce` for, once. */
  redeem(device: string, nonce: unknown): Purpose | undefined {
    const found = this.#open.get(String(nonce));
    if (found?.device !== device) return undefined;
    this.#open.delete(String(nonce));
    return found.expiresAt > Date.now() ? found.purpose : undefined;
  }

  /** Drops all of them. */
  clear(): void {
    this.#open.clear();
  }
}

/** Whether `signature` is `key`'s over `lines`. The first line says what it is for, so that none stands for another. */
export function signed(key: DevicePublicKey | undefined, lines: readonly unknown[], signature: unknown): boolean {
  const bytes = Buffer.from(typeof signature === "string" ? signature : "", "base64url");
  return key !== undefined && bytes.length === 64 && verifyDeviceSignature(key, Buffer.from(lines.join("\n")), bytes);
}
