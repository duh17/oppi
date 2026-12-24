// Pure transcript metadata: safe to import without loading the Durable runtime.
import type { JsonValue } from "@earendil-works/chord/json";
import { validateIconChoice } from "./icon-choice.js";
import type { IconChoice } from "./types/icon.js";
import type { MessageOrigin } from "./types/protocol.js";

export type { MessageOrigin };

/**
 * Entry kind an input from another agent session or a chat view is placed as, instead of `pi.user`
 * (pi-durable `InputEntry`). Its model message is still the plain user message; the entry data
 * says who sent it, so the transcript shows it as that sender's message.
 */
export const AGENT_MESSAGE_ENTRY_KIND = "oppi.agent-message";

type SessionOrigin = Extract<MessageOrigin, { kind: "session" }>;

/** What an agent message entry stores. */
export type AgentMessageData = {
  origin: MessageOrigin;
  /** UTF-16 offset where the displayed text starts: the model-only header before it is hidden. */
  textOffset?: number;
};

/** The model-only header prefixed to a message sent from a chat view, hidden by `textOffset`. */
export function viewMessageHeader(name: string): string {
  return `From the ${name} view:\n\n`;
}

/** The pi-durable `InputEntry` an input from `origin` is placed as. */
export function agentMessageEntry(
  origin: MessageOrigin,
  textOffset?: number,
): { kind: string; data: { [key: string]: JsonValue } } {
  if (origin.kind === "view") {
    const { kind, sessionId, name, intent, view, source, icon } = origin;
    return {
      kind: AGENT_MESSAGE_ENTRY_KIND,
      data: {
        origin: {
          kind,
          sessionId,
          intent,
          view,
          ...(name ? { name } : {}),
          ...(source ? { source, ...(icon ? { icon } : {}) } : {}),
        },
        ...(textOffset ? { textOffset } : {}),
      },
    };
  }
  const { kind, sessionId, name, intent, outcome } = origin;
  return {
    kind: AGENT_MESSAGE_ENTRY_KIND,
    data: {
      origin: {
        kind,
        sessionId,
        intent,
        ...(name ? { name } : {}),
        ...(outcome ? { outcome } : {}),
      },
      ...(textOffset ? { textOffset } : {}),
    },
  };
}

/** The `entry` of a submission `sender` sends as `intent`; none without a sender. */
export function sentBy(
  sender: { sessionId: string; name?: string } | undefined,
  intent: SessionOrigin["intent"],
  textOffset?: number,
  outcome?: SessionOrigin["outcome"],
): { entry?: ReturnType<typeof agentMessageEntry> } {
  return sender
    ? {
        entry: agentMessageEntry(
          { kind: "session", ...sender, intent, ...(outcome ? { outcome } : {}) },
          textOffset,
        ),
      }
    : {};
}

const INTENTS = new Set<SessionOrigin["intent"]>(["task", "report", "message"]);
const OUTCOMES = new Set<NonNullable<SessionOrigin["outcome"]>>(["done", "failed"]);

function iconOf(value: unknown): { icon?: IconChoice } {
  try {
    return { icon: validateIconChoice(value) };
  } catch {
    return {};
  }
}

/** The origin of an entry, if it is a well-formed agent message. */
export function agentMessageOrigin(
  kind: string | undefined,
  data: unknown,
): AgentMessageData | undefined {
  if (kind !== AGENT_MESSAGE_ENTRY_KIND || !data || typeof data !== "object") return undefined;
  const { origin, textOffset } = data as Record<string, unknown>;
  if (!origin || typeof origin !== "object") return undefined;
  const {
    kind: originKind,
    sessionId,
    name,
    intent,
    outcome,
    view,
    source,
    icon,
  } = origin as Record<string, unknown>;
  if (typeof sessionId !== "string" || !sessionId) return undefined;
  const offset =
    Number.isSafeInteger(textOffset) && (textOffset as number) > 0
      ? { textOffset: textOffset as number }
      : {};
  const displayName = typeof name === "string" && name ? { name: name.slice(0, 200) } : {};
  if (originKind === "session") {
    if (typeof intent !== "string" || !INTENTS.has(intent as SessionOrigin["intent"]))
      return undefined;
    return {
      origin: {
        kind: "session",
        sessionId,
        ...displayName,
        intent: intent as SessionOrigin["intent"],
        ...(OUTCOMES.has(outcome as NonNullable<SessionOrigin["outcome"]>)
          ? { outcome: outcome as NonNullable<SessionOrigin["outcome"]> }
          : {}),
      },
      ...offset,
    };
  }
  if (originKind === "view") {
    if (intent !== "message") return undefined;
    if (typeof view !== "string" || !view) return undefined;
    return {
      origin: {
        kind: "view",
        sessionId,
        ...displayName,
        intent: "message",
        view: view.slice(0, 200),
        ...(typeof source === "string" && source
          ? { source: source.slice(0, 200), ...iconOf(icon) }
          : {}),
      },
      ...offset,
    };
  }
  return undefined;
}

/** Displayed text of an agent message: the model text after its header. */
export function agentMessageText(text: string, data: AgentMessageData): string {
  const offset = data.textOffset ?? 0;
  if (offset <= 0 || offset > text.length) return text;
  const body = text.slice(offset).trimStart();
  return body || text;
}
