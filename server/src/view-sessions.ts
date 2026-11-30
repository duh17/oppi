import type { ConversationId, Harness } from "@earendil-works/pi-durable";
import type { DurableHarness } from "./durable-harness.js";
import { DurableSessionDoc } from "./durable-session-doc.js";
import type { ViewConversation, ViewSessions } from "./plugin-views.js";
import { admitSessionRoute, type SessionRouteStore } from "./session-route-scope.js";
import { hasServerDurableBinding } from "./session-runtime-capabilities.js";

/**
 * The server's sessions as chat views reach them (`serveViewSessions`): a `session:<id>` scope
 * names any session the session routes admit. A durable session bound to its conversation is a
 * chat view's target, with that conversation's reads and commits through its store, as a trace
 * read goes, so a stopped session's view still draws. A Classic session is no target: it has no
 * chat views. A session's runtime is its workspace's, which a chat view's plugin must allow.
 */
export function createViewSessions(
  storage: SessionRouteStore,
  harness: () => Promise<DurableHarness>,
): ViewSessions {
  return {
    find(sessionId) {
      const admitted = admitSessionRoute(storage, { scope: "generic", sessionId });
      if (admitted.kind !== "ok") return undefined;
      const { session } = admitted;
      const runtime =
        session.workspaceId && storage.getWorkspace(session.workspaceId)?.runtime === "sandbox"
          ? "sandbox"
          : "host";
      if (!hasServerDurableBinding(session)) return { runtime };
      const id = session.serverDurable.conversationId as ConversationId;
      // Each read and commit holds the session's store from start to end. A stopped chat's store
      // opens for it alone and closes once idle, so a Harness kept past the hold may be closed by
      // its next step: "Session is closed" on a stopped chat's Done.
      const held = async <T>(run: (bound: Harness) => Promise<T>): Promise<T> =>
        (await harness()).withSession(session, (bound) => run(bound));
      const conversation: ViewConversation = {
        conversationId: id,
        // Both reads are overloaded, so they forward their arguments as they came.
        snapshot: ((...args: unknown[]) =>
          held((bound) =>
            (bound.snapshot as (...read: unknown[]) => Promise<unknown>)(...args),
          )) as ViewConversation["snapshot"],
        snapshotAsOf: ((...args: unknown[]) =>
          held((bound) =>
            (bound.snapshotAsOf as (...read: unknown[]) => Promise<unknown>)(...args),
          )) as ViewConversation["snapshotAsOf"],
        commit: (change, context, options) =>
          held(async (bound) => {
            const handle = await bound.conversation(id, context);
            if (!handle) throw new Error(`This chat's conversation ${id} is missing.`);
            return handle.commit(change, context, options);
          }),
      };
      return { target: { scope: "session", sessionId, conversation }, runtime };
    },
    // The Session a conversation belongs to, as `oppiHost().sessionName` finds it.
    of: async (api, context) =>
      (await api.snapshot(DurableSessionDoc, api.conversationId, context))?.sessionId,
  };
}
