import type { AuthEvent, AuthType, Credential } from "@earendil-works/pi-ai";
import type { VaultErrorCode } from "./errors.js";

export type VaultMode = "standard" | "vault";

export type VaultProviderCoverage =
  "protected" | "not_protected" | "managed_elsewhere" | "waiting_for_approval";

export type VaultRouteChannel = "built-in" | "admin-cli" | "copilot-token";

/** A request header that may carry a vault credential. */
export type VaultCredentialHeader =
  "authorization" | "x-api-key" | "x-goog-api-key" | "api-key" | "cf-aig-authorization";

/** One allowlisted provider destination: method + https origin + path prefix. */
export interface VaultRoute {
  providerId: string;
  origin: string;
  pathPrefix: string;
  methods: string[];
  reason: string;
  channel: VaultRouteChannel;
  approvedAt?: number;
  /** Explicit owner approval for loopback/private destinations (tests, local gateways). */
  allowPrivate?: boolean;
  /**
   * Headers this route takes its credential in: the API's own for a built-in route, the one the
   * owner approved for an admin route. Broker-internal.
   */
  credentialHeaders: VaultCredentialHeader[];
}

/** A route as status reports it: which header carries the credential stays in the broker. */
export type VaultRouteSummary = Omit<VaultRoute, "credentialHeaders">;

/** A refused request recorded for the status screen and its approval command. */
export interface VaultWaitingRoute {
  providerId?: string;
  origin: string;
  method?: string;
  path?: string;
  approvalCommand: string;
}

/** Per-provider coverage as shown in the app and CLI. */
export interface VaultProviderStatus {
  providerId: string;
  state: VaultProviderCoverage;
  detail?: string;
}

export interface VaultStatus {
  mode: VaultMode;
  available: boolean;
  error?: string;
  rekeyRecommended?: boolean;
  migratedProviders?: string[];
  providers: VaultProviderStatus[];
  routes: VaultRouteSummary[];
  waitingRoutes: VaultWaitingRoute[];
  recentChanges?: VaultCredentialChange[];
  changeCount?: number;
}

export interface VaultCredentialSummary {
  providerId: string;
  type: Credential["type"];
  expiresAt?: number;
}

/** A credential stored or removed in the broker, by any caller. */
export interface VaultCredentialChange {
  type: "put" | "delete";
  providerId: string;
  at: number;
}

export interface VaultBrokerStatus {
  knownProviders: string[];
  credentials: VaultCredentialSummary[];
  routes: VaultRouteSummary[];
  waitingRoutes: VaultWaitingRoute[];
  /** Newest first, since the broker started; the most recent MAX_RECENT_CHANGES. */
  recentChanges: VaultCredentialChange[];
  /** Every change since the broker started, including those no longer in recentChanges. */
  changeCount: number;
}

/** What the auth.json migration has done so far, as the broker keeps it. */
export interface VaultMigrationState {
  completed: boolean;
  /** Known-provider ids the broker had when the migration completed. */
  completedProviders: string[];
  /** Provider id -> sha256 of the auth.json entry the migration put into the vault. */
  journal: Record<string, string>;
}

/** JSON-serializable sign-in prompt streamed from the broker to the caller (no AbortSignal). */
export type VaultSignInPrompt =
  | { type: "text"; message: string; placeholder?: string }
  | { type: "secret"; message: string; placeholder?: string }
  | {
      type: "select";
      message: string;
      options: ReadonlyArray<{ id: string; label: string; description?: string }>;
    }
  | { type: "manual_code"; message: string; placeholder?: string };

/** Non-secret sign-in completion summary returned by the broker; never carries tokens or keys. */
export interface VaultSignInResult {
  providerId: string;
  type: Credential["type"];
}

/** Control-socket request initiating an interactive sign-in inside the broker. */
export interface VaultSignInRequest {
  op: "signIn";
  providerId: string;
  method: AuthType;
  deviceId?: string;
  agentName?: string;
  timeoutMs?: number;
}

/** NDJSON frames sent by the broker during a `signIn` control-socket session. */
export type VaultSignInServerFrame =
  | { type: "event"; event: AuthEvent }
  | { type: "prompt"; id: string; prompt: VaultSignInPrompt }
  | { type: "prompt_cancel"; id: string }
  | { ok: true; result: VaultSignInResult }
  | { ok: false; code: VaultControlErrorCode; error: string };

/** NDJSON frames sent by the caller after the initial `signIn` request line. */
export type VaultSignInClientFrame =
  | { type: "prompt_response"; id: string; value: string }
  | { type: "prompt_error"; id: string; error?: string }
  | { type: "cancel"; reason?: string };

export type VaultControlRequest =
  | { op: "health" }
  | { op: "put"; providerId: string; credential: Credential }
  | { op: "delete"; providerId: string }
  | { op: "list" }
  | { op: "ensureFresh"; providerId: string; minValidityMs?: number }
  | { op: "status" }
  | { op: "migrationState" }
  | { op: "migrationPut"; providerId: string; credential: Credential; sourceHash: string }
  | { op: "migrationComplete" }
  | VaultSignInRequest;

export type VaultControlErrorCode = VaultErrorCode;

export type VaultControlResponse =
  { ok: true; result: unknown } | { ok: false; code: VaultControlErrorCode; error: string };
