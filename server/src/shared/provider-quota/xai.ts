// What xAI's billing says of a Grok plan.

import { asRecord } from "../json-shape.js";
import {
  clampPercent,
  makeProviderQuotaWindow,
  parseIsoToUnixSeconds,
  type ProviderQuotaWindow,
  readNumber,
  readString,
} from "./reading.js";

// xAI flips ?format=credits between a creditUsagePercent shape and a metadata-only
// shape (both observed on 2026-07-31). Fetch credits + plain /v1/billing and prefer
// the credits percent window, falling back to plain monthly used/limit.
export const XAI_BILLING_CREDITS_URL = "https://cli-chat-proxy.grok.com/v1/billing?format=credits";
export const XAI_BILLING_PLAIN_URL = "https://cli-chat-proxy.grok.com/v1/billing";
export const XAI_SETTINGS_URL = "https://cli-chat-proxy.grok.com/v1/settings";
/** How the server knows which kind of token it gets. */
export const XAI_HEADERS = { "X-XAI-Token-Auth": "xai-grok-cli" };
const FIVE_HOUR_SECONDS = 5 * 60 * 60;
const WEEKLY_SECONDS = 7 * 24 * 60 * 60;

function readCentValue(value: unknown): number | null {
  const direct = readNumber(value);
  if (direct !== null) return Math.trunc(direct);
  const record = asRecord(value);
  if (!record) return null;
  const nested = readNumber(record.val);
  return nested === null ? null : Math.trunc(nested);
}

function periodWindowSeconds(startIso: string | null, endIso: string | null): number | null {
  const start = parseIsoToUnixSeconds(startIso);
  const end = parseIsoToUnixSeconds(endIso);
  if (start === null || end === null || end <= start) return null;
  return end - start;
}

function shortLabelForSeconds(seconds: number | null, fallback: string): string {
  if (seconds === null) return fallback;
  if (Math.abs(seconds - FIVE_HOUR_SECONDS) <= 60) return "5h";
  if (Math.abs(seconds - WEEKLY_SECONDS) <= 3600) return "7d";
  if (seconds >= 25 * 24 * 60 * 60 && seconds <= 32 * 24 * 60 * 60) return "30d";
  if (seconds % (24 * 60 * 60) === 0) {
    const days = Math.round(seconds / (24 * 60 * 60));
    return `${days}d`;
  }
  if (seconds % 3600 === 0) {
    return `${Math.round(seconds / 3600)}h`;
  }
  return fallback;
}

function normalizeXaiWindows(config: Record<string, unknown>): ProviderQuotaWindow[] {
  const windows: ProviderQuotaWindow[] = [];
  const usedPercent = readNumber(config.creditUsagePercent);
  const currentPeriod = asRecord(config.currentPeriod);
  const periodType = readString(currentPeriod?.type) ?? readString(currentPeriod?.["type"]);
  const periodStart = readString(currentPeriod?.start) ?? readString(config.billingPeriodStart);
  const periodEnd = readString(currentPeriod?.end) ?? readString(config.billingPeriodEnd);
  const limitWindowSeconds = periodWindowSeconds(periodStart, periodEnd);
  const resetAt = parseIsoToUnixSeconds(periodEnd);

  if (usedPercent !== null) {
    const isWeekly =
      (periodType?.toUpperCase().includes("WEEKLY") ?? false) ||
      (limitWindowSeconds !== null &&
        Math.abs(limitWindowSeconds - WEEKLY_SECONDS) <= 2 * 24 * 60 * 60);
    const isMonthly =
      (periodType?.toUpperCase().includes("MONTHLY") ?? false) ||
      (limitWindowSeconds !== null && limitWindowSeconds >= 25 * 24 * 60 * 60);
    const key = isMonthly && !isWeekly ? "monthly" : isWeekly ? "weekly" : "current";
    const title = key === "monthly" ? "Monthly" : key === "weekly" ? "Weekly" : "Current period";
    const fallbackShort = key === "monthly" ? "30d" : key === "weekly" ? "7d" : "left";

    windows.push(
      makeProviderQuotaWindow({
        key,
        shortLabel: shortLabelForSeconds(limitWindowSeconds, fallbackShort),
        title,
        usedPercent,
        limitWindowSeconds,
        resetAt,
        includeWeekdayInReset: key !== "monthly",
      }),
    );
    return windows;
  }

  // Monthly cents shape (plain /v1/billing, and older credits payloads).
  const monthlyLimit = readCentValue(config.monthlyLimit);
  const used = readCentValue(config.used);
  if (monthlyLimit !== null && monthlyLimit > 0 && used !== null) {
    const legacyUsedPercent = clampPercent((used / monthlyLimit) * 100);
    windows.push(
      makeProviderQuotaWindow({
        key: "monthly",
        shortLabel: "30d",
        title: "Monthly",
        usedPercent: legacyUsedPercent,
        limitWindowSeconds: periodWindowSeconds(
          readString(config.billingPeriodStart),
          readString(config.billingPeriodEnd),
        ),
        resetAt: parseIsoToUnixSeconds(readString(config.billingPeriodEnd)),
        includeWeekdayInReset: false,
      }),
    );
  }

  return windows;
}

/** The billing in one answer; null: it is none. */
export function xaiBillingConfig(payload: unknown): Record<string, unknown> | null {
  return asRecord(asRecord(payload)?.config) ?? null;
}

/** The plan's usage from both billing answers, either of which may be missing. */
export function readXaiBilling(
  credits: Record<string, unknown> | null,
  plain: Record<string, unknown> | null,
): { windows: ProviderQuotaWindow[]; prepaidBalanceCents: number | null } {
  // Prefer the credits percent window when present; otherwise use monthly cents.
  const fromCredits = credits ? normalizeXaiWindows(credits) : [];
  return {
    windows: fromCredits.length > 0 || !plain ? fromCredits : normalizeXaiWindows(plain),
    prepaidBalanceCents:
      readCentValue(credits?.prepaidBalance) ?? readCentValue(plain?.prepaidBalance),
  };
}

/** The plan's name in the settings; null: it isn't said. */
export function parseXaiPlanType(payload: unknown): string | null {
  const settings = asRecord(payload);
  return readString(settings?.subscription_tier_display) ?? readString(settings?.subscription_tier);
}
