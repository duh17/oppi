import { randomInt } from "node:crypto";
import type { ApiKeyCredential, Credential, OAuthCredential } from "@earendil-works/pi-ai";

const LOWER = "abcdefghijklmnopqrstuvwxyz";
const UPPER = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";
const DIGITS = "0123456789";

function pick(alphabet: string): string {
  return alphabet[randomInt(alphabet.length)] ?? "a";
}

/** Randomize a value while preserving the character classes and length of every character. */
export function randomizeSameShape(value: string): string {
  let out = "";
  for (const ch of value) {
    if (ch >= "a" && ch <= "z") out += pick(LOWER);
    else if (ch >= "A" && ch <= "Z") out += pick(UPPER);
    else if (ch >= "0" && ch <= "9") out += pick(DIGITS);
    else out += ch;
  }
  if (out === value && value.length > 0) {
    const index = value.search(/[A-Za-z0-9]/);
    if (index >= 0) {
      const ch = value[index] ?? "";
      const replacement =
        ch >= "a" && ch <= "z" ? pick(LOWER) : ch >= "A" && ch <= "Z" ? pick(UPPER) : pick(DIGITS);
      out = out.slice(0, index) + replacement + out.slice(index + 1);
    }
  }
  return out;
}

function base64urlJsonObject(segment: string): boolean {
  try {
    const parsed: unknown = JSON.parse(Buffer.from(segment, "base64url").toString("utf8"));
    return typeof parsed === "object" && parsed !== null && !Array.isArray(parsed);
  } catch {
    return false;
  }
}

function jwtPlaceholder(token: string): string | undefined {
  const parts = token.split(".");
  if (parts.length !== 3 || parts.some((part) => part.length === 0)) return undefined;
  if (!parts.every((part) => /^[A-Za-z0-9_-]+$/.test(part))) return undefined;
  const [header, payload, rawSignature] = parts;
  if (!header || !payload || !rawSignature) return undefined;
  if (!base64urlJsonObject(header) || !base64urlJsonObject(payload)) return undefined;
  let signature = randomizeSameShape(rawSignature);
  if (signature === rawSignature)
    signature = `${signature}${pick(LOWER)}`.slice(0, rawSignature.length);
  return `${header}.${payload}.${signature}`;
}

/** Strictly non-secret structural keys preserved in semicolon-delimited key=value tokens (Copilot). */
const STRUCTURAL_KEY = /^(?:proxy-ep|exp|sku|iat|ver)$/i;

function keyValuePlaceholder(token: string): string | undefined {
  const trailingSemicolon = token.endsWith(";");
  const parts = token.split(";");
  if (parts.length > 1 && parts[parts.length - 1] === "") parts.pop();
  if (parts.length < 2) return undefined;
  if (!parts.every((part) => /^[A-Za-z0-9_-]+=/.test(part))) return undefined;
  const pairs = parts.map((part) => {
    const index = part.indexOf("=");
    return { key: part.slice(0, index), value: part.slice(index + 1) };
  });
  const secretIndexes = pairs.flatMap((pair, index) =>
    STRUCTURAL_KEY.test(pair.key) ? [] : [index],
  );
  // If every key looked structural, fall back to opaque randomization rather than keeping almost all values.
  if (secretIndexes.length === 0) return undefined;
  const secret = new Set(secretIndexes);
  let changed = false;
  const replaced = pairs.map((pair, index) => {
    if (!secret.has(index)) return `${pair.key}=${pair.value}`;
    const randomized = randomizeSameShape(pair.value);
    if (randomized !== pair.value) changed = true;
    return `${pair.key}=${randomized}`;
  });
  if (!changed) return undefined;
  return `${replaced.join(";")}${trailingSemicolon ? ";" : ""}`;
}

const MAX_PREFIX_SEGMENTS = 3;
const MAX_PREFIX_CHARS = 16;
const MIN_RANDOMIZED_CHARS = 16;
const PREFIX_SEGMENT = /^([a-z][a-z0-9]{0,5}[-_])/;

function boundedLeadingPrefix(secret: string): string {
  const segments: string[] = [];
  let cursor = 0;
  for (let count = 0; count < MAX_PREFIX_SEGMENTS; count += 1) {
    const match = PREFIX_SEGMENT.exec(secret.slice(cursor));
    const nextSegment = match?.[1];
    if (!nextSegment) break;
    if (cursor + nextSegment.length > MAX_PREFIX_CHARS) break;
    segments.push(nextSegment);
    cursor += nextSegment.length;
  }
  while (segments.length > 0) {
    const prefix = segments.join("");
    const remaining = secret.length - prefix.length;
    if (remaining >= MIN_RANDOMIZED_CHARS && remaining * 2 >= secret.length) {
      return prefix;
    }
    segments.pop();
  }
  return "";
}

/** Generic public placeholder for a secret: format-preserving, never provider-specific. */
export function createPlaceholder(secret: string): string {
  if (secret.length === 0) return "";
  const jwt = jwtPlaceholder(secret);
  if (jwt !== undefined) return jwt;
  const keyValue = keyValuePlaceholder(secret);
  if (keyValue !== undefined) return keyValue;
  const keep = boundedLeadingPrefix(secret);
  const rest = secret.slice(keep.length);
  const randomized = randomizeSameShape(rest);
  const candidate = `${keep}${randomized}`;
  if (candidate !== secret) return candidate;
  return `${keep}${rest ? randomizeSameShape(rest.split("").reverse().join("")) : ""}`;
}

export function secretFieldValues(credential: Credential): string[] {
  if (credential.type === "api_key") {
    const values: string[] = [];
    if (typeof credential.key === "string") values.push(credential.key);
    if (credential.env && typeof credential.env === "object" && !Array.isArray(credential.env)) {
      for (const value of Object.values(credential.env)) {
        if (typeof value === "string" && value.length > 0) values.push(value);
      }
    }
    return values;
  }
  return [credential.access, credential.refresh].filter(
    (value): value is string => typeof value === "string" && value.length > 0,
  );
}

/** Refuse any credential field that is a shell command (`!cmd`) or template (`$VAR`) instead of a literal. */
export function findNonLiteralField(value: unknown, path = ""): string | undefined {
  if (typeof value === "string") {
    if (value.startsWith("!") || value.includes("$")) return path || "value";
    return undefined;
  }
  if (Array.isArray(value)) {
    for (let index = 0; index < value.length; index += 1) {
      const found = findNonLiteralField(value[index], `${path}[${index}]`);
      if (found) return found;
    }
    return undefined;
  }
  if (typeof value === "object" && value !== null) {
    for (const [key, entry] of Object.entries(value)) {
      const found = findNonLiteralField(entry, path ? `${path}.${key}` : key);
      if (found) return found;
    }
  }
  return undefined;
}

// eslint-disable-next-line no-control-regex
const CONTROL_CHAR = /[\u0000-\u001f\u007f]/;

function findControlCharField(value: unknown, path = ""): string | undefined {
  if (typeof value === "string") {
    if (CONTROL_CHAR.test(value)) return path || "value";
    return undefined;
  }
  if (Array.isArray(value)) {
    for (let index = 0; index < value.length; index += 1) {
      const found = findControlCharField(value[index], `${path}[${index}]`);
      if (found) return found;
    }
    return undefined;
  }
  if (typeof value === "object" && value !== null) {
    for (const [key, entry] of Object.entries(value)) {
      const found = findControlCharField(entry, path ? `${path}.${key}` : key);
      if (found) return found;
    }
  }
  return undefined;
}

/**
 * An API key stored with `env` settings (Cloudflare account and gateway ids, Bedrock's
 * AWS_PROFILE). Placeholders carry no `env`, so the vault leaves these in auth.json.
 */
export function carriesEnvironment(raw: unknown): boolean {
  return (
    typeof raw === "object" &&
    raw !== null &&
    (raw as { type?: unknown }).type === "api_key" &&
    (raw as { env?: unknown }).env !== undefined
  );
}

export function assertLiteralCredential(credential: Credential): void {
  if (!credential || typeof credential !== "object" || Array.isArray(credential)) {
    throw new Error("Credential must be an object");
  }
  if (credential.type === "api_key") {
    if (
      credential.key !== undefined &&
      (typeof credential.key !== "string" || credential.key.length === 0)
    ) {
      throw new Error("api_key credential key must be a non-empty string when present");
    }
    if (credential.env !== undefined) {
      if (
        typeof credential.env !== "object" ||
        credential.env === null ||
        Array.isArray(credential.env)
      ) {
        throw new Error("api_key credential env must be an object");
      }
      for (const [key, entry] of Object.entries(credential.env)) {
        if (typeof entry !== "string")
          throw new Error(`api_key credential env.${key} must be a string`);
      }
    }
  } else if (credential.type === "oauth") {
    if (typeof credential.access !== "string" || credential.access.length === 0) {
      throw new Error("oauth credential access must be a non-empty string");
    }
    if (typeof credential.expires !== "number" || !Number.isFinite(credential.expires)) {
      throw new Error("oauth credential expires must be a finite number");
    }
    if (typeof credential.refresh !== "string") {
      throw new Error("oauth credential refresh must be a string");
    }
    // Non-refreshable OAuth credentials (e.g. OpenRouter PKCE API key exchange) use refresh: ""
    // with expires: Number.MAX_SAFE_INTEGER; expiring OAuth credentials still require a refresh token.
    if (credential.refresh.length === 0 && credential.expires !== Number.MAX_SAFE_INTEGER) {
      throw new Error("oauth credential refresh must be a non-empty string");
    }
  } else {
    throw new Error("Unsupported credential type");
  }
  const controlField = findControlCharField(credential);
  if (controlField) {
    throw new Error(`Credential field ${controlField} contains control characters`);
  }
  const nonLiteral = findNonLiteralField(credential);
  if (nonLiteral) {
    throw new Error(`Credential field ${nonLiteral} is a command or template, not a literal value`);
  }
}

export interface PlaceholderRecord {
  placeholder: string;
  refreshPlaceholder?: string;
}

/** Explicit allowlist of non-secret OAuth structural metadata fields safe to mirror to the server. */
const ALLOWED_OAUTH_METADATA_FIELDS = ["enterpriseUrl", "accountId", "projectId", "email"] as const;

/** The placeholder credential handed to the server: only placeholders and allowlisted non-secret metadata. */
export function placeholderCredential(
  credential: Credential,
  record: PlaceholderRecord,
): Credential {
  if (credential.type === "api_key") {
    const result: ApiKeyCredential = {
      type: "api_key",
      ...(credential.key !== undefined ? { key: record.placeholder } : {}),
    };
    return result;
  }
  const result: OAuthCredential = {
    type: "oauth",
    access: record.placeholder,
    refresh: credential.refresh === "" ? "" : (record.refreshPlaceholder ?? record.placeholder),
    // Clears every caller's minOAuthValidityMs: pi-ai must never refresh locally through the vault.
    expires: Number.MAX_SAFE_INTEGER,
  };
  const source = credential as Record<string, unknown>;
  for (const field of ALLOWED_OAUTH_METADATA_FIELDS) {
    const value = source[field];
    if (typeof value === "string" && value.length > 0) {
      result[field] = value;
    }
  }
  return result;
}

function structuralSignature(secret: string): string {
  if (secret.length === 0) return "empty";
  const parts = secret.split(".");
  const [header, payload] = parts;
  if (
    parts.length === 3 &&
    header &&
    payload &&
    parts.every((part) => part.length > 0 && /^[A-Za-z0-9_-]+$/.test(part)) &&
    base64urlJsonObject(header) &&
    base64urlJsonObject(payload)
  ) {
    return `jwt:${header}.${payload}`;
  }
  const trailing = secret.endsWith(";");
  const kvParts = secret.split(";");
  if (kvParts.length > 1 && kvParts[kvParts.length - 1] === "") kvParts.pop();
  if (kvParts.length >= 2 && kvParts.every((part) => /^[A-Za-z0-9_-]+=/.test(part))) {
    const structural = kvParts
      .map((part) => {
        const index = part.indexOf("=");
        return { key: part.slice(0, index), value: part.slice(index + 1) };
      })
      .filter((pair) => STRUCTURAL_KEY.test(pair.key))
      .map((pair) => `${pair.key.toLowerCase()}=${pair.value}`)
      .join(";");
    if (structural.length > 0) return `kv:${structural}:${trailing ? "1" : "0"}`;
  }
  const prefix = boundedLeadingPrefix(secret);
  return `opaque:${prefix}`;
}

export function makePlaceholderRecord(
  credential: Credential,
  existing?: PlaceholderRecord,
  previousCredential?: Credential,
): PlaceholderRecord {
  const primarySecret = secretFieldValues(credential)[0] ?? "";
  const canReusePrimary =
    existing !== undefined &&
    previousCredential !== undefined &&
    previousCredential.type === credential.type &&
    structuralSignature(primarySecret) === structuralSignature(existing.placeholder);
  const primary = canReusePrimary ? existing.placeholder : createPlaceholder(primarySecret);
  const hasRefresh = credential.type === "oauth" && credential.refresh.length > 0;
  const canReuseRefresh =
    canReusePrimary &&
    hasRefresh &&
    existing?.refreshPlaceholder !== undefined &&
    structuralSignature(credential.refresh) === structuralSignature(existing.refreshPlaceholder);
  const refreshPlaceholder = hasRefresh
    ? canReuseRefresh
      ? existing.refreshPlaceholder
      : createPlaceholder(credential.refresh)
    : undefined;
  return { placeholder: primary, ...(refreshPlaceholder ? { refreshPlaceholder } : {}) };
}
