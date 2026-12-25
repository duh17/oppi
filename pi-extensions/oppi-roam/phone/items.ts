// What a place holds (documents, boards, other plugins' things) as the app shows it. Everything here goes by the names
// Roam's public list of kinds gives: no kind's contract is imported, so a plugin can come, go or change while a phone
// is connected.

import { createHash } from "node:crypto";
import {
  arr,
  checkValue,
  type ComposeContext,
  type Contract,
  type Ctx,
  keyedEntries,
  memberNames,
  type NativeWatchable,
  obj,
  opt,
  type RegistryTable,
  type Static,
  str,
  type TableItem,
  TargetNames,
  type TargetThing,
  type ThingListRow,
  until,
  withAbortSignal,
  type WorkspaceId,
} from "@earendil-works/pi-roam/v1";
import type { ThingKinds } from "@earendil-works/pi-roam/v1/server";
import { fileType, type JsonRecord } from "../core/oppi.js";
import type { ChosenIcons } from "../icons/chosen.ts";
import { bytesAnswer } from "./files.ts";
import { Gone, keep, type Pace, type Page } from "./follow.ts";
import { cut } from "./text.ts";
import { ThingPage } from "../page/contract.ts";
import { oppiMobile } from "../plugin.ts";

const NAME = str({ min: 1, max: 100 });
/**
 * How the app shows the things of a kind. `from` names what holds the content: a state member, or a method that takes
 * `{}`, then fields of its value (`readText.markdown`).
 */
const Display = obj({
  kind: str({ min: 1 }),
  /** The word a person reads for one; left out, the end of the kind's name. */
  type: opt(NAME),
  /** Of the names in Oppi's `extension-surface-icons.ts`. */
  symbol: opt(NAME),
  /** A file for the app's reader: text, or bytes. `follow`: the state member that changes with what a method answers. */
  file: opt(obj({ extension: str({ pattern: "^[a-z0-9]{1,16}$" }), from: NAME, follow: opt(NAME) })),
  /** Else a native page of labelled values. */
  rows: opt(arr(obj({ label: NAME, from: NAME }), { min: 1, max: 100 })),
});
export type Display = Static<typeof Display>;

/** The displays by kind. Any plugin may contribute an array of them; the first by plugin name keeps a kind. */
export const Displays = oppiMobile.registry<readonly Display[], ReadonlyMap<string, TableItem<Display>>>("displays", { version: 1 });

/** Composes `Displays`: other plugins' values come unchecked, and a throw here would leave phones waiting. */
export function composeDisplays(table: RegistryTable<readonly Display[]>, { report }: ComposeContext) {
  const sound = table.filter(({ value, plugin }) => {
    let wrong: string | undefined;
    try {
      wrong = checkValue(arr(Display), value);
    } catch {
      wrong = "reading them throws";
    }
    if (wrong) report({ message: `its displays are no displays: ${wrong}`, plugins: [plugin] });
    return !wrong;
  });
  return keyedEntries(sound, (displays) => Object.fromEntries(displays.map((each) => [each.kind, each])), report);
}

/** What this plugin contributes: Roam's own kinds that are a file as they are, and symbols for the rest. */
export const ROAM_DISPLAYS: readonly Display[] = [
  {
    kind: "pi.markdown-documents.document",
    symbol: "doc.text",
    file: { extension: "md", from: "readText.markdown", follow: "text" },
  },
  { kind: "pi.canvas.board", symbol: "rectangle.3.group" },
  { kind: "pi.html-widgets.widget", symbol: "sparkles.rectangle.stack" },
];

type KindTable = ReturnType<NonNullable<(typeof ThingKinds)["~types"]>>;
type Kind = KindTable extends ReadonlyMap<unknown, TableItem<infer K>> ? K : never;

/** The registries items are read by; `Roam` also has the projects' icons, and whether their web pages may show, which `settings` decide. */
export type Kinds = {
  readonly kinds: NativeWatchable<KindTable>;
  readonly displays: NativeWatchable<ReadonlyMap<string, TableItem<Display>>>;
};
export type Roam = Kinds & { readonly icons: NativeWatchable<ChosenIcons>; readonly settings: NativeWatchable<unknown>; readonly webPages: () => boolean };

/**
 * Whether things of `kind` set up a place (models, tools, instructions, defaults, machines) and are no content of it.
 * Roam decides this on its own page (`thingPage`'s `configuration`), which no server code reads; what such kinds share
 * here: one applies per place, or only below it; Pi has one from the start; it implements an interface; or agents need a
 * higher role than people to make or use one, Roam's way to keep agents from changing what they may do. A display of
 * the kind overrides this.
 */
export function isSetting(kind: Kind): boolean {
  const ticks = Object.values(kind.atLeast).map(({ people, agents }) => people.rung === agents.rung);
  const alike = kind.make === undefined || kind.make.atLeast.people === kind.make.atLeast.agents;
  return kind.override || kind.appliesOnlyBelow || kind.seed !== undefined || kind.interface !== undefined || !alike || ticks.includes(false);
}

export type Item = { readonly id: string; readonly title: string; readonly symbol: string; readonly type: string };

/** The word a person reads for things of `kind`. */
export function wordOf(kind: string, { displays }: Pick<Kinds, "displays">): string {
  const word = kind.slice(kind.lastIndexOf(".") + 1).replaceAll(/[-_]/g, " ");
  return displays.value.get(kind)?.value.type ?? word.charAt(0).toUpperCase() + word.slice(1);
}

/** Whether the phone shows more of a thing of `kind` than where it opens. */
export function opens(kind: string, { displays, webPages }: Pick<Roam, "displays" | "webPages">): boolean {
  const display = displays.value.get(kind)?.value;
  return display?.file !== undefined || display?.rows !== undefined || webPages();
}

/** A thing as its place's page has it, `setting` for the page of its settings; none for one of the other sort, or while its plugin is away. */
export function itemOf(row: ThingListRow, roam: Roam, setting = false): Item | undefined {
  const { kinds, displays } = roam;
  const kind = kinds.value.get(row.kind)?.value;
  const display = displays.value.get(row.kind)?.value;
  if (kind === undefined || (display === undefined && isSetting(kind)) !== setting) return undefined;
  const type = wordOf(row.kind, roam);
  // Said on the row, or a tap would lead nowhere.
  return { id: row.thing, title: row.name, symbol: display?.symbol ?? "doc", type: opens(row.kind, roam) ? type : `${type} · on computer` };
}

/** The largest file an item is shown as: it is read whole into memory, here and on the phone. */
const FILE_MAX = 20 * 1024 * 1024;

/** How long a display's member may take: a plugin's method may never answer. */
const READ_MS = 5000;
export class Late extends Error {}
/** What `work` answers within `READ_MS`; past it, its context ends, so no call stays open. */
export const inTime = <T>(ctx: Ctx, work: (ctx: Ctx) => Promise<T>) =>
  new Promise<T>((resolve, reject) => {
    const late = new AbortController();
    const timer = setTimeout(() => {
      reject(new Late("Its plugin didn't answer in time."));
      late.abort();
    }, READ_MS);
    work(withAbortSignal(late.signal, ctx) as Ctx)
      .then(resolve, reject)
      .finally(() => clearTimeout(timer));
  });

type Members = Readonly<Record<string, unknown>>;
/** Thing `id` held as the person, by its kind's name. */
type Held = {
  readonly row: TargetThing;
  readonly display: Display | undefined;
  readonly names: NativeWatchable<{ readonly rows: readonly Held["row"][] }>;
  /** Whether what was read to hold it is still so. */
  readonly current: () => boolean;
  /** The value at `from`; undefined when this version of its kind, or the person's role, has no such member. */
  readonly read: (from: string) => Promise<unknown>;
  readonly state: (from: string | undefined) => NativeWatchable<unknown> | undefined;
};

/** An id, as Roam makes them. They go to Roam as one text joined by commas. */
export const ID = /^[\w-]{1,64}$/;

/** Thing `id` where it lives now, for whom may see it, and what tells of its changes. */
export async function named(id: string, ctx: Ctx): Promise<Pick<Held, "names" | "row"> | undefined> {
  if (!ID.test(id)) return undefined;
  const names = (await ctx.get(TargetNames, { workspaces: "", things: id, at: "" as WorkspaceId })).things;
  const [row] = (await until(names, () => true, ctx)).rows;
  return row && { names, row };
}

async function hold(id: string, { kinds, displays }: Kinds, ctx: Ctx): Promise<Held | undefined> {
  const found = await named(id, ctx);
  if (found === undefined) return undefined;
  const { names, row } = found;
  const kind = kinds.value.get(row.kind)?.value;
  const display = displays.value.get(row.kind)?.value;
  const contract: Contract | undefined = display && kind?.contract;
  const ref = contract && ((await ctx.get(contract, { workspace: row.workspace, thing: row.thing } as never)) as unknown as Members);
  const members = contract && memberNames(contract);
  const state = (from = "") => {
    const [member = ""] = from.split(".");
    return members?.state.includes(member) ? (ref?.[member] as NativeWatchable<unknown> | undefined) : undefined;
  };
  return {
    row,
    display,
    names,
    current: () => {
      const [now] = names.value.rows;
      const same = now?.workspace === row.workspace && now.name === row.name;
      return same && kinds.value.get(row.kind)?.value === kind && displays.value.get(row.kind)?.value === display;
    },
    state,
    read: async (from) => {
      const [member = "", ...fields] = from.split(".");
      const held = state(from);
      const method = members?.methods.includes(member) ? (ref?.[member] as ((args: object, ctx: Ctx) => Promise<unknown>) | undefined) : undefined;
      const value = await inTime(ctx, async (own) => (held ? until(held, () => true, own) : method?.({}, own)));
      return fields.reduce<unknown>((at, field) => (at as Members | null | undefined)?.[field], value);
    },
  };
}

/** The held thing as a file, when its display says so and its content is there. */
async function fileOf({ row, display, read }: Held): Promise<{ name: string; bytes: Uint8Array } | undefined> {
  if (display?.file === undefined) return undefined;
  const content = await read(display.file.from);
  const bytes = typeof content === "string" ? Buffer.from(content) : content;
  if (!(bytes instanceof Uint8Array) || bytes.length > FILE_MAX) return undefined;
  return { name: fileName(row.name, display.file.extension), bytes };
}
/** The name of a file with a thing's or a text's `title`: the app's reader goes by its `extension`. */
export function fileName(title: string, extension: string): string {
  const ending = `.${extension}`;
  const name = title.replaceAll(/[/\\\p{Cc}]/gu, "-").slice(0, 200) || "Untitled";
  return name.toLowerCase().endsWith(ending) ? name : name + ending;
}

/** The held thing as a page of labelled values, when its display says so and each value is there. */
async function rowsOf({ row, display, read }: Held): Promise<JsonRecord | undefined> {
  if (display?.rows === undefined) return undefined;
  const rows: JsonRecord[] = [];
  for (const [index, { label, from }] of display.rows.entries()) {
    const value = await read(from);
    if (!["string", "number", "boolean"].includes(typeof value)) return undefined;
    rows.push({ kind: "value", id: String(index), label, value: cut(String(value), 1000) });
  }
  return { title: row.name, sections: [{ id: "values", rows }] };
}

/** Typing changes a document many times a second. */
const TYPING: Pace = { quiet: 300, most: 1000 };
/** Runs of a page a plugin's failing member is tried in before the item goes a step down. */
export const READ_TRIES = 4;

/** Entry `oppi.item`: item `id` at the highest step the app `draws` and this Pi can offer. */
export const itemPage =
  (id: string, draws: readonly unknown[], roam: Roam): Page =>
  async (ctx, tell, tries) => {
    const held = await hold(id, roam, ctx);
    if (held === undefined) throw new Gone();
    const { row, display } = held;
    const title = row.name;
    /** What a step reads; none for a member that never answered, or failed in run after run: after a change it may be back. */
    const step = async <T>(name: string, read: (held: Held) => Promise<T>): Promise<T | undefined> => {
      if (!draws.includes(name)) return undefined;
      try {
        return await read(held);
      } catch (error) {
        if (!held.current() || (tries < READ_TRIES && !(error instanceof Late))) throw error;
        return undefined;
      }
    };
    const shown = async (): Promise<JsonRecord> => {
      const file = await step("file", fileOf);
      if (file) {
        const rev = createHash("sha256").update(file.bytes).digest("base64url").slice(0, 16);
        return { title, show: "file", name: file.name, rev, bytes: file.bytes.length };
      }
      const page = await step("page", rowsOf);
      if (page) return { title, show: "page", page };
      if (draws.includes("dressed") && roam.webPages()) return { title, show: "dressed", path: `/at/w/${row.workspace}/t/${row.thing}?app=${ThingPage}` };
      // A kind's main view goes by the kind's name. Asked for, it shows without Roam's app around it; else Roam picks.
      if (draws.includes("web") && roam.webPages())
        return { title, show: "web", path: `/at/w/${row.workspace}/t/${row.thing}?view=${row.kind}` };
      return { title, show: "elsewhere", message: "Open it in Pi Roam on your computer." };
    };
    const follows = [display?.file?.follow, display?.file?.from, ...(display?.rows ?? []).map(({ from }) => from)];
    const sources = follows.flatMap((from) => held.state(from) ?? []);
    const draw = async () => (held.current() ? shown() : undefined);
    await keep([held.names, roam.kinds, roam.displays, roam.settings, ...sources], ctx, draw, tell, TYPING);
  };

/** An item's file for the app's reader, as it is now. */
export async function itemContent(id: string, kinds: Kinds, ctx: Ctx) {
  const held = await hold(id, kinds, ctx);
  const file = held && (await fileOf(held));
  if (file === undefined) return undefined;
  return { ...bytesAnswer(fileType(file.name), file.bytes), headers: { "Cache-Control": "no-store" } };
}
