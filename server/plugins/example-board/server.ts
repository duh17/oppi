/**
 * Example plugin: a chat view with a pill, a drawer, and a button that saves state.
 *
 * `example_board_add` puts an item on the chat's board. The chat lists the board as a pill by the
 * composer ("Board · 2 open"); tapping it opens a drawer that lists the items, each open one with
 * a Done button. Done marks the item in the plugin's document. The page is drawn from that
 * document whenever someone looks, so the board survives a server restart with nothing to
 * restore.
 *
 * Like every chat view, it needs a durable session: the board is a document of its conversation.
 *
 * It ships off. Turn it on with `oppi extensions enable example-board`; see README.md.
 */
import {
  chat,
  defineDoc,
  defineExtension,
  definePlugin,
  defineTool,
  defineView,
  ViewError,
  type ViewConversation,
  type ViewRow,
  type ViewTarget,
} from "oppi/v1";
import { obj, str } from "oppi/v1/schema";

type Item = { id: string; title: string; done: boolean };
type Board = { items: Item[] };

/**
 * The board. `scope: "conversation"` keeps one board per conversation: each chat, and each
 * subagent it starts, has its own. A conversation document also says what a rewind keeps
 * (`history`) and what a fork starts with (`fork`).
 */
const BoardDoc = defineDoc<Board>({
  kind: "oppi.example.board",
  version: 1,
  scope: "conversation",
  history: "latest",
  fork: "current",
  initial: () => ({ items: [] }),
  checkpointWhen: () => false,
});

/** The page shows the newest items: a section holds at most 200 rows. */
const SHOWN = 50;

/** The chat's conversation: a chat view's target is always its chat. */
function conversationOf(target: ViewTarget): ViewConversation | undefined {
  return target.scope === "session" ? target.conversation : undefined;
}

/** One item: Done when it is, else a Done button that sends the item's id from this page. */
function itemRow(item: Item): ViewRow {
  return {
    kind: "item",
    id: item.id,
    title: item.title,
    ...(item.done
      ? { status: { text: "Done", tone: "success" } }
      : { action: { id: "done", values: { item: item.id } } }),
  };
}

export const board = defineView<Board>({
  id: "example-board",
  title: "Board",
  icon: "list.bullet",
  // A pill by the composer, opening a drawer, whose menu offers Pin.
  placement: chat({ pinnable: true }),
  // No items: no view, so the chat shows no pill.
  load: async ({ target }, _previous, context) => {
    const conversation = conversationOf(target);
    if (!conversation) return undefined;
    const saved = await conversation.snapshot(BoardDoc, conversation.conversationId, context);
    return saved && saved.items.length > 0 ? saved : undefined;
  },
  actions: {
    done: {
      title: "Done",
      pending: "Saving…",
      // A tap runs outside any tool call: commit on the chat's conversation, as a tool commits
      // through `api`. The host then draws the page, and the pill, again.
      run: async ({ values }, { at }, context) => {
        const conversation = conversationOf(at.target);
        if (!conversation) throw new ViewError("This chat has no board.");
        await conversation.commit(async (tx) => {
          const saved = await tx.doc(BoardDoc, conversation.conversationId);
          const item = saved.items.find((candidate) => candidate.id === values.item);
          if (item) item.done = true;
        }, context);
      },
    },
  },
  page: ({ items }) => {
    const open = items.filter((item) => !item.done).length;
    return {
      title: "Board",
      summary: {
        title: "Board",
        status: { text: `${open} open`, tone: open > 0 ? "accent" : "success" },
      },
      sections: [{ id: "items", rows: items.slice(-SHOWN).map(itemRow) }],
    };
  },
});

const add = defineTool({
  name: "example_board_add",
  description: "Add an item to the board of this chat.",
  parameters: obj({ title: str() }),
  async execute(args, api, context) {
    const count = await api.commit(async (tx) => {
      const saved = await tx.doc(BoardDoc, api.conversationId);
      saved.items.push({ id: `item-${saved.items.length + 1}`, title: args.title, done: false });
      return saved.items.length;
    }, context);
    // This chat's board changed: its pill and any open board draw again.
    board.changed(api);
    return {
      output: [{ type: "text", text: `Added "${args.title}". ${count} item(s) on the board.` }],
    };
  },
});

export default definePlugin({
  extension: defineExtension({
    name: "example-board",
    runtimes: ["host", "sandbox"],
    tools: [add],
  }),
  views: [board],
});
