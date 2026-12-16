import { execFile } from "node:child_process";
import { asRecord } from "../../json-shape.js";
import { safeErrorMessage } from "../../log-utils.js";
import type {
  FetchProviderQuotasOptions,
  ProviderQuota,
  ProviderQuotaAdapter,
  ProviderQuotaWindow,
} from "../types.js";
import {
  clampPercent,
  emptyProviderQuota,
  finalizeProviderQuota,
  makeProviderQuotaWindow,
  parseIsoToUnixSeconds,
  parseMaybeJson,
  readNumber,
  readString,
  resolveQuotaFetchDeps,
  UPSTREAM_TIMEOUT_MS,
} from "../shared.js";

const ANTIGRAVITY_PROVIDER_ID = "antigravity";
const FIVE_HOUR_SECONDS = 5 * 60 * 60;
const WEEKLY_SECONDS = 7 * 24 * 60 * 60;
const AGY_MAX_OUTPUT_BYTES = 1024 * 1024;

interface AgyWindowSpec {
  /** Value of the bucket's `window` field. */
  bucketWindow: string;
  shortLabel: string;
  title: string;
  limitWindowSeconds: number;
  includeWeekdayInReset: boolean;
}

const WINDOW_SPECS: readonly AgyWindowSpec[] = [
  {
    bucketWindow: "5h",
    shortLabel: "5h",
    title: "5-hour limit",
    limitWindowSeconds: FIVE_HOUR_SECONDS,
    includeWeekdayInReset: false,
  },
  {
    bucketWindow: "weekly",
    shortLabel: "7d",
    title: "weekly limit",
    limitWindowSeconds: WEEKLY_SECONDS,
    includeWeekdayInReset: true,
  },
];

/**
 * Antigravity CLI executable. Defaults to `agy` on PATH; OPPI_AGY_BIN selects
 * another binary (tests point it at a missing path so no run can reach a real account).
 */
function agyBinary(): string {
  return process.env.OPPI_AGY_BIN?.trim() || "agy";
}

function runExecutable(file: string, args: readonly string[]): Promise<string> {
  return new Promise((resolve, reject) => {
    execFile(
      file,
      [...args],
      {
        encoding: "utf8",
        timeout: UPSTREAM_TIMEOUT_MS,
        maxBuffer: AGY_MAX_OUTPUT_BYTES,
        windowsHide: true,
      },
      (error, stdout) => {
        if (error) reject(error);
        else resolve(stdout);
      },
    );
  });
}

function isMissingBinaryError(error: unknown): boolean {
  return (
    typeof error === "object" &&
    error !== null &&
    (error as NodeJS.ErrnoException).code === "ENOENT"
  );
}

/** "Gemini Models" → "Gemini", "Claude and GPT models" → "Claude and GPT". */
function groupLabel(name: string): string {
  return name.replace(/\s+models?$/i, "").trim() || name;
}

function normalizeAgyWindows(payload: unknown): ProviderQuotaWindow[] | null {
  const record = asRecord(payload);
  if (!record) return null;
  const status = readString(record.status);
  if (status && status.toUpperCase() !== "SUCCESS") {
    return null;
  }

  const command = asRecord(record.command);
  const data = asRecord(command?.data);
  if (!Array.isArray(data?.groups)) return null;

  const windows: ProviderQuotaWindow[] = [];
  for (const groupLike of data.groups) {
    const group = asRecord(groupLike);
    if (!group) continue;
    const groupName = readString(group.name);
    if (!groupName) continue;
    const label = groupLabel(groupName);
    if (!Array.isArray(group.buckets)) continue;

    for (const bucketLike of group.buckets) {
      const bucket = asRecord(bucketLike);
      if (!bucket) continue;
      const bucketId = readString(bucket.id);
      if (!bucketId || bucket.disabled === true) continue;
      const bucketWindow = readString(bucket.window);
      const spec = WINDOW_SPECS.find((candidate) => candidate.bucketWindow === bucketWindow);
      if (!spec) continue;

      const remainingFraction = readNumber(bucket.remaining_fraction);
      if (remainingFraction === null) continue;
      const remainingPercent = clampPercent(remainingFraction * 100);
      const resetAt = parseIsoToUnixSeconds(readString(bucket.reset_time));

      windows.push(
        makeProviderQuotaWindow({
          key: bucketId,
          shortLabel: `${label} ${spec.shortLabel}`,
          title: `${label}: ${spec.title}`,
          usedPercent: 100 - remainingPercent,
          limitWindowSeconds: spec.limitWindowSeconds,
          resetAt: resetAt !== null && resetAt > 0 ? resetAt : null,
          includeWeekdayInReset: spec.includeWeekdayInReset,
        }),
      );
    }
  }
  return windows;
}

export async function fetchAntigravityProviderQuota(
  options: FetchProviderQuotasOptions,
): Promise<ProviderQuota> {
  const { fetchedAt } = resolveQuotaFetchDeps(options);
  const displayName = "Antigravity";
  const runExec = options.execFileImpl ?? runExecutable;

  let stdout: string;
  try {
    stdout = await runExec(agyBinary(), ["usage", "--json"]);
  } catch (error) {
    if (isMissingBinaryError(error)) {
      return finalizeProviderQuota(
        emptyProviderQuota(ANTIGRAVITY_PROVIDER_ID, displayName, fetchedAt, false),
      );
    }
    return finalizeProviderQuota(
      emptyProviderQuota(
        ANTIGRAVITY_PROVIDER_ID,
        displayName,
        fetchedAt,
        true,
        `Antigravity quota fetch failed: ${safeErrorMessage(error)}`,
      ),
    );
  }

  const windows = normalizeAgyWindows(parseMaybeJson(stdout));
  if (!windows) {
    return finalizeProviderQuota(
      emptyProviderQuota(
        ANTIGRAVITY_PROVIDER_ID,
        displayName,
        fetchedAt,
        true,
        "Antigravity quota fetch failed: invalid response payload.",
      ),
    );
  }

  return finalizeProviderQuota({
    providerId: ANTIGRAVITY_PROVIDER_ID,
    displayName,
    authenticated: true,
    planType: null,
    windows,
    credits: null,
    prepaidBalanceCents: null,
    fetchedAt,
  });
}

export const antigravityProviderQuotaAdapter: ProviderQuotaAdapter = {
  providerId: ANTIGRAVITY_PROVIDER_ID,
  displayName: "Antigravity",
  fetch: fetchAntigravityProviderQuota,
};
