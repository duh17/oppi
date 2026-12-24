// Usage windows, and the parts every provider's answer is read with.

export type ProviderQuotaWindowKey = "five_hour" | "weekly" | "monthly" | string;
export type ProviderQuotaPacingSource = "snapshot" | "observed" | "unknown";
export type ProviderQuotaPacingStatus = "plenty" | "on_pace" | "conserve" | "unknown";

export interface ProviderQuotaPacing {
  source: ProviderQuotaPacingSource;
  status: ProviderQuotaPacingStatus;
  timeRemainingSeconds: number | null;
  supplyRatio: number | null;
  targetBurnPercentPerHour: number | null;
  recentBurnPercentPerHour: number | null;
  paceRatio: number | null;
  projectedExhaustionAt: number | null;
  projectedRemainingPercent: number | null;
}

export interface ProviderQuotaWindow {
  key: ProviderQuotaWindowKey;
  /** Compact badge label prefix, e.g. "5h" or "7d". */
  shortLabel: string;
  /** Detail-row title, e.g. "5-hour" or "Weekly". */
  title: string;
  usedPercent: number;
  remainingPercent: number;
  limitWindowSeconds: number | null;
  /** Unix epoch seconds when the window resets, when known. */
  resetAt: number | null;
  /** Prefer weekday in reset copy (weekly/monthly windows). */
  includeWeekdayInReset: boolean;
  /** Server-derived snapshot pacing; absent only on pre-pacing inputs. */
  pacing?: ProviderQuotaPacing;
}

export interface ProviderQuotaCredits {
  hasCredits: boolean;
  unlimited: boolean;
  balance: string | null;
}

export function readNumber(value: unknown): number | null {
  return typeof value === "number" && Number.isFinite(value) ? value : null;
}

export function readString(value: unknown): string | null {
  return typeof value === "string" && value.trim().length > 0 ? value : null;
}

export function clampPercent(value: number): number {
  if (!Number.isFinite(value)) return 0;
  return Math.max(0, Math.min(100, value));
}

function remainingFromUsed(usedPercent: number): number {
  return clampPercent(100 - usedPercent);
}

export function parseMaybeJson(text: string): unknown {
  if (text.trim().length === 0) return null;
  try {
    return JSON.parse(text);
  } catch {
    return text;
  }
}

/** Parse an ISO timestamp into Unix epoch seconds; null when missing/unparseable. */
export function parseIsoToUnixSeconds(value: string | null): number | null {
  if (!value) return null;
  const ms = Date.parse(value);
  return Number.isFinite(ms) ? Math.floor(ms / 1000) : null;
}

/** Build one usage window; remaining% is derived from used%. */
export function makeProviderQuotaWindow(input: {
  key: ProviderQuotaWindowKey;
  shortLabel: string;
  title: string;
  usedPercent: number;
  limitWindowSeconds: number | null;
  resetAt: number | null;
  includeWeekdayInReset: boolean;
}): ProviderQuotaWindow {
  const usedPercent = clampPercent(input.usedPercent);
  return {
    key: input.key,
    shortLabel: input.shortLabel,
    title: input.title,
    usedPercent,
    remainingPercent: remainingFromUsed(usedPercent),
    limitWindowSeconds: input.limitWindowSeconds,
    resetAt: input.resetAt,
    includeWeekdayInReset: input.includeWeekdayInReset,
  };
}
