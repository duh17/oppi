// The texts people read.
import type { State } from "./contract.ts";
import { usagePlugin } from "./plugin.ts";

export const messages = usagePlugin.messages({
  en: {
    usage: "Usage",
    subtitle: "What is left of your model providers' limits",
    evenPace: "The mark on a bar is an even pace: what would be left if you used the same amount all the time.",
    loading: "Loading usage…",
    none: "Nothing to show. The usage of the model providers you manage shows here.",

    noReporter: "Oppi can't read usage for this provider yet",
    needsSignIn: "Sign in to this provider in Pi Roam to see its usage",
    signInAgain: "Its sign-in no longer works. Sign in again to see its usage",
    otherAddress: "It is set to another address than the provider's own, so its usage isn't read",
    unknownAddress: "Pi Roam doesn't say which address it uses, so its usage isn't read",
    local: "Runs on your computer, no limit",
    failed: "Its usage couldn't be read. It is tried again every minute",
    old: (time: string) => `Its usage couldn't be read just now. This is as of ${time}`,
    openSettings: "Open its settings",
    settingsOf: (name: string) => `Open the settings of ${name}`,

    left: (percent: string) => `${percent} left`,
    balance: (money: string) => `Balance: ${money}`,
    ahead: "Ahead of pace",
    on: "On pace",
    behind: "Behind pace",
    lasts: (spend: string) => `${spend} to last until reset`,
    perHour: (percent: string) => `≈${percent}/hour`,
    perDay: (percent: string) => `≈${percent}/day`,
    resetsIn: (span: string) => `Resets in ${span}`,
    resetsAt: (time: string) => `Resets ${time}`,
    resetSoon: "Resets in less than a minute",
    wasReset: "It has reset since",

    rowName: (provider: string, limit: string, left: string) => `Usage: ${provider}, ${limit}, ${left}`,
    rowOld: (time: string) => `as of ${time}`,
  },
});

export type Texts = ReturnType<typeof messages.in>;

/** What a state without a reading of its own means, the same on every screen; "" where the reading says it all. */
export function wordsOf(t: Texts, state: Exclude<State, "old">): string {
  return state === "ok" ? "" : t(state);
}
