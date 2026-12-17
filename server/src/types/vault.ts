/** Mode and coverage reported by GET /vault/status and `oppi vault status`. */
export type VaultMode = "standard" | "vault";

export type VaultProviderCoverage =
  "protected" | "not_protected" | "managed_elsewhere" | "waiting_for_approval";

export type VaultRouteChannel = "built-in" | "admin-cli" | "copilot-token";

export interface VaultRouteStatus {
  providerId: string;
  origin: string;
  pathPrefix: string;
  methods: string[];
  reason: string;
  channel: VaultRouteChannel;
  approvedAt?: number;
  allowPrivate?: boolean;
}

export interface VaultWaitingRouteStatus {
  providerId?: string;
  origin: string;
  method?: string;
  path?: string;
  approvalCommand: string;
}

/** A credential stored or removed in the vault broker by any caller (phone, server, an agent). */
export interface VaultCredentialChangeStatus {
  type: "put" | "delete";
  providerId: string;
  /** Unix milliseconds. */
  at: number;
}

export interface VaultProviderStatus {
  providerId: string;
  state: VaultProviderCoverage;
  detail?: string;
}

export interface VaultStatus {
  mode: VaultMode;
  available: boolean;
  error?: string;
  /** True after migrating literal credentials from auth.json: owner should replace keys / re-sign-in. */
  rekeyRecommended?: boolean;
  migratedProviders?: string[];
  providers: VaultProviderStatus[];
  routes: VaultRouteStatus[];
  waitingRoutes: VaultWaitingRouteStatus[];
  /** Vault mode: the most recent credential changes since the broker started, newest first. */
  recentChanges?: VaultCredentialChangeStatus[];
  /** Vault mode: every credential change since the broker started, listed or not. */
  changeCount?: number;
}
