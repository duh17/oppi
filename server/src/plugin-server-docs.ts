import { defineRegistry } from "@earendil-works/chord";
import { lstatSync, mkdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { isRecord } from "./shared/json-shape.js";
import { writeFileAtomic } from "./storage/atomic-file.js";

/**
 * Server documents (`oppi/v1`): a plugin's state for the whole server, beside pi-durable's
 * `defineDoc`, whose scopes are one chat (`session`) or one conversation and live in that chat's
 * store. A server document is declared the same way (`kind`, `version`, `initial`, and
 * `scope: "server"`), contributed with `definePlugin({ serverDocs })`, read from a view's `load` and
 * changed from an action's `run`, a tool or a hook.
 *
 * It is a JSON file, `<dataDir>/plugins/<plugin>/<kind>.json`, holding the value and a revision
 * that every change bumps once. Reads and changes are synchronous, so a read-change-write never
 * interleaves with another in this process (the one server that holds the data directory); a
 * change made against a revision that moved since (`baseRevision`) is refused, never lost. Each
 * write replaces the file atomically and durably, never through a symbolic link. A file that does
 * not read as the document (damaged, a link, a newer version) leaves the document unavailable
 * until someone repairs it: it is never overwritten with `initial`.
 */

/** A server document as a plugin declares it. */
export interface ServerDocDefinition<T> {
  /** Lowercase and dotted (`acme.shelf`): the file's name in the plugin's folder. */
  readonly kind: string;
  /** The value's shape; a file of another version is unavailable, unless `migrate` reads it. */
  readonly version: number;
  readonly scope: "server";
  /** The value before the first change. */
  readonly initial: () => T;
  /** Whether a stored value is one: a value it refuses leaves the document unavailable. */
  readonly check?: (value: unknown) => boolean;
  /** An older version's value as this version's; undefined leaves it unavailable. */
  readonly migrate?: (value: unknown, version: number) => T | undefined;
}

/** The document as read: its value and the revision it was read at. */
export interface ServerDocSnapshot<T> {
  readonly revision: number;
  readonly value: T;
}

export interface ServerDoc<T = unknown> extends ServerDocDefinition<T> {
  /** The stored value, or `initial()` at revision 0 before the first change. */
  read(): ServerDocSnapshot<T>;
  /**
   * Reads, changes and writes in one step: `change` gets a copy of the value to edit in place or
   * to replace by returning a new one. A change that leaves the value as it was writes nothing.
   * With `baseRevision`, a document that moved since that revision is not changed: it throws
   * `ServerDocConflict`. A change to a value `check` refuses throws and stores nothing.
   */
  update(
    change: (value: T) => T | void,
    options?: { readonly baseRevision?: number },
  ): ServerDocSnapshot<T> & { readonly changed: boolean };
  /** Calls `listener` after each change, from any code; returns its stop. */
  watch(listener: () => void): () => void;
}

/** The document cannot be read or written; its file is left as it is. */
export class ServerDocUnavailable extends Error {
  constructor(message: string) {
    super(message);
    this.name = "ServerDocUnavailable";
  }
}

/** A change made against a revision the document has moved past. */
export class ServerDocConflict extends Error {
  constructor(
    readonly kind: string,
    readonly revision: number,
  ) {
    super(`${kind} changed meanwhile (now at revision ${revision}); read it again`);
    this.name = "ServerDocConflict";
  }
}

/** A document's stored file at most: the server reads it whole at each use. */
export const SERVER_DOC_MAX_BYTES = 1024 * 1024;

/** Where `<dataDir>/plugins` is; the server binds it, tests bind their own. */
let root: string | undefined;

export function serveServerDocs(directory: string | undefined): void {
  root = directory;
}

/** Each contributed document's plugin, by the host as it composes: its folder's name. */
const owners = new WeakMap<object, string>();

/**
 * Declare a server document; contribute it with `definePlugin({ serverDocs })`, which gives it
 * its plugin's folder.
 * @public
 */
export function defineServerDoc<T>(definition: ServerDocDefinition<T>): ServerDoc<T> {
  const listeners = new Set<() => void>();
  const doc: ServerDoc<T> = {
    ...definition,
    read: () => readDoc(doc, location(doc)),
    update: (change, options) => {
      const where = location(doc);
      const current = readDoc(doc, where);
      if (options?.baseRevision !== undefined && options.baseRevision !== current.revision)
        throw new ServerDocConflict(doc.kind, current.revision);
      const draft = structuredClone(current.value);
      const returned = change(draft);
      const value = returned === undefined ? draft : returned;
      if (JSON.stringify(value) === JSON.stringify(current.value))
        return { ...current, changed: false };
      // A value the next read would refuse is never stored: the document stays as it was.
      if (doc.check && !doc.check(value))
        throw new Error(`${doc.kind}: the change makes a value its check refuses; not saved`);
      const revision = current.revision + 1;
      writeDoc(doc, where, revision, value);
      for (const listener of listeners) {
        try {
          listener();
        } catch {
          // A listener's failure is its own; the change is stored.
        }
      }
      return { revision, value, changed: true };
    },
    watch: (listener) => {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
  };
  return doc;
}

/** Why `value` is not a server document `defineServerDoc` made, or undefined. */
export function serverDocProblem(value: unknown): string | undefined {
  if (!isRecord(value) || typeof value.update !== "function" || value.scope !== "server")
    return "it is not a document from defineServerDoc";
  if (typeof value.kind !== "string" || !/^[a-z][a-z0-9._-]*$/.test(value.kind))
    return "its kind must be a lowercase dotted name";
  if (!Number.isSafeInteger(value.version) || (value.version as number) < 1)
    return "its version must be a whole number from 1";
  if (typeof value.initial !== "function") return "it has no initial function";
  return undefined;
}

/** Gives `doc` its plugin's folder; the host calls it as it composes. */
export function ownServerDoc(doc: ServerDoc, plugin: string): void {
  owners.set(doc, plugin);
}

/** Oppi's registry of server documents: each plugin contributes its list. */
export const ServerDocs = defineRegistry<readonly ServerDoc[], readonly ServerDoc[]>(
  "oppi.server-docs",
  { version: 1 },
);

interface Location {
  readonly folders: readonly string[];
  readonly file: string;
}

/** The document's folders, outermost first, and its file. */
function location(doc: ServerDoc): Location {
  const plugin = owners.get(doc);
  if (!plugin)
    throw new ServerDocUnavailable(
      `${doc.kind} is not contributed: list it in definePlugin({ serverDocs })`,
    );
  if (!root) throw new ServerDocUnavailable(`${doc.kind} is unavailable: the server has no data`);
  const folder = join(root, encodeURIComponent(plugin));
  return { folders: [root, folder], file: join(folder, `${doc.kind}.json`) };
}

function readDoc<T>(doc: ServerDoc<T>, where: Location): ServerDocSnapshot<T> {
  // A folder that is a link is refused before anything reads past it.
  folderProblem(where, false);
  // `lstat`, so a link to nowhere reads as damaged, not as a file never written.
  const stat = lstatSync(where.file, { throwIfNoEntry: false });
  if (!stat) return { revision: 0, value: doc.initial() };
  try {
    if (!stat.isFile() || stat.isSymbolicLink() || stat.size > SERVER_DOC_MAX_BYTES) throw Error();
    const stored: unknown = JSON.parse(readFileSync(where.file, "utf8"));
    if (
      !isRecord(stored) ||
      stored.kind !== doc.kind ||
      !Number.isSafeInteger(stored.version) ||
      !Number.isSafeInteger(stored.revision) ||
      (stored.revision as number) < 1 ||
      !("value" in stored)
    )
      throw Error();
    const version = stored.version as number;
    const value =
      version === doc.version
        ? stored.value
        : version < doc.version
          ? doc.migrate?.(stored.value, version)
          : undefined;
    if (value === undefined || (doc.check && !doc.check(value))) throw Error();
    return { revision: stored.revision as number, value: value as T };
  } catch (error) {
    if (error instanceof ServerDocUnavailable) throw error;
    // Never overwrite a damaged file: writing `initial` over it would drop what it held.
    throw new ServerDocUnavailable(`${doc.kind} is unavailable; repair or remove ${where.file}`);
  }
}

function writeDoc<T>(doc: ServerDoc<T>, where: Location, revision: number, value: T): void {
  const bytes = JSON.stringify({ kind: doc.kind, version: doc.version, revision, value });
  if (Buffer.byteLength(bytes) > SERVER_DOC_MAX_BYTES)
    throw new ServerDocUnavailable(
      `${doc.kind} would be larger than ${SERVER_DOC_MAX_BYTES} bytes; not saved`,
    );
  folderProblem(where, true);
  try {
    writeFileAtomic(where.file, bytes, { durable: true });
  } catch {
    throw new ServerDocUnavailable(`${doc.kind} is unavailable; its write failed`);
  }
}

/**
 * Refuses a folder on the way that is a link or not a folder; `create` makes the missing ones,
 * private to the owner.
 */
function folderProblem(where: Location, create: boolean): void {
  for (const folder of where.folders) {
    const stat = lstatSync(folder, { throwIfNoEntry: false });
    if (!stat) {
      if (!create) return;
      mkdirSync(folder, { mode: 0o700 });
      continue;
    }
    if (!stat.isDirectory() || stat.isSymbolicLink())
      throw new ServerDocUnavailable(
        `${folder} is not a folder of its own; nothing is read through it`,
      );
  }
}
