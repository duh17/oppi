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

/** A phrase's key in page and row ids: short, and the same for the same phrase. */
export function phraseKey(phrase: string): string {
  return createHash("sha256").update(phrase).digest("hex").slice(0, 16);
}

/** The phrase in `list` that `key` names. */
export function phraseFor(list: DictionaryList | undefined, key: string): string | undefined {
  return list?.phrases.find((phrase) => phraseKey(phrase) === key);
}

/**
 * Why each phrase is left out of a take, by `<list>\0<phrase>`: the workspace's list first, then
 * the All Workspaces one, as dictation selects them (`DictationDictionarySelection`).
 */
function exclusions(read: DictionaryRead): Map<string, string> {
  const reasons = new Map<string, string>();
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
      if (!reason) {
        count += 1;
        total += bytes;
        if (read.provider === "xai" && [...phrase].length > XAI_MAX_CHARACTERS)
          reason = "Excluded from xAI Server dictation (over 50 characters)";
      }
      if (reason) reasons.set(`${list}\0${phrase}`, reason);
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

/** Both lists, each phrase opening its edit page; Add Phrase in the bar; search on the device. */
export function listPage(read: DictionaryRead): ScreenPage {
  const title = "Dictation Dictionary";
  if (!read.global) return pending(title, read);
  const scoped = read.workspace !== undefined;
  const excluded = exclusions(read);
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
      return {
        kind: "item",
        id: `${list}.${phraseKey(phrase)}`,
        title: phrase,
        ...(reason
          ? { status: { text: reason, symbol: "exclamationmark.triangle", tone: "warning" } }
          : {}),
        push: `phrase/${list}/${phraseKey(phrase)}`,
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
export function phrasePage(
  read: DictionaryRead,
  list: ListId,
  key: string,
): ScreenPage | { gone: true } {
  const title = "Edit Phrase";
  if (!read.global) return pending(title, read);
  const phrase = phraseFor(read[list], key);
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
