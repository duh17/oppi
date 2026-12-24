// The texts people read.
import type { ProviderUsage } from "./contract.ts";
import { usagePlugin } from "./plugin.ts";

export const messages = usagePlugin.messages({
  en: {
    usage: "Usage",
    subtitle: "What is left of your model providers' limits",
    evenPace: "The mark on a bar is an even pace: what would be left if you used the same amount all the time.",
    loading: "Loading usage…",
    noList: "Pi Roam didn't list the model providers in time. It is tried again by itself",
    none: "Nothing to show. The usage of the model providers you manage shows here.",

    noReporter: "Oppi can't read usage for this provider yet",
    needsSignIn: (name: string, where: string) => `This sign-in comes from models.json, and Pi Roam uses it for chats only. Sign in to ${name} ${where} as well to see your plan's usage. Your chats go on as before.`,
    planUnder: (other: string) => `Your plan's usage is under ${other}. Your chats use this one.`,
    ownSettings: (name: string, where: string) => `This sign-in has settings of its own, and Pi Roam uses it for chats only. Sign in to ${name} ${where} as well to see your plan's usage. Your chats stay with this one; new ones use the new sign-in unless you have set a default model.`,
    planUnderOwn: (other: string) => `Your plan's usage is under ${other}. This one has settings of its own, and Pi Roam uses it for chats only.`,
    here: "here",
    onYourComputer: "in Pi Roam on your computer",
    signIn: (name: string) => `Sign in to ${name}`,
    signInAgain: "Its sign-in no longer works. Sign in again to see its usage",
    otherAddress: "It is set to another address than the provider's own, so its usage isn't read",
    unknownAddress: "Pi Roam doesn't say which address it uses, so its usage isn't read",
    local: "Runs on your computer, no limit",
    payAsYouGo: "Signed in with a key, so you pay as you go. There is no plan limit to read",
    refused: "The provider refused to tell its usage. It is asked again later by itself",
    failed: "Its usage couldn't be read. It is tried again by itself",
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

/** Pi Roam gives its sign-in to chats alone. */
const forChatsOnly = ({ usage: { state } }: ProviderUsage) => state === "needsSignIn" || state === "ownSettings";
/** The other sign-in of `provider`'s kind among `all` that a plan's usage may show under. */
const besideOf = ({ kind }: ProviderUsage, all: readonly ProviderUsage[]) => all.find((each) => each.kind === kind && !forChatsOnly(each) && each.usage.state !== "payAsYouGo");
/** Whether `provider` needs another sign-in that isn't among `all` yet. */
export const lacksSignIn = (provider: ProviderUsage, all: readonly ProviderUsage[]): boolean => forChatsOnly(provider) && besideOf(provider, all) === undefined;

/** Why `provider`, one of `all`, shows no reading; "" where there is one. `where` one signs in, as seen from the screen that says it. */
export function wordsOf(t: Texts, provider: ProviderUsage, all: readonly ProviderUsage[], where: "here" | "onYourComputer"): string {
  const { name, usage } = provider;
  const { state } = usage;
  if (state === "ok" || state === "old") return "";
  if (state !== "needsSignIn" && state !== "ownSettings") return t(state);
  const beside = besideOf(provider, all);
  if (beside === undefined) return t(state, name, t(where));
  return t(state === "needsSignIn" ? "planUnder" : "planUnderOwn", beside.name);
}
