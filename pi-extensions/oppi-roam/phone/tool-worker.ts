// "Oppi Phone" in a session's worker: the tool, while the switch in effect there is on. Off, or with none in effect,
// nothing of it is in the prompt. The server decides again at each call (`tool-server.ts`).

import { agentTool, type Context, contribute, type FacetHost, type FacetSelf, map, type PersonId, type PiRoamPrincipal, type SessionId, unknown, withTicks } from "@earendil-works/pi-roam/v1";
import { conversationId, drawnInput, inputAuthor } from "@earendil-works/pi-roam/v1/harness";
import { chord } from "@earendil-works/pi-roam/v1/worker";
import { againWhen, defineTool, managedPart, type OpenHarness, SessionHarness, type switchedTools, switchesTools, thingHarness } from "@earendil-works/pi-roam/v1/worker/harness";
import type { NoticesKind } from "../inbox/notice-kind.ts";
import { oppiMobile } from "../plugin.ts";
import { allOff, PHONE_NAME, PHONE_SWITCHES, PhoneAsk, PhoneKind, PhoneRequest, type Senders } from "./tool-kind.ts";

const DESCRIPTION = "The person's own iPhone or iPad, through the Oppi app: list their calendars, read events, add an event.";
const INSTRUCTIONS =
  "The person approves on the phone, with Oppi open there; a call can take two minutes. A refusal is an answer, " +
  "`{ error: { code, message } }`: on `phone_offline` ask them to open Oppi, after `not_approved` don't ask again by yourself.";

/**
 * The Agents plugin tells a session how one that it started ended (`oppi-agents/reports.ts`). The message is that plugin's,
 * its words are those of the other session's agent.
 */
const REPORT = "oppi.agents.report";
const reporterOf = (entry: Parameters<typeof drawnInput>[0]): SessionId => {
  const { session } = (drawnInput(entry)?.data ?? {}) as { readonly session?: unknown };
  // One that names none is nobody's we know: no session has this name, so it is let in to nothing.
  return (typeof session === "string" ? session : "") as SessionId;
};

type Durable = OpenHarness["durable"];
type Conversation = Parameters<Durable["conversation"]>[0];

/**
 * Who wrote the messages of the turn `conversation` is in, or was in before entry `before`: the one that began it and those
 * that came into it. A subagent's turn was begun by another conversation of the session, so that one's turn counts too: the
 * one it is in when the message arrives. Roam doesn't keep when it was sent, which is earlier for a subagent that was busy.
 */
export async function sendersOf(durable: Durable, conversation: Conversation, context: Context): Promise<Senders> {
  const people = new Set<PersonId>();
  const sessions = new Set<SessionId>();
  const seen = new Set<number>();
  const turn = async (id: Conversation, before?: number): Promise<void> => {
    const held = await durable.conversation(id, context);
    if (held === undefined) throw new Error("This session has no such conversation.");
    let began = false;
    let cursor: Awaited<ReturnType<typeof held.entries>>["next"];
    do {
      const page = await held.entries(before === undefined ? {} : { maxEntryId: (before - 1) as never }, 100, cursor, context);
      for (const entry of page.items) {
        const author = inputAuthor(entry);
        if (author !== undefined) {
          began = true;
          if (author.kind === "person") people.add(author.person);
          else if (author.kind === "agent") sessions.add(author.session);
          else if (author.kind === "plugin") {
            if (entry.kind === REPORT) sessions.add(reporterOf(entry));
          } else if (!seen.has(entry.id)) {
            seen.add(entry.id);
            await turn(conversationId(author.conversation), entry.id);
          }
          continue;
        }
        const [message] = entry.model ?? [];
        // The answer that ended the turn before; not a failed try of the model, after which the turn goes on.
        if (began && message?.role === "assistant" && message.stopReason !== "error" && !message.content.some(({ type }) => type === "toolCall")) return;
      }
      cursor = page.next;
    } while (cursor !== undefined);
  };
  await turn(conversation);
  return { people: [...people], sessions: [...sessions] };
}

const askPhone = (harness: { readonly value: OpenHarness | undefined }) => defineTool({
  name: agentTool(PhoneKind.name, "ask"),
  description:
    "Asks the person's phone for one thing, by `action`. `calendars` answers `{ calendars: [{ id, title, source, color, writable, isDefault }] }`; " +
    "`events` `{ events: [{ id, title, start, end, allDay, location?, notes?, calendar: { id, title } }], nextCursor? }`, oldest first; " +
    "`add_event` `{ event, duplicate }`. Refused: `{ error: { code, message } }`, with code phone_offline, not_approved, " +
    "permission_denied, invalid_args, timeout, session_shared, open_to_agents or other_sender.",
  parameters: PhoneRequest,
  // What an action answers is the app's to say, and a newer app may say more.
  structuredOutputSchema: map(unknown()),
  // Never run again after a restart: it could add an event twice.
  execute: async (request, api, context) => {
    const { model } = await api.agent(context);
    if (harness.value === undefined) throw new Error("This session isn't open yet.");
    const senders = await sendersOf(harness.value.durable, api.conversationId, context);
    const { text, value, refused } = await chord(
      async (ctx) => (await ctx.get(PhoneAsk, {})).ask({ request, call: String(api.taskId), senders, ...(model ? { model: { provider: model.provider, model: model.modelId } } : {}) }, ctx),
      context,
    );
    const answer = { output: [{ type: "text" as const, text }], structuredOutput: value as Record<string, never> };
    return refused ? { ...answer, isError: true } : answer;
  },
});

export function phoneToolWorker(host: FacetHost<PiRoamPrincipal>): void {
  contribute(host, oppiMobile.id("phone-tool"), (self) => {
    giveWhereOn(self, PhoneKind, PHONE_SWITCHES, askPhone(self.registry(SessionHarness)), { description: DESCRIPTION, instructions: INSTRUCTIONS, seed: PHONE_NAME });
  });
}

/** Gives a session's agents `tool`, the one switch of `Kind`, while it is on there. */
export function giveWhereOn(
  self: FacetSelf,
  Kind: typeof PhoneKind | typeof NoticesKind,
  names: readonly [string],
  tool: Parameters<typeof switchedTools>[2][number],
  words: { readonly description: string; readonly instructions: string; readonly seed: string },
): void {
  const all = allOff(names);
  switchesTools(self, Kind, { ...words, names });
  // Not Roam's `switchedTools`: where no switch is in effect it leaves the kind's own tools, and so a line, in the prompt.
  thingHarness(self, Kind as typeof PhoneKind, (things) => {
    const nearest = things.at(-1);
    const use = nearest && withTicks(nearest.ref, "use");
    const off: readonly string[] = use?.disabled.value ?? all;
    return {
      tools: off.includes(names[0]) ? [] : [tool],
      ...managedPart(off),
      ...(use ? { again: againWhen([use.disabled], (now: readonly string[]) => all.filter((name) => now.includes(name)).join()) } : {}),
    };
  });
}
