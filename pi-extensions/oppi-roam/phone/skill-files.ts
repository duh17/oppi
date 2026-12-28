// The files beside a skill's SKILL.md, which the phone shows on a project's Settings (`project-settings.ts`): what the
// skill links to by a path of its own (`references/read-only.md`) opens as the skill itself does. The app asks what the
// path beside the document names, as for any full path (`named.ts`); where that says it is outside the folders, a skill
// the person sees listed for the project still has it. Files in that skill's folder alone, to read: a link out of it is
// refused, and so is what holds credentials.

import { type Ctx, isFullPath, lastName, parentPath, pathBelow, until, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import type { HttpRequest, HttpResponse } from "@earendil-works/pi-roam/v1/server";
import type { JsonRecord } from "../core/oppi.js";
import { BrowseFailure, CREDENTIAL_REFUSED, currentFile, failureResponse, type FileReadLimiter, type LocalMachine, NO_FOLDER_CODE, type OpenedRoot, openRoot, resolveTarget } from "./browse.ts";
import { hasHomeCredentialName } from "./credentials.ts";
import { isGone, refused } from "./follow.ts";
import { Late } from "./items.ts";
import { type Kind, NAMED_MAX, namedPath, namedPaths, readNamed, TOO_BIG } from "./named.ts";

/** The folders of the skills a person sees for agents of place `place`, and the machine they are on; undefined where there are none to see. */
export type SkillFolders = (ctx: Ctx, place: WorkspaceId) => Promise<{ readonly machine: string; readonly folders: readonly string[] } | undefined>;
type Local = { readonly local: LocalMachine; readonly skills: SkillFolders };

/** Where the skills of `place` are; undefined where there are none. */
async function skillsOf(ctx: Ctx, place: WorkspaceId, { skills }: Local) {
  const found = await skills(ctx, place).catch((error: unknown) => {
    // A list that takes too long says of no path that it is a skill's: the refusal stands.
    if (isGone(error) || refused(error) || error instanceof Late) return undefined;
    throw error;
  });
  return found?.folders.length ? { ...found, place } : undefined;
}
type Skills = Awaited<ReturnType<typeof skillsOf>>;

/** File or folder `path`, full, in the folder of one of `skills`; undefined for one in none. The caller releases it. */
async function inSkill(ctx: Ctx, skills: Skills, path: string, kind: "file" | "directory", { local }: Local) {
  // Of one in another, the nearest.
  const [folder] = (skills?.folders ?? []).filter((each) => pathBelow(each, path)?.length).toSorted((a, b) => b.length - a.length);
  if (skills === undefined || folder === undefined) return undefined;
  // "session": a file to read, which the app changes in no project.
  const opened = await openRoot(ctx, { kind: "session", workspace: skills.place, machine: skills.machine as OpenedRoot["root"]["machine"], folder }, local);
  try {
    // A link to a folder that holds the home folder, or to that itself, would open all of it.
    const home = await until(opened.files.home, () => true, ctx);
    if (home.kind !== "found" || pathBelow(opened.placedRoot, (await opened.files.info({ path: home.home }, ctx)).path) !== undefined) {
      opened.release();
      return undefined;
    }
    const target = await resolveTarget(opened, pathBelow(folder, path)!.join("/"), kind, ctx);
    if (hasHomeCredentialName(path) || hasHomeCredentialName(target.info.path)) throw new BrowseFailure(403, CREDENTIAL_REFUSED, "credential_file");
    if (target.info.size > NAMED_MAX) throw new BrowseFailure(413, TOO_BIG);
    return { opened, ...target };
  } catch (error) {
    opened.release();
    throw error;
  }
}

type Said = { readonly status?: number; readonly value?: JsonRecord };
const said = (answer: HttpResponse): Said => answer as unknown as Said;

/** `GET /workspaces/:workspace/named-path` as `namedPath` has it, and without a chat a full path in a skill's folder. */
export async function namedOrInSkill(request: HttpRequest, ctx: Ctx, place: WorkspaceId, own: Local): Promise<HttpResponse> {
  const answer = await namedPath(request, ctx, place, own.local);
  const path = request.query.get("path") ?? "";
  const { status = 200, value } = said(answer);
  // A place without a folder, as Global is, has skills too.
  const isOutside = value?.outside === true || (status === 404 && value?.code === NO_FOLDER_CODE);
  if (!isOutside || !isFullPath(path) || request.query.get("sessionId")) return answer;
  let skills: Skills;
  try {
    skills = await skillsOf(ctx, place, own);
    const file = await inSkill(ctx, skills, path, "file", own);
    file?.opened.release();
    return { kind: "json", value: (file ? { matches: [{ origin: "workspace", path, kind: "file" }] } : { matches: [], outside: true }) as never };
  } catch (error) {
    if (!(error instanceof BrowseFailure) || error.code !== undefined) return failureResponse(error);
    // Not there. A folder there, or a link that leads out of the skill's, is not opened here.
    if (error.status === 404 && !(await isFolder(ctx, skills, path, own))) return { kind: "json", value: { matches: [] } as never };
    if (error.status === 404 || error.status === 403) return { kind: "json", value: { matches: [], outside: true } as never };
    return failureResponse(error);
  }
}
const isFolder = (ctx: Ctx, skills: Skills, path: string, own: Local): Promise<boolean> =>
  inSkill(ctx, skills, path, "directory", own).then(
    (found) => (found?.opened.release(), found !== undefined),
    () => false,
  );

/** `POST /workspaces/:workspace/named-paths` as `namedPaths` has it, and the files a tap opens in a skill's folder (`namedOrInSkill`). */
export async function manyOrInSkill(request: HttpRequest, ctx: Ctx, place: WorkspaceId, own: Local): Promise<HttpResponse> {
  const body = ((await request.json().catch(() => null)) ?? {}) as JsonRecord;
  const answer = await namedPaths({ ...request, json: async () => body } as HttpRequest, ctx, place, own.local);
  const { status = 200, value } = said(answer);
  const asked = body.paths as readonly { readonly path: string }[];
  const isPlaceless = status === 404 && value?.code === NO_FOLDER_CODE;
  if (status !== 200 && !isPlaceless) return answer;
  const kinds = isPlaceless ? asked.map((): Kind => "none") : [...(value?.kinds as readonly Kind[])];
  // In a chat whoever has Use on the computer opens any file by its full path, and nobody else reaches a skill's.
  const missed = body.sessionId ? [] : asked.flatMap(({ path }, index) => (kinds[index] === "none" && isFullPath(path) ? [{ path, index }] : []));
  if (missed.length > 0) {
    const skills = await skillsOf(ctx, place, own).catch(() => undefined);
    await Promise.all(
      missed.map(async ({ path, index }) => {
        // What can't be opened stays as it was said.
        const file = await inSkill(ctx, skills, path, "file", own).catch(() => undefined);
        if (file) kinds[index] = "file";
        file?.opened.release();
      }),
    );
  }
  return { kind: "json", value: { kinds } as never };
}

/** `GET` and `HEAD` `/files/current` of a file with a full path: as `readNamed` has it for a chat's, or one in a skill's folder; undefined for any other. */
export async function readFull(request: HttpRequest, port: number, ctx: Ctx, own: Local, limiter?: FileReadLimiter): Promise<HttpResponse | undefined> {
  const { query } = request;
  const path = query.get("path") ?? "";
  const chat = query.get("origin") === "session" ? query.get("sessionId") : null;
  const place = query.get("origin") === "workspace" ? query.get("workspaceId") : null;
  if (!isFullPath(path) || (!chat && !place)) return undefined;
  if (chat) return readNamed(request, port, ctx, own.local, limiter);
  // A document's picture has the path beside the document: in the project it is the project's file.
  const asking = (asked: URLSearchParams) => ({ method: request.method, headers: request.headers, query: asked }) as HttpRequest;
  const answer = await namedOrInSkill(asking(new URLSearchParams({ path })), ctx, place as WorkspaceId, own);
  const { status, value } = said(answer);
  if (status !== undefined) return answer;
  const [match] = value?.matches as readonly JsonRecord[];
  if (match === undefined) return failureResponse(value?.outside ? new BrowseFailure(403, OUTSIDE_PROJECT) : new BrowseFailure(404, "File not found."));
  if (match.path === path) return inSkillFile(request, port, ctx, own, limiter);
  const inside = new URLSearchParams(query);
  inside.set("path", String(match.path));
  return currentFile(asking(inside), port, ctx, own.local, limiter);
}
export const OUTSIDE_PROJECT = "This file is on your computer, outside this project's folder.";

/** Reads the file, which must be in a skill's folder. */
const inSkillFile = (request: HttpRequest, port: number, ctx: Ctx, own: Local, limiter?: FileReadLimiter): Promise<HttpResponse> =>
  currentFile(request, port, ctx, own.local, limiter, async (_ctx, place, path) => {
    const file = await inSkill(ctx, await skillsOf(ctx, place as WorkspaceId, own), path, "file", own);
    if (file) return file;
    throw new BrowseFailure(403, OUTSIDE_PROJECT);
  });

/** The folder of the skill that `path` is the SKILL.md of; undefined for a skill that is one file, and for one whose folder holds `home`. */
export function skillFolder(path: string, home: string): string | undefined {
  const folder = parentPath(path);
  return folder !== undefined && lastName(path) === "SKILL.md" && pathBelow(folder, home) === undefined ? folder : undefined;
}
