/**
 * Built-in plugin (off by default): the `fresh_start` tool and `/handoff` slash command, which
 * start a new model context in the same session and conversation. The agent writes a hand-off;
 * pi-durable writes it as a `pi.reset` entry and continues the run in the new context (the tool
 * result's `handoff` control). Children, report-backs, schedules, pins and plugin documents stay
 * keyed on the conversation, so nothing goes stale.
 *
 * A request must never be dropped: the run's inputs that have no answer yet are appended to the
 * hand-off verbatim, whatever the agent wrote. A saved Agent selects it by naming `fresh-start`
 * in its plugins.
 */
import {
  defineCommand,
  defineExtension,
  definePlugin,
  defineTool,
  LiveDoc,
  ResetEntry,
  type ConversationId,
  type EntryId,
  type Tx,
} from "oppi/v1";
import { obj, str } from "oppi/v1/schema";

const HANDOFF_DESCRIPTION =
  "Notes to yourself for the new context: what you are doing and why, decisions made, open " +
  "threads with their session ids or paths, and the next step. The messages of this run not " +
  "answered yet are added after it word for word, so do not copy them.";

const DESCRIPTION =
  "Start fresh: continue this run in a new, empty model context in the same session, carrying " +
  "only your hand-off. Use it when asked to start fresh, or when the context is long or stale " +
  "and a short summary would serve better. Your children, their reports, schedules and pins " +
  "stay with this session.";

/** A user-role input as the model read it: its text, and how many images it carried. */
type Input = { text: string; images: number };

function inputText(content: unknown): Input {
  if (typeof content === "string") return { text: content, images: 0 };
  if (!Array.isArray(content)) return { text: "", images: 0 };
  const texts: string[] = [];
  let images = 0;
  for (const block of content as Array<{ type?: string; text?: string }>) {
    if (block.type === "text" && typeof block.text === "string") texts.push(block.text);
    else if (block.type === "image") images += 1;
  }
  return { text: texts.join("\n"), images };
}

/** Whether the run that began at entry `first` already wrote a reset, a compaction since or not. */
async function runStartedFresh(
  tx: Tx,
  conversationId: ConversationId,
  first: EntryId,
): Promise<boolean> {
  let cursor;
  do {
    const page = await tx.scanEntries({ conversationId, minEntryId: first }, 64, cursor);
    if (page.items.some((entry) => entry.kind === ResetEntry.kind)) return true;
    cursor = page.next;
  } while (cursor !== undefined);
  return false;
}

/**
 * The current run's inputs that have no answer yet, oldest first, as the model read them; none
 * when this run already started fresh, so the carried messages ("start fresh" among them) never
 * start it fresh again in a loop.
 */
async function unansweredInputs(
  tx: Tx,
  conversationId: ConversationId,
): Promise<{ startedFresh: true } | { startedFresh: false; inputs: Input[] }> {
  const run = (await tx.doc(LiveDoc, conversationId)).run;
  if (run?.first !== undefined && (await runStartedFresh(tx, conversationId, run.first)))
    return { startedFresh: true };
  const inputs: Input[] = [];
  for (const id of run?.inputs ?? []) {
    const submission = await tx.submission(id);
    if (submission?.type !== "input" || submission.status !== "placed") continue;
    const message = (await tx.entry(submission.entry))?.model?.[0];
    if (message?.role !== "user") continue;
    const input = inputText(message.content);
    if (input.text.trim() || input.images) inputs.push(input);
  }
  return { startedFresh: false, inputs };
}

/** The hand-off the new context opens with: the agent's notes, then each unanswered input. */
function handoffText(notes: string, inputs: readonly Input[]): string {
  const head = notes.trim();
  if (inputs.length === 0) return head;
  const messages = inputs.map(({ text, images }) => {
    const dropped = images
      ? `\n[${images} image${images === 1 ? "" : "s"} not carried over: ask to see ${images === 1 ? "it" : "them"} again if needed]`
      : "";
    return `<message>\n${text}${dropped}\n</message>`;
  });
  return (
    `${head}\n\n` +
    `You have started fresh. The messages of this run not answered yet follow word for word. ` +
    `What your notes above say is done is done, and so is a request to start fresh: do only ` +
    `what remains, and answer them in this context:\n\n` +
    messages.join("\n\n")
  );
}

const freshStart = defineTool({
  name: "fresh_start",
  description: DESCRIPTION,
  parameters: obj({ handoff: str({ description: HANDOFF_DESCRIPTION }) }),
  // Only the model: pi-durable ignores the hand-off of a nested call, such as a code-mode
  // script's, so the call would report a fresh start that never happens.
  callers: ["model"],
  // A read and a control: running it again after a restart reads the same inputs.
  replay: "safe",
  async execute(args, api, context) {
    const read = await api.commit((tx) => unansweredInputs(tx, api.conversationId), context);
    if (read.startedFresh)
      return {
        output: [
          {
            type: "text",
            text: "This run already started fresh. Answer the messages your hand-off carries instead.",
          },
        ],
        isError: true,
      };
    const { inputs } = read;
    // The hand-off becomes the new context's only user message, which must not be empty.
    if (!args.handoff.trim() && inputs.length === 0)
      return {
        output: [
          {
            type: "text",
            text: "The hand-off is empty and no message waits for an answer: write the notes the new context needs.",
          },
        ],
        isError: true,
      };
    const counted =
      inputs.length === 0
        ? ""
        : ` with ${inputs.length} unanswered message${inputs.length === 1 ? "" : "s"}`;
    return {
      output: [
        {
          type: "text",
          text: `Starting fresh: the new context opens with your hand-off${counted}.`,
        },
      ],
      control: { handoff: handoffText(args.handoff, inputs) },
    };
  },
});

const handoff = defineCommand({
  name: "handoff",
  description: "Start fresh with a hand-off the agent writes",
  prompt(args) {
    const base =
      "Start fresh: write a hand-off for a new context (what you are doing and why, decisions " +
      "made and decisions waiting on the owner, open threads with their session ids or paths, " +
      "and the next step) and call the `fresh_start` tool with it. Do nothing else first. Once " +
      "you have started fresh, this request is done: carry on with the next step.";
    const note = args.trim();
    return note ? `${base}\n\nThe owner adds: ${note}` : base;
  },
});

export const FreshStart = defineExtension({
  name: "fresh-start",
  runtimes: ["host", "sandbox"],
  tools: [freshStart],
  commands: [handoff],
});

/** The plugin. */
export default definePlugin({ extension: FreshStart });
