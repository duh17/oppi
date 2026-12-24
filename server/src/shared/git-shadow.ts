/**
 * Reading a repository nobody vouches for. Git runs what a repository's configuration names:
 * filters, diff drivers, hooks, a file system monitor, and more in each release. So no read sees
 * that configuration. The repository is asked where it is and what it holds, as data
 * (`GIT_QUESTIONS`); a read (`gitRead`) then gets a Git folder of its own (`shadowPlan`): links to
 * the repository's branches, its objects and index, and a configuration of the settings in
 * `SETTINGS`, none of which names a program. An attribute may name a driver; none is defined there.
 *
 * Only what to run and what to put in the folder: the caller runs the one and makes the other.
 */
import { posix } from "node:path";

/** Asks nobody and writes no index; a version that isn't there stays away. */
const QUIET: Readonly<Record<string, string>> = {
  GIT_OPTIONAL_LOCKS: "0",
  GIT_NO_LAZY_FETCH: "1",
  GIT_ALLOW_PROTOCOL: "none",
  GIT_TERMINAL_PROMPT: "0",
  GIT_ASKPASS: "false",
  GIT_SSH_COMMAND: "false",
  GIT_PAGER: "cat",
  LC_ALL: "C",
};
const GIT = ["git", "--no-pager", "--no-optional-locks", "--literal-pathspecs"];

/** What the repository itself is asked, in its work tree: no file there is opened, no program run. */
export const GIT_QUESTIONS = {
  /** The top of the work tree. Fails outside a repository. */
  top: [...GIT, "rev-parse", "--show-toplevel"],
  /** Its own Git folder, then the one all its worktrees share. */
  folders: [...GIT, "rev-parse", "--absolute-git-dir", "--git-common-dir"],
  /** Fails with a detached HEAD. */
  branch: [...GIT, "symbolic-ref", "--quiet", "HEAD"],
  /** Fails before the first commit. */
  commit: [...GIT, "rev-parse", "--verify", "--quiet", "HEAD^{commit}"],
  settings: [...GIT, "config", "--null", "--list"],
  worktrees: [...GIT, "worktree", "list", "--porcelain"],
} as const;
export const GIT_QUESTION_ENV = QUIET;

const REVISION = "(?:HEAD|[0-9a-f]{4,64})\\^?";
/** The reads, by their words up to `--`; after that come only paths, taken literally. */
const READS: readonly RegExp[] = [
  "branch --show-current",
  `diff --no-ext-diff --no-color --unified=3 ${REVISION} ${REVISION}`,
  "diff-index (?:-M --numstat|-[MC] --name-status) -z HEAD",
  `diff-tree --no-commit-id -r (?:--numstat|--name-status|-C --name-status) -z ${REVISION}`,
  "grep --untracked -I -c -z -e ",
  `log -1 --format=[^ ]+(?: <%ae>)?(?: ${REVISION})?`,
  "log --branches HEAD --topo-order --decorate=full --skip=\\d+ --max-count=\\d+ --format=[^ ]+",
  "rev-list --left-right --count @\\{u\\}\\.\\.\\.HEAD",
  "rev-parse (?:--short HEAD|--git-dir|--verify --quiet HEAD)",
  `rev-parse --verify --quiet ${REVISION}(?:\\^\\{commit\\}|:.+)`,
  "show [0-9a-f]{40,64}\\^\\{blob\\}",
  "stash list",
  "status --porcelain (?:--branch --ahead-behind|-z)",
].map((words) => new RegExp(`^${words}$`, "s"));

/** Flags a read gets on top. `dirty` keeps Git out of submodules; a changed commit of one still shows. */
const ADDED: Readonly<Record<string, readonly string[]>> = {
  diff: ["--no-textconv", "--submodule=short", "--ignore-submodules=dirty"],
  "diff-index": ["--ignore-submodules=dirty"],
  "diff-tree": ["--ignore-submodules=dirty"],
  grep: ["--no-color"],
  status: ["--ignore-submodules=dirty"],
};
/** Reads that take revisions: what follows `--` can't be one. */
const CLOSED: ReadonlySet<string> = new Set(["diff-tree", "log", "rev-list", "show"]);
/**
 * Never the repository's: `symlinks = false` makes Git read through links. The others for a Git
 * before 2.32, which doesn't leave the owner's own configuration out.
 */
const FIXED = [
  "core.symlinks=true",
  "core.fsmonitor=false",
  "core.hooksPath=/dev/null",
  "log.showSignature=false",
].flatMap((each) => ["-c", each]);

/** The command line of a read; throws for `args` that are none of `READS`. */
export function gitRead(args: readonly string[]): string[] {
  const globals = ["--no-optional-locks", "--literal-pathspecs"];
  const own = args.slice(args.findIndex((arg) => !globals.includes(arg)));
  const end = own.indexOf("--");
  const words = end === -1 ? own : own.slice(0, end);
  if (!READS.some((read) => read.test(words.join(" ")))) {
    throw new Error(`Not a Git read: ${words[0]}`);
  }
  const [command = "", ...rest] = own;
  const closing = end === -1 && CLOSED.has(command) ? ["--"] : [];
  return [...GIT, ...FIXED, command, ...(ADDED[command] ?? []), ...rest, ...closing];
}

const YES_NO = /^(?:true|false|yes|no|on|off|0|1)$/i;
const NUMBER = /^\d{1,9}[kmg]?$/i;
const RENAMES = /^(?:true|false|yes|no|on|off|0|1|copy|copies)$/i;
const NAME = /^[\w.:+-]{1,60}$/;
/** A path or a pattern: Git reads the file as patterns, whatever it holds. */
const ANY = /^[^]*$/;
/** The settings a read gets, each with the values it may have. None names a program. */
const SETTINGS: ReadonlyMap<string, RegExp> = new Map([
  // How names, line ends and files are stored.
  ["core.filemode", YES_NO],
  ["core.ignorecase", YES_NO],
  ["core.precomposeunicode", YES_NO],
  ["core.trustctime", YES_NO],
  ["core.checkstat", /^(?:default|minimal)$/i],
  ["core.autocrlf", /^(?:true|false|yes|no|on|off|0|1|input)$/i],
  ["core.eol", /^(?:lf|crlf|native)$/i],
  ["core.bigfilethreshold", NUMBER],
  ["core.usereplacerefs", YES_NO],
  ["core.sparsecheckout", YES_NO],
  ["core.sparsecheckoutcone", YES_NO],
  ["index.sparse", YES_NO],
  ["sparse.expectfilesoutsideofpatterns", YES_NO],
  ["i18n.commitencoding", NAME],
  ["i18n.logoutputencoding", NAME],
  // What somebody chose to see.
  ["core.excludesfile", ANY],
  ["core.attributesfile", ANY],
  ["core.abbrev", /^(?:auto|no|false|off|\d{1,2})$/i],
  ["status.showuntrackedfiles", /^(?:true|false|yes|no|on|off|0|1|normal|all)$/i],
  ["status.renames", RENAMES],
  ["status.renamelimit", NUMBER],
  ["diff.renames", RENAMES],
  ["diff.renamelimit", NUMBER],
  ["diff.algorithm", /^(?:myers|default|minimal|patience|histogram)$/i],
  ["diff.indentheuristic", YES_NO],
  // Git ends in a fault at a pattern that begins with a slash.
  ["log.excludedecoration", /^[^/]/],
  ["log.showroot", YES_NO],
]);

const quoted = (value: string): string =>
  `"${value.replace(/[\\"]/g, "\\$&").replace(/\n/g, "\\n")}"`;

/** The configuration of a read's folder, from what the repository answered. */
function configurationOf(listing: string, branch: string): { text: string; tables: boolean } {
  const settings = listing.split("\0").flatMap((each): [string, string][] => {
    if (!each) return [];
    const end = each.indexOf("\n");
    // A name alone says yes.
    return [end === -1 ? [each, "true"] : [each.slice(0, end), each.slice(end + 1)]];
  });
  const last = (key: string): string | undefined =>
    settings.filter(([name]) => name === key).at(-1)?.[1];
  const format = last("extensions.objectformat") === "sha256" ? "sha256" : "sha1";
  const tables = last("extensions.refstorage") === "reftable";
  const lines = [
    "[core]\n\trepositoryformatversion = 1\n\tbare = false",
    `[extensions]\n\tobjectformat = ${format}${tables ? "\n\trefstorage = reftable" : ""}`,
  ];
  for (const [key, value] of settings) {
    const [section, name] = key.split(".");
    if (SETTINGS.get(key)?.test(value)) lines.push(`[${section}]\n\t${name} = ${quoted(value)}`);
  }
  // Where the current branch comes from, for ahead and behind.
  const remote = last(`branch.${branch}.remote`);
  const merge = last(`branch.${branch}.merge`);
  if (remote !== undefined && merge !== undefined) {
    lines.push(
      `[branch ${quoted(branch)}]\n\tremote = ${quoted(remote)}\n\tmerge = ${quoted(merge)}`,
    );
    for (const [key, value] of settings) {
      if (key !== `remote.${remote}.fetch`) continue;
      lines.push(`[remote ${quoted(remote)}]\n\tfetch = ${quoted(value)}`);
    }
  }
  return { text: `${lines.join("\n")}\n`, tables };
}

/** What each question printed, `""` for one that failed. */
export type GitAnswers = Readonly<Record<"folders" | "branch" | "commit" | "settings", string>>;

/** A read's Git folder. Names in it are relative; targets are full paths, which may not be there. */
export interface ShadowPlan {
  /** To make first, in order. */
  folders: string[];
  /** `after`: a file whose beginning (1 MB) comes first, if it is a plain file. */
  files: { name: string; text: string; after?: string }[];
  links: { name: string; target: string }[];
  /** Every file that begins so is linked under its own name (a split index's parts). */
  linkAll: string;
  /** The read's environment besides `GIT_DIR`, which is the folder; its cwd is the work tree. */
  env: Record<string, string>;
}

/** The folder for the reads of the repository whose work tree is `top`; null when it said too little. */
export function shadowPlan(top: string, answers: GitAnswers): ShadowPlan | null {
  const [own, common] = answers.folders.split("\n");
  if (!own || !common) return null;
  const shared = posix.resolve(top, common);
  const ref = answers.branch.trim();
  const commit = answers.commit.trim();
  if (!ref && !commit) return null;
  const { text, tables } = configurationOf(answers.settings, ref.replace(/^refs\/heads\//, ""));
  // With reftable a second checkout has its HEAD in a table of its own beside the shared one, so
  // its folder needs both, as the real one has them.
  const split = tables && own !== shared;
  const at = split ? "common/" : "";
  const head = tables ? "ref: refs/heads/.invalid" : ref ? `ref: ${ref}` : commit;
  return {
    folders: ["info", ...(split ? ["common", "common/info"] : [])],
    files: [
      { name: "HEAD", text: `${head}\n` },
      { name: `${at}config`, text },
      // The last word on every path: no filter, even one the owner defined for himself.
      { name: `${at}info/attributes`, text: "\n* -filter\n", after: `${shared}/info/attributes` },
      ...(split ? [{ name: "commondir", text: "common\n" }] : []),
    ],
    links: [
      ...["refs", "packed-refs", "reftable", "logs", "shallow", "info/exclude"].map((name) => ({
        name: at + name,
        target: `${shared}/${name}`,
      })),
      { name: "info/sparse-checkout", target: `${own}/info/sparse-checkout` },
      ...(split ? [{ name: "reftable", target: `${own}/reftable` }] : []),
    ],
    linkAll: `${own}/sharedindex.`,
    env: {
      ...QUIET,
      GIT_CONFIG_NOSYSTEM: "1",
      GIT_CONFIG_GLOBAL: "/dev/null",
      GIT_OBJECT_DIRECTORY: `${shared}/objects`,
      GIT_INDEX_FILE: `${own}/index`,
      GIT_WORK_TREE: top,
    },
  };
}
