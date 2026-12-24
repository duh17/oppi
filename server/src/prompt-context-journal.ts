import type {
  InlineExtension,
  SessionManager as PiSessionManager,
} from "@earendil-works/pi-coding-agent";

import { extractText } from "./trace.js";
import { promptContextEntry } from "./shared/prompt-context.js";
import type { PromptContextItem } from "./types.js";

/** A message the coordinator sent with the rendered block in its text, waiting for Pi to start it. */
type PromptContextPlacement = {
  /** The model text, block included. */
  text: string;
  /** Where the typed text starts in `text`. */
  textOffset: number;
  items: readonly PromptContextItem[];
};

/** Newer placements after this one drop the oldest: a message that never starts is no message. */
const MAX_PENDING_PLACEMENTS = 32;

type PromptContextJournalSessionManager = Pick<PiSessionManager, "appendCustomEntry">;

/**
 * The classic session's own record of the messages it sent with places from panes (see
 * `prompt-context.ts`). The coordinator queues each message when it sends it and Pi starts the
 * user message later — right away, or after a long run when the message was queued — so the
 * record is written at `message_start`, not at send. Pi persists the user message at
 * `message_end`, after this hook, so the record is its parent and comes first in the file;
 * `selectPageEntries` keeps a record whose message a history page ends on, since the record
 * draws no row and so never counts towards the page.
 *
 * A message Pi never starts (a withdrawn or refused queue item) leaves its placement behind,
 * claimed by nothing; the oldest is dropped past the cap.
 */
export class PromptContextJournal {
  private pending: PromptContextPlacement[] = [];

  constructor(private readonly sessionManager: PromptContextJournalSessionManager) {}

  /** Remembers `placement` until Pi starts the user message it belongs to. */
  place(placement: PromptContextPlacement): void {
    this.pending.push(placement);
    if (this.pending.length > MAX_PENDING_PLACEMENTS) this.pending.shift();
  }

  /**
   * Writes the record of the user message Pi started, if it is one the coordinator sent with
   * places. `content` is the message's content: the model text, or its blocks when it carried
   * images.
   */
  noteMessageStart(content: unknown): void {
    const text = extractText(content, { includeMediaDataURIs: false });
    const index = this.pending.findIndex((placement) => placement.text === text);
    if (index < 0) return;
    const [placement] = this.pending.splice(index, 1);
    if (!placement) return;
    const entry = promptContextEntry(placement, placement.items);
    this.sessionManager.appendCustomEntry(entry.customType, entry.data);
  }
}

/** The Pi hook that hands each started user message to `journal`. */
export function createPromptContextJournalExtension(
  journal: PromptContextJournal,
): InlineExtension {
  return {
    name: "oppi-prompt-context-journal",
    factory: (pi) => {
      // Before Pi persists the message (at `message_end`) and before subscribers see it, so the
      // record is on disk in the same file when either reads it.
      pi.on("message_start", (event) => {
        if (event.message.role === "user") journal.noteMessageStart(event.message.content);
      });
    },
  };
}
