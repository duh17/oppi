import type {
  OppiListedPin,
  ViewAt,
  ViewItemAction,
  ViewItemRow,
  ViewMenuEntry,
  ViewPage,
  ViewSection,
} from "oppi/v1";

import { DEFAULT_SECTION, type Group, type NamedPin, type Pinned, type Segment } from "./state.js";

/**
 * Pinned's pages, drawn from the server's pins and the groups and segments kept beside them:
 *
 * - `list` (All): the pins in no group first, without a header, as tiles in the server's order;
 *   then each group under its heading, in its layout, with its menu.
 * - `segment/<id>`: that segment's groups only.
 * - `segments` (Edit Segments), `edit-segment/<id>` and `new-segment`: the segments, one's name and
 *   groups, a new one.
 * - `rename-pin/<pin>`, `new-group[/<pin>]`, `rename-group/<group>`: forms.
 */

export const PINNED_VIEW_ID = "oppi.pinned";

/** What every page draws from: the pins in their order, and the groups and segments as they read. */
export interface PinnedRead {
  readonly pins: readonly OppiListedPin[];
  readonly pinned: Pinned;
}

type Route = OppiListedPin["target"];

const last = (path: string): string => path.split("/").filter(Boolean).at(-1) ?? path;
/** The folders a path's last part sits in, as the app writes a place's location. */
const folders = (path: string): string[] => path.split("/").filter(Boolean).slice(0, -1);
const crumbs = (parts: readonly string[]): string => parts.join(" \u203A ");

/** The target's own name, as the app's pin rows name it (`PaneRoute.placeName`). */
export function ownName(route: Route, names: OppiListedPin["names"]): string {
  switch (route.kind) {
    case "files":
      if ("origin" in route) return route.path === null ? "Home" : last(route.path);
      return route.path === null ? (names.workspace ?? "Workspace") : last(route.path);
    case "file":
      return last(route.path);
    case "session":
      return names.session ?? "Session";
    case "thread":
      return names.session ?? "Thread";
    case "sessions":
      return route.workspace === null ? "All Sessions" : (names.workspace ?? "Sessions");
    case "panel":
      return route.id;
    case "read":
      return route.url;
    case "browser":
      try {
        return new URL(route.url).host || route.url;
      } catch {
        return route.url;
      }
    case "stream":
      return route.name;
    case "thing":
      return "Item";
  }
}

/** Where the target lives, as the app writes it (`PaneRoute.placeLocation`); undefined where its name says. */
export function placeLocation(route: Route, names: OppiListedPin["names"]): string | undefined {
  const workspace = names.workspace ?? "Workspace";
  switch (route.kind) {
    case "files":
      if ("origin" in route)
        return route.path === null ? undefined : crumbs(["Home", ...folders(route.path).slice(1)]);
      return route.path === null ? undefined : crumbs([workspace, ...folders(route.path)]);
    case "file":
      if (route.origin === "host") return crumbs(["Home", ...folders(route.path).slice(1)]);
      if (route.origin === "session")
        return crumbs([names.session ?? "Session", ...folders(route.path)]);
      return crumbs([
        workspace,
        ...(route.worktree === null ? [] : ["Worktree"]),
        ...folders(route.path),
      ]);
    case "panel":
    case "read":
      return names.session;
    case "browser": {
      try {
        const path = new URL(route.url).pathname;
        return path === "" || path === "/" ? undefined : path;
      } catch {
        return undefined;
      }
    }
    default:
      return undefined;
  }
}

/** Why the pin cannot open, in the app's words for its status; undefined while it can. */
function statusWords(pin: OppiListedPin): string | undefined {
  switch (pin.status) {
    case "missing":
      return "Not found";
    case "workspaceMissing":
      return "Workspace removed";
    case "unreadable":
      return pin.target.kind === "files"
        ? "Oppi can\u2019t read this folder"
        : "Oppi can\u2019t read this file";
    default:
      return undefined;
  }
}

/** Gone: its place or its workspace is not there any more (unreadable is there, and opens). */
const isGone = (pin: OppiListedPin): boolean =>
  pin.status === "missing" || pin.status === "workspaceMissing";

/** Whether the pin's place belongs to a session, which a missing pin says was deleted. */
function inSession(route: Route): boolean {
  switch (route.kind) {
    case "session":
    case "thread":
    case "read":
      return true;
    case "panel":
      return route.session !== null;
    case "file":
      return route.origin === "session";
    default:
      return false;
  }
}

/** What a tap on a gone pin asks: remove it, saying what went, as the File Browser's pins ask. */
function removeGone(pin: OppiListedPin): ViewItemAction {
  const message =
    pin.status === "workspaceMissing"
      ? "Its workspace was removed."
      : inSession(pin.target)
        ? "The session was deleted."
        : "It may have been moved, renamed, or deleted.";
  return {
    id: "unpin",
    title: "Remove Pin",
    confirm: {
      title: `\u201C${pinTitle(pin)}\u201D isn\u2019t there anymore`,
      message,
      button: "Remove Pin",
    },
  };
}

/** The pin's name: its label, else its target's own. */
export const pinTitle = (pin: OppiListedPin): string => pin.label || ownName(pin.target, pin.names);

export const namedPins = (pins: readonly OppiListedPin[]): NamedPin[] =>
  pins.map((pin) => ({
    id: pin.id,
    ...(pin.label ? { label: pin.label } : {}),
    title: pinTitle(pin),
  }));

function symbolOf(route: Route): string {
  switch (route.kind) {
    case "session":
    case "thread":
    case "sessions":
      return "bubble.left.and.text.bubble.right";
    case "browser":
      return "globe";
    case "stream":
      return "dot.radiowaves.left.and.right";
    case "panel":
    case "read":
      return "rectangle.righthalf.inset.filled";
    case "files":
      return "folder";
    case "file":
      return "doc.text";
    case "thing":
      return "cube";
  }
}

/** `oppi://` link the pin's route opens as, without a server: the app opens it on this one. */
export function pinLink(route: Route): string {
  const query = (pairs: Record<string, string | null>): string =>
    Object.entries(pairs)
      .filter((pair): pair is [string, string] => pair[1] !== null)
      .map(([key, value]) => `${key}=${encodeURIComponent(value)}`)
      .join("&");
  switch (route.kind) {
    case "session":
    case "thread":
    case "thing":
      return `oppi://${route.kind}/${encodeURIComponent(route.id)}`;
    case "sessions":
      return route.workspace === null
        ? "oppi://sessions"
        : `oppi://sessions?${query({ workspace: route.workspace })}`;
    case "file":
      if (route.origin === "host") return `oppi://file?${query({ host: "1", path: route.path })}`;
      if (route.origin === "session")
        return `oppi://file?${query({ session: route.session, path: route.path })}`;
      return `oppi://file?${query({ workspace: route.workspace, worktree: route.worktree, path: route.path })}`;
    case "files":
      return "origin" in route
        ? `oppi://files?${query({ host: "1", path: route.path })}`
        : `oppi://files?${query({ workspace: route.workspace, path: route.path })}`;
    case "panel":
      return `oppi://panel?${query({ session: route.session, workspace: route.workspace, id: route.id, page: route.page })}`;
    case "read":
      return `oppi://read?${query({ session: route.session, url: route.url })}`;
    case "browser":
      return `oppi://browser?${query({ url: route.url })}`;
    case "stream":
      return `oppi://stream/${encodeURIComponent(route.name)}`;
  }
}

/** A session or thread keeps its own name: it renames in its chat, not here. */
const keepsOwnName = (route: Route): boolean => route.kind === "session" || route.kind === "thread";

/**
 * A pin as an item: a tile (or a row) opening its link, its context menu moving it between groups,
 * renaming and unpinning it, and Unpin its swipe. A tile shows no words of the pin's place but its
 * name: the app reads where it lives and what is in it, as it does for any pin; a row says where.
 * A pin that cannot open says why in both. Without a label, the app may name a web page by its
 * own title. A gone pin draws dimmed, and a tap offers to remove it.
 */
function pinItem(
  pin: OppiListedPin,
  group: Group | undefined,
  pinned: Pinned,
  layout: "tiles" | "rows",
): ViewItemRow {
  const why = statusWords(pin);
  const subtitle = why ?? (layout === "rows" ? placeLocation(pin.target, pin.names) : undefined);
  const move: ViewMenuEntry = {
    title: "Move to Group",
    symbol: "folder",
    children: [
      ...pinned.groups.map((candidate) => ({
        id: "move-to",
        title: candidate.name,
        values: { group: candidate.id },
        checked: candidate.id === group?.id,
      })),
      { id: "move-to", title: "No Group", values: { group: "" }, checked: group === undefined },
      { title: "New Group\u2026", symbol: "folder.badge.plus", present: `new-group/${pin.id}` },
    ],
  };
  return {
    kind: "item",
    id: pin.id,
    title: pinTitle(pin),
    ...(pin.label ? {} : { titleFromLink: true }),
    ...(subtitle ? { subtitle } : {}),
    symbol: symbolOf(pin.target),
    link: pinLink(pin.target),
    ...(pin.home ? { home: pin.home } : {}),
    ...(isGone(pin) ? { gone: true, action: removeGone(pin) } : {}),
    actions: [{ id: "unpin" }],
    menu: [
      move,
      {
        inline: true,
        children: [
          ...(keepsOwnName(pin.target)
            ? []
            : [
                {
                  title: "Rename\u2026",
                  symbol: "character.cursor.ibeam",
                  present: `rename-pin/${pin.id}`,
                },
              ]),
          { id: "unpin" },
        ],
      },
    ],
  };
}

/** Move Up and Move Down, each where it can go: `id`'s entries at `index` of `count`. */
function steps(id: string, index: number, count: number): ViewMenuEntry[] {
  return [
    ...(index > 0
      ? [{ id, title: "Move Up", symbol: "arrow.up.circle", values: { by: "up" } }]
      : []),
    ...(index < count - 1
      ? [{ id, title: "Move Down", symbol: "arrow.down.circle", values: { by: "down" } }]
      : []),
  ];
}

const editSegments: ViewMenuEntry = {
  title: "Edit Segments\u2026",
  symbol: "rectangle.3.group",
  present: "segments",
};

/**
 * A group's heading menu: Rename…, Layout ▸ Tiles / Rows, Move Up and Down where it can, Edit
 * Segments… (segments are sets of groups, so a group's menu is where the first one starts), Delete.
 */
function groupMenu(group: Group, index: number, count: number): ViewMenuEntry[] {
  return [
    {
      title: "Rename\u2026",
      symbol: "character.cursor.ibeam",
      present: `rename-group/${group.id}`,
    },
    {
      title: "Layout",
      symbol: "list.bullet",
      children: (["tiles", "rows"] as const).map((layout) => ({
        id: "layout",
        title: layout === "tiles" ? "Tiles" : "Rows",
        values: { layout },
        checked: group.layout === layout,
      })),
    },
    ...(count > 1 ? [{ inline: true, children: steps("step", index, count) }] : []),
    { inline: true, children: [editSegments] },
    { inline: true, children: [{ id: "delete-group" }] },
  ];
}

/** The segment a page shows: null for All (`list`), undefined for none there is. */
function segmentOf(pinned: Pinned, page: string): Segment | null | undefined {
  if (page === "list") return null;
  const [kind, id, ...rest] = page.split("/");
  return kind === "segment" && rest.length === 0
    ? pinned.segments.find((segment) => segment.id === id)
    : undefined;
}

const groupsIn = (pinned: Pinned, segment: Segment | null): Group[] =>
  segment ? pinned.groups.filter((group) => segment.groups.includes(group.id)) : pinned.groups;

/** All, or one segment: the pins in sections, with Edit and, once there are segments, the switcher. */
function listPage({ pins, pinned }: PinnedRead, segment: Segment | null): ViewPage {
  if (pins.length === 0)
    return {
      title: "Pinned",
      state: {
        kind: "empty",
        title: "Nothing Pinned Yet",
        message:
          "Keep the sessions, files, folders, and web pages you return to here. Touch and hold one and choose Pin, or use Pin in a link\u2019s or a pane\u2019s menu.",
      },
      sections: [],
    };
  const byId = new Map(pins.map((pin) => [pin.id, pin]));
  const grouped = new Set(pinned.groups.flatMap((group) => group.pins));
  const sections: ViewSection[] = [];
  const ungrouped = pins.filter((pin) => !grouped.has(pin.id));
  if (!segment && ungrouped.length > 0)
    sections.push({
      id: DEFAULT_SECTION,
      layout: "tiles",
      reorderable: true,
      rows: ungrouped.map((pin) => pinItem(pin, undefined, pinned, "tiles")),
    });
  const shown = groupsIn(pinned, segment);
  for (const group of shown) {
    const items = group.pins.flatMap((id) => {
      const pin = byId.get(id);
      return pin ? [pinItem(pin, group, pinned, group.layout)] : [];
    });
    sections.push({
      id: group.id,
      header: group.name,
      layout: group.layout,
      reorderable: true,
      menu: groupMenu(group, pinned.groups.indexOf(group), pinned.groups.length),
      rows: items,
      ...(items.length === 0 ? { footer: "No pins" } : {}),
    });
  }
  if (segment && shown.length === 0)
    sections.push({
      id: "no-groups",
      rows: [
        {
          kind: "item",
          id: "no-groups.choose",
          title: "Choose Groups\u2026",
          subtitle: `No groups in ${segment.name} yet.`,
          symbol: "rectangle.3.group",
          push: `edit-segment/${segment.id}`,
        },
      ],
    });
  return {
    title: "Pinned",
    ...(pinned.segments.length > 0
      ? {
          switcher: {
            id: "segment",
            options: [
              { id: "all", title: "All", page: "list" },
              ...pinned.segments.map((candidate) => ({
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

/**
 * Edit Segments: one list of All, each segment with its groups, and Add Segment. A segment's swipe
 * deletes it; its menu moves it up or down, or deletes it.
 */
function segmentsPage({ pinned }: PinnedRead): ViewPage {
  const names = new Map(pinned.groups.map((group) => [group.id, group.name]));
  const count = pinned.segments.length;
  return {
    title: "Edit Segments",
    sections: [
      {
        id: "segments",
        header: "Segments",
        rows: [
          { kind: "value", id: "all", label: "All", value: "Everything" },
          ...pinned.segments.map((segment, index): ViewItemRow => ({
            kind: "item",
            id: segment.id,
            title: segment.name,
            subtitle:
              segment.groups
                .map((id) => names.get(id))
                .filter(Boolean)
                .join(", ") || "No groups",
            push: `edit-segment/${segment.id}`,
            actions: [{ id: "segment-delete" }],
            menu: [
              ...(count > 1
                ? [{ inline: true, children: steps("segment-step", index, count) }]
                : []),
              { inline: true, children: [{ id: "segment-delete" }] },
            ],
          })),
          {
            kind: "item",
            id: "add",
            title: "Add Segment",
            symbol: "plus.circle",
            push: "new-segment",
          },
        ],
        footer:
          "All always comes first and shows every pin, the pins in no group included. With no other segment, the switcher is hidden.",
      },
    ],
  };
}

/** A segment's form: its name and which groups it shows; a new one's has no Delete. */
function segmentForm({ pinned }: PinnedRead, segment: Segment | undefined): ViewPage {
  return {
    title: segment ? segment.name : "New Segment",
    sections: [
      {
        id: "name",
        header: "Name",
        rows: [{ kind: "field", id: "name", placeholder: "Work", value: segment?.name ?? "" }],
      },
      {
        id: "groups",
        header: "Groups in This Segment",
        rows:
          pinned.groups.length > 0
            ? pinned.groups.map((group) => ({
                kind: "toggle" as const,
                id: `group.${group.id}`,
                label: group.name,
                value: segment?.groups.includes(group.id) ?? false,
              }))
            : [
                {
                  kind: "text" as const,
                  id: "groups.none",
                  text: "No groups yet.",
                  style: "footnote" as const,
                },
              ],
        footer: "A group can be in more than one segment. Pins in no group show only in All.",
      },
      ...(segment
        ? [
            {
              id: "delete",
              rows: [
                {
                  kind: "button" as const,
                  id: "delete",
                  action: "segment-remove",
                  title: "Delete Segment",
                  role: "destructive" as const,
                },
              ],
            },
          ]
        : []),
    ],
    submit: segment
      ? { title: "Save", action: "segment-set", requires: ["name"] }
      : { title: "Add", action: "segment-add", requires: ["name"] },
  };
}

/** Pinned's page at `at.page`; undefined for a page there is not (a gone pin's or group's form). */
export function pinnedPage(read: PinnedRead, at: Pick<ViewAt, "page">): ViewPage | undefined {
  const { pins, pinned } = read;
  const [kind, id, ...rest] = at.page.split("/");
  if (rest.length > 0) return undefined;
  switch (kind) {
    case "list":
      return id === undefined ? listPage(read, null) : undefined;
    case "segment": {
      const segment = segmentOf(pinned, at.page);
      return segment ? listPage(read, segment) : undefined;
    }
    case "segments":
      return id === undefined ? segmentsPage(read) : undefined;
    case "new-segment":
      return id === undefined ? segmentForm(read, undefined) : undefined;
    case "edit-segment": {
      const segment = pinned.segments.find((candidate) => candidate.id === id);
      return segment ? segmentForm(read, segment) : undefined;
    }
    case "rename-pin": {
      const pin = pins.find((candidate) => candidate.id === id);
      if (!pin || keepsOwnName(pin.target)) return undefined;
      const own = ownName(pin.target, pin.names);
      return {
        title: "Rename Pin",
        sections: [
          {
            id: "label",
            rows: [
              {
                kind: "field",
                id: "label",
                label: "Name",
                placeholder: own,
                value: pin.label ?? "",
              },
            ],
            footer: `Leave it empty to use the name \u201C${own}\u201D.`,
          },
        ],
        submit: { title: "Rename", action: "pin-rename" },
      };
    }
    case "new-group": {
      const pin = id === undefined ? undefined : pins.find((candidate) => candidate.id === id);
      if (id !== undefined && !pin) return undefined;
      return {
        title: "New Group",
        sections: [
          {
            id: "group",
            rows: [
              { kind: "field", id: "name", label: "Name", placeholder: "Work" },
              {
                kind: "choice",
                id: "layout",
                label: "Layout",
                value: "tiles",
                options: [
                  { value: "tiles", title: "Tiles" },
                  { value: "rows", title: "Rows" },
                ],
              },
            ],
            ...(pin ? { footer: `\u201C${pinTitle(pin)}\u201D moves into it.` } : {}),
          },
        ],
        submit: { title: "Add", action: "group-add", requires: ["name"] },
      };
    }
    case "rename-group": {
      const group = pinned.groups.find((candidate) => candidate.id === id);
      if (!group) return undefined;
      return {
        title: "Rename Group",
        sections: [
          { id: "name", rows: [{ kind: "field", id: "name", label: "Name", value: group.name }] },
        ],
        submit: { title: "Save", action: "group-rename", requires: ["name"] },
      };
    }
    default:
      return undefined;
  }
}

/** Whether `page` is a form, which its own submit closes. */
export const isForm = (page: string): boolean =>
  ["rename-pin", "new-group", "rename-group", "new-segment", "edit-segment"].includes(
    page.split("/")[0] ?? "",
  );
