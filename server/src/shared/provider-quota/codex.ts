// What ChatGPT's plan usage says of a Codex sign-in.

import { asRecord } from "../json-shape.js";
import {
  makeProviderQuotaWindow,
  type ProviderQuotaCredits,
  type ProviderQuotaWindow,
  readNumber,
  readString,
} from "./reading.js";

export const CODEX_USAGE_URL = "https://chatgpt.com/backend-api/wham/usage";
/** Names the account of the sign-in, for one with several workspaces. */
export const CODEX_ACCOUNT_HEADER = "ChatGPT-Account-Id";
const FIVE_HOUR_SECONDS = 5 * 60 * 60;
const WEEKLY_SECONDS = 7 * 24 * 60 * 60;

function normalizeCodexWindow(windowLike: unknown): {
  usedPercent: number;
  limitWindowSeconds: number;
  resetAt: number;
} | null {
  const window = asRecord(windowLike);
  if (!window) return null;

  const usedPercent = readNumber(window.used_percent);
  const limitWindowSeconds = readNumber(window.limit_window_seconds);
  const resetAt = readNumber(window.reset_at);
  if (usedPercent === null || limitWindowSeconds === null || resetAt === null) {
    return null;
  }

  return { usedPercent, limitWindowSeconds, resetAt };
}

function pickCodexWindowByDuration(
  windows: Array<{ usedPercent: number; limitWindowSeconds: number; resetAt: number }>,
  seconds: number,
): { usedPercent: number; limitWindowSeconds: number; resetAt: number } | null {
  return windows.find((window) => window.limitWindowSeconds === seconds) ?? null;
}

function normalizeCodexRateLimitWindows(rateLimitLike: unknown): ProviderQuotaWindow[] {
  const rateLimit = asRecord(rateLimitLike);
  if (!rateLimit) return [];

  const rawWindows = [
    normalizeCodexWindow(rateLimit.primary_window),
    normalizeCodexWindow(rateLimit.secondary_window),
  ].filter(
    (window): window is { usedPercent: number; limitWindowSeconds: number; resetAt: number } =>
      window !== null,
  );

  const windows: ProviderQuotaWindow[] = [];
  const fiveHour = pickCodexWindowByDuration(rawWindows, FIVE_HOUR_SECONDS);
  if (fiveHour) {
    windows.push(
      makeProviderQuotaWindow({
        key: "five_hour",
        shortLabel: "5h",
        title: "5-hour",
        usedPercent: fiveHour.usedPercent,
        limitWindowSeconds: fiveHour.limitWindowSeconds,
        resetAt: fiveHour.resetAt,
        includeWeekdayInReset: false,
      }),
    );
  }

  const weekly = pickCodexWindowByDuration(rawWindows, WEEKLY_SECONDS);
  if (weekly) {
    windows.push(
      makeProviderQuotaWindow({
        key: "weekly",
        shortLabel: "7d",
        title: "Weekly",
        usedPercent: weekly.usedPercent,
        limitWindowSeconds: weekly.limitWindowSeconds,
        resetAt: weekly.resetAt,
        includeWeekdayInReset: true,
      }),
    );
  }

  return windows;
}

function normalizeCodexCredits(creditsLike: unknown): ProviderQuotaCredits | null {
  const credits = asRecord(creditsLike);
  if (!credits) return null;

  return {
    hasCredits: credits.has_credits === true,
    unlimited: credits.unlimited === true,
    balance: readString(credits.balance) ?? (credits.balance === "0" ? "0" : null),
  };
}

/** The plan's usage in `payload`; null: it is no answer. */
export function parseCodexUsage(payload: unknown): {
  planType: string | null;
  windows: ProviderQuotaWindow[];
  credits: ProviderQuotaCredits | null;
} | null {
  const record = asRecord(payload);
  if (!record) return null;
  return {
    planType: readString(record.plan_type),
    windows: normalizeCodexRateLimitWindows(record.rate_limit),
    credits: normalizeCodexCredits(record.credits),
  };
}
