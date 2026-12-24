// Whether a limit is used faster than its time passes, as Oppi's `docs/provider-quotas.md` defines it.

import type { ProviderUsage, Reading, Window } from "./contract.ts";

export type Pace = {
  readonly status: "ahead" | "on" | "behind";
  /** What is left of it, over what is left of its time. */
  readonly supply: number;
  /** How much would be left at a steady spend, in percent. */
  readonly even: number;
  readonly secondsLeft: number;
  /** The steady spend that lasts until the reset, in percent an hour. */
  readonly perHour: number;
};

const EPSILON = 1e-9;
const WARN_LEFT = 20;

export const leftOf = ({ usedPercent }: Window): number => 100 - usedPercent;
export const hasReset = ({ resetAt }: Window, now: number): boolean => resetAt !== null && resetAt * 1000 <= now;
/** Behind its pace with little left. */
export const isShort = (window: Window, pace: Pace | undefined): boolean => pace?.status === "behind" && leftOf(window) <= WARN_LEFT;

/** The pace of `window` at `at`, when it was read; none where its length or its reset isn't known. */
export function paceOf(window: Window, at: number): Pace | undefined {
  const { seconds, resetAt } = window;
  if (seconds === null || resetAt === null) return undefined;
  const secondsLeft = resetAt - at / 1000;
  if (secondsLeft <= 0) return undefined;
  const left = leftOf(window);
  const share = secondsLeft / seconds;
  const supply = left / 100 / share;
  const status = supply > 1.2 + EPSILON ? "ahead" : supply >= 0.8 - EPSILON ? "on" : "behind";
  return { status, supply, even: Math.min(100, share * 100), secondsLeft, perHour: left / (secondsLeft / 3600) };
}

export type Tight = { readonly provider: ProviderUsage; readonly reading: Reading; readonly old: boolean; readonly window: Window; readonly pace: Pace | undefined };

/** The limit that runs out first: one behind its pace, else the one with the least left. One that has reset says nothing. */
export function tightest(providers: readonly ProviderUsage[], now: number): Tight | undefined {
  const all = providers.flatMap((provider): Tight[] => {
    const { state, reading } = provider.usage;
    return (reading?.windows ?? []).filter((window) => !hasReset(window, now)).map((window) => ({ provider, reading: reading!, old: state === "old", window, pace: paceOf(window, reading!.at) }));
  });
  const behind = ({ pace }: Tight) => (pace?.status === "behind" ? 0 : 1);
  return all.sort((a, b) => behind(a) - behind(b) || leftOf(a.window) - leftOf(b.window))[0];
}
