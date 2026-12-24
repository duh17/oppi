// What OpenRouter says of a key: its limit, what it spent, and the account's balance.

import { asRecord } from "../json-shape.js";
import {
  makeProviderQuotaWindow,
  parseIsoToUnixSeconds,
  type ProviderQuotaWindow,
  readNumber,
  readString,
} from "./reading.js";

export const OPENROUTER_KEY_URL = "https://openrouter.ai/api/v1/key";
export const OPENROUTER_CREDITS_URL = "https://openrouter.ai/api/v1/credits";
const DAY_SECONDS = 24 * 60 * 60;
const WEEK_SECONDS = 7 * DAY_SECONDS;

type ResetInterval = "daily" | "weekly" | "monthly";

function normalizeResetInterval(value: unknown): ResetInterval | null {
  const raw = readString(value)?.trim().toLowerCase();
  return raw === "daily" || raw === "weekly" || raw === "monthly" ? raw : null;
}

/**
 * Next UTC reset instant as Unix seconds: 00:00 UTC for daily, Monday 00:00 UTC
 * for weekly, and the first of the next month 00:00 UTC for monthly.
 */
function utcResetBoundarySeconds(
  interval: ResetInterval | null,
  fetchedAtMs: number,
): number | null {
  if (interval === null || !Number.isFinite(fetchedAtMs)) return null;
  const date = new Date(fetchedAtMs);
  if (Number.isNaN(date.getTime())) return null;
  const year = date.getUTCFullYear();
  const month = date.getUTCMonth();
  const day = date.getUTCDate();
  switch (interval) {
    case "daily":
      return Math.floor(Date.UTC(year, month, day + 1) / 1000);
    case "weekly": {
      const daysSinceMonday = (date.getUTCDay() + 6) % 7;
      return Math.floor(Date.UTC(year, month, day - daysSinceMonday + 7) / 1000);
    }
    case "monthly":
      return Math.floor(Date.UTC(year, month + 1, 1) / 1000);
  }
}

function resetWindowSeconds(interval: ResetInterval | null, fetchedAtMs: number): number | null {
  if (interval === "daily") return DAY_SECONDS;
  if (interval === "weekly") return WEEK_SECONDS;
  if (interval === "monthly") {
    const resetAt = utcResetBoundarySeconds("monthly", fetchedAtMs);
    if (resetAt === null) return null;
    const date = new Date(fetchedAtMs);
    const monthStart = Math.floor(Date.UTC(date.getUTCFullYear(), date.getUTCMonth(), 1) / 1000);
    return resetAt - monthStart;
  }
  return null;
}

function intervalWindowMeta(interval: ResetInterval | null): {
  key: string;
  shortLabel: string;
  title: string;
  includeWeekdayInReset: boolean;
} {
  switch (interval) {
    case "daily":
      return { key: "daily", shortLabel: "1d", title: "Daily", includeWeekdayInReset: false };
    case "weekly":
      return { key: "weekly", shortLabel: "7d", title: "Weekly", includeWeekdayInReset: true };
    case "monthly":
      return { key: "monthly", shortLabel: "30d", title: "Monthly", includeWeekdayInReset: false };
    default:
      return {
        key: "limit",
        shortLabel: "limit",
        title: "Spend limit",
        includeWeekdayInReset: false,
      };
  }
}

function normalizeOpenRouterWindows(
  data: Record<string, unknown>,
  fetchedAtMs: number,
): ProviderQuotaWindow[] {
  const budget = asRecord(data.effective_budget);
  const budgetLimit = readNumber(budget?.limit_usd);
  const budgetRemaining = readNumber(budget?.remaining_usd);
  const budgetSpend = readNumber(budget?.spend_usd);
  if (
    budget &&
    budgetLimit !== null &&
    budgetLimit >= 0 &&
    (budgetRemaining !== null || budgetSpend !== null)
  ) {
    const usedAmount =
      budgetRemaining !== null ? budgetLimit - budgetRemaining : (budgetSpend as number);
    const usedPercent = budgetLimit === 0 ? 100 : (usedAmount / budgetLimit) * 100;
    const interval = normalizeResetInterval(budget.reset_interval);
    return [
      makeProviderQuotaWindow({
        ...intervalWindowMeta(interval),
        usedPercent,
        limitWindowSeconds: resetWindowSeconds(interval, fetchedAtMs),
        resetAt:
          parseIsoToUnixSeconds(readString(budget.resets_at)) ??
          utcResetBoundarySeconds(interval, fetchedAtMs),
      }),
    ];
  }

  const limit = readNumber(data.limit);
  const remaining = readNumber(data.limit_remaining);
  if (limit !== null && limit >= 0 && remaining !== null) {
    const usedPercent = limit === 0 ? 100 : ((limit - remaining) / limit) * 100;
    const interval = normalizeResetInterval(data.limit_reset);
    return [
      makeProviderQuotaWindow({
        ...intervalWindowMeta(interval),
        usedPercent,
        limitWindowSeconds: resetWindowSeconds(interval, fetchedAtMs),
        resetAt: utcResetBoundarySeconds(interval, fetchedAtMs),
      }),
    ];
  }

  return [];
}

function buildSpendNote(data: Record<string, unknown>): string | null {
  const parts: string[] = [];
  const daily = readNumber(data.usage_daily);
  const weekly = readNumber(data.usage_weekly);
  const monthly = readNumber(data.usage_monthly);
  if (daily !== null) parts.push(`$${daily.toFixed(2)} today`);
  if (weekly !== null) parts.push(`$${weekly.toFixed(2)} this week`);
  if (monthly !== null) parts.push(`$${monthly.toFixed(2)} this month`);
  return parts.length > 0 ? `Spend: ${parts.join(" · ")}` : null;
}

/** The key's limit and spending in `payload`, read at `fetchedAtMs`; null: it is no answer. */
export function parseOpenRouterKey(
  payload: unknown,
  fetchedAtMs: number,
): { planType: string | null; windows: ProviderQuotaWindow[]; note: string | null } | null {
  const data = asRecord(asRecord(payload)?.data);
  if (!data) return null;
  return {
    planType: data.is_free_tier === true ? "Free" : null,
    windows: normalizeOpenRouterWindows(data, fetchedAtMs),
    note: buildSpendNote(data),
  };
}

/** The account's balance in `payload`, in cents; null: it isn't said. */
export function parseOpenRouterBalanceCents(payload: unknown): number | null {
  const data = asRecord(asRecord(payload)?.data);
  const totalCredits = readNumber(data?.total_credits);
  const totalUsage = readNumber(data?.total_usage);
  if (totalCredits === null || totalUsage === null) return null;
  return Math.round((totalCredits - totalUsage) * 100);
}
