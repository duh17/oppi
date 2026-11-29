import {
  defineFacet,
  defineScreen,
  oppiHost,
  Sidebar,
  SCREEN_REFRESH_ACTION,
  sleep,
  type Context,
  type OppiDictionaryHost,
  type ScreenActArgs,
  type ScreenActResult,
} from "oppi/v1";
import type { ScreenPage } from "../../src/types/screens.js";
import {
  addPage,
  DICTIONARY_ENTRY,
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
 * The Dictation Dictionary as a plugin screen in Settings: All Workspaces from Server Settings,
 * and a workspace's own list beside it from Workspace Settings, drawn by the app's generic list
 * screen. Each page is a projection of the server's dictionary store, the one `oppi dictionary`
 * and the HTTP routes edit: read when the page opens and again whenever a list's revision
 * changes, wherever the change came from. Each tap saves at once; there is no draft.
 */
const Screen = defineScreen(DICTIONARY_SCREEN_ID);

/** How often a page checks the store for a change made elsewhere (another page, the CLI). */
const POLL_MS = 1000;

const message = (error: unknown): string =>
  error instanceof Error ? error.message : String(error);

function dictionary(): OppiDictionaryHost {
  const host = oppiHost().dictionary();
  if (!host) throw new Error("The dictionary is not available on this server.");
  return host;
}

/** `list`, `add`, or a phrase's page (`phrasePath`). */
function parse(page: string): { kind: "list" | "add" | "phrase" | "gone"; list: ListId } {
  if (page === "list" || page === "add") return { kind: page, list: "global" };
  const list = phraseList(page);
  return list ? { kind: "phrase", list } : { kind: "gone", list: "global" };
}

export default defineFacet((host, self) => {
  self.contribute(Sidebar, { ...DICTIONARY_ENTRY, screen: Screen });

  host.serve(Screen.contract, ({ scope, page }, self) => {
    const doc = self.state(Screen.document);
    const target = parse(page);
    const workspaceId = scope.startsWith("workspace:") ? scope.slice("workspace:".length) : null;
    const idOf = (list: ListId): string | null => (list === "workspace" ? workspaceId : null);
    /** Set once this page's own save or delete asks the app to close it: it renders no more. */
    let closing = false;

    const put = (value: ScreenPage | { gone: true }, context: Context): Promise<void> =>
      doc.change((draft) => {
        for (const key of Object.keys(draft)) delete (draft as Record<string, unknown>)[key];
        Object.assign(draft, value);
      }, context);

    const load = (): DictionaryRead => {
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
    };

    let shown = "";
    /** Renders the page when what it is drawn from changed since it last did (or `always`). */
    const read = async (context: Context, always = false): Promise<void> => {
      if (closing) return;
      const lists = load();
      const signature = JSON.stringify(lists);
      if (!always && signature === shown) return;
      shown = signature;
      if (target.kind === "gone") return put({ gone: true }, context);
      return put(
        target.kind === "list"
          ? listPage(lists)
          : target.kind === "add"
            ? addPage(lists)
            : phrasePage(lists, page),
        context,
      );
    };

    self.onLive(async (context) => {
      await read(context, true);
      while (!context.abortSignal?.aborted) {
        await sleep(POLL_MS, context);
        await read(context);
      }
    });

    /** Saves `list` changed by `update`, against the revision just read. */
    const change = (list: ListId, update: (phrases: string[]) => string[]): void => {
      const current = dictionary().get(idOf(list));
      dictionary().replace(idOf(list), current.revision, update([...current.phrases]));
    };

    /** Why `phrase` cannot go into `list`, when it is there already. */
    const duplicate = (list: ListId, phrase: string): ScreenActResult | undefined =>
      dictionary().get(idOf(list)).phrases.includes(phrase)
        ? { ok: false, message: `\u201c${phrase}\u201d is already in ${LIST_TITLES[list]}.` }
        : undefined;

    const act = async (args: ScreenActArgs, context: Context): Promise<ScreenActResult> => {
      const value = (field: string): string | boolean | undefined =>
        args.values?.find((item) => item.field === field)?.value;
      const text = String(value("phrase") ?? "").trim();
      const chosen = value("list");
      const destination: ListId =
        workspaceId === null ? "global" : chosen === "global" ? "global" : "workspace";
      try {
        switch (args.action) {
          case SCREEN_REFRESH_ACTION:
            await read(context, true);
            return { ok: true };
          case "add": {
            if (!text) return { ok: false, message: "Type a phrase to add." };
            const refused = duplicate(destination, text);
            if (refused) return refused;
            change(destination, (phrases) => [...phrases, text]);
            return { ok: true, nav: { kind: "pop" } };
          }
          case "save": {
            if (target.kind !== "phrase") return { ok: false, message: "This page has no phrase." };
            const original = phraseFor(dictionary().get(idOf(target.list)), target.list, page);
            if (original === undefined)
              return {
                ok: false,
                message: "This phrase changed on the server. Go back and look again.",
              };
            if (!text) return { ok: false, message: "Type the phrase, or delete it." };
            if (destination === target.list) {
              if (text !== original) {
                const refused = duplicate(destination, text);
                if (refused) return refused;
                // Renamed in place: the list keeps its order.
                change(target.list, (phrases) => phrases.map((p) => (p === original ? text : p)));
              }
            } else {
              // Moved: added to the other list first, so a refused add leaves it where it was.
              // The two lists save separately: when the removal fails after the add saved (the
              // source changed meanwhile, or its store write failed), the phrase stays in both,
              // and the failure shows on this page. Deleting either copy repairs it.
              const refused = duplicate(destination, text);
              if (refused) return refused;
              change(destination, (phrases) => [...phrases, text]);
              change(target.list, (phrases) => phrases.filter((p) => p !== original));
            }
            closing = true;
            return { ok: true, nav: { kind: "pop" } };
          }
          case "delete": {
            if (target.kind !== "phrase") return { ok: false, message: "This page has no phrase." };
            const original = phraseFor(dictionary().get(idOf(target.list)), target.list, page);
            if (original !== undefined)
              change(target.list, (phrases) => phrases.filter((p) => p !== original));
            closing = true;
            return { ok: true, nav: { kind: "pop" } };
          }
          case "forget":
            if (workspaceId === null) return { ok: false, message: "This page has no workspace." };
            change("workspace", () => []);
            await read(context);
            return { ok: true };
          default:
            return { ok: false, message: `Unknown action ${args.action}` };
        }
      } catch (error) {
        return { ok: false, message: message(error) };
      }
    };

    return { page: doc, act };
  });
});
