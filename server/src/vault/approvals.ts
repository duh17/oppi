import { createHash, randomBytes, verify } from "node:crypto";
import type { Credential } from "@earendil-works/pi-ai";
import { isLoopbackHostname } from "../request-trust.js";
import {
  decodeP256PublicKeyX963Base64,
  parseP256PublicKeyX963,
  readVaultApprovers,
} from "./approvers.js";
import { VaultError } from "./errors.js";
import type { VaultPaths } from "./paths.js";
import { validateRouteOrigin } from "./routes.js";
import type {
  VaultApprovalDisplay,
  VaultApprovalDisplayRow,
  VaultApprovalPayload,
} from "../types/vault.js";
import type { VaultCredentialHeader, VaultRoute } from "./types.js";

export const MAX_PENDING_APPROVALS = 32;
export const PENDING_APPROVAL_TTL_MS = 10 * 60 * 1000;
const APPROVAL_SIGNATURE_BYTES = 64;

export interface VaultPendingApprovalSummary {
  id: string;
  payloadB64: string;
}

export type PendingApprovalOperation =
  | { kind: "put"; providerId: string; credential: Credential }
  | { kind: "sealed_put"; providerId: string; credential: Credential; sealedDigest: string }
  | { kind: "migration_put"; providerId: string; credential: Credential; sourceHash: string }
  | { kind: "sign_in"; providerId: string; credential: Credential }
  | { kind: "delete"; providerId: string }
  | {
      kind: "route_add";
      waitingKey: string;
      route: Omit<VaultRoute, "channel" | "approverId" | "approvedAt" | "allowPrivate">;
    };

export interface PendingApprovalRecord {
  id: string;
  brokerKeyId: string;
  issuedAt: number;
  expiresAt: number;
  expectedGeneration?: number;
  migrationCredentialHash?: string;
  operation: PendingApprovalOperation;
  payloadBytes: Buffer;
  payloadB64: string;
}

function canonicalJson(value: unknown): string {
  if (value === null || typeof value !== "object") {
    return JSON.stringify(value);
  }
  if (Array.isArray(value)) {
    return `[${value.map((item) => (item === undefined ? "null" : canonicalJson(item))).join(",")}]`;
  }
  const entries = Object.entries(value as Record<string, unknown>)
    .filter(([, v]) => v !== undefined)
    .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
  return `{${entries.map(([k, v]) => `${JSON.stringify(k)}:${canonicalJson(v)}`).join(",")}}`;
}

/** Deterministic SHA-256 digest of a credential's canonical JSON representation. */
export function migrationCredentialDigest(credential: Credential): string {
  return createHash("sha256").update(canonicalJson(credential), "utf8").digest("hex");
}

/** Escape any character outside printable ASCII (0x20..0x7e) so control and bidi chars never pass raw. */
export function toPrintableAscii(value: string): string {
  let out = "";
  for (let i = 0; i < value.length; i += 1) {
    const code = value.charCodeAt(i);
    if (code >= 0x20 && code <= 0x7e) {
      out += value.charAt(i);
    } else {
      out += `\\u${code.toString(16).padStart(4, "0")}`;
    }
  }
  return out;
}

function row(label: string, value: string, warn?: boolean): VaultApprovalDisplayRow {
  return {
    label: toPrintableAscii(label),
    value: toPrintableAscii(value),
    ...(warn ? { warn: true } : {}),
  };
}

function replacesDescription(existing: Credential | undefined): { text: string; warn: boolean } {
  if (!existing) return { text: "None (new credential)", warn: false };
  if (existing.type === "api_key") {
    return { text: "Replaces stored API key", warn: true };
  }
  return { text: "Replaces stored OAuth sign-in", warn: true };
}

function apiKeySuffix(credential: Credential): string {
  if (credential.type !== "api_key") return "n/a";
  const key = credential.key ?? "";
  if (key.length < 4) return "short key (< 4 chars)";
  return `ends in ...${toPrintableAscii(key.slice(-4))}`;
}

/** Best-effort non-secret account identity from an OAuth credential (token fields or JWT claims). */
export function extractAccountIdentity(credential: Credential): string {
  if (credential.type !== "oauth") return "account not reported";
  const record = credential as unknown as Record<string, unknown>;
  for (const field of [
    "email",
    "accountEmail",
    "accountId",
    "account_id",
    "login",
    "username",
    "org",
    "organization",
  ]) {
    const candidate = record[field];
    if (typeof candidate === "string" && candidate.trim().length > 0) {
      return toPrintableAscii(candidate.trim().slice(0, 120));
    }
  }
  const parts = credential.access.split(".");
  if (parts.length === 3 && parts[1]) {
    try {
      const decoded = JSON.parse(Buffer.from(parts[1], "base64url").toString("utf8")) as Record<
        string,
        unknown
      >;
      for (const claim of ["email", "preferred_username", "upn", "sub"]) {
        const value = decoded[claim];
        if (typeof value === "string" && value.trim().length > 0) {
          return toPrintableAscii(value.trim().slice(0, 120));
        }
      }
      const openaiAuth = decoded["https://api.openai.com/auth"];
      if (typeof openaiAuth === "object" && openaiAuth !== null) {
        const accountId = (openaiAuth as Record<string, unknown>).chatgpt_account_id;
        if (typeof accountId === "string" && accountId.trim().length > 0) {
          return toPrintableAscii(`account:${accountId.trim().slice(0, 100)}`);
        }
      }
    } catch {
      /* not a JSON JWT payload */
    }
  }
  return "account not reported";
}

/** Extra Copilot origin a github-copilot OAuth credential's `proxy-ep` would derive, if any. */
export function copilotExtraOrigin(
  providerId: string,
  credential: Credential,
  builtinOriginsForProvider: ReadonlySet<string>,
): string | undefined {
  if (providerId !== "github-copilot" || credential.type !== "oauth") return undefined;
  const match = /proxy-ep=([^;]+)/.exec(credential.access);
  const rawHost = match?.[1];
  if (!rawHost) return undefined;
  const host = rawHost
    .trim()
    .replace(/^proxy\./, "api.")
    .toLowerCase();
  if (
    isLoopbackHostname(host) ||
    host.endsWith(".localhost") ||
    host.endsWith(".local") ||
    host.endsWith(".internal")
  ) {
    return undefined;
  }
  let origin: string;
  try {
    origin = validateRouteOrigin(`https://${host}`);
  } catch {
    return undefined;
  }
  if (builtinOriginsForProvider.has(origin)) return undefined;
  return origin;
}

export function buildApprovalDisplay(input: {
  operation: PendingApprovalOperation;
  existingCredential?: Credential;
  builtinOriginsForProvider: ReadonlySet<string>;
}): VaultApprovalDisplay {
  const { operation, existingCredential, builtinOriginsForProvider } = input;
  switch (operation.kind) {
    case "put": {
      const replaces = replacesDescription(existingCredential);
      const rows: VaultApprovalDisplayRow[] = [
        row("Provider", operation.providerId),
        row("Type", operation.credential.type === "api_key" ? "API key" : "OAuth"),
        row("Source", "Mac (unsealed)", true),
      ];
      if (operation.credential.type === "api_key") {
        rows.push(row("Key", apiKeySuffix(operation.credential)));
      } else {
        const account = extractAccountIdentity(operation.credential);
        rows.push(
          account === "account not reported"
            ? row("Account", account)
            : row("Account", `${account} (claimed by Mac, unverified)`, true),
        );
      }
      const extraOrigin = copilotExtraOrigin(
        operation.providerId,
        operation.credential,
        builtinOriginsForProvider,
      );
      if (extraOrigin) {
        rows.push(row("Extra Copilot host", extraOrigin, true));
      }
      rows.push(row("Change", replaces.text, replaces.warn));
      return { title: "Store credential", rows };
    }
    case "sealed_put": {
      const replaces = replacesDescription(existingCredential);
      return {
        title: "Store sealed API key",
        rows: [
          row("Provider", operation.providerId),
          row("Type", "API key (sealed to broker)"),
          row("Change", replaces.text, replaces.warn),
        ],
      };
    }
    case "migration_put": {
      const replaces = replacesDescription(existingCredential);
      const rows: VaultApprovalDisplayRow[] = [
        row("Provider", operation.providerId),
        row("Type", operation.credential.type === "api_key" ? "API key" : "OAuth"),
        row("Source", "auth.json migration"),
      ];
      if (operation.credential.type === "api_key") {
        rows.push(row("Key", apiKeySuffix(operation.credential)));
      } else {
        const account = extractAccountIdentity(operation.credential);
        rows.push(
          account === "account not reported"
            ? row("Account", account)
            : row("Account", `${account} (claimed by Mac, unverified)`, true),
        );
      }
      const extraOrigin = copilotExtraOrigin(
        operation.providerId,
        operation.credential,
        builtinOriginsForProvider,
      );
      if (extraOrigin) {
        rows.push(row("Extra Copilot host", extraOrigin, true));
      }
      rows.push(row("Change", replaces.text, replaces.warn));
      return { title: "Move key from auth.json", rows };
    }
    case "sign_in": {
      const replaces = replacesDescription(existingCredential);
      const rows: VaultApprovalDisplayRow[] = [
        row("Provider", operation.providerId),
        row("Type", operation.credential.type === "oauth" ? "OAuth sign-in" : "API key"),
        row("Account", extractAccountIdentity(operation.credential)),
      ];
      const extraOrigin = copilotExtraOrigin(
        operation.providerId,
        operation.credential,
        builtinOriginsForProvider,
      );
      if (extraOrigin) {
        rows.push(row("Extra Copilot host", extraOrigin, true));
      }
      rows.push(row("Change", replaces.text, replaces.warn));
      return { title: "Save provider sign-in", rows };
    }
    case "delete": {
      const changeText = existingCredential
        ? existingCredential.type === "api_key"
          ? "Deletes stored API key"
          : "Deletes stored OAuth sign-in"
        : "No stored credential";
      return {
        title: "Remove credential",
        rows: [row("Provider", operation.providerId), row("Change", changeText, true)],
      };
    }
    case "route_add": {
      const { route } = operation;
      const isBuiltinHost = builtinOriginsForProvider.has(route.origin.toLowerCase());
      const rows: VaultApprovalDisplayRow[] = [
        row("Provider", route.providerId),
        row("Origin", route.origin),
      ];
      if (!isBuiltinHost) {
        rows.push(row("Host warning", "Not a built-in host for this provider", true));
      }
      rows.push(
        row("Path", route.pathPrefix),
        row("Methods", route.methods.join(", ")),
        row("Credential header", route.credentialHeaders.join(", ")),
        row("Private network", "Disallowed (sudo only)"),
      );
      return { title: "Approve provider route", rows };
    }
  }
}

export function decodeSignatureP1363Base64(value: string): Buffer {
  if (
    typeof value !== "string" ||
    !/^[A-Za-z0-9+/]+={0,2}$/.test(value) ||
    value.length % 4 !== 0
  ) {
    throw new VaultError("bad_request", "Approval signature must be valid base64");
  }
  const raw = Buffer.from(value, "base64");
  if (raw.length !== APPROVAL_SIGNATURE_BYTES || raw.toString("base64") !== value) {
    throw new VaultError(
      "bad_request",
      "Approval signature must be a 64-byte IEEE P1363 ECDSA P-256 signature",
    );
  }
  return raw;
}

/**
 * In-memory pending approval table. Never written to disk: a broker restart clears every pending
 * request and every nonce, so old signatures can never be replayed.
 */
export class PendingApprovalStore {
  private readonly records = new Map<string, PendingApprovalRecord>();

  constructor(private readonly now: () => number = Date.now) {}

  prune(now = this.now()): void {
    for (const [id, record] of this.records) {
      if (now >= record.expiresAt) {
        this.records.delete(id);
      }
    }
  }

  create(input: {
    brokerKeyId: string;
    operation: PendingApprovalOperation;
    existingCredential?: Credential;
    expectedGeneration?: number;
    builtinOriginsForProvider: ReadonlySet<string>;
  }): PendingApprovalRecord {
    const issuedAt = this.now();
    this.prune(issuedAt);
    if (this.records.size >= MAX_PENDING_APPROVALS) {
      throw new VaultError(
        "refused",
        `Too many pending vault approvals (max ${MAX_PENDING_APPROVALS})`,
      );
    }
    const id = randomBytes(16).toString("hex");
    const expiresAt = issuedAt + PENDING_APPROVAL_TTL_MS;
    const display = buildApprovalDisplay({
      operation: input.operation,
      existingCredential: input.existingCredential,
      builtinOriginsForProvider: input.builtinOriginsForProvider,
    });
    const payload: VaultApprovalPayload = {
      v: 1,
      type: "oppi-vault-approval",
      broker: input.brokerKeyId,
      id,
      issuedAt,
      expiresAt,
      action: input.operation.kind,
      display,
      ...(input.operation.kind === "sealed_put"
        ? { sealedDigest: input.operation.sealedDigest }
        : {}),
    };
    const payloadBytes = Buffer.from(JSON.stringify(payload), "utf8");
    const record: PendingApprovalRecord = {
      id,
      brokerKeyId: input.brokerKeyId,
      issuedAt,
      expiresAt,
      ...(input.expectedGeneration !== undefined
        ? { expectedGeneration: input.expectedGeneration }
        : {}),
      ...(input.operation.kind === "migration_put"
        ? { migrationCredentialHash: migrationCredentialDigest(input.operation.credential) }
        : {}),
      operation: input.operation,
      payloadBytes,
      payloadB64: payloadBytes.toString("base64"),
    };
    this.records.set(id, record);
    return record;
  }

  findMatchingMigrationPut(
    providerId: string,
    credential: Credential,
    expectedGeneration: number,
  ): PendingApprovalRecord | undefined {
    this.prune();
    const credentialHash = migrationCredentialDigest(credential);
    for (const record of this.records.values()) {
      if (
        record.operation.kind === "migration_put" &&
        record.operation.providerId === providerId &&
        record.migrationCredentialHash === credentialHash &&
        record.expectedGeneration === expectedGeneration
      ) {
        return record;
      }
    }
    return undefined;
  }

  list(): VaultPendingApprovalSummary[] {
    this.prune();
    return [...this.records.values()].map((record) => ({
      id: record.id,
      payloadB64: record.payloadB64,
    }));
  }

  /** Map waitingKey -> newest unexpired pending route_add approval id. */
  pendingRouteApprovalIdsByWaitingKey(): Map<string, string> {
    this.prune();
    const byWaitingKey = new Map<string, string>();
    for (const record of this.records.values()) {
      if (record.operation.kind === "route_add") {
        byWaitingKey.set(record.operation.waitingKey, record.id);
      }
    }
    return byWaitingKey;
  }

  /**
   * Verify `signature` (ECDSA P-256/SHA-256 IEEE P1363 over the broker's exact stored payload
   * bytes) against an enrolled approver in `approvers.json`, enforce broker clock expiry and
   * per-provider generation, and atomically consume the pending record on success.
   */
  verifyAndConsume(input: {
    paths: VaultPaths;
    brokerKeyId: string;
    id: string;
    approverId: string;
    signatureB64: string;
    currentGeneration: (providerId: string) => number;
  }): { record: PendingApprovalRecord; approverId: string } {
    const state = readVaultApprovers(input.paths);
    if (state.status !== "active") {
      throw new VaultError(
        "forbidden",
        state.status === "untrusted"
          ? `Approvers file is untrusted or corrupt (${state.error}); refusing approval`
          : "No vault approver is enrolled",
      );
    }
    const approver = state.approvers.find((entry) => entry.id === input.approverId);
    if (!approver) {
      throw new VaultError("forbidden", "Unknown vault approver");
    }
    if (approver.brokerKeyId !== input.brokerKeyId) {
      throw new VaultError("forbidden", "Approver is bound to a different broker key");
    }
    const record = this.records.get(input.id);
    if (!record) {
      throw new VaultError("not_found", "Approval request not found or expired, try again");
    }
    const now = this.now();
    if (now >= record.expiresAt) {
      this.records.delete(record.id);
      throw new VaultError("timeout", "Approval request expired, try again");
    }
    if (record.brokerKeyId !== input.brokerKeyId) {
      throw new VaultError("forbidden", "Approval request belongs to a different broker");
    }
    const sigBytes = decodeSignatureP1363Base64(input.signatureB64);
    const publicKey = parseP256PublicKeyX963(
      decodeP256PublicKeyX963Base64(approver.publicKeyX963B64),
    );
    const valid = verify(
      "sha256",
      record.payloadBytes,
      { key: publicKey, dsaEncoding: "ieee-p1363" },
      sigBytes,
    );
    if (!valid) {
      throw new VaultError("forbidden", "Invalid approval signature");
    }
    if (record.expectedGeneration !== undefined && record.operation.kind !== "route_add") {
      const actualGeneration = input.currentGeneration(record.operation.providerId);
      if (actualGeneration !== record.expectedGeneration) {
        this.records.delete(record.id);
        throw new VaultError(
          "refused",
          "Credential changed after this approval request was created; try again",
        );
      }
    }
    // Single-use nonce: delete immediately after verification and before execution.
    this.records.delete(record.id);
    return { record, approverId: approver.id };
  }
}

export function normalizeRouteCredentialHeaders(
  header: string | undefined,
): VaultCredentialHeader[] {
  const allowed: readonly VaultCredentialHeader[] = [
    "authorization",
    "x-api-key",
    "x-goog-api-key",
    "api-key",
    "cf-aig-authorization",
  ];
  const lower = (header ?? "authorization").trim().toLowerCase();
  if ((allowed as readonly string[]).includes(lower)) {
    return [lower as VaultCredentialHeader];
  }
  return ["authorization"];
}
