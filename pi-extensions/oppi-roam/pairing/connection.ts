// How a phone's way to this Pi stands, as one sentence and the one thing to do next: the page's part "Connection" says it,
// and `stepsOf` says the same to an agent: never a code, and of the devices only how many.

import type { MessageData } from "@earendil-works/pi-roam/v1";
import { messages } from "../phone/messages.ts";
import type { AddressNow, Checked, Tailscale } from "./contract.ts";

export type Help = "download" | "signIn" | "machines" | "dns" | "cli" | "funnel";
/** Tailscale's own pages. */
export const HELP: Readonly<Record<Help, string>> = {
  download: "https://tailscale.com/download",
  signIn: "https://login.tailscale.com/start",
  machines: "https://login.tailscale.com/admin/machines",
  dns: "https://login.tailscale.com/admin/dns",
  cli: "https://tailscale.com/kb/1080/cli",
  funnel: "https://tailscale.com/kb/1223/funnel",
};

/** `tone`: "good" when phones get in, "todo" when something is left to do, "bad" when something is wrong, "wait" while it is found out. */
export type Connection = {
  readonly tone: "good" | "todo" | "bad" | "wait";
  readonly says: MessageData;
  /** What to do about it. */
  readonly next?: MessageData;
  readonly help?: Help;
  /** To run in a terminal, once. */
  readonly command?: string;
  /** The address to try by itself, every few seconds. */
  readonly wants?: string;
};

const say = messages.message;

/** What a try that failed means, and what to do. */
export function troubleOf({ url, result }: Checked, { port, roam }: Pick<AddressNow, "port" | "roam">): Pick<Connection, "says" | "next"> {
  const host = new URL(url).host;
  switch (result) {
    case "here":
      return { says: say("linkGood") };
    case "port":
      return { says: say("linkPortTaken", port), next: say("linkPortTakenNext") };
    case "name":
      return { says: say("linkName", host), next: say("linkNameNext") };
    case "unreachable":
      return { says: say("linkUnreachable", host), next: say("linkUnreachableNext") };
    case "slow":
      return { says: say("linkSlow", host), next: say("linkSlowNext") };
    case "certificate":
      return { says: say("linkCertificate", host), next: say("linkCertificateNext") };
    case "noHttps":
      return { says: say("linkNoHttps", host), next: say("linkNoHttpsNext") };
    case "nothing":
      return { says: say("linkNothing", host), next: say("linkLeadTo", port) };
    case "roam":
      return { says: say("linkRoam", host, roam), next: say("linkRoamNext", port) };
    case "elsewhere":
      return { says: say("linkElsewhere", host), next: say("linkLeadTo", port) };
  }
}

const MISSING = {
  absent: ["tsAbsent", "tsAbsentNext", "download"],
  notRunning: ["tsNotRunning", "tsNotRunningNext", "cli"],
  stopped: ["tsStopped", "tsStoppedNext", "cli"],
  signedOut: ["tsSignedOut", "tsSignedOutNext", "signIn"],
  needsApproval: ["tsNeedsApproval", "tsNeedsApprovalNext", "machines"],
  starting: ["tsStarting", "tsStartingNext", undefined],
  noNames: ["tsNoNames", "tsNoNamesNext", "dns"],
  noCertificates: ["tsNoCertificates", "tsNoCertificatesNext", "dns"],
  old: ["tsOld", "tsOldNext", "download"],
  odd: ["tsOdd", "tsOddNext", undefined],
} as const;

/** What Tailscale leaves to do before there is an address by it. `tried`: the last try of the address it serves. */
export function byTailscale(tailscale: Tailscale, now: Pick<AddressNow, "port" | "roam">, tried: Checked | undefined): Connection {
  if (tailscale.kind !== "ready") {
    const [says, next, help] = MISSING[tailscale.kind];
    return { tone: tailscale.kind === "starting" ? "wait" : "todo", says: say(says), next: say(next), ...(help ? { help } : {}) };
  }
  const { name = "", served, offer } = tailscale;
  if (served === undefined)
    return offer === undefined
      ? { tone: "bad", says: say("tsFull"), next: say("tsOddNext") }
      : { tone: "todo", says: say("tsReady", name), next: say("tsReadyNext"), command: offer.command };
  if (tried !== undefined && tried.url === served.url && tried.result !== "here") return { tone: "bad", ...troubleOf(tried, now), wants: served.url };
  return { tone: "wait", says: say("tsServed", served.url), wants: served.url };
}

/** How it stands. `tailscale` is undefined until it was asked. */
export function connectionOf(now: AddressNow, tailscale: Tailscale | undefined, checked: Checked | null): Connection {
  if (now.portTaken) return { tone: "bad", says: say("linkPortTaken", now.port), next: say("linkPortTakenNext") };
  const tried = checked ?? undefined;
  if (now.url === null) return tailscale === undefined ? { tone: "wait", says: say("linkLooking") } : byTailscale(tailscale, now, tried);
  if (tried === undefined || tried.url !== now.url) return { tone: "wait", says: say("linkUnchecked") };
  if (tried.result !== "here") return { tone: "bad", ...troubleOf(tried, now), ...(tailscale?.elsewhere ? { next: say("linkOlder", tailscale.elsewhere, now.port) } : {}) };
  if (tailscale?.served?.url === now.url && tailscale.served.open)
    return { tone: "bad", says: say("linkFunnel"), next: say("linkFunnelNext"), help: "funnel", ...(tailscale.offer ? { command: tailscale.offer.command } : {}) };
  return { tone: "good", says: say("linkGood") };
}

/** One step of the way for an agent that helps: what is done, what is next, and that in words. */
export type Step = { readonly step: "address" | "phone" | "alerts"; readonly state: "done" | "next" | "later"; readonly words: string; readonly command?: string; readonly link?: string };

/** `text` in English, as agents read it. */
const words = (...all: (MessageData | undefined)[]) => all.flatMap((each) => (each === undefined ? [] : [messages.in(undefined).render(each as never)])).join(" ");

export function stepsOf(connection: Connection, phones: number, waiting: number, alerts: boolean): readonly Step[] {
  const reached = connection.tone === "good";
  const { command, help } = connection;
  return [
    { step: "address", state: reached ? "done" : "next", words: words(connection.says, connection.next), ...(command ? { command } : {}), ...(help ? { link: HELP[help] } : {}) },
    {
      step: "phone",
      state: phones > 0 && waiting === 0 ? "done" : reached ? "next" : "later",
      words: words(waiting > 0 ? say("stepWaiting", waiting) : phones > 0 ? say("stepPhones", phones) : say("stepNoPhone")),
    },
    { step: "alerts", state: alerts ? "done" : "later", words: words(alerts ? say("stepAlertsOn") : say("stepAlertsOff")) },
  ];
}
