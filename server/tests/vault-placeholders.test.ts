import { describe, expect, it } from "vitest";
import type { ApiKeyCredential, Credential, OAuthCredential } from "@earendil-works/pi-ai";
import {
  assertLiteralCredential,
  createPlaceholder,
  findNonLiteralField,
  makePlaceholderRecord,
  placeholderCredential,
  secretFieldValues,
} from "../src/vault/placeholders.js";
import { defaultOAuthRefresh } from "../src/vault/refresh.js";

function b64url(value: unknown): string {
  return Buffer.from(JSON.stringify(value), "utf8").toString("base64url");
}

describe("vault placeholders", () => {
  it("keeps a JWT header and payload and randomizes the signature", () => {
    const header = b64url({ alg: "RS256", typ: "JWT" });
    const payload = b64url({ sub: "account-123", exp: 1_900_000_000 });
    const signature = "AbCdEf0123456789_-AbCdEf0123456789_-AbCd";
    const token = `${header}.${payload}.${signature}`;
    const placeholder = createPlaceholder(token);
    const [h, p, s] = placeholder.split(".");
    expect(h).toBe(header);
    expect(p).toBe(payload);
    expect(s).not.toBe(signature);
    expect(s).toHaveLength(signature.length);
    expect(s).toMatch(/^[A-Za-z0-9_-]+$/);
    expect(placeholder).not.toBe(token);
  });

  it("keeps only strictly structural Copilot key=value fields and randomizes tid, api, and secret fields", () => {
    const token =
      "tid=acct123secret;exp=1900000000;proxy-ep=proxy.enterprise.example.com;sku=free;st=SuperSecretTokenValue12345;cf=AbCdEf0123456789";
    const placeholder = createPlaceholder(token);
    expect(placeholder).toContain("exp=1900000000");
    expect(placeholder).toContain("proxy-ep=proxy.enterprise.example.com");
    expect(placeholder).toContain("sku=free");
    expect(placeholder).not.toContain("acct123secret");
    expect(placeholder).not.toContain("SuperSecretTokenValue12345");
    expect(placeholder).not.toContain("AbCdEf0123456789");
    expect(placeholder).not.toBe(token);
    expect(placeholder.split(";")).toHaveLength(token.split(";").length);

    // Regression: api=<secret>;org=acme must never leak api=<secret> verbatim
    const apiPair = "api=REALAPISECRET987654;org=acme";
    const apiPlaceholder = createPlaceholder(apiPair);
    expect(apiPlaceholder).not.toContain("REALAPISECRET987654");
  });

  it("handles a trailing semicolon in a key=value token", () => {
    const token = "tid=acct;proxy-ep=proxy.individual.githubcopilot.com;secret=abcdef123456;";
    const placeholder = createPlaceholder(token);
    expect(placeholder).toContain("proxy-ep=proxy.individual.githubcopilot.com");
    expect(placeholder).not.toContain("abcdef123456");
    expect(placeholder.endsWith(";")).toBe(true);
  });

  it("keeps a bounded leading prefix and caps prefix preservation on UUIDs and multi-segment keys", () => {
    const token = "sk-ant-oat01-AbCdEf1234567890";
    const placeholder = createPlaceholder(token);
    expect(placeholder.startsWith("sk-ant-oat01-")).toBe(true);
    expect(placeholder).toHaveLength(token.length);
    expect(placeholder).not.toBe(token);
    expect(placeholder).not.toContain("AbCdEf1234567890");

    // UUID must not leak 24/36 chars
    const uuid = "550e8400-e29b-41d4-a716-446655440000";
    const uuidPlaceholder = createPlaceholder(uuid);
    expect(uuidPlaceholder).toHaveLength(uuid.length);
    expect(uuidPlaceholder).not.toContain("550e8400-e29b-41d4-a716-");
    expect(uuidPlaceholder.slice(0, 8)).not.toBe("550e8400");

    // Multi-segment lowercase-hex key must cap prefix to sk-proj- and randomize the rest
    const multiSeg = "sk-proj-a1b2c3d4_e5f6g7h8-i9j0k1l2_Z9";
    const multiPlaceholder = createPlaceholder(multiSeg);
    expect(multiPlaceholder).toHaveLength(multiSeg.length);
    expect(multiPlaceholder.startsWith("sk-proj-")).toBe(true);
    expect(multiPlaceholder).not.toContain("a1b2c3d4");
    expect(multiPlaceholder).not.toContain("e5f6g7h8");
    expect(multiPlaceholder).not.toContain("i9j0k1l2");
  });

  it("randomizes an opaque secret without a qualifying prefix", () => {
    const secret = "AbC123dEf456";
    const placeholder = createPlaceholder(secret);
    expect(placeholder).toHaveLength(secret.length);
    expect(placeholder).not.toBe(secret);
    expect(createPlaceholder("")).toBe("");
  });

  it("is generic and does not branch on a provider name", () => {
    const token = "sk-abc-0123456789abcdef";
    const first = createPlaceholder(token);
    const second = createPlaceholder(token);
    expect(first.startsWith("sk-abc-")).toBe(true);
    expect(second.startsWith("sk-abc-")).toBe(true);
  });

  it("builds a placeholder credential with allowlisted metadata only and never echoes env or unknown fields", () => {
    const oauthCredential: OAuthCredential = {
      type: "oauth",
      access: "sk-ant-oat01-REALACCESS0123456789",
      refresh: "refresh-REALSECRET0123456789",
      expires: 1234,
      enterpriseUrl: "https://example.com",
      accountId: "acct-42",
      secretExtra: "SHOULD_NEVER_LEAK_OAUTH",
    };
    const oauthRecord = makePlaceholderRecord(oauthCredential);
    const oauthPlaceholder = placeholderCredential(oauthCredential, oauthRecord) as OAuthCredential;
    expect(oauthPlaceholder.access).toBe(oauthRecord.placeholder);
    expect(oauthPlaceholder.refresh).toBe(oauthRecord.refreshPlaceholder);
    expect(oauthPlaceholder.expires).toBe(Number.MAX_SAFE_INTEGER);
    expect(oauthPlaceholder.enterpriseUrl).toBe("https://example.com");
    expect(oauthPlaceholder.accountId).toBe("acct-42");
    expect(JSON.stringify(oauthPlaceholder)).not.toContain("REALACCESS");
    expect(JSON.stringify(oauthPlaceholder)).not.toContain("REALSECRET");
    expect(JSON.stringify(oauthPlaceholder)).not.toContain("SHOULD_NEVER_LEAK_OAUTH");

    const apiKeyCredential = {
      type: "api_key",
      key: "sk-ant-api-REALKEY0123456789",
      env: { AWS_SECRET_ACCESS_KEY: "REAL_AWS_SECRET_XYZ", ACCOUNT_ID: "acct-1" },
      extraSecret: "SHOULD_NEVER_LEAK_APIKEY",
    } as ApiKeyCredential & { extraSecret: string };
    const apiRecord = makePlaceholderRecord(apiKeyCredential);
    const apiPlaceholder = placeholderCredential(apiKeyCredential, apiRecord) as ApiKeyCredential;
    expect(apiPlaceholder).toEqual({ type: "api_key", key: apiRecord.placeholder });
    expect(JSON.stringify(apiPlaceholder)).not.toContain("REALKEY");
    expect(JSON.stringify(apiPlaceholder)).not.toContain("REAL_AWS_SECRET_XYZ");
    expect(JSON.stringify(apiPlaceholder)).not.toContain("SHOULD_NEVER_LEAK_APIKEY");
    expect(secretFieldValues(apiKeyCredential)).toContain("REAL_AWS_SECRET_XYZ");
  });

  it("refuses command, template, and CRLF/control-character values as credentials", () => {
    const command: Credential = { type: "api_key", key: "!security find-generic-password" };
    const template: Credential = { type: "api_key", key: "$ANTHROPIC_API_KEY" };
    expect(findNonLiteralField(command)).toBe("key");
    expect(findNonLiteralField(template)).toBe("key");
    expect(() => assertLiteralCredential(command)).toThrow(/not a literal value/);
    expect(() => assertLiteralCredential(template)).toThrow(/not a literal value/);
    expect(() =>
      assertLiteralCredential({
        type: "api_key",
        key: "sk-ant-api03-GOOD\r\nX-Injected: evil",
      }),
    ).toThrow(/control characters/);
    expect(() =>
      assertLiteralCredential({
        type: "oauth",
        access: "literal-access\x00null",
        refresh: "literal-refresh",
        expires: Date.now() + 60_000,
      }),
    ).toThrow(/control characters/);
    expect(() =>
      assertLiteralCredential({
        type: "oauth",
        access: "literal-access",
        refresh: "$REFRESH_TOKEN",
        expires: Date.now() + 60_000,
      }),
    ).toThrow(/not a literal value/);
    expect(() =>
      assertLiteralCredential({ type: "api_key", key: "sk-ant-literal-key" }),
    ).not.toThrow();
    expect(() => assertLiteralCredential({ type: "api_key", key: "" })).toThrow();
    expect(() =>
      assertLiteralCredential({
        type: "oauth",
        access: "literal",
        refresh: "literal-refresh",
        expires: Number.NaN,
      }),
    ).toThrow();
  });

  it("returns a fixed sign_in_again message from defaultOAuthRefresh without forwarding upstream bodies", async () => {
    const credential: OAuthCredential = {
      type: "oauth",
      access: "sk-ant-oat01-ACCESS0123456789",
      refresh: "sk-ant-ort01-REFRESH0123456789",
      expires: Date.now() - 1_000,
    };
    await expect(
      defaultOAuthRefresh("anthropic", credential, {
        refreshFn: async () => {
          throw new Error(
            'HTTP 400 body={"error":"invalid_grant","secret_hint":"LEAKED_UPSTREAM"}',
          );
        },
      }),
    ).rejects.toMatchObject({
      code: "sign_in_again",
      message: "Sign in again: OAuth refresh failed",
    });
  });
});
