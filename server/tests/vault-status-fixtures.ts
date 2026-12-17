import resolvePath from "node:path";

import type { VaultStatus } from "../src/types/vault.js";
import { approvalCommandFor } from "../src/vault/routes.js";
import { PROTOCOL_DIR } from "./protocol-fixtures.js";

/**
 * `protocol/vault-status.json`: the `GET /vault/status` bodies. Only this serializer defines the
 * bytes; `vault-status-fixtures.test.ts` compares them with the committed file, and
 * `npm run protocol:fixtures:update` writes it. Apple `VaultStatusTests` decodes every body.
 */
export const VAULT_STATUS_SNAPSHOT_FILE = resolvePath.join(PROTOCOL_DIR, "vault-status.json");

const VAULT_STATUS_FIXTURE_DESCRIPTION =
  "Credential vault status: GET /vault/status in standard mode (auth.json, every provider not_protected), in vault mode (every coverage state, a stored provider marked not_protected because a plain-text copy is still in auth.json, every route channel, a refused request waiting for approval with the quoted /usr/bin/sudo command that approves it, recent credential changes with the running total since the broker started, and the re-key prompt after a migration), and with the marker present but the broker unreachable (fail closed). Never holds a secret. Built by server/tests/vault-status-fixtures.ts; server/tests/vault-status-fixtures.test.ts fails when the committed bytes differ, and Apple VaultStatusTests decodes these bodies.";

const waiting = {
  providerId: "mistral",
  origin: "https://mistral-gateway.example.com",
  method: "POST",
  path: "/v1/chat/completions",
  credentialHeader: "authorization",
};

function vaultStatus(): VaultStatus {
  return {
    mode: "vault",
    available: true,
    rekeyRecommended: true,
    migratedProviders: ["anthropic", "openai-codex"],
    providers: [
      {
        providerId: "amazon-bedrock",
        state: "not_protected",
        detail: "API key with environment settings stays in auth.json",
      },
      {
        providerId: "anthropic",
        state: "protected",
        detail: "Credential stored in the vault broker; the server holds only a placeholder",
      },
      {
        providerId: "mistral",
        state: "waiting_for_approval",
        detail: "Approve the request under Waiting for Approval",
      },
      {
        providerId: "openai-codex",
        state: "not_protected",
        detail: "Stored in the vault, but a copy in auth.json is readable by agents",
      },
      {
        providerId: "xai",
        state: "managed_elsewhere",
        detail: "Command or template key stays in auth.json",
      },
    ],
    routes: [
      {
        providerId: "anthropic",
        origin: "https://api.anthropic.com",
        pathPrefix: "/v1/messages",
        methods: ["POST"],
        reason: "Anthropic anthropic-messages request",
        channel: "built-in",
      },
      {
        providerId: "anthropic",
        origin: "https://mcp.example.com",
        pathPrefix: "/mcp",
        methods: ["GET", "POST"],
        reason: "MCP server docs",
        channel: "admin-cli",
        approvedAt: 1794384000000,
      },
      {
        providerId: "github-copilot",
        origin: "https://api.business.githubcopilot.com",
        pathPrefix: "/chat/completions",
        methods: ["POST"],
        reason: "GitHub Copilot endpoint derived from the token's proxy-ep",
        channel: "copilot-token",
      },
    ],
    waitingRoutes: [
      {
        providerId: waiting.providerId,
        origin: waiting.origin,
        method: waiting.method,
        path: waiting.path,
        approvalCommand: approvalCommandFor(waiting),
      },
    ],
    recentChanges: [
      { type: "delete", providerId: "openai", at: 1794384360000 },
      { type: "put", providerId: "anthropic", at: 1794384300000 },
    ],
    changeCount: 2,
  };
}

export function serializeVaultStatusFixture(): string {
  const standard: VaultStatus = {
    mode: "standard",
    available: true,
    providers: [
      {
        providerId: "anthropic",
        state: "not_protected",
        detail: "Standard mode: credentials in auth.json or the environment",
      },
    ],
    routes: [],
    waitingRoutes: [],
  };
  const unavailable: VaultStatus = {
    mode: "vault",
    available: false,
    error: "Credential vault unavailable",
    providers: [],
    routes: [],
    waitingRoutes: [],
  };
  return `${JSON.stringify(
    {
      _meta: { description: VAULT_STATUS_FIXTURE_DESCRIPTION, source: "server/src/types/vault.ts" },
      standard,
      vault: vaultStatus(),
      unavailable,
    },
    null,
    2,
  )}\n`;
}
