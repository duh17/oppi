// The Dictation Dictionary screen's pages, drawn from the server's two kinds of list: All
// Workspaces, and one host workspace's own. Pure: the facet (`server.ts`) reads the lists and
// writes these into each page's document; tests read them directly.
import { createHash } from "node:crypto";
import type {
  ScreenPage,
  ScreenRow,
  ScreenSection,
  ScreenSidebarEntry,
} from "../../src/types/screens.js";

export const DICTIONARY_SCREEN_ID = "oppi.dictionary";

/**
 * Listed in Settings, not the sidebar: Server Settings has the All Workspaces list, Workspace
 * Settings adds that workspace's own, and App Settings › Voice & Dictation opens the window's
 * server's.
 */
export const DICTIONARY_ENTRY: ScreenSidebarEntry = {
  id: DICTIONARY_SCREEN_ID,
  title: "Dictation Dictionary",
  icon: "text.book.closed",
  order: 90,
  scopes: ["server", "workspace"],
  settings: { topic: "voice" },
};

/** The limits a take's selection keeps (`dictation-types.ts`); the store enforces the first two. */
const MAX_PHRASES = 100;
const MAX_PHRASE_BYTES = 256;
const MAX_TOTAL_BYTES = 8192;
/** xAI drops longer hints when the server sends them (`VoiceInputManager.contextualStringsForTake`). */
const XAI_MAX_CHARACTERS = 50;

export type ListId = "global" | "workspace";
export interface DictionaryList {
  readonly revision: number;
  readonly phrases: readonly string[];
}

/** What a page is drawn from: the lists the page's scope has, or why they could not be read. */
export interface DictionaryRead {
  readonly global?: DictionaryList;
  /** Only in a workspace's scope. */
  readonly workspace?: DictionaryList;
  readonly provider?: string | null;
  readonly error?: string;
}

export const LIST_TITLES: Record<ListId, string> = {
  global: "All Workspaces",
  workspace: "This Workspace",
};

/**
 * A phrase's page, which is also its row's id: `g/<key>` or `w/<key>`, the key 8 hex characters
 * of the phrase's hash. Short, because a workspace's page holds up to 200 of them within the 64 KB
 * page budget; two of a list's 100 phrases sharing a key is about a one-in-a-million chance.
 */
export function phrasePath(list: ListId, phrase: string): string {
  return `${list === "global" ? "g" : "w"}/${phraseKey(phrase)}`;
}

function phraseKey(phrase: string): string {
  return createHash("sha256").update(phrase).digest("hex").slice(0, 8);
}

/** The list a phrase's page is in, when `page` is one. */
export function phraseList(page: string): ListId | undefined {
  if (!/^[gw]\/[0-9a-f]{8}$/.test(page)) return undefined;
  return page.startsWith("g/") ? "global" : "workspace";
}

/** The phrase that page `path` of list `list` is for, while `phrases` has it. */
export function phraseFor(
  phrases: DictionaryList | undefined,
  list: ListId,
  path: string,
): string | undefined {
  return phrases?.phrases.find((phrase) => phrasePath(list, phrase) === path);
}

/** Why a phrase is left out of a take; `budget` when the take's own limits leave it out. */
interface Exclusion {
  readonly text: string;
  readonly budget: boolean;
}

/**
 * Why each phrase is left out of a take, by `<list>\0<phrase>`: the workspace's list first, then
 * the All Workspaces one, as dictation selects them (`DictationDictionarySelection`).
 */
function exclusions(read: DictionaryRead): Map<string, Exclusion> {
  const reasons = new Map<string, Exclusion>();
  const seen = new Set<string>();
  let count = 0;
  let total = 0;
  for (const list of ["workspace", "global"] as const) {
    for (const phrase of read[list]?.phrases ?? []) {
      const bytes = Buffer.byteLength(phrase, "utf8");
      let reason: string | undefined;
      if (seen.has(phrase)) reason = "Excluded: already selected in This Workspace";
      else if (bytes > MAX_PHRASE_BYTES) reason = "Excluded: over 256 UTF-8 bytes";
      else if (count >= MAX_PHRASES) reason = "Excluded: over 100 selected phrases";
      else if (total + bytes > MAX_TOTAL_BYTES) reason = "Excluded: over 8192 total UTF-8 bytes";
      seen.add(phrase);
      if (reason) {
        reasons.set(`${list}\0${phrase}`, { text: reason, budget: true });
        continue;
      }
      count += 1;
      total += bytes;
      if (read.provider === "xai" && [...phrase].length > XAI_MAX_CHARACTERS)
        reasons.set(`${list}\0${phrase}`, {
          text: "Excluded from xAI Server dictation (over 50 characters)",
          budget: false,
        });
    }
  }
  return reasons;
}

function pending(title: string, read: DictionaryRead): ScreenPage {
  if (read.error)
    return {
      title,
      state: { kind: "failed", title: "Couldn't Load the Dictionary", message: read.error },
      sections: [],
    };
  return { title, state: { kind: "loading" }, sections: [] };
}

/** The lists a scope shows: All Workspaces, and a workspace's own in its scope. */
const listsOf = (read: DictionaryRead): ListId[] =>
  read.workspace ? ["global", "workspace"] : ["global"];

/** `checkScreenPage`'s budget (`SCREEN_PAGE_MAX_BYTES`), which the stream refuses a page over. */
const PAGE_MAX_BYTES = 64 * 1024;

/**
 * Both lists, each phrase opening its edit page; Add Phrase in the bar; search on the device. Two
 * full lists of long phrases would pass the page budget with every caption: the captions of
 * phrases the take's limits leave out go first, then, if still over, the rest.
 */
export function listPage(read: DictionaryRead): ScreenPage {
  const excluded = exclusions(read);
  const full = drawList(read, excluded, () => true);
  if (Buffer.byteLength(JSON.stringify(full)) <= PAGE_MAX_BYTES) return full;
  const unmarked = drawList(read, excluded, (reason) => !reason.budget);
  if (Buffer.byteLength(JSON.stringify(unmarked)) <= PAGE_MAX_BYTES) return unmarked;
  return drawList(read, excluded, () => false);
}

function drawList(
  read: DictionaryRead,
  excluded: Map<string, Exclusion>,
  marks: (reason: Exclusion) => boolean,
): ScreenPage {
  const title = "Dictation Dictionary";
  if (!read.global) return pending(title, read);
  const scoped = read.workspace !== undefined;
  let unmarked = false;
  const footers: Record<ListId, string> = {
    global: scoped
      ? "Every workspace on this server uses this list. Editing it here changes it for all of them."
      : "The list every workspace on this server uses, on every device.",
    workspace: "Added to All Workspaces when you dictate in this workspace.",
  };
  const sections: ScreenSection[] = listsOf(read).map((list) => {
    const phrases = read[list]?.phrases ?? [];
    const rows: ScreenRow[] = phrases.map((phrase) => {
      const reason = excluded.get(`${list}\0${phrase}`);
      const marked = reason !== undefined && marks(reason);
      if (reason && !marked) unmarked = true;
      return {
        kind: "item",
        id: phrasePath(list, phrase),
        title: phrase,
        ...(marked
          ? { status: { text: reason.text, symbol: "exclamationmark.triangle", tone: "warning" } }
          : {}),
        push: phrasePath(list, phrase),
      };
    });
    return {
      id: list,
      header: LIST_TITLES[list],
      ...(list === "global" ? { namesHost: true } : {}),
      footer: footers[list],
      rows: rows.length
        ? rows
        : [{ kind: "text", id: `${list}.empty`, text: "No phrases yet.", tone: "secondary" }],
    };
  });
  const note = [
    "Saved phrases are hints, not guaranteed transcriptions. A phrase marked Excluded is not selected for the next take.",
    ...(unmarked ? ["This list is too long to mark every excluded phrase."] : []),
    ...(read.provider
      ? [
          "Whether this device sends selected phrases to Server dictation is set in App Settings › Voice & Dictation.",
        ]
      : []),
  ].join(" ");
  sections.push({
    id: "note",
    rows: [{ kind: "text", id: "note", text: note, style: "footnote" }],
  });
  if (scoped)
    sections.push({
      id: "forget",
      rows: [
        {
          kind: "button",
          id: "forget",
          title: "Delete Workspace Phrases",
          role: "destructive",
          action: "forget",
          disabled: (read.workspace?.phrases.length ?? 0) === 0,
          confirm: {
            title: "Delete this workspace's phrases?",
            message: "Phrases for All Workspaces stay.",
            button: "Delete",
          },
        },
      ],
    });
  return {
    title,
    search: { prompt: "Search Phrases" },
    bar: [{ id: "add", title: "Add Phrase", symbol: "plus", present: "add" }],
    sections,
  };
}

/** The list a phrase goes to, as a choice; only in a workspace's scope, which has two. */
function listChoice(value: ListId): ScreenSection {
  return {
    id: "list",
    rows: [
      {
        kind: "choice",
        id: "list",
        label: "List",
        value,
        options: [
          {
            value: "global",
            title: LIST_TITLES.global,
            footer: "Every workspace on this server uses it.",
          },
          {
            value: "workspace",
            title: LIST_TITLES.workspace,
            footer: "Only dictation in this workspace uses it.",
          },
        ],
      },
    ],
  };
}

const PHRASE_FOOTER = "A name or term. Short phrases work best; at most 256 UTF-8 bytes.";

/** A new phrase, and in a workspace's scope the list it goes to (this workspace's first). */
export function addPage(read: DictionaryRead): ScreenPage {
  const title = "Add Phrase";
  if (!read.global) return pending(title, read);
  return {
    title,
    sections: [
      {
        id: "phrase",
        footer: PHRASE_FOOTER,
        rows: [{ kind: "field", id: "phrase", placeholder: "Phrase" }],
      },
      ...(read.workspace ? [listChoice("workspace")] : []),
    ],
    submit: { title: "Add", action: "add", requires: ["phrase"] },
  };
}

/** One phrase to rename, move to the other list, or delete. Gone once the list has it no more. */
export function phrasePage(read: DictionaryRead, path: string): ScreenPage | { gone: true } {
  const title = "Edit Phrase";
  const list = phraseList(path);
  if (!list) return { gone: true };
  if (!read.global) return pending(title, read);
  const phrase = phraseFor(read[list], list, path);
  if (phrase === undefined) return { gone: true };
  const reason = exclusions(read).get(`${list}\0${phrase}`);
  return {
    title,
    sections: [
      {
        id: "phrase",
        footer: reason ? `${reason}. ${PHRASE_FOOTER}` : PHRASE_FOOTER,
        rows: [{ kind: "field", id: "phrase", placeholder: "Phrase", value: phrase }],
      },
      ...(read.workspace ? [listChoice(list)] : []),
      {
        id: "delete",
        rows: [
          {
            kind: "button",
            id: "delete",
            title: "Delete Phrase",
            role: "destructive",
            action: "delete",
          },
        ],
      },
    ],
    submit: { title: "Save", action: "save", requires: ["phrase"] },
  };
}
