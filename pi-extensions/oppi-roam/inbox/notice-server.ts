// "Oppi Notices" on Roam's server: whose phones an agent's notice goes to, and what the agent hears of it. Sending it is
// the alerts' part (`Alerts.notice`).

import { allow, constant, deny, type FacetHost, type PiRoamPrincipal } from "@earendil-works/pi-roam/v1";
import { switchesValue } from "@earendil-works/pi-roam/v1/harness";
import { ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { serveToolSwitches } from "@earendil-works/pi-roam/v1/server/harness";
import { PairedPhones } from "../phone/phones.ts";
import { allOff } from "../phone/tool-kind.ts";
import { isOn } from "../phone/tool-server.ts";
import { oppiMobile } from "../plugin.ts";
import type { Alerts, NoticeOutcome } from "./alerts.ts";
import { over } from "./lasting.ts";
import { NOTICE_SWITCHES, type NoticeAnswer, NoticesKind, NoticeSend } from "./notice-kind.ts";
import { actsFor } from "./whose.ts";

const Switches = oppiMobile.thingValue(NoticesKind, "notice-switches", { ...switchesValue(NOTICE_SWITCHES), empty: allOff(NOTICE_SWITCHES) });

const OFF_HERE = "Not sent: notices are turned off here.";
const WORDS: Readonly<Record<Exclude<NoticeAnswer["status"], "sent" | "too_many">, string>> = {
  chat_open: "Not sent: the person has this chat open on their phone. Write it in your answer.",
  no_phone: "Not sent: the person this chat works for has no phone paired with this Pi. Write it in your answer.",
  off: "Not sent: the person this chat works for has turned off alerts or notices on their phones, or on this Pi. Write it in your answer.",
  unclear: "Not sent: it isn't clear which person this chat works for, or another person's agent may have led to this. Write it in your answer.",
  failed: "Not sent: it couldn't be delivered to any of the person's phones. Write it in your answer.",
};

function answerOf(outcome: NoticeOutcome): NoticeAnswer {
  const { status } = outcome;
  if (status === "too_many") {
    const { retryAfterSeconds } = outcome;
    if (retryAfterSeconds === undefined) return { status, text: "Not sent: the person's phones got too many alerts lately. Try again later only if it is still needed, and write it in your answer." };
    return { status, retryAfterSeconds, text: `Not sent: too many. A chat may send one notice a minute and five an hour, and a person gets four a minute and 30 a day from all chats. Try again in ${retryAfterSeconds} s only if it is still needed, and write it in your answer.` };
  }
  if (status !== "sent") return { status, text: WORDS[status] };
  const { devices, shortened, wordless } = outcome;
  const more = wordless
    ? " This project is Private, so the phone shows only that there is something to read: write it in your answer."
    : shortened
      ? " Its words were cut to fit: keep a notice to one or two short sentences."
      : "";
  return { status, devices, text: `Notice sent to ${devices === 1 ? "1 device" : `${devices} devices`}.${more}` };
}

/** `alerts`: undefined while that part isn't running. */
export function notices(host: FacetHost<PiRoamPrincipal>, alerts: () => Alerts | undefined): void {
  serveToolSwitches(host, NoticesKind, NOTICE_SWITCHES, Switches);
  host.serve(
    NoticeSend,
    (_params, _principal, { session }, self) => {
      const runtime = self.registry(ServerRuntime);
      const phones = self.registry(PairedPhones);
      return {
        send: async ({ notice, senders }, ctx) => {
          const on = () => isOn(NoticesKind, "send", session, ctx);
          if (!(await on())) return { status: "off", text: OFF_HERE };
          try {
            const paired = phones.value;
            if (paired === undefined) return answerOf({ status: "failed" });
            const people = await actsFor(session, senders, paired, runtime.value.host, ctx);
            if (people.length === 0) return { status: "unclear", text: WORDS.unclear };
            return answerOf((await alerts()?.notice({ session, people, ...notice, on }, ctx)) ?? { status: "failed" });
          } catch (error) {
            ctx.abortSignal?.throwIfAborted();
            // Its kind alone: what was said must not get into a log.
            if (!over(ctx)) console.error(`oppi.mobile: a notice: ${error instanceof Error ? error.name : "failed"}`);
            return answerOf({ status: "failed" });
          }
        },
      };
    },
    // The session is the worker's own, never one it names.
    { admit: (_params, principal) => constant(principal.kind === "worker" ? allow({ session: principal.session }) : deny("Oppi Notices is for a session's agents.")) },
  );
}
