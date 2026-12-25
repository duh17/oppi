// Session defaults on the phone: the model, thinking level and folder new sessions of a place start with. Roam keeps
// them in one thing per place, and the nearest at or above a place applies whole. Read and changed as the signed-in
// person, by rows and buttons that every app build with places draws, and by the few routes the app's model picker asks.

import {
  type Ctx,
  idOf,
  isChordError,
  type NativeWatchable,
  PI_WORKSPACE,
  sleep,
  type ThingListRow,
  ThingsList,
  until,
  Workspace,
  type WorkspaceId,
  withTicks,
} from "@earendil-works/pi-roam/v1";
import { Machines, ThisDevice } from "@earendil-works/pi-roam/v1/environments";
import { Files } from "@earendil-works/pi-roam/v1/files";
import { SessionModels } from "@earendil-works/pi-roam/v1/providers";
import type { HttpRequest } from "@earendil-works/pi-roam/v1/server";
import { FIRST_DEFAULTS, type SessionDefaults, SessionDefaultsKind } from "@earendil-works/pi-roam/v1/sessions";
import type { JsonRecord } from "../core/oppi.js";
import { messageKeyOf } from "./browse.ts";
import { tellDefault } from "./consent.ts";
import { inFull } from "./folders.ts";
import { Gone, isGone, keep, type Page, refused } from "./follow.ts";
import type { Act, Acted } from "./part-pages.ts";
import { MORE, openPlaces, placesOf, placeRows } from "./places.ts";
import type { Screens } from "./screens.ts";
import { endpointHosts } from "./sharing.ts";
import { allowed, type AsServer, choiceForNew, defaultModelIn, mayStartIn, type Model, modelsIn, providersIn } from "./session.ts";

/** Roam's thinking levels, in the app's words. */
const LEVELS: Readonly<Record<string, string>> = { off: "Off", minimal: "Minimal", low: "Low", medium: "Medium", high: "High", xhigh: "XHigh", max: "Max" };
const CHANGE = "change Session defaults";

/** `source`, followed as long as `ctx` lasts: Roam's lists have a value only while something follows them. */
async function followed<S extends NativeWatchable<unknown>>(source: S, ctx: Ctx): Promise<S> {
  (await source.watch(ctx)).start(async () => {});
  return source;
}

/**
 * The defaults at place `id`, held as the person: the place's `own`, and the nearest ones `above` it. `Gone` for a
 * place they aren't let in to.
 */
async function hold(ctx: Ctx, id: string) {
  const tree = await followed(await openPlaces(ctx), ctx);
  const place = placesOf(tree.value.rows).get(id);
  if (!place?.here) throw new Gone();
  const workspace = id as WorkspaceId;
  const [at, { list }, offers] = await Promise.all([
    ctx.get(Workspace, { workspace }),
    ctx.get(ThingsList, { workspace, kind: SessionDefaultsKind.name, from: "" }),
    ctx.get(SessionModels, { workspace, agents: "new" }),
  ]);
  const makes = withTicks(at, "present")?.makes;
  await Promise.all([followed(list, ctx), followed(offers.listed, ctx)]);
  // Nearest first. One from above that is disabled here doesn't apply.
  const applying = () => list.value.rows.filter(({ hidden }) => !hidden).reverse();
  const open = async (row: ThingListRow) => {
    const thing = idOf(SessionDefaultsKind, row);
    if (thing === undefined) return [];
    const ref = await ctx.get(SessionDefaultsKind.contract, { workspace, thing });
    return [{ row, ref, defaults: await followed(allowed(withTicks(ref, "read"), "see its Session defaults").defaults, ctx) }];
  };
  const rows = applying();
  const all = (await Promise.all(rows.map(open))).flat();
  const own = all.find(({ row }) => row.from === null);
  const above = all.find(({ row }) => row.from !== null);
  const titleOf = (each: string) => placesOf(tree.value.rows).get(each)?.title;
  return {
    id,
    workspace,
    at,
    own,
    above,
    offers,
    title: () => titleOf(id) ?? place.title,
    /** The place the ones above are set at, by its name. */
    from: () => above && (titleOf(above.row.from ?? "") ?? "a place above"),
    /** What a session made here on the phone starts with, and the place that is set at, by its name; none for its own. */
    start: (models: readonly Model[]) => {
      const start = choiceForNew(all.map(({ row, defaults }) => ({ from: row.from, choice: defaults.value.model })), models);
      return start && { ...start, isSet: start.from !== undefined, from: start.from ? (titleOf(start.from) ?? "a place above") : undefined };
    },
    values: (): SessionDefaults => (own ?? above)?.defaults.value ?? FIRST_DEFAULTS,
    /** Whether the person may change them here: the place's own, or by making its own. */
    canSet: () => (own ? withTicks(own.ref, "edit") !== undefined : (makes?.value.includes(SessionDefaultsKind.name) ?? false)),
    /** Whether what is held is still what applies here. */
    current: () => {
      const now = applying();
      return now.length === rows.length && now.every(({ thing }, index) => thing === rows[index]?.thing);
    },
    /** The models a new session here may use: the same for everyone let in, which `offers` was held for. */
    models: (asServer: AsServer) => asServer((root) => modelsIn(root, workspace, "new")),
    sources: [tree, list, offers.listed, offers.complete, ...(makes ? [makes] : []), ...all.map(({ defaults }) => defaults)] as NativeWatchable<unknown>[],
  };
}
type Held = Awaited<ReturnType<typeof hold>>;

/** Changes `fields` at the place itself. One without its own gets them, starting from the values in effect there. */
async function change({ own, at, canSet, values }: Held, fields: Partial<SessionDefaults>, ctx: Ctx): Promise<void> {
  if (own) return void (await allowed(withTicks(own.ref, "edit"), CHANGE).setFields(fields, ctx));
  const { makeThing } = allowed(canSet() ? withTicks(at, "make") : undefined, CHANGE);
  await makeThing({ kind: SessionDefaultsKind.name, name: "Session defaults", input: { defaults: { ...values(), ...fields } } }, ctx).catch((error: unknown) => {
    // The later of two first changes, before Roam makes the thing or as it does: `canSet` had just let the person.
    if (["oneHere", "mayNotMake"].includes(messageKeyOf(error) ?? "")) throw new Error("Someone just changed this. Try again.");
    throw error;
  });
}

/** Sets the model, keeping the thinking level, or the level, keeping the model, as Roam's own pickers do. */
async function choose(held: Held, models: readonly Model[], { model, thinking }: { model?: unknown; thinking?: unknown }, ctx: Ctx): Promise<void> {
  if (model === undefined && thinking === undefined) throw new Error("Name a model or a thinking level.");
  // Never the first model offered in its place: a changed level would make that the choice for good.
  const start = held.start(models);
  const now = start?.isSet ? start.choice : null;
  const picked = models.find(({ id }) => id === model);
  if (model !== undefined && picked === undefined) throw new Error("This model isn't offered here any more. Choose another.");
  const choice = picked ? { provider: picked.thing, model: picked.model } : now;
  if (choice === null) throw new Error("Choose a model first.");
  const level = thinking ?? now?.thinking ?? "medium";
  if (typeof level !== "string" || !Object.hasOwn(LEVELS, level)) throw new Error("There is no such thinking level.");
  await change(held, { model: { provider: choice.provider, model: choice.model, thinking: level } as SessionDefaults["model"] }, ctx);
}

/**
 * How a place goes back to what applies above it. Its own defaults go; but a project's are a fixed part of it, so it can
 * only take over the model from above, which `copies` says. One that chose no model has the one above already.
 */
function wayBack({ own, above, at, canSet }: Held): { readonly copies: boolean } | undefined {
  if (!own || !above) return undefined;
  if (!own.row.fixed && own.row.kept === null && own.row.places && withTicks(at, "move")) return { copies: false };
  const [mine, theirs] = [own.defaults.value.model, above.defaults.value.model];
  const same = mine?.provider === theirs?.provider && mine?.model === theirs?.model && mine?.thinking === theirs?.thinking;
  return canSet() && mine !== null && !same ? { copies: true } : undefined;
}

/** The computers where the person and new sessions here may work, and This device's id. */
async function computers(ctx: Ctx, workspace: WorkspaceId) {
  const [{ machines }, devices] = await Promise.all([ctx.get(Machines, { workspace }), ctx.get(ThingsList, { workspace, kind: ThisDevice.name, from: "" })]);
  await Promise.all([followed(machines, ctx), followed(devices.list, ctx)]);
  return {
    machines,
    usable: () => machines.value.rows.filter(({ access, agentsWork }) => access === "use" && agentsWork),
    device: devices.list.value.rows.at(-1)?.thing as string | undefined,
    sources: [machines] as NativeWatchable<unknown>[],
  };
}
type Computers = Awaited<ReturnType<typeof computers>>;

/** Where new sessions work, folder first, as Roam's Settings say it. */
function folderWords(location: SessionDefaults["location"], { machines, device }: Computers): string {
  const machine = (location?.kind === "folder" ? location.location.machine : location?.machine) ?? device;
  const name = machines.value.rows.find((row) => row.machine === machine)?.name ?? "a computer not available here";
  return `${location?.kind === "folder" ? location.location.folder : "Scratch folder"} · ${name}`;
}

/** What a new session starts with, in words, and the place above that sets it, if one does. */
function modelWords(held: Held, models: readonly Model[]) {
  const start = held.start(models);
  if (start === undefined) return { name: "No model", level: undefined, note: undefined, isSet: false, from: undefined };
  const { isSet, from } = start;
  return {
    name: start.model?.name ?? start.choice.model,
    // A model that can't think has no level, and one nobody chose none that is set.
    level: !isSet || start.model?.reasoning === false ? undefined : start.choice.thinking,
    note: !isSet ? "First model offered" : start.model ? undefined : "Not offered here any more",
    isSet,
    from,
  };
}

/** What a page needs beside the defaults and the models: the computers, or nothing. */
type More = { readonly sources: readonly NativeWatchable<unknown>[] };
const nothing = async (): Promise<More> => ({ sources: [] });
type Draw<M extends More = More> = (held: Held, models: readonly Model[], more: M) => JsonRecord;
/** `draw`'s page of the defaults at place `id`, kept as they change. */
const page =
  <M extends More>(id: string, asServer: (ctx: Ctx) => AsServer, load: (ctx: Ctx, workspace: WorkspaceId) => Promise<M>, draw: Draw<M>): Page =>
  async (ctx, tell) => {
    const held = await hold(ctx, id);
    const more = await load(ctx, held.workspace);
    await keep([...held.sources, ...more.sources], ctx, async () => {
      const models = await held.models(asServer(ctx));
      return held.current() ? draw(held, models, more) : undefined;
    }, tell);
  };

/** Between two reads of the defaults on a place's page, and the longest while they fail. */
const AGAIN_MS = 250;
const RARELY_MS = 30_000;

/** A place's page with its Session defaults at the end, before the way to the rest. The place shows first, and whatever becomes of these. */
const withDefaults =
  (id: string, place: Page, asServer: (ctx: Ctx) => AsServer): Page =>
  async (ctx, tell, tries) => {
    let shown: JsonRecord | undefined;
    let section: JsonRecord | undefined;
    let over = false;
    const both = () => {
      if (!shown || over) return;
      const sections = shown.sections as JsonRecord[];
      const rest = sections.filter(({ id }) => id === MORE);
      tell(section ? { ...shown, sections: [...sections.filter(({ id }) => id !== MORE), section, ...rest] } : shown);
    };
    const defaults = page(id, asServer, nothing, (held, models) => {
      const { name, level, note, isSet, from: place } = modelWords(held, models);
      const from = place ? `From ${place}` : isSet ? "Set here" : "Nothing set";
      return {
        id: "defaults",
        header: "Session defaults",
        rows: [{ kind: "item", id: "defaults", title: level ? `${name} · ${LEVELS[level]}` : name, subtitle: note ? `${from} · ${note}` : from, symbol: "gearshape", push: `${id}/defaults` }],
      };
    });
    const follow = async () => {
      for (let wait = AGAIN_MS; !over; ) {
        try {
          await defaults(ctx, (value) => {
            section = value;
            wait = AGAIN_MS;
            both();
          }, 0);
        } catch (error) {
          if (over) return;
          section = undefined;
          both();
          if (isGone(error) || refused(error)) return;
          wait = Math.min(wait * 2, RARELY_MS);
        }
        await sleep(wait, ctx).catch(() => {});
      }
    };
    // It takes every failure itself, and ends with the place's run.
    void follow();
    try {
      await place(ctx, (value) => {
        shown = value;
        both();
      }, tries);
    } finally {
      over = true;
    }
  };

/** The defaults of a place, each to change where the person may. */
const defaultsPage: Draw<Computers> = (held, models, places) => {
  const { name, level, note, from: modelFrom } = modelWords(held, models);
  const [title, from, may, back] = [held.title(), held.from(), held.canSet(), wayBack(held)];
  const row = (id: string, label: string, value: string) =>
    may ? { kind: "item", id, title: label, subtitle: value, push: `${held.id}/defaults/${id}` } : { kind: "value", id, label, value };
  // The header says where the defaults are set; the model may come from further up.
  const model = [name, modelFrom && modelFrom !== (held.own ? undefined : from) ? `From ${modelFrom}` : undefined, note].filter(Boolean).join(" · ");
  const options = Object.entries(LEVELS).map(([value, title]) => ({ value, title }));
  const thinking = { id: "thinking", label: "Thinking", ...(may ? { kind: "choice", value: level, options, action: "thinking" } : { kind: "value", value: LEVELS[level ?? ""] }) };
  const footer = !may ? "Your role here doesn't let you change them." : held.own ? undefined : `A change here is for ${title} alone.`;
  return {
    title: "Session defaults",
    note: "New sessions inherit these defaults. Existing sessions keep their settings.",
    sections: [
      {
        id: "start",
        header: held.own ? `Set in ${title}` : from ? `From ${from}` : "Nothing set",
        rows: [row("model", "Model", model), ...(level ? [thinking] : []), row("folder", "Folder", folderWords(held.values().location, places))],
        ...(footer ? { footer } : {}),
      },
      ...(back?.copies
        ? [
            {
              id: "back",
              rows: [{ kind: "button", id: "inherit", title: `Use ${from}'s model and thinking`, action: "inherit" }],
              footer: `A project keeps defaults of its own: a later change in ${from} doesn't reach it.`,
            },
          ]
        : []),
      ...(back?.copies === false
        ? [
            {
              id: "back",
              rows: [
                {
                  kind: "button",
                  id: "inherit",
                  title: "Use inherited",
                  action: "inherit",
                  role: "destructive",
                  confirm: { title: `Use the defaults from ${from}?`, message: `What is set in ${title} goes: model, thinking, folder, sharing and the view sessions open with.`, button: "Use inherited" },
                },
              ],
            },
          ]
        : []),
    ],
  };
};

/** The models to choose from, by provider, the nearest first. */
const modelPage: Draw = (held, models) => {
  // The first model offered is nobody's choice: it can still be chosen.
  const start = held.start(models);
  const now = start?.isSet ? start.model?.id : undefined;
  const names = new Map(held.offers.listed.value.rows.map(({ provider, name }) => [provider as string, name]));
  const byProvider = Map.groupBy(models, ({ thing }) => thing);
  return {
    title: "Model",
    search: { prompt: "Search models" },
    ...(models.length ? {} : { state: { kind: "empty", title: "No models", message: "A model provider in this place or above gives them." } }),
    sections: [...byProvider].map(([thing, offered]) => ({
      id: thing,
      header: names.get(thing) ?? offered[0]?.provider,
      rows: offered.map(({ id, name, model }) => ({
        kind: "item",
        id,
        title: name,
        ...(model === name ? {} : { subtitle: model }),
        ...(id === now ? { status: { text: "Default", symbol: "checkmark", tone: "success" } } : held.canSet() ? { action: { id: "model", title: "Choose" } } : {}),
      })),
    })),
  };
};

/** The form for where new sessions work. */
const folderPage: Draw<Computers> = (held, _models, { usable, device }) => {
  if (!held.canSet()) throw new Gone();
  const { location } = held.values();
  const folder = location?.kind === "folder" ? location.location : undefined;
  const now = folder?.machine ?? (location?.kind === "scratch" ? location.machine : device);
  const where = [
    { value: "folder", title: "A folder" },
    { value: "scratch", title: "Scratch folder", footer: "A new empty folder, made for each session." },
  ];
  const machines = usable().map(({ machine, name }) => ({ value: machine as string, title: name }));
  const computer = (machines.find(({ value }) => value === now) ?? machines[0])?.value;
  return {
    title: "Folder",
    sections: [
      {
        id: "where",
        rows: [
          { kind: "choice", id: "where", label: "New sessions work in", value: location?.kind ?? "scratch", options: where },
          // Left out, it is This device.
          ...(machines.some(({ value }) => value !== device) ? [{ kind: "choice", id: "machine", label: "Computer", value: computer, options: machines }] : []),
        ],
      },
      {
        id: "folder",
        when: { field: "where", is: "folder" },
        rows: [{ kind: "field", id: "path", label: "Folder", placeholder: "~/projects/shop", input: "url", value: folder?.folder ?? "" }],
      },
    ],
    submit: { title: "Save", action: "folder", requires: ["path"] },
  };
};

/** The location a folder form asks for, its folder as its computer spells it. */
async function locationOf({ where, machine, path }: JsonRecord, workspace: WorkspaceId, ctx: Ctx): Promise<SessionDefaults["location"]> {
  const { usable, device } = await computers(ctx, workspace);
  const computer = usable().find((each) => each.machine === (machine ?? device));
  if (computer === undefined) throw new Error("Your role here doesn't let new sessions work on that computer.");
  if (where === "scratch") return { kind: "scratch", machine: computer.machine };
  const typed = String(path ?? "").trim();
  const files = await ctx.get(Files, { workspace, machine: computer.machine });
  const away = () => new Error(`${computer.name} can't be reached now.`);
  const home = await until(files.home, () => true, ctx);
  if (home.kind !== "found") throw away();
  try {
    return { kind: "folder", location: { machine: computer.machine, folder: await files.folder({ path: inFull(typed, home.home) }, ctx) } };
  } catch (error) {
    const key = messageKeyOf(error);
    if (key === "unreachable") throw away();
    if (key === "notFound" || key === "notFolder") throw new Error(`There is no folder ${typed} on ${computer.name}.`);
    if (isChordError(error, "invalid") || key === "notFullPath") throw new Error("Write the whole path, such as ~/projects/shop.");
    throw error;
  }
}

export const serverOf =
  ({ host }: Pick<Screens, "host">) =>
  (ctx: Ctx): AsServer =>
  (work) =>
    host.root((root) => work(root as Ctx), ctx) as never;

/** Entry `oppi.place.page`: a place with its Session defaults, and their own pages under `<id>/defaults`. */
export function placeScreen(name: string, screens: Screens, draws: readonly unknown[]): Page | undefined {
  const [id = "", part, which, more] = name.split("/");
  const asServer = serverOf(screens);
  const place = placeRows(name, screens, draws);
  if (part !== "defaults") return place && part === undefined ? withDefaults(id, place, asServer) : place;
  if (more !== undefined) return undefined;
  if (which === undefined) return page(id, asServer, computers, defaultsPage);
  if (which === "model") return page(id, asServer, nothing, modelPage);
  return which === "folder" ? page(id, asServer, computers, folderPage) : undefined;
}

/** What a tap on page `name` of `oppi.place.page` runs; undefined for one that is only to read. */
export function placeAct(name: string, screens: Pick<Screens, "host">): ((act: Act, ctx: Ctx) => Promise<Acted | undefined>) | undefined {
  const [id = "", part] = name.split("/");
  if (part !== "defaults") return undefined;
  return async ({ action, row, values }, ctx) => {
    const held = await hold(ctx, id);
    const models = () => held.models(serverOf(screens)(ctx));
    switch (action) {
      case "model":
        await choose(held, await models(), { model: row }, ctx);
        return { nav: { kind: "pop" } };
      case "thinking":
        await choose(held, await models(), { thinking: values.thinking }, ctx);
        return undefined;
      case "folder":
        await change(held, { location: await locationOf(values, held.workspace, ctx) }, ctx);
        return { nav: { kind: "pop" } };
      case "inherit": {
        const back = wayBack(held);
        if (!held.own || !held.above || !back) throw new Error("There is nothing to go back from.");
        if (back.copies) await change(held, { model: held.above.defaults.value.model }, ctx);
        else await allowed(withTicks(held.at, "move"), CHANGE).removeThing({ thing: held.own.row.thing }, ctx);
        return undefined;
      }
      default:
        throw new Error("There is no such button.");
    }
  };
}

/** What the app's own model picker asks: `?place=` is a place's id. */
export const defaultsRoutes = (asServer: (ctx: Ctx) => AsServer): Readonly<Record<string, (request: HttpRequest, ctx: Ctx) => Promise<JsonRecord>>> => ({
  "GET /models": async (request, ctx) => {
    const asked = request.query.get("place");
    const held = asked === null ? undefined : await hold(ctx, asked);
    // Without a place, as app builds from before `capabilities.sessionDefaults` ask: Global's, for whoever has a phone here.
    const models = await (held ? held.models(asServer(ctx)) : asServer(ctx)((root) => modelsIn(root, PI_WORKSPACE, "new")));
    const here = held?.start(models);
    const start = held ? here : await asServer(ctx)((root) => defaultModelIn(root, PI_WORKSPACE, models));
    tellDefault(ctx, start?.model);
    // Roam shows a provider's address to those who configure it; here it is for whoever may send there too.
    const workspace = held?.workspace ?? PI_WORKSPACE;
    const hosts = (await mayStartIn(ctx, workspace)) ? await asServer(ctx)((root) => endpointHosts(root, { workspace, agents: "new" }, models)) : new Map<string, string>();
    return {
      // A model that can't think offers no levels: without a word of it, the app offers all.
      models: models.map(({ id, name, provider, providerName, contextWindow, reasoning }) => ({
        id, name, provider, providerName, contextWindow,
        ...(reasoning ? {} : { thinkingLevels: ["off"] }),
        ...(id === start?.model?.id ? { isDefault: true } : {}),
        ...(hosts.has(id) ? { endpointHost: hosts.get(id) } : {}),
      })),
      ...(held
        ? {
            defaults: {
              place: held.id,
              title: held.title(),
              ...(here?.from ? { from: here.from } : {}),
              ...(here?.model ? { model: here.model.id } : {}),
              // Left out where nobody set one: the app's own last choice applies.
              ...(here?.isSet ? { thinking: here.choice.thinking } : {}),
              canSet: held.canSet(),
            },
          }
        : {}),
    };
  },
  // Signing in and out stays on Roam's own page (`features.providerAuth`), so a provider listed is one in use.
  "GET /provider-auth/status": async (request, ctx) => {
    const asked = request.query.get("place");
    const workspace = asked === null ? PI_WORKSPACE : (await hold(ctx, asked)).workspace;
    const providers = await asServer(ctx)((root) => providersIn(root, workspace, "new"));
    return { providers: providers.map(({ id, name }) => ({ id, name, supportsApiKey: false, authenticated: true })) };
  },
  "PUT /workspaces/:workspace/session-defaults": async (request, ctx) => {
    const held = await hold(ctx, request.params.workspace ?? "");
    await choose(held, await held.models(asServer(ctx)), ((await request.json()) ?? {}) as JsonRecord, ctx);
    return { ok: true };
  },
});
