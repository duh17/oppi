import type { AgentMessageData } from "../../plugins/subagents/agent-message.js";

const ATTRIBUTED_PREFIX_RE = /^This is a message from session \S+:\s*/;
const ATTRIBUTED_HEADER_RE = /^This is a message from session (\S+):\s*/;
const BARE_PREFIX_RE = /^This is a message:\s*/;

export function attributeManagedSessionMessage(text: string, callerSessionId?: string): string {
  if (!callerSessionId) return text;
  return `This is a message from session ${callerSessionId}: ${stripManagedSessionMessagePrefix(text)}`;
}

/** The session a managed message says it comes from (`attributeManagedSessionMessage`). */
export function managedSessionMessageCaller(text: string): string | undefined {
  return ATTRIBUTED_HEADER_RE.exec(text)?.[1];
}

/**
 * The origin a message `attributeManagedSessionMessage` attributed is stored with, so people see
 * it as that session's message (the agent card) instead of their own. Only for a sender the
 * server knows (`senderName` answers) that is not the target itself. The model keeps the header,
 * which names the session to inspect; people see the text after it (`textOffset`).
 */
export function managedSessionMessageOrigin(
  text: string,
  targetSessionId: string,
  senderName: (sessionId: string) => { name?: string } | undefined,
): AgentMessageData | undefined {
  const header = ATTRIBUTED_HEADER_RE.exec(text);
  const sessionId = header?.[1];
  if (!header || !sessionId || sessionId === targetSessionId) return undefined;
  // An empty body keeps the whole text in view rather than an empty card.
  if (header[0].length >= text.length) return undefined;
  const sender = senderName(sessionId);
  if (!sender) return undefined;
  return {
    origin: {
      kind: "session",
      sessionId,
      ...(sender.name ? { name: sender.name } : {}),
      intent: "message",
    },
    textOffset: header[0].length,
  };
}

function stripManagedSessionMessagePrefix(text: string): string {
  const withoutAttributed = text.replace(ATTRIBUTED_PREFIX_RE, "");
  if (withoutAttributed !== text) return withoutAttributed;
  return text.replace(BARE_PREFIX_RE, "");
}
