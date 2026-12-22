// The shape of `oppi.js` (`entry.ts`), as far as the plugin uses it.
export type Json = null | boolean | number | string | readonly Json[] | { readonly [key: string]: Json | undefined };
export type JsonRecord = Record<string, unknown>;

export type Challenge = { nonce: string; audience: string; expiresAt: number };
export type EnrollResult = {
  deviceId: string;
  accessToken: string;
  expiresAt: number;
  refreshChallenge: Challenge;
};
export type DeviceRecord = { id: string; name: string; createdAt: number; lastUsedAt?: number; revokedAt?: number };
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
  enrollViaPairing(token: string, device: { publicKey: unknown; name?: unknown }): EnrollResult | null;
  issueChallenge(deviceId: string): Challenge | null;
  refresh(input: { deviceId: string; nonce: string; signature: unknown }):
    | { ok: true; accessToken: string; expiresAt: number }
    | { ok: false; code: string };
  validateAccessToken(token: string):
    | { ok: true; deviceId: string; expiresAt: number }
    | { ok: false; code: string };
}
export declare function parseDevicePublicKey(value: unknown): unknown;
export declare function normalizeDeviceName(value: unknown): string;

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
  queuedInput(id: number): { id: string; message: string; createdAt: number } | undefined;
  rowStream(callId: string): undefined;
  taskStartedAt(taskId: number): number | undefined;
  nestedCallDisplay(name: string, details: unknown): unknown;
};
export declare const CONVERSATION_CLIENT_DOCS: readonly {
  readonly kind: string;
  readonly live: boolean;
  project(value: JsonRecord, presenter: DocPresenter): JsonRecord;
}[];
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

export declare const oppiVersion: string;
