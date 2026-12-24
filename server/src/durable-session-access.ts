/**
 * The durable read side of sessions: trace pages and outlines, tool and card output, the
 * conversation stream, tool rows, search, fork, and delete's cleanup. Every read goes to the
 * session's durable store through the Harness, so it works for a stopped session as well as a
 * running one. The live state it reads (renderers, notices) comes in as narrow functions; it
 * never holds the SessionManager.
 */
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import type { ConversationId, EntryId, Harness } from "@earendil-works/pi-durable";

import { Subagents } from "../plugins/subagents/contract.js";

import { trustedSessionAttachmentSourceRoots } from "./chat-attachments.js";
import type { DurableToolRows } from "./durable-classic-events.js";
import type { DurableHarness } from "./durable-harness.js";
import { messageMediaStore } from "./durable-message-media.js";
import type { PiSessionHistory } from "./durable-pi-import.js";
import { CONTEXT_NOTE_ENTRY_KIND } from "./shared/transcript-card.js";
import { createDurableSearchSource } from "./durable-search-source.js";
import { HttpStatusError } from "./shared/http-status-error.js";
import type { MobileRendererRegistry } from "./shared/mobile-renderer.js";
import type { NoticeSource } from "./notices.js";
import type { DurableSearchSource } from "./search-index.js";
import {
  durableSessionConversations,
  durableStoreId,
  hasServerDurableBinding,
  requireDurableStoreId,
} from "./session-runtime-capabilities.js";
import type { Storage } from "./storage.js";
import type { LiveEntryRendererSet, TraceEvent } from "./trace.js";
import type { TraceOutlineResult } from "./trace-outline.js";
import type { TracePageOptions, TracePageResult } from "./trace-paging.js";
import type {
  ConversationStreamAttach,
  ConversationStreamOlder,
  ConversationStreamServerMessage,
  Session,
} from "./types.js";

export interface DurableSessionAccessDeps {
  storage: Storage;
  /** The server's Harness, loaded on first use by its owner. */
  harness: () => Promise<DurableHarness>;
  renderers: MobileRendererRegistry;
  /** A running session's live entry renderers; undefined when it is not running. */
  entryRenderers: (sessionId: string) => LiveEntryRendererSet | undefined;
  /** A running session's notices; undefined when it is not running. */
  notices: (sessionId: string) => NoticeSource | undefined;
}

export class DurableSessionAccess {
  constructor(private readonly deps: DurableSessionAccessDeps) {}

  /** Conversation id when this session is bound to a durable conversation. */
  private boundConversationId(sessionId: string): ConversationId | undefined {
    const session = this.deps.storage.getSession(sessionId);
    if (!session || !hasServerDurableBinding(session)) return undefined;
    return session.serverDurable.conversationId as ConversationId;
  }

  /** Runs `read` against the session's durable conversation; null without one. */
  async withDurableConversation<T>(
    sessionId: string,
    read: (harness: Harness, conversationId: ConversationId) => Promise<T>,
  ): Promise<T | null> {
    const session = this.deps.storage.getSession(sessionId);
    const conversationId = this.boundConversationId(sessionId);
    if (!session || conversationId === undefined) return null;
    return (await this.deps.harness()).withSession(session, (harness) =>
      read(harness, conversationId),
    );
  }

  async getServerDurableInputCardOutput(
    sessionId: string,
    entryId: string,
  ): Promise<{ output: string } | null> {
    return this.withDurableConversation(sessionId, (harness, conversationId) =>
      import("./durable-input-cards.js").then(({ readDurableInputCardOutput }) =>
        readDurableInputCardOutput(harness, conversationId, entryId),
      ),
    );
  }

  async getServerDurableTracePage(
    sessionId: string,
    options: TracePageOptions,
  ): Promise<TracePageResult | null> {
    return this.withDurableConversation(sessionId, (harness, conversationId) =>
      import("./durable-history.js").then(({ readDurableTracePage }) => {
        // Same media scope the full trace and the stream use: the session bound to the
        // conversation, which is where the bytes are stored.
        const session = this.deps.storage.getSession(sessionId);
        const media = session ? this.messageMediaScope(session, conversationId) : undefined;
        return readDurableTracePage(harness, conversationId, {
          ...options,
          ...(media
            ? { attachmentDataDir: media.dataDir, attachmentSessionId: media.sessionId }
            : {}),
          entryRenderers: this.deps.entryRenderers(sessionId),
          notices: this.deps.notices(sessionId),
        });
      }),
    );
  }

  /** Tool call `toolCallId`'s stored result; null without a durable conversation or that result. */
  async getServerDurableToolOutput(
    sessionId: string,
    toolCallId: string,
  ): Promise<{ text: string; isError: boolean } | null> {
    return this.withDurableConversation(sessionId, (harness, conversationId) =>
      import("./durable-history.js").then(({ readDurableToolOutput }) => {
        const session = this.deps.storage.getSession(sessionId);
        const media = session ? this.messageMediaScope(session, conversationId) : undefined;
        return readDurableToolOutput(harness, conversationId, toolCallId, media);
      }),
    );
  }

  async getServerDurableTraceOutline(sessionId: string): Promise<TraceOutlineResult | null> {
    return this.withDurableConversation(sessionId, (harness, conversationId) =>
      import("./durable-history.js").then(({ readDurableTraceOutline }) =>
        readDurableTraceOutline(
          harness,
          conversationId,
          this.deps.renderers,
          this.deps.entryRenderers(sessionId),
        ),
      ),
    );
  }

  async getServerDurableTrace(
    sessionId: string,
    view: "context" | "full",
  ): Promise<TraceEvent[] | null> {
    return this.withDurableConversation(sessionId, (harness, conversationId) =>
      import("./durable-history.js").then(({ readDurableTrace }) => {
        const session = this.deps.storage.getSession(sessionId);
        const media = session ? this.messageMediaScope(session, conversationId) : undefined;
        return readDurableTrace(
          harness,
          conversationId,
          view,
          this.deps.entryRenderers(sessionId),
          media,
          this.deps.notices(sessionId),
        );
      }),
    );
  }

  /**
   * The conversation an `attach` on `session`'s socket streams: the session's own, or in `live`
   * mode any conversation it owns, directly or through its children. Fails for a session that
   * is not bound to a durable conversation, or a request for another session or for a
   * conversation outside that subtree.
   */
  async conversationStreamTarget(
    session: Session,
    request: ConversationStreamAttach,
  ): Promise<number> {
    const bound = this.boundConversationId(session.id);
    const runtime = this.deps.harness();
    if (bound === undefined) throw new Error("The conversation stream requires a durable session");
    if (request.sessionId !== undefined && request.sessionId !== session.id)
      throw new Error(`The conversation stream cannot target session ${request.sessionId}`);
    const target = (request.conversationId ?? bound) as ConversationId;
    if (target === bound) return bound;
    if (request.mode !== "live")
      throw new Error(`Conversation ${target} is not this session's conversation`);
    const harness = await runtime;
    const host = await harness.openHost(requireDurableStoreId(session));
    if (!(await harness.boundThreads?.ownsWithin(host, bound, target)))
      throw new Error(`Conversation ${target} is not in this session's thread`);
    return target;
  }

  /**
   * Where the media of a conversation's user messages and tool results is stored: the session
   * bound to it, in the server's data directory, with the local folders a tool may hand an
   * audio clip over from. Absent only when a conversation has no session to own them.
   */
  private messageMediaScope(
    session: Session,
    conversationId: number,
  ): { dataDir: string; sessionId: string; trustedSourceRoots: string[] } | undefined {
    const owner = this.deps.storage.findSessionByDurableConversation(
      requireDurableStoreId(session),
      conversationId,
    );
    if (!owner) return undefined;
    const stored = { dataDir: this.deps.storage.getDataDir(), sessionId: owner.id };
    return { ...stored, trustedSourceRoots: trustedSessionAttachmentSourceRoots() };
  }

  /**
   * Attach a socket to conversation `conversationId`, which `conversationStreamTarget` allowed
   * for this request. Sends the first frame before resolving; the returned function ends the
   * stream.
   */
  async attachConversationStream(
    session: Session,
    conversationId: number,
    request: ConversationStreamAttach,
    send: (frame: ConversationStreamServerMessage) => void,
  ): Promise<() => void> {
    const host = await (await this.deps.harness()).openHost(requireDurableStoreId(session));
    const scope = this.messageMediaScope(session, conversationId);
    const media = scope ? messageMediaStore(scope) : undefined;
    return host.transcript(conversationId as ConversationId, {
      renderers: this.deps.renderers,
      ...(media ? { media } : {}),
      notices: () => this.deps.notices(session.id),
      mode: request.mode ?? "full",
      ...(request.afterEntryId !== undefined ? { afterEntryId: request.afterEntryId } : {}),
      ...(request.previewBytes !== undefined ? { previewBytes: request.previewBytes } : {}),
      send,
    });
  }

  /**
   * The tool rows of a running durable session's conversation (`oppi stream show|hide`): a 409
   * for any other session, which has no rows to show a stream under.
   */
  async durableToolRows(sessionId: string): Promise<DurableToolRows> {
    const session = this.deps.storage.getSession(sessionId);
    if (!session) throw new HttpStatusError(404, `No session ${sessionId}`);
    const conversationId = this.boundConversationId(sessionId);
    const host =
      conversationId === undefined
        ? undefined
        : await (await this.deps.harness()).openHost(requireDurableStoreId(session));
    const rows = conversationId === undefined ? undefined : host?.toolRows.get(conversationId);
    if (!rows)
      throw new HttpStatusError(409, `Session ${sessionId} is not a running durable session`);
    return rows;
  }

  /**
   * The conversation stream's `older` frame for the session's durable conversation, with tool
   * output cut to `previewBytes` (the socket's `attach.previewBytes`) when present.
   */
  async olderConversationEntries(
    session: Session,
    request: ConversationStreamOlder,
    previewBytes?: number,
  ): Promise<Extract<ConversationStreamServerMessage, { type: "older" }>> {
    const conversationId = this.boundConversationId(session.id);
    if (conversationId === undefined)
      throw new Error("The conversation stream requires a durable session");
    const host = await (await this.deps.harness()).openHost(requireDurableStoreId(session));
    const scope = this.messageMediaScope(session, conversationId);
    const media = scope ? messageMediaStore(scope) : undefined;
    return host.olderEntries(conversationId, {
      renderers: this.deps.renderers,
      ...(media ? { media } : {}),
      notices: this.deps.notices(session.id),
      beforeEntryId: request.beforeEntryId,
      ...(request.limit !== undefined ? { limit: request.limit } : {}),
      ...(previewBytes !== undefined ? { previewBytes } : {}),
    });
  }

  /**
   * What its parent's `oppi.subagents` recorded of the worktree a `subagent spawn` child runs
   * in: the branch its spawn bound, and the commit it had checked out at its newest report.
   * Undefined for any other session, whose worktree only git describes.
   */
  async subagentWorktreeRecord(
    sessionId: string,
  ): Promise<{ branch?: string; head?: string } | undefined> {
    const record = await this.withDurableConversation(sessionId, async (harness, id) => {
      const owner = (await harness.commit((tx) => tx.conversation(id), BACKGROUND_CONTEXT))?.owner
        ?.conversationId;
      if (owner === undefined) return undefined;
      const children = (await harness.snapshot(Subagents, owner, BACKGROUND_CONTEXT))?.children;
      const child = Object.values(children ?? {}).find((entry) => entry.conversationId === id);
      if (!child?.worktree) return undefined;
      const { branch } = child.worktree;
      const head = child.progress?.head;
      return { ...(branch ? { branch } : {}), ...(head ? { head } : {}) };
    });
    return record ?? undefined;
  }

  /**
   * Append `text` to the session's durable conversation as context for its next turn: a passive
   * entry that starts no run, with a user-role message the model reads and the chat shows.
   * `id` names the note, so a second call with it writes nothing. False without a conversation.
   */
  async appendContextNote(sessionId: string, note: { id: string; text: string }): Promise<boolean> {
    const wrote = await this.withDurableConversation(sessionId, async (harness, id) => {
      const conversation = await harness.conversation(id, BACKGROUND_CONTEXT);
      if (!conversation) return false;
      await conversation.submit(
        {
          type: "write",
          requestId: note.id,
          entry: {
            kind: CONTEXT_NOTE_ENTRY_KIND,
            model: [
              {
                role: "user",
                content: [{ type: "text", text: note.text }],
                timestamp: Date.now(),
              },
            ],
          },
        },
        BACKGROUND_CONTEXT,
      );
      return true;
    });
    return wrote === true;
  }

  /**
   * Commit an imported Pi session's history into the session's empty durable conversation as
   * finished entries (`durable-pi-import.ts`). Importing the same history again writes nothing.
   */
  async importPiSessionHistory(sessionId: string, history: PiSessionHistory): Promise<void> {
    const done = await this.withDurableConversation(sessionId, async (harness, id) => {
      const { appendPiSessionHistory } = await import("./durable-pi-import.js");
      const conversation = await harness.conversation(id, BACKGROUND_CONTEXT);
      if (!conversation) throw new Error(`Server durable conversation ${id} is missing`);
      await conversation.commit(
        (tx) => appendPiSessionHistory(tx, id, history),
        BACKGROUND_CONTEXT,
      );
      return true;
    });
    if (!done) throw new Error("A Pi session import requires a bound durable conversation");
  }

  durableSearchSource(): DurableSearchSource {
    return createDurableSearchSource(this.deps.storage, this.deps.harness);
  }

  /**
   * Fork a bound server durable conversation at a trace/fork-point entry id. Resolves the new
   * conversation id, or `undefined` when the entry is not part of the source's history.
   */
  async forkServerDurableConversation(
    sessionId: string,
    entryId: string,
  ): Promise<ConversationId | undefined> {
    const conversationId = this.boundConversationId(sessionId);
    if (conversationId === undefined) {
      throw new Error("Server durable fork requires a bound conversation");
    }
    // Trace entry ids are the decimal Durable entry ids.
    if (!/^[1-9]\d*$/.test(entryId) || !Number.isSafeInteger(Number(entryId))) return undefined;
    const session = this.deps.storage.getSession(sessionId);
    if (!session) throw new Error("Server durable fork requires a bound conversation");
    return (await this.deps.harness()).withSession(session, async (_harness, host) =>
      (await host.controller(conversationId)).fork(Number(entryId) as EntryId),
    );
  }

  /**
   * Delete's end of a durable session's work: every task of its conversations, background jobs
   * and their runners included, so none reports into a conversation whose Session is gone and
   * starts a turn nobody watches. A session that never ran durable has none.
   */
  async abortServerDurableWork(session: Session): Promise<void> {
    const ids = durableSessionConversations(session) as ConversationId[];
    if (!ids.length || !durableStoreId(session)) return;
    await (
      await this.deps.harness()
    ).withSession(session, (_harness, host) =>
      host.abortConversations(new Set(ids), { background: true }),
    );
  }

  /**
   * Delete durable store `storeId` once no session names it. One store holds a whole session
   * tree (its root, the children it spawned, and forks), so it goes with the tree's last
   * session. Resolves whether the store was deleted.
   */
  async deleteUnusedServerDurableStore(storeId: string): Promise<boolean> {
    if (this.deps.storage.hasDurableStoreSessions(storeId)) return false;
    await (await this.deps.harness()).deleteStore(storeId);
    return true;
  }
}
