// A place's Settings on the phone, to read: what its agents get, each with whether it is on and where it is set, right
// there or in a place above. The rows are those of Roam's own Settings of that place (`ManagedThingsList`, and of the kinds
// that only count once the nearest one), with what its page shows of each: the text of instructions, the skills, prompts and
// AGENTS.md files it finds, a server's state and tools, a provider's models, the plugins for an owner. All of it is read as
// the person. Kinds go by name and by the values they have (`inbox/effects.ts` has their words): one that changed, or that
// nobody knows, is its name and "on your computer".
//
// No value that can hold a secret is shown: an MCP server's address without what follows the host, a program without its
// arguments, no words of an error. What people and files say is shown without what looks like a key (`plain`).

import { createHash } from "node:crypto";
import {
  BACKGROUND_CONTEXT,
  compareNames,
  type Ctx,
  type KindName,
  lastName,
  type ManagedRow,
  ManagedThingsList,
  memberNames,
  type NativeWatchable,
  parentPath,
  pathBelow,
  until,
  Workspace,
  type WorkspaceId,
} from "@earendil-works/pi-roam/v1";
import { ControlPlugins, type PluginEntry } from "@earendil-works/pi-roam/v1/control";
import { type MachineId, Machines } from "@earendil-works/pi-roam/v1/environments";
import type { HttpResponse } from "@earendil-works/pi-roam/v1/server";
import { SessionDefaultsKind } from "@earendil-works/pi-roam/v1/sessions";
import { fileType, type JsonRecord } from "../core/oppi.js";
import { type Kind, type Part, type Switches, switchesOf, switchFields, titled } from "../inbox/effects.ts";
import { openAccess } from "./access.ts";
import { CREDENTIAL_REFUSED, type LocalMachine, openRoot } from "./browse.ts";
import { holdsKey } from "./credentials.ts";
import { bytesAnswer } from "./files.ts";
import { followed, Gone, keep, orRefused, type Page, refused } from "./follow.ts";
import { agentsFilesAt, isCommand, isMentionable, type Look, type Looked, offered, skillsAt, templatesAt, type Workplace, workplaceFor } from "./found.ts";
import { fileName, inTime, itemOf, Late, named, opens, READ_TRIES, type Roam, wordOf } from "./items.ts";
import { openPlaces, placesOf } from "./places.ts";
import { count, FULL, PART, plain, SHORT, words } from "./rows.ts";
import { skillFolder } from "./skill-files.ts";

/** What these pages need beside the registries: this computer's own folders, for the rule on credentials. */
export type Texts = Roam & { readonly local: () => LocalMachine };
type PartName = Part | "plugins" | "models" | "machines" | "other" | "above";
/** The page's sections in order: the header, and what a longer one calls all it has. */
const PARTS: Readonly<Record<PartName, readonly [title: string, all: string]>> = {
  instructions: ["Instructions", "instructions"],
  skills: ["Skills", "skills"],
  prompts: ["Prompts", "prompts"],
  plugins: ["Plugins", "plugins"],
  mcp: ["MCP servers", "MCP servers"],
  tools: ["Tools", "kinds of tools"],
  models: ["Models and providers", "providers"],
  machines: ["Machines", "machines"],
  other: ["Other settings", "other settings"],
  above: ["Things from above", "things from above"],
};
/** Roam's interfaces some settings implement, by name: another plugin's kinds stand with Roam's own. */
const INTERFACES: Readonly<Record<string, PartName>> = {
  "pi.harness.agent-tools": "tools",
  "pi.providers.model-provider": "models",
  "pi.environments.machine": "machines",
};
const SYMBOLS: Readonly<Record<Exclude<PartName, "above">, string>> = {
  instructions: "text.book.closed",
  skills: "book",
  prompts: "bubble.left",
  plugins: "bolt",
  mcp: "network",
  tools: "hammer",
  models: "sparkles",
  machines: "server.rack",
  other: "gearshape",
};
/** Rows of one thing's own list, a server's tools say: these, the first of them before a tap. */
const LIST_MAX = 200;
const LIST_FIRST = 20;
const COMPUTER = "on your computer";
/** What an app says in `draws` when it draws Pi Roam's own page in the app's look (iOS 26.2 and newer). */
const DRAWS_PAGES = "dressed";
/** Whether the app this page is for draws Roam's own pages, and this Pi shows them. */
const drawsPages = (draws: readonly unknown[], roam: Texts): boolean => draws.includes(DRAWS_PAGES) && roam.webPages();

const keyOf = (text: string): string => createHash("sha256").update(text).digest("base64url").slice(0, 16);


/** A setting as it stands at the place. `idle`: it lives here and isn't what counts, as the person isn't let in on it. */
type Shown = { readonly row: ManagedRow; readonly kind: Kind; readonly part: PartName; readonly idle: boolean };

/**
 * The rows that count at a place, nearest last as Roam lists them: of a kind that only applies once, the last one the
 * person is let in on, and one living here that isn't it. `off`: those from above that are disabled here.
 */
export function inEffect(rows: readonly ManagedRow[], once: (kind: KindName) => boolean): { readonly rows: readonly { readonly row: ManagedRow; readonly idle: boolean }[]; readonly off: readonly ManagedRow[] } {
  const nearest = new Map(rows.filter(({ letIn, hidden }) => letIn && !hidden).map((row) => [row.kind as string, row.thing]));
  return {
    rows: rows.flatMap((row) => {
      if (row.from !== null && row.hidden) return [];
      const counts = !once(row.kind) || nearest.get(row.kind) === row.thing;
      return counts || row.from === null ? [{ row, idle: !counts }] : [];
    }),
    off: rows.filter(({ from, hidden }) => from !== null && hidden),
  };
}

/** The settings of place `id`, held as the person; `Gone` for a place they aren't let in to. */
async function hold(ctx: Ctx, id: string, roam: Texts) {
  const tree = await followed(await openPlaces(ctx), ctx);
  if (!placesOf(tree.value.rows).get(id)?.here) throw new Gone();
  const workspace = id as WorkspaceId;
  const [{ list }, at] = await Promise.all([ctx.get(ManagedThingsList, { workspace, kind: "" as never, from: "" }), ctx.get(Workspace, { workspace })]);
  await followed(list, ctx);
  const kindOf = (name: KindName) => roam.kinds.value.get(name)?.value;
  /** Undefined for what the place's own page lists: content that lives here. */
  const partOf = (row: ManagedRow, kind: Kind): PartName | undefined => {
    if (itemOf(row, roam, true) === undefined) return row.from !== null && itemOf(row, roam) ? "above" : undefined;
    return titled(row.kind).part ?? (kind.interface && INTERFACES[row.implements]) ?? "other";
  };
  const read = () => inEffect(list.value.rows, (kind) => kindOf(kind)?.override === true);
  const shown = (): Shown[] =>
    read().rows.flatMap(({ row, idle }) => {
      const kind = kindOf(row.kind);
      const part = kind && partOf(row, kind);
      return part ? [{ row, kind, part, idle }] : [];
    });
  const first = shown();
  return {
    id,
    workspace,
    roam,
    /** The place's name, and that of the place a row is from. */
    title: (from: string | null = null) => placesOf(tree.value.rows).get(from ?? id)?.title ?? "a place above",
    isGlobal: () => placesOf(tree.value.rows).keys().next().value === id,
    /** Whether anything comes here from above. */
    inherits: () => !at.info.value.present || at.info.value.showsThings,
    first,
    shown,
    off: () => read().off.filter((row) => itemOf(row, roam) ?? itemOf(row, roam, true)),
    /** Whether the same things of the same kinds count here as when it was opened: their values were read then. */
    current: () => {
      const now = shown();
      return now.length === first.length && now.every(({ row, kind, idle }, at) => row.thing === first[at]!.row.thing && row.letIn === first[at]!.row.letIn && kind === first[at]!.kind && idle === first[at]!.idle);
    },
    sources: [tree, list, at.info, roam.kinds, roam.displays, roam.settings] as readonly NativeWatchable<unknown>[],
  };
}
type Held = Awaited<ReturnType<typeof hold>>;

type Values = Readonly<Record<string, unknown>>;
/** Some values of a thing, followed. */
type Read = { readonly sources: readonly NativeWatchable<unknown>[]; readonly values: () => Values };
/**
 * The values `names` of a thing, as the person has them at the place, and those of `more` that their role gives; undefined
 * where one of `names` isn't theirs, is no longer there or never answers.
 */
async function read(ctx: Ctx, { workspace }: Pick<Held, "workspace">, { row, kind }: Pick<Shown, "kind"> & { readonly row: Pick<ManagedRow, "thing" | "letIn"> }, names: readonly string[], tries: number, more: readonly string[] = []): Promise<Read | undefined> {
  const has = memberNames(kind.contract).state as readonly string[];
  if (!row.letIn || !names.every((name) => has.includes(name))) return undefined;
  try {
    const ref = (await inTime(ctx, () => ctx.get(kind.contract, { workspace, thing: row.thing } as never))) as unknown as Readonly<Record<string, NativeWatchable<unknown> | undefined>>;
    if (names.some((name) => ref[name] === undefined)) return undefined;
    const given = [...names, ...more.filter((name) => has.includes(name) && ref[name] !== undefined)];
    const sources = await inTime(ctx, () => Promise.all(given.map((name) => followed(ref[name]!, ctx))));
    return { sources, values: () => Object.fromEntries(given.map((name, at) => [name, sources[at]!.value])) };
  } catch (error) {
    // A plugin on its way to another version answers soon; one that never does keeps no other setting from showing.
    if (!refused(error) && !(error instanceof Late) && tries < READ_TRIES) throw error;
    return undefined;
  }
}


/** A row of a section, and how early it stands: what needs somebody, what is set here, what isn't all on, the rest, and what only a whole list shows. */
type Line = { readonly row: JsonRecord; readonly rank: 0 | 1 | 2 | 3 | 4; /** It stands on the page of the rest alone (`restPage`). */ readonly apart?: boolean };
/** What a section has: its `lines`; its own `setting`, which says what of them counts; words in the place of lines; those `left` out; and the machine its files are on, when nobody looked there yet. */
type Drawn = { readonly lines: readonly Line[]; readonly setting?: JsonRecord | undefined; readonly says?: string | undefined; readonly left?: readonly JsonRecord[]; readonly away?: string | undefined };
type Opened = { readonly sources: readonly NativeWatchable<unknown>[]; readonly draw: (shown: readonly Shown[]) => Drawn; readonly moved?: () => boolean };

const from = (held: Held, { row }: Pick<Shown, "row">): string => (row.from === null ? "Set here" : `From ${held.title(row.from)}`);
const nameOf = ({ row, kind }: Shown, { roam }: Held): string => plain(row.name) || titled(kind.name).title || wordOf(kind.name, roam);
/** A setting that says which files count, by what it is beside those files: its own name is that of the files. */
const titleOf = (shown: Shown, held: Held): string => Object.values(FILES).find(({ setting }) => setting === shown.kind.name)?.title ?? nameOf(shown, held);
/** Why a thing doesn't count although it is listed. */
const trouble = ({ row, idle }: Shown): JsonRecord =>
  row.blocked ? { status: { text: "Held back by a policy", symbol: "exclamationmark.triangle", tone: "warning" } } : idle ? { status: { text: "Not in effect", tone: "secondary" } } : {};
const rankOf = ({ row, idle }: Shown): Line["rank"] => (row.blocked || idle ? 0 : row.from === null ? 1 : 3);

/** A setting the phone says no more of: its name, and where it opens. */
function elsewhere(held: Held, shown: Shown): Line {
  const { row, kind, part } = shown;
  const title = nameOf(shown, held);
  const item = itemOf(row, held.roam, part !== "above");
  const word = titled(kind.name).title ?? wordOf(kind.name, held.roam);
  return {
    row: {
      kind: "item",
      id: row.thing,
      title,
      subtitle: words(word !== title && word, from(held, shown), !opens(kind.name, held.roam) && COMPUTER),
      symbol: part === "above" ? item?.symbol : SYMBOLS[part],
      ...trouble(shown),
      ...(row.letIn ? { place: held.id, placeItem: row.thing } : {}),
    },
    rank: rankOf(shown),
    // A vault or the computer itself, from above: the phone has no more to say of it, nor do agents get anything by it.
    apart: (part === "machines" || part === "other") && rankOf(shown) === 3,
  };
}

const howMany = ({ switches }: Switches): string => {
  const on = switches.filter((each) => each.on).length;
  return on === switches.length ? "On" : on === 0 ? "Off" : `${on} of ${switches.length} on`;
};
/** A setting with a page of its own behind it. */
const line = (held: Held, shown: Shown, state: string | undefined, more: JsonRecord = {}): Line => ({
  row: { kind: "item", id: shown.row.thing, title: titleOf(shown, held), subtitle: words(state, from(held, shown)), symbol: SYMBOLS[shown.part as Exclude<PartName, "above">], ...trouble(shown), ...more, push: `${held.id}/setting/${shown.row.thing}` },
  rank: "status" in more ? 0 : (rankOf(shown) === 3 && state !== undefined && state !== "On" ? 2 : rankOf(shown)),
});

const PROVIDER_READS = ["info", "models"] as const;
/** What the values of a provider say, when they are what Roam's interface promises. */
type Provider = { readonly providerName: string; readonly method: string; readonly status: string; readonly catalog: { readonly kind: string } };
type Listed = { readonly rows: readonly { readonly model: string; readonly name: string }[] };
function providerIn({ info, models }: Values): { readonly info: Provider; readonly models: Listed["rows"] } | undefined {
  const { providerName, status, catalog } = (info ?? {}) as Partial<Provider>;
  const { rows } = (models ?? {}) as Partial<Listed>;
  const sound = typeof providerName === "string" && typeof status === "string" && typeof catalog?.kind === "string" && Array.isArray(rows) && rows.every((row) => typeof row?.name === "string" && typeof row.model === "string");
  return sound ? { info: info as Provider, models: rows as Listed["rows"] } : undefined;
}
/** What a provider lacks, never in an error's own words. */
const providerTrouble = ({ status, catalog }: Provider, { problem }: Values): string | undefined =>
  status !== "signedIn" ? "Needs you to sign in" : problem ? "Its key can't be read" : catalog.kind === "failed" ? "Its models can't be listed" : undefined;
const warning = (text: string): JsonRecord => ({ status: { text, symbol: "exclamationmark.triangle", tone: "warning" } });

/** The settings of a part that are things alone, with what is told of each. */
async function openThings(held: Held, part: PartName, ctx: Ctx, tries: number): Promise<Opened> {
  const mine = held.first.filter((each) => each.part === part);
  const reads = new Map(
    await Promise.all(
      mine.map(async (shown) => {
        const names = part === "models" ? PROVIDER_READS : switchFields(shown.kind.name);
        return [shown.row.thing as string, names && (await read(ctx, held, shown, names, tries, part === "models" ? ["problem"] : []))] as const;
      }),
    ),
  );
  // By the public list, as the keeper of the computers last saw them: holding one could connect to it.
  const machines = part === "machines" ? await orRefused(async () => followed((await ctx.get(Machines, { workspace: held.workspace })).machines, ctx)) : undefined;
  const lineOf = (shown: Shown): Line => {
    const { row, kind } = shown;
    const values = reads.get(row.thing)?.values();
    if (part === "models") {
      const provider = values && providerIn(values);
      if (provider === undefined) return elsewhere(held, shown);
      const { info, models } = provider;
      const wrong = providerTrouble(info, values!);
      const name = plain(info.providerName);
      return line(held, shown, words(name !== nameOf(shown, held) && name, count(models.length, "model")), wrong ? warning(wrong) : {});
    }
    if (part === "mcp" && kind.name === SERVER) return isServer(kind) && row.letIn ? line(held, shown, "On") : elsewhere(held, shown);
    if (part === "machines" && machines?.value.rows.some(({ machine, status }) => (machine as string) === row.thing && status === "unavailable")) {
      const { row: drawn } = elsewhere(held, shown);
      return { row: { ...drawn, ...warning("Can't be reached now") }, rank: 0 };
    }
    // The place's page has them, to read and to change.
    if (kind.name === SessionDefaultsKind.name && row.letIn) return { row: { ...line(held, shown, undefined).row, push: `${held.id}/defaults` }, rank: rankOf(shown) };
    const switches = values && switchesOf(kind, values);
    return switches ? line(held, shown, howMany(switches)) : elsewhere(held, shown);
  };
  return {
    sources: [...[...reads.values()].flatMap((each) => each?.sources ?? []), ...(machines ? [machines] : [])],
    draw: (shown) => ({ lines: shown.toSorted((a, b) => compareNames(a.row, b.row)).map(lineOf) }),
  };
}

/** A text the app's reader opens: `<what>.<place>.<key>`, where the key is a thing's id, or stands for the path of a file that Roam's list has at that moment. */
const TEXT = /^(text|agents|skill|prompt)\.([\w-]{1,64})\.([\w-]{1,64})$/;
type What = "agents" | "skill" | "prompt";
/** The parts with a list of files: how their texts are called, what one is while its name isn't known, the kind that says which of them count, and Roam's words for a list that can't be shown. */
const FILES = {
  instructions: { what: "agents", one: "AGENTS.md", many: "AGENTS.md files", setting: "pi.prompt.agents-files", title: "Folders for AGENTS.md files", files: "AGENTS.md files" },
  skills: { what: "skill", one: "Skill", many: "Skills", setting: "pi.prompt.skills", title: "Folders for skills", files: "skills" },
  prompts: { what: "prompt", one: "Prompt", many: "Prompts", setting: "pi.prompt.templates", title: "Folders for prompts", files: "prompt templates" },
} as const;
type FilePart = keyof typeof FILES;
const hasFiles = (part: string): part is FilePart => Object.hasOwn(FILES, part);

/** A file as a list has it: what it is called, what is said of it, and where it is. */
type Entry = { readonly title: string; readonly about?: string; readonly here: boolean; readonly from: string; readonly path: string; readonly machine: MachineId };
type Entries = { readonly entries: readonly Entry[]; readonly left: readonly { readonly name: string; readonly path: string; readonly why: string }[] };
type Found = Entries & { readonly status: string };
/** `looked`: waits until the list has looked. `moved`: it is to be opened anew. */
type List = { readonly moved?: () => boolean; readonly sources: readonly NativeWatchable<unknown>[]; readonly looked: (ctx: Ctx) => Promise<unknown>; readonly found: (on: Values) => Found };
const NOTHING: Entries = { entries: [], left: [] };
/** When a list that Roam didn't give is asked for again: it may only have been busy, or still starting. */
const AGAIN_MS = 5_000;
/** Something to follow that changes once, after `ms`. */
const once = (ms: number): NativeWatchable<unknown> => ({
  value: undefined,
  watch: async () => {
    let timer: NodeJS.Timeout | undefined;
    return {
      value: undefined,
      start: (listener) => void (timer = setTimeout(() => void listener({ kind: "value", value: undefined }, BACKGROUND_CONTEXT), ms).unref()),
      stop: async () => {
        clearTimeout(timer);
        return { kind: "stopped" };
      },
      closed: new Promise(() => {}),
    };
  },
});
/** `look`, followed, with what `entries` makes of what it found. One that Roam gives in no way known here can't be read for now. */
async function openList<F>(look: Look<F> | undefined, ctx: Ctx, entries: (found: F, on: Values) => Entries): Promise<List> {
  // A timer may be a moment early.
  const again = Date.now() + AGAIN_MS - 100;
  if (look === undefined) return { moved: () => Date.now() >= again, sources: [once(AGAIN_MS)], looked: async () => {}, found: () => ({ status: "failed", ...NOTHING }) };
  await Promise.all(look.sources.map((source) => followed(source, ctx)));
  return {
    sources: look.sources,
    looked: look.read,
    found: (on) => {
      const now: Looked<F> = look.now();
      return { status: now.kind, ...(now.kind === "found" ? entries(now, on) : NOTHING) };
    },
  };
}

/** `folder` with "~" for the home folder it is in. */
const shorter = (folder: string, home: string): string => (folder === home || folder.startsWith(`${home}/`) ? `~${folder.slice(home.length)}` : folder);

/** What Roam finds of `part` where new sessions of the place work, for the switches as they are; undefined where the person may not look. */
async function openFound(held: Held, part: FilePart, at: Workplace, ctx: Ctx): Promise<List | undefined> {
  const { machine, folder, device } = at;
  const asked = { workspace: held.workspace, machine, folder };
  const placed = (path: string) => (machine === device ? shorter(path, held.roam.local().home) : path);
  // A skill goes by its folder.
  const leftOut = (path: string, why: string) => ({ name: lastName(part === "skills" ? (parentPath(path) ?? path) : path), path: placed(path), why });
  // The home folder of another machine isn't known here.
  const root = folder || (machine === device ? held.roam.local().home : "");
  /** Where a file of the project's comes from: its own folder, or one above it that has an `.agents` folder too. */
  const ofProject = (path: string) => {
    const above = root && pathBelow(root, path) === undefined ? /^(.+)[/\\]\.(?:agents|pi)[/\\]/.exec(path)?.[1] : undefined;
    return origin(above === undefined, above && `From ${placed(above)}`);
  };
  const origin = (isHere: boolean, otherwise = "From the home folder") => ({ here: isHere, from: isHere ? "From the project's folder" : otherwise });
  return orRefused(async () => {
    if (part === "instructions")
      return openList(await agentsFilesAt(ctx, asked), ctx, ({ files }, on) => {
        // One file reached twice is read once, as the prompt does.
        const seen = new Set<number>();
        const kept = files.filter(({ source, same }) => on[source] === true && !seen.has(same) && seen.add(same));
        return {
          entries: kept.map(({ path, source }) => ({ title: lastName(path), ...(source === "workingFolder" ? origin(parentPath(path) === root, `From ${placed(parentPath(path) ?? path)}`) : origin(false)), path, machine: source === "serverGlobal" && device ? device : machine })),
          left: [],
        };
      });
    if (part === "skills")
      return openList(await skillsAt(ctx, asked), ctx, ({ skills, skipped }, on) => {
        const { offered: kept, taken } = offered(skills, on);
        return {
          entries: kept
            .filter(({ name }) => isMentionable(name))
            .map(({ name, description, path, source, disableModelInvocation }) => ({ title: name, about: words(plain(description), disableModelInvocation && "Only when mentioned with @"), ...(source === "project" ? ofProject(path) : origin(false)), path, machine })),
          left: [
            ...kept.filter(({ name }) => !isMentionable(name)).map(({ path }) => leftOut(path, "Its name is too long to mention with @")),
            ...skipped.filter(({ source }) => on[source] === true).map(({ path }) => leftOut(path, "It has no description")),
            ...taken.map(({ entry, by }) => leftOut(entry.path, `Its name is taken by ${placed(by)}`)),
          ],
        };
      });
    return openList(await templatesAt(ctx, asked), ctx, ({ templates }, on) => {
      const { offered: kept, taken } = offered(templates.filter(({ name }) => isCommand(name)), on);
      return {
        entries: kept.map(({ name, description, argumentHint, path, source }) => ({ title: `/${name}`, about: plain(words(argumentHint, description)), ...(source === "project" ? ofProject(path) : origin(false)), path, machine })),
        left: [
          ...templates.filter(({ name, source }) => on[source] === true && !isCommand(name)).map(({ path }) => leftOut(path, "Its name can't be typed after /")),
          ...taken.map(({ entry, by }) => leftOut(entry.path, `Its name is taken by ${placed(by)}`)),
        ],
      };
    });
  });
}

/**
 * What the person sees of `part`'s own setting in effect, and what is found for it. To look on another machine connects to
 * it: without `reach` that is left, and `away` names it.
 */
async function openFiles(held: Held, part: FilePart, reach: boolean, ctx: Ctx, tries: number) {
  const { setting } = FILES[part];
  const shown = held.first.find(({ row, idle }) => row.kind === setting && !idle);
  const names = switchFields(setting) ?? [];
  const values = shown && (await read(ctx, held, shown, names, tries));
  const at = values && (await orRefused(() => workplaceFor(ctx, held.workspace)));
  const away = !reach && at?.at && at.at.machine !== at.at.device ? (at.at.machine as string) : undefined;
  const list = at?.at && away === undefined ? await openFound(held, part, at.at, ctx) : undefined;
  const switches = () => (shown && values ? switchesOf(shown.kind, values.values()) : undefined);
  return {
    /** Where its agents work. */
    machine: at?.at?.machine as string | undefined,
    sources: [...(values?.sources ?? []), ...(at?.defaults ?? []), ...(list?.sources ?? [])],
    moved: () => (at?.moved() || list?.moved?.()) ?? false,
    looked: list?.looked,
    switches,
    away: () => away && (plain(held.shown().find(({ row }) => row.thing === away)?.row.name ?? "") || "another machine"),
    /** Undefined while the setting itself can't be read: then nothing is known of what it gives. */
    found: (): Found | undefined => {
      const on = switches();
      if (on === undefined || away !== undefined) return undefined;
      return list ? list.found(Object.fromEntries(on.switches.map(({ name, on }) => [name, on]))) : { status: "denied", ...NOTHING };
    },
  };
}

/** The folders of the skills that place `id`'s Settings list for this person, on the machine its agents work on (`skill-files.ts`). */
export async function skillFolders(ctx: Ctx, id: string, roam: Texts): Promise<{ readonly machine: string; readonly folders: readonly string[] } | undefined> {
  const files = await openFiles(await hold(ctx, id, roam), "skills", false, ctx, READ_TRIES);
  if (files.looked) await inTime(ctx, files.looked);
  const { home } = roam.local();
  const folders = (files.found()?.entries ?? []).flatMap(({ path }) => skillFolder(path, home) ?? []);
  return files.machine === undefined ? undefined : { machine: files.machine, folders };
}

const SAYS: Readonly<Record<string, (files: string) => string>> = {
  reading: () => "Reading…",
  failed: (files) => `The ${files} couldn't be read.`,
  denied: (files) => `The ${files} on this machine can't be shown.`,
};
async function openTexts(held: Held, part: FilePart, reach: boolean, ctx: Ctx, tries: number): Promise<Opened> {
  const { what, setting, files } = FILES[part];
  const opened = await openFiles(held, part, reach, ctx, tries);
  return {
    sources: opened.sources,
    moved: opened.moved,
    draw: (shown) => {
      const found = opened.found();
      const switches = opened.switches();
      const counts = shown.find(({ row, idle }) => row.kind === setting && !idle);
      const texts = shown
        .filter(({ row, idle }) => row.kind !== setting || idle)
        .toSorted((a, b) => b.row.level - a.row.level || compareNames(a.row, b.row))
        .map((each): Line => {
          const { row, kind } = each;
          if (!row.letIn || !(memberNames(kind.contract).state as readonly string[]).includes("text")) return elsewhere(held, each);
          // Where Roam's page may show, that is where it is changed: a page has both ways.
          if (held.roam.webPages()) return line(held, each, "On");
          return { row: { kind: "item", id: row.thing, title: nameOf(each, held), subtitle: words("On", from(held, each)), symbol: SYMBOLS[part], ...trouble(each), place: held.id, placeItem: `text.${held.id}.${row.thing}` }, rank: rankOf(each) };
        });
      return {
        lines: [
          ...texts,
          ...(found?.entries ?? []).map((entry): Line => {
            const key = keyOf(entry.path);
            return {
              row: { kind: "item", id: key, title: plain(entry.title), subtitle: [entry.about, words("On", entry.from)].filter(Boolean).join("\n"), symbol: part === "instructions" ? "doc.text" : SYMBOLS[part], place: held.id, placeItem: `${what}.${held.id}.${key}` },
              rank: entry.here ? 1 : 3,
            };
          }),
        ],
        setting: counts && (switches ? line(held, counts, howMany(switches)).row : elsewhere(held, counts).row),
        ...(switches && opened.away() ? { away: opened.away() } : {}),
        says: SAYS[found?.status ?? ""]?.(files),
        left: (found?.left ?? []).map(({ name, path, why }) => ({ kind: "item", id: `left-${keyOf(path)}`, title: plain(name), subtitle: `${plain(why)}\n${plain(path)}`, symbol: "minus.circle" })),
      };
    },
  };
}


/** How a plugin stands, in words, and whether somebody has to look at it. */
const STATES: Readonly<Record<string, readonly [says: string, needs?: true]>> = {
  loaded: ["On"],
  off: ["Off"],
  shadowed: ["Off: another copy of it runs"],
  on_pending: ["On, but not running everywhere yet", true],
  off_pending: ["Off, but still running somewhere", true],
  changed: ["On, with changes not applied yet", true],
  needs_install: ["Needs its packages installed", true],
  failed: ["Failed", true],
  refused: ["Pi Roam refuses it", true],
  refused_running: ["Pi Roam refuses it, and it still runs", true],
};
const ORIGINS: Readonly<Record<string, string>> = { earendil: "Comes with Pi Roam", installed: "Installed", yours: "Yours, in a folder" };
export const stateOf = ({ state }: PluginEntry) => STATES[state.kind] ?? ["Look at it on your computer", true];
const pluginTitle = ({ manifest, plugin }: PluginEntry) => plain(manifest?.title || manifest?.name || plugin);
const pluginKey = ({ plugin, root }: PluginEntry) => keyOf(`${plugin}\n${root}`);

/** The plugins of the whole Pi, which Roam shows its owners alone; undefined for anybody else. */
async function openPlugins(ctx: Ctx) {
  const held = await orRefused(() => ctx.get(ControlPlugins, {}));
  if (held === undefined) return undefined;
  await followed(held.plugins, ctx);
  while (held.plugins.value.moreAfter) await held.more(ctx);
  return held.plugins;
}
async function pluginsPart(held: Held, ctx: Ctx): Promise<Opened | undefined> {
  const plugins = await openPlugins(ctx);
  return (
    plugins && {
      sources: [plugins],
      draw: () => ({
        lines: plugins.value.rows
          .toSorted((a, b) => pluginTitle(a).localeCompare(pluginTitle(b), "en"))
          .map((entry): Line => {
            const [says, needs] = stateOf(entry);
            const row = { kind: "item", id: pluginKey(entry), title: pluginTitle(entry), subtitle: words(!needs && says, entry.manifest?.version && plain(entry.manifest.version, 40)), symbol: SYMBOLS.plugins, push: `${held.id}/plugin/${pluginKey(entry)}` };
            return { row: needs ? { ...row, ...warning(says) } : row, rank: needs ? 0 : entry.origin === "earendil" ? 4 : 1 };
          }),
      }),
    }
  );
}


/** `reach`: also on another machine, for a page of that part alone. */
const open = async (held: Held, part: PartName, reach: boolean, ctx: Ctx, tries: number): Promise<Opened | undefined> =>
  part === "plugins" ? pluginsPart(held, ctx) : hasFiles(part) ? openTexts(held, part, reach, ctx, tries) : held.first.some((each) => each.part === part) ? openThings(held, part, ctx, tries) : undefined;
const inOrder = (lines: readonly Line[]): JsonRecord[] => lines.toSorted((a, b) => a.rank - b.rank).map(({ row }) => row);
const FOOTERS: Partial<Record<PartName, string>> = { plugins: "The same in every project of this Pi.", mcp: "Open a server to see whether it connects." };
const said = (text: string): JsonRecord => ({ kind: "text", id: "says", text, tone: "secondary" });

/** `<id>/settings`: every section, the longer ones by their first rows. */
const settingsPage =
  (id: string, roam: Texts, draws: readonly unknown[]): Page =>
  async (ctx, tell, tries) => {
    const held = await hold(ctx, id, roam);
    const names = Object.keys(PARTS) as PartName[];
    const parts = (await Promise.all(names.map(async (name) => ({ name, opened: await open(held, name, false, ctx, tries) })))).flatMap(({ name, opened }) => (opened ? [{ name, opened }] : []));
    const access = await openAccess(ctx, held.workspace, (above) => held.title(above));
    await keep([...held.sources, ...parts.flatMap(({ opened }) => opened.sources), ...(access?.sources ?? [])], ctx, () => {
      if (!held.current() || parts.some(({ opened }) => opened.moved?.())) return undefined;
      const shown = held.shown();
      let rest = 0;
      const sections = parts.flatMap(({ name, opened }) => {
        const { lines: all, setting, says, left = [], away } = opened.draw(shown.filter(({ part }) => part === name));
        const lines = all.filter(({ apart }) => !apart);
        rest += all.length - lines.length;
        const [header, called] = PARTS[name];
        const rows = inOrder(lines);
        const long = rows.length > FULL;
        const leftOut = `${count(left.length, "file")} left out`;
        const section = [
          ...(long ? inOrder(lines.filter(({ rank }) => rank < 4)).slice(0, SHORT) : rows),
          ...(says ? [{ ...said(says), id: `${name}-says` }] : []),
          ...(long || left.length ? [{ kind: "item", id: `${name}-all`, title: long ? (away ? `All ${called}` : `All ${rows.length} ${called}`) : leftOut, ...(long && left.length ? { subtitle: leftOut } : {}), symbol: "list.bullet", push: `${id}/settings/${name}` }] : []),
          ...(away && hasFiles(name) ? [{ kind: "item", id: `${name}-away`, title: `${FILES[name].many} on ${away}`, subtitle: "Open to look", symbol: SYMBOLS[name], push: `${id}/settings/${name}` }] : []),
          ...(setting ? [setting] : []),
        ];
        const footer = away ? `Looking connects to ${away}.` : FOOTERS[name];
        return section.length ? [{ id: name, header, rows: section, ...(footer ? { footer } : {}) }] : [];
      });
      const off = held.off().toSorted(compareNames);
      return {
        title: "Settings",
        note: [
          `What agents here get, and where it is set. To change it, use Pi Roam${drawsPages(draws, roam) ? "" : " on your computer"}.`,
          ...(held.inherits() ? [] : ["This project takes nothing from the places above it."]),
        ].join(" "),
        sections: [
          ...sections,
          ...(access ? [{ id: "access", header: "Who has access", rows: access.section(id) }] : []),
          ...(off.length ? [{ id: "off", header: "Disabled here", rows: off.slice(0, LIST_MAX).map((row) => ({ kind: "value", id: `off-${row.thing}`, label: plain(row.name, 60) || wordOf(row.kind, roam), value: from(held, { row }) })) }] : []),
          ...(rest ? [{ id: "rest", rows: [{ kind: "item", id: "rest", title: `${rest} more from above`, ...(drawsPages(draws, roam) ? {} : { subtitle: "On your computer" }), symbol: "list.bullet", push: `${id}/settings/rest` }] }] : []),
        ],
      };
    }, tell, undefined, () => access?.next());
  };

/** `<id>/settings/rest`: what comes from above and is no more than a name here. */
const restPage =
  (id: string, roam: Texts): Page =>
  async (ctx, tell, tries) => {
    const held = await hold(ctx, id, roam);
    const parts = await Promise.all((["machines", "other"] as const).map(async (name) => ({ name, opened: await openThings(held, name, ctx, tries) })));
    await keep([...held.sources, ...parts.flatMap(({ opened }) => opened.sources)], ctx, () => {
      if (!held.current()) return undefined;
      const lines = parts.flatMap(({ name, opened }) => opened.draw(held.shown().filter(({ part }) => part === name)).lines.filter(({ apart }) => apart));
      return { title: "More from above", sections: [{ id: "rest", rows: inOrder(lines).slice(0, LIST_MAX) }] };
    }, tell);
  };

/** `<id>/settings/<part>`, from row `at` on: all of a section, with a search. */
const partPage =
  (id: string, name: PartName, at: number, roam: Texts): Page =>
  async (ctx, tell, tries) => {
    const held = await hold(ctx, id, roam);
    const opened = await open(held, name, true, ctx, tries);
    if (opened === undefined) throw new Gone();
    await keep([...held.sources, ...opened.sources], ctx, () => {
      if (!held.current() || opened.moved?.()) return undefined;
      const { lines, setting, says, left = [] } = opened.draw(held.shown().filter(({ part }) => part === name));
      const [title] = PARTS[name];
      const rows = inOrder(lines.filter(({ apart }) => !apart));
      const end = at + PART;
      return {
        title,
        ...(rows.length > FULL ? { search: { prompt: `Search ${title}` } } : {}),
        sections: [
          { id: name, rows: [...rows.slice(at, end), ...(says ? [said(says)] : [])], ...(rows.length > end ? { more: { title: "Load more", page: `${id}/settings/${name}/${end}` } } : {}) },
          ...(at === 0 && setting ? [{ id: "setting", rows: [setting] }] : []),
          ...(at === 0 && left.length ? [{ id: "left", header: "Left out", rows: left.slice(0, LIST_MAX) }] : []),
        ],
      };
    }, tell);
  };

const value = (id: string, label: string, text: string): JsonRecord => ({ kind: "value", id, label, value: text });
/** A list that shows its first rows, and the rest at a tap. */
const listed = (id: string, header: string, rows: readonly JsonRecord[]): JsonRecord => ({
  id,
  header,
  rows: rows.slice(0, LIST_MAX),
  ...(rows.length > LIST_FIRST ? { more: { after: LIST_FIRST, title: `All ${rows.length}` } } : {}),
  ...(rows.length > LIST_MAX ? { footer: `The first ${LIST_MAX} of ${rows.length}. Pi Roam shows them all.` } : {}),
});

const SERVER = "pi.mcp.server";
const SERVER_READS = ["status", "tools"] as const;
const isServer = ({ contract }: Kind) => SERVER_READS.every((name) => (memberNames(contract).state as readonly string[]).includes(name));
const SERVER_STATES: Readonly<Record<string, string>> = { connecting: "Connecting…", connected: "Connected", signIn: "Needs you to sign in", failed: "Can't connect" };
/**
 * How a server is reached, without anything that can be a secret: the host of its address, for a key can stand in the
 * path, the query or before the host; the bare name of its program, never what it is started with.
 */
export function reachOf(transport: unknown): readonly [label: string, value: string, note: string] | undefined {
  const { kind, url, command } = (transport ?? {}) as Readonly<Record<string, unknown>>;
  if (kind === "http" && typeof url === "string") {
    const at = URL.canParse(url) ? new URL(url) : undefined;
    return at?.host ? ["Address", `${at.protocol}//${plain(at.host)}`, "The rest of the address stays on your computer: it can hold a key."] : undefined;
  }
  const program = kind === "stdio" && typeof command === "string" ? command.split(/[/\\]/).at(-1) : undefined;
  return program !== undefined && /^[\w.@+-]{1,64}$/.test(program) && plain(program) === program ? ["Program", program, "What the program is started with stays on your computer: it can hold a key."] : undefined;
}
type Tool = { readonly name: string; readonly title?: string; readonly description?: string };

/** What the page of a setting says of it: how it stands, more `facts` beside that and a `footer` for them, and sections of its own. */
type Told = { readonly state: string; readonly note?: string | undefined; readonly facts?: readonly JsonRecord[]; readonly footer?: string | undefined; readonly sections: readonly JsonRecord[] };
/** The values of a setting's page, and what they say; undefined where the phone knows no more of it than its name. */
async function openSetting(held: Held, shown: Shown, ctx: Ctx, tries: number): Promise<{ readonly read: Read; readonly draw: (values: Values) => Told | undefined } | undefined> {
  const { kind, part, row } = shown;
  if (kind.name === "pi.prompt.instructions") {
    const text = await read(ctx, held, shown, ["text"], tries);
    return text && { read: text, draw: () => ({ state: "On", sections: [{ id: "text", rows: [{ kind: "item", id: "read", title: "Read the text", symbol: "doc.text", place: held.id, placeItem: `text.${held.id}.${row.thing}` }] }] }) };
  }
  if (kind.name === SERVER) {
    // Holding it connects to the server, as its page in Roam does: so only here, where somebody asked for it.
    const server = isServer(kind) ? await read(ctx, held, shown, SERVER_READS, tries, ["transport"]) : undefined;
    return (
      server && {
        read: server,
        draw: ({ status, tools, transport }) => {
          const state = SERVER_STATES[String((status as { kind?: unknown } | null)?.kind)];
          if (state === undefined || !Array.isArray(tools) || !tools.every((tool) => typeof tool?.name === "string")) return undefined;
          const reach = reachOf(transport);
          const rows = (tools as Tool[]).map(({ name, title, description }, at) => ({ kind: "item", id: `tool-${at}`, title: plain(name), ...(title || description ? { subtitle: plain(title || description || "") } : {}), symbol: SYMBOLS.tools }));
          return { state, facts: reach ? [value("reach", reach[0], reach[1])] : [], footer: reach?.[2], sections: rows.length ? [listed("tools", "Tools", rows)] : [] };
        },
      }
    );
  }
  if (part === "models") {
    const provider = await read(ctx, held, shown, PROVIDER_READS, tries, ["problem"]);
    return (
      provider && {
        read: provider,
        draw: (values) => {
          const found = providerIn(values);
          if (found === undefined) return undefined;
          const { info, models } = found;
          return {
            state: providerTrouble(info, values) ?? (info.method === "oauth" ? "Signed in with a subscription" : "Signed in with an API key"),
            facts: [value("provider", "Provider", plain(info.providerName))],
            sections: models.length ? [listed("models", "Models", models.map(({ name, model }, at) => ({ kind: "item", id: `model-${at}`, title: plain(name || model), ...(name && name !== model ? { subtitle: plain(model) } : {}) })))] : [],
          };
        },
      }
    );
  }
  const names = switchFields(kind.name);
  const switches = names && (await read(ctx, held, shown, names, tries));
  return (
    switches && {
      read: switches,
      draw: (values) => {
        const found = switchesOf(kind, values);
        if (found === undefined) return undefined;
        const rows = [...found.switches, ...(found.pick ? [found.pick] : [])].map(({ name, label, on }) => value(`switch-${name}`, label, on ? "On" : "Off"));
        return {
          state: howMany(found),
          note: found.does,
          sections: [
            { id: "switches", rows },
            ...(found.limits.length ? [{ id: "limits", header: "Limits", rows: found.limits.map(({ label, value: limit }, at) => value(`limit-${at}`, label, limit)) }] : []),
          ],
        };
      },
    }
  );
}

/** `<id>/setting/<thing>`: one setting that counts here. */
const settingPage =
  (id: string, thing: string, roam: Texts, draws: readonly unknown[]): Page =>
  async (ctx, tell, tries) => {
    const held = await hold(ctx, id, roam);
    const find = () => held.shown().find(({ row }) => row.thing === thing);
    const first = find();
    if (first === undefined) throw new Gone();
    const opened = await openSetting(held, first, ctx, tries);
    await keep([...held.sources, ...(opened?.read.sources ?? [])], ctx, () => {
      const shown = find();
      if (shown === undefined || shown.kind !== first.kind || shown.row.letIn !== first.row.letIn) return undefined;
      const drawn = opened?.draw(opened.read.values());
      const { row } = shown;
      const wrong = (trouble(shown).status as { text?: string } | undefined)?.text;
      return {
        title: titleOf(shown, held),
        ...(drawn?.note ? { note: drawn.note } : {}),
        sections: [
          {
            id: "setting",
            rows: [
              ...(wrong || drawn?.state ? [value("state", "State", wrong ?? drawn?.state ?? "")] : []),
              value("from", "Set in", row.from !== null || held.isGlobal() ? held.title(row.from) : "This project"),
              ...(drawn?.facts ?? []),
              ...(drawn ? [] : [{ kind: "text", id: "elsewhere", text: "Open it in Pi Roam on your computer.", tone: "secondary" }]),
            ],
            ...(drawn?.footer ? { footer: drawn.footer } : {}),
          },
          ...(drawn?.sections ?? []),
          ...(drawsPages(draws, roam) && row.letIn ? [{ id: "roam", rows: [{ kind: "item", id: "roam", title: "Change it in Pi Roam", symbol: "arrow.up.right", place: id, placeItem: thing }] }] : []),
        ],
      };
    }, tell);
  };

/** `<id>/plugin/<key>`: one plugin of this Pi. */
const pluginPage =
  (id: string, key: string, roam: Texts): Page =>
  async (ctx, tell) => {
    const held = await hold(ctx, id, roam);
    const plugins = await openPlugins(ctx);
    if (plugins === undefined) throw new Gone();
    await keep([...held.sources, plugins], ctx, () => {
      const entry = plugins.value.rows.find((each) => pluginKey(each) === key);
      if (entry === undefined) throw new Gone();
      const { manifest, origin, needs } = entry;
      const [says, wrong] = stateOf(entry);
      return {
        title: pluginTitle(entry),
        ...(manifest?.description ? { note: plain(manifest.description, 500) } : {}),
        sections: [
          {
            id: "plugin",
            rows: [
              value("state", "State", says),
              ...(manifest?.version ? [value("version", "Version", plain(manifest.version, 40))] : []),
              value("origin", "From", ORIGINS[origin] ?? "Another place"),
              ...(needs > 0 ? [value("needs", "Waits for", `${count(needs, "plugin")} that ${needs === 1 ? "is" : "are"} off`)] : []),
            ],
            footer: wrong ? "Plugins in Pi Roam, on your computer, says more and lets you act on it." : "The same in every project of this Pi.",
          },
        ],
      };
    }, tell);
  };

/** The page of `oppi.place.page` that `name` is, when it is one of these. */
export function settingsScreen(name: string, roam: Texts, draws: readonly unknown[] = []): Page | undefined {
  const [id = "", kind, which, from = "0", more] = name.split("/");
  if (more !== undefined) return undefined;
  if (kind === "settings") {
    if (which === undefined) return settingsPage(id, roam, draws);
    if (which === "rest" && from === "0") return restPage(id, roam);
    return Object.hasOwn(PARTS, which) && /^\d{1,6}$/.test(from) ? partPage(id, which as PartName, Number(from), roam) : undefined;
  }
  if (which === undefined || from !== "0") return undefined;
  return kind === "setting" ? settingPage(id, which, roam, draws) : kind === "plugin" ? pluginPage(id, which, roam) : undefined;
}


/** `path`: where it is, for what it links to beside it. */
type Text = { readonly title: string; readonly text?: string; readonly message?: string; readonly path?: string };
const NOT_NOW = "It can't be read now.";

/** What a skill's and a prompt's file begins with: its name and description, which its row says. The app's reader would draw them as headings. */
const FRONT_MATTER = /^---\r?\n[^]*?\r?\n---[ \t]*(?:\r?\n\s*|$)/;
/** The text of a file one of Roam's lists has, `whole` or without its front matter, as the person may read it, and never one that holds credentials. */
async function textOf({ title, path, machine }: Entry, whole: boolean, { workspace, roam }: Held, ctx: Ctx): Promise<Text> {
  try {
    // For Oppi's rule on credentials; the file may lie elsewhere than its link.
    const { files, isRefused, release } = await openRoot(ctx, { kind: "workspace", workspace, machine, folder: parentPath(path) ?? path }, roam.local());
    try {
      const { path: real, kind, size } = await files.info({ path }, ctx);
      if (isRefused(path) || isRefused(real)) return { title, message: CREDENTIAL_REFUSED };
      const content = kind === "file" ? await files.read({ path: real }, ctx) : undefined;
      if (content?.kind !== "text") return { title, message: content ? "It is too long to show here, or no text." : NOT_NOW };
      return holdsKey(Buffer.from(content.text), size) ? { title, message: CREDENTIAL_REFUSED } : { title, text: whole ? content.text : content.text.replace(FRONT_MATTER, "") };
    } finally {
      release();
    }
  } catch (error) {
    if (ctx.abortSignal?.aborted) throw error;
    return { title, message: NOT_NOW };
  }
}

/** The text item `id` names, for whom may read it now; undefined for one that isn't there, or no such id. */
async function openText(id: string, roam: Texts, ctx: Ctx, tries: number): Promise<{ readonly sources: readonly NativeWatchable<unknown>[]; readonly read: () => Promise<Text | undefined> } | undefined> {
  const [, what, place = "", key = ""] = TEXT.exec(id) ?? [];
  if (what === undefined) return undefined;
  if (what === "text") {
    const found = await named(key, ctx);
    if (found) await followed(found.names, ctx);
    const kind = found && roam.kinds.value.get(found.row.kind)?.value;
    if (found === undefined || kind?.name !== "pi.prompt.instructions") return undefined;
    const text = await read(ctx, { workspace: place as WorkspaceId }, { row: { thing: found.row.thing, letIn: true }, kind }, ["text"], tries);
    return {
      sources: [found.names, roam.kinds, ...(text?.sources ?? [])],
      read: async () => {
        const [now] = found.names.value.rows;
        if (now === undefined || roam.kinds.value.get(now.kind)?.value !== kind) return undefined;
        const { text: said } = text?.values() ?? {};
        const title = plain(now.name) || "Instructions";
        return typeof said === "string" ? { title, text: said } : { title, message: "Open it in Pi Roam on your computer." };
      },
    };
  }
  const part = (Object.keys(FILES) as FilePart[]).find((each) => FILES[each].what === (what as What))!;
  const held = await hold(ctx, place, roam);
  const files = await openFiles(held, part, true, ctx, tries);
  // One that takes longer is read once its list tells.
  if (files.looked) await inTime(ctx, files.looked).catch((error: unknown) => (error instanceof Late ? undefined : Promise.reject(error)));
  let title: string = FILES[part].one;
  return {
    sources: [...held.sources, ...files.sources],
    read: async () => {
      if (!held.current() || files.moved()) return undefined;
      const found = files.found();
      const entry = found?.entries.find(({ path }) => keyOf(path) === key);
      if (entry) title = plain(entry.title);
      // Its machine is away, or not reached yet: the file may still be there.
      else if (found && found.status !== "found") return { title, message: NOT_NOW };
      const text = entry && (await textOf({ ...entry, title }, part === "instructions", held, ctx));
      return text?.text !== undefined && entry?.machine === files.machine ? { ...text, path: entry!.path } : text;
    },
  };
}

/** Entry `oppi.item` for a text of a place's Settings; undefined for any other item. */
export const textPage = (id: string, draws: readonly unknown[], roam: Texts): Page | undefined =>
  TEXT.test(id)
    ? async (ctx, tell, tries) => {
        const opened = await openText(id, roam, ctx, tries);
        const first = await opened?.read();
        if (opened === undefined || first === undefined) throw new Gone();
        await keep(opened.sources, ctx, async () => {
          const text = await opened.read();
          if (text === undefined) return undefined;
          // No thing of Roam's, and pins are of those (`pins.ts`).
          const said = { title: text.title, pinnable: false };
          if (text.text === undefined || !draws.includes("file")) return { ...said, show: "elsewhere", message: text.message ?? "Open it in Pi Roam on your computer." };
          const bytes = Buffer.from(text.text);
          return { ...said, show: "file", name: fileName(text.title, "md"), rev: createHash("sha256").update(bytes).digest("base64url").slice(0, 16), bytes: bytes.length, ...(text.path ? { path: text.path } : {}) };
        }, tell);
      }
    : undefined;

/** The same text's content for the app's reader, as it is now; undefined for one that can't be read, and for any other item. */
export async function textContent(id: string, roam: Texts, ctx: Ctx): Promise<HttpResponse | undefined> {
  if (!TEXT.test(id)) return undefined;
  const text = await (await openText(id, roam, ctx, READ_TRIES))?.read();
  return text?.text === undefined ? undefined : { ...bytesAnswer(fileType("x.md"), Buffer.from(text.text)), headers: { "Cache-Control": "no-store" } };
}
