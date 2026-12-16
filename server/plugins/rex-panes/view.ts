/**
 * The Rex Panes chat view: its pill summary, drawer and Turns pages, swipe actions, and the
 * status-change watch that redraws only chats that list a changed pane.
 */
import { chat, defineView, ViewError, type Context, type ViewSessionTarget } from "oppi/v1";

import { adapterFor, readSidecar, type SidecarData } from "./adapters.js";
import {
  CLEAR_ENDED,
  CLOSE,
  drop,
  ended,
  finalStatusOf,
  finished,
  panesPage,
  REMOVE,
  tidy,
  turnsPage,
  type PaneLastStatus,
  type PanesState,
  type PaneState,
  type PaneTurnsState,
  type RexViewState,
} from "./pages.js";
import { failure, gone, rex } from "./rex.js";
import { cleanupPaneDirs, isExistingDir, monitor, monitorFor, PanesDoc } from "./state.js";
import { isUuid } from "./transcript.js";

/** The drawer lists the newest panes; only these are followed. */
const SHOWN = 30;

/**
 * The blocks each chat's view lists now, by Oppi Session id: a status change redraws only the
 * chats that list its block. Each chat's store numbers its conversations from 1, so only the
 * Session id tells two chats apart. A chat's entry goes when its last watcher stops and none of
 * its blocks is followed: no status of theirs changes again.
 */
const listed = new Map<string, Set<string>>();
/** How many watchers each chat's view has, by Oppi Session id. */
const watchers = new Map<string, number>();

/**
 * The pill (`summary`) shows while at least one of the chat's panes is still open, as the
 * Subagents pill goes once no child is live; ended panes alone, or a Rex that cannot be asked,
 * keep no pill. The drawer lists every pane while the chat has any, ended ones in their own
 * section. Never reads transcripts during drawer load.
 */
async function loadList(
  target: ViewSessionTarget,
  summary: boolean,
  context: Context,
): Promise<PanesState | undefined> {
  const { conversation, sessionId } = target;
  let saved = await conversation.snapshot(PanesDoc, conversation.conversationId, context);
  const mon = monitorFor(saved);
  const endedNow = new Set<string>();
  const endedStatus = new Map<string, PaneLastStatus>();
  const discoveredIds = new Map<string, string>();
  const sidecars = new Map<string, SidecarData>();

  for (const pane of saved?.panes.slice(-SHOWN) ?? []) {
    mon.follow(pane.session, pane.block);
    if (!summary && pane.sidecar) {
      const sc = readSidecar(pane.sidecar);
      if (sc) {
        sidecars.set(pane.id, sc);
        if (!pane.conversationId && isUuid(sc.conversationId)) {
          discoveredIds.set(pane.id, sc.conversationId);
        }
      }
    }
    if (pane.endedAt !== undefined) continue;
    const status = mon.status(pane.block);
    if (status && finished(status)) {
      endedNow.add(pane.id);
      const final = finalStatusOf(status);
      if (final) endedStatus.set(pane.id, final);
    }
  }

  const now = Date.now();
  // Asked of a copy first: most loads change nothing and commit nothing.
  const copy = saved && { ...saved, panes: saved.panes.map((pane) => ({ ...pane })) };
  const needsCommit = (copy !== undefined && tidy(copy, endedNow, now)) || discoveredIds.size > 0;
  if (saved && needsCommit) {
    const droppedDirs: string[] = [];
    await conversation.commit(async (tx) => {
      const doc = await tx.doc(PanesDoc, conversation.conversationId);
      for (const pane of doc.panes) {
        const discovered = discoveredIds.get(pane.id);
        if (!pane.conversationId && discovered) pane.conversationId = discovered;
        const final = endedStatus.get(pane.id);
        if (final && pane.endedAt === undefined) pane.lastStatus = final;
      }
      tidy(doc, endedNow, now, droppedDirs);
    }, context);
    cleanupPaneDirs(droppedDirs);
    saved = await conversation.snapshot(PanesDoc, conversation.conversationId, context);
  }

  const panes = saved?.panes.slice(-SHOWN) ?? [];
  if (panes.length > 0) listed.set(sessionId, new Set(panes.map((pane) => pane.block)));
  else listed.delete(sessionId);
  const states = panes.map((pane): PaneState => {
    const status = mon.status(pane.block);
    const session = mon.sessionOf(pane.block);
    const sidecar = sidecars.get(pane.id);
    return {
      pane,
      ...(status ? { status } : {}),
      ...(session ? { session } : {}),
      ...(sidecar ? { sidecar } : {}),
      cwdExists: isExistingDir(pane.cwd),
    };
  });
  if (summary && !states.some((state) => state.status?.open && !ended(state))) return undefined;
  return states.length > 0 ? { panes: states } : undefined;
}

/** Loads the Turns subpage (`pane/<id>`) on demand from the pane's transcript; never stored. */
async function loadTurns(
  target: ViewSessionTarget,
  paneId: string,
  context: Context,
): Promise<PaneTurnsState | undefined> {
  const { conversation, sessionId } = target;
  const saved = await conversation.snapshot(PanesDoc, conversation.conversationId, context);
  const pane = saved?.panes.find((candidate) => candidate.id === paneId);
  if (!pane) return undefined;
  const mon = monitorFor(saved);
  mon.follow(pane.session, pane.block);
  const blocks = listed.get(sessionId) ?? new Set<string>();
  blocks.add(pane.block);
  listed.set(sessionId, blocks);
  const conversationId = pane.conversationId ?? readSidecar(pane.sidecar)?.conversationId;
  const status = mon.status(pane.block);
  const isEnded = ended({ pane, ...(status ? { status } : {}) });
  const shared = {
    kind: "turns" as const,
    pane,
    ended: isEnded,
    cwdExists: isExistingDir(pane.cwd),
    ...(conversationId ? { conversationId } : {}),
  };
  const adapter = adapterFor(pane.command);
  if (!conversationId || !isUuid(conversationId) || !adapter?.transcript) {
    return { ...shared, turns: [], missing: true };
  }
  const parsedTranscript = adapter
    .transcript(conversationId, pane.cwd, { launchArgv: pane.command })
    .read();
  if (!parsedTranscript) {
    return { ...shared, turns: [], missing: true };
  }
  return { ...shared, turns: parsedTranscript.turns };
}

function isTurnsState(state: RexViewState): state is PaneTurnsState {
  return "kind" in state && state.kind === "turns";
}

/** The pane a row's action names, as the list page was last drawn. */
function shownPane(state: RexViewState, values: { readonly pane?: unknown }): PaneState {
  if (isTurnsState(state)) {
    throw new ViewError("This chat has no such pane.");
  }
  const shown = state.panes.find(({ pane }) => pane.id === values.pane);
  if (!shown) throw new ViewError("This chat has no such pane.");
  return shown;
}

export const panesView = defineView<RexViewState>({
  id: "rex-panes",
  title: "Rex Panes",
  icon: "terminal",
  placement: chat({ size: "regular" }),
  load: ({ page, target, summary }, _previous, context) => {
    if (target.scope !== "session") return undefined;
    if (page === "list") return loadList(target, summary === true, context);
    if (page.startsWith("pane/")) return loadTurns(target, page.slice("pane/".length), context);
    return undefined;
  },
  page: (state) => (isTurnsState(state) ? turnsPage(state) : panesPage(state)),
  actions: {
    [CLOSE]: {
      title: "Close",
      symbol: "xmark.circle",
      role: "destructive",
      pending: "Closing\u2026",
      confirm: {
        title: "Close this pane?",
        message: "Its program ends, and Rex closes the pane.",
        button: "Close",
      },
      run: async ({ values }, { state }) => {
        const { pane } = shownPane(state, values);
        // A pane Rex closed meanwhile is closed already.
        const result = await rex(["block", "close", pane.block]);
        if (result.code !== 0 && !gone(result)) throw failure("rex block close", result);
      },
    },
    [REMOVE]: {
      title: "Remove",
      symbol: "trash",
      role: "destructive",
      run: async ({ values }, { at, state }, context) => {
        const shown = shownPane(state, values);
        if (!ended(shown)) throw new ViewError("That pane is still open: close it first.");
        if (at.target.scope !== "session") return;
        const { conversation } = at.target;
        const dropped = await conversation.commit(
          async (tx) =>
            drop(await tx.doc(PanesDoc, conversation.conversationId), new Set([shown.pane.id])),
          context,
        );
        cleanupPaneDirs(dropped);
      },
    },
    [CLEAR_ENDED]: {
      title: "Clear Ended",
      pending: "Clearing\u2026",
      run: async (_input, { at, state }, context) => {
        if (isTurnsState(state)) return;
        const ids = new Set(state.panes.filter(ended).map(({ pane }) => pane.id));
        if (ids.size === 0 || at.target.scope !== "session") return;
        const { conversation } = at.target;
        const dropped = await conversation.commit(
          async (tx) => drop(await tx.doc(PanesDoc, conversation.conversationId), ids),
          context,
        );
        cleanupPaneDirs(dropped);
      },
    },
  },
  // Rex says when a pane's status changes: redraw the chats that list it. No timer.
  watch: ({ target }, changed) => {
    if (target.scope !== "session") return () => undefined;
    const { sessionId } = target;
    const mon = monitor();
    watchers.set(sessionId, (watchers.get(sessionId) ?? 0) + 1);
    const unsubscribe = mon.subscribe((block) => {
      if (listed.get(sessionId)?.has(block)) changed();
    });
    let stopped = false;
    return () => {
      if (stopped) return;
      stopped = true;
      unsubscribe();
      const left = (watchers.get(sessionId) ?? 1) - 1;
      if (left > 0) {
        watchers.set(sessionId, left);
        return;
      }
      watchers.delete(sessionId);
      const blocks = listed.get(sessionId) ?? [];
      if (![...blocks].some((block) => mon.sessionOf(block) !== undefined)) {
        listed.delete(sessionId);
      }
    };
  },
});
