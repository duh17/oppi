// Who wrote what led to a call, as Roam's harness keeps it with each message in a session's worker.

import type { Context, PersonId, SessionId } from "@earendil-works/pi-roam/v1";
import { conversationId, inputAuthor } from "@earendil-works/pi-roam/v1/harness";
import type { OpenHarness } from "@earendil-works/pi-roam/v1/worker/harness";
import type { Senders } from "./kind.ts";

type Durable = OpenHarness["durable"];
type Conversation = Parameters<Durable["conversation"]>[0];

/**
 * Who wrote the messages of the turn `conversation` is in, or was in before entry `before`: the one that began it and those
 * that came into it. A subagent's turn was begun by another conversation of the session, so that one's turn counts too: the
 * one it is in when the message arrives.
 */
export async function sendersOf(durable: Durable, conversation: Conversation, context: Context): Promise<Senders> {
  const people = new Set<PersonId>();
  const sessions = new Set<SessionId>();
  let plugins = false;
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
          else if (author.kind === "plugin") plugins = true;
          else if (!seen.has(entry.id)) {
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
  return { people: [...people], sessions: [...sessions], plugins };
}
