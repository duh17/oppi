import {
  definePlugin,
  defineView,
  oppiHost,
  settings,
  ViewError,
  type OppiDictionaryHost,
  type ViewAt,
  type ViewTarget,
} from "oppi/v1";
import {
  addPage,
  DICTIONARY_SCREEN_ID,
  LIST_TITLES,
  listPage,
  phraseFor,
  phraseList,
  phrasePage,
  type DictionaryRead,
  type ListId,
} from "./pages.js";

/**
 * The Dictation Dictionary as a view in Settings: All Workspaces from Server Settings, and a
 * workspace's own list beside it from Workspace Settings, drawn by the app's generic list screen.
 * Each page is a projection of the server's dictionary store, the one `oppi dictionary` and the
 * HTTP routes edit: read when the page opens and again whenever a list's revision changes,
 * wherever the change came from. Each tap saves at once; there is no draft.
 */

/** How often a page checks the store for a change made elsewhere (another page, the CLI). */
const POLL_MS = 1000;

const message = (error: unknown): string =>
  error instanceof Error ? error.message : String(error);

function dictionary(): OppiDictionaryHost {
  const host = oppiHost().dictionary();
  if (!host) throw new Error("The dictionary is not available on this server.");
  return host;
}

/** `list`, `add`, or a phrase's page (`phrasePath`); undefined for any other. */
function parse(page: string): { kind: "list" | "add" | "phrase"; list: ListId } | undefined {
  if (page === "list" || page === "add") return { kind: page, list: "global" };
  const list = phraseList(page);
  return list ? { kind: "phrase", list } : undefined;
}

const workspaceOf = (target: ViewTarget): string | null =>
  target.scope === "workspace" ? target.workspaceId : null;

/** The lists `target` shows, or why they could not be read. */
function readLists(target: ViewTarget): DictionaryRead {
  const workspaceId = workspaceOf(target);
  try {
    // The stream ends a watch for a workspace the server does not have.
    const lists = dictionary();
    return {
      global: lists.get(null),
      ...(workspaceId !== null ? { workspace: lists.get(workspaceId) } : {}),
      provider: lists.provider(),
    };
  } catch (error) {
    return { error: message(error) };
  }
}

/** The list id `list` has in `at`'s scope: `null` for All Workspaces. */
const idOf = (at: ViewAt, list: ListId): string | null =>
  list === "workspace" ? workspaceOf(at.target) : null;

/** Saves `list` changed by `update`, against the revision just read. */
function change(at: ViewAt, list: ListId, update: (phrases: string[]) => string[]): void {
  const current = dictionary().get(idOf(at, list));
  dictionary().replace(idOf(at, list), current.revision, update([...current.phrases]));
}

/** Refuses `phrase` for `list` when it is there already. */
function refuseDuplicate(at: ViewAt, list: ListId, phrase: string): void {
  if (dictionary().get(idOf(at, list)).phrases.includes(phrase))
    throw new ViewError(`\u201c${phrase}\u201d is already in ${LIST_TITLES[list]}.`);
}

/** What the person typed and picked on a form: the phrase, and the list it goes to. */
function draft(
  at: ViewAt,
  values: Readonly<Record<string, string | boolean>>,
): { text: string; destination: ListId } {
  return {
    text: String(values.phrase ?? "").trim(),
    destination:
      workspaceOf(at.target) === null || values.list === "global" ? "global" : "workspace",
  };
}

export const dictionaryView = defineView<DictionaryRead>({
  id: DICTIONARY_SCREEN_ID,
  title: "Dictation Dictionary",
  icon: "text.book.closed",
  // Server Settings has the All Workspaces list, Workspace Settings adds that workspace's own, and
  // App Settings › Voice & Dictation opens the window's server's.
  placement: settings({ order: 90, workspace: true, topic: "voice" }),
  load: ({ page, target }) => (parse(page) ? readLists(target) : undefined),
  page: (lists, { page }) => {
    const target = parse(page);
    if (target?.kind === "list") return listPage(lists);
    if (target?.kind === "add") return addPage(lists);
    const phrase = phrasePage(lists, page);
    return "gone" in phrase ? undefined : phrase;
  },
  watch: ({ target }, changed) => {
    let shown = JSON.stringify(readLists(target));
    const timer = setInterval(() => {
      const now = JSON.stringify(readLists(target));
      if (now === shown) return;
      shown = now;
      changed();
    }, POLL_MS);
    return () => clearInterval(timer);
  },
  actions: {
    add: {
      title: "Add",
      run: ({ values }, { at }) => {
        const { text, destination } = draft(at, values);
        if (!text) throw new ViewError("Type a phrase to add.");
        refuseDuplicate(at, destination, text);
        change(at, destination, (phrases) => [...phrases, text]);
        return { nav: { kind: "pop" } };
      },
    },
    save: {
      title: "Save",
      run: ({ values }, { at }) => {
        const list = phraseList(at.page);
        if (!list) throw new ViewError("This page has no phrase.");
        const original = phraseFor(dictionary().get(idOf(at, list)), list, at.page);
        if (original === undefined)
          throw new ViewError("This phrase changed on the server. Go back and look again.");
        const { text, destination } = draft(at, values);
        if (!text) throw new ViewError("Type the phrase, or delete it.");
        if (destination === list) {
          if (text !== original) {
            refuseDuplicate(at, destination, text);
            // Renamed in place: the list keeps its order.
            change(at, list, (phrases) => phrases.map((p) => (p === original ? text : p)));
          }
        } else {
          // Moved: added to the other list first, so a refused add leaves it where it was. The
          // two lists save separately: when the removal fails after the add saved (the source
          // changed meanwhile, or its store write failed), the phrase stays in both, and the
          // failure shows on this page. Deleting either copy repairs it.
          refuseDuplicate(at, destination, text);
          change(at, destination, (phrases) => [...phrases, text]);
          change(at, list, (phrases) => phrases.filter((p) => p !== original));
        }
        return { nav: { kind: "pop" } };
      },
    },
    delete: {
      title: "Delete Phrase",
      run: (_input, { at }) => {
        const list = phraseList(at.page);
        if (!list) throw new ViewError("This page has no phrase.");
        const original = phraseFor(dictionary().get(idOf(at, list)), list, at.page);
        if (original !== undefined)
          change(at, list, (phrases) => phrases.filter((p) => p !== original));
        return { nav: { kind: "pop" } };
      },
    },
    forget: {
      title: "Delete Workspace Phrases",
      run: (_input, { at }) => {
        if (workspaceOf(at.target) === null) throw new ViewError("This page has no workspace.");
        change(at, "workspace", () => []);
      },
    },
  },
});

export default definePlugin({ views: [dictionaryView] });
