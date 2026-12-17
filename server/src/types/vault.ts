/** Mode and coverage reported by GET /vault/status and `oppi vault status`. */
export type VaultMode = "standard" | "vault";

export type VaultProviderCoverage =
  "protected" | "not_protected" | "managed_elsewhere" | "waiting_for_approval";

export type VaultRouteChannel = "built-in" | "admin-cli" | "copilot-token" | "phone";

export interface VaultRouteStatus {
  providerId: string;
  origin: string;
  pathPrefix: string;
  methods: string[];
  reason: string;
  channel: VaultRouteChannel;
  approvedAt?: number;
  approverId?: string;
  allowPrivate?: boolean;
}

export interface VaultWaitingRouteStatus {
  waitingKey?: string;
  /** Unexpired pending approval id already created for this waiting route, if any. */
  pendingApprovalId?: string;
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
  /** Number of enrolled phone approvers (0 when approvals are off or untrusted). */
  approverCount?: number;
  /** True while approvers.json exists (active or untrusted fail-closed). */
  approvalsGated?: boolean;
  /** Present when approvers.json exists but is untrusted or corrupt (fail closed). */
  approversError?: string;
  /** Number of unexpired pending approvals waiting in memory. */
  pendingApprovalCount?: number;
}

export interface VaultBrokerKeyResponse {
  brokerKeyId: string;
  publicKeyB64: string;
}

export interface VaultEnrollCandidateRequest {
  publicKeyX963: string;
  label: string;
}

export interface VaultEnrollCandidateResponse {
  id: string;
  label: string;
  expiresAt: number;
}

export type VaultApprovalAction =
  "put" | "sealed_put" | "migration_put" | "sign_in" | "delete" | "route_add";

export interface VaultApprovalDisplayRow {
  label: string;
  value: string;
  warn?: boolean;
}

export interface VaultApprovalDisplay {
  title: string;
  rows: VaultApprovalDisplayRow[];
}

export interface VaultApprovalPayload {
  v: 1;
  type: "oppi-vault-approval";
  broker: string;
  id: string;
  issuedAt: number;
  expiresAt: number;
  action: VaultApprovalAction;
  display: VaultApprovalDisplay;
  sealedDigest?: string;
}

export interface VaultPendingApproval {
  id: string;
  payloadB64: string;
}

export interface VaultApprovalsResponse {
  approvals: VaultPendingApproval[];
}

export interface VaultRequestRouteApprovalRequest {
  waitingKey: string;
}

export interface VaultSealedPutRequest {
  providerId: string;
  enc: string;
  ct: string;
}

export interface VaultPendingCreationResponse {
  pendingApproval: string;
  payloadB64: string;
}

export interface VaultApproveRequest {
  id: string;
  approverId: string;
  signature: string;
}

export interface VaultApproveResponse {
  approved: true;
  id: string;
  action: string;
  providerId: string;
}

export interface VaultRemoveRouteRequest {
  providerId?: string;
  origin?: string;
  pathPrefix?: string;
}

export interface VaultRemoveRouteResponse {
  removed: number;
}
