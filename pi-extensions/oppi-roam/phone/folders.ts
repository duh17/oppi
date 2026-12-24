// The app's New Workspace: a project of Roam's in Global, in a folder of this computer. Folders are read and made as the
// signed-in person, through Roam's own `Files`, so Roam decides which they reach.

import { type Ctx, isChordError, PI_WORKSPACE, until, Workspace, type WorkspaceId, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { ThisDevice } from "@earendil-works/pi-roam/v1/environments";
import { Files } from "@earendil-works/pi-roam/v1/files";
import { OneThing } from "@earendil-works/pi-roam/v1/server";
import type { JsonRecord } from "../core/oppi.js";
import { allowed, type AsServer } from "./session.ts";

/** Where people keep their projects, as Oppi's own scan has it: in the home folder. */
const ROOTS = ["workspace", "projects", "src", "code", "Developer"];

/** `path` in full: people type `~` for their home folder. */
export function inFull(path: string, home: string): string {
  const typed = path.trim();
  return typed === "~" || typed.startsWith("~/") ? home + typed.slice(1) : typed;
}

export class Folders {
  readonly #ctx: Ctx;
  readonly #global: WorkspaceId;
  readonly #files: Awaited<ReturnType<typeof filesOf>>;
  readonly #home: string;

  private constructor(ctx: Ctx, global: WorkspaceId, files: Awaited<ReturnType<typeof filesOf>>, home: string) {
    this.#ctx = ctx;
    this.#global = global;
    this.#files = files;
    this.#home = home;
  }

  static async open(ctx: Ctx, asServer: AsServer): Promise<Folders> {
    const global = (await ctx.get(Workspace, { workspace: PI_WORKSPACE })).info.value.workspace;
    const files = await filesOf(ctx, global, asServer);
    const home = await until(files.home, () => true, ctx);
    if (home.kind !== "found") throw new Error("Pi Roam can't read this computer's folders now.");
    return new Folders(ctx, global, files, home.home);
  }

  #full(path: string): string {
    return inFull(path, this.#home);
  }

  /** What is at `path`, as the app's folder field asks. */
  async status(path: string): Promise<JsonRecord> {
    const at = { path, resolvedPath: this.#full(path), isFile: false };
    try {
      const { kind, path: found } = await this.#files.info({ path: at.resolvedPath }, this.#ctx);
      const isDirectory = kind === "directory";
      return { ...at, resolvedPath: found, exists: true, isDirectory, isFile: !isDirectory, ...(isDirectory ? {} : { issue: "not_directory" }) };
    } catch (error) {
      return { ...at, exists: false, isDirectory: false, issue: isChordError(error, "forbidden") ? "inaccessible" : "missing" };
    }
  }

  async #inside(folder: string, prefix = ""): Promise<string[]> {
    try {
      const { entries } = await this.#files.complete({ folder, prefix }, this.#ctx);
      return entries.flatMap(({ name, kind }) => (kind === "directory" ? [name] : []));
    } catch {
      return [];
    }
  }

  /** The folders whose path goes on from `prefix`, spelled as it was typed. */
  async complete(prefix: string, limit: number): Promise<JsonRecord[]> {
    const cut = prefix.lastIndexOf("/") + 1;
    if (cut === 0) return [];
    return (await this.#inside(this.#full(prefix.slice(0, cut)), prefix.slice(cut))).slice(0, limit).map((name) => ({ name, path: prefix.slice(0, cut) + name }));
  }

  /** The folders to choose from. What each holds isn't looked at. */
  async projects(): Promise<JsonRecord[]> {
    const found = await Promise.all(ROOTS.map(async (root) => (await this.#inside(`${this.#home}/${root}`)).map((name) => ({ name, path: `~/${root}/${name}`, isGitRepo: false, hasAgentsMd: false }))));
    return found.flat().filter(({ name }) => !name.startsWith("."));
  }

  async make(path: string): Promise<JsonRecord> {
    await this.#files.makeFolder({ path: this.#full(path) }, this.#ctx);
    return { created: true, status: await this.status(path) };
  }

  /** Makes project `name` in Global, whose sessions work in `folder`. */
  async project(name: string, folder: string): Promise<JsonRecord> {
    if (name.trim() === "") throw new Error("A project needs a name.");
    if (folder.trim() === "") throw new Error("Choose a folder: a project of Pi Roam works in one.");
    const held = await this.#ctx.get(Workspace, { workspace: this.#global });
    const make = allowed(withTicks(held, "make"), "make a project").makeWorkspace;
    const { workspace } = await make({ kind: Project.name, name: name.trim(), input: { folder: this.#full(folder) } }, this.#ctx);
    const now = Date.now();
    return { id: workspace, name: name.trim(), hostMount: folder, createdAt: now, updatedAt: now };
  }
}

/** This computer's files, as `ctx`'s person reaches them from `global`. */
async function filesOf(ctx: Ctx, workspace: WorkspaceId, asServer: AsServer) {
  const machine = await asServer(async (root) => (await root.get(OneThing, { kind: ThisDevice.name })).thing.value);
  return ctx.get(Files, { workspace, machine: machine as never });
}
