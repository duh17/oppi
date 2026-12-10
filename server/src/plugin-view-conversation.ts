import type { Context } from "@earendil-works/chord/context";
import type {
  CommitOptions,
  ConversationId,
  DocumentReader,
  Harness,
  InputSubmissionDraft,
  Tx,
} from "@earendil-works/pi-durable";
import { agentMessageEntry, viewMessageHeader } from "../plugins/subagents/agent-message.js";
import { oppiHost } from "./durable-extension-api.js";
import type { MessageOrigin } from "./types/protocol.js";

/** What a view action sends to its chat's agent through `ViewConversation.submit`. */
export interface ViewSubmitDraft {
  /** The message text shown in the chat and sent to the model (after the view's header). */
  readonly text: string;
  /**
   * Caller-chosen idempotency key: submitting again with the same id never sends twice.
   */
  readonly requestId: string;
}

/** Calling view identity stamped by the server onto messages sent through `ViewConversation.submit`. */
export interface ViewSubmitSender {
  /** The view's id (e.g. `"acme.work"`). */
  readonly id: string;
  /** The view's display title (e.g. `"Work"`). */
  readonly title: string;
  /** The chat's Oppi session id. */
  readonly sessionId: string;
}

/**
 * A durable session's conversation, as a tool's `api` offers it: its documents to read, commits
 * on it, and a view-origin message submission. A view's `load` and actions run outside any tool
 * call, so this is how they read and change the plugin's own durable state and message the agent.
 */
export interface ViewConversation extends DocumentReader {
  readonly conversationId: ConversationId;
  /** One atomic commit, as `api.commit` in a tool: stored before it resolves, or not at all. */
  commit<T>(
    change: (tx: Tx) => T | Promise<T>,
    context: Context,
    options?: CommitOptions,
  ): Promise<T>;
  /**
   * Send a user-role message to this chat's agent from the calling view, waking the session if it
   * is stopped and queuing as a follow-up while busy. The server stamps the view's origin and
   * hides a model-only header behind `textOffset`; a plugin cannot set an origin or make the
   * message read as typed by the person. A retry with the same `requestId` never sends twice.
   */
  submit(draft: ViewSubmitDraft, context: Context): Promise<void>;
}

const senderBinders = new WeakMap<
  ViewConversation,
  (sender: ViewSubmitSender) => ViewConversation
>();

/** Bind a calling view's identity onto a `ViewConversation` created by `heldConversation`. */
export function bindViewSender(
  conversation: ViewConversation,
  sender: ViewSubmitSender,
): ViewConversation {
  const bind = senderBinders.get(conversation);
  return bind ? bind(sender) : conversation;
}

/**
 * Conversation `id` as a `ViewConversation`, outside any tool call. `held` runs each read, commit,
 * and submit against the Harness that holds the conversation's store, for as long as that step runs.
 */
export function heldConversation(
  id: ConversationId,
  held: <T>(run: (harness: Harness) => Promise<T>) => Promise<T>,
  sender?: ViewSubmitSender,
): ViewConversation {
  const conversation: ViewConversation = {
    conversationId: id,
    // Both reads are overloaded, so they forward their arguments as they came.
    snapshot: ((...args: unknown[]) =>
      held((harness) =>
        (harness.snapshot as (...read: unknown[]) => Promise<unknown>)(...args),
      )) as ViewConversation["snapshot"],
    snapshotAsOf: ((...args: unknown[]) =>
      held((harness) =>
        (harness.snapshotAsOf as (...read: unknown[]) => Promise<unknown>)(...args),
      )) as ViewConversation["snapshotAsOf"],
    commit: (change, context, options) =>
      held(async (harness) => {
        const handle = await harness.conversation(id, context);
        if (!handle) throw new Error(`This chat's conversation ${id} is missing.`);
        return handle.commit(change, context, options);
      }),
    submit: async (draft, context) => {
      if (!sender) throw new Error("ViewConversation.submit can only be called from a chat view.");
      if (!draft || typeof draft !== "object")
        throw new Error("View message draft must be an object.");
      const { text, requestId } = draft;
      if (typeof text !== "string" || !text.trim())
        throw new Error("View message text must not be empty.");
      if (typeof requestId !== "string" || !requestId.trim())
        throw new Error("View message requestId must not be empty.");
      const header = viewMessageHeader(sender.title);
      const origin: MessageOrigin = {
        kind: "view",
        sessionId: sender.sessionId,
        name: sender.title,
        intent: "message",
        view: sender.id,
      };
      // Only `text` and `requestId` come from the plugin; origin, header, and queue policy are
      // always server-stamped so a plugin cannot forge an origin or a person's bubble.
      const submission: InputSubmissionDraft = {
        type: "input",
        content: `${header}${text}`,
        whenBusy: "followUp",
        onAbort: "keep",
        requestId: `oppi-view:${sender.id}:${requestId}`,
        entry: agentMessageEntry(origin, header.length),
      };
      const admit = (): Promise<void> =>
        held(async (harness) => {
          const handle = await harness.conversation(id, context);
          if (!handle) throw new Error(`This chat's conversation ${id} is missing.`);
          await handle.submit(submission, context);
        });
      const woken = await oppiHost().wakeSession(conversation, admit, context);
      if (woken === undefined)
        throw new Error(`Could not wake session ${sender.sessionId}: session is not bound.`);
      if ("failed" in woken) throw new Error(`Could not wake the session: ${woken.failed}`);
    },
  };
  if (!sender) senderBinders.set(conversation, (next) => heldConversation(id, held, next));
  return conversation;
}
