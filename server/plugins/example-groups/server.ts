/**
 * Example plugin: places kept in groups, on a sidebar page and as a chat view.
 *
 * It shows what a view page can compose: a switcher of segments (All, Work, Reading), each group
 * a section with its own layout (tiles or rows) and a header menu (Rename…, Layout ▸, Move Up,
 * Move Down, Delete Group), a place's context menu with Move to ▸ each group, Edit to drag places
 * within and between groups, and groups that fold (the app remembers the fold on each device).
 *
 * Its state is one server document (`defineServerDoc`): shared by both views and every device,
 * kept in the server's data folder, redrawn on every open page when it changes. In a chat the
 * page leads with that chat itself, drawn as its session card.
 *
 * It is not built in: copy the folder to `~/.pi/agent/plugins/example-groups/` and run
 * `oppi extensions reload`. See README.md.
 */
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

import {
  chat,
  defineServerDoc,
  definePlugin,
  defineView,
  sidebar,
  ViewError,
  type ServerDocSnapshot,
  type View,
  type ViewAction,
  type ViewAt,
  type ViewItemRow,
  type ViewMenuEntry,
  type ViewPage,
  type ViewPlacement,
  type ViewSection,
} from "oppi/v1";

interface Place {
  id: string;
  title: string;
  link: string;
  /** Its group's id; null in the section without a header. */
  group: string | null;
}

interface Group {
  id: string;
  name: string;
  layout: "tiles" | "rows";
  /** Whether the group opens folded on a device that has not folded or unfolded it. */
  collapsed?: boolean;
}

interface Segment {
  id: string;
  name: string;
  groups: string[];
}

interface Groups {
  places: Place[];
  groups: Group[];
  segments: Segment[];
}

/** The places without a group, first and without a header. */
const UNGROUPED = "ungrouped";

/** A host file link, for a file of this plugin's under the home folder (where a pin may point). */
function hostFile(name: string): string | undefined {
  const path = join(dirname(fileURLToPath(import.meta.url)), name);
  const home = homedir();
  if (!path.startsWith(`${home}/`)) return undefined;
  return `oppi://file?host=1&path=${encodeURIComponent(`~${path.slice(home.length)}`).replaceAll("%2F", "/")}`;
}

const web = (url: string): string => `oppi://browser?url=${url}`;

/** What a new server starts with: three groups, two segments, and a few places. */
function initial(): Groups {
  const files = [
    { id: "p-readme", title: "README", file: "README.md" },
    { id: "p-server", title: "server.ts", file: "server.ts" },
  ].flatMap(({ id, title, file }): Place[] => {
    const link = hostFile(file);
    return link ? [{ id, title, link, group: "g-code" }] : [];
  });
  return {
    groups: [
      { id: "g-docs", name: "Docs", layout: "tiles" },
      { id: "g-reading", name: "Reading", layout: "rows" },
      { id: "g-code", name: "Code", layout: "tiles", collapsed: true },
    ],
    segments: [
      { id: "s-work", name: "Work", groups: ["g-docs", "g-code"] },
      { id: "s-reading", name: "Reading", groups: ["g-reading"] },
    ],
    places: [
      { id: "p-example", title: "Example Domain", link: web("https://example.com/"), group: null },
      {
        id: "p-hig",
        title: "Segmented controls",
        link: web(
          "https://developer.apple.com/design/human-interface-guidelines/segmented-controls",
        ),
        group: "g-docs",
      },
      {
        id: "p-collection",
        title: "UICollectionView",
        link: web("https://developer.apple.com/documentation/uikit/uicollectionview"),
        group: "g-docs",
      },
      {
        id: "p-swift",
        title: "Swift.org",
        link: web("https://www.swift.org/"),
        group: "g-reading",
      },
      {
        id: "p-oppi",
        title: "Oppi on GitHub",
        link: web("https://github.com/duh17/oppi"),
        group: "g-reading",
      },
      ...files,
    ],
  };
}

const store = defineServerDoc<Groups>({
  kind: "example.groups",
  version: 1,
  scope: "server",
  initial,
  check: (value) =>
    typeof value === "object" &&
    value !== null &&
    ["places", "groups", "segments"].every((key) =>
      Array.isArray((value as Record<string, unknown>)[key]),
    ),
});

/** The segment a page shows: `segment/<id>`, or every group on `list`. */
function segmentOf(state: Groups, page: string): Segment | null | undefined {
  if (page === "list") return null;
  const [kind, id] = page.split("/");
  return kind === "segment" ? state.segments.find((segment) => segment.id === id) : undefined;
}

/** A place as an item: a tile or a row, its menu moving it, its swipe removing it. */
function placeItem(place: Place, state: Groups): ViewItemRow {
  const move: ViewMenuEntry = {
    title: "Move to",
    symbol: "arrow.up.right",
    children: [
      ...state.groups.map((group) => ({
        id: "move",
        title: group.name,
        values: { group: group.id },
        checked: place.group === group.id,
      })),
      { id: "move", title: "No Group", values: { group: "" }, checked: place.group === null },
    ],
  };
  const host = place.link.startsWith("oppi://browser?url=")
    ? new URL(place.link.slice("oppi://browser?url=".length)).host
    : undefined;
  return {
    kind: "item",
    id: place.id,
    title: place.title,
    ...(host ? { subtitle: host } : {}),
    symbol: host ? "globe" : "doc.text",
    link: place.link,
    actions: [{ id: "remove" }],
    menu: [move, { inline: true, children: [{ id: "remove" }] }],
  };
}

/** A group's header menu: Rename…, Layout ▸, Move Up and Down where it can, Delete Group. */
function groupMenu(group: Group, index: number, count: number): ViewMenuEntry[] {
  return [
    { title: "Rename…", present: `rename/${group.id}` },
    {
      title: "Layout",
      symbol: "list.bullet",
      children: [
        {
          id: "layout",
          title: "Tiles",
          values: { layout: "tiles" },
          checked: group.layout === "tiles",
        },
        {
          id: "layout",
          title: "Rows",
          values: { layout: "rows" },
          checked: group.layout === "rows",
        },
      ],
    },
    {
      inline: true,
      children: [
        ...(index > 0
          ? [{ id: "moveGroup", title: "Move Up", symbol: "arrow.up.circle", values: { by: "up" } }]
          : []),
        ...(index < count - 1
          ? [
              {
                id: "moveGroup",
                title: "Move Down",
                symbol: "arrow.down.circle",
                values: { by: "down" },
              },
            ]
          : []),
        { id: "deleteGroup" },
      ],
    },
  ];
}

/** The page: `list` (All), `segment/<id>`, or the form `rename/<group>`. */
function page({ value: state }: ServerDocSnapshot<Groups>, at: ViewAt): ViewPage | undefined {
  const [kind, id] = at.page.split("/");
  if (kind === "rename") {
    const group = state.groups.find((candidate) => candidate.id === id);
    if (!group) return undefined;
    return {
      title: "Rename Group",
      sections: [
        { id: "name", rows: [{ kind: "field", id: "name", label: "Name", value: group.name }] },
      ],
      submit: { title: "Save", action: "rename", requires: ["name"] },
    };
  }
  const segment = segmentOf(state, at.page);
  if (segment === undefined) return undefined;
  const shown = state.groups.filter((group) => !segment || segment.groups.includes(group.id));
  const sections: ViewSection[] = [];
  if (at.target.scope === "session")
    sections.push({
      id: "this-chat",
      layout: "tiles",
      rows: [
        {
          kind: "item",
          id: "this-chat.session",
          title: "This chat",
          link: `oppi://session/${encodeURIComponent(at.target.sessionId)}`,
        },
      ],
    });
  const ungrouped = state.places.filter((place) => place.group === null);
  if (!segment && ungrouped.length > 0)
    sections.push({
      id: UNGROUPED,
      layout: "tiles",
      reorderable: true,
      rows: ungrouped.map((place) => placeItem(place, state)),
    });
  shown.forEach((group) => {
    const places = state.places.filter((place) => place.group === group.id);
    sections.push({
      id: group.id,
      header: group.name,
      layout: group.layout,
      reorderable: true,
      ...(group.collapsed ? { collapsed: true } : {}),
      menu: groupMenu(group, state.groups.indexOf(group), state.groups.length),
      rows: places.map((place) => placeItem(place, state)),
      ...(places.length === 0 ? { footer: "No places. In Edit, drag one here." } : {}),
    });
  });
  const count = state.places.length;
  return {
    title: "Groups",
    summary: { title: "Groups", symbol: "folder", status: { text: `${count} places` } },
    ...(state.segments.length > 0
      ? {
          switcher: {
            id: "segment",
            options: [
              { id: "all", title: "All", page: "list" },
              ...state.segments.map((candidate) => ({
                id: candidate.id,
                title: candidate.name,
                page: `segment/${candidate.id}`,
              })),
            ],
            selected: segment ? segment.id : "all",
          },
        }
      : {}),
    edit: { action: "reorder" },
    sections,
  };
}

/** Changes the store; a change it refuses is worded for the person. */
function change(edit: (state: Groups) => void): void {
  store.update((state) => {
    edit(state);
  });
}

const groupOf = (state: Groups, id: string | undefined): Group => {
  const group = state.groups.find((candidate) => candidate.id === id);
  if (!group) throw new ViewError("That group is gone.");
  return group;
};

// Every action a place's menu or swipe, or a group's header menu, offers is an entry's: it runs
// only with the values an entry on the page the person holds carries.
const actions: Record<string, ViewAction<ServerDocSnapshot<Groups>>> = {
  move: {
    title: "Move",
    entry: true,
    run: ({ row, values }) =>
      change((state) => {
        const place = state.places.find((candidate) => candidate.id === row);
        if (!place) throw new ViewError("That place is gone.");
        const group = String(values.group ?? "");
        place.group = group === "" ? null : groupOf(state, group).id;
        // Last in the group it moved to.
        state.places = [...state.places.filter((candidate) => candidate !== place), place];
      }),
  },
  remove: {
    title: "Remove",
    symbol: "trash",
    role: "destructive",
    entry: true,
    run: ({ row }) =>
      change((state) => {
        state.places = state.places.filter((place) => place.id !== row);
      }),
  },
  layout: {
    title: "Layout",
    entry: true,
    run: ({ section, values }) =>
      change((state) => {
        groupOf(state, section).layout = values.layout === "rows" ? "rows" : "tiles";
      }),
  },
  moveGroup: {
    title: "Move",
    entry: true,
    run: ({ section, values }) =>
      change((state) => {
        const from = state.groups.indexOf(groupOf(state, section));
        const to = from + (values.by === "up" ? -1 : 1);
        if (to < 0 || to >= state.groups.length) return;
        const [group] = state.groups.splice(from, 1);
        state.groups.splice(to, 0, group as Group);
      }),
  },
  deleteGroup: {
    title: "Delete Group",
    symbol: "trash",
    role: "destructive",
    confirm: {
      title: "Delete this group?",
      message: "Its places move to the top, without a group.",
      button: "Delete Group",
    },
    entry: true,
    run: ({ section }) =>
      change((state) => {
        const group = groupOf(state, section);
        state.groups = state.groups.filter((candidate) => candidate !== group);
        for (const segment of state.segments)
          segment.groups = segment.groups.filter((id) => id !== group.id);
        for (const place of state.places) if (place.group === group.id) place.group = null;
      }),
  },
  rename: {
    title: "Save",
    pending: "Saving…",
    run: ({ values }, { at }) => {
      const name = String(values.name ?? "").trim();
      if (!name || name.length > 40) throw new ViewError("A name has 1 to 40 characters.");
      change((state) => {
        groupOf(state, at.page.split("/")[1]).name = name;
      });
      return { nav: { kind: "pop" } };
    },
  },
  // Edit's Done: each listed section's places, in order, in that section's group.
  reorder: {
    title: "Done",
    run: ({ order }) =>
      change((state) => {
        const byId = new Map(state.places.map((place) => [place.id, place]));
        const moved: Place[] = [];
        for (const { section, items } of order ?? []) {
          const group = section === UNGROUPED ? null : groupOf(state, section).id;
          for (const id of items) {
            const place = byId.get(id);
            if (!place) continue;
            place.group = group;
            moved.push(place);
          }
        }
        const listed = new Set(moved);
        state.places = [...state.places.filter((place) => !listed.has(place)), ...moved];
      }),
  },
};

/** The same page in two places: the sidebar, and a pill by every durable chat's composer. */
function groupsView(id: string, placement: ViewPlacement): View<ServerDocSnapshot<Groups>> {
  return defineView<ServerDocSnapshot<Groups>>({
    id,
    title: "Groups",
    icon: "folder",
    placement,
    load: ({ page: path }) => {
      const read = store.read();
      return path === "list" || path.startsWith("segment/") || path.startsWith("rename/")
        ? read
        : undefined;
    },
    page,
    actions,
    // Any change, from either view, the CLI or another device, draws every open page again.
    watch: (_at, changed) => store.watch(changed),
  });
}

export const groups = groupsView("example-groups", sidebar({ order: 60 }));
export const groupsInChat = groupsView(
  "example-groups.chat",
  chat({ opens: "pane", pinnable: true }),
);

export default definePlugin({ views: [groups, groupsInChat], serverDocs: [store] });
