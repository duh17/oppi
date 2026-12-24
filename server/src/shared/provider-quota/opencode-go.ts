// What OpenCode says of a Go plan's usage.

import { asRecord } from "../json-shape.js";
import {
  makeProviderQuotaWindow,
  parseIsoToUnixSeconds,
  type ProviderQuotaWindow,
  readNumber,
  readString,
} from "./reading.js";

export const OPENCODE_GO_USAGE_URL = "https://opencode.ai/zen/go/v1/usage";
const FIVE_HOUR_SECONDS = 5 * 60 * 60;
const WEEKLY_SECONDS = 7 * 24 * 60 * 60;

// OpenCode Go reports percent-of-limit per window only (no dollar amounts, no
// window length). Plan limits are $12 / 5h, $30 / week, $60 / month (2026-08).
// Upstream currently pairs any non-"ok" status with percent 100, so mapping
// percent alone cannot hide a rate-limited window today.

interface OpenCodeGoWindowSpec {
  /** Field name in the upstream `usage` payload. */
  payloadKey: string;
  key: string;
  shortLabel: string;
  title: string;
  limitWindowSeconds: number | null;
  includeWeekdayInReset: boolean;
}

const WINDOW_SPECS: readonly OpenCodeGoWindowSpec[] = [
  {
    payloadKey: "rolling",
    key: "five_hour",
    shortLabel: "5h",
    title: "5-hour",
    limitWindowSeconds: FIVE_HOUR_SECONDS,
    includeWeekdayInReset: false,
  },
  {
    payloadKey: "weekly",
    key: "weekly",
    shortLabel: "7d",
    title: "Weekly",
    limitWindowSeconds: WEEKLY_SECONDS,
    includeWeekdayInReset: true,
  },
  {
    // Monthly resetsAt is calendar-anchored. Infer length from resetAt when
    // building the window so snapshot pacing has a denominator.
    payloadKey: "monthly",
    key: "monthly",
    shortLabel: "30d",
    title: "Monthly",
    limitWindowSeconds: null,
    includeWeekdayInReset: false,
  },
];

function utcDaysInMonth(year: number, monthIndex: number): number {
  return new Date(Date.UTC(year, monthIndex + 1, 0)).getUTCDate();
}

/**
 * Seconds from the same UTC civil time one month earlier to `resetAt`.
 * If that day does not exist, clamp to the last day of the previous month.
 * JS `setUTCMonth` overflows (Mar 31 → Mar 3) and would lie about pace.
 */
function calendarMonthSecondsEndingAt(resetAt: number): number | null {
  if (!Number.isFinite(resetAt) || resetAt <= 0) return null;
  const end = new Date(resetAt * 1000);
  if (Number.isNaN(end.getTime())) return null;

  const year = end.getUTCFullYear();
  const month = end.getUTCMonth();
  const prevMonth = month === 0 ? 11 : month - 1;
  const prevYear = month === 0 ? year - 1 : year;
  const clampedDay = Math.min(end.getUTCDate(), utcDaysInMonth(prevYear, prevMonth));
  const startMs = Date.UTC(
    prevYear,
    prevMonth,
    clampedDay,
    end.getUTCHours(),
    end.getUTCMinutes(),
    end.getUTCSeconds(),
    end.getUTCMilliseconds(),
  );
  const seconds = Math.round((end.getTime() - startMs) / 1000);
  return seconds > 0 ? seconds : null;
}

function normalizeOpenCodeGoWindows(usage: Record<string, unknown>): ProviderQuotaWindow[] {
  const windows: ProviderQuotaWindow[] = [];
  for (const spec of WINDOW_SPECS) {
    const window = asRecord(usage[spec.payloadKey]);
    if (!window) continue;
    const usedPercent = readNumber(window.percent);
    if (usedPercent === null) continue;
    const resetAt = parseIsoToUnixSeconds(readString(window.resetsAt));
    const limitWindowSeconds =
      spec.limitWindowSeconds ?? (resetAt === null ? null : calendarMonthSecondsEndingAt(resetAt));
    windows.push(
      makeProviderQuotaWindow({
        key: spec.key,
        shortLabel: spec.shortLabel,
        title: spec.title,
        usedPercent,
        limitWindowSeconds,
        resetAt,
        includeWeekdayInReset: spec.includeWeekdayInReset,
      }),
    );
  }
  return windows;
}

/** The plan's windows in `payload`; null: it is no answer. */
export function parseOpenCodeGoUsage(payload: unknown): ProviderQuotaWindow[] | null {
  const usage = asRecord(asRecord(payload)?.usage);
  return usage ? normalizeOpenCodeGoWindows(usage) : null;
}
