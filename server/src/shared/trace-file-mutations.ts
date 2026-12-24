import { computeDiffLines, computeLineDiffStatsFromLines } from "./diff-core.js";
import { extractToolMutations } from "./tool-mutations.js";
import type { WorkspaceReviewDiffResponse } from "./types.js";
import { buildDiffHunks } from "./workspace-review-diff.js";

/** A tool call as a trace has it; other events are passed over. */
type TracedCall = { type: string; id: string; tool?: string; args?: Record<string, unknown> };

export type FileMutation =
  | { id: string; kind: "edit"; oldText: string; newText: string }
  | { id: string; kind: "write"; content: string };

export function collectFileMutations(
  trace: readonly TracedCall[],
  reqPath: string,
): FileMutation[] {
  const mutations: FileMutation[] = [];

  for (const event of trace) {
    if (event.type !== "toolCall") continue;

    for (const mutation of extractToolMutations(event.tool, event.args ?? {})) {
      if (mutation.path !== reqPath) continue;

      if (mutation.kind === "edit") {
        mutations.push({
          id: event.id,
          kind: "edit",
          oldText: mutation.oldText,
          newText: mutation.newText,
        });
      } else {
        mutations.push({ id: event.id, kind: "write", content: mutation.content });
      }
    }
  }

  return mutations;
}

/**
 * How long rebuilding an old text may hold up the process. Sixty edits of a 1 MB file take some
 * 10 ms, five hundred 100 ms, fifty of 9 MB 160 ms.
 */
const REBUILD_MS = 500;
/** Comparisons in one step of a search, some milliseconds at worst; the clock is read between two. */
const SEARCH_STEP = 10_000_000;

/**
 * `whole.indexOf(text)` in steps, as repeating texts can take it minutes; null when it isn't done
 * by `until`.
 */
function placeOf(whole: string, text: string, until: number): number | null {
  const step = Math.ceil(SEARCH_STEP / text.length);
  for (let from = 0; from + text.length <= whole.length; from += step) {
    if (performance.now() > until) return null;
    const at = whole.slice(from, from + step + text.length - 1).indexOf(text);
    if (at >= 0) return from + at;
  }
  return -1;
}

/**
 * What `currentText` was before `mutations`; null when that takes longer than `REBUILD_MS`, or the
 * old text grows past `maxText` characters.
 */
export function reconstructBaselineFromCurrent(
  currentText: string,
  mutations: FileMutation[],
  maxText: number,
): string | null {
  let baseline = currentText;
  const until = performance.now() + REBUILD_MS;

  for (let i = mutations.length - 1; i >= 0; i -= 1) {
    const mutation = mutations[i];
    if (mutation.kind === "write") {
      baseline = "";
      continue;
    }

    if (!mutation.newText) continue;

    const idx = placeOf(baseline, mutation.newText, until);
    if (idx === null) return null;
    if (idx < 0) continue;
    if (baseline.length - mutation.newText.length + mutation.oldText.length > maxText) return null;
    baseline =
      baseline.slice(0, idx) + mutation.oldText + baseline.slice(idx + mutation.newText.length);
  }

  return baseline;
}

/**
 * A session's own diff of a file: its text now against what it was before `mutations`; null when
 * that is too much to rebuild (`reconstructBaselineFromCurrent`).
 */
export function sessionFileDiff(args: {
  workspaceId: string;
  sessionId: string;
  path: string;
  mutations: FileMutation[];
  currentText: string;
  maxText: number;
}): WorkspaceReviewDiffResponse | null {
  const { workspaceId, sessionId, path, mutations, currentText, maxText } = args;
  const baseline = reconstructBaselineFromCurrent(currentText, mutations, maxText);
  if (baseline === null) return null;
  const flatLines = computeDiffLines(baseline, currentText);
  const stats = computeLineDiffStatsFromLines(flatLines);
  return {
    workspaceId,
    path,
    baselineText: "",
    currentText,
    addedLines: stats.added,
    removedLines: stats.removed,
    hunks: buildDiffHunks(flatLines),
    revisionCount: mutations.length,
    cacheKey: `${sessionId}:${path}:${mutations[mutations.length - 1]?.id ?? "none"}`,
  };
}
