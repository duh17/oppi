/**
 * Compact Git summaries for the workspace catalog (`GET /workspaces?includeGitSummary=true`).
 *
 * A summary is one `git status` of a workspace's folder (`getWorkspaceGitSummary`), and some
 * folders are slow to read: a partial clone whose lazy fetches left thousands of packs opens
 * them all to read one object (about 250 ms idle, past the 1.5 s probe timeout on a busy
 * machine), and a 20,000-file tree costs over 100 ms. A catalog that waited for every probe
 * answered at the pace of its slowest folder under the machine's load at that moment.
 *
 * So the catalog answers with the newest summary held for each folder and looks again in the
 * background. A look that finds another summary announces it (`workspace_git_changed`), and
 * clients read that workspace's summary again. Only a folder's first probe is waited for: one that
 * failed (a timeout on a busy machine is the usual case) leaves the folder without a summary, and
 * the catalog answers without it while the background looks keep trying, rather than waiting out
 * the timeout again on every load. `read` (the per-workspace route) probes now and keeps what it
 * finds, so the catalog never answers with a summary older than one a client already holds.
 */
import { gitTrustForWorkspace } from "./shared/git-safe.js";
import { getWorkspaceGitSummary } from "./shared/git-status.js";
import { safeErrorMessage } from "./log-utils.js";
import { createLogger } from "./logger.js";
import type { Workspace, WorkspaceGitSummary } from "./types.js";

const log = createLogger({ base: { component: "workspace_git_summaries" } });

/**
 * Looks in flight at once. Past a handful, more `git status` processes (each threading its own
 * index preload) only contend with each other for CPU and disk.
 */
const LOOK_CONCURRENCY = 6;

const GIT_STATUS_OFF: WorkspaceGitSummary = {
  isGitRepo: false,
  changedCount: 0,
  ahead: null,
  behind: null,
};

interface HeldSummary {
  /** Undefined while every probe of the folder has failed. */
  summary: WorkspaceGitSummary | undefined;
  /** Start order of the probe that read it: an older probe never replaces a newer one's summary. */
  probe: number;
}

export class WorkspaceGitSummaries {
  private readonly held = new Map<string, HeldSummary>();
  private readonly looks = new Map<string, Promise<void>>();
  private probesStarted = 0;
  private looksRunning = 0;
  private readonly waitingLooks: Array<() => void> = [];

  /** `announce` hears each workspace whose summary a background look found changed. */
  constructor(private readonly announce: (workspaceId: string) => void) {}

  /**
   * One summary per workspace, in order: the held one, or the first probe's when the folder has
   * had none yet. Undefined where no probe has succeeded (clients keep what they show). Every
   * folder is looked at again, unless a look there is still running.
   */
  async catalog(workspaces: readonly Workspace[]): Promise<Array<WorkspaceGitSummary | undefined>> {
    const keys = workspaces.map((workspace) =>
      workspace.gitStatusEnabled === false ? undefined : summaryKey(workspace),
    );
    const listed = new Set(keys);
    for (const key of this.held.keys()) {
      if (!listed.has(key)) this.held.delete(key);
    }

    const unheld: Array<[Workspace, string]> = [];
    const heldAlready: Array<[Workspace, string]> = [];
    workspaces.forEach((workspace, index) => {
      const key = keys[index];
      if (key !== undefined) (this.held.has(key) ? heldAlready : unheld).push([workspace, key]);
    });
    // Queued first, so the looks this answer waits for take the free slots.
    const firstLooks = unheld.map(([workspace, key]) => this.look(workspace, key));
    // Started after the answer goes out: spawning each `git` costs the event loop milliseconds.
    setImmediate(() => {
      for (const [workspace, key] of heldAlready) void this.look(workspace, key);
    });
    await Promise.all(firstLooks);

    return keys.map((key) => (key === undefined ? GIT_STATUS_OFF : this.held.get(key)?.summary));
  }

  /** The summary as `git status` reads it now; undefined when the probe failed. */
  async read(workspace: Workspace): Promise<WorkspaceGitSummary | undefined> {
    const { summary } = await this.probe(workspace, summaryKey(workspace));
    return summary;
  }

  /** A background look at one folder, joining the one already running there. */
  private look(workspace: Workspace, key: string): Promise<void> {
    const running = this.looks.get(key);
    if (running) return running;
    const look = this.inLookSlot(() => this.probe(workspace, key))
      .then(({ changed }) => {
        if (changed) this.announce(workspace.id);
      })
      // A rejection here would reach the process handler and stop the server.
      .catch((error: unknown) => {
        log.warn("workspace_git_summaries.look_failed", {
          workspaceId: workspace.id,
          error: safeErrorMessage(error),
        });
      })
      .finally(() => {
        if (this.looks.get(key) === look) this.looks.delete(key);
      });
    this.looks.set(key, look);
    return look;
  }

  /**
   * Probes and holds the result, unless a probe that started later already holds one. `changed`:
   * the result replaced a different held summary.
   */
  private async probe(
    workspace: Workspace,
    key: string,
  ): Promise<{ summary: WorkspaceGitSummary | undefined; changed: boolean }> {
    const probe = ++this.probesStarted;
    const summary = await getWorkspaceGitSummary(
      workspace.hostMount,
      gitTrustForWorkspace(workspace),
    );
    const held = this.held.get(key);
    if (!summary) {
      // A failed probe is not a clean tree: a held summary stays. It still ends the folder's
      // first probe, so later catalogs answer without waiting for it.
      if (!held) this.held.set(key, { summary: undefined, probe });
      return { summary, changed: false };
    }
    if (held?.summary && held.probe > probe) return { summary, changed: false };
    this.held.set(key, { summary, probe });
    // The first summary of a folder the catalog answered without is a change too.
    return {
      summary,
      changed: held !== undefined && (!held.summary || !sameSummary(held.summary, summary)),
    };
  }

  private async inLookSlot<T>(work: () => Promise<T>): Promise<T> {
    if (this.looksRunning < LOOK_CONCURRENCY) this.looksRunning++;
    else await new Promise<void>((resolve) => this.waitingLooks.push(resolve));
    try {
      return await work();
    } finally {
      // A waiting look takes the slot over; otherwise it frees.
      const next = this.waitingLooks.shift();
      if (next) next();
      else this.looksRunning--;
    }
  }
}

/** One held summary per workspace folder and trust: a moved folder starts over. */
function summaryKey(workspace: Workspace): string {
  return `${workspace.id}\0${workspace.runtime ?? "host"}\0${workspace.hostMount}`;
}

function sameSummary(a: WorkspaceGitSummary, b: WorkspaceGitSummary): boolean {
  return (
    a.isGitRepo === b.isGitRepo &&
    a.changedCount === b.changedCount &&
    a.ahead === b.ahead &&
    a.behind === b.behind
  );
}
