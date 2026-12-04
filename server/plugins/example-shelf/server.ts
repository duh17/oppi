/**
 * Example plugin: a chat view of tiles that opens what the chat has made.
 *
 * The chat lists the shelf as a pill by the composer ("Shelf · 4 places"). Tapping it opens a
 * pane of tiles, drawn as the Pinned screen draws pins: the files the chat wrote or changed
 * (pictures, PDFs, and documents first) and the subagents it started. A tap on a tile opens the
 * file or the subagent's chat in the pane, with Back to the tiles.
 *
 * It has no tool and no state of its own: everything comes from what the server already records
 * of the chat. After each round of tool calls a hook says the shelf changed, and the chat's pill
 * and any open shelf draw again.
 *
 * It ships off. Turn it on with `oppi extensions enable example-shelf`; see README.md.
 */
import { createHash } from "node:crypto";

import {
  chat,
  defineExtension,
  definePlugin,
  defineView,
  GenerationTask,
  hook,
  oppiHost,
  type Context,
  type ScreenItemRow,
  type ScreenSection,
  type ViewConversation,
} from "oppi/v1";

type Shelf = { files: ScreenItemRow[]; subagents: ScreenItemRow[] };

/** Each group shows its first dozen places. */
const SHOWN = 12;

/** Pictures and PDFs first, then documents, then the rest. */
function rank(path: string): number {
  const extension = path.split(".").pop()?.toLowerCase() ?? "";
  if (["png", "jpg", "jpeg", "gif", "webp", "heic", "bmp", "pdf"].includes(extension)) return 0;
  if (["md", "txt", "html", "csv", "org"].includes(extension)) return 1;
  return 2;
}

/** A query value with its slashes kept, so a path stays readable in the link. */
function query(value: string): string {
  return encodeURIComponent(value).replaceAll("%2F", "/");
}

/**
 * A tile's id: stable while the place is on the shelf, and a plain identifier, which a path or an
 * id may not be. A short hash of the place keeps the id the same as the shelf grows and reorders.
 */
function tileId(kind: string, key: string): string {
  return `${kind}:${createHash("sha256").update(key).digest("hex").slice(0, 16)}`;
}

/** The chat's shelf, read fresh each time. `undefined` while it has made nothing: no pill. */
async function read(conversation: ViewConversation, context: Context): Promise<Shelf | undefined> {
  const activity = await oppiHost().sessionActivity(conversation, context);
  if (!activity) return undefined;
  const session = query(activity.sessionId);

  // Newest first, then by kind: a stable sort keeps the newest first within a kind.
  const files = [...activity.changedFiles]
    .reverse()
    .sort((a, b) => rank(a) - rank(b))
    .map((path): ScreenItemRow => ({
      kind: "item",
      id: tileId("file", path),
      title: path.split("/").pop() || path,
      link: `oppi://file?session=${session}&path=${query(path)}`,
    }));

  // A subagent's tile is its chat's session card.
  const subagents = activity.children.map((child): ScreenItemRow => ({
    kind: "item",
    id: tileId("session", child.id),
    title: child.name || "Subagent",
    link: `oppi://session/${query(child.id)}`,
  }));

  return files.length + subagents.length > 0 ? { files, subagents } : undefined;
}

/** One section of tiles, or nothing when the group is empty. */
function group(id: string, title: string, tiles: ScreenItemRow[]): ScreenSection[] {
  if (tiles.length === 0) return [];
  const header = tiles.length > SHOWN ? `${title} (${SHOWN} of ${tiles.length})` : title;
  return [{ id, header, layout: "tiles", rows: tiles.slice(0, SHOWN) }];
}

export const shelf = defineView<Shelf>({
  id: "example-shelf",
  title: "Shelf",
  icon: "tray",
  // A pill by the composer that opens a pane beside the chat on an iPad. Where the chat has no
  // pane (an iPhone) it opens the drawer, whose "…" menu has Open Full Screen.
  placement: chat({ opens: "pane", size: "regular" }),
  load: ({ target }, _previous, context) =>
    target.scope === "session" ? read(target.conversation, context) : undefined,
  page: ({ files, subagents }) => {
    const count = files.length + subagents.length;
    return {
      title: "Shelf",
      summary: {
        title: "Shelf",
        symbol: "tray",
        status: { text: count === 1 ? "1 place" : `${count} places` },
      },
      sections: [...group("files", "Files", files), ...group("subagents", "Subagents", subagents)],
    };
  },
});

export default definePlugin({
  extension: defineExtension({
    name: "example-shelf",
    runtimes: ["host", "sandbox"],
    hooks: [
      // After each round of tool calls (a file written, a subagent started), this chat's shelf
      // changed: its pill and any open shelf draw again.
      hook(GenerationTask, {
        afterTools: async (_assistant, _results, api) => {
          shelf.changed(api);
        },
      }),
    ],
  }),
  views: [shelf],
});
