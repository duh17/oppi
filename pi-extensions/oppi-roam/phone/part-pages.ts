// Pages the plugin's other parts give the phone: a list with buttons in Oppi's page vocabulary (`server/src/types/screens.ts`,
// `protocol/screens.json`), listed in the app's sidebar or in a chat. App builds from before `capabilities.places` draw sidebar ones too.

import type { Ctx, RegistryTable } from "@earendil-works/pi-roam/v1";
import type { JsonRecord } from "../core/oppi.js";
import { oppiMobile } from "../plugin.ts";
import type { Page } from "./follow.ts";

/** What an app says it draws (`draws` of a page's watch, `PageDraws` in Oppi's `types/screens.ts`): cards, with what goes with them. */
export const DRAWS_CARDS = "cards";

/** The chat index entry the app watches in `session:<id>` to list live chat views. */
export const CHAT_INDEX_ID = "oppi.chat";

/** A tap on a page: the `action` its row or button names. The phone's word: a part checks every value itself. */
export type Act = {
  readonly page: string;
  readonly action: string;
  /** The row, while the page still has it. */
  readonly row?: string;
  /** The row as the phone named it, also one its page lost meanwhile: for a part that can say what became of it. */
  readonly tapped?: string;
  readonly values: JsonRecord;
  /** The session id when the page is scoped to `session:<id>`. */
  readonly session?: string;
  /** What the app says its person allowed, unread: for a part whose taps give a model somebody's words or picks. */
  readonly sharing?: unknown;
};
/** What the app does next: says `message`, goes to `nav` (`{ kind: "pop" }`, `{ kind: "push", page }`). */
export type Acted = { readonly message?: string; readonly nav?: JsonRecord };

export type PhoneEntry = {
  /** `oppi.<part>`. */
  readonly id: string;
  readonly title: string;
  /** Of the names in Oppi's `extension-surface-icons.ts`. */
  readonly icon: string;
  readonly order: number;
  /** Where `/server/info` lists it: sidebar (default), the app's page of this server's settings, or chat (`session:<id>` scope). */
  readonly at?: "sidebar" | "settings" | "chat";
  /** Chat view options (`/server/info` `chat`). */
  readonly opens?: "drawer" | "pane";
  readonly size?: "narrow" | "regular" | "wide";
  readonly pinnable?: true;
  readonly inLists?: true;
  /** Whether the sidebar of the signed-in phone lists it now; always, without it. */
  readonly inSidebar?: (ctx: Ctx) => boolean;
  /** Page `name` (`list` is the first), read as the signed-in person; `session` is set for `at: "chat"`; `draws`: what the app says it draws. */
  readonly page: (name: string, session?: string, draws?: readonly unknown[]) => Page | undefined;
  /** Runs a tap as the signed-in person; what it throws is shown in its words. A pull to refresh never gets here: a page is live. */
  readonly act?: (act: Act, ctx: Ctx) => Promise<Acted | undefined>;
};

/** The parts' entries. Each part adds its own from its own object, so one that fails takes only its page away. */
export const PhoneEntries = oppiMobile.registry<PhoneEntry, readonly PhoneEntry[]>("phone-entries", { version: 1 });
export const composeEntries = (table: RegistryTable<PhoneEntry>) => table.map(({ value }) => value);

/** The entries as `/server/info` lists them for `ctx`'s phone. */
export const listed = (entries: readonly PhoneEntry[], ctx: Ctx) => {
  // The app reads a settings row from the same list, and one from before `at` knows it by `settings`.
  const sidebar = entries
    .filter((entry) => entry.at !== "chat" && (entry.inSidebar?.(ctx) ?? true))
    .map(({ id, title, icon, order, at = "sidebar" }) => ({ id, title, icon, order, scopes: ["server"], at, ...(at === "settings" ? { settings: {} } : {}) }));
  const chat = entries
    .filter((entry) => entry.at === "chat")
    .sort((a, b) => a.order - b.order || a.id.localeCompare(b.id))
    .map(({ id, title, icon, order, opens = "drawer", size = "regular", pinnable, inLists }) => ({
      id,
      title,
      icon,
      order,
      scopes: ["session"],
      at: "chat",
      opens,
      size,
      ...(pinnable ? { pinnable: true as const } : {}),
      ...(inLists ? { inLists: true as const } : {}),
    }));
  const ids = [...(chat.length ? [CHAT_INDEX_ID] : []), ...entries.map(({ id }) => id)];
  return {
    capability: ids.length ? { screens: { v: 1, entries: ids } } : {},
    sidebar,
    chat,
  };
};
