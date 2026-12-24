// ─── Devices and pairing ───

/** Coarse capability scope for an authenticated credential. */
export type DeviceScope = "device" | "admin" | "mirror";

/** Canonical P-256 device public key (JWK, RFC 7517 §6). */
export interface DevicePublicKey {
  kty: "EC";
  crv: "P-256";
  x: string;
  y: string;
}

/**
 * How a device got its pairing approved: a `pt_` invite, a same-user Tailscale invite, a typed
 * pairing code (`oppi pair --code`), or `auth.module`. Nothing enrolls a `local` device any more: one
 * that an earlier server enrolled over its Unix socket keeps that record, and the network listeners
 * keep refusing it.
 */
export type PairingMethod = "invite" | "tailscale" | "code" | "custom" | "local";

/** Enrollment facts kept with the device record. Absent on devices paired before they existed. */
export interface DevicePairingInfo {
  method: PairingMethod;
  /** Client IP, or the Tailscale login for `tailscale`, or the custom approver's `source`. */
  source?: string;
  /** Set when an existing device approved this pairing. */
  approvedByDeviceId?: string;
  /** `code` only: the owner minted the code with `--preapproved`, so no device approved it. */
  preapproved?: boolean;
  /** `code` only: the owner's `--name` label, which is also the device record's `name`. */
  label?: string;
  /** `code` only, with a label: the name the device itself sent when it paired. */
  deviceName?: string;
  /** `code` only: the code that paired it, so revoking the device clears that code. */
  codeId?: string;
}

/** Per-device identity stored server-side. Only the public key, never a private key. */
export interface DeviceRecord {
  id: string;
  name: string;
  publicKey: DevicePublicKey;
  scope: DeviceScope;
  /** Enrollment time. */
  createdAt: number;
  lastUsedAt?: number;
  revokedAt?: number;
  pairing?: DevicePairingInfo;
}

/**
 * Where the outstanding `pt_` invite came from. Stored next to `pairingToken` and cleared with it:
 * the approval policy needs the issued TTL and whether `/pair/tailscale` minted it.
 */
export interface PairingTokenOrigin {
  method: "invite" | "tailscale" | "code";
  ttlMs: number;
  /** Tailscale login for `tailscale`. */
  source?: string;
  /** `code` only: the owner waived the approval an existing device would otherwise give. */
  preapproved?: boolean;
  /** `code` only: the owner's label for the device that pairs with it. */
  label?: string;
  /** `code` only: the code's id, recorded on every device it pairs. */
  codeId?: string;
  /** `code` only: how many devices it pairs (`--max-uses`); absent means 1. */
  maxUses?: number;
}

/**
 * The outstanding pairing code (`oppi pair --code`), apart from the invite slot so minting one
 * never replaces the other. Only the code's hash is kept. `inviteToken` is the signed envelope
 * over `pairingToken` that `POST /pair/code` hands out (a pairing credential, so its key ends in
 * `Token` for redaction); each time `/pair` accepts that token or queues it for approval it
 * spends one use, and it clears the slot with the last.
 */
export interface PairingCodeSlot {
  /** `sha256:<hex>` of the normalized 12-character code. */
  codeHash: string;
  pairingToken: string;
  /** base64url signed invite envelope, the `invite` param of an `oppi://connect` link. */
  inviteToken: string;
  expiresAt: number;
  /** Devices it may still pair, 1 to `origin.maxUses`; 1 for a slot stored before it existed. */
  usesLeft: number;
  origin: PairingTokenOrigin;
}

/** Short-lived access token stored hashed at rest. The server is the only verifier. */
export interface AccessTokenRecord {
  id: string;
  tokenHash: string;
  deviceId: string;
  scope: DeviceScope;
  createdAt: number;
  expiresAt: number;
  lastUsedAt?: number;
}
