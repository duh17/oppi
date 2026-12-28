// What other plugins may use of this one, on Pi Roam's server: the chats of the person they act for, views of their own in
// the app (`View`), and the views MCP servers have for their tools (`McpView`), which are something else (docs/plugins.md, "What you
// can rely on"). Another plugin declares them again by name, the objects to the letter. Data only.

import { arr, bool, type Ctx, EpochMs, int, map, method, nul, obj, oneOf, opt, PersonId, Server, SessionId, type Static, str, union, unknown } from "@earendil-works/pi-roam/v1";
import { oppiMobile } from "./plugin.ts";

/** Made here and only passed back: a message of one chat, or where a part of one ended. */
const Mark = str({ min: 1, max: 300 });

export const Search = obj({
  /** Whole words, all of them in one message or in the chat's name; a phrase in quotes; one thing `OR` another. Twelve words at most. */
  words: str({ min: 1, max: 200 }),
  /** The sessions to look in, by the `id` a list gave: these and no others, open or archived. One the person may not read is left out. */
  chats: arr(str({ min: 1, max: 100 }), { max: 10_000 }),
  /** Default 20. */
  limit: opt(int({ min: 1, max: 100 })),
});
export type Search = Static<typeof Search>;
export const List = obj({
  /** A place by its id or its name: only the chats right in it. */
  place: opt(str({ min: 1, max: 200 })),
  /** By when a chat was last active, or archived, as the list is sorted: no earlier than `since`, and before `before`. */
  since: opt(EpochMs),
  before: opt(EpochMs),
  /** The archived chats instead of the open ones. */
  archived: opt(bool()),
  /** Default 20. */
  limit: opt(int({ min: 1, max: 1_000 })),
});
export type List = Static<typeof List>;
export const Read = obj({
  chat: str({ min: 1, max: 100 }),
  /** The messages before and after one, by the `message` of a search or of a part. */
  around: opt(Mark),
  /** `earlier` or `later` of a part of this chat. Without either, the last messages. */
  cursor: opt(Mark),
  /** How many messages. Default 20. */
  last: opt(int({ min: 1, max: 100 })),
  /** With tool calls and what they gave, each cut. */
  tools: opt(bool()),
});
export type Read = Static<typeof Read>;

const CHAT = {
  /** The session's id; for a subagent's chat `<session>.<conversation>`. */
  id: str(),
  name: str(),
  /** The project it is right in, or Global; for an archived one the place a restore brings it back to. */
  place: str(),
  placeName: str(),
  archived: bool(),
  /**
   * Whether Private is set on the chat itself. What is set on the places above it, Pi Roam says. `unknown`: something else on
   * it closes it to agents, as an Agent to agent of its own, or this can't be read.
   */
  private: oneOf("yes", "no", "unknown"),
};
export const Chat = obj(CHAT);
export type Chat = Static<typeof Chat>;
/** `message` and `text`: the newest message that has the words, and `at` its time. One found by its name alone has neither, and `at` is when it was last active, or archived. */
export const Found = obj({ ...CHAT, at: EpochMs, message: opt(Mark), text: opt(str()) });
export type Found = Static<typeof Found>;
/** `said`: whether what was said was searched. Not while Pi Roam's index can't be read, or when it took too long: then only names were. */
export const Result = obj({ found: arr(Found), said: bool() });
export type Result = Static<typeof Result>;
export const Listed = obj({ ...CHAT, at: EpochMs, state: oneOf("idle", "working", "needs-you", "failed", "archived") });
export type Listed = Static<typeof Listed>;
export const Message = obj({ message: Mark, by: str(), at: EpochMs, text: str() });
export type Message = Static<typeof Message>;
/** `by`: who said it, in words. `earlier` and `later`: there is more on that side. The text is as it was stored, whatever a tool gave included. */
export const Part = obj({ chat: Chat, messages: arr(Message), earlier: opt(Mark), later: opt(Mark) });
export type Part = Static<typeof Part>;

/**
 * For people only: whoever holds it reads as themselves, and gets what they may read at that moment, asked of Pi Roam before
 * the read and again after it. A chat that isn't there and one that may not be read are refused alike. It wakes no session.
 * Archived chats come only to an owner of the Pi; anybody else gets the open ones, and no word of others. A search goes by
 * the chats it was given and nothing else, in what it finds, how many and in which order. Bounded: one call of a person's at
 * a time, half a minute at most, and none holds up Pi Roam or the phone; it ends when its caller is gone.
 */
export const Chats = oppiMobile.remote("chats", {
  version: 1,
  params: {},
  hostAddress: () => Server(),
  admission: obj({ person: PersonId }),
  methods: { search: method(Search, Result), list: method(List, arr(Listed)), read: method(Read, Part) },
});

/** Where in the app a view can be opened. */
export type ViewPlace = "chat.menu" | "chat.pill" | "sidebar" | "project" | "settings";
/** What a view is about where it was opened: a chat, a project, or neither. */
export type ViewScope = {
  /** The session whose chat is open in the app. */
  readonly session?: string;
  /** The subagent whose chat it is; left out for the session's own. */
  readonly conversation?: string;
  /** The project whose page it was opened from. */
  readonly project?: string;
};
export type ViewAt = ViewScope & {
  /** `list`, the view's first page, or one that a page before it named. */
  readonly page: string;
  /** What the app says it draws besides what every app does, such as `cards`. */
  readonly draws: readonly string[];
  /**
   * A link to a file of a chat may name a file anywhere on the computer by its full path, for a person who has Use there;
   * where macOS guards a folder, a message of the chat still has to name it. Left out by an oppi-roam from before that:
   * there a message has to name each.
   */
  readonly anyFile?: true;
};
/** What a pill or a row in the sidebar says beside its title: a number, a few words, or both. */
export type ViewLive = {
  /** 0 isn't shown. */
  readonly count?: number;
  /** One line, at most 40 characters: what is counted, or how it stands. */
  readonly text?: string;
  readonly tone?: "secondary" | "accent" | "success" | "warning" | "danger";
};
/** Pages of a plugin's own in the app, opened from one place or several. */
export type View = {
  /** The plugin's name, as its `plugin.json` has it, or a name that begins with it and a dot. `oppi` and `oppi.…` are taken. */
  readonly id: string;
  /** A word or two on one line, at most 40 characters. */
  readonly title: string;
  /** An SF Symbol, of the names in Oppi's `extension-surface-icons.ts`. */
  readonly icon: string;
  /** A place this Pi doesn't know is left out; a view needs one that it does. */
  readonly places: readonly ViewPlace[];
  /** Its place among the views of all plugins, the smallest first; 100 without it, and then by `id`. */
  readonly order?: number;
  /** How wide it opens beside a chat, where there is room; `regular` without it. */
  readonly size?: "narrow" | "regular" | "wide";
  /**
   * Tells page `at.page` now and whenever it is another, until `ctx` ends: then the person has left it, may not read the
   * chat or project any more, or the view was contributed anew. Runs only while the page is open, as its person; `ctx`
   * holds and calls as them. Returned without telling anything: there is no such page, or not for them. A page that never
   * changes may return after one. What it throws is no page; it is run again later. A page holds what docs/plugins.md names for
   * version 1; the rest is left out and told once.
   */
  readonly page: (at: ViewAt, tell: (page: object) => void, ctx: Ctx) => Promise<void>;
  /**
   * Tells what stands beside the title now and whenever it is another; null for nothing. In `chat.pill` the pill is there
   * only while there is something, in `sidebar` the row always is. Runs only while a phone shows that chat or the sidebar,
   * as its person, like `page`. What it told last stays when it returns, and when it throws, after which it is run again.
   * The other places don't ask for it. Without it a pill is in every chat, with its title.
   */
  readonly live?: (at: ViewScope, tell: (live: ViewLive | null) => void, ctx: Ctx) => Promise<void>;
  /**
   * Whether the person `ctx` acts as has the view at all; everybody does without it. Asked when their app reads what there
   * is, and before a page or `live` runs. Until it answers the view isn't there. Asked again each half minute while
   * one of them runs, which a no ends; an error, or none within ten seconds, is a no for five.
   */
  readonly isFor?: (ctx: Ctx) => Promise<boolean>;
};
/** Contribute one `View`, or an array of at most eight. A wrong one is left out and reported. Read by this plugin alone. */
export const Views = oppiMobile.registry<View | readonly View[], unknown>("views", { version: 1 });

/** `name` is only what the settings call it; `host` is of its address, with a port where it has one. */
const McpServer = obj({ id: str(), name: str(), host: str() });
/** A call whose tool has a view. `call`: its id in the transcript; `name`: the tool as agents call it; `tool`: as its server does. */
export const McpView = obj({ id: str(), call: str(), name: str(), server: McpServer, tool: str(), resourceUri: str() });
export type McpView = Static<typeof McpView>;
/**
 * What a view starts from: the tool as its server lists it, and the call as it was. `viewState`: what it had kept for this
 * person. `mayAsk`: whether `ask` does anything for them but read the page: only for who may write in the chat.
 */
export const McpViewOpened = obj({ server: McpServer, tool: map(unknown()), arguments: map(unknown()), result: map(unknown()), viewState: union([map(unknown()), nul()]), mayAsk: bool() });

/**
 * The views in one chat, for a person who may read it, for as long as they may. `views`: the newest 200, the newest first,
 * live. `ask` takes one JSON-RPC request of a view and answers its response: what the app gets, and within the same bounds
 * (docs/reference.md, "Views of MCP servers"). Whoever shows a view asks its person first, and shows its page in a sandbox of its own.
 */
export const McpViews = oppiMobile.remote("mcp-views", {
  version: 1,
  params: { session: SessionId },
  hostAddress: () => Server(),
  admission: obj({}),
  state: { views: arr(McpView) },
  methods: {
    open: method(obj({ id: str({ min: 1, max: 100 }) }), union([McpViewOpened, nul()])),
    ask: method(obj({ id: str({ min: 1, max: 100 }), request: unknown() }), union([map(unknown()), nul()])),
  },
});
