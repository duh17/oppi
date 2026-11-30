import { defineRegistry, defineState, local, method, str as param } from "@earendil-works/chord";
import type { FacetHost, Host } from "@earendil-works/chord";
import { BACKGROUND_CONTEXT, type Context } from "@earendil-works/chord/context";
import type { JsonValue } from "@earendil-works/chord/json";
import type { Watchable } from "@earendil-works/chord/watch";
import { arr, bool, obj, opt, str, union, unknown } from "@earendil-works/pi-schema";
import { EXTENSION_UI_SURFACE_ICON_NAMES } from "./extension-surface-icons.js";
import { createLogger } from "./logger.js";
import { safeErrorMessage } from "./log-utils.js";
import { screenPageToSend } from "./plugin-screens.js";
import { isServerFeature, type ServerFeatureSwitches } from "./server-features.js";
import type { ServerFeature } from "./types/config.js";
import type {
  ScreenButtonRow,
  ScreenConfirm,
  ScreenItemAction,
  ScreenItemRow,
  ScreenNav,
  ScreenPage,
  ScreenRow,
  ScreenSection,
  ScreenSidebarEntry,
  ScreenValue,
} from "./types/screens.js";

/**
 * Views, the author's side (`oppi/v1`): a page of rows a plugin computes from plain functions,
 * listed at a placement the app owns. A built-in plugin contributes them with `definePlugin`'s
 * `views`; the core serves every view through one Chord object, defined in this file and nowhere
 * else, so plugin code names no Chord concept (no `host.serve`, document or transaction).
 *
 * ```ts
 * const things = defineView({
 *   id: "acme.things", title: "Things", icon: "list.bullet",
 *   placement: sidebar({ order: 50 }),
 *   load: () => store.read(),
 *   page: (things) => ({ title: "Things", sections: [{ id: "all", rows: things.map(row) }] }),
 *   actions: { clear: { title: "Clear", role: "destructive", run: () => store.clear() } },
 * });
 * export default definePlugin({ views: [things] });
 * ```
 *
 * The host does the rest, per page someone watches (`{ view, scope, page }`): it shows the page
 * loading while the first `load` runs, then calls `load` and `page`, and draws again after an
 * action's `run`, on a pull to refresh (or Retry), and whenever `watch` or `view.changed()` says
 * what `load` reads changed. The stream (`screens-stream.ts`) checks each page and sends what
 * changed. A throw from `load` or `page` shows the page as failed with Retry, and the server log
 * names the plugin.
 * @public
 */

const log = createLogger({ base: { component: "views" } });

/** Who a page is about: the server, or one host workspace (`workspace:<id>` on the wire). */
export type ViewTarget =
  { readonly scope: "server" } | { readonly scope: "workspace"; readonly workspaceId: string };

/**
 * Which page, for whom. `page` is the path a row opened (`push`, `present`, an action's `nav`); the
 * app opens `list` first.
 */
export interface ViewAt {
  readonly page: string;
  readonly target: ViewTarget;
}

/**
 * Where the app lists a view. A closed list the app owns; it decides how a view looks there.
 * `order` sorts a view among the place's own rows. A view without a placement is served, but only
 * a link opens it.
 */
export type ViewPlacement =
  | {
      /** A row in the sidebar. */
      readonly at: "sidebar";
      readonly order: number;
      /** Also one host workspace's own page, opened from Workspace Settings by `feature`. */
      readonly workspace?: boolean;
      /** The server switch (Server Settings › Features) that hides the view while off. */
      readonly feature?: ServerFeature;
    }
  | {
      /**
       * A row in Server Settings, and in Workspace Settings with `workspace`. `topic` also lists the
       * window's server's page on that App Settings page (`voice`: Voice & Dictation).
       */
      readonly at: "settings";
      readonly order: number;
      readonly workspace?: boolean;
      readonly feature?: ServerFeature;
      readonly topic?: "voice";
    }
  | {
      /** A row in the server menu (the host pill), among Model Providers and Server Settings. */
      readonly at: "serverMenu";
      readonly order: number;
      /**
       * Lists the view only while it answers true, read each time an app reads `/server/info`.
       * The server checks it again after every saved server setting, and apps hear when the
       * answer moved; when it reads any other state, call the view's `changed()` as that moves.
       */
      readonly listedWhen?: () => boolean;
    };

type Placed<At extends ViewPlacement["at"]> = Omit<Extract<ViewPlacement, { at: At }>, "at">;

/** A row in the sidebar. */
export function sidebar(options: Placed<"sidebar">): ViewPlacement {
  return { at: "sidebar", ...options };
}

/** A row in Server Settings (and Workspace Settings with `workspace`). */
export function settings(options: Placed<"settings">): ViewPlacement {
  return { at: "settings", ...options };
}

/** A row in the server menu. */
export function serverMenu(options: Placed<"serverMenu">): ViewPlacement {
  return { at: "serverMenu", ...options };
}

/** What an action gets: the row that asked, and its values by row id (a switch's, a form's draft). */
export interface ViewActionInput {
  readonly row?: string;
  readonly values: Readonly<Record<string, string | boolean>>;
}

/** What an action may ask the app to do next: close the page, push or present another. */
export type ViewActionResult = void | { readonly nav: ScreenNav };

/**
 * A named write the person taps. A `button` row whose `action` names it, and an item whose
 * `action.id` does, take its `title`, `role` and `confirm` where the row sets none, and show
 * `pending` as their title while it runs.
 */
export interface ViewAction<State> {
  readonly title: string;
  readonly role?: "destructive";
  /** "Saving…": the title of the action's buttons on the page while it runs. */
  readonly pending?: string;
  readonly confirm?: ScreenConfirm;
  /**
   * Runs the change. `on.state` is what the page was last drawn from. Throw `ViewError` with words
   * to refuse; any other throw also shows its message, and is logged. Every open page of the view
   * then draws again, except a page the result closes.
   */
  run(
    input: ViewActionInput,
    on: { readonly at: ViewAt; readonly state: State },
  ): ViewActionResult | Promise<ViewActionResult>;
}

/** A refusal an action words for the person; shown in the row's section, never logged. */
export class ViewError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "ViewError";
  }
}

/** A `button` row as `page` draws it: it may leave its title to the action it names. */
export type ViewButtonRow = Omit<ScreenButtonRow, "title"> & { title?: string };
/**
 * An item's button as `page` draws it: the view action `id` names, which lends its title, and the
 * values its `run` gets, which the host reads from this page, never from the app.
 */
export type ViewItemAction = Omit<ScreenItemAction, "title" | "disabled"> & { title?: string };
/** An `item` row as `page` draws it: its button may leave its title to its action. */
export type ViewItemRow = Omit<ScreenItemRow, "action" | "detail"> & {
  action?: ViewItemAction;
  detail?: ViewRow[];
};
export type ViewRow =
  Exclude<ScreenRow, ScreenButtonRow | ScreenItemRow> | ViewButtonRow | ViewItemRow;
export interface ViewSection extends Omit<ScreenSection, "rows"> {
  rows: ViewRow[];
}
/** A page as `page` draws it: a `ScreenPage` whose action buttons may leave their title out. */
export interface ViewPage extends Omit<ScreenPage, "sections"> {
  sections: ViewSection[];
}

export interface ViewDefinition<State> {
  /** Lowercase and dotted (`acme.things`): the view's link and the app's entry id. */
  readonly id: string;
  /** How the placement lists it. */
  readonly title: string;
  /** An SF Symbol from the surface icon allow-list. */
  readonly icon: string;
  readonly placement?: ViewPlacement;
  /**
   * What the page is drawn from. `undefined`: there is no such page (the app closes it).
   * `previous` is what this page was last drawn from, undefined as it opens: a load that fails
   * may keep its last good answer, or the first may answer at once and the next in full.
   */
  load(at: ViewAt, previous: State | undefined): State | undefined | Promise<State | undefined>;
  /** Pure. `undefined`: there is no such page. */
  page(state: State, at: ViewAt): ViewPage | undefined;
  /** By the name a row, bar item or submit sends; `refresh` is the host's. */
  readonly actions?: Readonly<Record<string, ViewAction<State>>>;
  /**
   * While someone looks at `at`, from its first drawing: follow what `load` reads (a store, a
   * timer) and call `changed` when it moves. Returns its stop.
   */
  watch?(at: ViewAt, changed: () => void): () => void;
}

/** Narrows `View.changed` to some of the pages watched now. */
export interface ViewWhere {
  readonly target?: ViewTarget;
  readonly page?: string;
}

export interface View<State = unknown> extends ViewDefinition<State> {
  /** What `load` reads changed: every watched page of this view (or those `where` names) draws again. */
  changed(where?: ViewWhere): void;
}

/** A view as plugins write it; `definePlugin({ views })` contributes it. */
export function defineView<State>(definition: ViewDefinition<State>): View<State> {
  return {
    ...definition,
    changed: (where) => {
      redrawLive(definition.id, where);
      // What `load` reads may be what `listedWhen` reads.
      viewListingsMayHaveChanged();
    },
  };
}

/** Oppi's registry of views: each plugin contributes its list; only built-ins' are served. */
export const Views = defineRegistry<readonly View[], readonly HostedView[]>("oppi.views", {
  version: 1,
});

/** A composed view and the plugin it came from, which the log names. */
export interface HostedView {
  readonly view: View;
  readonly plugin: string;
}

/** The action the app sends to read a page again: a pull to refresh, and Retry on a failed page. */
export const VIEW_REFRESH_ACTION = "refresh";

const ICONS = new Set<string>(EXTENSION_UI_SURFACE_ICON_NAMES);
const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value);
const isText = (value: unknown): value is string => typeof value === "string" && value.length > 0;

/** Why a contributed view cannot be served, or undefined. Checked when the host composes. */
export function viewProblem(value: unknown): string | undefined {
  if (!isRecord(value)) return "not an object";
  if (typeof value.id !== "string" || !/^[a-z][a-z0-9._-]*$/.test(value.id))
    return "its id must be a lowercase dotted name";
  if (!isText(value.title)) return "it has no title";
  if (!ICONS.has(value.icon as string))
    return `icon ${JSON.stringify(value.icon)} is not an allowed symbol`;
  if (typeof value.load !== "function") return "it has no load function";
  if (typeof value.page !== "function") return "it has no page function";
  if (value.watch !== undefined && typeof value.watch !== "function")
    return "its watch is not a function";
  if (value.placement !== undefined) {
    const problem = placementProblem(value.placement);
    if (problem) return `its placement ${problem}`;
  }
  if (value.actions !== undefined) {
    if (!isRecord(value.actions)) return "its actions are not an object";
    for (const [name, action] of Object.entries(value.actions)) {
      const problem = actionProblem(name, action);
      if (problem) return `action ${JSON.stringify(name)} ${problem}`;
    }
  }
  return undefined;
}

function placementProblem(value: unknown): string | undefined {
  if (!isRecord(value)) return "is not an object";
  if (typeof value.order !== "number" || !Number.isFinite(value.order))
    return "has no order number";
  const { at } = value;
  if (at !== "sidebar" && at !== "settings" && at !== "serverMenu")
    return "must be sidebar(), settings() or serverMenu()";
  if (at === "serverMenu") {
    if (value.listedWhen !== undefined && typeof value.listedWhen !== "function")
      return "has a listedWhen that is not a function";
    return undefined;
  }
  if (value.workspace !== undefined && typeof value.workspace !== "boolean")
    return "has a workspace that is not true or false";
  if (value.feature !== undefined && !isServerFeature(value.feature))
    return `names ${JSON.stringify(value.feature)}, which is not a feature switch`;
  if (at === "settings" && value.topic !== undefined && value.topic !== "voice")
    return "has a topic other than voice";
  return undefined;
}

function actionProblem(name: string, value: unknown): string | undefined {
  if (name === VIEW_REFRESH_ACTION) return "is the host's own";
  if (!isRecord(value)) return "is not an object";
  if (!isText(value.title)) return "has no title";
  if (typeof value.run !== "function") return "has no run function";
  if (value.role !== undefined && value.role !== "destructive")
    return "has a role other than destructive";
  if (value.pending !== undefined && !isText(value.pending)) return "has an empty pending";
  if (
    value.confirm !== undefined &&
    !(isRecord(value.confirm) && isText(value.confirm.title) && isText(value.confirm.button))
  )
    return "has a confirm without a title and a button";
  return undefined;
}

// ---------------------------------------------------------------------------------------------
// Listing: what `/server/info` says, and what the stream serves
// ---------------------------------------------------------------------------------------------

/** The scopes a view serves: the server, and one workspace when its placement says so. */
export function viewScopes(view: Pick<View, "placement">): ("server" | "workspace")[] {
  const placement = view.placement;
  return placement && placement.at !== "serverMenu" && placement.workspace
    ? ["server", "workspace"]
    : ["server"];
}

/** The target a watch's scope names, when `view` serves it: `server`, or `workspace:<id>`. */
export function viewTarget(view: Pick<View, "placement">, scope: string): ViewTarget | undefined {
  if (scope === "server") return { scope: "server" };
  if (!scope.startsWith("workspace:") || !viewScopes(view).includes("workspace")) return undefined;
  const workspaceId = scope.slice("workspace:".length);
  return workspaceId ? { scope: "workspace", workspaceId } : undefined;
}

/** Whether `view` is offered: its placement's feature, when it names one, is on. */
export function viewOn(
  view: Pick<View, "placement">,
  features: Readonly<ServerFeatureSwitches>,
): boolean {
  const placement = view.placement;
  const feature = placement && placement.at !== "serverMenu" ? placement.feature : undefined;
  return feature === undefined || features[feature];
}

/** The view as `/server/info` lists it: today's entry fields, and `at`. */
export function viewEntryInfo(
  view: View,
  placement: Exclude<ViewPlacement, undefined>,
): ScreenSidebarEntry {
  return {
    id: view.id,
    title: view.title,
    icon: view.icon,
    order: placement.order,
    scopes: viewScopes(view),
    at: placement.at,
    ...(placement.at !== "serverMenu" && placement.feature ? { feature: placement.feature } : {}),
    // An app from before `at` reads `settings` to list the entry in Settings.
    ...(placement.at === "settings"
      ? { settings: placement.topic ? { topic: placement.topic } : {} }
      : {}),
  };
}

/** What `/server/info` lists of the views offered now. */
export interface ViewListings {
  /** Sidebar and Settings entries: what every app since plugin screens lists. */
  readonly sidebar: ScreenSidebarEntry[];
  /**
   * The server menu's, apart: an app from before placements lists every `sidebar` entry, so these
   * would land in its sidebar.
   */
  readonly serverMenu: ScreenSidebarEntry[];
  /** Every view the stream serves now, listed or not. */
  readonly entries: string[];
}

/** The views whose feature is on, by placement, each list by `order`. */
export function viewListings(
  views: readonly HostedView[],
  features: Readonly<ServerFeatureSwitches>,
): ViewListings {
  const offered = views.filter(({ view }) => viewOn(view, features));
  const placed = (at: ViewPlacement["at"][]): ScreenSidebarEntry[] =>
    offered
      .flatMap(({ view, plugin }) =>
        view.placement && at.includes(view.placement.at) && listed(view, view.placement, plugin)
          ? [viewEntryInfo(view, view.placement)]
          : [],
      )
      .sort((a, b) => a.order - b.order);
  return {
    sidebar: placed(["sidebar", "settings"]),
    serverMenu: placed(["serverMenu"]),
    entries: offered.map(({ view }) => view.id),
  };
}

/** A server-menu view's `listedWhen` now; a throw unlists it, and is logged. */
function listed(view: View, placement: ViewPlacement, plugin: string): boolean {
  if (placement.at !== "serverMenu" || !placement.listedWhen) return true;
  try {
    return placement.listedWhen() === true;
  } catch (error) {
    log.warn("views.listed_when_failed", { plugin, view: view.id, error: safeErrorMessage(error) });
    return false;
  }
}

// ---------------------------------------------------------------------------------------------
// The view object: one Chord `local` type for every view, per `{ view, scope, page }`
// ---------------------------------------------------------------------------------------------

/** What `act` takes: the action, the row that asked, and the draft or the new value. */
export interface ViewActArgs {
  action: string;
  row?: string;
  values?: ScreenValue[];
}

const actArgs = obj({
  action: str(),
  row: opt(str()),
  values: opt(arr(obj({ field: str(), value: union([str(), bool()]) }))),
});

/** A page while its first `load` runs, and while a failed page loads again. */
const LOADING: ScreenPage = { title: "", state: { kind: "loading" }, sections: [] };

/**
 * The object's members. Chord exports `method()` but not the class it returns, so `act`'s type is
 * named through the function.
 */
const viewMembers: {
  readonly page: ReturnType<typeof unknown>;
  readonly act: ReturnType<typeof method<typeof actArgs, ReturnType<typeof unknown>>>;
} = { page: unknown(), act: method(actArgs, unknown()) };

const ViewObject = local("oppi.view", {
  version: 1,
  params: { view: param(), scope: param(), page: param() },
  members: viewMembers,
});

/** A watched page's document: a projection of the view's `load` and `page`, never persisted. */
const ViewDocument = defineState("oppi.view.page", {
  schema: obj({}, { open: true }),
  version: 1,
  initial: () => ({ ...LOADING }) as unknown as Record<string, never>,
});

/** A view object the server holds for one watch. */
export interface ViewReference {
  readonly page: Watchable<JsonValue>;
  act(args: ViewActArgs, context: Context): Promise<unknown>;
  release(): void;
}

/** The plugin host's side the stream reads: the composed views, and a view's object by params. */
export interface ViewHost {
  views(): readonly HostedView[];
  open(
    view: HostedView,
    params: { scope: string; page: string },
    context: Context,
  ): Promise<ViewReference>;
}

/** The loaded plugins' views: the plugin host sets it after the first load. */
let loaded: ViewHost | undefined;

export function serveViews(views: ViewHost | undefined): void {
  loaded = views;
  serverMenuListed = listedInServerMenu();
  // The first load ends: apps read the views `/server/info` lists from now on.
  if (views) announce?.();
}

export function loadedViews(): ViewHost | undefined {
  return loaded;
}

/** Tells apps to read `/server/info` again: the server sends `features_changed`. */
let announce: (() => void) | undefined;

export function announceViewListings(listener: (() => void) | undefined): void {
  announce = listener;
}

/** The server menu's listed views at the last check, by id; undefined before the plugins load. */
let serverMenuListed: string | undefined;
let recheck: NodeJS.Immediate | undefined;

function listedInServerMenu(): string | undefined {
  return loaded
    ?.views()
    .filter(
      ({ view, plugin }) =>
        view.placement?.at === "serverMenu" && listed(view, view.placement, plugin),
    )
    .map(({ view }) => view.id)
    .join("\n");
}

/**
 * What a `listedWhen` reads may have changed: a view's `changed()`, a saved server setting, a
 * plugin reload. Checks again once the current turn's work is done (a setting's own effects
 * included), and tells apps only when the listed set changed.
 */
export function viewListingsMayHaveChanged(): void {
  recheck ??= setImmediate(() => {
    recheck = undefined;
    const now = listedInServerMenu();
    if (now === undefined || now === serverMenuListed) return;
    serverMenuListed = now;
    announce?.();
  });
}

/** Opens a view's object for one watch on the plugin host's Chord host: `ViewHost.open`. */
export async function openViewObject(
  host: Pick<Host, "get">,
  view: HostedView,
  params: { scope: string; page: string },
  context: Context,
): Promise<ViewReference> {
  const reference = await host.get(ViewObject, { view: view.view.id, ...params }, context);
  return reference as unknown as ViewReference;
}

/** The pages watched now, by view id: what `View.changed` and a plugin reload draw again. */
const live = new Map<string, Set<LivePage>>();

function redrawLive(id: string, where: ViewWhere | undefined): void {
  for (const page of live.get(id) ?? []) if (page.matches(where)) void page.draw();
}

/**
 * After a plugin reload: each watched page follows its view's new code (its `watch` started again,
 * the page drawn again), and a page whose view is gone says so.
 */
export function viewsReloaded(): void {
  for (const pages of live.values())
    for (const page of pages) {
      page.restartWatch();
      void page.draw();
    }
  viewListingsMayHaveChanged();
}

/**
 * Serves the view object on the core facet's host. `find` reads the composed views at each use,
 * so an object outlives a reload of its plugin and runs the new code.
 */
export function serveViewObjects(
  host: FacetHost,
  find: (id: string) => HostedView | undefined,
): void {
  host.serve(ViewObject, ({ view, scope, page }, self) => {
    const doc = self.state(ViewDocument);
    const target: ViewTarget = scope.startsWith("workspace:")
      ? { scope: "workspace", workspaceId: scope.slice("workspace:".length) }
      : { scope: "server" };
    const shown = new LivePage(view, { page, target }, find, (value, context) =>
      doc.change((draft) => {
        for (const key of Object.keys(draft)) delete (draft as Record<string, unknown>)[key];
        Object.assign(draft, value);
      }, context),
    );
    // A throw in the open (Chord then starts it again) still closes it: no page stays listed or
    // watched twice.
    self.onLive(async (context) => {
      try {
        await shown.open(context);
        await ended(context);
      } finally {
        shown.close();
      }
    });
    return { page: doc, act: (args, context) => shown.act(args as ViewActArgs, context) };
  });
}

const ended = (context: Context): Promise<void> =>
  new Promise((resolve) => {
    const signal = context.abortSignal;
    if (!signal || signal.aborted) return resolve();
    signal.addEventListener("abort", () => resolve(), { once: true });
  });

type Put = (value: JsonValue, context: Context) => Promise<void>;

/** One watched page: its last state, its draws (never two at once), its watch and its actions. */
class LivePage {
  private context: Context = BACKGROUND_CONTEXT;
  /** What the page was last drawn from, once a load answered. */
  private state?: { readonly value: unknown };
  private drawing?: Promise<void>;
  private again = false;
  /** Settles once the page first drew (or closed first): an action sent as it opens waits for it. */
  private readonly opened: Promise<void>;
  private markOpened: () => void = () => undefined;
  /** The last draw showed a failure: the next shows loading while it loads. */
  private failed = false;
  /** Open and drawn once, until it closes: what its view's `watch` follows, whatever code runs. */
  private isOpen = false;
  /**
   * Runs on this page, counted, whose buttons show their `pending`: a button's by its action, an
   * item's by its action and row (`itemRun`).
   */
  private readonly running = new Map<string, number>();
  /** The page as last drawn: an item's action reads its row's `values` from it. */
  private shown?: ScreenPage;
  private stopWatch?: () => void;
  /** Bumped at each watch start and stop: a stopped watch's late `changed` does nothing. */
  private watchGeneration = 0;

  constructor(
    private readonly id: string,
    private readonly at: ViewAt,
    private readonly find: (id: string) => HostedView | undefined,
    private readonly put: Put,
  ) {
    this.opened = new Promise((resolve) => (this.markOpened = resolve));
  }

  matches(where: ViewWhere | undefined): boolean {
    if (where?.page !== undefined && where.page !== this.at.page) return false;
    const target = where?.target;
    if (!target) return true;
    return (
      target.scope === this.at.target.scope &&
      (target.scope === "server" ||
        (this.at.target.scope === "workspace" && target.workspaceId === this.at.target.workspaceId))
    );
  }

  async open(context: Context): Promise<void> {
    this.context = context;
    const pages = live.get(this.id) ?? new Set();
    pages.add(this);
    live.set(this.id, pages);
    try {
      await this.draw();
    } finally {
      this.markOpened();
    }
    if (context.abortSignal?.aborted) return;
    this.isOpen = true;
    this.startWatch();
  }

  close(): void {
    this.isOpen = false;
    this.markOpened();
    this.stopWatching();
    const pages = live.get(this.id);
    pages?.delete(this);
    if (pages?.size === 0) live.delete(this.id);
  }

  /** After a reload: the view's new `watch`, if it has one now, follows the open page. */
  restartWatch(): void {
    if (!this.isOpen) return;
    this.stopWatching();
    this.startWatch();
  }

  private startWatch(): void {
    const hosted = this.find(this.id);
    const watch = hosted?.view.watch;
    if (!hosted || !watch) return;
    const generation = ++this.watchGeneration;
    try {
      const stop = watch.call(hosted.view, this.at, () => {
        if (generation === this.watchGeneration) void this.draw();
      });
      this.stopWatch = typeof stop === "function" ? stop : () => undefined;
    } catch (error) {
      this.report(hosted, "views.watch_failed", error);
    }
  }

  private stopWatching(): void {
    this.watchGeneration += 1;
    const stop = this.stopWatch;
    this.stopWatch = undefined;
    try {
      stop?.();
    } catch (error) {
      const hosted = this.find(this.id);
      if (hosted) this.report(hosted, "views.watch_failed", error);
    }
  }

  /** Loads and draws the page; a draw asked for while one runs runs once after it. */
  draw(): Promise<void> {
    if (this.drawing) {
      this.again = true;
      return this.drawing;
    }
    const run = async (): Promise<void> => {
      do {
        this.again = false;
        await this.drawOnce();
      } while (this.again);
    };
    this.drawing = run().finally(() => {
      this.drawing = undefined;
    });
    return this.drawing;
  }

  private async drawOnce(): Promise<void> {
    const hosted = this.find(this.id);
    if (!hosted) return this.show({ gone: true });
    const { view } = hosted;
    if (this.failed) await this.show(LOADING);
    let page: ViewPage | undefined;
    try {
      const state = await view.load(this.at, this.state?.value);
      if (state === undefined) return this.show({ gone: true });
      this.state = { value: state };
      page = view.page(state, this.at);
    } catch (error) {
      this.report(hosted, "views.load_failed", error);
      this.failed = true;
      return this.show(failedPage(view, error));
    }
    this.failed = false;
    return this.show(page === undefined ? { gone: true } : this.decorated(page, view));
  }

  /** The page again from the last state, without loading: an action's `pending` came or went. */
  private async repaint(): Promise<void> {
    const hosted = this.find(this.id);
    if (!hosted || !this.state || this.failed) return;
    try {
      const page = hosted.view.page(this.state.value, this.at);
      if (page) await this.show(this.decorated(page, hosted.view));
    } catch {
      // The next draw reports it.
    }
  }

  /**
   * Each action button, and each item's button, with what it leaves to its action, and `pending`
   * while it runs.
   */
  private decorated(page: ViewPage, view: View): ScreenPage {
    const lend = <B extends { title?: string; role?: "destructive"; confirm?: ScreenConfirm }>(
      button: B,
      name: string,
      run: string,
    ): B => {
      const action = actionOf(view, name);
      if (!action) return button;
      const running = this.running.has(run) && action.pending !== undefined;
      return {
        ...button,
        title: running ? action.pending : (button.title ?? action.title),
        ...(button.role === undefined && action.role ? { role: action.role } : {}),
        ...(button.confirm === undefined && action.confirm ? { confirm: action.confirm } : {}),
        ...(running ? { disabled: true } : {}),
      };
    };
    const decorate = (row: ViewRow): ViewRow => {
      if (row.kind === "button")
        return row.action === undefined ? row : lend(row, row.action, row.action);
      if (row.kind !== "item") return row;
      return {
        ...row,
        ...(row.action
          ? { action: lend(row.action, row.action.id, itemRun(row.action.id, row.id)) }
          : {}),
        ...(row.detail ? { detail: row.detail.map(decorate) } : {}),
      };
    };
    return {
      ...page,
      sections: page.sections.map((section) => ({ ...section, rows: section.rows.map(decorate) })),
    } as ScreenPage;
  }

  private async show(value: ScreenPage | { gone: true }): Promise<void> {
    // What the app holds: a page the stream refuses never reaches it, so the last good one stays.
    if ("gone" in value) this.shown = undefined;
    else {
      const sent = screenPageToSend(value);
      if (sent.problem === undefined) this.shown = sent.page;
    }
    try {
      await this.put(value as unknown as JsonValue, this.context);
    } catch (error) {
      // The object ended meanwhile: no one watches what it would show.
      if (!this.context.abortSignal?.aborted) throw error;
    }
  }

  async act(args: ViewActArgs, _context: Context): Promise<unknown> {
    if (args.action === VIEW_REFRESH_ACTION) {
      await this.draw();
      return { ok: true };
    }
    await this.opened;
    const hosted = this.find(this.id);
    const action = hosted && actionOf(hosted.view, args.action);
    if (!hosted || !action) return { ok: false, message: `Unknown action ${args.action}` };
    if (!this.state) return { ok: false, message: "This page has not loaded." };
    // An action an item's button names on the page the app holds runs only for such an item, with
    // the values written on that row, whatever the app sent: an app cannot make a row's action act
    // on another row's job, or on one it names itself. Any other action takes the app's values: a
    // switch's new value, a form's draft.
    const items = itemsNaming(this.shown, args.action);
    const values: Record<string, string | boolean> = {};
    let run = args.action;
    if (items.length > 0) {
      const item = items.find((row) => row.id === args.row);
      if (!item?.action) return { ok: false, message: "That row has no such action." };
      Object.assign(values, item.action.values);
      // One row's run shows as its own: stopping one job leaves every other Stop as it was.
      run = itemRun(args.action, item.id);
    } else for (const { field, value } of args.values ?? []) values[field] = value;
    this.running.set(run, (this.running.get(run) ?? 0) + 1);
    if (action.pending) await this.repaint();
    let answer: { ok: boolean; message?: string; nav?: ScreenNav };
    try {
      const result = await action.run(
        { ...(args.row !== undefined ? { row: args.row } : {}), values },
        { at: this.at, state: this.state.value },
      );
      const nav = result ? result.nav : undefined;
      answer = { ok: true, ...(nav ? { nav } : {}) };
    } catch (error) {
      if (!(error instanceof ViewError)) this.report(hosted, "views.action_failed", error, args);
      answer = { ok: false, message: safeErrorMessage(error) };
    } finally {
      // Counted, so a run that ends first leaves another of the same still showing.
      const left = (this.running.get(run) ?? 1) - 1;
      if (left > 0) this.running.set(run, left);
      else this.running.delete(run);
    }
    // The change may show on every page of the view. This one answers once it has drawn; one the
    // answer closes (`pop`) answers first, so the person's page closes before it can show gone.
    // Another device on it still sees what changed.
    for (const page of live.get(this.id) ?? []) if (page !== this) void page.draw();
    if (answer.nav?.kind === "pop") setImmediate(() => void this.draw());
    else await this.draw();
    return answer;
  }

  private report(hosted: HostedView, event: string, error: unknown, args?: ViewActArgs): void {
    log.warn(event, {
      plugin: hosted.plugin,
      view: this.id,
      page: this.at.page,
      ...(args ? { action: args.action } : {}),
      error: safeErrorMessage(error),
    });
  }
}

/** The item rows on `page` whose button runs `action`, their detail rows' included. */
function itemsNaming(page: ScreenPage | undefined, action: string): ScreenItemRow[] {
  return (page?.sections ?? [])
    .flatMap((section) => section.rows)
    .flatMap((row) => (row.kind === "item" ? [row, ...(row.detail ?? [])] : []))
    .filter((row): row is ScreenItemRow => row.kind === "item" && row.action?.id === action);
}

/** An item's run of `action`: `running` keys it by the row, a button's by the action alone. */
const itemRun = (action: string, row: string): string => `${action}\u0000${row}`;

/** The view's own action `name`, never one its actions object inherits. */
function actionOf(view: View, name: string): ViewAction<unknown> | undefined {
  const actions = view.actions;
  return actions && Object.hasOwn(actions, name) ? actions[name] : undefined;
}

/** A throw from `load` or `page`, in the page's own failed state; Retry sends `refresh`. */
function failedPage(view: View, error: unknown): ScreenPage {
  return {
    title: "",
    state: {
      kind: "failed",
      title: `Couldn't Load ${view.title}`,
      message: safeErrorMessage(error),
    },
    sections: [],
  };
}
