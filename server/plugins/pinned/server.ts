import {
  appPlace,
  defineServerDoc,
  definePlugin,
  defineView,
  oppiHost,
  ViewError,
  type OppiPinsHost,
  type ViewAction,
  type ViewAt,
  type ViewActionInput,
  type ViewActionResult,
} from "oppi/v1";

import { isForm, namedPins, pinnedPage, PINNED_VIEW_ID, type PinnedRead } from "./pages.js";
import {
  addGroup,
  addSegment,
  applyOrder,
  groupNamed,
  initialPinned,
  isPinned,
  layoutOf,
  moveGroup,
  moveSegment,
  normalized,
  pinNamed,
  removeGroup,
  removeSegment,
  renameGroup,
  renameSegment,
  segmentNamed,
  setPinGroup,
  setSegmentGroups,
  stepGroup,
  stepSegment,
  type Group,
  type Pinned,
} from "./state.js";

/**
 * Pinned: the screen of the app's Pinned place (`appPlace("pinned")`), the server's pins in groups
 * and segments. The pins are the server's one flat list (`oppiHost().pins()`, what `oppi pin` and
 * every device change); the groups, their layouts and the segments are one server document beside
 * it, by pin id, which never copies a pin. A pin no longer pinned leaves its group as it reads.
 *
 * Actions come in two kinds. The page's own menus, swipes and Edit run the ones bound to the row or
 * section they name (`move-to`, `unpin`, `layout`, `step`, `delete-group`, `segment-step` and
 * `segment-delete`, each an `entry`, and Edit's `reorder`), which take only the values their
 * entries carry, on the page the act arrives on. The others name
 * what they change in their input, by name, for `oppi view run oppi.pinned <action> field=value`;
 * the page's forms run the same ones, the pin, group or segment they are for read from their page.
 */

const store = defineServerDoc<Pinned>({
  kind: "oppi.pinned",
  version: 1,
  scope: "server",
  initial: initialPinned,
  check: isPinned,
});

/** The server's pins; a server without them shows the page failed, with Retry. */
function pins(): OppiPinsHost {
  const host = oppiHost().pins();
  if (!host) throw new Error("This server keeps no pins.");
  return host;
}

/** A change to the server's pins; a refusal it words (an unknown pin, a long name) shows as said. */
async function pinsChange(change: (host: OppiPinsHost) => Promise<void>): Promise<void> {
  try {
    await change(pins());
  } catch (error) {
    const status = (error as { status?: unknown }).status;
    if (typeof status === "number" && status >= 400 && status < 500)
      throw new ViewError((error as Error).message);
    throw error;
  }
}

/** The pins and the document as they read now, the document against those pins. */
async function read(): Promise<PinnedRead> {
  const listed = await pins().list();
  const doc = store.read();
  return {
    pins: listed.pins,
    pinned: normalized(
      doc.value,
      listed.pins.map((pin) => pin.id),
    ),
  };
}

/**
 * Changes the document in one step, `now` the pins that name what it changes. Only a read drops
 * the ids of pins no longer pinned: `now` was read before the change, so a pin pinned meanwhile
 * and moved into a group would leave it again if the change saved the document against `now`.
 */
async function change(edit: (state: Pinned, now: PinnedRead) => void): Promise<void> {
  const now = await read();
  store.update((state) => edit(state, now));
}

/** What a form's page names: `<kind>/<id>`'s id, when `at` is that kind's page. */
const pageTarget = (at: ViewAt, kind: string): string | undefined => {
  const [page, id] = at.page.split("/");
  return page === kind ? id : undefined;
};

const text = (value: string | boolean | undefined): string | undefined =>
  typeof value === "string" ? value : undefined;

/** A form closes once it is saved; the page and the command line stay. */
const done = (at: ViewAt): ViewActionResult =>
  isForm(at.page) ? { nav: { kind: "pop" } } : undefined;

/**
 * The groups an input names: `groups=` names them by name or id, comma separated (empty for none);
 * a segment's form sends each group's switch as `group.<id>`. Undefined when it names none.
 */
function groupsOf(state: Pinned, values: ViewActionInput["values"]): Group[] | undefined {
  const listed = text(values.groups);
  if (listed !== undefined)
    return listed
      .split(",")
      .map((name) => name.trim())
      .filter(Boolean)
      .map((name) => groupNamed(state, name));
  const switches = Object.keys(values).filter((key) => key.startsWith("group."));
  if (switches.length === 0) return undefined;
  return state.groups.filter((group) => values[`group.${group.id}`] === true);
}

type Action = ViewAction<PinnedRead>;
type Run = Action["run"];
const action = (
  title: string,
  run: Run,
  rest: Partial<Omit<Action, "run" | "title">> = {},
): Action => ({
  title,
  ...rest,
  run,
});

const actions: Record<string, Action> = {
  // Bound to the row or section whose menu, swipe or Edit names them.
  "move-to": action(
    "Move to Group",
    async ({ row, values }) =>
      change((state) => {
        const group = text(values.group) ?? "";
        setPinGroup(state, String(row), group === "" ? null : groupNamed(state, group).id);
      }),
    { entry: true },
  ),
  // A pin's swipe and menu, and a gone pin's tap (Remove Pin).
  unpin: action("Unpin", async ({ row }) => pinsChange((host) => host.remove(String(row))), {
    symbol: "pin.slash",
    role: "destructive",
    entry: true,
  }),
  layout: action(
    "Layout",
    async ({ section, values }) =>
      change((state) => {
        groupNamed(state, section).layout = layoutOf(values.layout);
      }),
    { entry: true },
  ),
  step: action(
    "Move",
    async ({ section, values }) =>
      change((state) => stepGroup(state, groupNamed(state, section), values.by === "up" ? -1 : 1)),
    { entry: true },
  ),
  "delete-group": action(
    "Delete Group",
    async ({ section }) => change((state) => removeGroup(state, groupNamed(state, section))),
    {
      symbol: "trash",
      role: "destructive",
      entry: true,
      confirm: {
        title: "Delete this group?",
        message: "Its pins stay pinned, in no group.",
        button: "Delete Group",
      },
    },
  ),
  // Edit's Done: group membership and order to the document, the first section's order to the pins.
  reorder: action("Done", async ({ order }) => {
    let defaults: string[] | undefined;
    await change((state) => {
      defaults = applyOrder(state, order ?? []);
    });
    if (defaults) {
      const ids = defaults;
      await pinsChange((host) => host.reorder(ids));
    }
  }),
  "segment-step": action(
    "Move",
    async ({ row, values }) =>
      change((state) => stepSegment(state, segmentNamed(state, row), values.by === "up" ? -1 : 1)),
    { entry: true },
  ),
  "segment-delete": action(
    "Delete",
    async ({ row }) => change((state) => removeSegment(state, segmentNamed(state, row))),
    {
      symbol: "trash",
      role: "destructive",
      entry: true,
      confirm: {
        title: "Delete this segment?",
        message: "Its groups stay.",
        button: "Delete Segment",
      },
    },
  ),

  // By name, from the command line, and from the forms for the page's own pin, group or segment.
  "pin-rename": action(
    "Rename",
    async ({ values }, { at }) => {
      const now = await read();
      const pin = pinNamed(namedPins(now.pins), text(values.pin) ?? pageTarget(at, "rename-pin"));
      await pinsChange((host) => host.rename(pin.id, text(values.label)));
      return done(at);
    },
    { pending: "Renaming\u2026" },
  ),
  "pin-group": action("Move to Group", async ({ values }) =>
    change((state, now) => {
      const pin = pinNamed(namedPins(now.pins), values.pin);
      const group = text(values.group)?.trim() ?? "";
      setPinGroup(state, pin.id, group === "" ? null : groupNamed(state, group).id);
    }),
  ),
  "group-add": action(
    "Add",
    async ({ values }, { at }) => {
      await change((state, now) => {
        const named = text(values.pin) ?? pageTarget(at, "new-group");
        const pin = named === undefined ? undefined : pinNamed(namedPins(now.pins), named).id;
        addGroup(state, values.name, text(values.layout) ?? "tiles", pin);
      });
      return done(at);
    },
    { pending: "Adding\u2026" },
  ),
  "group-rename": action(
    "Save",
    async ({ values }, { at }) => {
      await change((state) =>
        renameGroup(
          state,
          groupNamed(state, text(values.group) ?? pageTarget(at, "rename-group")),
          values.name,
        ),
      );
      return done(at);
    },
    { pending: "Saving\u2026" },
  ),
  "group-layout": action("Layout", async ({ values }) =>
    change((state) => {
      groupNamed(state, values.group).layout = layoutOf(values.layout);
    }),
  ),
  "group-move": action("Move", async ({ values }) =>
    change((state) => moveGroup(state, groupNamed(state, values.group), values.to)),
  ),
  "group-remove": action("Delete Group", async ({ values }) =>
    change((state) => removeGroup(state, groupNamed(state, values.group))),
  ),
  "segment-add": action(
    "Add",
    async ({ values }, { at }) => {
      await change((state) => {
        addSegment(state, values.name, groupsOf(state, values) ?? []);
      });
      return done(at);
    },
    { pending: "Adding\u2026" },
  ),
  "segment-set": action(
    "Save",
    async ({ values }, { at }) => {
      await change((state) => {
        const segment = segmentNamed(state, text(values.segment) ?? pageTarget(at, "edit-segment"));
        if (values.name !== undefined) renameSegment(state, segment, values.name);
        const groups = groupsOf(state, values);
        if (groups) setSegmentGroups(state, segment, groups);
      });
      return done(at);
    },
    { pending: "Saving\u2026" },
  ),
  "segment-move": action("Move", async ({ values }) =>
    change((state) => moveSegment(state, segmentNamed(state, values.segment), values.to)),
  ),
  "segment-remove": action(
    "Delete Segment",
    async ({ values }, { at }) => {
      await change((state) =>
        removeSegment(
          state,
          segmentNamed(state, text(values.segment) ?? pageTarget(at, "edit-segment")),
        ),
      );
      return done(at);
    },
    {
      role: "destructive",
      confirm: {
        title: "Delete this segment?",
        message: "Its groups stay.",
        button: "Delete Segment",
      },
    },
  ),
};

export const pinned = defineView<PinnedRead>({
  id: PINNED_VIEW_ID,
  title: "Pinned",
  icon: "pin",
  placement: appPlace("pinned"),
  load: async (at) => {
    const now = await read();
    return pinnedPage(now, at) ? now : undefined;
  },
  page: pinnedPage,
  actions,
  // Any change to the pins or to their groups, from any device, the command line or an agent.
  watch: (_at, changed) => {
    const stopDoc = store.watch(changed);
    const stopPins = oppiHost().pins()?.watch(changed);
    return () => {
      stopDoc();
      stopPins?.();
    };
  },
});

export default definePlugin({ views: [pinned], serverDocs: [store] });
