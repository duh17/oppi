// How a phone's way to this Pi stands, as one sentence and the one thing to do next: the page's part "Connection" says it,
// and `stepsOf` and `nextOf` say the same to an agent (`help-server.ts`): never a code, and of the devices only how many.

import type { MessageData } from "@earendil-works/pi-roam/v1";
import { messages } from "../phone/messages.ts";
import type { AddressNow, Checked, Tailscale } from "./contract.ts";
import type { Step } from "./help-contract.ts";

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
  /** An address that leads here and waits for a press. */
  readonly use?: string;
  /** One that waits for a press and a second word: the whole internet reaches it, as far as is known. */
  readonly open?: string;
};

const say = messages.message;

/** Whether `url` names the computer it is asked on: a phone that takes it looks for this Pi on itself. */
export const isOnlyHere = (url: string): boolean => /^(?:localhost|.+\.localhost|127(?:\.\d+){3}|\[::1\])\.?$/.test(new URL(url).hostname);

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

/** About an address that leads here and may be open to everybody. */
export const openWords = ({ url, open }: Checked): Pick<Connection, "says" | "next"> =>
  open === "unknown" ? { says: say("linkFunnelUnknown", url), next: say("linkFunnelUnknownNext") } : { says: say("linkFunnelFirst", url), next: say("linkFunnelNext") };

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
  const { url } = served;
  if (tried !== undefined && tried.url === url && tried.result !== "here") return { tone: "bad", ...troubleOf(tried, now), wants: url };
  if (tried?.url === url && tried.open) return { tone: "bad", ...openWords(tried), help: "funnel", ...(offer ? { command: offer.command } : {}), wants: url, open: url };
  // Whoever took an address away may have left Tailscale as it was: only a press takes it back.
  if (tried?.url === url) return { tone: "todo", says: say("linkFirst", url), next: say("linkFirstNext"), use: url };
  return { tone: "wait", says: say("tsServed", url), wants: url };
}

/** How it stands. `tailscale` is undefined until it was asked. */
export function connectionOf(now: AddressNow, tailscale: Tailscale | undefined, checked: Checked | null): Connection {
  if (now.portTaken) return { tone: "bad", says: say("linkPortTaken", now.port), next: say("linkPortTakenNext") };
  const tried = checked ?? undefined;
  if (now.url === null) return tailscale === undefined ? { tone: "wait", says: say("linkLooking") } : byTailscale(tailscale, now, tried);
  if (tried === undefined || tried.url !== now.url) return { tone: "wait", says: say("linkUnchecked") };
  if (tried.result !== "here") return { tone: "bad", ...troubleOf(tried, now), ...(tailscale?.elsewhere ? { next: say("linkOlder", tailscale.elsewhere, now.port) } : {}) };
  if (isOnlyHere(now.url)) return { tone: "bad", says: say("linkOnlyHere", now.url), next: say("linkOnlyHereNext") };
  if (tailscale?.served?.url === now.url && tailscale.served.open)
    return { tone: "bad", says: say("linkFunnel"), next: say("linkFunnelNext"), help: "funnel", ...(tailscale.offer ? { command: tailscale.offer.command } : {}) };
  return { tone: "good", says: say("linkGood") };
}

/** `text` in English, as agents read it. */
const words = (...all: (MessageData | undefined)[]) => all.flatMap((each) => (each === undefined ? [] : [messages.in(undefined).render(each as never)])).join(" ");

/** `phones` is undefined while they can't be read. */
export function stepsOf(connection: Connection, phones: number | undefined, waiting: number, alerts: boolean): Step[] {
  const reached = connection.tone === "good";
  const { command, help } = connection;
  return [
    { step: "address", state: reached ? "done" : "next", words: words(connection.says, connection.next), ...(command ? { command } : {}), ...(help ? { link: HELP[help] } : {}) },
    {
      step: "phone",
      state: phones && waiting === 0 ? "done" : reached ? "next" : "later",
      words: words(phones === undefined ? say("pairLocked") : waiting > 0 ? say("stepWaiting", waiting) : phones > 0 ? say("stepPhones", phones) : say("stepNoPhone")),
    },
    { step: "alerts", state: alerts ? "done" : "later", words: words(alerts ? say("stepAlertsOn") : say("stepAlertsOff")) },
  ];
}

/** What the agent does next, in one or two sentences. The person does the rest, in the card. */
export function nextOf({ tone, command, use }: Connection, phones: number, waiting: number): string {
  if (waiting > 0) return "Open the card: a device waits there for the person's yes or no, which only they can give.";
  if (command !== undefined)
    return "Say this in one sentence, show the command and ask whether you may run it. After a yes, run exactly this one, then open the card. If it wants an administrator's password, the person runs it in a terminal themself.";
  if (tone === "wait" || use !== undefined) return "Open the card: it checks the address. There the person presses Use this address, and then Show code.";
  if (tone !== "good") return "Tell the person this one thing. Then open the card: it looks again by itself and goes on.";
  return phones > 0 ? "Nothing is missing. To pair another device, open the card." : "Open the card: the person presses Show code there and scans it with their phone.";
}
