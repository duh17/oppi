import { randomUUID } from "node:crypto";
import {
  appendFileSync,
  mkdtempSync,
  rmSync,
  statSync,
  unlinkSync,
  utimesSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";

import { SearchIndex } from "../src/search-index.js";
import { updateSearchIndexForSessionEvent } from "../src/session-search-indexing.js";
import { openDatabase } from "../src/sqlite-compat.js";
import type { Session } from "../src/types.js";

function makeSession(overrides: Partial<Session> = {}): Session {
  return {
    id: "sess-1",
    workspaceId: "ws-1",
    name: "Search test session",
    status: "stopped",
    createdAt: Date.now(),
    lastActivity: Date.now(),
    messageCount: 0,
    tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
    cost: 0,
    ...overrides,
  };
}

function writeJsonl(path: string, userText: string, assistantText: string): void {
  const lines = [
    JSON.stringify({
      type: "session",
      id: randomUUID(),
      cwd: "/tmp/search-test",
      timestamp: new Date().toISOString(),
    }),
    JSON.stringify({
      type: "message",
      id: "u1",
      parentId: null,
      timestamp: new Date().toISOString(),
      message: { role: "user", content: [{ type: "text", text: userText }] },
    }),
    JSON.stringify({
      type: "message",
      id: "a1",
      parentId: "u1",
      timestamp: new Date().toISOString(),
      message: { role: "assistant", content: [{ type: "text", text: assistantText }] },
    }),
  ];
  writeFileSync(path, lines.join("\n") + "\n");
}

function writeRawJsonl(path: string, lines: string[], trailingNewline = true): void {
  writeFileSync(path, lines.join("\n") + (trailingNewline ? "\n" : ""));
}

function writeSummary(baseDir: string, piSessionId: string, body: Record<string, unknown>): string {
  const path = join(baseDir, `${piSessionId}.summary.json`);
  writeFileSync(path, JSON.stringify(body, null, 2) + "\n");
  return path;
}

function makeFileSession(
  dataDir: string,
  id: string,
  userText: string,
  assistantText: string,
  overrides: Partial<Session> = {},
): Session {
  const jsonlPath = join(dataDir, `${id}.jsonl`);
  writeJsonl(jsonlPath, userText, assistantText);
  return makeSession({ id, piSessionFile: jsonlPath, ...overrides });
}

function cloneSession(session: Session): Session {
  return { ...session, tokens: { ...session.tokens } };
}

const cleanupPaths = new Set<string>();

afterEach(() => {
  for (const path of cleanupPaths) {
    rmSync(path, { recursive: true, force: true });
  }
  cleanupPaths.clear();
});

describe("SearchIndex indexes transcript content only", () => {
  it("ignores sidecar summary-only text and indexes transcript content", () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-"));
    cleanupPaths.add(dataDir);

    const piSessionId = randomUUID();
    const jsonlPath = join(dataDir, "session.jsonl");
    writeJsonl(
      jsonlPath,
      "Investigate search ranking",
      "The transcript mentions zebra transcript clue but not the external blocker phrase.",
    );

    const summaryPath = writeSummary(dataDir, piSessionId, {
      title: "Search summary indexing",
      thread: "Memory discovery",
      goal: "Make sidecar summaries searchable",
      status: "blocked",
      blockers: ["walrus token blocker in sidecar summary"],
    });
    cleanupPaths.add(summaryPath);

    const session = makeSession({ id: "sess-summary", piSessionFile: jsonlPath });
    const sessions = new Map([[session.id, session]]);
    const index = new SearchIndex(dataDir, (id) => sessions.get(id));
    cleanupPaths.add(join(dataDir, "session-search.db"));

    try {
      index.sync([session]);

      const transcriptResults = index.search("zebra transcript clue", "ws-1", 10);
      expect(transcriptResults).toHaveLength(1);
      expect(transcriptResults[0]?.sessionId).toBe(session.id);

      const summaryOnlyResults = index.search("walrus token blocker", "ws-1", 10);
      expect(summaryOnlyResults).toHaveLength(0);
    } finally {
      index.close();
    }
  });

  it("does not reindex when only an ignored sidecar summary changes", () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-"));
    cleanupPaths.add(dataDir);

    const piSessionId = randomUUID();
    const jsonlPath = join(dataDir, "session.jsonl");
    writeJsonl(
      jsonlPath,
      "Keep transcript stable",
      "This transcript never mentions the changing blocker keywords.",
    );

    const summaryPath = writeSummary(dataDir, piSessionId, {
      title: "Initial blocker",
      goal: "Prove sidecar summary is ignored by core index",
      status: "blocked",
      blockers: ["otter blocker"],
    });
    cleanupPaths.add(summaryPath);

    const session = makeSession({ id: "sess-reindex", piSessionFile: jsonlPath });
    const sessions = new Map([[session.id, session]]);
    const index = new SearchIndex(dataDir, (id) => sessions.get(id));
    cleanupPaths.add(join(dataDir, "session-search.db"));

    try {
      const first = index.sync([session]);
      expect(first.added).toBe(1);
      expect(index.search("otter blocker", "ws-1", 10)).toHaveLength(0);

      writeSummary(dataDir, piSessionId, {
        title: "Updated blocker",
        goal: "Prove sidecar summary is ignored by core index",
        status: "blocked",
        blockers: ["penguin blocker"],
      });
      const future = new Date(Date.now() + 5_000);
      utimesSync(summaryPath, future, future);

      const second = index.sync([session]);
      expect(second.reindexed).toBe(0);
      expect(second.skipped).toBe(1);
      expect(index.search("penguin blocker", "ws-1", 10)).toHaveLength(0);
    } finally {
      index.close();
    }
  });

  it("reindexes when session metadata changes even if transcript file is unchanged", () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-"));
    cleanupPaths.add(dataDir);

    const jsonlPath = join(dataDir, "session.jsonl");
    writeJsonl(jsonlPath, "keep transcript stable", "assistant transcript content");

    const session = makeSession({
      id: "sess-metadata",
      name: "oldtitletoken",
      piSessionFile: jsonlPath,
    });
    const sessions = new Map([[session.id, session]]);
    const index = new SearchIndex(dataDir, (id) => sessions.get(id));
    cleanupPaths.add(join(dataDir, "session-search.db"));

    try {
      const first = index.sync([session]);
      expect(first.added).toBe(1);
      expect(first.transcriptsRead).toBe(1);
      expect(first.transcriptBytesRead).toBeGreaterThan(0);
      expect(index.search("oldtitletoken", "ws-1", 10)).toHaveLength(1);

      session.name = "newtitletoken";

      const second = index.sync([session]);
      expect(second.reindexed).toBe(1);
      expect(second.skipped).toBe(0);
      expect(second.transcriptsRead).toBe(0);
      expect(second.transcriptBytesRead).toBe(0);
      expect(second.reusedIndexedTranscript).toBe(1);
      expect(index.search("newtitletoken", "ws-1", 10)).toHaveLength(1);
      expect(index.search("oldtitletoken", "ws-1", 10)).toHaveLength(0);
    } finally {
      index.close();
    }
  });

  it("indexes text from before a compaction, not the compaction summary", () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-"));
    cleanupPaths.add(dataDir);

    const jsonlPath = join(dataDir, "compacted-session.jsonl");
    writeRawJsonl(jsonlPath, [
      JSON.stringify({
        type: "message",
        id: "u1",
        parentId: null,
        timestamp: "2026-01-01T00:00:01Z",
        message: { role: "user", content: "hiddencompacttoken old user text" },
      }),
      JSON.stringify({
        type: "message",
        id: "a1",
        parentId: "u1",
        timestamp: "2026-01-01T00:00:02Z",
        message: {
          role: "assistant",
          content: [{ type: "text", text: "hiddenassistantcompacttoken" }],
        },
      }),
      JSON.stringify({
        type: "message",
        id: "u2",
        parentId: "a1",
        timestamp: "2026-01-01T00:00:03Z",
        message: { role: "user", content: "keptcompacttoken visible user text" },
      }),
      JSON.stringify({
        type: "message",
        id: "a2",
        parentId: "u2",
        timestamp: "2026-01-01T00:00:04Z",
        message: {
          role: "assistant",
          content: [{ type: "text", text: "keptassistantcompacttoken" }],
        },
      }),
      JSON.stringify({
        type: "compaction",
        id: "c1",
        parentId: "a2",
        timestamp: "2026-01-01T00:00:05Z",
        summary: "summarycompacttoken should not become indexed assistant text",
        firstKeptEntryId: "u2",
        tokensBefore: 12345,
      }),
      JSON.stringify({
        type: "message",
        id: "u3",
        parentId: "c1",
        timestamp: "2026-01-01T00:00:06Z",
        message: { role: "user", content: "postcompacttoken visible follow-up" },
      }),
      JSON.stringify({
        type: "message",
        id: "a3",
        parentId: "u3",
        timestamp: "2026-01-01T00:00:07Z",
        message: {
          role: "assistant",
          content: [{ type: "text", text: "postassistantcompacttoken" }],
        },
      }),
    ]);

    const session = makeSession({ id: "sess-compacted", piSessionFile: jsonlPath });
    const sessions = new Map([[session.id, session]]);
    const index = new SearchIndex(dataDir, (id) => sessions.get(id));
    cleanupPaths.add(join(dataDir, "session-search.db"));

    try {
      const result = index.sync([session]);
      expect(result.added).toBe(1);
      expect(result.transcriptsRead).toBe(1);
      expect(result.transcriptBytesRead).toBeGreaterThan(0);

      expect(index.search("hiddencompacttoken", "ws-1", 10)).toHaveLength(1);
      expect(index.search("hiddenassistantcompacttoken", "ws-1", 10)).toHaveLength(1);
      expect(index.search("summarycompacttoken", "ws-1", 10)).toHaveLength(0);
      expect(index.search("keptcompacttoken", "ws-1", 10)).toHaveLength(1);
      expect(index.search("keptassistantcompacttoken", "ws-1", 10)).toHaveLength(1);
      expect(index.search("postcompacttoken", "ws-1", 10)).toHaveLength(1);
      expect(index.search("postassistantcompacttoken", "ws-1", 10)).toHaveLength(1);
    } finally {
      index.close();
    }
  });

  it("indexes only the active latest branch in trace content", () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-"));
    cleanupPaths.add(dataDir);

    const jsonlPath = join(dataDir, "branched-session.jsonl");
    writeRawJsonl(jsonlPath, [
      JSON.stringify({
        type: "message",
        id: "u1",
        parentId: null,
        timestamp: "2026-01-01T00:00:01Z",
        message: { role: "user", content: "sharedbranchroot" },
      }),
      JSON.stringify({
        type: "message",
        id: "a1",
        parentId: "u1",
        timestamp: "2026-01-01T00:00:02Z",
        message: { role: "assistant", content: [{ type: "text", text: "sharedbranchanswer" }] },
      }),
      JSON.stringify({
        type: "message",
        id: "u2-inactive",
        parentId: "a1",
        timestamp: "2026-01-01T00:00:03Z",
        message: { role: "user", content: "inactivebranchtoken stale branch text" },
      }),
      JSON.stringify({
        type: "message",
        id: "u2-active",
        parentId: "a1",
        timestamp: "2026-01-01T00:00:04Z",
        message: { role: "user", content: "activebranchtoken latest branch text" },
      }),
      JSON.stringify({
        type: "message",
        id: "a2-active",
        parentId: "u2-active",
        timestamp: "2026-01-01T00:00:05Z",
        message: {
          role: "assistant",
          content: [{ type: "text", text: "activeassistantbranchtoken" }],
        },
      }),
    ]);

    const session = makeSession({ id: "sess-branched", piSessionFile: jsonlPath });
    const sessions = new Map([[session.id, session]]);
    const index = new SearchIndex(dataDir, (id) => sessions.get(id));
    cleanupPaths.add(join(dataDir, "session-search.db"));

    try {
      const result = index.sync([session]);
      expect(result.added).toBe(1);
      expect(result.transcriptsRead).toBe(1);
      expect(result.transcriptBytesRead).toBeGreaterThan(0);

      expect(index.search("inactivebranchtoken", "ws-1", 10)).toHaveLength(0);
      expect(index.search("activebranchtoken", "ws-1", 10)).toHaveLength(1);
      expect(index.search("activeassistantbranchtoken", "ws-1", 10)).toHaveLength(1);
      expect(index.search("sharedbranchroot", "ws-1", 10)).toHaveLength(1);
    } finally {
      index.close();
    }
  });

  it("skips a startup sync for a turn-end-indexed transcript whose mtime sits just under a millisecond", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-"));
    cleanupPaths.add(dataDir);

    const jsonlPath = join(dataDir, "session.jsonl");
    writeJsonl(jsonlPath, "boundary-mtime-token", "assistant answer token");
    // 999.927 µs past the millisecond: a float stat rounds up to the next millisecond while an
    // exact stat truncates, so two stat calls disagree about the same file.
    const mtimeSeconds = 1_700_000_000.0009999;
    utimesSync(jsonlPath, mtimeSeconds, mtimeSeconds);
    const exact = statSync(jsonlPath, { bigint: true });
    expect(Math.floor(statSync(jsonlPath).mtimeMs)).not.toBe(Number(exact.mtimeMs));

    const session = makeSession({ id: "sess-boundary-mtime", piSessionFile: jsonlPath });
    const sessions = new Map([[session.id, session]]);
    const index = new SearchIndex(dataDir, (id) => sessions.get(id));
    cleanupPaths.add(join(dataDir, "session-search.db"));

    try {
      await index.indexSession(session.id);
      expect(index.sync([session])).toMatchObject({
        reindexed: 0,
        skipped: 1,
        transcriptsRead: 0,
      });
    } finally {
      index.close();
    }
  });

  it("reindexes changed transcript content and updates search results", () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-"));
    cleanupPaths.add(dataDir);

    const jsonlPath = join(dataDir, "session.jsonl");
    writeJsonl(jsonlPath, "old-query-token", "assistant old answer token");

    const session = makeSession({ id: "sess-content", piSessionFile: jsonlPath });
    const sessions = new Map([[session.id, session]]);
    const index = new SearchIndex(dataDir, (id) => sessions.get(id));
    cleanupPaths.add(join(dataDir, "session-search.db"));

    try {
      const first = index.sync([session]);
      expect(first.added).toBe(1);
      expect(first.transcriptsRead).toBe(1);
      expect(index.search("old-query-token", "ws-1", 10)).toHaveLength(1);

      writeJsonl(jsonlPath, "new-query-token", "assistant new answer token");
      const future = new Date(Date.now() + 5_000);
      utimesSync(jsonlPath, future, future);

      const second = index.sync([session]);
      expect(second.reindexed).toBe(1);
      expect(second.transcriptsRead).toBe(1);
      expect(second.transcriptBytesRead).toBeGreaterThan(0);
      expect(second.reusedIndexedTranscript).toBe(0);
      expect(index.search("new-query-token", "ws-1", 10)).toHaveLength(1);
      expect(index.search("old-query-token", "ws-1", 10)).toHaveLength(0);
    } finally {
      index.close();
    }
  });

  it("parses large JSONL files incrementally and keeps the final line without newline", () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-"));
    cleanupPaths.add(dataDir);

    const jsonlPath = join(dataDir, "session.jsonl");
    const hugeIgnoredLine = JSON.stringify({
      type: "session",
      id: randomUUID(),
      cwd: "/tmp/search-test",
      note: "x".repeat(200_000),
    });
    writeRawJsonl(
      jsonlPath,
      [
        hugeIgnoredLine,
        "not valid json",
        JSON.stringify({
          type: "message",
          id: "a1",
          timestamp: new Date().toISOString(),
          message: {
            role: "assistant",
            content: [{ type: "toolCall", id: "tc-1", name: "late_tool_token", arguments: {} }],
          },
        }),
      ],
      false,
    );

    const session = makeSession({ id: "sess-streamed", piSessionFile: jsonlPath });
    const sessions = new Map([[session.id, session]]);
    const index = new SearchIndex(dataDir, (id) => sessions.get(id));
    cleanupPaths.add(join(dataDir, "session-search.db"));

    try {
      const result = index.sync([session]);
      expect(result.added).toBe(1);
      expect(result.transcriptsRead).toBe(1);
      expect(result.transcriptBytesRead).toBeGreaterThan(200_000);
      expect(index.search("late_tool_token", "ws-1", 10)).toHaveLength(1);
    } finally {
      index.close();
    }
  });

  it("filters by trace mtime and lists date ranges newest first without a query", () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-"));
    cleanupPaths.add(dataDir);

    const oldPath = join(dataDir, "old.jsonl");
    const newPath = join(dataDir, "new.jsonl");
    writeJsonl(oldPath, "date filter token", "old answer");
    writeJsonl(newPath, "date filter token", "new answer");

    const oldTime = new Date("2026-01-01T12:00:00Z");
    const newTime = new Date("2026-01-03T12:00:00Z");
    utimesSync(oldPath, oldTime, oldTime);
    utimesSync(newPath, newTime, newTime);

    const oldSession = makeSession({ id: "sess-old-date", piSessionFile: oldPath });
    const newSession = makeSession({ id: "sess-new-date", piSessionFile: newPath });
    const sessions = new Map([
      [oldSession.id, oldSession],
      [newSession.id, newSession],
    ]);

    const index = new SearchIndex(dataDir, (id) => sessions.get(id));
    cleanupPaths.add(join(dataDir, "session-search.db"));

    try {
      index.sync([oldSession, newSession]);

      const queried = index.search("date filter token", "ws-1", 10, {
        sinceMs: Date.parse("2026-01-02T00:00:00Z"),
      });
      expect(queried.map((result) => result.sessionId)).toEqual(["sess-new-date"]);

      const recent = index.search("", "ws-1", 10, {
        sinceMs: Date.parse("2026-01-01T00:00:00Z"),
        untilMs: Date.parse("2026-01-04T00:00:00Z"),
      });
      expect(recent.map((result) => result.sessionId)).toEqual(["sess-new-date", "sess-old-date"]);
    } finally {
      index.close();
    }
  });

  it("propagates no-query date listing database errors", () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-"));
    cleanupPaths.add(dataDir);

    const index = new SearchIndex(dataDir, () => undefined);
    cleanupPaths.add(join(dataDir, "session-search.db"));
    // Break the table under the index's prepared statement. (Querying after close() does not
    // fail everywhere: bun:sqlite keeps a closed database usable while statements remain.)
    const db = openDatabase(join(dataDir, "session-search.db"));
    try {
      db.exec("DROP TABLE fts_meta");
    } finally {
      db.close();
    }

    try {
      expect(() => index.search("", undefined, 10, { sinceMs: 0 })).toThrow();
    } finally {
      index.close();
    }
  });

  it("boosts newer sessions for equal-relevance query matches", () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-"));
    cleanupPaths.add(dataDir);

    const oldPath = join(dataDir, "old.jsonl");
    const newPath = join(dataDir, "new.jsonl");
    writeJsonl(oldPath, "recency boost token", "same relevance baseline");
    writeJsonl(newPath, "recency boost token", "same relevance baseline");

    const oldTime = new Date(Date.now() - 14 * 86_400_000);
    const newTime = new Date(Date.now() - 60_000);
    utimesSync(oldPath, oldTime, oldTime);
    utimesSync(newPath, newTime, newTime);

    const oldSession = makeSession({ id: "sess-old", piSessionFile: oldPath });
    const newSession = makeSession({ id: "sess-new", piSessionFile: newPath });
    const sessions = new Map([
      [oldSession.id, oldSession],
      [newSession.id, newSession],
    ]);

    const index = new SearchIndex(dataDir, (id) => sessions.get(id));
    cleanupPaths.add(join(dataDir, "session-search.db"));

    try {
      index.sync([oldSession, newSession]);
      const results = index.search("recency boost token", "ws-1", 10);
      expect(results.map((r) => r.sessionId)).toEqual(["sess-new", "sess-old"]);
    } finally {
      index.close();
    }
  });

  it("reopens an intact index and skips unchanged transcript work", () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-reopen-"));
    cleanupPaths.add(dataDir);
    const jsonlPath = join(dataDir, "session.jsonl");
    writeJsonl(jsonlPath, "durable reopen token", "durable assistant token");
    const session = makeSession({ id: "sess-reopen", piSessionFile: jsonlPath });
    const sessions = new Map([[session.id, session]]);

    const firstIndex = new SearchIndex(dataDir, (id) => sessions.get(id));
    expect(firstIndex.sync([session])).toMatchObject({ added: 1, transcriptsRead: 1 });
    firstIndex.close();

    const reopened = new SearchIndex(dataDir, (id) => sessions.get(id));
    try {
      expect(reopened.search("durable reopen token", "ws-1", 10)).toHaveLength(1);
      expect(reopened.sync([session])).toMatchObject({
        added: 0,
        reindexed: 0,
        skipped: 1,
        transcriptsRead: 0,
        transcriptBytesRead: 0,
      });
    } finally {
      reopened.close();
    }
  });

  it("re-extracts v7 rows that indexed only post-compaction text, once", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-schema-v8-"));
    cleanupPaths.add(dataDir);
    const jsonlPath = join(dataDir, "session.jsonl");
    const compaction = JSON.stringify({
      type: "compaction",
      id: "c1",
      parentId: "a1",
      timestamp: "2026-01-01T00:00:05.000Z",
      summary: "compacted",
      firstKeptEntryId: "a1",
      tokensBefore: 10,
    });
    writeFileSync(
      jsonlPath,
      transcriptLine("u1", null, "user", "legacyearlyphrase") +
        transcriptLine("a1", "u1", "assistant", "reply") +
        compaction +
        "\n" +
        transcriptLine("u2", "c1", "user", "legacylatephrase"),
    );
    const session = makeSession({ id: "sess-v7", piSessionFile: jsonlPath });
    const sessions = new Map([[session.id, session]]);

    const firstIndex = new SearchIndex(dataDir, (id) => sessions.get(id));
    await firstIndex.indexSession(session.id);
    firstIndex.close();

    // A v7 row as the old extractor wrote it: only the text after the compaction, fingerprint intact.
    const db = openDatabase(join(dataDir, "session-search.db"));
    try {
      db.prepare(
        "UPDATE session_fts SET user_messages = 'legacylatephrase' WHERE session_id = ?",
      ).run(session.id);
      db.prepare("UPDATE fts_schema SET value = '7' WHERE key = 'version'").run();
    } finally {
      db.close();
    }

    const migrated = new SearchIndex(dataDir, (id) => sessions.get(id));
    try {
      expect(migrated.search("legacyearlyphrase", "ws-1", 10)).toEqual([]);
      expect(migrated.sync([session])).toMatchObject({ reindexed: 1, transcriptsRead: 1 });
      expect(migrated.search("legacyearlyphrase", "ws-1", 10)).toHaveLength(1);
      expect(migrated.sync([session])).toMatchObject({ skipped: 1, transcriptsRead: 0 });
    } finally {
      migrated.close();
    }
  });

  it("re-extracts v5 rows that indexed inline media, once", () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-schema-v6-"));
    cleanupPaths.add(dataDir);
    const jsonlPath = join(dataDir, "session.jsonl");
    writeJsonl(jsonlPath, "media migrate token", "assistant reply");
    const session = makeSession({ id: "sess-media", piSessionFile: jsonlPath });
    const sessions = new Map([[session.id, session]]);

    const firstIndex = new SearchIndex(dataDir, (id) => sessions.get(id));
    firstIndex.sync([session]);
    firstIndex.close();

    // A v5 row: screenshot base64 indexed in place of the text it displaced.
    const db = openDatabase(join(dataDir, "session-search.db"));
    try {
      db.prepare("UPDATE session_fts SET user_messages = ? WHERE session_id = ?").run(
        "see\ndata:image/png;base64,legacymediatoken",
        session.id,
      );
      db.prepare("UPDATE fts_schema SET value = '5' WHERE key = 'version'").run();
    } finally {
      db.close();
    }

    const migrated = new SearchIndex(dataDir, (id) => sessions.get(id));
    try {
      expect(migrated.sync([session])).toMatchObject({ reindexed: 1, transcriptsRead: 1 });
      expect(migrated.search("legacymediatoken", "ws-1", 10)).toEqual([]);
      expect(migrated.search("media migrate token", "ws-1", 10)).toHaveLength(1);
      expect(migrated.sync([session])).toMatchObject({ skipped: 1, transcriptsRead: 0 });
    } finally {
      migrated.close();
    }
  });

  it("rebuilds an interrupted schema upgrade and repopulates idempotently", () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-schema-rebuild-"));
    cleanupPaths.add(dataDir);
    const jsonlPath = join(dataDir, "session.jsonl");
    writeJsonl(jsonlPath, "schema rebuild token", "recovered index content");
    const session = makeSession({ id: "sess-schema-rebuild", piSessionFile: jsonlPath });
    const sessions = new Map([[session.id, session]]);

    const firstIndex = new SearchIndex(dataDir, (id) => sessions.get(id));
    firstIndex.sync([session]);
    firstIndex.close();

    const db = openDatabase(join(dataDir, "session-search.db"));
    try {
      db.prepare("UPDATE fts_schema SET value = ? WHERE key = 'version'").run("2");
    } finally {
      db.close();
    }

    const rebuilt = new SearchIndex(dataDir, (id) => sessions.get(id));
    expect(rebuilt.search("schema rebuild token", "ws-1", 10)).toEqual([]);
    expect(rebuilt.sync([session])).toMatchObject({ added: 1, reindexed: 0 });
    expect(rebuilt.search("schema rebuild token", "ws-1", 10)).toHaveLength(1);
    rebuilt.close();

    const reopened = new SearchIndex(dataDir, (id) => sessions.get(id));
    try {
      expect(reopened.sync([session])).toMatchObject({ added: 0, reindexed: 0, skipped: 1 });
      expect(reopened.search("schema rebuild token", "ws-1", 10)).toHaveLength(1);
    } finally {
      reopened.close();
    }
  });

  it("migrates v3 fts_meta identity columns without rebuilding FTS", () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-schema-v4-"));
    cleanupPaths.add(dataDir);
    const jsonlPath = join(dataDir, "session.jsonl");
    writeJsonl(jsonlPath, "v4 migrate token", "kept transcript content");
    const session = makeSession({
      id: "sess-v4-migrate",
      name: "Original title token",
      piSessionFile: jsonlPath,
    });
    const sessions = new Map([[session.id, session]]);

    const firstIndex = new SearchIndex(dataDir, (id) => sessions.get(id));
    firstIndex.sync([session]);
    firstIndex.close();

    const db = openDatabase(join(dataDir, "session-search.db"));
    const ftsCountBefore = (
      db.prepare("SELECT COUNT(*) AS n FROM session_fts").get() as {
        n: number;
      }
    ).n;
    try {
      db.exec(`
        CREATE TABLE fts_meta_v3 (
          session_id TEXT PRIMARY KEY,
          jsonl_path TEXT,
          jsonl_mtime_ms INTEGER,
          jsonl_size INTEGER,
          indexed_at INTEGER
        );
        INSERT INTO fts_meta_v3
          SELECT session_id, jsonl_path, jsonl_mtime_ms, jsonl_size, indexed_at
          FROM fts_meta;
        DROP TABLE fts_meta;
        ALTER TABLE fts_meta_v3 RENAME TO fts_meta;
        UPDATE fts_schema SET value = '3' WHERE key = 'version';
      `);
    } finally {
      db.close();
    }

    const migrated = new SearchIndex(dataDir, (id) => sessions.get(id));
    try {
      expect(migrated.search("v4 migrate token", "ws-1", 10)).toHaveLength(1);
      // The upgrade keeps the FTS rows searchable; the sync then re-extracts the row once for v8.
      expect(migrated.sync([session])).toMatchObject({
        added: 0,
        reindexed: 1,
        skipped: 0,
        transcriptsRead: 1,
      });
      expect(migrated.sync([session])).toMatchObject({ skipped: 1, transcriptsRead: 0 });
    } finally {
      migrated.close();
    }

    const after = openDatabase(join(dataDir, "session-search.db"));
    try {
      const version = after.prepare("SELECT value FROM fts_schema WHERE key = 'version'").get() as {
        value: string;
      };
      const columns = (
        after.prepare("PRAGMA table_info(fts_meta)").all() as Array<{ name: string }>
      ).map((row) => row.name);
      const ftsCountAfter = (
        after.prepare("SELECT COUNT(*) AS n FROM session_fts").get() as { n: number }
      ).n;
      const meta = after
        .prepare("SELECT workspace_id, title FROM fts_meta WHERE session_id = ?")
        .get(session.id) as { workspace_id: string; title: string };
      expect(version.value).toBe("8");
      expect(columns).toEqual(
        expect.arrayContaining([
          "workspace_id",
          "title",
          "jsonl_path",
          "jsonl_mtime_ms",
          "durable_marker",
          "jsonl_offset",
          "jsonl_leaf_id",
        ]),
      );
      expect(ftsCountAfter).toBe(ftsCountBefore);
      expect(meta.workspace_id).toBe("ws-1");
      expect(meta.title).toContain("Original title token");
    } finally {
      after.close();
    }
  });

  it("reindexes a title change from fts_meta without rereading the transcript", () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-title-reuse-"));
    cleanupPaths.add(dataDir);
    const jsonlPath = join(dataDir, "session.jsonl");
    writeJsonl(jsonlPath, "stable transcript token", "unchanged assistant token");
    const session = makeSession({
      id: "sess-title-reuse",
      name: "Old title token",
      piSessionFile: jsonlPath,
    });
    const sessions = new Map([[session.id, session]]);
    const index = new SearchIndex(dataDir, (id) => sessions.get(id));

    try {
      expect(index.sync([session])).toMatchObject({ added: 1, transcriptsRead: 1 });
      sessions.set(session.id, { ...session, name: "New title token" });
      expect(index.sync([session])).toMatchObject({
        added: 0,
        reindexed: 1,
        skipped: 0,
        reusedIndexedTranscript: 1,
        transcriptsRead: 0,
      });
      expect(index.search("stable transcript token", "ws-1", 10)).toHaveLength(1);
      expect(index.search("New title token", "ws-1", 10)).toHaveLength(1);
    } finally {
      index.close();
    }
  });

  it("repairs interrupted FTS/meta pairs and removes orphan rows", () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-pair-repair-"));
    cleanupPaths.add(dataDir);
    const firstPath = join(dataDir, "first.jsonl");
    const secondPath = join(dataDir, "second.jsonl");
    writeJsonl(firstPath, "meta-only repair token", "first");
    writeJsonl(secondPath, "fts-only repair token", "second");
    const first = makeSession({ id: "sess-meta-only", piSessionFile: firstPath });
    const second = makeSession({ id: "sess-fts-only", piSessionFile: secondPath });
    const orphan = makeSession({ id: "sess-orphan", name: "orphan cleanup token" });
    const sessions = new Map([
      [first.id, first],
      [second.id, second],
      [orphan.id, orphan],
    ]);

    const index = new SearchIndex(dataDir, (id) => sessions.get(id));
    index.sync([first, second, orphan]);
    index.close();

    const db = openDatabase(join(dataDir, "session-search.db"));
    try {
      db.prepare("DELETE FROM session_fts WHERE session_id = ?").run(first.id);
      db.prepare("DELETE FROM fts_meta WHERE session_id = ?").run(second.id);
    } finally {
      db.close();
    }
    sessions.delete(orphan.id);

    const repaired = new SearchIndex(dataDir, (id) => sessions.get(id));
    try {
      const result = repaired.sync([first, second]);
      expect(result).toMatchObject({ added: 1, reindexed: 1, removed: 1 });
      expect(repaired.search("meta-only repair token", "ws-1", 10)).toHaveLength(1);
      expect(repaired.search("fts-only repair token", "ws-1", 10)).toHaveLength(1);
      expect(repaired.search("orphan cleanup token", "ws-1", 10)).toEqual([]);
    } finally {
      repaired.close();
    }
  });

  it("supports explicit OR in quoted phrase queries", () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-"));
    cleanupPaths.add(dataDir);

    const bugPath = join(dataDir, "bug.jsonl");
    const architecturePath = join(dataDir, "arch.jsonl");
    writeJsonl(bugPath, "bug hunt findings", "fixed flaky search behavior");
    writeJsonl(architecturePath, "architecture doc outline", "notes on leaky abstractions");

    const bugSession = makeSession({ id: "sess-bug", piSessionFile: bugPath });
    const architectureSession = makeSession({ id: "sess-arch", piSessionFile: architecturePath });
    const sessions = new Map([
      [bugSession.id, bugSession],
      [architectureSession.id, architectureSession],
    ]);

    const index = new SearchIndex(dataDir, (id) => sessions.get(id));
    cleanupPaths.add(join(dataDir, "session-search.db"));

    try {
      index.sync([bugSession, architectureSession]);
      const results = index.search('"bug hunt" OR "architecture doc"', "ws-1", 10);
      expect(results.map((result) => result.sessionId).sort()).toEqual(["sess-arch", "sess-bug"]);

      const lowercaseResults = index.search('"bug hunt" or "architecture doc"', "ws-1", 10);
      expect(lowercaseResults.map((result) => result.sessionId).sort()).toEqual([
        "sess-arch",
        "sess-bug",
      ]);
    } finally {
      index.close();
    }
  });
});

describe("SearchIndex background sync", () => {
  it("uses the live session when storage replaces a snapshot during warming", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-background-live-replacement-"));
    cleanupPaths.add(dataDir);

    const snapshotFirst = makeFileSession(
      dataDir,
      "live-replacement-first",
      "first warming token",
      "first answer",
    );
    const snapshotPath = join(dataDir, "live-replacement-snapshot.jsonl");
    const livePath = join(dataDir, "live-replacement-live.jsonl");
    writeJsonl(snapshotPath, "snapshot old content token", "snapshot old answer");
    writeJsonl(livePath, "live updated content token", "live updated answer");
    const snapshotTarget = makeSession({
      id: "live-replacement-target",
      workspaceId: "ws-snapshot",
      name: "snapshot title token",
      firstMessage: "snapshot first message",
      piSessionFile: snapshotPath,
    });
    const liveTargetBeforeReplacement = cloneSession(snapshotTarget);
    const liveSessions = new Map<string, Session>([
      [snapshotFirst.id, cloneSession(snapshotFirst)],
      [snapshotTarget.id, liveTargetBeforeReplacement],
    ]);
    expect(liveSessions.get(snapshotTarget.id)).not.toBe(snapshotTarget);

    const index = new SearchIndex(dataDir, (id) => liveSessions.get(id));
    let releaseYield: (() => void) | undefined;
    let notifyYield!: () => void;
    const yieldStarted = new Promise<void>((resolve) => {
      notifyYield = resolve;
    });
    const yieldGate = new Promise<void>((resolve) => {
      releaseYield = resolve;
    });

    try {
      const syncPromise = index.startBackgroundSync([snapshotFirst, snapshotTarget], {
        batchSize: 1,
        yieldToEventLoop: async () => {
          notifyYield();
          await yieldGate;
        },
      });

      await yieldStarted;
      liveSessions.set(snapshotTarget.id, {
        ...liveTargetBeforeReplacement,
        workspaceId: "ws-live",
        name: "live title token",
        firstMessage: "live first message",
        piSessionFile: livePath,
      });
      releaseYield?.();

      const result = await syncPromise;
      expect(result).toMatchObject({ added: 2, sessionsChecked: 2, cancelled: false });

      expect(index.search("live updated content token", "ws-live", 10)).toMatchObject([
        {
          sessionId: snapshotTarget.id,
          workspaceId: "ws-live",
          title: "live title token live first message",
        },
      ]);
      expect(index.search("snapshot old content token", "ws-snapshot", 10)).toEqual([]);

      const db = openDatabase(join(dataDir, "session-search.db"));
      try {
        const metadata = db
          .prepare("SELECT jsonl_path FROM fts_meta WHERE session_id = ?")
          .get(snapshotTarget.id) as { jsonl_path: string } | undefined;
        expect(metadata?.jsonl_path).toBe(livePath);
      } finally {
        db.close();
      }
    } finally {
      releaseYield?.();
      index.close();
    }
  });

  it("yields between bounded batches", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-background-yield-"));
    cleanupPaths.add(dataDir);

    const sessions = [
      makeFileSession(dataDir, "background-yield-1", "yieldone", "answerone"),
      makeFileSession(dataDir, "background-yield-2", "yieldtwo", "answertwo"),
      makeFileSession(dataDir, "background-yield-3", "yieldthree", "answerthree"),
    ];
    const sessionMap = new Map(sessions.map((session) => [session.id, session]));
    const index = new SearchIndex(dataDir, (id) => sessionMap.get(id));

    try {
      let yieldCount = 0;
      const result = await index.startBackgroundSync(sessions, {
        batchSize: 1,
        yieldToEventLoop: async () => {
          yieldCount++;
        },
      });

      expect(yieldCount).toBe(2);
      expect(result).toMatchObject({
        added: 3,
        sessionsChecked: 3,
        cancelled: false,
      });
      expect(result.maxBatchMs).toBeGreaterThanOrEqual(0);
    } finally {
      index.close();
    }
  });

  it("lets other event-loop work run before background sync completes", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-background-event-loop-"));
    cleanupPaths.add(dataDir);

    const sessions = [
      makeFileSession(dataDir, "event-loop-1", "eventloopone", "answerone"),
      makeFileSession(dataDir, "event-loop-2", "eventlooptwo", "answertwo"),
      makeFileSession(dataDir, "event-loop-3", "eventloopthree", "answerthree"),
    ];
    const sessionMap = new Map(sessions.map((session) => [session.id, session]));
    const index = new SearchIndex(dataDir, (id) => sessionMap.get(id));

    try {
      let syncComplete = false;
      const otherWork = new Promise<boolean>((resolve) => {
        setImmediate(() => resolve(!syncComplete));
      });

      const syncPromise = index.startBackgroundSync(sessions, { batchSize: 1 });
      expect(await otherWork).toBe(true);
      await syncPromise;
      syncComplete = true;
    } finally {
      index.close();
    }
  });

  it("matches blocking sync for added, updated, and deleted sessions", async () => {
    const blockingDir = mkdtempSync(join(tmpdir(), "search-index-background-blocking-"));
    const backgroundDir = mkdtempSync(join(tmpdir(), "search-index-background-equivalent-"));
    cleanupPaths.add(blockingDir);
    cleanupPaths.add(backgroundDir);

    const buildFixture = (dataDir: string) => {
      const updatedSeed = makeFileSession(
        dataDir,
        "equivalent-updated",
        "oldcontenttoken",
        "oldassistanttoken",
        { name: "oldtitletoken" },
      );
      const unchangedSeed = makeFileSession(
        dataDir,
        "equivalent-unchanged",
        "unchangedcontenttoken",
        "unchangedassistanttoken",
      );
      const deletedSeed = makeFileSession(
        dataDir,
        "equivalent-deleted",
        "deletedcontenttoken",
        "deletedassistanttoken",
      );
      const addedSeed = makeFileSession(
        dataDir,
        "equivalent-added",
        "addedcontenttoken",
        "addedassistanttoken",
        { name: "newtitletoken" },
      );
      const updated = cloneSession(updatedSeed);
      const unchanged = cloneSession(unchangedSeed);
      const deleted = cloneSession(deletedSeed);
      const added = cloneSession(addedSeed);
      return {
        updated,
        deleted,
        initial: [
          cloneSession(updatedSeed),
          cloneSession(unchangedSeed),
          cloneSession(deletedSeed),
        ],
        current: [cloneSession(updatedSeed), cloneSession(unchangedSeed), cloneSession(addedSeed)],
        liveSessions: new Map(
          [updated, unchanged, deleted, added].map((session) => [session.id, session]),
        ),
      };
    };

    const blockingFixture = buildFixture(blockingDir);
    const backgroundFixture = buildFixture(backgroundDir);
    expect(blockingFixture.initial[0]).not.toBe(blockingFixture.current[0]);
    expect(blockingFixture.current[0]).not.toBe(blockingFixture.updated);
    const blockingMap = blockingFixture.liveSessions;
    const backgroundMap = backgroundFixture.liveSessions;
    const blocking = new SearchIndex(blockingDir, (id) => blockingMap.get(id));
    const background = new SearchIndex(backgroundDir, (id) => backgroundMap.get(id));

    try {
      blocking.sync(blockingFixture.initial);
      background.sync(backgroundFixture.initial);

      blockingFixture.updated.name = "newupdatedtitletoken";
      backgroundFixture.updated.name = "newupdatedtitletoken";
      writeJsonl(blockingFixture.updated.piSessionFile!, "newcontenttoken", "newassistanttoken");
      writeJsonl(backgroundFixture.updated.piSessionFile!, "newcontenttoken", "newassistanttoken");
      const future = new Date(Date.now() + 5_000);
      utimesSync(blockingFixture.updated.piSessionFile!, future, future);
      utimesSync(backgroundFixture.updated.piSessionFile!, future, future);

      // Real deletes remove the session from storage before the next sync snapshot.
      // Keep the mock maps honest so background orphan checks match production.
      blockingMap.delete(blockingFixture.deleted.id);
      backgroundMap.delete(backgroundFixture.deleted.id);

      const blockingResult = blocking.sync(blockingFixture.current);
      const backgroundResult = await background.startBackgroundSync(backgroundFixture.current, {
        batchSize: 1,
      });

      expect(backgroundResult).toMatchObject({
        added: blockingResult.added,
        reindexed: blockingResult.reindexed,
        removed: blockingResult.removed,
        skipped: blockingResult.skipped,
        transcriptsRead: blockingResult.transcriptsRead,
        transcriptBytesRead: blockingResult.transcriptBytesRead,
        reusedIndexedTranscript: blockingResult.reusedIndexedTranscript,
        transcriptsReindexed: blockingResult.transcriptsReindexed,
        sessionsChecked: 3,
        cancelled: false,
      });

      for (const query of [
        "newcontenttoken",
        "newupdatedtitletoken",
        "addedcontenttoken",
        "deletedcontenttoken",
      ]) {
        const blockingResults = blocking
          .search(query, "ws-1", 10)
          .map(({ sessionId, workspaceId, title }) => ({ sessionId, workspaceId, title }));
        const backgroundResults = background
          .search(query, "ws-1", 10)
          .map(({ sessionId, workspaceId, title }) => ({ sessionId, workspaceId, title }));
        expect(backgroundResults).toEqual(blockingResults);
      }
      expect(background.search("deletedcontenttoken", "ws-1", 10)).toEqual([]);
    } finally {
      blocking.close();
      background.close();
    }
  });

  it("cancels after close without continuing later batches or throwing", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-background-cancel-"));
    cleanupPaths.add(dataDir);

    const sessions = [
      makeFileSession(dataDir, "cancel-first", "cancelfirsttoken", "firstanswer"),
      makeFileSession(dataDir, "cancel-second", "cancelsecondtoken", "secondanswer"),
      makeFileSession(dataDir, "cancel-third", "cancelthirdtoken", "thirdanswer"),
    ];
    const sessionMap = new Map(sessions.map((session) => [session.id, session]));
    const index = new SearchIndex(dataDir, (id) => sessionMap.get(id));

    let releaseYield!: () => void;
    let notifyYield!: () => void;
    const yieldStarted = new Promise<void>((resolve) => {
      notifyYield = resolve;
    });
    const yieldGate = new Promise<void>((resolve) => {
      releaseYield = resolve;
    });

    const syncPromise = index.startBackgroundSync(sessions, {
      batchSize: 1,
      yieldToEventLoop: async () => {
        notifyYield();
        await yieldGate;
      },
    });

    await yieldStarted;
    index.close();
    releaseYield();

    const result = await syncPromise;
    expect(result).toMatchObject({
      cancelled: true,
      sessionsChecked: 1,
    });

    const reopened = new SearchIndex(dataDir, (id) => sessionMap.get(id));
    try {
      expect(reopened.search("cancelfirsttoken", "ws-1", 10)).toHaveLength(1);
      expect(reopened.search("cancelsecondtoken", "ws-1", 10)).toEqual([]);
      expect(reopened.search("cancelthirdtoken", "ws-1", 10)).toEqual([]);
    } finally {
      reopened.close();
    }
  });

  it("reads a long file in chunks to the same fields as one whole read", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-background-chunks-"));
    cleanupPaths.add(dataDir);
    const jsonlPath = join(dataDir, "long.jsonl");

    // One answer spans the 1 MiB read boundary, which falls inside a two-byte character of its
    // multi-byte tail; that tail is the newest text, so the capped field keeps all of it.
    const first = transcriptLine("u1", null, "user", "chunkstarttoken");
    const shape = transcriptLine("a1", "u1", "assistant", "@@", "read");
    const before =
      Buffer.byteLength(first) + Buffer.byteLength(shape.slice(0, shape.indexOf("@@")));
    const tail = "é😀".repeat(20_000);
    const fillerBytes = 1024 * 1024 - before - 30_001;
    const filler = "filler ".repeat(Math.ceil(fillerBytes / 7)).slice(0, fillerBytes);
    writeFileSync(
      jsonlPath,
      first +
        transcriptLine("a1", "u1", "assistant", filler + tail, "read") +
        // The last line has no trailing newline.
        transcriptLine("u2", "a1", "user", "chunkendtoken").trimEnd(),
    );
    const session = makeSession({ id: "chunked", piSessionFile: jsonlPath });
    const index = new SearchIndex(dataDir, () => session);
    await index.startBackgroundSync([session]);
    index.close();

    const fields = indexedTranscriptFields(dataDir, session.id);
    expect(fields?.assistant_messages.endsWith(tail)).toBe(true);
    expect(fields?.user_messages).toBe("chunkstarttoken\nchunkendtoken");
    expect(fields).toEqual(fullIndexFields(session));
  });

  it("keeps a row a turn end rewrites while startup still scans for stray rows", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-background-scan-"));
    cleanupPaths.add(dataDir);

    // Enough rows that the scan for stray FTS rows takes several event-loop turns.
    const sessions = Array.from({ length: 600 }, (_, n) =>
      makeFileSession(dataDir, `scan-${n}`, `scanuser${n}`, `scananswer${n}`),
    );
    const sessionMap = new Map(sessions.map((session) => [session.id, session]));
    const index = new SearchIndex(dataDir, (id) => sessionMap.get(id));
    index.sync(sessions);

    // The first session's row is early in the scan. Its turn end replaces it with a new row
    // the scan has not reached yet.
    const rewritten = sessions[0]!;
    let turnEnd: Promise<void> | undefined;
    const result = await index.startBackgroundSync(sessions, {
      yieldToEventLoop: async () => {
        if (turnEnd) return;
        writeJsonl(rewritten.piSessionFile!, "scanuser0 rewrittenturntoken", "scananswer0");
        turnEnd = index.indexSession(rewritten.id);
        await turnEnd;
      },
    });

    expect(turnEnd).toBeDefined();
    expect(result.cancelled).toBe(false);
    expect(index.search("rewrittenturntoken", "ws-1", 10).map((hit) => hit.sessionId)).toEqual([
      rewritten.id,
    ]);
    expect(index.search("scanuser599", "ws-1", 10)).toHaveLength(1);
    index.close();
  });

  it("keeps sessions indexed live during warming out of the orphan sweep", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-background-live-orphan-"));
    cleanupPaths.add(dataDir);

    const snapshotSessions = [
      makeFileSession(dataDir, "live-orphan-a", "liveorphana", "answera"),
      makeFileSession(dataDir, "live-orphan-b", "liveorphanb", "answerb"),
    ];
    // Seed a true orphan so the sweep still has something real to remove.
    const staleOrphan = makeFileSession(
      dataDir,
      "live-orphan-stale",
      "liveorphanstale",
      "answerstale",
    );
    const sessionMap = new Map(
      [...snapshotSessions, staleOrphan].map((session) => [session.id, session]),
    );
    const index = new SearchIndex(dataDir, (id) => sessionMap.get(id));

    let releaseYield!: () => void;
    let notifyYield!: () => void;
    const yieldStarted = new Promise<void>((resolve) => {
      notifyYield = resolve;
    });
    const yieldGate = new Promise<void>((resolve) => {
      releaseYield = resolve;
    });

    try {
      index.sync([...snapshotSessions, staleOrphan]);
      sessionMap.delete(staleOrphan.id);
      if (staleOrphan.piSessionFile) unlinkSync(staleOrphan.piSessionFile);

      const syncPromise = index.startBackgroundSync(snapshotSessions, {
        batchSize: 1,
        yieldToEventLoop: async () => {
          notifyYield();
          await yieldGate;
        },
      });

      await yieldStarted;

      // Simulate agent_end for a session created after the startup snapshot.
      const liveCreated = makeFileSession(
        dataDir,
        "live-orphan-new",
        "liveorphannewtoken",
        "answernew",
        { name: "live new session title" },
      );
      sessionMap.set(liveCreated.id, liveCreated);
      await index.indexSession(liveCreated.id);

      expect(index.search("liveorphannewtoken", "ws-1", 10)).toHaveLength(1);

      releaseYield();
      const result = await syncPromise;

      expect(result.cancelled).toBe(false);
      expect(result.removed).toBe(1);
      expect(index.search("liveorphannewtoken", "ws-1", 10)).toHaveLength(1);
      expect(index.search("liveorphanstale", "ws-1", 10)).toEqual([]);
      expect(index.search("liveorphana", "ws-1", 10)).toHaveLength(1);
    } finally {
      index.close();
    }
  });

  it("does not delete a session recreated after orphan discovery", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-background-recreated-orphan-"));
    cleanupPaths.add(dataDir);

    const orphan = makeFileSession(
      dataDir,
      "recreated-orphan",
      "orphan content token",
      "orphan answer",
      { name: "orphan title token" },
    );
    const liveSessions = new Map([[orphan.id, orphan]]);
    const index = new SearchIndex(dataDir, (id) => liveSessions.get(id));

    try {
      index.sync([orphan]);
      liveSessions.delete(orphan.id);
      const recreated = makeFileSession(
        dataDir,
        orphan.id,
        "recreated content token",
        "recreated answer",
        { name: "recreated title token" },
      );

      const result = await index.startBackgroundSync([], {
        yieldToEventLoop: async () => {
          liveSessions.set(recreated.id, recreated);
          await index.indexSession(recreated.id);
        },
      });

      expect(result).toMatchObject({ removed: 0, sessionsChecked: 0, cancelled: false });
      expect(index.search("recreated content token", "ws-1", 10)).toMatchObject([
        { sessionId: recreated.id, title: "recreated title token" },
      ]);
    } finally {
      index.close();
    }
  });

  it("does not resurrect a session deleted while background sync is yielding", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-background-delete-ghost-"));
    cleanupPaths.add(dataDir);

    const keep = makeFileSession(dataDir, "ghost-keep", "ghostkeeptoken", "keepanswer", {
      name: "keep title token",
    });
    const doomed = makeFileSession(dataDir, "ghost-doomed", "ghostdoomedtoken", "doomedanswer", {
      name: "doomed title token",
    });
    const sessionMap = new Map([keep, doomed].map((session) => [session.id, session]));
    const index = new SearchIndex(dataDir, (id) => sessionMap.get(id));

    let releaseYield!: () => void;
    let notifyYield!: () => void;
    const yieldStarted = new Promise<void>((resolve) => {
      notifyYield = resolve;
    });
    const yieldGate = new Promise<void>((resolve) => {
      releaseYield = resolve;
    });

    try {
      index.sync([keep, doomed]);
      expect(index.search("doomed title token", "ws-1", 10)).toHaveLength(1);

      const syncPromise = index.startBackgroundSync([keep, doomed], {
        batchSize: 1,
        yieldToEventLoop: async () => {
          notifyYield();
          await yieldGate;
        },
      });

      await yieldStarted;

      // Lifecycle delete: remove file + storage + index row while warming still holds doomed.
      if (doomed.piSessionFile) unlinkSync(doomed.piSessionFile);
      sessionMap.delete(doomed.id);
      index.deleteSession(doomed.id);
      expect(index.search("doomed title token", "ws-1", 10)).toEqual([]);
      expect(index.search("ghostdoomedtoken", "ws-1", 10)).toEqual([]);

      releaseYield();
      const result = await syncPromise;

      expect(result.cancelled).toBe(false);
      expect(index.search("doomed title token", "ws-1", 10)).toEqual([]);
      expect(index.search("ghostdoomedtoken", "ws-1", 10)).toEqual([]);
      expect(index.search("ghostkeeptoken", "ws-1", 10)).toHaveLength(1);

      const db = openDatabase(join(dataDir, "session-search.db"));
      try {
        const fts = db
          .prepare("SELECT session_id FROM session_fts WHERE session_id = ?")
          .all(doomed.id) as { session_id: string }[];
        const meta = db
          .prepare("SELECT session_id FROM fts_meta WHERE session_id = ?")
          .all(doomed.id) as { session_id: string }[];
        expect(fts).toEqual([]);
        expect(meta).toEqual([]);
      } finally {
        db.close();
      }
    } finally {
      index.close();
    }
  });

  it("returns the in-flight promise when startBackgroundSync is called twice", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-background-double-start-"));
    cleanupPaths.add(dataDir);

    const sessions = [
      makeFileSession(dataDir, "double-a", "doubleatoken", "answera"),
      makeFileSession(dataDir, "double-b", "doublebtoken", "answerb"),
    ];
    const sessionMap = new Map(sessions.map((session) => [session.id, session]));
    const index = new SearchIndex(dataDir, (id) => sessionMap.get(id));

    let releaseYield!: () => void;
    let notifyYield!: () => void;
    let yieldCount = 0;
    const yieldStarted = new Promise<void>((resolve) => {
      notifyYield = resolve;
    });
    const yieldGate = new Promise<void>((resolve) => {
      releaseYield = resolve;
    });

    try {
      const first = index.startBackgroundSync(sessions, {
        batchSize: 1,
        yieldToEventLoop: async () => {
          yieldCount++;
          notifyYield();
          await yieldGate;
        },
      });
      const second = index.startBackgroundSync(
        [makeFileSession(dataDir, "double-ignored", "ignoredtoken", "ignored")],
        { batchSize: 1 },
      );

      expect(second).toBe(first);

      await yieldStarted;
      releaseYield();
      const result = await first;

      expect(result).toMatchObject({
        added: 2,
        sessionsChecked: 2,
        cancelled: false,
      });
      expect(yieldCount).toBe(1);
      expect(index.search("doubleatoken", "ws-1", 10)).toHaveLength(1);
      expect(index.search("ignoredtoken", "ws-1", 10)).toEqual([]);
    } finally {
      index.close();
    }
  });

  it("resolves cancelled when startBackgroundSync is called after close", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-background-after-close-"));
    cleanupPaths.add(dataDir);

    const session = makeFileSession(dataDir, "after-close", "afterclosetoken", "answer");
    const sessionMap = new Map([[session.id, session]]);
    const index = new SearchIndex(dataDir, (id) => sessionMap.get(id));
    index.close();

    const result = await index.startBackgroundSync([session], { batchSize: 1 });
    expect(result).toEqual({
      reindexed: 0,
      added: 0,
      removed: 0,
      skipped: 0,
      transcriptsRead: 0,
      transcriptBytesRead: 0,
      reusedIndexedTranscript: 0,
      transcriptsReindexed: 0,
      cancelled: true,
      sessionsChecked: 0,
      maxBatchMs: 0,
    });
  });

  it("still processes one session per batch when budgetMs is 0", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-background-budget-zero-"));
    cleanupPaths.add(dataDir);

    const sessions = [
      makeFileSession(dataDir, "budget-zero-1", "budgetzeroone", "answerone"),
      makeFileSession(dataDir, "budget-zero-2", "budgetzerotwo", "answertwo"),
    ];
    const sessionMap = new Map(sessions.map((session) => [session.id, session]));
    const index = new SearchIndex(dataDir, (id) => sessionMap.get(id));

    try {
      let yieldCount = 0;
      const result = await index.startBackgroundSync(sessions, {
        batchSize: 10,
        budgetMs: 0,
        yieldToEventLoop: async () => {
          yieldCount++;
        },
      });

      expect(yieldCount).toBe(1);
      expect(result).toMatchObject({
        added: 2,
        sessionsChecked: 2,
        cancelled: false,
      });
      expect(index.search("budgetzeroone", "ws-1", 10)).toHaveLength(1);
      expect(index.search("budgetzerotwo", "ws-1", 10)).toHaveLength(1);
    } finally {
      index.close();
    }
  });

  it("skips an already-indexed set in one turn and does not log each batch", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-background-skip-only-"));
    cleanupPaths.add(dataDir);

    const sessions = Array.from({ length: 24 }, (_, index) =>
      makeFileSession(
        dataDir,
        `skip-only-${index}`,
        `skiponlytoken${index}`,
        `skiponlyanswer${index}`,
      ),
    );
    const sessionMap = new Map(sessions.map((session) => [session.id, session]));
    const index = new SearchIndex(dataDir, (id) => sessionMap.get(id));

    const stderrChunks: string[] = [];
    const originalWrite = process.stderr.write.bind(process.stderr);
    process.stderr.write = ((chunk: unknown, ...args: unknown[]) => {
      stderrChunks.push(String(chunk));
      return (originalWrite as (chunk: unknown, ...args: unknown[]) => boolean)(chunk, ...args);
    }) as typeof process.stderr.write;

    try {
      await index.startBackgroundSync(sessions);
      stderrChunks.length = 0;

      let yieldCount = 0;
      const result = await index.startBackgroundSync(sessions, {
        // A turn's time budget that a busy machine cannot use up: the batch may end only
        // because a skip ended it.
        budgetMs: 60_000,
        yieldToEventLoop: async () => {
          yieldCount++;
        },
      });

      expect(result).toMatchObject({
        skipped: 24,
        added: 0,
        reindexed: 0,
        sessionsChecked: 24,
        cancelled: false,
      });
      expect(yieldCount).toBe(0);
      expect(stderrChunks.some((chunk) => chunk.includes("search_index.sync_batch"))).toBe(false);
    } finally {
      process.stderr.write = originalWrite;
      index.close();
    }
  });
});

function transcriptLine(
  id: string,
  parentId: string | null,
  role: "user" | "assistant",
  text: string,
  tool?: string,
): string {
  const content =
    role === "user"
      ? text
      : [
          { type: "text", text },
          ...(tool
            ? [{ type: "toolCall" as const, id: `call-${tool}`, name: tool, arguments: {} }]
            : []),
        ];
  return (
    JSON.stringify({
      type: "message",
      id,
      parentId,
      timestamp: "2026-01-01T00:00:00.000Z",
      message: { role, content },
    }) + "\n"
  );
}

function indexedTranscriptFields(dataDir: string, sessionId: string) {
  const db = openDatabase(join(dataDir, "session-search.db"));
  try {
    return db
      .prepare(
        "SELECT title, user_messages, assistant_messages, tool_names FROM session_fts WHERE session_id = ?",
      )
      .get(sessionId) as
      | {
          title: string;
          user_messages: string;
          assistant_messages: string;
          tool_names: string;
        }
      | undefined;
  } finally {
    db.close();
  }
}

/** Independent oracle: a new index that reads the file from the start. */
function fullIndexFields(session: Session) {
  const dataDir = mkdtempSync(join(tmpdir(), "search-index-oracle-"));
  cleanupPaths.add(dataDir);
  const index = new SearchIndex(dataDir, () => session);
  try {
    index.sync([session]);
    return indexedTranscriptFields(dataDir, session.id);
  } finally {
    index.close();
  }
}

describe("SearchIndex turn-end indexing", () => {
  it("matches a full reindex after appended turns, including compaction and fork fallbacks", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-incremental-"));
    cleanupPaths.add(dataDir);
    const jsonlPath = join(dataDir, "session.jsonl");
    writeFileSync(
      jsonlPath,
      JSON.stringify({
        type: "session",
        id: "header",
        cwd: "/tmp/search-test",
        timestamp: "2026-01-01T00:00:00.000Z",
      }) +
        "\n" +
        transcriptLine("u1", null, "user", "prefix user token alpha") +
        transcriptLine("a1", "u1", "assistant", "prefix assistant token beta", "prefix_tool"),
    );
    const session = makeSession({ id: "sess-incremental", piSessionFile: jsonlPath });
    const index = new SearchIndex(dataDir, () => session);
    cleanupPaths.add(join(dataDir, "session-search.db"));

    try {
      await index.indexSession(session.id);
      expect(indexedTranscriptFields(dataDir, session.id)).toEqual(fullIndexFields(session));

      appendFileSync(
        jsonlPath,
        transcriptLine("u2", "a1", "user", "append user token gamma") +
          transcriptLine("a2", "u2", "assistant", "append assistant token delta", "append_tool"),
      );
      await index.indexSession(session.id);
      expect(indexedTranscriptFields(dataDir, session.id)).toEqual(fullIndexFields(session));
      expect(index.search("gamma", "ws-1")).toHaveLength(1);
      expect(index.search("append_tool", "ws-1")).toHaveLength(1);

      appendFileSync(jsonlPath, transcriptLine("u3", "a2", "user", "second append token epsilon"));
      await index.indexSession(session.id);
      expect(indexedTranscriptFields(dataDir, session.id)).toEqual(fullIndexFields(session));

      appendFileSync(
        jsonlPath,
        JSON.stringify({
          type: "compaction",
          id: "c1",
          parentId: "u3",
          timestamp: "2026-01-01T00:00:05.000Z",
          summary: "summarycompacttoken should not be indexed",
          firstKeptEntryId: "u2",
          tokensBefore: 10,
        }) +
          "\n" +
          transcriptLine("u4", "c1", "user", "post compaction token zeta"),
      );
      await index.indexSession(session.id);
      expect(indexedTranscriptFields(dataDir, session.id)).toEqual(fullIndexFields(session));
      expect(index.search("alpha", "ws-1")).toHaveLength(1);
      expect(index.search("zeta", "ws-1")).toHaveLength(1);
      expect(index.search("summarycompacttoken", "ws-1")).toEqual([]);

      appendFileSync(
        jsonlPath,
        transcriptLine("u5-fork", "u2", "user", "forked branch token eta") +
          transcriptLine("a5-fork", "u5-fork", "assistant", "forked assistant token theta"),
      );
      await index.indexSession(session.id);
      expect(indexedTranscriptFields(dataDir, session.id)).toEqual(fullIndexFields(session));
      expect(index.search("eta", "ws-1")).toHaveLength(1);
      expect(index.search("zeta", "ws-1")).toEqual([]);
    } finally {
      index.close();
    }
  });

  it("falls back to a full reindex when the file is rewritten in place or truncated", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-rewrite-"));
    cleanupPaths.add(dataDir);
    const jsonlPath = join(dataDir, "session.jsonl");
    writeFileSync(
      jsonlPath,
      transcriptLine("u1", null, "user", "original rewrite token oldbody") +
        transcriptLine("a1", "u1", "assistant", "original assistant token"),
    );
    const session = makeSession({ id: "sess-rewrite", piSessionFile: jsonlPath });
    const index = new SearchIndex(dataDir, () => session);
    cleanupPaths.add(join(dataDir, "session-search.db"));

    try {
      await index.indexSession(session.id);
      const before = statSync(jsonlPath);

      // Longer in-place rewrite: size grows and the inode stays, so a size check alone would append.
      const rewritten =
        transcriptLine("n1", null, "user", "rewritten user token newbody") +
        transcriptLine("n2", "n1", "assistant", "rewritten assistant token", "rewritten_tool") +
        transcriptLine("n3", "n2", "user", "rewritten follow-up token extra");
      writeFileSync(jsonlPath, rewritten);
      const afterRewrite = statSync(jsonlPath);
      expect(String(afterRewrite.ino)).toBe(String(before.ino));
      expect(afterRewrite.size).toBeGreaterThan(before.size);

      await index.indexSession(session.id);
      expect(indexedTranscriptFields(dataDir, session.id)).toEqual(fullIndexFields(session));
      expect(index.search("oldbody", "ws-1")).toEqual([]);
      expect(index.search("newbody", "ws-1")).toHaveLength(1);
      expect(index.search("rewritten_tool", "ws-1")).toHaveLength(1);

      writeFileSync(jsonlPath, transcriptLine("t1", null, "user", "truncated user token short"));
      expect(statSync(jsonlPath).size).toBeLessThan(afterRewrite.size);
      await index.indexSession(session.id);
      expect(indexedTranscriptFields(dataDir, session.id)).toEqual(fullIndexFields(session));
      expect(index.search("newbody", "ws-1")).toEqual([]);
      expect(index.search("short", "ws-1")).toHaveLength(1);
    } finally {
      index.close();
    }
  });

  it("matches a full reindex when an append crosses the indexed user-message cap", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-cap-"));
    cleanupPaths.add(dataDir);
    const jsonlPath = join(dataDir, "session.jsonl");
    writeFileSync(
      jsonlPath,
      transcriptLine("u1", null, "user", "u".repeat(49_990)) +
        transcriptLine("a1", "u1", "assistant", "assistant stays under cap"),
    );
    const session = makeSession({ id: "sess-cap", piSessionFile: jsonlPath });
    const index = new SearchIndex(dataDir, () => session);
    cleanupPaths.add(join(dataDir, "session-search.db"));

    try {
      await index.indexSession(session.id);
      appendFileSync(
        jsonlPath,
        transcriptLine("u2", "a1", "user", `cap-cross token ${"z".repeat(100)}`),
      );
      await index.indexSession(session.id);
      expect(indexedTranscriptFields(dataDir, session.id)).toEqual(fullIndexFields(session));
    } finally {
      index.close();
    }
  });

  it("keeps the newest text when a session outgrows the field caps, on a full read and on an append", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-newest-"));
    cleanupPaths.add(dataDir);
    const jsonlPath = join(dataDir, "session.jsonl");
    const filler = "routine filler words ".repeat(100);
    let lines = "";
    let parent: string | null = null;
    // 60 user turns of ~2k chars and 60 assistant turns of ~1k chars: user text passes its 50k
    // cap, assistant text (~60k) sits under 100k, so only the user field must drop its oldest text.
    for (let turn = 0; turn < 60; turn++) {
      const u = `u${turn}`;
      lines += transcriptLine(
        u,
        parent,
        "user",
        `${turn === 0 ? "oldestuserphrase" : ""} ${filler}`,
      );
      lines += transcriptLine(
        `a${turn}`,
        u,
        "assistant",
        `${turn === 0 ? "oldestassistantphrase" : ""} ${filler.slice(0, 1_000)}`,
      );
      parent = `a${turn}`;
    }
    lines += transcriptLine("u-last", parent, "user", "newestuserphrase");
    writeFileSync(jsonlPath, lines);
    const session = makeSession({ id: "sess-newest", piSessionFile: jsonlPath });
    const index = new SearchIndex(dataDir, () => session);
    cleanupPaths.add(join(dataDir, "session-search.db"));

    try {
      await index.indexSession(session.id);
      const full = indexedTranscriptFields(dataDir, session.id)!;
      expect(full.user_messages.length).toBeLessThanOrEqual(50_000);
      expect(index.search("newestuserphrase", "ws-1")).toHaveLength(1);
      expect(index.search("oldestuserphrase", "ws-1")).toEqual([]);
      // Under its cap, the assistant field keeps everything.
      expect(index.search("oldestassistantphrase", "ws-1")).toHaveLength(1);

      // An append goes through the incremental merge and must agree with a fresh full read.
      appendFileSync(
        jsonlPath,
        transcriptLine(
          "a-last",
          "u-last",
          "assistant",
          `${filler.repeat(30)} newestassistantphrase`,
        ) + transcriptLine("u-after", "a-last", "user", "afterappenduserphrase"),
      );
      await index.indexSession(session.id);
      expect(indexedTranscriptFields(dataDir, session.id)).toEqual(fullIndexFields(session));
      expect(index.search("afterappenduserphrase", "ws-1")).toHaveLength(1);
      expect(index.search("newestassistantphrase", "ws-1")).toHaveLength(1);
      expect(index.search("oldestassistantphrase", "ws-1")).toEqual([]);
    } finally {
      index.close();
    }
  });

  it("appends a compaction incrementally and still finds text from before it", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-compact-append-"));
    cleanupPaths.add(dataDir);
    const jsonlPath = join(dataDir, "session.jsonl");
    writeFileSync(
      jsonlPath,
      transcriptLine("u1", null, "user", "beforecompactionphrase ".repeat(2_000)) +
        transcriptLine("a1", "u1", "assistant", "reply"),
    );
    const session = makeSession({ id: "sess-compact-append", piSessionFile: jsonlPath });
    const sessions = new Map([[session.id, session]]);
    const index = new SearchIndex(dataDir, (id) => sessions.get(id));
    cleanupPaths.add(join(dataDir, "session-search.db"));

    try {
      index.sync([session]);
      const size = statSync(jsonlPath).size;
      appendFileSync(
        jsonlPath,
        JSON.stringify({
          type: "compaction",
          id: "c1",
          parentId: "a1",
          timestamp: "2026-01-01T00:00:05.000Z",
          summary: "everything before was compacted",
          firstKeptEntryId: "a1",
          tokensBefore: 10,
        }) +
          "\n" +
          transcriptLine("u2", "c1", "user", "aftercompactionphrase"),
      );
      const result = index.sync([session]);
      expect(result.transcriptsReindexed).toBe(1);
      // Only the appended bytes were read: a compaction no longer forces a full read.
      expect(result.transcriptBytesRead).toBe(statSync(jsonlPath).size - size);
      expect(index.search("beforecompactionphrase", "ws-1")).toHaveLength(1);
      expect(index.search("aftercompactionphrase", "ws-1")).toHaveLength(1);
      expect(indexedTranscriptFields(dataDir, session.id)).toEqual(fullIndexFields(session));
    } finally {
      index.close();
    }
  });

  it("does not write a deleted session back after an in-flight read", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-delete-race-"));
    cleanupPaths.add(dataDir);
    const jsonlPath = join(dataDir, "session.jsonl");
    writeFileSync(
      jsonlPath,
      transcriptLine("u1", null, "user", "delete race token") +
        transcriptLine("a1", "u1", "assistant", "delete race answer"),
    );
    const session = makeSession({ id: "sess-delete-race", piSessionFile: jsonlPath });
    const sessions = new Map([[session.id, session]]);
    const index = new SearchIndex(dataDir, (id) => sessions.get(id));
    cleanupPaths.add(join(dataDir, "session-search.db"));

    try {
      await index.indexSession(session.id);
      expect(index.search("delete race token", "ws-1")).toHaveLength(1);
      appendFileSync(jsonlPath, transcriptLine("u2", "a1", "user", "delete race later token"));
      index.fileIndexGate = async () => {
        index.fileIndexGate = undefined;
        sessions.delete(session.id);
        unlinkSync(jsonlPath);
        index.deleteSession(session.id);
      };
      await index.indexSession(session.id);
      expect(index.search("delete race token", "ws-1")).toEqual([]);
      expect(index.search("delete race later token", "ws-1")).toEqual([]);
    } finally {
      index.close();
    }
  });

  it("never indexes an incognito session at turn end", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-incognito-"));
    cleanupPaths.add(dataDir);
    const incognito = makeFileSession(dataDir, "sess-incognito", "wombat secret", "reply", {
      ephemeral: true,
    });
    const visible = makeFileSession(dataDir, "sess-visible", "wombat public", "reply");
    const sessions = new Map([
      [incognito.id, incognito],
      [visible.id, visible],
    ]);
    const index = new SearchIndex(dataDir, (id) => sessions.get(id));

    try {
      for (const session of [incognito, visible]) {
        updateSearchIndexForSessionEvent(index, session.id, { type: "agent_end" } as never);
      }
      // Joins the turn-end job each call started.
      await Promise.all([index.indexSession(incognito.id), index.indexSession(visible.id)]);
      expect(index.search("wombat", "ws-1").map((hit) => hit.sessionId)).toEqual([visible.id]);
    } finally {
      index.close();
    }
  });

  it("does not regress the cursor when sync overlaps an in-flight index", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-sync-race-"));
    cleanupPaths.add(dataDir);
    const jsonlPath = join(dataDir, "session.jsonl");
    writeFileSync(
      jsonlPath,
      transcriptLine("u1", null, "user", "overlap hidden token") +
        transcriptLine("a1", "u1", "assistant", "overlap kept answer") +
        transcriptLine("u2", "a1", "user", "overlap kept token"),
    );
    const session = makeSession({ id: "sess-overlap", piSessionFile: jsonlPath });
    const index = new SearchIndex(dataDir, () => session);
    cleanupPaths.add(join(dataDir, "session-search.db"));

    try {
      await index.indexSession(session.id);
      index.fileIndexGate = async () => {
        index.fileIndexGate = undefined;
        appendFileSync(
          jsonlPath,
          JSON.stringify({
            type: "compaction",
            id: "c1",
            parentId: "u2",
            timestamp: "2026-01-01T00:00:05.000Z",
            summary: "overlap summary token",
            firstKeptEntryId: "u2",
            tokensBefore: 10,
          }) +
            "\n" +
            transcriptLine("u3", "c1", "user", "overlap post token"),
        );
        index.sync([session]);
      };
      await index.indexSession(session.id);
      expect(index.search("overlap hidden token", "ws-1")).toHaveLength(1);
      expect(index.search("overlap post token", "ws-1")).toHaveLength(1);
      expect(index.search("overlap summary token", "ws-1")).toEqual([]);
      expect(indexedTranscriptFields(dataDir, session.id)).toEqual(fullIndexFields(session));
      const db = openDatabase(join(dataDir, "session-search.db"));
      try {
        const meta = db
          .prepare("SELECT jsonl_offset FROM fts_meta WHERE session_id = ?")
          .get(session.id) as { jsonl_offset: number };
        expect(meta.jsonl_offset).toBe(statSync(jsonlPath).size);
      } finally {
        db.close();
      }
    } finally {
      index.close();
    }
  });

  it("indexes a coalesced follow-up after a read throws", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-throw-race-"));
    cleanupPaths.add(dataDir);
    const jsonlPath = join(dataDir, "session.jsonl");
    writeFileSync(
      jsonlPath,
      transcriptLine("u1", null, "user", "throw race base token") +
        transcriptLine("a1", "u1", "assistant", "throw race answer"),
    );
    const session = makeSession({ id: "sess-throw", piSessionFile: jsonlPath });
    const index = new SearchIndex(dataDir, () => session);
    cleanupPaths.add(join(dataDir, "session-search.db"));

    try {
      await index.indexSession(session.id);
      index.fileIndexGate = async () => {
        index.fileIndexGate = undefined;
        appendFileSync(jsonlPath, transcriptLine("u2", "a1", "user", "throw race followup token"));
        void index.indexSession(session.id);
        throw new Error("injected read failure");
      };
      await index.indexSession(session.id);
      expect(index.search("throw race followup token", "ws-1")).toHaveLength(1);
      expect(index.search("throw race base token", "ws-1")).toHaveLength(1);
    } finally {
      index.close();
    }
  });

  it("indexes a session boot sync skipped while an in-flight read throws", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-boot-skip-"));
    cleanupPaths.add(dataDir);
    const jsonlPath = join(dataDir, "session.jsonl");
    writeFileSync(
      jsonlPath,
      transcriptLine("u1", null, "user", "boot skip base token") +
        transcriptLine("a1", "u1", "assistant", "boot skip answer"),
    );
    const session = makeSession({ id: "sess-boot-skip", piSessionFile: jsonlPath });
    const index = new SearchIndex(dataDir, () => session);
    cleanupPaths.add(join(dataDir, "session-search.db"));

    try {
      await index.indexSession(session.id);
      appendFileSync(jsonlPath, transcriptLine("u2", "a1", "user", "boot skip followup token"));
      index.fileIndexGate = async () => {
        index.fileIndexGate = undefined;
        throw new Error("injected read failure");
      };
      const indexing = index.indexSession(session.id);
      const syncing = index.startBackgroundSync([session], { batchSize: 1 });
      await indexing;
      await syncing;
      expect(index.search("boot skip followup token", "ws-1")).toHaveLength(1);
      expect(index.search("boot skip base token", "ws-1")).toHaveLength(1);
      expect(indexedTranscriptFields(dataDir, session.id)).toEqual(fullIndexFields(session));
    } finally {
      index.fileIndexGate = undefined;
      index.close();
    }
  });

  it("records a title change at shutdown when the file ends without a newline", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-shutdown-eof-"));
    cleanupPaths.add(dataDir);
    const jsonlPath = join(dataDir, "session.jsonl");
    // The cursor lands at EOF, which is not a line boundary. Nothing is left to
    // merge, so an unchanged file must still count as a cursor hit.
    writeFileSync(
      jsonlPath,
      transcriptLine("u1", null, "user", "eof cursor token") +
        transcriptLine("a1", "u1", "assistant", "eof cursor answer").trimEnd(),
    );
    const session = makeSession({ id: "sess-eof", name: "old title", piSessionFile: jsonlPath });
    const index = new SearchIndex(dataDir, () => session);
    cleanupPaths.add(join(dataDir, "session-search.db"));

    let closed = false;
    try {
      await index.indexSession(session.id);
      expect(indexedTranscriptFields(dataDir, session.id)?.title).toBe("old title");
      session.name = "new title";
      let release!: () => void;
      let reached!: () => void;
      const atGate = new Promise<void>((resolve) => (reached = resolve));
      index.fileIndexGate = () =>
        new Promise<void>((resolve) => {
          release = resolve;
          reached();
        });
      const pending = index.indexSession(session.id);
      await atGate;
      index.close();
      closed = true;
      release();
      await pending.catch(() => undefined);
      expect(indexedTranscriptFields(dataDir, session.id)?.title).toBe("new title");
    } finally {
      if (!closed) index.close();
    }
  });

  it("indexes a line that was half-written at the last index once it completes", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-partial-line-"));
    cleanupPaths.add(dataDir);
    const jsonlPath = join(dataDir, "session.jsonl");
    const half = (line: string) => line.slice(0, line.length / 2);
    const rest = (line: string) => line.slice(line.length / 2);
    const answer = transcriptLine("a1", "u1", "assistant", "partial answer token kappa");
    writeFileSync(
      jsonlPath,
      transcriptLine("u1", null, "user", "partial base token") + half(answer),
    );
    const session = makeSession({ id: "sess-partial", piSessionFile: jsonlPath });
    let index = new SearchIndex(dataDir, () => session);
    cleanupPaths.add(join(dataDir, "session-search.db"));

    try {
      // The cursor lands mid-line. Re-checking the unchanged file must not
      // index the fragment.
      await index.indexSession(session.id);
      await index.indexSession(session.id);
      expect(index.search("kappa", "ws-1")).toEqual([]);

      // Growth from a mid-line cursor cannot merge a tail: the completed line
      // starts before the cursor.
      appendFileSync(jsonlPath, rest(answer));
      await index.indexSession(session.id);
      expect(index.search("kappa", "ws-1")).toHaveLength(1);
      expect(indexedTranscriptFields(dataDir, session.id)).toEqual(fullIndexFields(session));

      // The startup sync reads the same way.
      const followUp = transcriptLine("u2", "a1", "user", "partial followup token lambda");
      appendFileSync(jsonlPath, half(followUp));
      await index.indexSession(session.id);
      index.close();
      appendFileSync(jsonlPath, rest(followUp));
      index = new SearchIndex(dataDir, () => session);
      index.sync([session]);
      expect(index.search("lambda", "ws-1")).toHaveLength(1);
      expect(indexedTranscriptFields(dataDir, session.id)).toEqual(fullIndexFields(session));
    } finally {
      index.close();
    }
  });

  it("does not commit a same-size rewrite that lands during a full read", async () => {
    const dataDir = mkdtempSync(join(tmpdir(), "search-index-same-size-"));
    cleanupPaths.add(dataDir);
    const jsonlPath = join(dataDir, "session.jsonl");
    const head: string[] = [];
    let parent: string | null = null;
    for (let i = 0; i < 1000; i++) {
      const id = `h${i}`;
      head.push(transcriptLine(id, parent, "user", `same size head ${i}`));
      parent = id;
    }
    const headText = head.join("");
    const oldTail = transcriptLine("tail", parent, "user", "oldtailtoken");
    const newTail = transcriptLine("tail", parent, "user", "newtailtoken");
    expect(oldTail.length).toBe(newTail.length);
    const original = headText + oldTail;
    const rewritten = headText + newTail;
    expect(original.length).toBe(rewritten.length);
    expect(original.length).toBeLessThan(256 * 1024);
    writeFileSync(jsonlPath, original);
    const session = makeSession({ id: "sess-same-size", piSessionFile: jsonlPath });
    const index = new SearchIndex(dataDir, () => session);
    cleanupPaths.add(join(dataDir, "session-search.db"));

    const originalSetImmediate = globalThis.setImmediate;
    let rewroteDuringRead = false;
    globalThis.setImmediate = ((callback: (...args: unknown[]) => void, ...args: unknown[]) => {
      const duringFullRead = new Error().stack?.includes("readFullTranscript") === true;
      return originalSetImmediate(
        (...callbackArgs: unknown[]) => {
          if (duringFullRead && !rewroteDuringRead) {
            rewroteDuringRead = true;
            const before = statSync(jsonlPath);
            writeFileSync(jsonlPath, rewritten);
            const after = statSync(jsonlPath);
            if (String(after.ino) !== String(before.ino) || after.size !== before.size) {
              throw new Error(
                `same-size rewrite changed identity ${before.ino}->${after.ino} ${before.size}->${after.size}`,
              );
            }
          }
          callback(...callbackArgs);
        },
        ...args,
      );
    }) as typeof setImmediate;

    try {
      await index.indexSession(session.id);
      expect(rewroteDuringRead).toBe(true);
      expect(index.search("newtailtoken", "ws-1")).toHaveLength(1);
      expect(index.search("oldtailtoken", "ws-1")).toEqual([]);
      expect(indexedTranscriptFields(dataDir, session.id)).toEqual(fullIndexFields(session));
    } finally {
      globalThis.setImmediate = originalSetImmediate;
      index.close();
    }
  });
});
