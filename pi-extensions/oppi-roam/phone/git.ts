// Git of a project's or a chat's folder, read only: Oppi's own reads (`server/src/shared/git-*.ts`), so the app's Git screens show
// what an Oppi server shows them. Git runs on the folder's machine, over Roam's connection to it, as Roam's own version
// control does and only where that lets the person: Use on the machine, or Read with the repository inside the place's
// folders. Roam is asked before anything runs and again before the answer goes out. Files are read as `browse.ts` reads
// them, and credentials are refused as there.

import {
  appendedPath,
  awaitWithContext,
  type Context,
  type Ctx,
  type PiRoamPrincipal,
  withAbortSignal,
  type WorkspaceId,
} from "@earendil-works/pi-roam/v1";
import { callerOfPrincipal, type HttpRequest, type HttpResponse, placedFolder } from "@earendil-works/pi-roam/v1/server";
import { type MachineHost, reachMachine } from "@earendil-works/pi-roam/v1/server/environments";
import { inFolders, placeReachNow } from "@earendil-works/pi-roam/v1/server/files";
import {
  buildWorkspaceReviewDiff,
  type FileDiff,
  fileType,
  getCommitDetail,
  getCommitFileDiff,
  getCommitGraph,
  getGitStatus,
  getWorkspaceGitSummary,
  HttpStatusError,
  type JsonRecord,
  parseNameStatus,
  parseWorktreePorcelain,
  type RemoteGit,
  requestedGitBlob,
} from "../core/oppi.js";
import {
  BrowseFailure,
  type Computers,
  CREDENTIAL_REFUSED,
  errorResponse,
  failureResponse,
  FileReadLimiter,
  NO_FOLDER_CODE,
  openRoot,
  parseSafeRelativePath,
  readWorkingFile,
  resolveProjectRoot,
  resolveSessionRoot,
} from "./browse.ts";
import { PRIVATE_KEY } from "./credentials.ts";
import { COMMIT, openGit, TOO_SLOW, UNREACHABLE, UNREADABLE } from "./git-run.ts";

/** How long one request may take, waiting for its turn included, and how many read one machine at once. */
const GIT_SECONDS = 15;
const GIT_AT_ONCE = 2;
const GRAPH_MAX = 500;
/** The largest old version of a file shown, as on an Oppi server. */
const BLOB_MAX = 50 * 1024 * 1024;

const NOT_ALLOWED = "You don't have permission to view files here.";
const NO_COMMIT = "This commit isn't in this folder's repository.";

/** A folder that is a repository's own, and Git there. */
type Repository = {
  readonly folder: string;
  readonly git: RemoteGit;
  readonly isRefused: (path: string) => boolean;
  /** The checkouts of the repository this person may know of. */
  readonly worktrees: () => Promise<ReturnType<typeof parseWorktreePorcelain>>;
};
type Asked = { readonly request: HttpRequest; readonly place: WorkspaceId; readonly ctx: Ctx; readonly limited: Context };

const refusedCredential = () => new BrowseFailure(403, CREDENTIAL_REFUSED, "credential_file");

/** The folder a request is about: where the chat it names works, else the project's own; undefined when none is chosen. */
async function folderOf({ request, place, ctx }: Asked) {
  const worktree = request.query.get("worktreeId")?.trim();
  if (worktree && worktree !== "main") throw new BrowseFailure(404, "Worktree not found");
  const chat = request.query.get("selectedSessionId")?.trim();
  return (chat ? resolveSessionRoot(ctx, chat) : resolveProjectRoot(ctx, place)).catch((error: unknown) => {
    if (error instanceof BrowseFailure && error.code === NO_FOLDER_CODE) return undefined;
    throw error;
  });
}
type Folder = NonNullable<Awaited<ReturnType<typeof folderOf>>>;

/**
 * Which paths of the folder's machine the person reaches now, by the rule Roam's own version control goes by: all of them
 * with Use, those inside the place's folders with Read.
 */
async function reachOf({ things }: Computers, { workspace, machine }: Folder, ctx: Ctx): Promise<(path: string) => boolean> {
  const caller = callerOfPrincipal(ctx.principal as PiRoamPrincipal);
  const reach = await placeReachNow(things, { workspace, machine }, caller, ctx as Ctx<PiRoamPrincipal>);
  if (caller.kind !== "person" || reach.kind === "none") throw new BrowseFailure(403, NOT_ALLOWED);
  return (path) => reach.kind === "use" || inFolders(reach.folders, path);
}

/** Asked again before an answer goes out: the request still means `folder`, and the person still reaches it. */
async function stillAllowed(host: Computers, folder: Folder, repository: Repository | undefined, asked: Asked): Promise<void> {
  const now = await folderOf(asked);
  if (now?.machine !== folder.machine || now.folder !== folder.folder) throw new BrowseFailure(409, "The folder has changed. Open Git again.");
  const reaches = await reachOf(host, folder, asked.ctx);
  if (repository && !reaches(repository.folder)) throw new BrowseFailure(403, NOT_ALLOWED);
}

/** The repository `folder` is the root of; undefined when it is none's, as on an Oppi server. */
async function openRepository(host: Computers, folder: Folder, asked: Asked): Promise<Repository | undefined> {
  const { ctx, limited, request, place } = asked;
  const reaches = await reachOf(host, folder, ctx);
  const { placedRoot, isRefused, release } = await openRoot(ctx, folder, host.local());
  release();
  let machine: MachineHost | undefined;
  try {
    machine = await reachMachine(host.things, host.machines(), folder.workspace, folder.machine, limited);
  } catch {
    limited.abortSignal?.throwIfAborted();
  }
  if (machine === undefined) throw new BrowseFailure(503, UNREACHABLE);
  if (machine.platform === "windows") throw new BrowseFailure(503, "Git on a Windows computer can't be shown here yet.");
  const git = await openGit(machine.env, folder.machine, placedRoot, limited, GIT_SECONDS);
  if (git === undefined) return undefined;
  const root = await placedFolder(machine.env, git.top, limited);
  if (!root.ok) throw new BrowseFailure(503, UNREADABLE);
  if (!reaches(root.value)) throw new BrowseFailure(403, NOT_ALLOWED);
  // Of a repository further up, paths and changes would be other folders'.
  if (root.value !== placedRoot) return undefined;
  const chat = request.query.get("selectedSessionId")?.trim();
  const origin: Record<string, string> = chat ? { origin: "session", sessionId: chat } : { origin: "workspace", workspaceId: place };
  return {
    folder: placedRoot,
    git: {
      kind: "remote",
      machine: folder.machine,
      run: git.run,
      read: (path, maxBytes) => readWorkingFile({ ...origin, path }, maxBytes, host.port(), ctx, host.local()),
    },
    worktrees: async () => parseWorktreePorcelain(await git.worktrees()).filter(({ path }) => reaches(path)),
    isRefused: (path) => {
      const full = appendedPath(placedRoot, path);
      return full === undefined || isRefused(full);
    },
  };
}

/**
 * The file a request names, unless it holds credentials, or did under the name `revision` (or no commit yet) took it from.
 * `previous`: that name, for the diff to show, so that it shows no other than the one checked here.
 */
async function fileIn({ folder, git, isRefused }: Repository, { query }: HttpRequest, revision?: string): Promise<{ path: string; previous: string | null }> {
  const parsed = parseSafeRelativePath(query.get("path") ?? "", { allowEmpty: false });
  if (!parsed.ok) throw new BrowseFailure(parsed.status, parsed.error);
  const path = parsed.normalized;
  // Oppi's reads trim a name: they would open another file than the one checked here.
  if (path !== path.trim()) throw new BrowseFailure(400, "A file whose name begins or ends with a space can't be shown here.");
  if (isRefused(path)) throw refusedCredential();
  const names = revision === undefined
    ? await git.run(folder, ["diff-index", "-C", "--name-status", "-z", "HEAD"], {})
    : await git.run(folder, ["diff-tree", "--no-commit-id", "-r", "-C", "--name-status", "-z", revision], {});
  const { status = "", previous: from } = parseNameStatus(String(names.stdout)).find((each) => each.path === path) ?? {};
  if (from !== undefined && isRefused(from)) throw refusedCredential();
  return { path, previous: from !== undefined && status.startsWith("R") ? from : null };
}

/** `diff`, unless a side of it is a private key. */
export function shown(diff: FileDiff): FileDiff {
  if (PRIVATE_KEY.test(diff.currentText) || diff.hunks.some(({ lines }) => lines.some(({ text }) => PRIVATE_KEY.test(text)))) throw refusedCredential();
  return diff;
}

const shaOf = ({ params }: HttpRequest): string => {
  const sha = (params.sha ?? "").toLowerCase();
  if (!COMMIT.test(sha)) throw new BrowseFailure(404, NO_COMMIT);
  return sha;
};

const countIn = ({ query }: HttpRequest, name: string, least: number, most: number, usual: number) =>
  Math.min(most, Math.max(least, Number.parseInt(query.get(name) ?? "", 10) || usual));

type Answer = { readonly none?: JsonRecord; readonly of: (repository: Repository, request: HttpRequest) => Promise<JsonRecord | HttpResponse> };

/** The app's Git routes, by their path after `/workspaces/:workspace/git/`. `none`: the answer for a folder without Git. */
const ANSWERS: Readonly<Record<string, Answer>> = {
  status: {
    none: {
      isGitRepo: false, branch: null, headSha: null, ahead: null, behind: null, dirtyCount: 0, untrackedCount: 0, stagedCount: 0, files: [], totalFiles: 0,
      addedLines: 0, removedLines: 0, stashCount: 0, lastCommitMessage: null, lastCommitDate: null, recentCommits: [],
    },
    of: ({ folder, git }) => getGitStatus(folder, git),
  },
  summary: {
    none: { isGitRepo: false, changedCount: 0, ahead: null, behind: null },
    of: async ({ folder, git }) => {
      const summary = await getWorkspaceGitSummary(folder, git);
      if (summary === undefined) throw new BrowseFailure(503, UNREADABLE);
      return summary;
    },
  },
  graph: {
    none: { commits: [], hasMore: false },
    of: async ({ folder, git, worktrees: checkouts }, request) => {
      const offset = countIn(request, "offset", 0, Number.MAX_SAFE_INTEGER, 0);
      const page = await getCommitGraph(folder, git, offset, countIn(request, "limit", 1, GRAPH_MAX, 50));
      if (offset > 0) return page;
      const worktrees = (await checkouts()).map(({ path, branch, headSha }) => {
        const isMain = path === folder;
        const id = isMain ? "main" : path;
        return { id, name: branch ?? path.slice(path.lastIndexOf("/") + 1), path, branch, headSha: headSha?.slice(0, 12) ?? null, isMain, isGitRepo: true };
      });
      return { ...page, worktrees };
    },
  },
  diff: {
    of: async (repository, request) =>
      shown(
        await buildWorkspaceReviewDiff({
          workspaceId: request.params.workspace ?? "",
          workspaceRoot: repository.folder,
          trust: repository.git,
          ...(await fileIn(repository, request)),
        }),
      ),
  },
  "commits/:sha": {
    of: ({ folder, git }, request) =>
      getCommitDetail(folder, git, shaOf(request)).catch((error: unknown) => {
        throw error instanceof BrowseFailure ? error : new BrowseFailure(404, NO_COMMIT);
      }),
  },
  "commits/:sha/diff": {
    of: async (repository, request) => {
      const sha = shaOf(request);
      const { path } = await fileIn(repository, request, sha);
      return shown(await getCommitFileDiff(repository.folder, repository.git, sha, path, request.params.workspace ?? ""));
    },
  },
  blob: {
    of: async (repository, request) => {
      if (request.query.has("pageRoot")) throw new BrowseFailure(403, "Outside the page's folder", "page_folder");
      const revision = request.query.get("rev") ?? "";
      const [, commit = "", parent = ""] = /^(HEAD|[0-9a-f]{4,64})(\^?)$/.exec(revision) ?? [];
      if (commit === "") throw new BrowseFailure(404, NO_COMMIT);
      const { path } = await fileIn(repository, request, commit + parent);
      const bytes = await requestedGitBlob({ trust: repository.git, cwd: repository.folder, revision, path, blobOnly: true }, BLOB_MAX);
      if (PRIVATE_KEY.test(bytes.toString("latin1", 0, 128))) throw refusedCredential();
      return {
        kind: "bytes",
        mime: fileType(path),
        size: bytes.length,
        inline: true,
        ranges: true,
        headers: { "Cache-Control": "private, no-cache" },
        read: async (offset, length) => bytes.subarray(offset, offset + length),
      };
    },
  },
};

/** Git for the phones: `routes` answers each path, `end` stops what runs for a sign-in that has ended. */
export function gitFor(host: Computers, seconds = GIT_SECONDS) {
  const turns = new FileReadLimiter(GIT_AT_ONCE);
  const running = new Map<string, Set<AbortController>>();
  const signInOf = (ctx: Ctx) => (ctx.principal as { signIn?: string }).signIn ?? "";

  const answer = async ({ none, of }: Answer, asked: Asked): Promise<JsonRecord | HttpResponse> => {
    const { ctx, limited, request } = asked;
    const folder = await folderOf(asked);
    const release = folder && (await turns.acquire(folder.machine, limited.abortSignal));
    try {
      const repository = folder && (await openRepository(host, folder, asked));
      const value = repository ? await of(repository, request) : none;
      if (folder) await stillAllowed(host, folder, repository, asked);
      if (!(await host.signedIn(ctx))) throw new BrowseFailure(401, "Unauthorized");
      if (value === undefined) throw new BrowseFailure(404, "This folder is not a Git repository.");
      return value;
    } finally {
      release?.();
    }
  };

  const route = (each: Answer) => async (request: HttpRequest, place: WorkspaceId, ctx: Ctx): Promise<HttpResponse> => {
    const stop = new AbortController();
    const limit = AbortSignal.timeout(seconds * 1000);
    const limited = withAbortSignal(AbortSignal.any([limit, stop.signal]), ctx);
    const signIn = signInOf(ctx);
    const mine = running.get(signIn) ?? new Set();
    running.set(signIn, mine.add(stop));
    try {
      const value = await awaitWithContext(answer(each, { request, place, ctx, limited }), limited);
      return typeof value.kind === "string" ? (value as HttpResponse) : { kind: "json", status: 200, value: value as never };
    } catch (error) {
      if (stop.signal.aborted) return errorResponse(401, "Unauthorized");
      if (limit.aborted) return errorResponse(503, TOO_SLOW);
      return error instanceof HttpStatusError ? errorResponse(error.status, error.message) : failureResponse(error);
    } finally {
      mine.delete(stop);
      if (mine.size === 0) running.delete(signIn);
    }
  };

  return {
    routes: Object.entries(ANSWERS).map(([path, each]) => [path, route(each)] as const),
    end: (signIn: string) => {
      for (const stop of running.get(signIn) ?? []) stop.abort(new Error("The sign-in has ended."));
    },
  };
}
