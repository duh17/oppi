// "Oppi Phone" on Roam's server: hands an agent's question to the phone of the one person who is let in to its session,
// over the relay the Oppi server uses (`server/src/shared/phone-relay.ts`). The phone asks its person and answers.

import { allow, constant, contribute, type Ctx, deny, type FacetHost, forbidden, idOf, type PersonId, type PiRoamPrincipal, reportError, type SessionId, ThingsList, until, untilAborted, withTicks } from "@earendil-works/pi-roam/v1";
import { switchesValue } from "@earendil-works/pi-roam/v1/harness";
import { ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { serveToolSwitches } from "@earendil-works/pi-roam/v1/server/harness";
import { type JsonRecord, localClientLabel, oppiVersion, PhoneRelay, type PhoneToolsLink } from "../core/oppi.js";
import type { NoticesKind } from "../inbox/notice-kind.ts";
import { oppiMobile } from "../plugin.ts";
import { type AppStream, AppStreams, PhoneCapabilities } from "./phones.ts";
import { placesNow } from "./places.ts";
import { modelsIn, sessionAt } from "./session.ts";
import { sendFrame } from "./socket.ts";
import { allOff, PHONE_SWITCHES, type PhoneAnswer, PhoneAsk, PhoneKind, type PhoneRequest } from "./tool-kind.ts";
import { onlyPersonIn, type WhyNot, whyNot } from "./tool-who.ts";

/** The app's own tool behind each action. */
const PHONE_TOOLS: Readonly<Record<PhoneRequest["action"], string>> = {
  calendars: "calendar_list",
  events: "calendar_events",
  add_event: "calendar_create_event",
};
/** The words of what is refused here, before a phone is asked. */
const REFUSALS: Readonly<Record<WhyNot, string>> = {
  session_shared:
    "Other people, or their agents, are let in to this chat, and what the phone answers would be open to them. Make the chat Private under Share, or ask in one that only you are in.",
  open_to_agents:
    "Only you are let in to this chat, but other people's agents on this Pi can still write to it and read its answers: Pi Roam goes by the chat itself, also in a Private project. Make the chat Private under Share. A project's Session defaults can make every new chat Private.",
  other_sender: "Somebody else, or somebody else's agent, wrote what led to this. The phone answers only what its own person asked for: they can write to this session themselves and ask again.",
};
const refusal = (code: WhyNot): PhoneAnswer => ({ text: REFUSALS[code], value: { error: { code, message: REFUSALS[code] } }, refused: true });
/** A phone's frame larger than this is not read at all. What the relay takes is smaller still; between them it says so. */
const FRAME_MAX = 1024 * 1024;

const Switches = oppiMobile.thingValue(PhoneKind, "switches", { ...switchesValue(PHONE_SWITCHES), empty: allOff(PHONE_SWITCHES) });

/** One person's open apps. A relay of their own, so no call can reach another person's phone. */
type Phones = { readonly relay: PhoneRelay; readonly open: Map<AppStream, PhoneToolsLink> };

export function phoneTool(host: FacetHost<PiRoamPrincipal>): void {
  const people = new Map<PersonId, Phones>();
  const phonesOf = (person: PersonId): Phones => {
    const known = people.get(person);
    if (known !== undefined) return known;
    const relay = new PhoneRelay({
      version: oppiVersion,
      log: (level, event, device, { error }) => {
        if (level === "warn") console.error(`oppi.mobile: ${event} ${device.slice(0, 10)}${error instanceof Error ? `: ${error.message}` : ""}`);
      },
    });
    const made = { relay, open: new Map() };
    people.set(person, made);
    return made;
  };
  serveToolSwitches(host, PhoneKind, PHONE_SWITCHES, Switches);
  contribute(host, oppiMobile.id("phone-tool"), (own) => {
    own.contribute(PhoneCapabilities, { phoneTools: { version: 1 } });
    own.contribute(AppStreams, (stream) => follow(stream, phonesOf(stream.as.person)));
    own.onLive(async (ctx) => {
      try {
        await untilAborted(ctx);
      } finally {
        for (const { relay } of people.values()) relay.dispose();
        people.clear();
      }
    });
  });
  host.serve(
    PhoneAsk,
    (_params, _principal, { session }, self) => {
      const runtime = self.registry(ServerRuntime);
      return {
        ask: ({ request, call, senders, model }, ctx) =>
          inTurn(session, async () => {
            ctx.abortSignal?.throwIfAborted();
            if (!(await isOn(PhoneKind, "ask", session, ctx))) throw forbidden("Oppi Phone is switched off here.");
            const only = await onlyPersonIn(session, ctx);
            if (only === undefined) return refusal("session_shared");
            const { person } = only;
            const asThem = <T>(work: (as: Ctx) => Promise<T>) => runtime.value.host.root((as) => work(as as Ctx), ctx, { principal: { kind: "person", ...only } });
            const why = await asThem((as) => whyNot(session, person, as, senders));
            if (why !== undefined) return refusal(why);
            const { relay, open } = phonesOf(person);
            // A sign-in that ended a moment ago: its socket may not be closed yet.
            for (const [stream, link] of open)
              if (!(await stream.alive(ctx))) {
                open.delete(stream);
                link.closed();
              }
            const client = open.size > 0 ? await asThem((as) => askedBy(session, model, as, ctx)) : undefined;
            const { action, ...args } = request;
            // Without a key of the agent's, one of this very call: however often it arrives, the phone adds one event.
            const given = action === "add_event" ? { idempotencyKey: `${session}:${call}`, ...args } : args;
            const answer = answerOf(await relay.call(PHONE_TOOLS[action], given, { kind: "local_client", ...(client ? { client } : {}) }, ctx.abortSignal));
            if (action === "add_event") return answer;
            // The person had two minutes to answer: whoever was let in meanwhile must not find it in the chat.
            const since = (await onlyPersonIn(session, ctx))?.person === person ? await asThem((as) => whyNot(session, person, as)) : "session_shared";
            return since === undefined ? answer : refusal(since);
          }),
      };
    },
    // The session is the worker's own, never one it names.
    { admit: (_params, principal) => constant(principal.kind === "worker" ? allow({ session: principal.session }) : deny("Oppi Phone is for a session's agents.")) },
  );
}

/** The last call of each session that has one under way: the next waits for it, so a phone shows one session one sheet. */
const last = new Map<SessionId, Promise<unknown>>();
function inTurn<T>(session: SessionId, work: () => Promise<T>): Promise<T> {
  const mine = (last.get(session) ?? Promise.resolve()).then(work);
  const over = mine.catch(() => {}).then(() => {
    if (last.get(session) === over) last.delete(session);
  });
  last.set(session, over);
  return mine;
}

/** Hands the relay what the app on `stream` says of phone tools. */
function follow(stream: AppStream, { relay, open }: Phones): void {
  const { socket, device } = stream;
  const link = relay.attach(device, (event) => {
    if (socket.readyState !== socket.OPEN) return false;
    sendFrame(socket, event);
    return true;
  });
  open.set(stream, link);
  socket.once("close", () => {
    open.delete(stream);
    link.closed();
  });
  socket.on("message", (raw: unknown) => {
    // Caught whole: what this listener throws would end Roam.
    try {
      const bytes = Buffer.byteLength(raw as Buffer);
      if (bytes > FRAME_MAX || !open.has(stream) || socket.readyState !== socket.OPEN) return;
      const words = String(raw);
      if (!words.includes('"phone_')) return;
      const frame = JSON.parse(words) as JsonRecord | null;
      if (typeof frame === "object" && frame !== null) link.frame(frame, bytes);
    } catch (error) {
      reportError("oppi.mobile: a phone's answer", error);
    }
  });
}

/** Whether the switch of `tool` in effect in `session` is on, as its agents hold it. */
export async function isOn(Kind: typeof PhoneKind | typeof NoticesKind, tool: string, session: SessionId, ctx: Ctx): Promise<boolean> {
  const { list } = await ctx.get(ThingsList, { workspace: session, kind: Kind.name, from: "" });
  const nearest = (await until(list, () => true, ctx)).rows.findLast(({ hidden }) => !hidden);
  const thing = nearest && idOf(Kind as typeof PhoneKind, nearest);
  if (thing === undefined) return false;
  const use = withTicks(await ctx.get((Kind as typeof PhoneKind).contract, { workspace: session, thing }), "use");
  return use !== undefined && !(use.disabled.value as readonly string[]).includes(tool);
}

/** The most characters of a caller's name the app shows are 80: a long session name must not push the rest out. */
const cut = (words: string, most: number) => ([...words].length > most ? `${[...words].slice(0, most - 1).join("")}…` : words);

/**
 * Who asks, in the one line the app has for it: the session's name in quotes, its project, the model that gets the answer.
 * The names are read as the phone's person (`as`), the models as the session's agents (`ctx`).
 */
async function askedBy(session: SessionId, model: { provider: string; model: string } | undefined, as: Ctx, ctx: Ctx): Promise<string | undefined> {
  const { name, parent } = (await sessionAt(as, session)).info.value;
  const project = (await placesNow(as)).get(parent as string)?.title;
  const known = model && (await modelsIn(ctx, session, "own")).find((each) => each.thing === model.provider && each.model === model.model);
  const asks = known?.id ?? model?.model;
  return localClientLabel([`“${cut(name.replaceAll(/[“”]/g, " ").trim() || "New session", 24)}”`, ...(project ? [cut(project, 14)] : []), ...(asks ? [cut(asks, 34)] : [])].join(" · "));
}

/** The phone's own answer, which carries its words and its value side by side. */
const answerOf = ({ content, structuredContent, isError }: Awaited<ReturnType<PhoneRelay["call"]>>): PhoneAnswer => {
  const text = content.flatMap((part) => (part.type === "text" ? [String(part.text)] : [])).join("\n");
  return { text, value: structuredContent ?? { text }, refused: isError === true };
};
