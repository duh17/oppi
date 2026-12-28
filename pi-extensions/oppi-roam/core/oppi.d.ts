// The shape of `oppi.js` (`entry.ts`), as far as the plugin uses it.
import type { KeyObject } from "node:crypto";
import type { Api, Model } from "@earendil-works/pi-roam/v1";

export type Json = null | boolean | number | string | readonly Json[] | { readonly [key: string]: Json | undefined };
export type JsonRecord = Record<string, unknown>;
/** JSON with every object's keys sorted. */
export declare function canonicalJson(value: unknown): string;

/** What a phone's person allowed (`server/src/shared/types/protocol.ts`): model providers, each with its hosts or at any. */
export type AiSharing = { providers: { id: string; hosts?: string[] }[] };
/** A request's `sharing`; undefined when it has none. A malformed one throws. */
export declare function readAiSharing(value: unknown): AiSharing | undefined;
/** Who would get it: `provider` as a permission names it. */
export type ModelRecipient = { provider: string; name: string; providerName?: string; host?: string | undefined; destination: unknown };
/** Where `models` would send a request of `model` to now. It throws when a sign-in that alone says it takes over 3 seconds. */
export declare function modelRecipient(
  models: {
    /** Whether the provider's sign-in can name an address of its own. */
    isUsingOAuth(provider: string): boolean;
    getAuth(model: Model<Api>, options: { signal: AbortSignal }): Promise<{ auth: { baseUrl?: string | undefined }; env?: Record<string, string> | undefined } | undefined>;
  },
  model: Model<Api>,
): Promise<ModelRecipient>;
/** Refuses a `recipient` that isn't allowed. */
export declare function requireSharing(sharing: AiSharing | undefined, recipient: ModelRecipient | undefined): void;
export declare class AiSharingRequiredError extends Error {}
export declare function sharingRefusal(error: AiSharingRequiredError): { error: string; code: string; sharingRequired: ModelRecipient };

/** Whether a sign-in's page may be opened: https, or http on the computer itself. */
export declare function isSafeAuthorizationUrl(value: string): boolean;
/** The words a provider's sign-in program asks of whoever offers it, by Pi's id of the provider. */
export declare function signInPresentationForProvider(provider: string): JsonRecord | undefined;
/** Whether Add Provider lists a provider first, by Pi's id. */
export declare function isSuggestedProvider(provider: string): boolean;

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
  /** The waiting device takes its request back. Returns the device its last question enrolled just before, to be revoked. */
  withdraw(approvalId: string, pendingToken: string): string | undefined;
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
  queuedInput(id: number): { id: string; message: string; attachments?: JsonRecord[]; context?: readonly PromptContextItem[]; carried?: boolean; createdAt: number } | undefined;
  rowStream(callId: string): undefined;
  taskStartedAt(taskId: number): number | undefined;
  nestedCallDisplay(name: string, details: unknown): unknown;
};
/** A passage a person commented on (`server/src/shared/types/protocol.ts`). */
export type PromptContextItem = {
  readonly source: string;
  readonly label?: string;
  readonly path?: string;
  readonly url?: string;
  readonly quote?: string;
  readonly anchor?: string;
  readonly note?: string;
  readonly [field: string]: unknown;
};
/** A prompt's `context`, undefined when it has none; throws in words at a wrong shape and past a limit. */
export declare function readPromptContext(value: unknown): PromptContextItem[] | undefined;
/** The longest quote, anchor or note, in characters: an item with a longer one is not read. */
export declare const PROMPT_CONTEXT_MAX_TEXT: number;
/** Where an item is, in words. */
export declare function promptContextPlace(item: PromptContextItem): string;
/** A message with comments, and the entry it is, as the app reads them. */
export declare function withPromptContext(text: string, items: readonly PromptContextItem[]): { text: string; textOffset: number };
export declare function userInputEntry(textOffset: number, items: readonly PromptContextItem[]): { kind: string; data: JsonRecord };
/** `pi.live` and `pi.inbox` as the app reads them. */
export declare function liveView(value: JsonRecord, presenter: DocPresenter): JsonRecord;
export declare function queueView(value: JsonRecord, presenter: DocPresenter): JsonRecord;
/** Who sent a message nobody typed, as the app's card for it names them (`server/src/shared/types/protocol.ts`). */
export type MessageOrigin =
  | {
      readonly kind: "session";
      readonly sessionId: string;
      readonly name?: string;
      readonly intent: "task" | "report" | "message";
      readonly outcome?: "done" | "failed";
    }
  | {
      readonly kind: "view";
      readonly sessionId: string;
      readonly name: string;
      readonly intent: "message";
      readonly view: string;
      readonly source: string;
      readonly icon?: { readonly kind: "symbol"; readonly name: string };
    };
/** The entry a message from `origin` is. */
export declare function agentMessageEntry(origin: MessageOrigin): { kind: string; data: JsonRecord };
export declare class MobileRendererRegistry {
  toolDisplay(name: string, definition?: { label?: string }, details?: unknown): unknown;
}
export declare function projectEntry(
  entry: Entry,
  renderers: MobileRendererRegistry,
  tools: Pick<DocPresenter, "call" | "committedCall">,
): EntryView;
export declare function previewToolOutput(view: EntryView, previewBytes: number): EntryView;
/** The rows of Oppi's outline; `entries` grows as Pi session entries are added, oldest first. */
export declare class TraceOutlineRows {
  constructor(options: { mobileRenderers: MobileRendererRegistry });
  readonly entries: readonly JsonRecord[];
  add(entry: { type: string; id: string; timestamp: string; message?: JsonRecord; content?: string }): void;
}
/** `data` as JSON, compressed as `acceptEncoding` allows. */
export declare function encodeJson(data: unknown, acceptEncoding: string | undefined): { body: Buffer; coding: "br" | "gzip" | null };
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

/** What the app on one socket says of its phone tools (`server/src/shared/phone-relay.ts`). */
export type PhoneToolsLink = {
  /** A `phone_tools_provider` or `phone_mcp` frame, `bytes` long: the relay refuses one that is too large. */
  frame(record: JsonRecord, bytes?: number): void;
  closed(): void;
};
/** The relay to the tools in open apps: the one that came to the front last is asked, for at most 150 seconds. */
export declare class PhoneRelay {
  constructor(options: { version: string; log: (level: "info" | "warn", event: string, deviceId: string, context: JsonRecord) => void });
  attach(deviceId: string, send: (event: JsonRecord) => boolean): PhoneToolsLink;
  /** Answers a refusal too, as the phone does; rejects only once `signal` aborts. */
  call(
    name: string,
    args: JsonRecord,
    caller: { kind: "local_client"; client?: string },
    signal?: AbortSignal,
  ): Promise<{ content: readonly JsonRecord[]; structuredContent?: JsonRecord; isError?: boolean }>;
  dispose(): void;
}
/** A caller's label as the app may show it: one line, at most 80 characters. */
export declare function localClientLabel(raw: string | null): string | undefined;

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
  /** The page a tap opens, for what no chat shows. */
  link?: string;
  title: string;
  subtitle?: string;
  body: string;
};
/** And of its devices: one waits to be let in, one was. */
export type DevicePush = ({ event: "pairing_approval"; approvalId: string } | { event: "device_enrolled"; deviceId: string }) & { title: string; body: string };
export type PushNotification = SessionPush | DevicePush;
/** The longest beginning of `head`, with `tail`, that fits a push beside its other fields. */
export declare function fitPushBody(plaintext: Omit<SessionPush, "body">, head: string, tail: string): string;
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

export declare function isPathWithinRoot(candidate: string, root: string): boolean;
/** The first line of an error, as Oppi's lists show it: without control and direction marks, at most 512 characters; `redact` sees no more than its first 4,096. */
export declare function errorLine(text: unknown, redact: (line: string) => string): string | undefined;
/** `text` as one line, without marks that show nothing but turn or hide what is around them; undefined when nothing is left. */
export declare function oneLine(text: string | undefined): string | undefined;
/** `input` with the secrets Oppi knows by their shape blacked out, as in its log. */
export declare function redactLogString(input: string): string;
export declare function compareDirEntryNames(a: string, b: string): number;
export declare const MAX_WORKSPACE_FILE_EDIT_BYTES: number;
export declare function workspaceFileEtag(bytes: Uint8Array): string;
export declare function isPlainText(bytes: Uint8Array): boolean;
/** One call at a time per key, in the order they came. */
export declare class KeyedMutex {
  withLock<T>(key: string, fn: () => Promise<T>): Promise<T>;
}

/** Folders Oppi's file index leaves out: anywhere, and right in its root. */
export declare const SEARCH_IGNORE_DIRS: ReadonlySet<string>;
export declare const SEARCH_ROOT_IGNORE_DIRS: ReadonlySet<string>;

/** Reading a repository without its configuration (`server/src/shared/git-shadow.ts`): what to ask it, */
export declare const GIT_QUESTIONS: Readonly<Record<"top" | "folders" | "branch" | "commit" | "settings" | "worktrees", readonly string[]>>;
export declare const GIT_QUESTION_ENV: Record<string, string>;
/** a read's command line, or an error for what is none, */
export declare function gitRead(args: readonly string[]): string[];
/** and the Git folder to run it with; null when the answers say too little. */
export type ShadowPlan = {
  folders: string[];
  files: { name: string; text: string; after?: string }[];
  links: { name: string; target: string }[];
  linkAll: string;
  env: Record<string, string>;
};
export declare function shadowPlan(top: string, answers: Record<"folders" | "branch" | "commit" | "settings", string>): ShadowPlan | null;

/** Git where a folder is: Oppi's Git reads run their commands and read working files through it. */
export type RemoteGit = {
  readonly kind: "remote";
  readonly machine: string;
  run(
    cwd: string,
    args: readonly string[],
    options: { maxBuffer?: number; encoding?: string },
  ): Promise<{ error: (Error & { code?: unknown }) | null; stdout: string | Buffer; stderr: string | Buffer }>;
  read(path: string, maxBytes: number): Promise<{ bytes: Buffer; size: number } | null>;
};
export type FileDiff = JsonRecord & { currentText: string; hunks: { lines: { text: string }[] }[] };
export declare function getGitStatus(dir: string, git: RemoteGit): Promise<JsonRecord>;
/** Undefined when Git couldn't say. */
export declare function getWorkspaceGitSummary(dir: string, git: RemoteGit): Promise<JsonRecord | undefined>;
export declare function getCommitGraph(dir: string, git: RemoteGit, offset: number, limit: number): Promise<JsonRecord>;
export declare function getCommitDetail(dir: string, git: RemoteGit, sha: string): Promise<JsonRecord>;
export declare function getCommitFileDiff(dir: string, git: RemoteGit, sha: string, path: string, workspaceId: string): Promise<FileDiff>;
export declare function buildWorkspaceReviewDiff(args: {
  workspaceId: string;
  workspaceRoot: string;
  trust: RemoteGit;
  path: string;
  /** The name a rename took `path` from; null: from none. Left out, Git is asked. */
  previous?: string | null;
}): Promise<FileDiff>;
/** What an edit or write call did, by path as the agent wrote it; nothing for another tool. */
export declare function extractToolMutations(name: unknown, args: unknown): { path: string | null }[];
type FileMutation = { id: string; kind: "edit" | "write" };
export declare function collectFileMutations(calls: readonly { type: string; id: string; tool: string; args: unknown }[], path: string): FileMutation[];
export declare function sessionFileDiff(args: { workspaceId: string; sessionId: string; path: string; mutations: FileMutation[]; currentText: string; maxText: number }): FileDiff | null;
export declare function requestedGitBlob(
  args: { trust: RemoteGit; cwd: string; revision: string; path: string; blobOnly?: boolean },
  maxBytes: number,
): Promise<Buffer>;
/** `--name-status -z`; `previous`: the name before a rename or copy. */
export declare function parseNameStatus(out: string): { status: string; path: string; previous?: string }[];
export declare function parseWorktreePorcelain(raw: string): { path: string; headSha: string | null; branch: string | null }[];
export declare class HttpStatusError extends Error {
  readonly status: number;
}
export declare function isOneEmoji(text: string): boolean;

/** The SF Symbols a page and what lists it may name. */
export declare const EXTENSION_UI_SURFACE_ICON_NAMES: readonly string[];
type PaneRoute = { readonly kind: string; readonly origin?: string; readonly path?: string | null };
/** An `oppi://` pane link; undefined for another link. */
export declare function decodePaneLink(link: string): { ok: true; link: { server: string | null; route: PaneRoute } } | { ok: false } | undefined;
/** Why `link` is not a place a pin could name. */
export declare function pinLinkProblem(link: string): string | undefined;
/** Why `page` is no page's id: a path of one to three steps. */
export declare function screenPageIdProblem(page: string): string | undefined;
/** `value` as the app gets it, or the rule of Oppi's page vocabulary it breaks. */
export declare function screenPageToSend(value: unknown, tileLinkProblem?: (link: string) => string | undefined): { page: JsonRecord; problem?: undefined } | { problem: string };

export declare const oppiVersion: string;
export declare function fileType(name: string): string;

type TelemetryLog = { warn(event: string, context?: JsonRecord): void; error(event: string, context?: JsonRecord): void };
/** The daily files of the app's diagnostics in `folder`, made with the first record. Without `limits`, those of an Oppi server's settings. */
export declare class TelemetryEventWriter {
  constructor(folder: string, options?: { log?: TelemetryLog; limits?: { retentionDays: number; maxBytes: number } });
  /** Removes the files past their days. */
  pruneAll(): void;
}
/** Checks an upload as an Oppi server does and hands it to the writer. `strict`: a file goes by the day it came, and what can't be written throws. */
export declare class TelemetryUploads {
  constructor(writer: TelemetryEventWriter, options?: { log?: TelemetryLog; strict?: boolean });
  events(body: unknown): { status: number; body: object };
  metricKit(body: unknown): { status: number; body: object };
  clientLogs(body: unknown): { status: number; body: object };
}
