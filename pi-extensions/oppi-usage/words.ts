// Numbers and times in words.

import type { Balance, Window } from "./contract.ts";
import type { Texts } from "./messages.ts";
import { hasReset, leftOf, type Pace } from "./pace.ts";

const MINUTE = 60_000;
const HOUR = 60 * MINUTE;
const DAY = 24 * HOUR;

/** Rounded down, so that nothing left isn't said of a little, and all of it only of all. */
export function percent(value: number, locale: string | undefined): string {
  if (value > 0 && value < 1) return `<${percent(1, locale)}`;
  return new Intl.NumberFormat(locale, { style: "percent" }).format(Math.floor(value + 1e-9) / 100);
}
const rate = (value: number, locale: string | undefined) => new Intl.NumberFormat(locale, { style: "percent", maximumFractionDigits: 1 }).format(value / 100);

export const money = ({ amount, currency }: Balance, locale: string | undefined): string => new Intl.NumberFormat(locale, { style: "currency", currency }).format(amount);

/** "10:32 AM", with its day unless it is today. */
export function moment(at: number, now: number, locale: string | undefined): string {
  const today = new Date(at).toDateString() === new Date(now).toDateString();
  return new Intl.DateTimeFormat(locale, { ...(today ? {} : { weekday: "short", month: "short", day: "numeric" }), hour: "numeric", minute: "2-digit" }).format(at);
}

const unit = (value: number, name: "day" | "hour" | "minute", locale: string | undefined) => new Intl.NumberFormat(locale, { style: "unit", unit: name, unitDisplay: "long" }).format(value);

/** "2 hours 14 minutes". */
function span(ms: number, locale: string | undefined): string {
  const minutes = Math.floor(ms / MINUTE);
  const hours = Math.floor(minutes / 60);
  return [...(hours > 0 ? [unit(hours, "hour", locale)] : []), ...(minutes % 60 > 0 || hours === 0 ? [unit(minutes % 60, "minute", locale)] : [])].join(" ");
}

/** When `window` resets; "" when nobody knows. */
export function resetOf(window: Window, now: number, t: Texts, locale: string | undefined): string {
  if (window.resetAt === null) return "";
  if (hasReset(window, now)) return t("wasReset");
  const ms = window.resetAt * 1000 - now;
  if (ms < MINUTE) return t("resetSoon");
  return ms < DAY ? t("resetsIn", span(ms, locale)) : t("resetsAt", moment(window.resetAt * 1000, now, locale));
}

/** "Behind pace"; "" for a limit nobody has used, or without a pace. */
export const paceWord = (window: Window, pace: Pace | undefined, t: Texts): string => (pace === undefined || window.usedPercent === 0 ? "" : t(pace.status));

/** For one behind its pace, what may be spent until the reset: a day at a time for a limit longer than a day. */
export function budgetOf(window: Window, pace: Pace | undefined, t: Texts, locale: string | undefined): string {
  if (pace?.status !== "behind" || leftOf(window) <= 0) return "";
  const byDay = (window.seconds ?? 0) * 1000 > DAY;
  return t("lasts", byDay ? t("perDay", rate(pace.perHour * 24, locale)) : t("perHour", rate(pace.perHour, locale)));
}
