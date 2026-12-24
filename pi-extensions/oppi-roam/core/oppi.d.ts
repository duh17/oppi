// The shape of `oppi.js` (`entry.ts`), as far as the plugin uses it.
import type { KeyObject } from "node:crypto";

export type Json = null | boolean | number | string | readonly Json[] | { readonly [key: string]: Json | undefined };
export type JsonRecord = Record<string, unknown>;
/** JSON with every object's keys sorted. */
export declare function canonicalJson(value: unknown): string;

export type Challenge = { nonce: string; audience: string; expiresAt: number };
export type EnrollResult = {
  deviceId: string;
  accessToken: string;
  expiresAt: number;
  refreshChallenge: Challenge;
};
/** A P-256 key as a JWK. */
export type DevicePublicKey = { kty: "EC"; crv: "P-256"; x: string; y: string };
export type NewDevice = { publicKey: DevicePublicKey; name: string; pairing: object };
export type DeviceRecord = { id: string; name: string; publicKey: DevicePublicKey; createdAt: number; lastUsedAt?: number; revokedAt?: number };
/** The slice of Oppi's config the device store keeps: opaque here but for the devices. */
export type AuthConfig = {
  authDevices?: DeviceRecord[];
  authAccessTokens?: unknown[];
  pairingToken?: string;
  pairingTokenExpiresAt?: number;
  [key: string]: unknown;
};
export type AuthConfigStore = {
  getConfig(): AuthConfig;
  mutate(change: (config: AuthConfig) => Partial<AuthConfig>): void;
};
export declare class DeviceAuthStore {
  constructor(store: AuthConfigStore);
  /** Takes the invite `token` once, if `admit` says so in the same turn; a refused one stays usable. */
  consumePairingToken(token: string, admit: () => boolean, publicKey?: DevicePublicKey): { status: "consumed" | "refused" | "invalid" };
  enrollDevice(device: NewDevice): EnrollResult;
  issueChallenge(deviceId: string): Challenge | null;
  refresh(input: { deviceId: string; nonce: string; signature: unknown }):
    | { ok: true; accessToken: string; expiresAt: number }
    | { ok: false; code: string };
  validateAccessToken(token: string):
    | { ok: true; deviceId: string; expiresAt: number }
    | { ok: false; code: string };
}
export declare function parseDevicePublicKey(value: unknown): DevicePublicKey | null;
export declare function normalizeDeviceName(value: unknown): string;
/** The RFC 7638 thumbprint of a key. */
export declare function deviceKeyThumbprint(key: DevicePublicKey): string;
/** Whether `signature` (raw, 64 bytes) over `data` is by `key`. */
export declare function verifyDeviceSignature(key: DevicePublicKey, data: Buffer, signature: Buffer): boolean;

/** A device that waits for a yes, as the app lists it and signs for it. */
export type PairingApproval = {
  id: string;
  deviceName: string;
  method: string;
  source?: string;
  requestedAt: number;
  expiresAt: number;
  keyThumbprint: string;
};
type InviteOrigin = { method: "invite"; ttlMs: number };
export type Admitted =
  | { kind: "enrolled"; result: EnrollResult }
  | { kind: "approval_required"; approvalId: string; pendingToken: string; expiresAt: number }
  | { kind: "busy" | "invalid" };
export type ApprovalStatus = { kind: "enrolled"; result: EnrollResult } | { kind: "pending"; expiresAt: number } | { kind: "denied" | "expired" | "unknown" };
/** Who may pair, and the devices that wait: two minutes each, at most eight, in memory. */
export declare class DevicePairing {
  constructor(deps: {
    storage: {
      consumePairingToken(
        token: string,
        admit: (origin: InviteOrigin, activeDevices: number) => boolean,
        publicKey?: DevicePublicKey,
      ): { status: "consumed" | "refused"; origin: InviteOrigin } | { status: "invalid" };
      enrollDevice(device: NewDevice): EnrollResult;
      listDevices(): DeviceRecord[];
    };
    events?: PairingEvents;
    log?: Record<"info" | "warn", (event: string, context?: Record<string, unknown>) => void>;
    now?: () => number;
  });
  pairWithInvite(token: string, device: { publicKey: DevicePublicKey; name: string }, source: string | undefined): Admitted;
  /** The waiting device's own question. The first one after a yes enrolls it. */
  status(approvalId: string, pendingToken: string): ApprovalStatus;
  list(): PairingApproval[];
  /** `signature`: over `pairingApprovalMessage`, by the key device `deviceId` paired with. */
  approve(approvalId: string, deviceId: string, signature: unknown): "approved" | "not_found" | "bad_signature" | "inactive_device";
  deny(approvalId: string, deviceId: string): boolean;
  dispose(): void;
}
export type PairingEvents = {
  emitPairingApprovalRequested(approval: PairingApproval): void;
  emitPairingApprovalSettled(approvalId: string, outcome: "approved" | "denied" | "expired"): void;
};
export declare function pairingApprovalMessage(approvalId: string, keyThumbprint: string): Buffer;
/** `limit` calls in any `windowMs`, for each key. */
export declare class SourceRateLimiter {
  constructor(windowMs: number, limit: number);
  tooMany(key: string): boolean;
}

export type IdentityMaterial = {
  keyId: string;
  algorithm: "ed25519";
  privateKeyPem: string;
  publicKeyRaw: string;
  fingerprint: string;
};
export declare function identityConfigForDataDir(dataDir: string): unknown;
export declare function ensureIdentityMaterial(config: unknown): IdentityMaterial;

export type Entry = {
  readonly id: number;
  readonly kind: string;
  readonly head?: number;
  readonly model?: readonly JsonRecord[];
  readonly data?: unknown;
};
export type EntryView = { id: number; kind: string; [key: string]: unknown };
export type DocPresenter = {
  call(name: string, args: unknown): unknown;
  committedCall(callId: string): { name: string; args: unknown } | undefined;
  queuedInput(id: number): { id: string; message: string; attachments?: JsonRecord[]; carried?: boolean; createdAt: number } | undefined;
  rowStream(callId: string): undefined;
  taskStartedAt(taskId: number): number | undefined;
  nestedCallDisplay(name: string, details: unknown): unknown;
};
/** `pi.live` and `pi.inbox` as the app reads them. */
export declare function liveView(value: JsonRecord, presenter: DocPresenter): JsonRecord;
export declare function queueView(value: JsonRecord, presenter: DocPresenter): JsonRecord;
export declare class MobileRendererRegistry {
  toolDisplay(name: string, label?: string, details?: unknown): unknown;
}
export declare function projectEntry(
  entry: Entry,
  renderers: MobileRendererRegistry,
  tools: Pick<DocPresenter, "call" | "committedCall">,
): EntryView;
export declare function previewToolOutput(view: EntryView, previewBytes: number): EntryView;
export declare function renderToolCall(renderers: MobileRendererRegistry, name: string, args: unknown): unknown;
export declare function toolCallsOf(message: unknown): { id: string; name: string; args: unknown }[];
/** What an answer's `usage` measured, and a guess at one message's size: pi-ai's, as Durable counts. */
export declare function calculateContextTokens(usage: unknown): number;
export declare function estimateMessageTokens(message: unknown): number;
export declare function diffRevisions(previous: JsonRecord, next: JsonRecord): unknown[];

export type AttachRequest = {
  conversationId?: number;
  mode?: "full" | "live";
  afterEntryId?: number;
  previewBytes?: number;
};
export type OlderRequest = { beforeEntryId: number; limit?: number };
type Parsed<T> = { ok: true; message: T } | { ok: false; error: string };
export declare function parseConversationStreamAttach(frame: JsonRecord): Parsed<AttachRequest>;
export declare function parseConversationStreamOlder(frame: JsonRecord): Parsed<OlderRequest>;

/** A phone's push registration (`protocol/push/spec.md` §5), as the sender reads it. */
export type PushRegistration = {
  deviceId: string;
  keyId: string;
  publicKey: string;
  sendToken: string;
  registeredAt: number;
  events: string[];
  suites: string[];
  pqKeyId?: string;
  pqPublicKey?: string;
};
/** The app's own events: what waits on the person, a failed run, a session's word. */
export type SessionPush = {
  event: "blocked" | "error" | "notify";
  kind?: "permission" | "question" | "auth";
  sessionId: string;
  workspaceId?: string;
  title: string;
  subtitle?: string;
  body: string;
};
/** And of its devices: one waits to be let in, one was. */
export type DevicePush = ({ event: "pairing_approval"; approvalId: string } | { event: "device_enrolled"; deviceId: string }) & { title: string; body: string };
export type PushNotification = SessionPush | DevicePush;
/** What became of one push; null when the phone lists neither its event nor a suite this Pi seals. */
export type PushResult = { status: "delivered" | "gone" | "rejected" | "unavailable" | "failed" | "throttled" } | null;
export declare class PushSender {
  constructor(
    storage: {
      getConfig(): { push: { mode: "relay"; relays: string[] } };
      getPushRegistrations(): PushRegistration[];
      removePushRegistration(deviceId: string, sendToken?: string): PushRegistration | null;
    },
    options: {
      signingKey: KeyObject;
      log?: Record<"info" | "warn", (event: string, context?: Record<string, unknown>) => void>;
    },
  );
  /** Seals `notification` for the phone and hands it to the relay. Never throws. */
  send(registration: PushRegistration, notification: PushNotification): Promise<PushResult>;
  /** The relay has retired this send token: the phone must mint another. */
  isSendTokenGone(sendToken: string): boolean;
  /** Tells the relay that a registration's send token is no longer used. */
  releasePermission(registration: PushRegistration): void;
}
export declare function checkPushRegistration(input: {
  body: JsonRecord;
  deviceId: string;
  devicePublicKey: unknown;
  serverFingerprint: string;
  primaryRelay: string;
  now: number;
}):
  | {
      ok: true;
      keyId: string;
      publicKey: string;
      sendToken: string;
      events: string[];
      suites: string[];
      pq?: { keyId: string; publicKey: string };
    }
  | { ok: false; status: 400 | 401 | 409; error: string };
export declare function parseRelayOrigin(raw: unknown): { ok: true; value: string } | { ok: false; error: string };

export type ProtectedRoots = {
  home: string;
  dataDir: string | null;
  agentDir: string | null;
  credentialDirs?: readonly string[];
  roamDataDirs?: readonly string[];
};
export declare function isCredentialPath(absolutePath: string, roots: ProtectedRoots): boolean;
export declare function isPathWithinRoot(candidate: string, root: string): boolean;
export declare function compareDirEntryNames(a: string, b: string): number;

export declare const oppiVersion: string;
export declare function fileType(name: string): string;
