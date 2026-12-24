// Git on the machine a folder is on, over Roam's connection to it, for reading a repository nobody vouches for. What is
// asked, what a read may be and what its Git folder holds is Oppi's (`server/src/shared/git-shadow.ts`), so that no read sees the
// repository's own configuration. Here the folder is made there, for one command at a time, as the connection may break.

import { BACKGROUND_CONTEXT, type Context, uuidv7, withCancel } from "@earendil-works/pi-roam/v1";
import type { ExecutionEnv } from "@earendil-works/pi-roam/v1/server";
import { GIT_QUESTION_ENV, GIT_QUESTIONS, gitRead, type RemoteGit, type ShadowPlan, shadowPlan } from "../core/oppi.js";
import { BrowseFailure } from "./browse.ts";

export const TOO_SLOW = "Git is taking too long on this computer. Try again.";
export const UNREADABLE = "Git couldn't read this folder.";
export const UNREACHABLE = "This computer isn't reachable right now.";

/** Characters of text one command may answer; bytes name their own bound. */
const TEXT_MAX = 16 * 1024 * 1024;
const STDERR_MAX = 4 * 1024;

/** A commit as a request may name it. It never begins with a dash, so Git never takes it for an option. */
export const COMMIT = /^[0-9a-f]{4,64}$/;

/**
 * Makes the read's Git folder, runs the read, takes the folder away. A fixed text: what differs comes as arguments (the
 * folder's name, `text` or `bytes`, the plan's entries, `--`, the command). Roam gives output as text, which bytes don't
 * survive: they come as base64, the exit code beside them.
 */
const SHADOW = `
umask 077
dir="\${TMPDIR:-/tmp}/oppi-git.$1"
how=$2
shift 2
mkdir "$dir" || exit 125
trap 'rm -rf "$dir"' EXIT
trap 'exit 143' HUP INT TERM
while [ "$1" != -- ]; do
  case $1 in
    folder) mkdir "$dir/$2" ;;
    file) { [ ! -f "$3" ] || head -c 1048576 "$3"; printf '%s' "$4"; } > "$dir/$2" ;;
    link) ln -s "$3" "$dir/$2" ;;
    all) for part in "$3"*; do [ ! -e "$part" ] || ln -s "$part" "$dir"; done ;;
  esac || exit 125
  shift 4
done
shift
export GIT_DIR="$dir"
if [ "$how" = bytes ]; then { "$@"; echo "exit $?" >&2; } | base64; else "$@"; fi
`;
/** `plan` as `SHADOW` takes it, four words an entry. */
const entriesOf = ({ folders, files, links, linkAll }: ShadowPlan): string[] => [
  ...folders.flatMap((name) => ["folder", name, "", ""]),
  ...files.flatMap(({ name, text, after = "" }) => ["file", name, after, text]),
  ...links.flatMap(({ name, target }) => ["link", name, target, ""]),
  ...["all", "", linkAll, ""],
];

/** Takes away the folder of a read that was killed, which its own trap doesn't outlive. */
const SWEEP = 'rm -rf "${TMPDIR:-/tmp}/oppi-git.$1"';
/** And those older than a day, which a crash or a lost connection left. Run at the first use of a machine. */
const SWEEP_OLD = 'find "${TMPDIR:-/tmp}/." -maxdepth 1 -type d -name "oppi-git.*" -user "$(id -u)" -mtime +0 -exec rm -rf {} +';
const swept = new Set<string>();

const failure = (words: string, code: unknown) => Object.assign(new Error(words), { code });

type Ran = { readonly exit: number; readonly out: string; readonly stderr: string; readonly over: boolean };
/** Runs `command` in `cwd`, its output kept to `most` characters. */
type Run = (command: readonly string[], cwd: string, env: Record<string, string>, most: number) => Promise<Ran>;

const runsOn =
  (env: ExecutionEnv, limited: Context, seconds: number): Run =>
  async (command, cwd, settings, most) => {
    const run = withCancel(limited);
    const parts: string[] = [];
    let length = 0;
    let stderr = "";
    const result = await env.exec(
      command,
      {
        cwd,
        timeout: seconds,
        env: settings,
        onOutput: (text, _context, { stream }) => {
          if (stream === "stderr") {
            stderr = (stderr + text).slice(-STDERR_MAX);
            return;
          }
          if (length > most) return;
          parts.push(text);
          length += text.length;
          if (length > most) run.cancel(new Error("git: too much output"));
        },
      },
      run.context,
    );
    if (length > most) return { exit: 0, out: parts.join(""), stderr, over: true };
    limited.abortSignal?.throwIfAborted();
    if (!result.ok) {
      const { code } = result.error;
      throw new BrowseFailure(503, code === "timeout" ? TOO_SLOW : code === "spawn_error" ? "Git isn't installed on this computer." : UNREACHABLE);
    }
    return { exit: result.value.exitCode, out: parts.join(""), stderr, over: false };
  };

export type OpenGit = {
  /** The top of the work tree, as Git says it. */
  readonly top: string;
  readonly run: RemoteGit["run"];
  /** `git worktree list --porcelain`. */
  readonly worktrees: () => Promise<string>;
};

/** Git for the repository `folder` on `machine` is in; undefined when it is in none. */
export async function openGit(env: ExecutionEnv, machine: string, folder: string, limited: Context, seconds: number): Promise<OpenGit | undefined> {
  const run = runsOn(env, limited, seconds);
  const sweep = (...script: string[]) => void runsOn(env, BACKGROUND_CONTEXT, seconds)(["/bin/sh", "-c", ...script], folder, {}, 0).catch(() => {});
  if (!swept.has(machine)) {
    swept.add(machine);
    sweep(SWEEP_OLD);
  }
  const ask = async (question: keyof typeof GIT_QUESTIONS) => {
    const answer = await run(GIT_QUESTIONS[question], folder, GIT_QUESTION_ENV, TEXT_MAX);
    if (answer.over) throw new BrowseFailure(503, UNREADABLE);
    return answer;
  };
  const top = await ask("top");
  if (top.exit !== 0) {
    if (/not a git repository|must be run in a work tree/.test(top.stderr)) return undefined;
    throw new BrowseFailure(503, UNREADABLE);
  }
  const root = top.out.replace(/\n$/, "");
  const [folders, branch, commit, settings] = await Promise.all(
    (["folders", "branch", "commit", "settings"] as const).map(async (question) => {
      const { exit, out } = await ask(question);
      return exit === 0 ? out : "";
    }),
  ) as [string, string, string, string];
  const plan = settings === "" ? null : shadowPlan(root, { folders, branch, commit, settings });
  if (plan === null) throw new BrowseFailure(503, UNREADABLE);

  return {
    top: root,
    worktrees: async () => (await ask("worktrees")).out,
    run: async (cwd, args, { maxBuffer, encoding }) => {
      const read = gitRead(args);
      const bytes = encoding === "buffer";
      const most = maxBuffer ?? TEXT_MAX;
      const name = uuidv7();
      const command = ["/bin/sh", "-c", SHADOW, "sh", name, bytes ? "bytes" : "text", ...entriesOf(plan), "--", ...read];
      let ran: Ran | undefined;
      try {
        ran = await run(command, cwd, plan.env, bytes ? Math.ceil(most * 1.4) : most);
      } finally {
        if (ran === undefined || ran.over) sweep(SWEEP, "sh", name);
      }
      const { exit, out, stderr, over } = ran;
      const stdout = bytes ? Buffer.from(out, "base64") : out;
      if (over || stdout.length > most) {
        if (maxBuffer === undefined) throw new BrowseFailure(413, "There is too much here to show. Open it in Pi Roam on your computer.");
        return { error: failure("git: too much output", "ERR_CHILD_PROCESS_STDIO_MAXBUFFER"), stdout: stdout.slice(0, most), stderr };
      }
      const code = bytes ? Number(/exit (\d+)\s*$/.exec(stderr)?.[1] ?? 125) : exit;
      if (code === 0) return { error: null, stdout, stderr };
      // Oppi's reads take a failed status for a clean tree, and a version they can't read for a file that wasn't there.
      if (code === 125 || args.includes("status")) throw new BrowseFailure(503, UNREADABLE);
      if (args[0] === "show" && !/expected blob type/.test(stderr)) throw new BrowseFailure(503, "This version of the file isn't on this computer.");
      return { error: failure(`git: exit ${code}`, code), stdout, stderr };
    },
  };
}
