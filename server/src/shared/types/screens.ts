// Plugin screens: the views a plugin contributes (`defineView`, `plugin-views.ts`), listed
// at a placement, and the list pages they draw, one per `{ scope, page }`, watched over
// `WS /screens/stream`. The vocabulary is open and additive, with its envelope versioned as one
// integer (`capabilities.screens.v`); the app draws it with its own list kit, so a page is data,
// never code. Fixtures: `protocol/screens.json` (server `screens-fixtures.test.ts`, Apple
// `PluginScreenProtocolTests`).
//
// A new row kind is additive and keeps the version: an app that predates it draws the row's
// `fallback` text (its text floor), and once per page a footnote to update the app. A new field on
// a kind it knows it draws without: a running item's `since` or `progress`, say. So are the page's
// `switcher` and `edit`, a section's `layout`, `menu` and `reorderable`, and an item's `menu`: an
// app that predates them draws the selected page, its sections as rows, and each item's swipe
// actions in its context menu, with no Edit. So are a button's `as`, `symbol` and `undo`, an item's
// `state`, `from` and `artifacts`, a section's `card`, a choice's `open`, and the page's `foot`: a
// page that any app may open sends what an app from before them needs beside them. A host may read from
// a watch's `draws` that the app has them (`cards`), and then leave that out.
//
// Chat views: each chat watches one index page, `{ entry: "oppi.chat", scope: "session:<id>",
// page: "list" }`, an `item` per chat view live in that chat, from the view's `summary`, whose
// `link` (`oppi://panel?session=<id>&id=<view>`) opens it. `/server/info`'s `chat` list says what
// each opens in. Chat views need a durable session: a Classic chat's index is empty, and a
// server from before chat views ends that watch `gone`, so the chat has none either way.

import type { ServerFeature } from "./capabilities.js";
import type { IconChoice } from "./icon.js";
import type { AiSharing, AiSharingRecipient, ConversationDocOp } from "./protocol.js";
import type { SessionSummary } from "./session.js";

/** A word's colour, the only styling a page has. Status is always a word, never tone alone. */
export type ScreenTone = "secondary" | "accent" | "success" | "warning" | "danger";

/** How many of something: a word and its number, as a chat view's pill and a session's row draw them. */
export interface ScreenTally {
  title: string;
  value: number;
  tone?: ScreenTone;
}

/** A row's status: a word, an optional symbol from the surface icon allow-list, and a tone. */
export interface ScreenStatus {
  text: string;
  symbol?: string;
  tone?: ScreenTone;
}

/**
 * What a button means; the app alone picks how each looks, where it stands. `main`: the one that goes
 * on, one a card; a second reads as `normal`. `quiet`: the way out. `careful`: it removes something
 * or can't be taken back; it says `role: "destructive"` too, for an app from before this. A word the
 * app does not know reads as `normal`.
 */
export type ScreenButtonMeaning = "main" | "normal" | "quiet" | "careful";

/**
 * How what an item tells of stands: the app draws its symbol and colour, and says its word. An app
 * from before it draws the item's `symbol` and `status`, which are sent beside it.
 */
export type ScreenItemState = "failed" | "waiting" | "done";

/**
 * Who asks or tells, and the project it is about, each with its icon. In a `card` it stands in place
 * of the section's `header`, which says the same to an app from before it.
 */
export interface ScreenFrom {
  title: string;
  symbol?: string;
  place?: string;
  /** The icon somebody chose for the project; the app has its own for one without. */
  placeIcon?: IconChoice;
}

/**
 * The chat and the project an item is about, by their ids: a lock on either hides on that device what the
 * item, or the card it leads, says. A `link` to a chat says the chat; the project of one the app does not
 * list, and of an item without a link, only this says. `{}`: the server can't say which.
 */
export interface ScreenHome {
  session?: string;
  workspace?: string;
}

/**
 * A file something is about or made, shown small where it stands and large in the app's own viewer on a
 * tap. `file` is an absolute path on the server's host, or with `session` a path in that chat's
 * folder. Either is read as the signed-in person over the file routes, which refuse credentials;
 * one that can't be read says so in its place. `rev` changes when its content does. Without `kind`
 * the app goes by the name; a kind it does not know is a file.
 */
export interface ScreenArtifact {
  file: string;
  session?: string;
  name: string;
  size?: number;
  kind?: "picture" | "drawing" | "clip" | "sound" | "page" | "document" | "diff" | "file";
  rev?: string;
}

/**
 * What every row kind has. `fallback` is the row as plain text, its text floor: what an app that
 * does not know the kind draws in its place, and what `oppi view show` prints. An author's travels
 * as written. The server sends a computed one only for a kind added after the text floor
 * (`sendsFloor` in `plugin-screens.ts`); for the eight before it, every app that reads `fallback`
 * draws the row itself, so their floors are computed only on demand.
 */
export interface ScreenRowBase {
  id: string;
  fallback?: string;
}

/**
 * An action on an item: its own button trailing the row (`action`), or one of the row's swipe
 * actions (`actions`). Either sends `act { action: id, row }` for the row, and the server reads
 * `values` from the page it sent, never from the app. A view's host fills `title`, `symbol`,
 * `role`, `confirm` and, while the action runs, `disabled` and its `pending` title from the view
 * action `id` names (`plugin-views.ts`), as it does for a button row. `symbol`, an SF Symbol from
 * the surface icon allow-list, shows where the app draws an icon for it (a swipe action).
 * `fullSwipe: false` keeps a full swipe from running it: the person taps it. An action with a
 * `confirm` never runs that way. `undo` holds it as a button's does (`ScreenButtonRow`).
 */
export interface ScreenItemAction {
  id: string;
  title: string;
  as?: ScreenButtonMeaning;
  undo?: true;
  values?: Record<string, string | boolean>;
  symbol?: string;
  role?: "destructive";
  confirm?: ScreenConfirm;
  disabled?: boolean;
  fullSwipe?: false;
}

/**
 * A menu entry that runs a view action: an item action that may be `checked` (Layout ▸ ✓ Rows).
 * Unlike a row's button and swipe actions, one menu may name an action several times with other
 * `values` (Move to ▸ each section): the app sends the chosen entry's `values` back, and the
 * server runs the action only with values an entry of that row or section on its page carries.
 */
export interface ScreenMenuAction extends ScreenItemAction {
  checked?: boolean;
}

/** A menu entry that opens another page of the view: pushed, or presented as a sheet (a form). */
export interface ScreenMenuPage {
  title: string;
  symbol?: string;
  push?: string;
  present?: string;
}

/**
 * Entries under one title: a submenu, or with `inline` a group set apart by separators in its
 * parent, its title (if any) above it.
 */
export interface ScreenMenuGroup {
  title?: string;
  symbol?: string;
  inline?: boolean;
  children: ScreenMenuEntry[];
}

/**
 * One entry of a section's header menu or an item's context menu: an action (`id`), a page
 * (`push` or `present`), or a group (`children`).
 */
export type ScreenMenuEntry = ScreenMenuAction | ScreenMenuPage | ScreenMenuGroup;

/**
 * A row that opens something: another page of this entry (`push`), a web page (`url`), a file on
 * the server's host (`file`, an absolute path), which the app opens in its own file viewer with
 * whatever editing the server allows for that file, an `oppi://` link the app's link router
 * opens (`link`), or a place of the host's tree (`place`, on a host with `capabilities.places`), and
 * with `placeItem` that item of the place. At most one of the five. `symbol` leads the row; `subtitle` may run several lines.
 * `icon`, an icon the person chose (a saved Agent's: emoji, SF Symbol, Genmoji or image), leads it
 * instead where the app draws icons; an app that does not know `icon` draws `symbol`.
 *
 * `at` (epoch ms) is when the item last did something: the app words it (`42m ago`) at the end of
 * the title's line and keeps the words current. A running item has `since` instead.
 *
 * Running work: `since` (epoch ms) is a start the app counts up from as elapsed text, `progress`
 * (0 to 1) a static bar, `action` a button on the row, and `detail` rows behind a disclosure the
 * person expands in place: an output tail, a value or two. Detail rows carry no `detail`.
 *
 * `actions` (at most `SCREEN_ITEM_MAX_ACTIONS`) are the row's swipe actions: the app offers them
 * at the row's trailing swipe and in its context menu (a long press, a secondary click), first
 * nearest the edge. Within a row's button and swipe actions an action id names one set of
 * `values`: an entry may repeat the button's id only with the button's values. `menu`, when set,
 * is the context menu instead, and may hold more entries, submenus and checkmarks.
 *
 * In a `tiles` section an item draws as a tile (`ScreenSection.layout`). `titleFromLink` says
 * `title` only stands in for the `link`'s own name: a tile shows a web page's own title in its
 * place once the app has read it.
 *
 * `gone`: what the item names is not there any more (a deleted file, a removed workspace). The app
 * draws it dimmed, reads no preview of its link, and neither opens nor drags it; a tap runs its
 * `action` instead (asking its `confirm` first), which then shows no button of its own.
 *
 * `tallies`: on an item of a chat's index only, from its view's summary (`ScreenSummary`).
 *
 * `artifacts` (at most `SCREEN_ITEM_MAX_ARTIFACTS`): what it made or is about, as previews under it.
 *
 * `home`: whose lock holds it, where its `link` does not say so (`ScreenHome`).
 */
export interface ScreenItemRow extends ScreenRowBase {
  kind: "item";
  title: string;
  titleFromLink?: boolean;
  gone?: boolean;
  subtitle?: string;
  symbol?: string;
  icon?: IconChoice;
  status?: ScreenStatus;
  push?: string;
  url?: string;
  file?: string;
  link?: string;
  place?: string;
  placeItem?: string;
  at?: number;
  since?: number;
  progress?: number;
  action?: ScreenItemAction;
  actions?: ScreenItemAction[];
  menu?: ScreenMenuEntry[];
  detail?: ScreenRow[];
  tallies?: ScreenTally[];
  state?: ScreenItemState;
  from?: ScreenFrom;
  home?: ScreenHome;
  artifacts?: ScreenArtifact[];
}

/** A label and its value. `mono` sets both in monospace, the label quieter: a key and its value. */
export interface ScreenValueRow extends ScreenRowBase {
  kind: "value";
  label: string;
  value: string;
  mono?: boolean;
}

/**
 * Text on its own: a URL, a command, a note, an error.
 *
 * `approval`: the id of a request that takes a yes signed on the device (`RequestApprovalsCapability`). Where
 * the server says it takes such a yes, the app draws a button in place of the text, which opens the request; any
 * other app draws the text. A pointer only: the app reads all it shows and signs from the server's own answer for that id.
 */
export interface ScreenTextRow extends ScreenRowBase {
  kind: "text";
  text: string;
  style?: "body" | "footnote";
  mono?: boolean;
  tone?: ScreenTone;
  selectable?: boolean;
  approval?: string;
}

/**
 * A switch. On a page without `submit` a change sends `act { action, row, values }`; on a form
 * page it writes the local draft under the row's id.
 */
export interface ScreenToggleRow extends ScreenRowBase {
  kind: "toggle";
  label: string;
  value: boolean;
  action?: string;
  disabled?: boolean;
}

/**
 * One of a few values; the app picks a menu or, for up to 3 options, a segmented control. Acts
 * or drafts as a toggle.
 * The chosen option's `footer` leads its section's footer, so a form explains what is picked as
 * the person picks it, without a round trip.
 *
 * `open`: every option in sight, with a mark, its reason (`why`), "Recommended" and its `file` as a
 * picture or a row; its `footer` is not drawn. An option whose `value` is empty stands for none: it
 * is not drawn, and a second tap on the picked one chooses it.
 *
 * `several`, with `open` only: any number may be picked, each with a box. `value` lists the picked ones.
 * An option is then a switch of its own, whose `value` is its id among the page's rows: a form's draft
 * holds true or false under it, and on any other page a tap sends `act { action, row, values }` with it.
 * Only for an app that draws cards (`watch.draws`): one from before them can't draw the row or send its form.
 * Where that isn't known, send a `toggle` for each option instead.
 */
export interface ScreenChoiceRow extends ScreenRowBase {
  kind: "choice";
  label: string;
  value: string | string[];
  options: {
    value: string;
    title: string;
    footer?: string;
    why?: string;
    recommended?: true;
    file?: ScreenArtifact;
  }[];
  open?: true;
  several?: true;
  action?: string;
  disabled?: boolean;
}

/** What a destructive button asks before it acts; the app draws the confirmation. */
export interface ScreenConfirm {
  title: string;
  message?: string;
  button: string;
}

/**
 * A button: an action of the plugin's, or a web page. `undo`: the app holds the tap for 5 seconds with
 * an Undo in its place, and sends it when they are over, the person leaves the page or the app goes
 * to the background; an app from before it sends at once. It then asks no `confirm`, which an app from
 * before `undo` still does. `symbol` stands before its title.
 */
export interface ScreenButtonRow extends ScreenRowBase {
  kind: "button";
  title: string;
  as?: ScreenButtonMeaning;
  symbol?: string;
  undo?: true;
  role?: "destructive";
  action?: string;
  url?: string;
  confirm?: ScreenConfirm;
  disabled?: boolean;
}

/** Text the person types into the page's local draft, under the row's id; only form pages. */
export interface ScreenFieldRow extends ScreenRowBase {
  kind: "field";
  label?: string;
  placeholder?: string;
  value?: string;
  input?: "text" | "secret" | "number" | "url" | "multiline";
}

/**
 * Chat Markdown drawn as a document on the page (v2): prose, ` ```vega-lite ` charts, ` ```csv `
 * tables, `::: {layout-ncol=2}` rows. A chart's `data.url` and an embed's `![[...]]` read host
 * files relative to `folder`, an absolute folder on the server's host; data travels as files
 * there, never inline in the page (whose budget is 64 KB). `rev` changes when those files
 * changed: the app reads them again and keeps each drawn block until its new one is ready.
 *
 * The document may be a live one (`protocol/live-documents.json`): YAML front matter whose
 * `controls` the app draws as a bar above it, and `datasource:` data paths this server's sources
 * answer. `loadsLiveData` says the document is the server's own page, so its sources read as it
 * opens; without it the app asks the person first ("Load live data"), as it does for a document
 * it cannot tell the author of.
 */
export interface ScreenMarkdownRow extends ScreenRowBase {
  kind: "markdown";
  markdown: string;
  folder?: string;
  rev?: string;
  loadsLiveData?: boolean;
}

/** What a session's row says of it: the first that fits. */
export type ScreenSessionMark = "needs_you" | "failed" | "working" | "unread";

/**
 * A session of this server's as the app's own lists draw one: its circle, `title`, how long ago it last
 * did something (`at`, epoch ms), its `mark` in the app's words, and why its last run failed
 * (`reason`, with the mark `failed` only). `id` is the session's. A tap opens its chat; Pin, Lock,
 * Archive, the panes and the drag are the app's, so the row carries no action. `place` is the place
 * (or workspace) it is in, which Archive and the lock go by.
 */
export interface ScreenSessionRow extends ScreenRowBase {
  kind: "session";
  title: string;
  at: number;
  mark?: ScreenSessionMark;
  reason?: string;
  place?: string;
}

/**
 * One count of a `counts` row. A tap opens it: its `rows` (at most `SCREEN_COUNT_MAX_ROWS`) come in
 * place under the counts, and end with **Show all** when it names the page that has them all
 * (`push`) and they are fewer than `value`. One with a `push` and no `rows` opens that page at once.
 */
export interface ScreenCount extends ScreenTally {
  id: string;
  rows?: ScreenItemRow[];
  push?: string;
}

/**
 * Counts of one thing by state, side by side: how many need the person, work, failed, are done. Each
 * is a button; a second tap closes it, and only one is open at a time, which the app remembers while
 * the page is open. One of zero is not shown. While none is open, the app shows the rows `closed`
 * names, by their ids, in that order. The rows are the page's own: their ids are unique in it and
 * count toward its section, and they carry no `detail`.
 */
export interface ScreenCountsRow extends ScreenRowBase {
  kind: "counts";
  counts: ScreenCount[];
  closed?: string[];
}

export type ScreenRow =
  | ScreenItemRow
  | ScreenCountsRow
  | ScreenSessionRow
  | ScreenValueRow
  | ScreenTextRow
  | ScreenToggleRow
  | ScreenChoiceRow
  | ScreenButtonRow
  | ScreenFieldRow
  | ScreenMarkdownRow;

export type ScreenRowKind = ScreenRow["kind"];

/**
 * A group of rows. `when` shows it only while the draft's `field` equals `is` (a form's Transport).
 *
 * `layout` makes it a collection of its items under a heading: `rows` on a card, or `tiles`, each
 * item drawn as the Pinned screen draws a pin (a file, folder, web page or stream by its `link`'s
 * preview; a chat as its session card), as many across as fit, and as rows where two do not.
 * Only a section with a `layout` has a header `menu`. `reorderable` lets the page's Edit
 * (`ScreenPage.edit`) move its items, within it and to any other reorderable section.
 *
 * `more` ends the section with `title` as a row of its own, whose tap shows more in place. With `after`
 * it stands after the first rows and shows the rest of those on the page, which needs no server. Past
 * the page's own rows it asks for `page`: another page of the view, holding a section with this
 * one's id, whose rows go on from here and whose own `more` names the page after it. So a list of any
 * length comes in parts, each within a page's budget and each kept current by a watch of its own. A row on
 * two parts, as when one moves up between them, shows once, on the first. Once all of a section with `after`
 * shows, its last row shows less again. A `reorderable` section names no `page`. The person's taps hold while
 * the page is open; a search finds the rows that came; the section's `footer` waits for the end.
 *
 * `card`: its rows are one card about one thing. An item that comes first is its head: who it is from,
 * its state, its whole title, its detail folded, its `artifacts`. Its buttons stand on the card, two
 * short ones side by side, long ones under each other; a footnote right after a button is that
 * button's. On a page with a `foot` a head alone, without a state, is the page's headline and stands on
 * the page itself.
 */
export interface ScreenSection {
  id: string;
  header?: string;
  /**
   * The app adds its own name for this server to the header (`<header> · <server>`): only the
   * app knows what the person calls the host.
   */
  namesHost?: boolean;
  footer?: string;
  rows: ScreenRow[];
  when?: { field: string; is: string };
  /**
   * A fold: the header toggles the rows. This is the state the section opens in; the app keeps the
   * person's own on the device, by server, view, scope and section, alike on every page of the view.
   */
  collapsed?: boolean;
  more?: { after?: number; title: string; page?: string };
  layout?: "rows" | "tiles";
  card?: true;
  /** The header's … menu (a secondary click on the header too); needs `layout` and `header`. */
  menu?: ScreenMenuEntry[];
  reorderable?: boolean;
}

/**
 * Pages of the view to choose between at the top of the page: a segmented control under the bar,
 * a pull-down menu past five. Choosing an option watches its `page` in
 * place, so `load` and `page` read the choice from `at.page`. Every option's page carries the
 * switcher, `selected` naming itself.
 */
export interface ScreenSwitcher {
  id: string;
  options: { id: string; title: string; page: string }[];
  selected: string;
}

/**
 * A new order of the page's reorderable sections, as Edit's Done sends it to `ScreenPage.edit`'s
 * action: each section moved in by its id and its items in order. The server sends on only ids its
 * page holds; items it does not list stay where they are.
 */
export interface ScreenOrder {
  section: string;
  items: string[];
}

/** A navigation bar button: an action, or another page pushed or presented as a sheet. */
export interface ScreenBarItem {
  id: string;
  title: string;
  symbol?: string;
  as?: ScreenButtonMeaning;
  action?: string;
  push?: string;
  present?: string;
  disabled?: boolean;
}

/** The page's own state in place of its rows: loading, empty, or failed with Retry (`refresh`). */
export interface ScreenPageState {
  kind: "loading" | "empty" | "failed";
  title?: string;
  message?: string;
}

/**
 * The page in one line, for places that list it without opening it: the chat's pill, a tile's
 * caption. `since` and `progress` read as an item's do. A chat view's `tallies` stand as numbers in
 * their tones on its pill, and on the chat's row in lists when the view asks for it (`inLists`).
 */
export interface ScreenSummary {
  title: string;
  subtitle?: string;
  symbol?: string;
  status?: ScreenStatus;
  since?: number;
  progress?: number;
  tallies?: ScreenTally[];
}

/**
 * One page. A page with `submit` is a form: the app keeps a local draft of its toggles, choices
 * and fields, so typing never round-trips, and sends it with `submit.action`. Submit stays off
 * until every field `requires` names is filled, and one of the rows `requiresAny` names holds an
 * answer: a field words, a toggle on, a choice a pick. Both count among the sections the draft
 * shows. An app from before `requiresAny` ignores it, so the action checks its values too.
 */
export interface ScreenPage {
  title: string;
  /**
   * One plain sentence the app draws under the bar, above the first section: what the page is,
   * in the author's words. Not Markdown; the app wraps it as a secondary caption. Absent draws
   * none.
   */
  note?: string;
  /**
   * How many things the `note` speaks of. Such a note is the heading of the page's first `card`, with
   * the number at its end; an app from before it draws the note alone, as any other.
   */
  noteCount?: number;
  summary?: ScreenSummary;
  state?: ScreenPageState;
  /**
   * A search field in the bar. The app filters the page's item rows on the device by their
   * title, subtitle and status, hides sections left without rows, and keeps the query while the
   * page updates.
   */
  search?: { prompt: string };
  switcher?: ScreenSwitcher;
  /**
   * Edit in the bar: the reorderable sections' items move by dragging, and Done runs `action` once
   * with the new order (`ScreenOrder`). Needs a `reorderable` section.
   */
  edit?: { action: string };
  bar?: ScreenBarItem[];
  sections: ScreenSection[];
  submit?: {
    title: string;
    action: string;
    requires?: string[];
    requiresAny?: string[];
    symbol?: string;
  };
  /**
   * Buttons that stay in reach, by their rows' ids: they float over the end of the page, which is about
   * one thing, and are not drawn in their own place. On a form the page's `submit` floats there
   * too, as the main one. At most `SCREEN_FOOT_MAX` together. At the accessibility text sizes they
   * stand in the page, where they would hide what is read. What asks for consent never stands here:
   * its buttons come after its whole text.
   */
  foot?: string[];
  /**
   * The page as plain text, when its author wrote one. Without it the server builds the text on
   * demand from the title, the note, the sections' headers and footers, and the rows' `fallback`
   * (`screenPageText`); it is never sent, so no row's text travels twice.
   */
  fallback?: string;
}

/** What an action asks the app to do next; only the person's own tap leads here. */
export type ScreenNav =
  { kind: "pop" } | { kind: "push"; page: string } | { kind: "present"; page: string };

/** A draft value or a toggle's new state, by row id. */
export interface ScreenValue {
  field: string;
  value: string | boolean;
}

/**
 * A view as `/server/info` lists it: in `sidebar` (the sidebar and Settings), or in `serverMenu`,
 * `chat` and `places`, which an app from before placements does not read.
 */
export interface ScreenSidebarEntry {
  id: string;
  title: string;
  /** An SF Symbol from the surface icon allow-list. */
  icon: string;
  order: number;
  /**
   * `server`: a sidebar entry. `workspace`: the same screen scoped to one host workspace, which
   * the app opens from Workspace Settings by the entry's `feature`. `session`: a chat view, for
   * one chat (`session:<id>`) only.
   */
  scopes: ("server" | "workspace" | "session")[];
  /** The server switch the entry belongs to; the app finds a workspace's page by it. */
  feature?: ServerFeature;
  /**
   * Lists the entry in Settings instead of the sidebar: a row in Server Settings (scope `server`)
   * and in Workspace Settings (scope `workspace`). `topic` also lists the window's server's page
   * on that App Settings page (`voice`: Voice & Dictation).
   */
  settings?: { topic?: "voice" };
  /**
   * The placement that lists it. Absent (a server from before placements) reads as `settings` when
   * `settings` is set, else `sidebar`.
   */
  at?: "sidebar" | "settings" | "serverMenu" | "chat" | "place";
  /**
   * A `place` view's: the app place whose screen it is (`pinned`). The app opens the view from that
   * place's own sidebar row, keyboard command and links, and lists it nowhere else.
   */
  place?: "pinned";
  /**
   * A chat view's: what its pill opens it in, a drawer above the composer or a pane beside the
   * chat, and the pane's first width. The server writes both, defaults included.
   */
  opens?: "drawer" | "pane";
  size?: "narrow" | "regular" | "wide";
  /** A chat view's: its drawer's menu offers Pin. Sent only when set; absent is off. */
  pinnable?: true;
  /**
   * A chat view's: its summary's `tallies` stand on the chat's row in the app's session lists. The app
   * watches the chat's index for each row on screen, and lets go as the row leaves it. Absent is off.
   */
  inLists?: true;
  /**
   * A chat view's: it belongs to every chat of this server and stands in the chat's … menu, by `title` and
   * `icon`. Absent: the chat's index says which chats have it, by its pill. A view may have both. Only a Pi Roam sends it; an Oppi server's views stay with their pills.
   */
  inMenu?: true;
  /**
   * A sidebar view's: something can stand beside its row, a number or a few words. The app watches entry
   * `oppi.sidebar` (scope `server`, page `list`) while its sidebar shows: a `ScreenPage` whose items, by the views' ids,
   * have it as `tallies` or `status`. Only a Pi Roam sends it.
   */
  live?: true;
  /**
   * A chat view's: behind the lock of its chat its page goes whole, titles too. Absent: the titles of what it lists
   * stay, as a list of subagents by their names does.
   */
  lockedWhole?: true;
}

// ---------------------------------------------------------------------------------------------
// Places (`capabilities.places`)
// ---------------------------------------------------------------------------------------------
//
// A host whose sessions live in a tree of places answers more entries, scope `server`. `oppi.place.page`,
// page a place's id, is a `ScreenPage`: what the place holds, as rows. It is `ended` `gone` once there is no
// such place. The others have a value of their own. All are read-only, but for pages a place's rows `push`: those are
// of its entry too, and may offer an `act`.
// Ids are opaque: the app hands them back and never reads them. A place's id is also its
// workspace's in `GET /workspaces`, so a session created there starts in that place.

/** Entry `oppi.places`, page `tree`. @public */
export interface PlaceTree {
  /** Every place in display order; `parent` nests them. */
  places: PlaceNode[];
}

/** @public */
export interface PlaceNode {
  id: string;
  /** Absent: at the top. The app puts a place whose parent is not in the tree there too. */
  parent?: string;
  title: string;
  /** An SF Symbol; the app has its own for a place without one. */
  symbol?: string;
  /**
   * The icon somebody chose for it (`capabilities.placeIcons`), drawn instead of `symbol`, and only for a
   * watch whose `draws` has `icon`. Such a watch never gets both for a place, and a `symbol` there is the
   * host's own, which nobody changes. Any other watch gets a chosen symbol's name as `symbol`.
   */
  icon?: PlaceIcon;
  /** How many things here wait on the person; those in the places inside are not counted. */
  waiting?: number;
  /**
   * The host closes it to people and agents who only have a role in a place above. Set on the place
   * itself: `false` for one inside it that is not closed too. Absent when the host does not say, as of an
   * archived place: an app keeps what it was told last. It is about who may see the place, not a lock on a device.
   */
  private?: boolean;
  archived?: true;
}

/** An icon a person can choose for a place. A Genmoji is kept as a picture, and a symbol stands still. @public */
export type PlaceIcon = Extract<IconChoice, { kind: "emoji" | "symbol" | "image" }>;

/** Entry `oppi.place`, for an app from before `oppi.place.page`: page the place's id. `ended` `gone` once there is no such place. @public */
export interface PlacePage {
  title: string;
  /** The titles of the places it is in, outermost first; empty at the top. */
  path: string[];
  items: PlaceItem[];
  sessions: PlaceSession[];
  /** It has older sessions than the ones listed; the app says they are on the computer. */
  olderSessions?: true;
  /** The places right inside it, by id, in display order; the tree names them. */
  places: string[];
}

/**
 * One of a place's own sessions with its one mark, as `GET /sessions/recent` and the app event
 * stream's session events have it too on a host with `capabilities.places`.
 * @public
 */
export interface PlaceSession extends SessionSummary {
  /**
   * The first that fits: something from it waits on the person, its last run failed, a run is under
   * way, it answered since the person last read it. `null`: none of them. Absent: the host does not
   * say, and the app goes by the session's status and what this device has shown.
   */
  mark?: ScreenSessionMark | null;
  /** Why its last run failed, for the person; shown with the mark `failed` only. */
  reason?: string;
}

/** @public */
export interface PlaceItem {
  id: string;
  title: string;
  symbol: string;
  /** What it is, in the word the person reads: Document, Board. */
  type: string;
}

/** A way to show an item that the app has, best first (`watch.draws`). @public */
export type PlaceItemStep = "file" | "page" | "dressed";

/** What an app draws of the tree and of a place's page besides what every app does (`watch.draws`). @public */
export type PlaceDraws = "icon";

/**
 * What an app draws of any other page besides what every app does (`watch.draws`): a `card` with its state,
 * asker, buttons by meaning and files, `undo`, an `open` choice and a `foot`.
 */
export type PageDraws = "cards";

/**
 * What an app draws of a chat's index (`watch.draws`): `pills`, on the chat's own screen. A list of chats watches the
 * index for its `tallies` alone and says nothing; a host then need not look for what only a pill shows.
 */
export type IndexDraws = "pills";

/**
 * Entry `oppi.item`, page the item's id: the best step of `watch.draws` the host can offer.
 * An item may change step while it is watched; the app follows. A `show` the app does not know
 * reads as `elsewhere`.
 * @public
 */
export type PlaceItemPage = PlaceItemShown & {
  /** `false`: `POST /pins` takes no pin of this one, so the app offers none. Absent: as for any item. */
  pinnable?: false;
};

/** An item at one step. */
type PlaceItemShown =
  /**
   * The app's own reader, by the file's name, over `GET /items/<id>/content?rev=`. The app reads
   * it again when `rev` changes. `bytes` is its size. `path`: where the document is on the host's
   * computer; the app reads its relative links and pictures beside it, as it does any full path.
   */
  | { title: string; show: "file"; name: string; rev: string; bytes: number; path?: string }
  | { title: string; show: "page"; page: ScreenPage }
  /**
   * The thing's own page on the host, drawn as a part of the app: the app says its title, menu and main
   * button. `path` is `/at/w/<place>/t/<thing>?app=<app>`, opened with a signature (`WebPageOpenRequest`).
   * An app draws it from iOS 26.2 on, whose WebKit has what the page needs.
   */
  | { title: string; show: "dressed"; path: string }
  /** Nothing the app can draw: `message` says where it opens. */
  | { title: string; show: "elsewhere"; message: string };

// ---------------------------------------------------------------------------------------------
// WS /screens/stream
// ---------------------------------------------------------------------------------------------

export type ScreensClientMessage =
  | {
      type: "watch";
      /** The app's id for this watch on this socket. */
      watch: string;
      entry: string;
      /**
       * `server`, `workspace:<id>` for an entry whose scopes include `workspace`, or `session:<id>`
       * for a chat view and for the chat's index (`chatIndex` in `protocol/screens.json`).
       */
      scope: string;
      page: string;
      /** The vocabulary version the app draws (`capabilities.screens.v`). */
      v: number;
      /**
       * On an item's watch: what the app can show it as, best first. On a watch of `oppi.places` or
       * `oppi.place.page`, only at a host with `capabilities.placeIcons`: `icon` from an app that draws the
       * icons people choose, which the host then sends on the places (`PlaceNode.icon`) and on the page's
       * rows that open one (`ScreenItemRow.icon` beside its `symbol`). On any other page: `cards` from an
       * app that draws them, to which a host need not send what only stands in for them.
       */
      draws?: PlaceItemStep[] | PlaceDraws[] | PageDraws[] | IndexDraws[];
    }
  | { type: "unwatch"; watch: string }
  | {
      type: "act";
      watch: string;
      /** The app's id for this call; its `result` carries it. */
      call: string;
      action: string;
      row?: string;
      /** The section whose header menu asked. */
      section?: string;
      values?: ScreenValue[];
      /** Edit's new order, for the page's `edit` action only. */
      order?: ScreenOrder[];
      /**
       * This device's permissions, on every action: the app cannot tell which one gives an AI
       * service a person's words. A host whose own does (a Pi Roam's Inbox) checks them; this
       * server reads them on none.
       */
      sharing?: AiSharing;
    };

/** `off`: the entry's feature switch is off on this server (`server-features.ts`). */
export type ScreenEndReason = "gone" | "off" | "unsupported";

export type ScreensServerMessage =
  | {
      type: "value";
      watch: string;
      /** A `ScreenPage`, except on the entries of `capabilities.places`. */
      value: ScreenPage | PlaceTree | PlacePage | PlaceItemPage;
    }
  | { type: "ops"; watch: string; ops: ConversationDocOp[] }
  /** The page's new value broke the vocabulary or its budget; the app keeps the last one. */
  | { type: "failed"; watch: string; message: string }
  /**
   * `message`, when the server has more to say than `reason`: the session a scope names does not
   * exist or is a Classic one, or the plugin's extension is off.
   */
  | { type: "ended"; watch: string; reason: ScreenEndReason; message?: string }
  | {
      type: "result";
      call: string;
      ok: boolean;
      message?: string;
      nav?: ScreenNav;
      /** `ai_sharing_required`: nothing was done. The app asks about `sharingRequired` and sends the action again. */
      code?: string;
      sharingRequired?: AiSharingRecipient;
    };
