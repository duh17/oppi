// Where the sessions of runs are, for the pages that lead to them.

import type { Context } from "@earendil-works/pi-roam/v1";
import { useAction } from "@earendil-works/pi-roam/v1/web";
import { useEffect, useState } from "react";
import type { Run, RunId } from "./contract.ts";

type Where = { readonly open: readonly RunId[]; readonly away: readonly RunId[] };
type Edit = { readonly chats: (args: { runs: RunId[] }, ctx: Context) => Promise<Where> };

/**
 * Tells of each of `runs` whether its session can be opened, or was put away and its reader may bring it back; neither:
 * it is gone, or not theirs to restore. Pi Roam knows it for whoever may edit; until it has said so, and for others, it is
 * as the run was left, which doesn't know of a session that a person archived.
 */
export function useChats(edit: Edit | undefined, runs: readonly Run[]): (run: Run) => "open" | "away" | undefined {
  const { overlap } = useAction();
  const [known, setKnown] = useState<Where & { readonly asked: readonly RunId[] }>();
  // biome-ignore lint/correctness/useExhaustiveDependencies: what of the runs says when to ask again
  useEffect(() => {
    const asked = runs.flatMap(({ run, session }) => (session === null ? [] : [run]));
    if (edit === undefined || asked.length === 0) return;
    let wanted = true;
    void overlap((ctx) => edit.chats({ runs: asked }, ctx)).then((where) => {
      if (wanted && where.kind === "done") setKnown({ ...where.value, asked });
    });
    return () => {
      wanted = false;
    };
  }, [edit, runs.map(({ run, session, chat }) => `${run} ${session} ${chat}`).join()]);
  return ({ run, session, chat, reason }) => {
    if (known?.asked.includes(run)) return known.open.includes(run) ? "open" : known.away.includes(run) ? "away" : undefined;
    return session === null || reason === "gone" ? undefined : chat === "away" ? "away" : "open";
  };
}
