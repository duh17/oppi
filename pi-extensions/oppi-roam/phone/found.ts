// What Pi Roam finds in the folder agents of a place work in, and in the home folder there: skills, prompt templates and
// AGENTS.md files, by the lists its own page shows (`plugins/prompt/*-list.ts`). Roam doesn't export those contracts, so
// they are declared again, to the letter: one that differs in anything is not served, and the page then says that they
// couldn't be read. Each is asked as the person: Roam's rule for that computer decides what they see.

import {
  bool,
  type Ctx,
  idOf,
  int,
  KindName,
  listOf,
  type NativeWatchable,
  obj,
  oneOf,
  opt,
  PLACED_PATH_PATTERN,
  plugin,
  Server,
  str,
  ThingsList,
  until,
  type WorkspaceId,
  withTicks,
  WorkspaceId as WorkspaceIdSchema,
} from "@earendil-works/pi-roam/v1";
import { MachineId, ThisDevice } from "@earendil-works/pi-roam/v1/environments";
import { COMPACT_COMMAND, SessionDefaultsKind } from "@earendil-works/pi-roam/v1/sessions";

const PROMPT = plugin("pi.prompt");
const PLACED = {
  params: { workspace: WorkspaceIdSchema, machine: MachineId, folder: str({ max: 4096, pattern: `^$|${PLACED_PATH_PATTERN}` }) },
  hostAddress: () => Server(),
  admission: obj({ kind: KindName, within: oneOf("machine", "place") }),
} as const;
const Status = oneOf("reading", "failed", "found");
const Source = oneOf("user", "project");

export const TemplatesList = PROMPT.remote("templates-list", {
  version: 1,
  ...PLACED,
  state: { status: Status, templates: listOf(obj({ position: int(), name: str(), description: str(), argumentHint: opt(str()), path: str(), source: Source })) },
});
export const SkillsList = PROMPT.remote("skills-list", {
  version: 1,
  ...PLACED,
  state: {
    status: Status,
    skills: listOf(obj({ position: int(), name: str(), description: str(), path: str(), source: Source, disableModelInvocation: bool() })),
    skipped: listOf(obj({ position: int(), path: str(), source: Source })),
  },
});
export const AgentsFilesList = PROMPT.remote("agents-files-list", {
  version: 1,
  ...PLACED,
  state: { status: Status, files: listOf(obj({ position: int(), path: str(), source: oneOf("serverGlobal", "machineGlobal", "workingFolder"), same: int() })) },
});

/** Whether "/" can name a template: Roam's composer offers no other. */
export const isCommand = (name: string): boolean => name !== "" && !/\s/.test(name) && name !== COMPACT_COMMAND;
/** Whether "@" can name a skill, as Roam's own list has it. */
export const isMentionable = (name: string): boolean => name.length > 0 && name.length <= 200;

type Entry = { readonly name: string; readonly path: string; readonly source: string };
/** The entries the switches turn on, the first of each name, and those whose name was taken. The project's come first. */
export function offered<E extends Entry>(entries: readonly E[], on: Readonly<Record<string, unknown>>): { readonly offered: readonly E[]; readonly taken: readonly { readonly entry: E; readonly by: string }[] } {
  const first = new Map<string, E>();
  const taken: { entry: E; by: string }[] = [];
  for (const entry of entries) {
    if (on[entry.source] !== true) continue;
    const by = first.get(entry.name)?.path;
    if (by === undefined) first.set(entry.name, entry);
    else taken.push({ entry, by });
  }
  return { offered: [...first.values()], taken };
}

/** Where new sessions of a place work: a computer and a folder there, "" for its home folder. `device`: This device. */
export type Workplace = { readonly machine: MachineId; readonly folder: string; readonly device: MachineId | undefined };

/**
 * Where a new session at `workspace` starts, as Roam's page takes it, `at` undefined where the person may not know;
 * `defaults` is what it follows from, and `moved` whether that names another place by now.
 */
export async function workplaceFor(ctx: Ctx, workspace: WorkspaceId): Promise<{ readonly at: Workplace | undefined; readonly defaults: readonly NativeWatchable<unknown>[]; readonly moved: () => boolean }> {
  const [things, devices] = await Promise.all([
    ctx.get(ThingsList, { workspace, kind: SessionDefaultsKind.name, from: "" }),
    ctx.get(ThingsList, { workspace, kind: ThisDevice.name, from: "" }),
  ]);
  try {
    const device = (await until(devices.list, () => true, ctx)).rows.at(-1)?.thing as MachineId | undefined;
    const row = (await until(things.list, () => true, ctx)).rows.findLast(({ hidden }) => !hidden);
    const thing = row && idOf(SessionDefaultsKind, row);
    const defaults = thing && withTicks(await ctx.get(SessionDefaultsKind.contract, { workspace, thing }), "read")?.defaults;
    const location = defaults ? (await until(defaults, () => true, ctx)).location : null;
    // A scratch folder is empty when it is made: what applies in every folder there does.
    const machine = (location?.kind === "folder" ? location.location.machine : location?.machine) ?? device;
    return {
      at: machine && { machine, folder: location?.kind === "folder" ? location.location.folder : "", device },
      defaults: defaults ? [defaults] : [],
      moved: () => JSON.stringify(defaults?.value.location ?? null) !== JSON.stringify(location),
    };
  } finally {
    things.release();
    devices.release();
  }
}
