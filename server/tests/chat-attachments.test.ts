import {
  existsSync,
  mkdtempSync,
  mkdirSync,
  readFileSync,
  readdirSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { PassThrough } from "node:stream";

import { afterEach, describe, expect, it } from "vitest";

import { materializeChatAttachments } from "../src/chat-attachments.js";
import {
  createUploadRecord,
  writeUploadContent,
  type UploadStoreConfigResolved,
} from "../src/uploads/local-upload-store.js";

function noteAttachment() {
  return {
    type: "attachment" as const,
    id: "att-1",
    source: "workspace" as const,
    name: "note.txt",
    mimeType: "text/plain",
    sizeBytes: 4,
    workspacePath: "note.txt",
  };
}

const cleanupPaths = new Set<string>();

afterEach(() => {
  for (const path of cleanupPaths) {
    rmSync(path, { recursive: true, force: true });
  }
  cleanupPaths.clear();
});

describe("chat attachment materialization boundaries", () => {
  it("rejects traversal and symlinks escaping the workspace root", async () => {
    const sandboxRoot = mkdtempSync(join(tmpdir(), "oppi-chat-attachment-boundary-"));
    const workspaceRoot = join(sandboxRoot, "workspace");
    mkdirSync(workspaceRoot);
    cleanupPaths.add(sandboxRoot);
    const outsideFile = join(sandboxRoot, "secret.txt");
    writeFileSync(outsideFile, "must stay outside", "utf8");
    symlinkSync(outsideFile, join(workspaceRoot, "escape.txt"));

    for (const workspacePath of ["../secret.txt", "escape.txt"]) {
      await expect(
        materializeChatAttachments({
          workspaceRoot,
          workspaceId: "ws-1",
          sessionId: "sess-1",
          turnId: `turn-${workspacePath.replaceAll(/[^a-z]/gi, "-")}`,
          message: "inspect",
          attachments: [
            {
              type: "attachment",
              id: "att-1",
              source: "workspace",
              name: "secret.txt",
              mimeType: "text/plain",
              sizeBytes: 17,
              workspacePath,
            },
          ],
        }),
      ).rejects.toThrow();
    }

    expect(readFileSync(outsideFile, "utf8")).toBe("must stay outside");
  });

  it("deduplicates attachment names while preserving copied bytes and stable relative paths", async () => {
    const workspaceRoot = mkdtempSync(join(tmpdir(), "oppi-chat-attachment-dedupe-"));
    cleanupPaths.add(workspaceRoot);
    mkdirSync(join(workspaceRoot, "one"), { recursive: true });
    mkdirSync(join(workspaceRoot, "two"), { recursive: true });
    writeFileSync(join(workspaceRoot, "one", "note.txt"), "first", "utf8");
    writeFileSync(join(workspaceRoot, "two", "note.txt"), "second", "utf8");

    const result = await materializeChatAttachments({
      workspaceRoot,
      workspaceId: "ws-1",
      sessionId: "sess-1",
      turnId: "turn-1",
      message: "inspect both",
      attachments: [
        {
          type: "attachment",
          id: "att-1",
          source: "workspace",
          name: "note.txt",
          mimeType: "text/plain",
          sizeBytes: 5,
          workspacePath: "one/note.txt",
        },
        {
          type: "attachment",
          id: "att-2",
          source: "workspace",
          name: "note.txt",
          mimeType: "text/plain",
          sizeBytes: 6,
          workspacePath: "two/note.txt",
        },
      ],
      maxTurnBytes: 11,
    });

    expect(result.materialized.map((item) => item.name)).toEqual(["note.txt", "note-2.txt"]);
    expect(result.materialized.map((item) => item.relativePath)).toEqual([
      ".pi/attachments/sess-1/turn-1/note.txt",
      ".pi/attachments/sess-1/turn-1/note-2.txt",
    ]);
    expect(
      result.materialized.map((item) =>
        readFileSync(join(workspaceRoot, item.relativePath), "utf8"),
      ),
    ).toEqual(["first", "second"]);
  });

  it("keeps every turn's copies inside the session's attachment directory", async () => {
    const sandboxRoot = mkdtempSync(join(tmpdir(), "oppi-chat-attachment-turn-"));
    cleanupPaths.add(sandboxRoot);
    const workspaceRoot = join(sandboxRoot, "workspace");
    mkdirSync(workspaceRoot);
    writeFileSync(join(workspaceRoot, "note.txt"), "note", "utf8");

    const uuid = "0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D";
    const uuidResult = await materializeChatAttachments({
      workspaceRoot,
      workspaceId: "ws-1",
      sessionId: "sess-1",
      turnId: uuid,
      message: "",
      attachments: [noteAttachment()],
    });
    expect(uuidResult.materialized[0]?.relativePath).toBe(
      `.pi/attachments/sess-1/${uuid}/note.txt`,
    );

    for (const turnId of ["../../../../escaped", "../sess-2", "a/b", "..", "x\0y", 42]) {
      const result = await materializeChatAttachments({
        workspaceRoot,
        workspaceId: "ws-1",
        sessionId: "sess-1",
        turnId: turnId as string,
        message: "",
        attachments: [noteAttachment()],
      });
      expect(result.materialized[0]?.relativePath).toMatch(
        /^\.pi\/attachments\/sess-1\/[0-9a-f-]{36}\/note\.txt$/,
      );
    }

    expect(readdirSync(sandboxRoot)).toEqual(["workspace"]);
    expect(readdirSync(join(workspaceRoot, ".pi", "attachments"))).toEqual(["sess-1"]);
    expect(existsSync(join(workspaceRoot, ".pi", "attachments", "sess-1", "a"))).toBe(false);
  });

  it("refuses a session id that is not a single path segment", async () => {
    const workspaceRoot = mkdtempSync(join(tmpdir(), "oppi-chat-attachment-session-"));
    cleanupPaths.add(workspaceRoot);
    writeFileSync(join(workspaceRoot, "note.txt"), "note", "utf8");

    await expect(
      materializeChatAttachments({
        workspaceRoot,
        workspaceId: "ws-1",
        sessionId: "../../escaped",
        message: "",
        attachments: [noteAttachment()],
      }),
    ).rejects.toThrow();
    expect(existsSync(join(workspaceRoot, "escaped"))).toBe(false);
  });

  it("copies an upload from the blob its hash names, not a path stored in the record", async () => {
    const sandboxRoot = mkdtempSync(join(tmpdir(), "oppi-chat-attachment-upload-"));
    cleanupPaths.add(sandboxRoot);
    const workspaceRoot = join(sandboxRoot, "workspace");
    mkdirSync(workspaceRoot);
    const secret = join(sandboxRoot, "secret.txt");
    writeFileSync(secret, "SECRET", "utf8");
    const uploadStore: UploadStoreConfigResolved = {
      rootPath: join(sandboxRoot, "uploads"),
      maxFileBytes: 1024,
      maxTurnBytes: 2048,
      unusedTtlMs: 60_000,
      retainedTtlMs: 120_000,
      allowedMimeTypes: [],
    };
    const created = await createUploadRecord({
      config: uploadStore,
      workspaceId: "ws-1",
      sessionId: "sess-1",
      name: "note.txt",
      mimeType: "text/plain",
      sizeBytes: 6,
      purpose: "chat_attachment",
    });
    const body = new PassThrough();
    body.end(Buffer.from("upload", "utf8"));
    const completed = await writeUploadContent({
      config: uploadStore,
      workspaceId: "ws-1",
      sessionId: "sess-1",
      uploadId: created.id,
      req: body as never,
    });
    const recordPath = join(uploadStore.rootPath, "records", `${created.id}.json`);
    writeFileSync(recordPath, JSON.stringify({ ...completed, blobPath: secret }), "utf8");

    const result = await materializeChatAttachments({
      workspaceRoot,
      workspaceId: "ws-1",
      sessionId: "sess-1",
      turnId: "turn-1",
      message: "",
      attachments: [
        {
          type: "attachment",
          id: created.id,
          source: "upload",
          name: "note.txt",
          mimeType: "text/plain",
          sizeBytes: 6,
        },
      ],
      uploadStore,
    });

    expect(
      readFileSync(join(workspaceRoot, result.materialized[0]?.relativePath ?? ""), "utf8"),
    ).toBe("upload");
  });
});
