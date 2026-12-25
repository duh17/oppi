#!/usr/bin/env bun
// Gives the projects of a Pi Roam the icons that the workspaces of an Oppi server have: once, for somebody who moved from
// one to the other. Oppi's files are only read. Roam is asked as the person whose Pi it is, over the page's own API, so
// what they may not change stays.
const HELP = `Usage: bun scripts/take-over-icons.ts --pi <name> --map <file> [options]
       bun scripts/take-over-icons.ts --pi <name> --undo [options]

Shows what it would set, or take back, and changes nothing. With --yes it does it.
An icon somebody chose in Pi Roam stays, whatever Oppi has. Running it again sets only what is new.
Ctrl-C ends it after the icon under way.

  --pi <name>, --dir <folder>     The Pi, as with \`pi-roam\`. There is none without it
  --map <file>                    The import's map.jsonl: a line for each moved chat, with its workspace and project
  --pair <workspace>=<project>    Where a workspace went, by hand; as often as needed. Names, or ids for two of one name
  --undo                          Takes back the icons it set, but those chosen anew in Pi Roam since
  --yes                           Do it
  --note <file>                   Where it writes down what it set, for --undo;
                                  ~/.local/share/oppi-import/icons.jsonl without it
  --oppi <folder>                 The Oppi server's data; OPPI_DATA_DIR or ~/.config/oppi without it
  --roam <file>                   The \`pi-roam\` command; the one on the PATH without it`;

import { execFile, execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { appendFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { parseArgs, promisify } from "node:util";
import { BACKGROUND_CONTEXT, type Ctx, checkValue, createHost, isChordError, PI_WORKSPACE, RolePlaces, until, webSocketLink, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { Icon, PICTURE_SIDE, PictureId, PlainIcon, ProjectIcons } from "../icons/contract.ts";

/** Why it stops, in words for whoever runs it. */
export class Stop extends Error {}
/** Told to end (Ctrl-C, a closed terminal), it begins nothing new. */
class Told extends Stop {}
const stop = (why: string): never => {
  throw new Stop(why);
};
const told = (error: unknown) => (error as { code?: string }).code ?? (error as Error).message;

/** The longest wait for one answer of Pi Roam, to get through to it, and for its plugin to be there. */
const LONGEST_MS = 20_000;
const CONNECT_MS = 10_000;
const READY_MS = 5_000;
/** `work`, for at most `ms`; at once refused when `signal` says to end. What `work` has begun may still go on. */
async function within<T>(what: string, work: Promise<T>, signal?: AbortSignal, ms = LONGEST_MS): Promise<T> {
  let late: NodeJS.Timeout | undefined;
  let end = () => {};
  try {
    return await new Promise<T>((resolve, reject) => {
      end = () => reject(new Told("Stopped, as told."));
      if (signal?.aborted) end();
      signal?.addEventListener("abort", end, { once: true });
      late = setTimeout(() => reject(new Stop(`${what} took longer than ${ms / 1000} seconds.`)), ms);
      work.then(resolve, reject);
    });
  } finally {
    clearTimeout(late);
    signal?.removeEventListener("abort", end);
  }
}

// What is read before anything else: a file that can't be is named, and nothing is asked of Pi Roam.
const textOf = (file: string) => {
  try {
    return readFileSync(file, "utf8");
  } catch (error) {
    return stop(`${file} can't be opened (${told(error)}). Nothing was changed.`);
  }
};
/** The JSON object in `text` when `sound` holds for it; else `where` is named. */
function objectIn<T>(text: string, where: string, sound: (value: Record<string, unknown>) => boolean): T {
  let value: unknown;
  try {
    value = JSON.parse(text);
  } catch {}
  return typeof value === "object" && value !== null && sound(value as Record<string, unknown>) ? (value as T) : stop(`${where} can't be read. Nothing was changed.`);
}
const linesIn = <T>(file: string, sound: (value: Record<string, unknown>) => boolean): T[] =>
  textOf(file).split("\n").flatMap((line, at) => (line.trim() ? [objectIn<T>(line, `Line ${at + 1} of ${file}`, sound)] : []));
const words = (...values: unknown[]) => values.every((value) => typeof value === "string" && value !== "");

/** Where a moved chat was, and is. */
type Moved = { readonly workspace: string; readonly project: string };
/** A line of the note: what this script set, or, without `icon`, was about to. A project's last line counts. */
type Noted = { readonly project: string; readonly workspace: string; readonly icon?: Icon; readonly at: string };
type Files = { readonly workspaces: readonly OppiWorkspace[]; readonly moved: readonly Moved[]; readonly noted: ReadonlyMap<string, Noted> };

export const filesIn = ({ oppi, map, note }: { readonly oppi?: string; readonly map?: string; readonly note: string }): Files => ({
  workspaces: oppi === undefined ? [] : workspacesIn(oppi),
  moved: map === undefined ? [] : linesIn<Moved>(map, ({ workspace, project }) => words(workspace, project)),
  noted: new Map((existsSync(note) ? linesIn<Noted>(note, ({ project, workspace, icon }) => words(project, workspace) && (icon === undefined || checkValue(Icon, icon) === undefined)) : []).map((line) => [line.project, line])),
});

// Oppi's side.
type Wanted = { readonly words: string; readonly icon: Exclude<PlainIcon, null> } | { readonly words: string; readonly file: string };
/** `icon` undefined: none of its own; a string: why it can't be taken. */
type OppiWorkspace = { readonly id: string; readonly name: string; readonly icon: Wanted | string | undefined };

/** The workspaces of the Oppi server whose data is in `data`, and their icons (`IconChoice`). */
function workspacesIn(data: string): OppiWorkspace[] {
  const folder = join(data, "workspaces");
  if (!existsSync(folder)) stop(`There are no workspaces of an Oppi server in ${data}.`);
  return readdirSync(folder)
    .filter((name) => name.endsWith(".json"))
    .map((name) => {
      const file = join(folder, name);
      const { id, name: title, icon } = objectIn<{ id: string; name: string; icon?: Record<string, string> | null }>(textOf(file), file, ({ id, name }) => words(id, name));
      return { id, name: title, icon: wantedOf(icon, data) };
    })
    .sort((a, b) => a.name.localeCompare(b.name) || a.id.localeCompare(b.id));
}
function wantedOf(icon: Record<string, string> | null | undefined, data: string): OppiWorkspace["icon"] {
  if (!icon || icon.kind === "default") return undefined;
  const { kind, value, name, effect, assetId = "" } = icon;
  if (kind === "emoji" || kind === "symbol") {
    const plain = (kind === "emoji" ? { kind, value } : { kind, name }) as Exclude<PlainIcon, null>;
    if (checkValue(PlainIcon, plain) !== undefined) return "its icon can't be read";
    return { icon: plain, words: kind === "emoji" ? `emoji ${value}` : `symbol ${name}${effect ? ", standing still" : ""}` };
  }
  if (kind !== "genmoji" && kind !== "image") return "its icon is of a kind this script doesn't know";
  // Every picture's file ends so, whatever it is; its name is its content's.
  const file = join(data, "icon-assets/blobs", `${assetId}.heic`);
  if (checkValue(PictureId, assetId) !== undefined || !existsSync(file)) return "its picture is gone from Oppi";
  if (`ia_${createHash("sha256").update(readFileSync(file)).digest("base64url")}` !== assetId) return "its picture is broken in Oppi";
  return { file, words: kind === "genmoji" ? "Genmoji, as a picture" : "picture" };
}

/** Apple's own decoder: it reads a Genmoji, and turns a picture the way its file says, which `sips` forgets. */
const UPRIGHT = `
ObjC.import("Foundation");
ObjC.import("ImageIO");
function run([from, to, side]) {
  const at = (path) => $.NSURL.fileURLWithPath(path);
  const source = $.CGImageSourceCreateWithURL(at(from), $());
  const how = { kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: Number(side) };
  const picture = $.CGImageSourceCreateThumbnailAtIndex(source, $.CGImageSourceGetPrimaryImageIndex(source), $(how));
  const file = $.CGImageDestinationCreateWithURL(at(to), $("public.png"), 1, $());
  $.CGImageDestinationAddImage(file, picture, $());
  $.CGImageDestinationFinalize(file);
}`;
/** Picture file `file` as a small upright PNG, an animated one's first image; undefined: it can't be read. */
export async function upright(file: string, signal?: AbortSignal): Promise<Uint8Array | undefined> {
  if (process.platform !== "darwin") stop("Pictures and Genmoji can be taken over only on a Mac.");
  const folder = mkdtempSync(join(tmpdir(), "oppi-icon-"));
  const png = join(folder, "icon.png");
  try {
    await promisify(execFile)("osascript", ["-l", "JavaScript", "-e", UPRIGHT, file, png, String(PICTURE_SIDE)], { timeout: LONGEST_MS, signal });
    return existsSync(png) ? readFileSync(png) : undefined;
  } catch {
    return undefined;
  } finally {
    rmSync(folder, { recursive: true, force: true });
  }
}

// Roam's side.
/** Runs `work` as a person on their Pi. */
export type AsPerson = <T>(work: (ctx: Ctx) => Promise<T>) => Promise<T>;
type RoamProject = { readonly project: WorkspaceId; readonly title: string; readonly icon: Icon | null; readonly edit: boolean };

/** The projects this person is let in to, by id, each with its icon now; and Global's id. */
const projectsNow = ({ as, signal }: Job): Promise<{ readonly projects: ReadonlyMap<string, RoamProject>; readonly global: string | undefined }> =>
  within("Reading the projects", as(async (ctx) => {
    const held = await ctx.get(ProjectIcons, {}, { readyTimeout: READY_MS }).catch((error: unknown) => {
      if (isChordError(error, "unavailable")) stop("This Pi has no project icons: the Oppi plugin isn't there, is older, or hasn't started.");
      throw error;
    });
    if (!held.on.value) stop("Icons are turned off on this Pi. Turn on Project icons first: in Pi Roam, Settings, Oppi.");
    const { list } = await ctx.get(RolePlaces, { under: PI_WORKSPACE, kind: Project.name, containers: false, makes: "", activity: false });
    const places = (await until(list, () => true, ctx)).rows;
    const titles = new Map(places.map(({ workspace, path }) => [workspace, path.slice(1).map(({ name }) => name).join(" / ")]));
    const rows = await until(held.projects, (now) => now !== null, ctx);
    const projects = new Map((rows ?? []).map(({ project, icon, edit }) => [project, { project, icon, edit, title: titles.get(project) ?? project }]));
    return { projects, global: places[0]?.path[0]?.workspace };
  }), signal);
const keyOf = (icon: Icon) => `${icon.kind}:${icon.kind === "emoji" ? icon.value : icon.kind === "symbol" ? icon.name : icon.assetId}`;
/** Of a project with an icon, whose line in the note says only that a run was about to set one. */
const CUT_OFF = "an earlier run was cut off here, and nobody can tell whether it set the icon this project has. Look at it in Pi Roam.";
const same = (a: Icon | null | undefined, b: Icon | null | undefined) => (a && b ? keyOf(a) === keyOf(b) : false);

/** `signal`: to end once what is under way is done and written down. */
type Job = { readonly as: AsPerson; readonly note: string; readonly yes: boolean; readonly say: (line: string) => void; readonly signal?: AbortSignal };

/** Which project each workspace went to, by hand or as the map tells; and what of the map leads nowhere. */
function targets({ workspaces, moved }: Files, pairs: readonly string[], projects: ReadonlyMap<string, RoamProject>) {
  const one = <T>(what: string, found: readonly T[], text: string): T => (found.length === 1 ? found[0]! : stop(found.length ? `${found.length} ${what} are called "${text}": name it by its id.` : `There is no ${what.slice(0, -1)} "${text}".`));
  const byHand = new Map<string, string>();
  for (const pair of pairs) {
    // A name may hold "=" itself.
    const cuts = [...pair.matchAll(/=/g)].map(({ index }) => [pair.slice(0, index), pair.slice(index + 1)] as const);
    if (cuts.length === 0) stop(`--pair takes <workspace>=<project>, not "${pair}".`);
    const [from, to] = cuts.find(([name]) => workspaces.some((each) => each.id === name || each.name === name)) ?? cuts[0]!;
    const workspace = one("workspaces", workspaces.filter(({ id, name }) => id === from || name === from), from);
    const { project } = one("projects", [...projects.values()].filter((each) => each.project === to || each.title === to || each.title.endsWith(` / ${to}`)), to);
    if ([...byHand.values()].includes(project)) stop(`Two workspaces are paired with the project "${to}".`);
    byHand.set(workspace.id, project);
  }
  // The map has a workspace by its name, as it was on the day of the move.
  const named = Map.groupBy(workspaces, ({ name }) => name);
  const went = new Map<string, Set<string>>();
  const lost = new Set<string>();
  /** The workspaces whose chats came into a project, with an icon or without, by id, and those Oppi doesn't know. */
  const came = new Map<string, Map<string, string>>();
  for (const { workspace, project } of moved) {
    const found = workspaces.find(({ id }) => id === workspace) ?? (named.get(workspace)?.length === 1 ? named.get(workspace)![0] : undefined);
    if (found === undefined) lost.add(workspace);
    else went.set(found.id, (went.get(found.id) ?? new Set()).add(project));
    if (found === undefined || !byHand.has(found.id)) came.set(project, (came.get(project) ?? new Map()).set(found?.id ?? ` ${workspace}`, found?.name ?? workspace));
  }
  return { byHand, went, lost, came, twice: (name: string) => (named.get(name)?.length ?? 0) > 1 };
}

/** Sets the workspaces' icons on their projects, or says what it would. Answers how many it set. */
export async function takeOver(job: Job, files: Files, pairs: readonly string[] = []): Promise<number> {
  const { as, note, yes, say, signal } = job;
  const { workspaces, noted: before } = files;
  const { projects, global } = await projectsNow(job);
  const { byHand, went, lost, came, twice } = targets(files, pairs, projects);
  const titleOf = (project: string) => projects.get(project)?.title ?? (project === global ? "Global" : "one that is gone");
  const stays: string[] = [];
  const set: { readonly from: OppiWorkspace; readonly to: RoamProject; readonly wanted: Wanted; readonly png: Uint8Array | undefined }[] = [];
  let plain = 0;

  /** The workspaces with an icon, or named by hand, that lead to one project each: those by hand first, for they win. */
  const candidates = new Map<string, OppiWorkspace[]>();
  for (const from of [...workspaces].sort((a, b) => Number(byHand.has(b.id)) - Number(byHand.has(a.id)))) {
    if (from.icon === undefined && !byHand.has(from.id)) {
      plain += 1;
      continue;
    }
    const hand = byHand.get(from.id);
    const to = hand ? [hand] : [...(went.get(from.id) ?? [])];
    if (to.length > 1) stays.push(`${from.name}: its chats went into ${to.length} projects (${to.map(titleOf).join(", ")}). Name the one with --pair.`);
    else if (to.length === 0 && twice(from.name)) stays.push(`${from.name} (${from.id}): Oppi has more than one workspace of that name. Name its project with --pair, by its id.`);
    else if (to.length === 0) stays.push(`${from.name}: none of its chats was moved, so its project isn't known. Name it with --pair.`);
    else candidates.set(to[0]!, [...(candidates.get(to[0]!) ?? []), from]);
  }
  for (const [project, all] of candidates) {
    const from = all[0]!;
    const to = projects.get(project);
    const noted = before.get(project);
    const others = [...(came.get(project)?.values() ?? [])];
    const names = all.map(({ name }) => name).join(", ");
    if (project === global) stays.push(`${names}: Global has no icon to choose.`);
    else if (to === undefined) stays.push(`${names}: its project is gone or archived, or you are not let in to it.`);
    else if (to.icon && noted && !noted.icon) stays.push(`${names} → ${to.title}: ${CUT_OFF}`);
    else if (to.icon) stays.push(`${names} → ${to.title}: ${same(to.icon, noted?.icon) ? "has it, from an earlier run" : "an icon was chosen in Pi Roam, and stays"}.`);
    else if (noted?.icon) stays.push(`${names} → ${to.title}: got its icon in an earlier run, and the folder was chosen in Pi Roam since. It stays.`);
    else if (!to.edit) stays.push(`${names} → ${to.title}: you may not change it in Pi Roam.`);
    else if (others.length > 1 && !byHand.has(from.id)) stays.push(`${names} → ${to.title}: chats of ${others.length} workspaces went there (${others.join(", ")}). Name the one whose icon it gets with --pair.`);
    else if (from.icon === undefined) stays.push(`${from.name} → ${to.title}: ${from.name} has no icon in Oppi, so the folder stays.`);
    else if (typeof from.icon === "string") stays.push(`${from.name}: ${from.icon}.`);
    else {
      const wanted = from.icon;
      const png = "file" in wanted ? await upright(wanted.file, signal) : undefined;
      if (signal?.aborted) stop("Stopped, as told. Nothing was changed.");
      if ("file" in wanted && png === undefined) stays.push(`${from.name}: its picture can't be read.`);
      else set.push({ from, to, wanted, png });
      for (const other of all.slice(1)) stays.push(`${other.name} → ${to.title}: gets the icon of ${from.name}, as you said.`);
    }
  }
  for (const name of lost) if (!twice(name)) stays.push(`${name}: in the map, but Oppi has no workspace of that name. If it has another name now, name it with --pair.`);

  if (set.length) say(yes ? "Setting:" : "Would set:");
  if (yes && set.length) mkdirSync(dirname(note), { recursive: true, mode: 0o700 });
  const write = (line: Omit<Noted, "at">) => appendFileSync(note, `${JSON.stringify({ ...line, at: new Date().toISOString() } satisfies Noted)}\n`, { mode: 0o600 });
  let done = 0;
  let broke: string | undefined;
  for (const { from, to, wanted, png } of set) {
    if (signal?.aborted) break;
    if (yes) {
      const here = { project: to.project, workspace: from.id };
      try {
        // Somebody may have chosen one while the others were set.
        if ((await projectsNow(job)).projects.get(to.project)?.icon) {
          stays.push(`${from.name} → ${to.title}: an icon was chosen in Pi Roam just now, and stays.`);
          continue;
        }
        // Before the icon too, so that one set by a run that was cut off is never taken for a person's.
        write(here);
        const icon = await within("Setting it", as(async (ctx): Promise<Icon> => {
          const held = await ctx.get(ProjectIcons, {});
          if (png) return { kind: "image", assetId: await held.choosePicture({ project: to.project, picture: png }, ctx) };
          const { icon } = wanted as Extract<Wanted, { icon: unknown }>;
          await held.choose({ project: to.project, icon }, ctx);
          return icon;
        }));
        write({ ...here, icon });
      } catch (error) {
        if (!(error instanceof Told)) broke = `Stopped at ${from.name} → ${to.title}: ${(error as Error).message}`;
        break;
      }
    }
    done += 1;
    say(`  ${from.name} → ${to.title}: ${wanted.words}`);
  }
  if (stays.length) say(`${set.length ? "\n" : ""}Stay as they are:`);
  for (const line of stays) say(`  ${line}`);
  if (plain) say(`  ${plain} ${plain === 1 ? "workspace has" : "workspaces have"} no icon in Oppi.`);
  const has = (is: (wanted: Wanted) => boolean) => set.some(({ wanted }) => is(wanted));
  if (set.length) say("");
  if (has(({ words }) => words.endsWith("standing still"))) say("A symbol's movement is not kept: Pi Roam has none.");
  if (has((wanted) => "file" in wanted)) say(`Pictures and Genmoji are kept upright and small, ${PICTURE_SIDE} pixels a side; a moving one as its first image.`);
  if (has((wanted) => "icon" in wanted && wanted.icon.kind === "symbol")) say("Pi Roam's own page draws only a few symbols, and the folder for the rest; the app draws them all.");
  if (yes && (broke || signal?.aborted)) {
    if (done) say(`Set ${done} of ${set.length}, written down in ${note}.`);
    stop(`${broke ?? (done ? "Stopped, as told." : "Stopped, as told. Nothing was changed.")} Run it again to go on, or with --undo to take back.`);
  }
  say(!yes ? (set.length ? "Nothing was changed. The same with --yes sets them." : "Nothing to set. Nothing was changed.") : `Set ${done}.${done ? ` --undo takes them back; they are written down in ${note}.` : ""}`);
  return yes ? done : 0;
}

/** Takes back the icons in the note that are still as they were set, or says which. Answers how many. */
export async function undo(job: Job, { noted }: Files): Promise<number> {
  const { as, note, yes, say, signal } = job;
  if (noted.size === 0) {
    say(`Nothing to take back: ${note} has no icons.`);
    return 0;
  }
  const left = new Map(noted);
  let done = 0;
  for (const each of noted.values()) {
    // Asked anew for each: a choice made meanwhile stays too.
    const at = (await projectsNow(job)).projects.get(each.project);
    const why =
      at === undefined ? "the project is gone or archived, or you are not let in to it"
      : at.icon === null ? "is the folder already"
      : !each.icon ? CUT_OFF
      : !same(at.icon, each.icon) ? "chosen anew in Pi Roam since, and stays"
      : !at.edit ? "you may not change it in Pi Roam"
      : undefined;
    if (yes && why === undefined) await within("Taking it back", as(async (ctx) => (await ctx.get(ProjectIcons, {})).choose({ project: at!.project, icon: null }, ctx)));
    if (why === undefined) done += 1;
    say(`  ${at?.title ?? each.project}: ${why ?? (yes ? "the folder again" : "would be the folder again")}`);
    if (yes && (why === undefined || at?.icon === null)) {
      left.delete(each.project);
      writeFileSync(`${note}.new`, [...left.values()].map((line) => `${JSON.stringify(line)}\n`).join(""), { mode: 0o600 });
      renameSync(`${note}.new`, note);
    }
    if (signal?.aborted) stop(`Stopped, as told. Took back ${yes ? done : 0}. Run it again to go on.`);
  }
  say(yes ? `Took back ${done}.` : "Nothing was changed. The same with --yes takes them back.");
  return yes ? done : 0;
}

/**
 * Signs in to the Pi that `roam` runs, by its owner's link as a browser does, for as long as `work` takes,
 * and out again whatever became of it: no sign-in is to be left in the person's list.
 */
async function signedIn(roam: string, which: readonly string[], signal: AbortSignal, work: (as: AsPerson) => Promise<unknown>): Promise<void> {
  const ask = (command: string) => {
    try {
      return execFileSync(roam, [command, ...which], { encoding: "utf8", stdio: "pipe", timeout: LONGEST_MS });
    } catch {
      return stop(`\`pi-roam ${command}\` failed: does this Pi run? Nothing was changed.`);
    }
  };
  // First, for `start`, which prints the link, would start a Pi that doesn't run.
  ask("status");
  const link = new URL(ask("start").match(/https?:\/\/\S+/)?.[0] ?? stop("Pi Roam gave no sign-in link. Nothing was changed."));
  const post = (path: string, headers: Record<string, string>, body?: string) => fetch(`${link.origin}${path}`, { method: "POST", headers, signal: AbortSignal.timeout(LONGEST_MS), ...(body ? { body } : {}) });
  await new Promise((resolve) => setImmediate(resolve));
  if (signal.aborted) stop("Stopped, as told. Nothing was changed.");
  // Not dropped when told to end: the answer has what it takes to sign out.
  const token = await post(link.pathname, { "content-type": "application/json" }, JSON.stringify({ token: link.hash.slice(1) }))
    .then(async (answer) => (answer.ok ? ((await answer.json()) as { token: string }).token : stop(`Pi Roam refused the sign-in (${answer.status}). Nothing was changed.`)))
    .catch((error: unknown) => stop(error instanceof Stop ? error.message : `Pi Roam didn't answer the sign-in. Nothing was changed. ${LEFT_BEHIND}`));
  const authorization = `Bearer ${token}`;
  const host = createHost({ onError: () => {} });
  try {
    const socket = new WebSocket(`${link.origin.replace("http", "ws")}/chord`, { headers: { authorization } } as never);
    const opened = new Promise<void>((resolve) => socket.addEventListener("open", () => resolve(), { once: true }));
    const lost = new Promise<never>((_, reject) => socket.addEventListener("close", () => reject(new Stop("The connection to Pi Roam was lost.")), { once: true }));
    lost.catch(() => {});
    host.connect(webSocketLink(socket), { principal: { kind: "server" } as never }, BACKGROUND_CONTEXT);
    await within("Connecting", Promise.race([opened, lost]), signal, CONNECT_MS);
    await host.load([], BACKGROUND_CONTEXT);
    await work((each) => Promise.race([host.root((ctx) => each(ctx as Ctx), BACKGROUND_CONTEXT), lost]));
  } finally {
    // 401: it is gone already.
    const ended = await post("/_pi-roam/sign-out", { authorization }).then(({ ok, status }) => ok || status === 401, () => false);
    if (!ended) {
      process.exitCode ||= 1;
      warn(`Pi Roam didn't confirm the sign-out. ${LEFT_BEHIND}`);
    }
  }
}
const LEFT_BEHIND = "This script's sign-in may still be there. End it in Pi Roam: Your settings, Sign-ins, \"A browser\" last used just now, Sign out.";

/** To a terminal that may be closed by now. */
const tell = (print: (line: string) => void) => (line: string) => {
  try {
    print(line);
  } catch {}
};
const warn = tell((line) => console.error(line));

const ENDS = { SIGINT: 130, SIGTERM: 143, SIGHUP: 129 } as const;
if (import.meta.main) {
  const string = { type: "string" } as const;
  const { values: flags } = parseArgs({ options: { map: string, pair: { type: "string", multiple: true }, undo: { type: "boolean", default: false }, yes: { type: "boolean", default: false }, note: string, oppi: string, pi: string, dir: string, roam: string, help: { type: "boolean", short: "h" } } });
  if (flags.help || (!flags.pi && !flags.dir) || (!flags.undo && !flags.map && !flags.pair)) {
    console.log(HELP);
    process.exit(flags.help ? 0 : 2);
  }
  const halt = new AbortController();
  for (const [name, code] of Object.entries(ENDS))
    process.on(name, () => {
      if (halt.signal.aborted) return;
      process.exitCode = code;
      warn("Ending once what is under way is done and written down…");
      halt.abort();
    });
  try {
    const note = resolve(flags.note ?? join(homedir(), ".local/share/oppi-import/icons.jsonl"));
    const oppi = resolve(flags.oppi ?? (process.env.OPPI_DATA_DIR || join(homedir(), ".config/oppi")));
    const which = flags.dir ? ["--dir", resolve(flags.dir)] : ["--pi", flags.pi!];
    const files = filesIn(flags.undo ? { note } : { note, oppi, ...(flags.map ? { map: resolve(flags.map) } : {}) });
    await signedIn(flags.roam ?? "pi-roam", which, halt.signal, async (as) => {
      const job = { as, note, yes: flags.yes, say: tell((line) => console.log(line)), signal: halt.signal };
      await (flags.undo ? undo(job, files) : takeOver(job, files, flags.pair));
    });
  } catch (error) {
    process.exitCode ||= 1;
    warn(error instanceof Stop ? error.message : `It stopped: ${(error as Error).message}. Run it again: it goes on where it was.`);
  }
  // The link to Pi Roam would keep it alive.
  process.exit();
}
