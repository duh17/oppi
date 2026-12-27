// What Pi Roam finds in the folder agents of a place work in, and in the home folder there: skills, prompt templates and
// AGENTS.md files, by the lists its own page shows (`plugins/prompt/*-list.ts`). Roam doesn't export those contracts, so
// they are declared again, to the letter, in both versions there are: 1 is Pi Roam 1.10's and 1.11's, 2 is 1.12's. One that
// differs in anything is not served, and the page then says that they couldn't be read. Each is asked as the person: Roam's
// rule for that computer decides what they see.

import {
  arr,
  bool,
  type Ctx,
  idOf,
  int,
  isChordError,
  KindName,
  listOf,
  lit,
  type NativeWatchable,
  obj,
  oneOf,
  opt,
  PLACED_PATH_PATTERN,
  plugin,
  type Schema,
  Server,
  type Static,
  str,
  ThingsList,
  union,
  until,
  type WorkspaceId,
  withTicks,
  WorkspaceId as WorkspaceIdSchema,
} from "@earendil-works/pi-roam/v1";
import { MachineId, ThisDevice } from "@earendil-works/pi-roam/v1/environments";
import { COMPACT_COMMAND, SessionDefaultsKind } from "@earendil-works/pi-roam/v1/sessions";
import { refused } from "./follow.ts";

const PROMPT = plugin("pi.prompt");
const PLACED = {
  params: { workspace: WorkspaceIdSchema, machine: MachineId, folder: str({ max: 4096, pattern: `^$|${PLACED_PATH_PATTERN}` }) },
  hostAddress: () => Server(),
  admission: obj({ kind: KindName, within: oneOf("machine", "place") }),
} as const;
const Status = oneOf("reading", "failed", "found");
const Source = oneOf("user", "project");
const TEMPLATE = { name: str(), description: str(), argumentHint: opt(str()), path: str(), source: Source };
const SKILL = { name: str(), description: str(), path: str(), source: Source, disableModelInvocation: bool() };
const SKIPPED = { path: str(), source: Source };
const FILE = { path: str(), source: oneOf("serverGlobal", "machineGlobal", "workingFolder"), same: int() };
const [Template, Skill, Skipped, FoundFile] = [obj(TEMPLATE), obj(SKILL), obj(SKIPPED), obj(FILE)];
type FoundTemplates = { readonly templates: readonly Static<typeof Template>[] };
type FoundSkills = { readonly skills: readonly Static<typeof Skill>[]; readonly skipped: readonly Static<typeof Skipped>[] };
type FoundFiles = { readonly files: readonly Static<typeof FoundFile>[] };
/** In version 2 how the look stands and what it found are one value, in the order found. */
const lookedOf = <S extends Schema>(found: S) => union([obj({ kind: lit("reading") }), obj({ kind: lit("failed") }), found]);

export const TemplatesLists = {
  1: PROMPT.remote("templates-list", { version: 1, ...PLACED, state: { status: Status, templates: listOf(obj({ position: int(), ...TEMPLATE })) } }),
  2: PROMPT.remote("templates-list", { version: 2, ...PLACED, state: { looked: lookedOf(obj({ kind: lit("found"), templates: arr(Template) })) } }),
};
export const SkillsLists = {
  1: PROMPT.remote("skills-list", { version: 1, ...PLACED, state: { status: Status, skills: listOf(obj({ position: int(), ...SKILL })), skipped: listOf(obj({ position: int(), ...SKIPPED })) } }),
  2: PROMPT.remote("skills-list", { version: 2, ...PLACED, state: { looked: lookedOf(obj({ kind: lit("found"), skills: arr(Skill), skipped: arr(Skipped) })) } }),
};
export const AgentsFilesLists = {
  1: PROMPT.remote("agents-files-list", { version: 1, ...PLACED, state: { status: Status, files: listOf(obj({ position: int(), ...FILE })) } }),
  2: PROMPT.remote("agents-files-list", { version: 2, ...PLACED, state: { looked: lookedOf(obj({ kind: lit("found"), files: arr(FoundFile) })) } }),
};

/** How a look stands, and what it found. */
export type Looked<F> = { readonly kind: "reading" | "failed" } | ({ readonly kind: "found" } & F);
/** One of these lists, whichever version Roam serves. */
export type Look<F> = {
  /** To be followed for `now`. */
  readonly sources: readonly NativeWatchable<unknown>[];
  readonly now: () => Looked<F>;
  /** What it found, once it has looked. */
  readonly read: (ctx: Ctx) => Promise<Looked<F>>;
  readonly release: () => void;
};

/**
 * How long a version may take to be served. Roam refuses none that it doesn't serve: that one waits for a plugin that may
 * yet serve it. Under the 5 seconds after which Roam's log has a line for each that waits.
 */
const SERVED_MS = 3_000;
/**
 * The one of `asked` that Roam serves, as soon as it answers; undefined when it serves none. What else is wrong with one
 * counts once no other answers, but for a refusal: only what is served refuses a person.
 */
export const served = <T>(asked: readonly Promise<T>[]): Promise<T | undefined> =>
  new Promise((resolve, reject) => {
    let left = asked.length;
    let wrong: { readonly error: unknown } | undefined;
    for (const each of asked)
      each.then(resolve, (error: unknown) => {
        left -= 1;
        if (refused(error)) return reject(error);
        if (!isChordError(error, "contract_mismatch")) wrong ??= { error };
        if (left > 0) return;
        if (wrong) reject(wrong.error);
        else resolve(undefined);
      });
  });

type Asked = { readonly workspace: WorkspaceId; readonly machine: MachineId; readonly folder: string };
type Rows<R> = NativeWatchable<{ readonly rows: readonly R[] }>;
/** Version 1: how the look stands, and lists of their own, by `F`'s names. */
function apart<F extends { readonly [K in keyof F]: readonly unknown[] }>(ref: { release(): void; readonly status: NativeWatchable<"reading" | "failed" | "found"> }, lists: { readonly [K in keyof F]: Rows<F[K][number]> }): Look<F> {
  const names = Object.keys(lists) as (keyof F)[];
  const { status } = ref;
  const as = (kind: "reading" | "failed" | "found", rows: (name: keyof F) => readonly unknown[]) =>
    (kind === "found" ? { kind, ...Object.fromEntries(names.map((name) => [name, rows(name)])) } : { kind }) as Looked<F>;
  return {
    sources: [status, ...names.map((name) => lists[name])],
    now: () => as(status.value, (name) => lists[name].value.rows),
    read: async (ctx) => {
      const kind = await until(status, (now) => now !== "reading", ctx);
      const rows = new Map(await Promise.all(names.map(async (name) => [name, (await until(lists[name], () => true, ctx)).rows] as const)));
      return as(kind, (name) => rows.get(name) ?? []);
    },
    release: () => ref.release(),
  };
}
/** Version 2: one value. */
const whole = <F>(ref: { release(): void; readonly looked: NativeWatchable<Looked<F>> }): Look<F> => ({
  sources: [ref.looked],
  now: () => ref.looked.value,
  read: (ctx) => until(ref.looked, ({ kind }) => kind !== "reading", ctx),
  release: () => ref.release(),
});

const WAIT = { readyTimeout: SERVED_MS };
/** The prompt templates found at a location; undefined when this Pi Roam gives them in no way known here. So are the next two. */
export const templatesAt = (ctx: Ctx, asked: Asked): Promise<Look<FoundTemplates> | undefined> =>
  served([ctx.get(TemplatesLists[2], asked, WAIT).then((ref) => whole<FoundTemplates>(ref)), ctx.get(TemplatesLists[1], asked, WAIT).then((ref) => apart<FoundTemplates>(ref, { templates: ref.templates }))]);
export const skillsAt = (ctx: Ctx, asked: Asked): Promise<Look<FoundSkills> | undefined> =>
  served([ctx.get(SkillsLists[2], asked, WAIT).then((ref) => whole<FoundSkills>(ref)), ctx.get(SkillsLists[1], asked, WAIT).then((ref) => apart<FoundSkills>(ref, { skills: ref.skills, skipped: ref.skipped }))]);
export const agentsFilesAt = (ctx: Ctx, asked: Asked): Promise<Look<FoundFiles> | undefined> =>
  served([ctx.get(AgentsFilesLists[2], asked, WAIT).then((ref) => whole<FoundFiles>(ref)), ctx.get(AgentsFilesLists[1], asked, WAIT).then((ref) => apart<FoundFiles>(ref, { files: ref.files }))]);

/** Whether "/" can name a template: Roam's composer offers no other. */
export const isCommand = (name: string): boolean => name !== "" && !/\s/.test(name) && name !== COMPACT_COMMAND;
/** Whether "@" can name a skill, as Roam's own list has it. */
export const isMentionable = (name: string): boolean => name.length > 0 && name.length <= 200;
/** Whether "/" can offer a skill behind `skill:<name>`: a mention takes its name, and it is typed as one word. */
export const isSkillCommand = (name: string): boolean => isMentionable(name) && !/\s/.test(name);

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
