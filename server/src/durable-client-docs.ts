/** Which documents of a durable conversation the conversation stream replicates to clients, and how. */
import {
  AgentDoc,
  InboxDoc,
  LiveDoc,
  UsageDoc,
  type ConversationDocToken,
  type JsonObject,
} from "@earendil-works/pi-durable";
import { liveView, queueView, type DocPresenter } from "./shared/durable-conversation-view.js";
import { DurableUIClientDoc } from "./durable-ui.js";

/**
 * Visibility metadata: a conversation document clients replicate. Every other
 * document stays on the server. `view` projects the committed value for clients
 * and must be pure; without it the committed value is sent as is.
 */
export interface ClientDoc<T extends JsonObject> {
  readonly doc: ConversationDocToken<T>;
  readonly client: true;
  /** Part of the live tail: also sent to a `live` mode attach, which gets no entries. */
  readonly live?: true;
  readonly view?: (value: T, presenter: DocPresenter) => object;
}

/** A client document with its value type erased, for iteration. */
export interface ClientDocSpec {
  readonly kind: string;
  readonly live: boolean;
  readonly doc: ConversationDocToken<JsonObject>;
  project(value: JsonObject, presenter: DocPresenter): JsonObject;
}

function clientDoc<T extends JsonObject>(spec: ClientDoc<T>): ClientDocSpec {
  const view = spec.view;
  return {
    kind: spec.doc.definition.kind,
    live: spec.live === true,
    doc: spec.doc as unknown as ConversationDocToken<JsonObject>,
    project: (value, presenter) => (view ? view(value as T, presenter) : value) as JsonObject,
  };
}

/**
 * The documents clients replicate. Pi built-ins Oppi shows (`pi.provider` stays
 * private), then extension documents that declare themselves client-visible.
 */
export const CONVERSATION_CLIENT_DOCS: readonly ClientDocSpec[] = [
  clientDoc({ doc: LiveDoc, client: true, live: true, view: liveView }),
  clientDoc({ doc: InboxDoc, client: true, live: true, view: queueView }),
  clientDoc({ doc: AgentDoc, client: true }),
  clientDoc({ doc: UsageDoc, client: true }),
  clientDoc(DurableUIClientDoc),
];
