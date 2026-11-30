import { execFile } from "node:child_process";

// A chat's processes, as the jobs view shows and signals them: the processes its jobs' shells
// started (`oppiHost().execPids`), and every process under them in the host's process table. The
// view reads this only while someone looks at it, and only for these processes: `ps` once for the
// table's pid and parent columns, then once more, with CPU, memory and start time, for the tree
// alone, and `lsof` (or Linux's `ss`) for the ports the tree listens on.

/** One process of a chat's tree. */
export interface ProcessInfo {
  pid: number;
  ppid: number;
  /**
   * When it started, as `ps` words it (`lstart`, to the second). With the pid, what tells it from a
   * process that later takes the same pid: a signal goes only to the process that was shown.
   */
  started: string;
  /** CPU, percent of one core, as `ps` averages it. */
  cpu: number;
  /** Resident memory, in bytes. */
  rss: number;
  command: string;
  /** TCP ports it listens on, ascending. */
  ports: ListeningPort[];
}

/**
 * Runs a read-only tool: its stdout, or undefined when the tool is missing or failed outright. A
 * nonzero exit still answers its output (`lsof` exits 1 when nothing listens).
 */
export type RunTool = (file: string, args: readonly string[]) => Promise<string | undefined>;

export const runTool: RunTool = (file, args) =>
  new Promise((resolve) => {
    execFile(
      file,
      [...args],
      // The C locale keeps `ps`'s decimal point and `lstart`'s English day and month names.
      { env: { ...process.env, LC_ALL: "C" }, timeout: 3_000, maxBuffer: 8 * 1024 * 1024 },
      (error, stdout) => {
        const code = (error as NodeJS.ErrnoException | null)?.code;
        resolve(error && (typeof code === "string" || error.killed) ? undefined : stdout);
      },
    );
  });

/** `ps -A -o pid= -o ppid=`: each process's parent, by pid. */
export function parseParents(text: string): Map<number, number> {
  const parents = new Map<number, number>();
  for (const line of text.split("\n")) {
    const [pid = Number.NaN, ppid = Number.NaN] = line.trim().split(/\s+/u).map(Number);
    if (Number.isInteger(pid) && Number.isInteger(ppid)) parents.set(pid, ppid);
  }
  return parents;
}

/**
 * `roots` that still run, then every process under them, each once, parents before children. A
 * process that left the tree (its parent died and it was handed to init) is not under a root.
 */
export function treePids(roots: readonly number[], parents: ReadonlyMap<number, number>): number[] {
  const children = new Map<number, number[]>();
  for (const [pid, ppid] of parents) children.set(ppid, [...(children.get(ppid) ?? []), pid]);
  const order = roots.filter((pid) => parents.has(pid));
  const seen = new Set(order);
  // `order` grows as it is walked: each process's children join it once.
  for (const pid of order)
    for (const child of children.get(pid) ?? [])
      if (!seen.has(child)) {
        seen.add(child);
        order.push(child);
      }
  return order;
}

/**
 * `ps -o pid= -o ppid= -o pcpu= -o rss= -o state= -o lstart= -o args=`: the tree's processes, no
 * ports yet. A zombie (state `Z`) has ended and waits only for its parent to reap it: it is left
 * out, as nothing is left to show or to signal.
 */
export function parseProcesses(text: string): ProcessInfo[] {
  const shown: ProcessInfo[] = [];
  for (const line of text.split("\n")) {
    // `lstart` is five words (`Sun Nov  9 22:04:53 2026`); the command, the rest of the line.
    const words = line.trim().split(/\s+/u);
    if (words.length < 11 || words[4]?.startsWith("Z")) continue;
    const [pid = Number.NaN, ppid = Number.NaN, cpu = 0, rss = 0] = words.slice(0, 4).map(Number);
    if (!Number.isInteger(pid) || !Number.isInteger(ppid)) continue;
    shown.push({
      pid,
      ppid,
      started: words.slice(5, 10).join(" "),
      cpu: Number.isFinite(cpu) ? cpu : 0,
      rss: Number.isFinite(rss) ? rss * 1024 : 0,
      command: words.slice(10).join(" "),
      ports: [],
    });
  }
  return shown;
}

/**
 * A TCP port a process listens on. `loopback`: every address it is bound to is this machine's
 * loopback (`127.0.0.1`, `::1`), so no other device reaches it; a port bound to all interfaces
 * (`*`, `0.0.0.0`, `::`) or to any other address is not.
 */
export interface ListeningPort {
  port: number;
  loopback: boolean;
}

/** Ports by pid, each port's `loopback` true while every bind seen so far is loopback. */
export type PortsByPid = Map<number, Map<number, boolean>>;

/** Whether a bind address is loopback: `127.0.0.0/8`, `::1`, or IPv4-mapped loopback. */
export function isLoopbackAddress(address: string): boolean {
  const host = address
    .replace(/^\[|\]$/gu, "")
    .replace(/%.*$/u, "")
    .toLowerCase();
  return (
    host === "localhost" ||
    host === "::1" ||
    /^127\.\d+\.\d+\.\d+$/u.test(host) ||
    /^::ffff:127\.\d+\.\d+\.\d+$/u.test(host)
  );
}

/** One `address:port` bind, as `lsof` and `ss` print it (`*:5173`, `[::1]:3000`), added for `pid`. */
function addBind(ports: PortsByPid, pid: number, bind: string): void {
  const colon = bind.lastIndexOf(":");
  const port = Number(bind.slice(colon + 1));
  if (colon < 0 || !Number.isInteger(port) || port <= 0 || port >= 65_536) return;
  const loopback = isLoopbackAddress(bind.slice(0, colon));
  const byPort = ports.get(pid) ?? new Map<number, boolean>();
  byPort.set(port, (byPort.get(port) ?? true) && loopback);
  ports.set(pid, byPort);
}

/** `lsof -nP -iTCP -sTCP:LISTEN -a -p <pids> -Fpn`: listening ports, by pid. */
export function parseLsofPorts(text: string): PortsByPid {
  const ports: PortsByPid = new Map();
  let pid: number | undefined;
  for (const line of text.split("\n")) {
    if (line.startsWith("p")) pid = Number(line.slice(1));
    else if (line.startsWith("n") && pid !== undefined) addBind(ports, pid, line.slice(1));
  }
  return ports;
}

/** `ss -Hltnp` (Linux without `lsof`): listening ports, by pid, for the processes it may name. */
export function parseSsPorts(text: string): PortsByPid {
  const ports: PortsByPid = new Map();
  for (const line of text.split("\n")) {
    const words = line.trim().split(/\s+/u);
    // State, Recv-Q, Send-Q, local address, peer address, then `users:(("node",pid=12,fd=3))`.
    const bind = words[3];
    if (bind === undefined) continue;
    for (const match of line.matchAll(/pid=(\d+)/gu)) addBind(ports, Number(match[1]), bind);
  }
  return ports;
}

/** The ports `pids` listen on, by pid; none when neither `lsof` nor `ss` answers. */
async function listeningPorts(pids: readonly number[], run: RunTool): Promise<PortsByPid> {
  const lsof = await run("lsof", [
    "-nP",
    "-iTCP",
    "-sTCP:LISTEN",
    "-a",
    "-p",
    pids.join(","),
    "-Fpn",
  ]);
  if (lsof !== undefined) return parseLsofPorts(lsof);
  if (process.platform !== "linux") return new Map();
  const ss = await run("ss", ["-Hltnp"]);
  return ss === undefined ? new Map() : parseSsPorts(ss);
}

/**
 * The processes under each job's roots now, by job, roots first. `ports` reads what they listen
 * on. A job whose roots no longer run has none; without `ps`, no job has any.
 */
export async function readTrees(
  rootsByJob: ReadonlyMap<string, readonly number[]>,
  options: { ports: boolean; run?: RunTool },
): Promise<Map<string, ProcessInfo[]>> {
  const run = options.run ?? runTool;
  const trees = new Map<string, ProcessInfo[]>();
  const roots = [...rootsByJob.values()].flat();
  if (roots.length === 0) return trees;
  const table = await run("ps", ["-A", "-o", "pid=", "-o", "ppid="]);
  if (table === undefined) return trees;
  const parents = parseParents(table);
  const pidsByJob = new Map([...rootsByJob].map(([job, pids]) => [job, treePids(pids, parents)]));
  const all = [...new Set([...pidsByJob.values()].flat())];
  if (all.length === 0) return trees;
  const fields = ["pid=", "ppid=", "pcpu=", "rss=", "state=", "lstart=", "args="].flatMap((f) => [
    "-o",
    f,
  ]);
  const detail = await run("ps", [...fields, "-p", all.join(",")]);
  if (detail === undefined) return trees;
  const byPid = new Map(parseProcesses(detail).map((info) => [info.pid, info]));
  if (options.ports)
    for (const [pid, ports] of await listeningPorts(all, run)) {
      const info = byPid.get(pid);
      if (info)
        info.ports = [...ports]
          .map(([port, loopback]) => ({ port, loopback }))
          .sort((a, b) => a.port - b.port);
    }
  for (const [job, pids] of pidsByJob)
    trees.set(
      job,
      pids.flatMap((pid) => byPid.get(pid) ?? []),
    );
  return trees;
}

/** `pid` and every process under it in `tree`, parents first. */
function subtree(tree: readonly ProcessInfo[], pid: number): ProcessInfo[] {
  const parents = new Map(tree.map((info) => [info.pid, info.ppid]));
  const pids = new Set(treePids([pid], parents));
  return tree.filter((info) => pids.has(info.pid));
}

/** A process as a page showed it: its pid and when it started. */
export interface ShownProcess {
  pid: number;
  started: string;
}

/**
 * Signals a job's processes, checked at the moment it acts against a fresh read of the tree under
 * `roots`: `target` and everything under it, or with no target the whole tree. A target that is
 * no longer in the tree, or whose pid now names a process that started at another time (the pid
 * was reused), is refused, and nothing is signalled. `before` runs between the check and the
 * signals. Answers how many processes were signalled, or `refused`.
 */
export async function signalTree(
  roots: readonly number[],
  target: ShownProcess | undefined,
  signal: "SIGTERM" | "SIGKILL",
  options: {
    before?: (hit: { root: boolean }) => Promise<void>;
    run?: RunTool;
    kill?: (pid: number, signal: NodeJS.Signals) => void;
  } = {},
): Promise<number | "refused"> {
  const tree = (await readTrees(new Map([["job", roots]]), { ports: false, run: options.run })).get(
    "job",
  );
  if (!tree || tree.length === 0) return "refused";
  let hit = tree;
  if (target) {
    const found = tree.find((info) => info.pid === target.pid);
    if (!found || found.started !== target.started) return "refused";
    hit = subtree(tree, found.pid);
  }
  await options.before?.({ root: hit.some((info) => roots.includes(info.pid)) });
  const kill = options.kill ?? ((pid, sent) => process.kill(pid, sent));
  let sent = 0;
  for (const info of hit) {
    try {
      kill(info.pid, signal);
      sent++;
    } catch {
      // It ended between the read and the signal.
    }
  }
  return sent;
}
