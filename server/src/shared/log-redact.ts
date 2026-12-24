import { SECRET_PATTERNS } from "./secret-patterns.js";
import { isRecord } from "./json-shape.js";

const DEFAULT_MAX_DEPTH = 6;
const DEFAULT_MAX_STRING_LENGTH = 2_048;
const DEFAULT_MAX_ARRAY_LENGTH = 64;
const DEFAULT_MAX_OBJECT_KEYS = 64;

const MAX_STRING_FLOOR = 64;

export const REDACTED = "[REDACTED]";
const TRUNCATED = "[TRUNCATED]";
const CIRCULAR = "[CIRCULAR]";
const DEPTH_LIMIT = "[DEPTH_LIMIT]";

const SENSITIVE_KEY =
  /(?:^|[_-])(authorization|auth|cookie|token|secret|password|passwd|api[_-]?key|access[_-]?key|private[_-]?key|refresh[_-]?token|client[_-]?secret)(?:$|[_-])/i;

const SENSITIVE_EXACT_NORMALIZED_KEYS = new Set([
  "approvedby",
  "authdevicetokens",
  "device",
  "deviceid",
  "pushregistrations",
]);

const SENSITIVE_NORMALIZED_KEY_TERMS = [
  "authorization",
  "cookie",
  "secret",
  "password",
  "passwd",
  "apikey",
  "accesskey",
  "privatekey",
  "refreshtoken",
  "clientsecret",
  "accesstoken",
  "authtoken",
  "nonce",
  "signature",
] as const;

export function isSensitiveLogKey(key: string): boolean {
  if (SENSITIVE_KEY.test(key)) {
    return true;
  }

  const normalized = key.replace(/[^A-Za-z0-9]+/g, "").toLowerCase();
  if (!normalized) {
    return false;
  }

  if (
    normalized === "auth" ||
    normalized === "token" ||
    SENSITIVE_EXACT_NORMALIZED_KEYS.has(normalized)
  ) {
    return true;
  }

  if (normalized.endsWith("token") && normalized !== "tokens") {
    return true;
  }

  return SENSITIVE_NORMALIZED_KEY_TERMS.some((term) => normalized.includes(term));
}

/**
 * `run`, words and dots, from its first JSON web token on blacked out; parts of an encrypted one may
 * be empty. By hand, not by one expression: that would try each "eyJ" of a long run anew, which takes
 * minutes for some errors.
 */
function redactWebToken(run: string): string {
  if (!run.includes("eyJ")) return run;
  const parts = run.split(".");
  let at = 0;
  for (const [index, part] of parts.entries()) {
    const start = part.search(/\beyJ[\w-]{8}/);
    if (start >= 0 && parts.length - index >= 3 && run.length - at - part.length > 17) {
      return `${run.slice(0, at + start)}${REDACTED}`;
    }
    at += part.length + 1;
  }
  return run;
}

type SecretValuePattern =
  | { pattern: RegExp; replacement: string }
  | { pattern: RegExp; replace: (match: string) => string };

/** Each takes time in proportion to the text, whatever it holds: errors and logs are others' words. */
const SECRET_VALUE_PATTERNS: SecretValuePattern[] = [
  {
    pattern: /Bearer\s+[A-Za-z0-9\-._~+/]+=*/gi,
    replacement: "Bearer [REDACTED]",
  },
  {
    pattern: /\b(?:sk|pt|dt|at)_[A-Za-z0-9_-]{8,}\b/g,
    replacement: REDACTED,
  },
  ...SECRET_PATTERNS.map(({ regex, logLabel }) => ({
    pattern: regex,
    replacement: logLabel ?? REDACTED,
  })),
  {
    pattern: /(?<![\w.-])[\w.-]*[\w-]/g,
    replace: redactWebToken,
  },
  {
    pattern: /([?&](?:token|key|api[_-]?key|access[_-]?token|auth)=)[^&\s]+/gi,
    replacement: `$1${REDACTED}`,
  },
  {
    pattern: /\b(x-api-key["']?\s{0,8}[:=]\s{0,8}["']?)[^\s"',;]+/gi,
    replacement: `$1${REDACTED}`,
  },
  {
    pattern: /\b((?:password|passwd|pwd)=["']?)[^\s"',;&]+/gi,
    replacement: `$1${REDACTED}`,
  },
  {
    // A login in an address: https://user:password@host.
    pattern: /(:\/\/[^\s/:@]{0,256}:)[^\s/@]{1,256}@/g,
    replacement: `$1${REDACTED}@`,
  },
  {
    pattern: /\boppi:\/\/connect\?[^\s"'<>\\]+/gi,
    replacement: "oppi://connect?[REDACTED]",
  },
];

export interface LogRedactOptions {
  maxDepth?: number;
  maxStringLength?: number;
  maxArrayLength?: number;
  maxObjectKeys?: number;
}

interface ResolvedLogRedactOptions {
  maxDepth: number;
  maxStringLength: number;
  maxArrayLength: number;
  maxObjectKeys: number;
}

function resolveOptions(options: LogRedactOptions | undefined): ResolvedLogRedactOptions {
  const maxDepth = Math.max(1, Math.floor(options?.maxDepth ?? DEFAULT_MAX_DEPTH));
  const maxStringLength = Math.max(
    MAX_STRING_FLOOR,
    Math.floor(options?.maxStringLength ?? DEFAULT_MAX_STRING_LENGTH),
  );
  const maxArrayLength = Math.max(
    1,
    Math.floor(options?.maxArrayLength ?? DEFAULT_MAX_ARRAY_LENGTH),
  );
  const maxObjectKeys = Math.max(1, Math.floor(options?.maxObjectKeys ?? DEFAULT_MAX_OBJECT_KEYS));

  return {
    maxDepth,
    maxStringLength,
    maxArrayLength,
    maxObjectKeys,
  };
}

export function redactLogString(
  input: string,
  maxStringLength = DEFAULT_MAX_STRING_LENGTH,
): string {
  let output = input;
  for (const each of SECRET_VALUE_PATTERNS) {
    output =
      "replace" in each
        ? output.replace(each.pattern, each.replace)
        : output.replace(each.pattern, each.replacement);
  }

  if (output.length <= maxStringLength) {
    return output;
  }

  const truncatedChars = output.length - maxStringLength;
  return `${output.slice(0, maxStringLength)}…${TRUNCATED}(${truncatedChars} chars)`;
}

function sanitizeError(error: Error, options: ResolvedLogRedactOptions): Record<string, unknown> {
  const out: Record<string, unknown> = {
    name: redactLogString(error.name, options.maxStringLength),
    message: redactLogString(error.message, options.maxStringLength),
  };

  if (typeof error.stack === "string" && error.stack.length > 0) {
    out.stack = redactLogString(error.stack, options.maxStringLength);
  }

  return out;
}

function sanitizeValue(
  value: unknown,
  key: string | undefined,
  depth: number,
  seen: WeakSet<object>,
  options: ResolvedLogRedactOptions,
): unknown {
  if (key && isSensitiveLogKey(key)) {
    return REDACTED;
  }

  if (value === null) {
    return null;
  }

  if (typeof value === "string") {
    return redactLogString(value, options.maxStringLength);
  }

  if (typeof value === "number") {
    return Number.isFinite(value) ? value : String(value);
  }

  if (typeof value === "boolean") {
    return value;
  }

  if (typeof value === "bigint") {
    return value.toString();
  }

  if (typeof value === "undefined") {
    return undefined;
  }

  if (typeof value === "symbol") {
    return value.toString();
  }

  if (typeof value === "function") {
    return "[FUNCTION]";
  }

  if (value instanceof Error) {
    return sanitizeError(value, options);
  }

  if (value instanceof Date) {
    return Number.isFinite(value.getTime()) ? value.toISOString() : "[INVALID_DATE]";
  }

  if (typeof Buffer !== "undefined" && Buffer.isBuffer(value)) {
    return `<Buffer ${value.length} bytes>`;
  }

  if (depth >= options.maxDepth) {
    return DEPTH_LIMIT;
  }

  if (typeof value === "object" && value !== null) {
    if (seen.has(value)) {
      return CIRCULAR;
    }
    seen.add(value);
  }

  if (Array.isArray(value)) {
    const out: unknown[] = [];
    const size = Math.min(value.length, options.maxArrayLength);

    for (let i = 0; i < size; i++) {
      out.push(sanitizeValue(value[i], undefined, depth + 1, seen, options));
    }

    if (value.length > options.maxArrayLength) {
      out.push(`[+${value.length - options.maxArrayLength} items]`);
    }

    return out;
  }

  if (value instanceof Set) {
    return sanitizeValue(Array.from(value.values()), key, depth + 1, seen, options);
  }

  if (value instanceof Map) {
    return sanitizeValue(Object.fromEntries(value.entries()), key, depth + 1, seen, options);
  }

  if (isRecord(value)) {
    const out: Record<string, unknown> = {};
    const entries = Object.entries(value);
    const size = Math.min(entries.length, options.maxObjectKeys);

    for (let i = 0; i < size; i++) {
      const [entryKey, entryValue] = entries[i];
      const sanitized = sanitizeValue(entryValue, entryKey, depth + 1, seen, options);
      if (sanitized !== undefined) {
        out[entryKey] = sanitized;
      }
    }

    if (entries.length > options.maxObjectKeys) {
      out._truncatedKeys = entries.length - options.maxObjectKeys;
    }

    return out;
  }

  return redactLogString(String(value), options.maxStringLength);
}

export function redactLogValue(value: unknown, options?: LogRedactOptions): unknown {
  const resolved = resolveOptions(options);
  return sanitizeValue(value, undefined, 0, new WeakSet<object>(), resolved);
}
