// What the paths in a chat's messages name, sent with the messages (`paths` of an entry): the app draws a file's icon and
// link only where there is a file, and has to know before it lays the message out. The messages wait at most `WAIT_MS` for
// it, all of a frame together; the app asks for the rest (`POST /workspaces/:workspace/named-paths`).

import { type Ctx, isFullPath, lastName, until } from "@earendil-works/pi-roam/v1";
import type { EntryView, JsonRecord } from "../core/oppi.js";
import { type LocalMachine, openRoot, resolveSessionRoot } from "./browse.ts";
import { type Asked, type Kind, lookFor, MANY_MAX, NEAR_MAX, PATH_MAX, writtenPath } from "./named.ts";

const WAIT_MS = 50;
/** How long the computer may look. Until it is done, no other message waits. */
const LOOK_MS = 2000;

/** What no path holds: a quote, a bracket, a glob, a pipe. */
const CODE = /[\s"'`<>()[\]{}*?|$;]/;
const NAME = /^(?:\.[\p{L}\p{N}_-][\p{L}\p{N}_.-]*|[\p{L}\p{N}_-][\p{L}\p{N}_.-]*\.\p{L}[\p{L}\p{N}]{0,9})$/u;

/** Code span `code` as a path, by its form as the app (`WrittenPath`) and Pi Roam's page (`pathOf`) read it; undefined for one that is none. */
export function pathForm(code: string): string | undefined {
  if (code === "" || code.length > PATH_MAX || CODE.test(code)) return undefined;
  const path = writtenPath(code);
  if (path === undefined || path === "") return undefined;
  const isAddress = code.startsWith("file://");
  if (!isAddress && !/^[a-z]:[\\/]/i.test(path) && /^[a-z][a-z0-9+.-]*:/i.test(path)) return undefined;
  if (/^~(?:$|[\\/])/.test(path)) return path;
  // Another person's home, a network share, a package, an escape.
  if (/^(?:~|\/\/|\\|@)/.test(path)) return undefined;
  if (isFullPath(path)) return isAddress || /[\\/]./.test(path) ? path : undefined;
  if (/[\\/]$/.test(path)) return /[\p{L}\p{N}]/u.test(path) ? path : undefined;
  return NAME.test(path.slice(Math.max(path.lastIndexOf("/"), path.lastIndexOf("\\")) + 1)) && /[\p{L}\p{N}]/u.test(path) ? path : undefined;
}

/** The paths in the code spans of `text`, each once with the folders named near it, as Pi Roam's page has them (`foldersNear`). */
export function pathsIn(text: string): Asked[] {
  const spans: { readonly code: string; readonly path: string; readonly index: number; readonly folder: string }[] = [];
  for (const { 1: code = "", index } of text.matchAll(/`([^`\n]+)`/g)) {
    const path = pathForm(code);
    if (path !== undefined) spans.push({ code, path, index, folder: /[\\/]$/.test(path) ? path : path.slice(0, path.length - lastName(path).length) });
    // Each is compared with every other. One that has more isn't looked through (`add`).
    if (spans.length > MANY_MAX) break;
  }
  const seen = new Set<string>();
  return spans.flatMap(({ code, path, index }) => {
    if (seen.has(path)) return [];
    seen.add(path);
    const near = spans.filter((each) => each.folder !== "" && each.code !== code).sort((a, b) => Math.abs(a.index - index) - Math.abs(b.index - index));
    return [{ path, folders: [...new Set(near.map(({ folder }) => folder))].slice(0, NEAR_MAX) }];
  });
}

/** What one message of the model says. */
const wordsOf = (content: unknown): string[] =>
  typeof content === "string" ? [content] : ((content ?? []) as JsonRecord[]).flatMap(({ type, text }) => (type === "text" ? [String(text)] : []));

/** Puts what each of `asked` names in `kinds`, the first ones first. */
export type Look = (asked: readonly Asked[], kinds: Kind[]) => Promise<void>;

/** The paths of `view`, each by a key of its own. A person's message may hold a file's text, which names nothing by itself. */
const pathsOf = ({ model }: EntryView) =>
  ((model ?? []) as JsonRecord[]).flatMap(({ role, content }) => {
    if (role !== "assistant" && role !== "user") return [];
    return wordsOf(content).flatMap(pathsIn).map((path) => {
      const asked: Asked = role === "assistant" ? { ...path, isNamed: true } : path;
      return { asked, key: JSON.stringify(asked) };
    });
  });

/** Finds what the messages of one chat name, as its person. */
export class SaidPaths {
  readonly #look: Look;
  readonly #ms: number;
  readonly #hold: (() => Promise<() => void>) | undefined;
  #held: Promise<() => void> | undefined;
  /** The computer is still at the last ones. */
  #isBusy = false;
  /** What was looked for before the app asked for the chat. */
  #ahead: { readonly kinds: ReadonlyMap<string, () => Kind>; readonly done: Promise<void> } | undefined;

  /** `hold`: keeps the computer's list of the chat's folder while the chat is open; answers what lets it go. */
  constructor(look: Look, ms = WAIT_MS, hold?: () => Promise<() => void>) {
    this.#look = look;
    this.#ms = ms;
    this.#hold = hold;
  }

  static of(ctx: Ctx, chat: string, local: LocalMachine): SaidPaths {
    const hold = async () => {
      const { files, release } = await openRoot(ctx, await resolveSessionRoot(ctx, chat), local);
      const home = await until(files.home, () => true, ctx).catch(() => undefined);
      if (home?.kind === "found" && home.home === local.home) return release;
      // Another computer keeps no list for a phone that only reads.
      release();
      return () => {};
    };
    return new SaidPaths((asked, kinds) => lookFor(ctx, undefined, chat, asked, kinds, local, LOOK_MS), WAIT_MS, hold);
  }

  /** Looks for what `views` name before they are asked for: a phone that opens a chat asks a moment later. */
  begin(views: readonly EntryView[]): void {
    // A chat without a folder, or whose computer is off, has none.
    this.#held = this.#hold?.().catch(() => () => {});
    this.#ahead = this.#start(views, new Map());
  }

  close(): void {
    void this.#held?.then((release) => release());
    this.#held = undefined;
  }

  /** Looks for what `views` name and `known` doesn't, the newest first and whole messages alone. */
  #start(views: readonly EntryView[], known: ReadonlyMap<string, unknown>) {
    const asked: Asked[] = [];
    const kinds: Kind[] = [];
    const by = new Map<string, () => Kind>();
    for (const view of views.toReversed()) {
      const fresh = new Map(pathsOf(view).flatMap(({ asked: each, key }) => (known.has(key) || by.has(key) ? [] : [[key, each] as const])));
      if (asked.length + fresh.size > MANY_MAX) break;
      for (const [key, each] of fresh) {
        const at = asked.push(each) - 1;
        by.set(key, () => kinds[at]!);
      }
    }
    if (asked.length === 0) return undefined;
    kinds.push(...asked.map((): Kind => "unknown"));
    this.#isBusy = true;
    // The messages matter more: they go as they are when nothing can be looked for.
    const done = this.#look(asked, kinds).catch(() => {}).finally(() => (this.#isBusy = false));
    return { kinds: by, done };
  }

  /**
   * `views` with the files and folders each names (`paths`); one without `paths` wasn't looked through to the end.
   * Undefined where nothing is to be waited for: none names a path, or the computer is slow.
   */
  add(views: readonly EntryView[]): Promise<readonly EntryView[]> | undefined {
    const ahead = this.#ahead;
    if (views.every((view) => pathsOf(view).length === 0) || (this.#isBusy && ahead === undefined)) return undefined;
    this.#ahead = undefined;
    const known = ahead?.kinds ?? new Map<string, () => Kind>();
    const now = this.#start(views, known);
    const kindOf = (key: string): Kind => (known.get(key) ?? now?.kinds.get(key))?.() ?? "unknown";
    return Promise.race([Promise.all([ahead?.done, now?.done]), new Promise((resolve) => void setTimeout(resolve, this.#ms))]).then(() =>
      views.map((view) => {
        const kinds = pathsOf(view).map(({ asked: { path }, key }) => [path, kindOf(key)] as const);
        if (kinds.length === 0 || kinds.some(([, kind]) => kind === "unknown")) return view;
        return { ...view, paths: Object.fromEntries(kinds.filter(([, kind]) => kind !== "none")) };
      }),
    );
  }
}
