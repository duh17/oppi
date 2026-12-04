import { randomBytes } from "node:crypto";

import { ViewError, type OppiListedPin, type ScreenOrder } from "oppi/v1";

/**
 * What Pinned keeps beside the server's pins: groups of pins and segments of groups, by pin id. The
 * pins themselves, their order and labels, are the server's one flat list (`oppiHost().pins()`);
 * nothing here copies them. "All" is no segment: it is every group, after the pins in no group.
 */

export type Layout = "tiles" | "rows";

export interface Group {
  /** `g_` and 8 base64url characters. */
  id: string;
  name: string;
  layout: Layout;
  /** Its pins in screen order; a pin is in one group at most. */
  pins: string[];
}

export interface Segment {
  /** `s_` and 8 base64url characters. */
  id: string;
  name: string;
  /** The groups it shows, which it shows in the groups' own order. */
  groups: string[];
}

/** The server document: groups and segments in screen order. */
export interface Pinned {
  groups: Group[];
  segments: Segment[];
}

/** A pin as an action names it: its id, and the words that name it. */
export type NamedPin = Pick<OppiListedPin, "id" | "label"> & { readonly title: string };

export const MAX_GROUPS = 20;
export const MAX_SEGMENTS = 10;
export const MAX_NAME_CHARACTERS = 40;
/** The section of the pins in no group: first, without a header, only under All. */
export const DEFAULT_SECTION = "default";

export const initialPinned = (): Pinned => ({ groups: [], segments: [] });

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value);
const isIdList = (value: unknown): value is string[] =>
  Array.isArray(value) && value.every((id) => typeof id === "string");

/** Whether a stored value reads as the document; anything else leaves it unavailable, untouched. */
export function isPinned(value: unknown): value is Pinned {
  return (
    isRecord(value) &&
    Array.isArray(value.groups) &&
    value.groups.every(
      (group) =>
        isRecord(group) &&
        typeof group.id === "string" &&
        typeof group.name === "string" &&
        (group.layout === "tiles" || group.layout === "rows") &&
        isIdList(group.pins),
    ) &&
    Array.isArray(value.segments) &&
    value.segments.every(
      (segment) =>
        isRecord(segment) &&
        typeof segment.id === "string" &&
        typeof segment.name === "string" &&
        isIdList(segment.groups),
    )
  );
}

/**
 * `state` as it reads against the pins `pinned` holds now: a pin no longer pinned leaves its group,
 * a pin in two groups stays in the first, and a segment keeps only groups there are.
 */
export function normalized(state: Pinned, pinned: readonly string[]): Pinned {
  const live = new Set(pinned);
  const placed = new Set<string>();
  const groups = state.groups.map((group) => ({
    ...group,
    pins: group.pins.filter((id) => {
      if (!live.has(id) || placed.has(id)) return false;
      placed.add(id);
      return true;
    }),
  }));
  const ids = new Set(groups.map((group) => group.id));
  const segments = state.segments.map((segment) => ({
    ...segment,
    groups: [...new Set(segment.groups)].filter((id) => ids.has(id)),
  }));
  return { groups, segments };
}

const newId = (prefix: string): string => `${prefix}${randomBytes(6).toString("base64url")}`;
const fold = (text: string): string => text.toLocaleLowerCase("en-US");

/**
 * `name` as a group or segment keeps it: trimmed, 1 to 40 characters on one line, and no other of
 * `taken` (but `except`) named the same, whatever the case.
 */
export function checkedName(
  name: unknown,
  taken: readonly { id: string; name: string }[],
  what: "group" | "segment",
  except?: string,
): string {
  const text = typeof name === "string" ? name.trim() : "";
  if (!text || [...text].length > MAX_NAME_CHARACTERS)
    throw new ViewError(`A ${what} name has 1 to ${MAX_NAME_CHARACTERS} characters.`);
  // eslint-disable-next-line no-control-regex
  if (/[\u0000-\u001f\u007f]/.test(text)) throw new ViewError(`A ${what} name is one line.`);
  const same = taken.find((other) => other.id !== except && fold(other.name) === fold(text));
  if (same) throw new ViewError(`There is a ${what} named ${same.name} already.`);
  return text;
}

/** The group `ref` names: its id, else its name in any case. */
export function groupNamed(state: Pinned, ref: unknown): Group {
  const text = typeof ref === "string" ? ref.trim() : "";
  const group =
    state.groups.find((candidate) => candidate.id === text) ??
    state.groups.find((candidate) => fold(candidate.name) === fold(text));
  if (!text || !group) throw new ViewError(text ? `No group named ${text}.` : "Name a group.");
  return group;
}

/** The segment `ref` names: its id, else its name in any case. */
export function segmentNamed(state: Pinned, ref: unknown): Segment {
  const text = typeof ref === "string" ? ref.trim() : "";
  const segment =
    state.segments.find((candidate) => candidate.id === text) ??
    state.segments.find((candidate) => fold(candidate.name) === fold(text));
  if (!text || !segment)
    throw new ViewError(text ? `No segment named ${text}.` : "Name a segment.");
  return segment;
}

/**
 * The pin `ref` names: its id, then its label or its title as shown, then either in any case, then
 * a unique prefix of its id. Two pins it names alike are refused, with their ids.
 */
export function pinNamed(pins: readonly NamedPin[], ref: unknown): NamedPin {
  const text = typeof ref === "string" ? ref.trim() : "";
  if (!text) throw new ViewError("Name a pin by its id or its name.");
  const tries: ((pin: NamedPin) => boolean)[] = [
    (pin) => pin.id === text,
    (pin) => pin.label === text || pin.title === text,
    (pin) => fold(pin.label ?? pin.title) === fold(text) || fold(pin.title) === fold(text),
    (pin) => pin.id.startsWith(text),
  ];
  for (const matches of tries) {
    const found = pins.filter(matches);
    if (found.length === 1) return found[0] as NamedPin;
    if (found.length > 1)
      throw new ViewError(
        `${text} names ${found.length} pins: ${found.map((pin) => pin.id).join(", ")}.`,
      );
  }
  throw new ViewError(`No pin named ${text}.`);
}

/** A 1-based position among `count`, from `to`. */
function position(to: unknown, count: number): number {
  const text = typeof to === "string" ? to.trim() : String(to ?? "");
  const value = Number(text);
  if (!/^\d+$/.test(text) || value < 1 || value > count)
    throw new ViewError(`A position is a number from 1 to ${count}.`);
  return value;
}

function moved<T>(list: T[], item: T, index: number): T[] {
  const rest = list.filter((candidate) => candidate !== item);
  rest.splice(index, 0, item);
  return rest;
}

export function addGroup(state: Pinned, name: unknown, layout: unknown, pin?: string): Group {
  if (state.groups.length >= MAX_GROUPS)
    throw new ViewError(`Pinned keeps at most ${MAX_GROUPS} groups.`);
  const group: Group = {
    id: newId("g_"),
    name: checkedName(name, state.groups, "group"),
    layout: layoutOf(layout ?? "tiles"),
    pins: [],
  };
  state.groups.push(group);
  if (pin !== undefined) setPinGroup(state, pin, group.id);
  return group;
}

export function layoutOf(value: unknown): Layout {
  if (value === "tiles" || value === "rows") return value;
  throw new ViewError("A layout is tiles or rows.");
}

export function renameGroup(state: Pinned, group: Group, name: unknown): void {
  group.name = checkedName(name, state.groups, "group", group.id);
}

/** Puts `group` at 1-based `to` among the groups. */
export function moveGroup(state: Pinned, group: Group, to: unknown): void {
  state.groups = moved(state.groups, group, position(to, state.groups.length) - 1);
}

/** `list` with `item` one place up (`-1`) or down (`1`); at an end, as it was. */
function stepped<T>(list: T[], item: T, by: -1 | 1): T[] {
  const to = list.indexOf(item) + by;
  return to >= 0 && to < list.length ? moved(list, item, to) : list;
}

/** Moves `group` one place up (`-1`) or down (`1`); at an end, nothing. */
export function stepGroup(state: Pinned, group: Group, by: -1 | 1): void {
  state.groups = stepped(state.groups, group, by);
}

/** Deletes `group`: its pins are in no group again, and no segment shows it. */
export function removeGroup(state: Pinned, group: Group): void {
  state.groups = state.groups.filter((candidate) => candidate.id !== group.id);
  for (const segment of state.segments)
    segment.groups = segment.groups.filter((id) => id !== group.id);
}

/** Puts pin `pin` last in group `group`, or in no group (`null`). */
export function setPinGroup(state: Pinned, pin: string, group: string | null): void {
  for (const candidate of state.groups) candidate.pins = candidate.pins.filter((id) => id !== pin);
  if (group !== null) state.groups.find((candidate) => candidate.id === group)?.pins.push(pin);
}

export function addSegment(state: Pinned, name: unknown, groups: readonly Group[]): Segment {
  if (state.segments.length >= MAX_SEGMENTS)
    throw new ViewError(`Pinned keeps at most ${MAX_SEGMENTS} segments.`);
  const segment: Segment = {
    id: newId("s_"),
    name: checkedName(name, state.segments, "segment"),
    groups: groups.map((group) => group.id),
  };
  state.segments.push(segment);
  return segment;
}

export function renameSegment(state: Pinned, segment: Segment, name: unknown): void {
  segment.name = checkedName(name, state.segments, "segment", segment.id);
}

/** Shows `groups` in `segment`, in the groups' own order. */
export function setSegmentGroups(state: Pinned, segment: Segment, groups: readonly Group[]): void {
  const ids = new Set(groups.map((group) => group.id));
  segment.groups = state.groups.filter((group) => ids.has(group.id)).map((group) => group.id);
}

/** Puts `segment` at 1-based `to` among the segments. */
export function moveSegment(state: Pinned, segment: Segment, to: unknown): void {
  state.segments = moved(state.segments, segment, position(to, state.segments.length) - 1);
}

export function removeSegment(state: Pinned, segment: Segment): void {
  state.segments = state.segments.filter((candidate) => candidate.id !== segment.id);
}

/** Moves `segment` one place up (`-1`) or down (`1`); at an end, nothing. */
export function stepSegment(state: Pinned, segment: Segment, by: -1 | 1): void {
  state.segments = stepped(state.segments, segment, by);
}

/**
 * Edit's Done: each listed group holds the items its section lists, in that order, and loses them
 * to any other section that lists them; the pins the default section lists leave every group.
 * Answers the default section's new order, which is the server's pin order to keep, when it is
 * listed. A section that is no group any more is refused.
 */
export function applyOrder(state: Pinned, order: readonly ScreenOrder[]): string[] | undefined {
  const owner = new Map<string, string>();
  let defaults: string[] | undefined;
  for (const { section, items } of order) {
    if (section === DEFAULT_SECTION) defaults = [...items];
    else if (!state.groups.some((group) => group.id === section))
      throw new ViewError("A group you moved pins into is gone. Try again.");
    for (const item of items) owner.set(item, section);
  }
  for (const group of state.groups) {
    const listed = order.find((entry) => entry.section === group.id);
    group.pins = listed
      ? [...listed.items]
      : group.pins.filter((id) => !owner.has(id) || owner.get(id) === group.id);
  }
  return defaults;
}
