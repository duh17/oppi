// What other agents and plugins send into a chat, as an Oppi server places it: the app draws its card for it, with the
// sender, what it is and the text. And the calls by which this chat's agent writes to others, named as Oppi's own are.

import { type Ctx, until, withTicks } from "@earendil-works/pi-roam/v1";
import { drawnInput, type InputAuthor, inputAuthor, saidParts } from "@earendil-works/pi-roam/v1/harness";
import { agentMessageEntry, type Entry, type JsonRecord, type MessageOrigin, MobileRendererRegistry } from "../core/oppi.js";
import { saidByPlugin } from "./cards.ts";
import { nameOf, type SenderNames } from "./plugin-senders.ts";
import { allowed, type OpenSession } from "./session.ts";

/** What the messages between a session's own agents don't say themselves. */
export type OwnAgents = {
  /** The session's name: its main agent signs as "main". */
  readonly main?: string;
  /** In a subagent's chat, the entry with the task it was started with. */
  readonly task?: number | undefined;
};
export const NO_ONE_KNOWN: OwnAgents = {};

/** Entries at a conversation's start among which its task is looked for. */
export const FIRST = 20;
/** The task among `entries`, a subagent's first: the main agent writes to subagents alone, and that before all else. */
export const taskIn = (entries: readonly Entry[]): number | undefined =>
  entries.find((entry) => {
    const author = inputAuthor(entry);
    return author?.kind === "conversation" && author.main;
  })?.id;

/** What chat `open` is told of its session's agents. */
export async function ownAgents(open: OpenSession, ctx: Ctx): Promise<OwnAgents> {
  const main = open.sessionName;
  if (open.subagentName === undefined) return { main };
  // A fork starts with the main agent's chat up to there.
  const forkedAt = (await until(open.agent.settings, () => true, ctx)).rows.find(({ conversation }) => conversation === open.conversation)?.forkedAt ?? 0;
  const { items } = await allowed(withTicks(open.feed, "read"), "read it").entries({ minEntry: (forkedAt + 1) as never, order: "ascending", limit: FIRST }, ctx);
  return { main, task: taskIn(items as Entry[]) };
}

/** The sender of entry `id` of chat `chat`, by the author stored with it alone; undefined for a person or a plugin. */
function originOf(author: InputAuthor, id: number, chat: string, own: OwnAgents): MessageOrigin | undefined {
  const session = chat.split(".")[0]!;
  switch (author.kind) {
    case "agent":
      return { kind: "session", sessionId: author.session, name: author.name, intent: "message" };
    case "subagent": {
      // Of one that was stopped, its text says so, and by whom.
      const outcome = { answered: "done", failed: "failed", stopped: undefined } as const;
      const ended = outcome[author.outcome];
      return { kind: "session", sessionId: `${session}.${author.conversation}`, name: author.name, intent: "report", ...(ended ? { outcome: ended } : {}) };
    }
    case "conversation":
      return author.main
        ? { kind: "session", sessionId: session, name: own.main ?? author.name, intent: id === own.task ? "task" : "message" }
        : { kind: "session", sessionId: `${session}.${author.conversation}`, name: author.name, intent: "message" };
    default:
      return undefined;
  }
}

/** Entry `entry` of chat `chat` as Oppi's server places another agent's message, without Roam's sender block; undefined for any other. */
export function sentByAgent(entry: Entry, chat: string, own: OwnAgents): Entry | undefined {
  const author = drawnInput(entry) === undefined ? inputAuthor(entry) : undefined;
  const origin = author && originOf(author, entry.id, chat, own);
  const message = entry.model?.[0];
  if (origin === undefined || message === undefined) return undefined;
  const content = saidParts(message.content as readonly JsonRecord[], entry);
  return { id: entry.id, ...agentMessageEntry(origin), model: [{ role: "user", timestamp: message.timestamp, content }] };
}

/**
 * Entry `entry` of chat `chat` in the same form when a plugin sent it for no person, by the author Roam stored; undefined
 * for any other. It says whose plugin it is beside any name, and leads nowhere: to today's app, as a view of this chat's.
 */
export function sentByPlugin(entry: Entry, chat: string, names: SenderNames | undefined): Entry | undefined {
  const said = saidByPlugin(entry);
  if (said === undefined) return undefined;
  const { plugin, name, text } = said;
  const source = names?.sourceOf(plugin) ?? plugin;
  const given = names?.given(entry.id);
  const icon = given?.symbol === undefined ? {} : { icon: { kind: "symbol", name: given.symbol } as const };
  const origin: MessageOrigin = { kind: "view", sessionId: chat, name: given?.name ?? nameOf(name) ?? source, intent: "message", view: plugin, source, ...icon };
  return { id: entry.id, ...agentMessageEntry(origin), model: [{ role: "user", timestamp: entry.model?.[0]?.timestamp, content: [{ type: "text", text }] }] };
}

/** Roam's tools that write to other agents, by what precedes the verb in their names, and what the app calls them. */
const REACHES: ReadonlyMap<string, string> = new Map([
  ["pi__subagents__tools", "subagent"],
  ["pi__agent_to_agent__messages", "agent to agent"],
]);

/** Oppi's renderers, which also know Roam's tools for other agents. */
export class RoamRenderers extends MobileRendererRegistry {
  override toolDisplay(name: string, definition?: { label?: string }, details?: unknown): unknown {
    const end = name.lastIndexOf("__");
    const group = REACHES.get(name.slice(0, end));
    return group ? { title: name.slice(end + 2), group, icon: "person.2" } : super.toolDisplay(name, definition, details);
  }
}
