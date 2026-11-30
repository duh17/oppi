import { describe, expect, it } from "vitest";
import {
  parseLsofPorts,
  parseProcesses,
  parseSsPorts,
  readTrees,
  signalTree,
  type RunTool,
} from "../plugins/background-jobs/processes.js";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { jobsView, portRow, runnerKey, runningJobs } from "../plugins/background-jobs/view.js";

// The jobs view's process tree: what it lists and what Stop and Kill may signal. `ps` and `lsof`
// answer from canned tables here, so a pid can be reused between two reads.

/** `ps -A -o pid= -o ppid=`: launchd, the server, two job shells and their children, an outsider. */
const TABLE = `
    1     0
  500     1
  601   500
  602   601
  603   602
  700   500
  900     1
  901   900
`;

const START = "Sun Nov 29 22:04:53 2026";

function detail(rows: ReadonlyArray<[number, number, string]>): string {
  return rows
    .map(([pid, ppid, started]) => `${pid} ${ppid} 1.5 2048 Ss ${started} /bin/cmd ${pid} --flag`)
    .join("\n");
}

/** Answers `ps` and `lsof` from tables; records what each call asked for. */
function tools(options: {
  table?: string;
  started?: (pid: number) => string;
  lsof?: string | undefined;
}): { run: RunTool; asked: string[][] } {
  const asked: string[][] = [];
  const run: RunTool = async (file, args) => {
    asked.push([file, ...args]);
    if (file === "ps" && args[0] === "-A") return options.table ?? TABLE;
    if (file === "ps") {
      const pids = args.at(-1)!.split(",").map(Number);
      const parents = new Map(
        (options.table ?? TABLE)
          .trim()
          .split("\n")
          .map((line) => line.trim().split(/\s+/u).map(Number) as [number, number]),
      );
      return detail(
        pids.map((pid) => [pid, parents.get(pid)!, options.started?.(pid) ?? START] as const),
      );
    }
    if (file === "lsof") return "lsof" in options ? options.lsof : "";
    return undefined;
  };
  return { run, asked };
}

describe("a chat's process tree", () => {
  it("lists a job's roots and what they started, and never a process outside them", async () => {
    const { run, asked } = tools({
      lsof: "p603\nf20\nn*:5173\np603\nf21\nn[::1]:5173\np700\nn127.0.0.1:8080\n",
    });
    const trees = await readTrees(
      new Map([
        ["bash-1", [601]],
        ["bash-2", [700]],
      ]),
      { ports: true, run },
    );
    expect(trees.get("bash-1")!.map((info) => [info.pid, info.ports])).toEqual([
      [601, []],
      [602, []],
      // Bound to every interface and to `::1`: other devices reach it.
      [603, [{ port: 5173, loopback: false }]],
    ]);
    expect(trees.get("bash-2")!.map((info) => [info.pid, info.ports])).toEqual([
      [700, [{ port: 8080, loopback: true }]],
    ]);
    // Usage and ports are read for the tree alone: the server, the outsider and its child are
    // never asked about.
    const detailPids = asked.find((call) => call[0] === "ps" && call[1] !== "-A")!.at(-1);
    expect(detailPids!.split(",").map(Number).sort()).toEqual([601, 602, 603, 700]);
    expect(asked.find((call) => call[0] === "lsof")).toContain("601,602,603,700");
  });

  it("drops a root that no longer runs", async () => {
    const { run } = tools({});
    const trees = await readTrees(new Map([["bash-1", [4242]]]), { ports: true, run });
    expect(trees.get("bash-1") ?? []).toEqual([]);
  });

  it("shows no ports, and no error, when lsof is missing", async () => {
    const { run } = tools({ lsof: undefined });
    const trees = await readTrees(new Map([["bash-1", [601]]]), { ports: true, run });
    expect(trees.get("bash-1")!.every((info) => info.ports.length === 0)).toBe(true);
  });
});

describe("Stop and Kill", () => {
  it("Stop signals every process of the job and nothing else", async () => {
    const { run } = tools({});
    const killed: Array<[number, string]> = [];
    const sent = await signalTree([601], undefined, "SIGTERM", {
      run,
      kill: (pid, signal) => killed.push([pid, signal]),
    });
    expect(sent).toBe(3);
    expect(killed).toEqual([
      [601, "SIGTERM"],
      [602, "SIGTERM"],
      [603, "SIGTERM"],
    ]);
  });

  it("Kill signals the process the page showed and what it started", async () => {
    const { run } = tools({});
    const killed: number[] = [];
    let root: boolean | undefined;
    const sent = await signalTree([601], { pid: 602, started: START }, "SIGKILL", {
      run,
      kill: (pid) => killed.push(pid),
      before: async (hit) => {
        root = hit.root;
      },
    });
    expect(sent).toBe(2);
    expect(killed).toEqual([602, 603]);
    // Not the job's own process: the job is left to end, or not, on its own.
    expect(root).toBe(false);
  });

  it("refuses a pid outside the chat's tree", async () => {
    const { run } = tools({});
    const killed: number[] = [];
    const before: unknown[] = [];
    expect(
      await signalTree([601], { pid: 901, started: START }, "SIGKILL", {
        run,
        kill: (pid) => killed.push(pid),
        before: async (hit) => void before.push(hit),
      }),
    ).toBe("refused");
    expect(killed).toEqual([]);
    expect(before).toEqual([]);
  });

  it("refuses a pid another program took since the page was drawn", async () => {
    // pid 603 ended and a new process got its number, under the same parent: it started later.
    const { run } = tools({
      started: (pid) => (pid === 603 ? "Sun Nov 29 22:09:01 2026" : START),
    });
    const killed: number[] = [];
    expect(
      await signalTree([601], { pid: 603, started: START }, "SIGKILL", {
        run,
        kill: (pid) => killed.push(pid),
      }),
    ).toBe("refused");
    expect(killed).toEqual([]);
  });

  it("refuses when the job's processes have ended", async () => {
    const { run } = tools({});
    const killed: number[] = [];
    expect(
      await signalTree([4242], undefined, "SIGTERM", { run, kill: (pid) => killed.push(pid) }),
    ).toBe("refused");
    expect(killed).toEqual([]);
  });
});

describe("tool output", () => {
  it("reads ps rows whose start day is padded and whose command has spaces", () => {
    expect(
      parseProcesses(
        "  603   602   12.5  10240 S+   Mon Dec  1 09:03:07 2026 node vite --port 5173\n",
      ),
    ).toEqual([
      {
        pid: 603,
        ppid: 602,
        started: "Mon Dec 1 09:03:07 2026",
        cpu: 12.5,
        rss: 10_485_760,
        command: "node vite --port 5173",
        ports: [],
      },
    ]);
  });

  it("leaves out a zombie: ended, waiting to be reaped, nothing to show or signal", () => {
    expect(
      parseProcesses(
        [
          "  601   500    0.0   1520 Ss   Mon Dec  1 09:03:07 2026 bash -c node server.js",
          "93026   601    0.0      0 Z    Mon Dec  1 09:03:08 2026 <defunct>",
          "93027   601    0.0      0 Z+   Mon Dec  1 09:03:09 2026 <defunct>",
        ].join("\n"),
      ).map((info) => info.pid),
    ).toEqual([601]);
  });

  it("reads listening ports and whether each is bound to loopback alone, from lsof and from ss", () => {
    expect(
      parseLsofPorts(
        [
          "p12",
          "f3",
          "n*:3000",
          "f4",
          "n127.0.0.1:3001",
          "f5",
          "n[::1]:3001",
          "p13",
          "n[::1]:8080",
          "n127.0.0.1:8081",
          "n[::]:8081",
          "n192.168.1.20:8082",
          "n[::ffff:127.0.0.1]:8083",
          "",
        ].join("\n"),
      ),
    ).toEqual(
      new Map([
        [
          12,
          new Map([
            [3000, false],
            [3001, true],
          ]),
        ],
        [
          13,
          new Map([
            [8080, true],
            // Loopback and every interface: reachable.
            [8081, false],
            [8082, false],
            [8083, true],
          ]),
        ],
      ]),
    );
    expect(
      parseSsPorts(
        [
          'LISTEN 0 511 0.0.0.0:5173 0.0.0.0:* users:(("node",pid=603,fd=21))',
          'LISTEN 0 5 [::]:8000 [::]:* users:(("python3",pid=700,fd=3),("python3",pid=701,fd=3))',
          "LISTEN 0 128 127.0.0.53%lo:53 0.0.0.0:*",
        ].join("\n"),
      ),
    ).toEqual(
      new Map([
        [603, new Map([[5173, false]])],
        [700, new Map([[8000, false]])],
        [701, new Map([[8000, false]])],
      ]),
    );
    expect(
      parseSsPorts('LISTEN 0 511 127.0.0.1:5173 0.0.0.0:* users:(("node",pid=603,fd=21))'),
    ).toEqual(new Map([[603, new Map([[5173, true]])]]));
  });
});

describe("a listening port's row", () => {
  it("opens a reachable port at the host devices reach this server at, never the device's localhost", () => {
    expect(portRow("bash-2", { port: 5173, loopback: false }, "mac.tail0.ts.net")).toEqual({
      kind: "button",
      id: "bash-2.port5173",
      title: "Open mac.tail0.ts.net:5173",
      url: "http://mac.tail0.ts.net:5173",
    });
    expect(portRow("bash-2", { port: 8000, loopback: false }, "fd7a::7")).toMatchObject({
      title: "Open [fd7a::7]:8000",
      url: "http://[fd7a::7]:8000",
    });
  });

  it("shows a loopback-only port, or one with no host to name, without Open", () => {
    expect(portRow("bash-2", { port: 3000, loopback: true }, "mac.tail0.ts.net")).toEqual({
      kind: "text",
      id: "bash-2.port3000",
      text: "Port 3000 \u00b7 localhost only",
      style: "footnote",
    });
    expect(portRow("bash-2", { port: 5173, loopback: false }, undefined)).toEqual({
      kind: "text",
      id: "bash-2.port5173",
      text: "Port 5173",
      style: "footnote",
    });
  });
});

describe("Stop before the job's processes were read", () => {
  it("refuses in words, and signals nothing and records nothing", async () => {
    const { spawn } = await import("node:child_process");
    // A real process the job runs as, which an unchecked Stop would signal.
    const child = spawn("sleep", ["30"], { stdio: "ignore" });
    const job = { id: "bash-1", taskId: "task-1", status: "running", decision: "background" };
    let commits = 0;
    const conversation = {
      conversationId: "conversation-1",
      snapshot: async () => ({ seq: 1, jobs: [job] }),
      commit: async () => {
        commits++;
      },
    };
    // The chat a view's target names: its session.
    const key = runnerKey("session:chat-1", "task-1" as never);
    runningJobs.set(key, {
      chat: "session:chat-1",
      jobId: "bash-1",
      output: () => ({ output: "", truncated: false, dropped: 0 }),
      pids: () => [child.pid!],
    });
    try {
      const target = { scope: "session", sessionId: "chat-1", conversation } as never;
      await expect(
        jobsView.actions!.stop!.run(
          { row: "bash-1", values: { job: "bash-1" } },
          { at: { page: "list", target }, state: undefined as never },
          BACKGROUND_CONTEXT,
        ),
      ).rejects.toThrow("Still reading this job; try again.");
      expect(commits).toBe(0);
      expect(child.exitCode).toBeNull();
      expect(child.signalCode).toBeNull();
    } finally {
      runningJobs.delete(key);
      child.kill("SIGKILL");
    }
  });
});
