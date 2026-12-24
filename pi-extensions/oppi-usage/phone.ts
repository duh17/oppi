// The same readings in the shape Oppi's app knows (`server/src/provider-quota/types.ts`, `ProviderQuotasStatus`), for the
// route of the Oppi plugin (`PhoneUsage`).

import type { ProviderUsage, Window } from "./contract.ts";
import { messages, wordsOf } from "./messages.ts";
import { hasReset, leftOf, paceOf } from "./pace.ts";

type PhoneWindow = {
  readonly key: string;
  readonly shortLabel: string;
  readonly title: string;
  readonly usedPercent: number;
  readonly remainingPercent: number;
  readonly limitWindowSeconds: number | null;
  readonly resetAt: number | null;
  readonly includeWeekdayInReset: boolean;
  readonly pacing: {
    readonly source: "snapshot" | "unknown";
    readonly status: "plenty" | "on_pace" | "conserve" | "unknown";
    readonly timeRemainingSeconds: number | null;
    readonly supplyRatio: number | null;
    readonly targetBurnPercentPerHour: number | null;
    readonly recentBurnPercentPerHour: null;
    readonly paceRatio: null;
    readonly projectedExhaustionAt: null;
    readonly projectedRemainingPercent: null;
  };
};
type PhoneQuota = {
  readonly providerId: string;
  readonly displayName: string;
  readonly authenticated: boolean;
  readonly planType: null;
  readonly windows: readonly PhoneWindow[];
  readonly credits: { readonly hasCredits: boolean; readonly unlimited: false; readonly balance: string } | null;
  readonly prepaidBalanceCents: number | null;
  readonly fetchedAt: number;
  readonly error?: string;
  readonly note?: string;
};
export type PhoneQuotas = { readonly providers: readonly PhoneQuota[]; readonly fetchedAt: number };

const HOUR = 3_600;
const DAY = 24 * HOUR;
const STATUS = { ahead: "plenty", on: "on_pace", behind: "conserve" } as const;

/** "5h", "7d"; without a length, the title as far as a badge has room. */
const shortOf = ({ seconds, title }: Window) => (seconds === null ? title.slice(0, 24) : seconds >= DAY ? `${Math.round(seconds / DAY)}d` : seconds >= HOUR ? `${Math.round(seconds / HOUR)}h` : `${Math.max(1, Math.round(seconds / 60))}m`);

function windowOf(window: Window, at: number): PhoneWindow {
  const { key, title, usedPercent, seconds, resetAt } = window;
  const pace = paceOf(window, at);
  return {
    key,
    shortLabel: shortOf(window),
    title,
    usedPercent,
    remainingPercent: leftOf(window),
    limitWindowSeconds: seconds,
    resetAt,
    includeWeekdayInReset: seconds === null || seconds > DAY,
    pacing: {
      source: pace ? "snapshot" : "unknown",
      status: pace ? STATUS[pace.status] : "unknown",
      timeRemainingSeconds: pace?.secondsLeft ?? (resetAt !== null && resetAt * 1000 > at ? resetAt - at / 1000 : null),
      supplyRatio: pace?.supply ?? null,
      targetBurnPercentPerHour: pace?.perHour ?? null,
      recentBurnPercentPerHour: null,
      paceRatio: null,
      projectedExhaustionAt: null,
      projectedRemainingPercent: null,
    },
  };
}

/**
 * `providers` for the app at `now`. `idOf`: the id the app knows a provider by; one without is left out. The app shows
 * times of its own, so an earlier reading says only that it is one.
 */
export function quotasForPhone(providers: readonly ProviderUsage[], idOf: (provider: ProviderUsage) => string | undefined, now: number): PhoneQuotas {
  const t = messages.in(undefined);
  const quotas = providers.flatMap((each): PhoneQuota[] => {
    const providerId = idOf(each);
    if (providerId === undefined) return [];
    const { state, reading } = each.usage;
    const { balance = null, note = null } = reading ?? {};
    const inCents = balance?.currency === "USD" && balance.amount >= 0;
    const words = state === "old" ? t("failed") : wordsOf(t, each, providers, "onYourComputer");
    const said = state === "ok" ? note : state === "failed" || state === "old" ? null : words;
    return [
      {
        providerId,
        displayName: each.name,
        // Of one that isn't, the app says something of its own.
        authenticated: true,
        planType: null,
        windows: (reading?.windows ?? []).filter((window) => state === "ok" || !hasReset(window, now)).map((window) => windowOf(window, reading!.at)),
        credits: balance === null || inCents ? null : { hasCredits: balance.amount > 0, unlimited: false, balance: `${balance.amount.toFixed(2)} ${balance.currency}` },
        prepaidBalanceCents: balance !== null && inCents ? Math.round(balance.amount * 100) : null,
        fetchedAt: reading?.at ?? now,
        ...(state === "failed" || state === "old" ? { error: words } : {}),
        ...(said === null ? {} : { note: said }),
      },
    ];
  });
  return { providers: quotas, fetchedAt: Math.min(now, ...quotas.map(({ fetchedAt }) => fetchedAt)) };
}
