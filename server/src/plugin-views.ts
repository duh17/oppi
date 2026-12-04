import { defineDocument, defineRegistry, local, method, str as param } from "@earendil-works/chord";
import type { FacetHost, Host } from "@earendil-works/chord";
import { BACKGROUND_CONTEXT, type Context } from "@earendil-works/chord/context";
import type { JsonValue } from "@earendil-works/chord/json";
import type { Watchable } from "@earendil-works/chord/watch";
import type {
  CommitOptions,
  ConversationId,
  DocumentReader,
  Harness,
  Tx,
} from "@earendil-works/pi-durable";
import { arr, bool, obj, opt, str, union, unknown } from "@earendil-works/pi-schema";
import { EXTENSION_UI_SURFACE_ICON_NAMES } from "./extension-surface-icons.js";
import { createLogger } from "./logger.js";
import { safeErrorMessage } from "./log-utils.js";
import type { PluginRuntime } from "./plugin-runtimes.js";
import { screenPageToSend } from "./plugin-screens.js";
import {
  actionOf,
  actionsOf,
  chosen,
  itemRows,
  itemRun,
  menuActions,
  orderProblem,
  sectionRun,
  viewPageLent,
} from "./plugin-view-actions.js";
import { isServerFeature, type ServerFeatureSwitches } from "./server-features.js";
import type { ServerFeature } from "./types/config.js";
import type {
  ScreenButtonRow,
  ScreenConfirm,
  ScreenItemAction,
  ScreenItemRow,
  ScreenMenuAction,
  ScreenMenuGroup,
  ScreenMenuPage,
  ScreenNav,
  ScreenOrder,
  ScreenPage,
  ScreenRow,
  ScreenSection,
  ScreenSidebarEntry,
  ScreenSummary,
  ScreenValue,
} from "./types/screens.js";

/**
 * Views, the author's side (`oppi/v1`): a page of rows a plugin computes from plain functions,
 * listed at a placement the app owns. A plugin, built-in or the owner's, contributes them with
 * `definePlugin`'s `views`; the core serves every view through one Chord object, defined in this
 * file and nowhere else, so plugin code names no Chord concept (no `host.serve`, document or
 * transaction).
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
 *
 * A view is offered while its plugin's extension is on (a views-only plugin has no switch and is
 * always on) and its placement's `feature`, if it names one, is on. A chat view (`chat()`) is
 * about one chat, `session:<id>` on the wire, and is offered there while its plugin also allows
 * the session's runtime. Each chat's index (`CHAT_INDEX_ID`) lists its chat views as items.
 * @public
 */

const log = createLogger({ base: { component: "views" } });

/**
 * A durable session's conversation, as a tool's `api` offers it: its documents to read, and
 * commits on it. A view's `load` and actions run outside any tool call, so this is how they read
 * and change the plugin's own durable state.
 */
export interface ViewConversation extends DocumentReader {
  readonly conversationId: ConversationId;
  /** One atomic commit, as `api.commit` in a tool: stored before it resolves, or not at all. */
  commit<T>(
    change: (tx: Tx) => T | Promise<T>,
    context: Context,
    options?: CommitOptions,
  ): Promise<T>;
}

/**
 * Conversation `id` as a `ViewConversation`, outside any tool call. `held` runs each read and
 * commit against the Harness that holds the conversation's store, for as long as that step runs.
 */
export function heldConversation(
  id: ConversationId,
  held: <T>(run: (harness: Harness) => Promise<T>) => Promise<T>,
): ViewConversation {
  return {
    conversationId: id,
    // Both reads are overloaded, so they forward their arguments as they came.
    snapshot: ((...args: unknown[]) =>
      held((harness) =>
        (harness.snapshot as (...read: unknown[]) => Promise<unknown>)(...args),
      )) as ViewConversation["snapshot"],
    snapshotAsOf: ((...args: unknown[]) =>
      held((harness) =>
        (harness.snapshotAsOf as (...read: unknown[]) => Promise<unknown>)(...args),
      )) as ViewConversation["snapshotAsOf"],
    commit: (change, context, options) =>
      held(async (harness) => {
        const handle = await harness.conversation(id, context);
        if (!handle) throw new Error(`This chat's conversation ${id} is missing.`);
        return handle.commit(change, context, options);
      }),
  };
}

/**
 * One chat: a chat view's target (`session:<id>` on the wire). Chat views need a durable session:
 * `conversation` reads and commits its conversation, where a view keeps its state. A Classic
 * session has none, so it has no chat views and its index is empty.
 */
export interface ViewSessionTarget {
  readonly scope: "session";
  readonly sessionId: string;
  readonly conversation: ViewConversation;
}

/**
 * Who a page is about: the server, one host workspace (`workspace:<id>` on the wire), or one chat
 * (`session:<id>`), which only a chat view serves.
 */
export type ViewTarget =
  | { readonly scope: "server" }
  | { readonly scope: "workspace"; readonly workspaceId: string }
  | ViewSessionTarget;

/**
 * Which page, for whom. `page` is the path a row opened (`push`, `present`, an action's `nav`); the
 * app opens `list` first.
 */
export interface ViewAt {
  readonly page: string;
  readonly target: ViewTarget;
  /**
   * Set when only the page's `summary` is read: a chat's index drawing the view's pill. A `load`
   * may skip what only the rows show, and a `watch` what only the rows follow; nobody sees them.
   */
  readonly summary?: true;
}

/** The page the app opens first, and the one a chat's index reads each chat view's summary from. */
export const VIEW_FIRST_PAGE = "list";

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
      /** The server switch (Server Settings) that hides the view while off; built-ins only. */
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
    }
  | {
      /**
       * The screen of one of the app's own places (`APP_PLACES`): its sidebar row, its keyboard
       * command and its links open the view, which the app lists nowhere else. One view per place.
       */
      readonly at: "place";
      readonly place: AppPlace;
    }
  | {
      /**
       * By the composer of each durable chat: a pill while its `load` answers for that chat, from
       * the page's `summary`, which opens the view. Its target is always the chat
       * (`ViewSessionTarget`).
       */
      readonly at: "chat";
      /** Sorts the chat's pills, then their ids. Default 0. */
      readonly order?: number;
      /** A drawer above the composer (the default), or a pane beside the chat. */
      readonly opens?: "drawer" | "pane";
      /** The pane's first width. Default `regular`. */
      readonly size?: "narrow" | "regular" | "wide";
      /**
       * The drawer's menu offers Pin, which adds the view to Pinned. Off by default: a view whose
       * page only matters inside its chat has no use as a pin. A pin made earlier still opens.
       */
      readonly pinnable?: boolean;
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

/**
 * The app places a built-in view may own: `pinned`, the sidebar's Pinned (and `oppi://pins`). The
 * app keeps the place's row, command and links, and opens the view there.
 */
export const APP_PLACES = ["pinned"] as const;
export type AppPlace = (typeof APP_PLACES)[number];

/** The screen of the app's own `place`; built-ins only. */
export function appPlace(place: AppPlace): ViewPlacement {
  return { at: "place", place };
}

/** A pill by each chat's composer, opening the view in a drawer or a pane. */
export function chat(options: Placed<"chat"> = {}): ViewPlacement {
  return { at: "chat", ...options };
}

/**
 * What an action gets: the row or the section (its header menu) that asked, and its values: a
 * switch's or a form's draft by row id, or what the item or menu entry the person chose carries.
 * Edit's Done sends the page's `edit` action the new `order` of its reorderable sections, in ids
 * the page holds; items it does not list stay where they are.
 */
export interface ViewActionInput {
  readonly row?: string;
  readonly section?: string;
  readonly values: Readonly<Record<string, string | boolean>>;
  readonly order?: readonly ScreenOrder[];
}

/** What an action may ask the app to do next: close the page, push or present another. */
export type ViewActionResult = void | { readonly nav: ScreenNav };

/**
 * A named write the person taps. A `button` row whose `action` names it, and an item whose
 * `action.id` or one of whose `actions` does, take its `title`, `role` and `confirm` (an item's,
 * its `symbol` too) where the row sets none, and show `pending` as their title while it runs.
 */
export interface ViewAction<State> {
  readonly title: string;
  /** An SF Symbol from the surface icon allow-list: an item's swipe action shows it. */
  readonly symbol?: string;
  readonly role?: "destructive";
  /** "Saving…": the title of the action's buttons on the page while it runs. */
  readonly pending?: string;
  readonly confirm?: ScreenConfirm;
  /**
   * An entry's action: one items or heading menus offer (an item's button, a swipe action, a menu
   * entry). On every page of the view, drawn or not, it runs only for a row or section that
   * offers it on the page the act arrives on, with the values that entry carries: the app's or
   * `oppi view run`'s own values only choose among the entries. An action a `menu` names needs
   * it; without it, an item's button or swipe action is held to its entries only on a page that
   * has offered it.
   */
  readonly entry?: true;
  /**
   * Runs the change. `on.state` is what the page was last drawn from. Throw `ViewError` with words
   * to refuse; any other throw also shows its message, and is logged. Every open page of the view
   * then draws again, except a page the result closes. `context` is not the page's: leaving the
   * page does not cancel the person's change.
   */
  run(
    input: ViewActionInput,
    on: { readonly at: ViewAt; readonly state: State },
    context: Context,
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
 * An item's button or swipe action as `page` draws it: the view action `id` names, which lends its
 * title, and the values its `run` gets, which the host reads from this page, never from the app.
 */
export type ViewItemAction = Omit<ScreenItemAction, "title" | "disabled"> & { title?: string };
/** A menu entry as `page` draws it: an action entry may leave its title to its action. */
export type ViewMenuEntry =
  | (Omit<ScreenMenuAction, "title" | "disabled"> & { title?: string })
  | ScreenMenuPage
  | (Omit<ScreenMenuGroup, "children"> & { children: ViewMenuEntry[] });
/** An `item` row as `page` draws it: its button, swipe and menu actions may leave their title out. */
export type ViewItemRow = Omit<ScreenItemRow, "action" | "actions" | "menu" | "detail"> & {
  action?: ViewItemAction;
  actions?: ViewItemAction[];
  menu?: ViewMenuEntry[];
  detail?: ViewRow[];
};
export type ViewRow =
  Exclude<ScreenRow, ScreenButtonRow | ScreenItemRow> | ViewButtonRow | ViewItemRow;
export interface ViewSection extends Omit<ScreenSection, "rows" | "menu"> {
  rows: ViewRow[];
  menu?: ViewMenuEntry[];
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
   * What the page is drawn from. `undefined`: there is no such page (the app closes it; a chat
   * view shows no pill). `previous` is what this page was last drawn from, undefined as it opens:
   * a load that fails may keep its last good answer, or the first may answer at once and the next
   * in full. `context` ends when nobody watches the page any more.
   */
  load(
    at: ViewAt,
    previous: State | undefined,
    context: Context,
  ): State | undefined | Promise<State | undefined>;
  /** Pure. `undefined`: there is no such page. */
  page(state: State, at: ViewAt): ViewPage | undefined;
  /** By the name a row, bar item or submit sends; `refresh` is the host's. */
  readonly actions?: Readonly<Record<string, ViewAction<State>>>;
  /**
   * While someone looks at `at`, from its first drawing: follow what `load` reads (a store, a
   * timer) and call `changed` when it moves. Returns its stop. A chat's index watches each of its
   * chat views' first page this way, with `at.summary` set, so a pill follows what its view
   * follows.
   */
  watch?(at: ViewAt, changed: () => void, context: Context): () => void;
}

/** A target `View.changed` names: a chat by its id alone. */
export type ViewWhereTarget =
  | { readonly scope: "server" }
  | { readonly scope: "workspace"; readonly workspaceId: string }
  | { readonly scope: "session"; readonly sessionId: string };

/** Narrows `View.changed` to some of the pages watched now. */
export interface ViewWhere {
  readonly target?: ViewWhereTarget;
  readonly page?: string;
}

/**
 * A conversation's documents as pi-durable hands them to a tool (`api`), a hook or a task, or as a
 * chat target's `conversation`: `View.changed` finds the chat they belong to.
 */
export type ViewConversationOf = DocumentReader & { readonly conversationId: ConversationId };

export interface View<State = unknown> extends ViewDefinition<State> {
  /**
   * What `load` reads changed: every watched page of this view (or those `where` names) draws
   * again, and so does a chat's index for a chat view. A tool, hook or task may pass its `api`
   * (`board.changed(api)`): the pages of the chat that conversation belongs to.
   */
  changed(where?: ViewWhere | ViewConversationOf): void;
}

/** A view as plugins write it; `definePlugin({ views })` contributes it. */
export function defineView<State>(definition: ViewDefinition<State>): View<State> {
  const chatView = definition.placement?.at === "chat";
  return {
    ...definition,
    changed: (where) => {
      if (where && "conversationId" in where) {
        void chatOf(where).then((sessionId) => {
          if (sessionId !== undefined)
            redrawView(definition.id, chatView, { target: { scope: "session", sessionId } });
        });
        return;
      }
      redrawView(definition.id, chatView, where);
      // What `load` reads may be what `listedWhen` reads.
      viewListingsMayHaveChanged();
    },
  };
}

/** The chat `of` belongs to, read through the bound sessions; undefined when none is. */
async function chatOf(of: ViewConversationOf): Promise<string | undefined> {
  try {
    return await sessions?.of(of, BACKGROUND_CONTEXT);
  } catch (error) {
    log.warn("views.changed_unresolved", { error: safeErrorMessage(error) });
    return undefined;
  }
}

/** Oppi's registry of views: each plugin contributes its list (`PluginHost` composes them). */
export const Views = defineRegistry<readonly View[], readonly HostedView[]>("oppi.views", {
  version: 1,
});

/** A composed view, the plugin it came from (which the log names), and that plugin's switch. */
export interface HostedView {
  readonly view: View;
  readonly plugin: string;
  /** Its plugin's extension, whose switch it follows; a views-only plugin has none: always on. */
  readonly extension?: string;
  /** The runtimes whose sessions that extension allows: where a chat view is offered. */
  readonly runtimes: readonly PluginRuntime[];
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
  const { at } = value;
  if (at === "place")
    return (APP_PLACES as readonly unknown[]).includes(value.place)
      ? undefined
      : `names ${JSON.stringify(value.place)}, which is not an app place`;
  if (at !== "sidebar" && at !== "settings" && at !== "serverMenu" && at !== "chat")
    return "must be sidebar(), settings(), serverMenu(), chat() or appPlace()";
  const ordered = typeof value.order === "number" && Number.isFinite(value.order);
  if (!ordered && !(at === "chat" && value.order === undefined)) return "has no order number";
  if (at === "chat") {
    if (value.opens !== undefined && value.opens !== "drawer" && value.opens !== "pane")
      return "opens neither a drawer nor a pane";
    if (value.size !== undefined && !["narrow", "regular", "wide"].includes(value.size as string))
      return "has a size other than narrow, regular or wide";
    if (value.pinnable !== undefined && typeof value.pinnable !== "boolean")
      return "has a pinnable that is not true or false";
    return undefined;
  }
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
  if (value.symbol !== undefined && !ICONS.has(value.symbol as string))
    return `has symbol ${JSON.stringify(value.symbol)}, which is not an allowed symbol`;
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
// Scopes and offering: what a watch may name, and whether a view is offered there
// ---------------------------------------------------------------------------------------------

/** A watch's `scope` as its parts: `server`, `workspace:<id>`, `session:<id>`. */
export type ViewScope =
  | { readonly scope: "server" }
  | { readonly scope: "workspace"; readonly workspaceId: string }
  | { readonly scope: "session"; readonly sessionId: string };

/**
 * The scopes a view serves: a chat view and the chat index one chat; any other the server, and one
 * workspace when its placement says so.
 */
export function viewScopes(view: Pick<View, "id" | "placement">): ViewScope["scope"][] {
  const placement = view.placement;
  if (view.id === CHAT_INDEX_ID || placement?.at === "chat") return ["session"];
  return placement &&
    (placement.at === "sidebar" || placement.at === "settings") &&
    placement.workspace
    ? ["server", "workspace"]
    : ["server"];
}

/** The scope a watch names, when `view` serves it. */
export function viewScope(
  view: Pick<View, "id" | "placement">,
  scope: string,
): ViewScope | undefined {
  const scopes = viewScopes(view);
  if (scope === "server") return scopes.includes("server") ? { scope: "server" } : undefined;
  const [kind, ...rest] = scope.split(":");
  const id = rest.join(":");
  if (!id) return undefined;
  if (kind === "workspace" && scopes.includes("workspace"))
    return { scope: "workspace", workspaceId: id };
  if (kind === "session" && scopes.includes("session")) return { scope: "session", sessionId: id };
  return undefined;
}

/** Whether `view` is offered by its placement's feature switch: on, or it names none. */
export function viewOn(
  view: Pick<View, "placement">,
  features: Readonly<ServerFeatureSwitches>,
): boolean {
  const placement = view.placement;
  const feature =
    placement && (placement.at === "sidebar" || placement.at === "settings")
      ? placement.feature
      : undefined;
  return feature === undefined || features[feature];
}

/**
 * Whether `hosted` is offered by its plugin's extension: on (`extensionEnabled`), and for a chat
 * of `runtime` allowed there. A views-only plugin has no switch and is always on.
 */
export function viewEnabled(
  hosted: HostedView,
  extensionEnabled: (name: string) => boolean,
  runtime?: PluginRuntime,
): boolean {
  if (hosted.extension === undefined) return true;
  if (!extensionEnabled(hosted.extension)) return false;
  return runtime === undefined || hosted.runtimes.includes(runtime);
}

/** The view as `/server/info` lists it: today's entry fields, and `at`. */
export function viewEntryInfo(
  view: View,
  placement: Exclude<ViewPlacement, undefined>,
): ScreenSidebarEntry {
  if (placement.at === "chat")
    return {
      id: view.id,
      title: view.title,
      icon: view.icon,
      order: placement.order ?? 0,
      scopes: ["session"],
      at: "chat",
      // What the app opens it in, written out so the app keeps no defaults of its own.
      opens: placement.opens ?? "drawer",
      size: placement.size ?? "regular",
      ...(placement.pinnable ? { pinnable: true as const } : {}),
    };
  if (placement.at === "place")
    return {
      id: view.id,
      title: view.title,
      icon: view.icon,
      order: 0,
      scopes: ["server"],
      at: "place",
      place: placement.place,
    };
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
  /**
   * Chat views, apart for the same reason: how each opens. Which ones a chat shows is its index's
   * (`CHAT_INDEX_ID`), which also asks the runtime of the chat's session.
   */
  readonly chat: ScreenSidebarEntry[];
  /**
   * The views that are the screens of the app's own places, apart for the same reason: the app
   * opens each from that place's own row, command and links, one view per place.
   */
  readonly places: ScreenSidebarEntry[];
  /** Every view the stream serves now, listed or not, the chat index first. */
  readonly entries: string[];
}

/** The views whose feature and extension are on, by placement, each list by `order` then id. */
export function viewListings(
  host: Pick<ViewHost, "views" | "extensionEnabled"> | undefined,
  features: Readonly<ServerFeatureSwitches>,
): ViewListings {
  const offered = (host?.views() ?? []).filter(
    (hosted) =>
      viewOn(hosted.view, features) &&
      viewEnabled(hosted, (name) => host?.extensionEnabled(name) ?? false),
  );
  const placed = (at: ViewPlacement["at"][]): ScreenSidebarEntry[] =>
    offered
      .flatMap(({ view, plugin }) =>
        view.placement && at.includes(view.placement.at) && listed(view, view.placement, plugin)
          ? [viewEntryInfo(view, view.placement)]
          : [],
      )
      .sort((a, b) => a.order - b.order || (a.id < b.id ? -1 : a.id > b.id ? 1 : 0));
  return {
    sidebar: placed(["sidebar", "settings"]),
    serverMenu: placed(["serverMenu"]),
    chat: placed(["chat"]),
    // One screen per place, should two built-ins claim one: the first by id.
    places: placed(["place"]).filter(
      (entry, index, all) => all.findIndex((other) => other.place === entry.place) === index,
    ),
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
// Sessions: what a `session:<id>` scope reads, bound by the server
// ---------------------------------------------------------------------------------------------

/** A chat as a `session:<id>` scope finds it. */
export interface ViewSession {
  /** A durable chat's, bound to its conversation; a Classic chat has none, so no chat views. */
  readonly target?: ViewSessionTarget;
  /** Where its tools run, which a chat view's plugin must allow (`runtimes`). */
  readonly runtime: PluginRuntime;
}

/** The server's sessions, as views reach them (`serveViewSessions`). */
export interface ViewSessions {
  /**
   * The session `sessionId` names, when the caller may see it: as on the session routes, any
   * session that exists. Read at each draw, so a durable session bound since the page opened
   * brings its conversation.
   */
  find(sessionId: string): ViewSession | undefined;
  /** The chat a conversation's documents belong to; undefined when none is. */
  of(conversation: ViewConversationOf, context: Context): Promise<string | undefined>;
}

let sessions: ViewSessions | undefined;

/** The server binds its sessions once they exist; tests bind their own. */
export function serveViewSessions(port: ViewSessions | undefined): void {
  sessions = port;
}

/** The chat `session:<id>` names, when it exists. */
export function viewSession(sessionId: string): ViewSession | undefined {
  return sessions?.find(sessionId);
}

/** The target a scope names now: a chat's only while it is a durable session's, bound. */
function targetOf(scope: ViewScope): ViewTarget | undefined {
  return scope.scope === "session" ? viewSession(scope.sessionId)?.target : scope;
}

// ---------------------------------------------------------------------------------------------
// The chat index: one page per chat that lists its chat views
// ---------------------------------------------------------------------------------------------

/**
 * The entry id of each chat's index, watched as `{ entry: CHAT_INDEX_ID, scope: "session:<id>",
 * page: "list" }`: an `item` per chat view offered in that chat whose `load` answers, made from
 * its page's `summary` (else its title and icon), with an `oppi://panel` link that opens it. A
 * view's id cannot be it. A Classic chat's index is empty, and a server from before chat views
 * answers `ended: gone`: no chat views either way.
 */
export const CHAT_INDEX_ID = "oppi.chat";

/** The core's own plugin name, which the index is listed under in the log. */
const CORE_PLUGIN = "@oppi/core";

/** The `oppi://panel` link that opens a chat view in its chat. */
function chatViewLink(sessionId: string, view: string): string {
  return `oppi://panel?session=${encodeURIComponent(sessionId)}&id=${encodeURIComponent(view)}`;
}

/** What the index is drawn from: its items, and each live chat view's last state, by id. */
interface ChatIndex {
  readonly items: ScreenItemRow[];
  readonly states: Readonly<Record<string, unknown>>;
}

/** The chat views offered in the chat `sessionId` names, by `order` then id. */
function chatViews(sessionId: string): HostedView[] {
  const host = loaded;
  const session = viewSession(sessionId);
  if (!host || !session) return [];
  return host
    .views()
    .filter(
      (hosted) =>
        hosted.view.placement?.at === "chat" &&
        viewEnabled(hosted, (name) => host.extensionEnabled(name), session.runtime),
    )
    .sort((a, b) => {
      const order = (hosted: HostedView): number =>
        hosted.view.placement?.at === "chat" ? (hosted.view.placement.order ?? 0) : 0;
      const [x, y] = [a.view.id, b.view.id];
      return order(a) - order(b) || (x < y ? -1 : x > y ? 1 : 0);
    });
}

/** A chat's index: one section of items, one per chat view live in that chat. */
export function chatIndexPage(items: ScreenItemRow[]): ScreenPage {
  return { title: "Chat", sections: [{ id: "views", rows: items }] };
}

/** A chat view as its index lists it: its summary, or its title and icon, opening it. */
export function chatIndexItem(
  view: Pick<View, "id" | "title" | "icon">,
  sessionId: string,
  summary: ScreenSummary | undefined,
): ScreenItemRow {
  return {
    kind: "item",
    id: view.id,
    title: summary?.title ?? view.title,
    ...(summary?.subtitle !== undefined ? { subtitle: summary.subtitle } : {}),
    symbol: summary?.symbol ?? view.icon,
    ...(summary?.status ? { status: summary.status } : {}),
    ...(summary?.since !== undefined ? { since: summary.since } : {}),
    ...(summary?.progress !== undefined ? { progress: summary.progress } : {}),
    link: chatViewLink(sessionId, view.id),
  };
}

const chatIndex: View<ChatIndex> = defineView<ChatIndex>({
  id: CHAT_INDEX_ID,
  title: "Chat",
  icon: "list.bullet",
  load: async (at, previous, context) => {
    if (at.target.scope !== "session") return undefined;
    const { sessionId } = at.target;
    const first: ViewAt = { page: VIEW_FIRST_PAGE, target: at.target, summary: true };
    const states: Record<string, unknown> = {};
    const items = await Promise.all(
      chatViews(sessionId).map(async ({ view, plugin }): Promise<ScreenItemRow | undefined> => {
        try {
          const state = await view.load(first, previous?.states[view.id], context);
          if (state === undefined) return undefined;
          states[view.id] = state;
          const page = view.page(state, first);
          return page ? chatIndexItem(view, sessionId, page.summary) : undefined;
        } catch (error) {
          // A view that fails keeps its pill: it opens on the view's own failed page, with Retry.
          log.warn("views.load_failed", {
            plugin,
            view: view.id,
            page: VIEW_FIRST_PAGE,
            index: CHAT_INDEX_ID,
            error: safeErrorMessage(error),
          });
          return {
            ...chatIndexItem(view, sessionId, undefined),
            status: { text: "Couldn't load", symbol: "exclamationmark.triangle", tone: "danger" },
          };
        }
      }),
    );
    return { items: items.filter((item) => item !== undefined), states };
  },
  page: ({ items }) => chatIndexPage(items),
  watch: (at, changed, context) => {
    if (at.target.scope !== "session") return () => undefined;
    const first: ViewAt = { page: VIEW_FIRST_PAGE, target: at.target, summary: true };
    const stops = chatViews(at.target.sessionId).flatMap(({ view, plugin }) => {
      try {
        const stop = view.watch?.call(view, first, changed, context);
        return typeof stop === "function" ? [stop] : [];
      } catch (error) {
        log.warn("views.watch_failed", { plugin, view: view.id, error: safeErrorMessage(error) });
        return [];
      }
    });
    return () => {
      for (const stop of stops) stop();
    };
  },
});

/** The chat index as the host composes it, ahead of every plugin's views. */
export const CHAT_INDEX: HostedView = {
  view: chatIndex as View,
  plugin: CORE_PLUGIN,
  runtimes: [],
};

// ---------------------------------------------------------------------------------------------
// The view object: one Chord `local` type for every view, per `{ view, scope, page }`
// ---------------------------------------------------------------------------------------------

/**
 * What `act` takes: the action, the row or section that asked, the draft, the new value or the
 * chosen menu entry's values, and Edit's order.
 */
export interface ViewActArgs {
  action: string;
  row?: string;
  section?: string;
  values?: ScreenValue[];
  order?: ScreenOrder[];
}

const actArgs = obj({
  action: str(),
  row: opt(str()),
  section: opt(str()),
  values: opt(arr(obj({ field: str(), value: union([str(), bool()]) }))),
  order: opt(arr(obj({ section: str(), items: arr(str()) }))),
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
const ViewDocument = defineDocument("oppi.view.page", {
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

/**
 * The plugin host's side the stream reads: the composed views (the chat index first), the
 * extension switches they follow, and a view's object by params.
 */
export interface ViewHost {
  views(): readonly HostedView[];
  /** Whether the extension `name` is on (`oppi extensions enable|disable`), read at each use. */
  extensionEnabled(name: string): boolean;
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
  listedNow = listedViews();
  // The first load ends: apps read the views `/server/info` lists from now on.
  if (views) announce?.();
}

export function loadedViews(): ViewHost | undefined {
  return loaded;
}

/**
 * Tells apps to read `/server/info` again (the server sends `features_changed`), and the stream to
 * end watches of a view no longer offered.
 */
let announce: (() => void) | undefined;

export function announceViewListings(listener: (() => void) | undefined): void {
  announce = listener;
}

/** The views offered and listed at the last check, by id; undefined before the plugins load. */
let listedNow: string | undefined;
let recheck: NodeJS.Immediate | undefined;

function listedViews(): string | undefined {
  const host = loaded;
  return host
    ?.views()
    .filter(
      (hosted) =>
        viewEnabled(hosted, (name) => host.extensionEnabled(name)) &&
        (!hosted.view.placement || listed(hosted.view, hosted.view.placement, hosted.plugin)),
    )
    .map(({ view }) => view.id)
    .join("\n");
}

/**
 * What a `listedWhen` or an extension switch reads may have changed: a view's `changed()`, a saved
 * server setting, a switched extension, a plugin reload. Checks again once the current turn's work
 * is done (a setting's own effects included), and tells apps only when the offered or listed set
 * changed.
 */
export function viewListingsMayHaveChanged(): void {
  recheck ??= setImmediate(() => {
    recheck = undefined;
    const now = listedViews();
    if (now === undefined || now === listedNow) return;
    listedNow = now;
    announce?.();
  });
}

/**
 * An extension was switched on or off: each chat's index lists, and watches, what is offered now,
 * and apps and the stream hear when the offered set moved.
 */
export function viewSwitchesChanged(): void {
  for (const page of live.get(CHAT_INDEX_ID) ?? []) {
    page.restartWatch();
    void page.draw();
  }
  viewListingsMayHaveChanged();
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

/** A view's pages `where` names, and for a chat view the index of each chat it names. */
function redrawView(id: string, chatView: boolean, where: ViewWhere | undefined): void {
  redrawLive(id, where);
  if (!chatView) return;
  const target = where?.target;
  if (!target) redrawLive(CHAT_INDEX_ID, undefined);
  else if (target.scope === "session") redrawLive(CHAT_INDEX_ID, { target });
}

/**
 * Chat `sessionId` bound its durable conversation (its first start, or the branch it follows): its
 * pages draw again, and one opened before the chat had a conversation starts following its view.
 */
export function viewSessionBound(sessionId: string): void {
  const where: ViewWhere = { target: { scope: "session", sessionId } };
  for (const pages of live.values())
    for (const page of pages) if (page.matches(where)) page.bound();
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
    const doc = self.document(ViewDocument);
    const shown = new LivePage(view, page, scope, find, (value, context) =>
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
  /** The scope the watch named; a chat's target is read again at each draw. */
  private readonly scope: ViewScope | undefined;
  /** Where the page was last drawn for; undefined while its chat does not exist. */
  private at: ViewAt | undefined;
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
  /**
   * The page as last drawn: an item's or a header menu's action reads its `values` from it, and
   * Edit's order its ids.
   */
  private shown?: ScreenPage;
  /**
   * Every action an item on this page has named (its button, a swipe action, a menu entry), or a
   * section's header menu, since it opened. Such an action runs only for such a row or section,
   * with values an entry of it carries, even once none on the page shows it: an app's old copy of
   * the page cannot make it take values of its own.
   */
  private readonly claimed = new Set<string>();
  private stopWatch?: () => void;
  /** Bumped at each watch start and stop: a stopped watch's late `changed` does nothing. */
  private watchGeneration = 0;

  constructor(
    private readonly id: string,
    private readonly page: string,
    scope: string,
    private readonly find: (id: string) => HostedView | undefined,
    private readonly put: Put,
  ) {
    const hosted = find(id);
    this.scope = hosted ? viewScope(hosted.view, scope) : undefined;
    this.at = this.resolve();
    this.opened = new Promise((resolve) => (this.markOpened = resolve));
  }

  /** Where the page is for now: a chat's session read again, so its conversation is current. */
  private resolve(): ViewAt | undefined {
    const target = this.scope && targetOf(this.scope);
    return target ? { page: this.page, target } : undefined;
  }

  /**
   * Whether this is the index of a chat that exists but has no conversation (a Classic one): it
   * has no chat views, so its index is empty, as a durable chat's with none is.
   */
  private classicIndex(): boolean {
    const scope = this.scope;
    return (
      this.id === CHAT_INDEX_ID && scope?.scope === "session" && !!viewSession(scope.sessionId)
    );
  }

  matches(where: ViewWhere | undefined): boolean {
    if (where?.page !== undefined && where.page !== this.page) return false;
    const target = where?.target;
    if (!target) return true;
    const scope = this.scope;
    if (!scope || target.scope !== scope.scope) return false;
    if (target.scope === "workspace")
      return scope.scope === "workspace" && target.workspaceId === scope.workspaceId;
    if (target.scope === "session")
      return scope.scope === "session" && target.sessionId === scope.sessionId;
    return true;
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

  /**
   * Its chat bound a conversation: it draws again, and if it opened before the chat had one, so had
   * nowhere to watch, it follows its view from now.
   */
  bound(): void {
    if (this.isOpen && !this.stopWatch) {
      this.at = this.resolve();
      this.startWatch();
    }
    void this.draw();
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
    const at = this.at;
    if (!hosted || !watch || !at) return;
    const generation = ++this.watchGeneration;
    try {
      const stop = watch.call(
        hosted.view,
        at,
        () => {
          if (generation === this.watchGeneration) void this.draw();
        },
        this.context,
      );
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
    const at = (this.at = this.resolve());
    if (!hosted || !at) return this.show(this.classicIndex() ? chatIndexPage([]) : { gone: true });
    const { view } = hosted;
    if (this.failed) await this.show(LOADING);
    let page: ViewPage | undefined;
    try {
      const state = await view.load(at, this.state?.value, this.context);
      if (state === undefined) return this.show({ gone: true });
      this.state = { value: state };
      page = view.page(state, at);
    } catch (error) {
      this.report(hosted, "views.load_failed", error);
      this.failed = true;
      return this.show(failedPage(view, error));
    }
    let sent: ScreenPage | undefined;
    try {
      sent = page && this.decorated(page, view);
    } catch (error) {
      // A menu naming an action that does not say it is an entry's.
      this.report(hosted, "views.load_failed", error);
      this.failed = true;
      return this.show(failedPage(view, error));
    }
    this.failed = false;
    return this.show(sent ?? { gone: true });
  }

  /** The page again from the last state, without loading: an action's `pending` came or went. */
  private async repaint(): Promise<void> {
    const hosted = this.find(this.id);
    if (!hosted || !this.state || !this.at || this.failed) return;
    try {
      const page = hosted.view.page(this.state.value, this.at);
      if (page) await this.show(this.decorated(page, hosted.view));
    } catch {
      // The next draw reports it.
    }
  }

  private decorated(page: ViewPage, view: View): ScreenPage {
    return viewPageLent(page, view, (run) => this.running.has(run));
  }

  private async show(value: ScreenPage | { gone: true }): Promise<void> {
    // What the app holds: a page the stream refuses never reaches it, so the last good one stays.
    if ("gone" in value) this.shown = undefined;
    else {
      const sent = screenPageToSend(value);
      if (sent.problem === undefined) {
        this.shown = sent.page;
        for (const item of itemRows(sent.page))
          for (const action of [...actionsOf(item), ...menuActions(item.menu)])
            this.claimed.add(action.id);
        for (const section of sent.page.sections)
          for (const action of menuActions(section.menu)) this.claimed.add(action.id);
      }
    }
    try {
      await this.put(value as unknown as JsonValue, this.context);
    } catch (error) {
      // The object ended meanwhile: no one watches what it would show.
      if (!this.context.abortSignal?.aborted) throw error;
    }
  }

  async act(args: ViewActArgs, context: Context): Promise<unknown> {
    if (args.action === VIEW_REFRESH_ACTION) {
      await this.draw();
      return { ok: true };
    }
    await this.opened;
    const hosted = this.find(this.id);
    const action = hosted && actionOf(hosted.view, args.action);
    if (!hosted || !action) return { ok: false, message: `Unknown action ${args.action}` };
    const at = this.at;
    if (!this.state || !at) return { ok: false, message: "This page has not loaded." };
    const input = this.input(args, action);
    if ("problem" in input) return { ok: false, message: input.problem };
    const { target, values, run, order } = input;
    this.running.set(run, (this.running.get(run) ?? 0) + 1);
    if (action.pending) await this.repaint();
    let answer: { ok: boolean; message?: string; nav?: ScreenNav };
    try {
      const result = await action.run(
        { ...target, values, ...(order ? { order } : {}) },
        { at, state: this.state.value },
        context,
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
    // The change may show on every page of the view, and in its chat's pill. This one answers
    // once it has drawn; one the answer closes (`pop`) answers first, so the person's page closes
    // before it can show gone. Another device on it still sees what changed.
    for (const page of live.get(this.id) ?? []) if (page !== this) void page.draw();
    if (at.target.scope === "session")
      redrawLive(CHAT_INDEX_ID, { target: { scope: "session", sessionId: at.target.sessionId } });
    if (answer.nav?.kind === "pop") setImmediate(() => void this.draw());
    else await this.draw();
    return answer;
  }

  /**
   * What an action runs with, read from the page the app holds, or why it cannot run. An entry's
   * action (`entry`), and one an item or a header menu has named on this page, runs only for such
   * a row or section of this page, with the values one of its entries carries, whatever the app
   * sent: an app cannot make a row's action act on another row's job, or on one it names itself,
   * nor run it from another page of the view. The app's values only choose among the entries
   * (Move to ▸ each section); without them, the row's button and swipe actions name one. Edit's
   * order goes only to the page's `edit` action, in ids the page holds. Any other action takes
   * the app's values: a switch's new value, a form's draft. `target` is the row or section the
   * action runs for, the one checked here when it was; an act never names both.
   */
  private input(
    args: ViewActArgs,
    action: ViewAction<unknown>,
  ):
    | {
        target: { row?: string; section?: string };
        values: Record<string, string | boolean>;
        run: string;
        order?: ScreenOrder[];
      }
    | { problem: string } {
    if (args.row !== undefined && args.section !== undefined)
      return { problem: "An action runs for a row or a section, not both." };
    const shown = this.shown;
    if (args.order !== undefined) {
      if (!shown?.edit || shown.edit.action !== args.action)
        return { problem: "Only the page's edit action takes an order." };
      const problem = orderProblem(shown, args.order);
      return problem
        ? { problem }
        : { target: {}, values: {}, run: args.action, order: args.order };
    }
    if (action.entry !== true && !this.claimed.has(args.action)) {
      const values: Record<string, string | boolean> = {};
      for (const { field, value } of args.values ?? []) values[field] = value;
      const target =
        args.row !== undefined
          ? { row: args.row }
          : args.section !== undefined
            ? { section: args.section }
            : {};
      return { target, values, run: args.action };
    }
    const named = (entries: readonly ScreenItemAction[]): ScreenItemAction[] =>
      entries.filter((entry) => entry.id === args.action);
    if (args.section !== undefined) {
      const section = shown?.sections.find((candidate) => candidate.id === args.section);
      const entry = section && chosen([], named(menuActions(section.menu)), args.values);
      if (!section || !entry) return { problem: "That section has no such action." };
      return {
        target: { section: section.id },
        values: { ...entry.values },
        run: sectionRun(args.action, section.id),
      };
    }
    const item = itemRows(shown).find((row) => row.id === args.row);
    const entry =
      item && chosen(named(actionsOf(item)), named(menuActions(item.menu)), args.values);
    if (!item || !entry) return { problem: "That row has no such action." };
    // One row's run shows as its own: stopping one job leaves every other Stop as it was.
    return {
      target: { row: item.id },
      values: { ...entry.values },
      run: itemRun(args.action, item.id),
    };
  }

  private report(hosted: HostedView, event: string, error: unknown, args?: ViewActArgs): void {
    log.warn(event, {
      plugin: hosted.plugin,
      view: this.id,
      page: this.page,
      ...(args ? { action: args.action } : {}),
      error: safeErrorMessage(error),
    });
  }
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
