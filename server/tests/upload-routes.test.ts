import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { describe, expect, it, vi } from "vitest";

import { createRouteHelpers } from "../src/routes/http.js";
import type { RouteContext } from "../src/routes/types.js";
import { createUploadRoutes } from "../src/routes/uploads.js";
import { makeRawRequest, makeRequest, makeResponse } from "./harness/route-test-helpers.js";

describe("uploads module", () => {
  it("creates session-scoped attachment uploads and rejects wrong sessions", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-session-upload-routes-test-"));
    const ctx = {
      storage: {
        getWorkspace: vi.fn(() => ({ id: "ws-1", name: "Workspace" })),
        getSession: vi.fn((sessionId: string) =>
          sessionId === "sess-1" || sessionId === "sess-2"
            ? { id: sessionId, workspaceId: "ws-1" }
            : undefined,
        ),
        getConfig: vi.fn(() => ({
          dataDir: root,
          uploadStore: {
            path: join(root, "uploads"),
            maxFileBytes: 1024 * 1024,
            maxTurnBytes: 2 * 1024 * 1024,
            unusedTtlMs: 60_000,
          },
        })),
      },
    } as unknown as RouteContext;

    const dispatch = createUploadRoutes(ctx, createRouteHelpers());

    const createRes = makeResponse();
    const created = await dispatch({
      method: "POST",
      path: "/workspaces/ws-1/sessions/sess-1/attachments",
      url: new URL("http://localhost/workspaces/ws-1/sessions/sess-1/attachments"),
      req: makeRequest({
        name: "note.txt",
        mimeType: "text/plain",
        sizeBytes: 5,
        purpose: "chat_attachment",
      }) as never,
      res: createRes as never,
    });

    expect(created).toBe(true);
    expect(createRes.statusCode).toBe(201);
    const createBody = JSON.parse(createRes.body) as { uploadId: string; contentUrl: string };
    expect(createBody.contentUrl).toBe(
      `/workspaces/ws-1/sessions/sess-1/attachments/${createBody.uploadId}/content`,
    );

    const wrongSessionRes = makeResponse();
    const wrongSession = await dispatch({
      method: "PUT",
      path: `/workspaces/ws-1/sessions/sess-2/attachments/${createBody.uploadId}/content`,
      url: new URL(
        `http://localhost/workspaces/ws-1/sessions/sess-2/attachments/${createBody.uploadId}/content`,
      ),
      req: makeRawRequest("hello") as never,
      res: wrongSessionRes as never,
    });

    expect(wrongSession).toBe(true);
    expect(wrongSessionRes.statusCode).toBe(404);
    expect(JSON.parse(wrongSessionRes.body)).toEqual({ error: "Upload not found" });

    const contentRes = makeResponse();
    const uploaded = await dispatch({
      method: "PUT",
      path: `/workspaces/ws-1/sessions/sess-1/attachments/${createBody.uploadId}/content`,
      url: new URL(
        `http://localhost/workspaces/ws-1/sessions/sess-1/attachments/${createBody.uploadId}/content`,
      ),
      req: makeRawRequest("hello") as never,
      res: contentRes as never,
    });

    expect(uploaded).toBe(true);
    expect(contentRes.statusCode).toBe(200);
    const contentBody = JSON.parse(contentRes.body) as {
      attachment: { id: string; source: string; sizeBytes: number; sha256?: string };
    };
    expect(contentBody.attachment.id).toBe(createBody.uploadId);
    expect(contentBody.attachment.source).toBe("upload");
    expect(contentBody.attachment.sizeBytes).toBe(5);
    expect(contentBody.attachment.sha256).toBeTruthy();

    rmSync(root, { recursive: true, force: true });
  });

  it("rejects wrong-workspace uploads with 404 Session not found", async () => {
    const ctx = {
      storage: {
        getWorkspace: vi.fn((id: string) =>
          id === "ws-1" ? { id: "ws-1", name: "Workspace" } : undefined,
        ),
        getSession: vi.fn(() => ({ id: "sess-1", workspaceId: "ws-2" })),
      },
    } as unknown as RouteContext;
    const dispatch = createUploadRoutes(ctx, createRouteHelpers());
    const res = makeResponse();
    const handled = await dispatch({
      method: "POST",
      path: "/workspaces/ws-1/sessions/sess-1/attachments",
      url: new URL("http://localhost/workspaces/ws-1/sessions/sess-1/attachments"),
      req: makeRequest({
        name: "note.txt",
        mimeType: "text/plain",
        sizeBytes: 5,
        purpose: "chat_attachment",
      }) as never,
      res: res as never,
    });

    expect(handled).toBe(true);
    expect(res.statusCode).toBe(404);
    expect(JSON.parse(res.body)).toEqual({ error: "Session not found" });
  });

  it("completes USDZ uploads and returns 415 for plain zips disguised as USDZ", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-usdz-upload-routes-test-"));
    const ctx = {
      storage: {
        getWorkspace: vi.fn(() => ({ id: "ws-1", name: "Workspace" })),
        getSession: vi.fn(() => ({ id: "sess-1", workspaceId: "ws-1" })),
        getConfig: vi.fn(() => ({
          dataDir: root,
          uploadStore: {
            path: join(root, "uploads"),
            maxFileBytes: 1024 * 1024,
            maxTurnBytes: 2 * 1024 * 1024,
            unusedTtlMs: 60_000,
          },
        })),
      },
    } as unknown as RouteContext;

    const makeZip = (entryName: string, compressionMethod: 0 | 8): Buffer => {
      const nameBuf = Buffer.from(entryName, "utf8");
      const payload = Buffer.from('#usda 1.0\ndef Xform "Root" {}\n', "utf8");
      const header = Buffer.alloc(30 + nameBuf.length);
      header.writeUInt32LE(0x04034b50, 0);
      header.writeUInt16LE(20, 4);
      header.writeUInt16LE(compressionMethod, 8);
      header.writeUInt32LE(payload.length, 18);
      header.writeUInt32LE(payload.length, 22);
      header.writeUInt16LE(nameBuf.length, 26);
      nameBuf.copy(header, 30);
      return Buffer.concat([header, payload]);
    };

    try {
      const dispatch = createUploadRoutes(ctx, createRouteHelpers());

      const validUsdz = makeZip("scan.usda", 0);
      const createRes = makeResponse();
      await dispatch({
        method: "POST",
        path: "/workspaces/ws-1/sessions/sess-1/attachments",
        url: new URL("http://localhost/workspaces/ws-1/sessions/sess-1/attachments"),
        req: makeRequest({
          name: "scan.usdz",
          mimeType: "model/vnd.usdz+zip",
          sizeBytes: validUsdz.length,
          purpose: "chat_attachment",
        }) as never,
        res: createRes as never,
      });
      expect(createRes.statusCode).toBe(201);
      const { uploadId } = JSON.parse(createRes.body) as { uploadId: string };

      const putRes = makeResponse();
      await dispatch({
        method: "PUT",
        path: `/workspaces/ws-1/sessions/sess-1/attachments/${uploadId}/content`,
        url: new URL(
          `http://localhost/workspaces/ws-1/sessions/sess-1/attachments/${uploadId}/content`,
        ),
        req: makeRawRequest(validUsdz) as never,
        res: putRes as never,
      });
      expect(putRes.statusCode).toBe(200);
      expect(JSON.parse(putRes.body)).toMatchObject({
        attachment: {
          id: uploadId,
          name: "scan.usdz",
          mimeType: "model/vnd.usdz+zip",
        },
      });

      const fakeUsdz = makeZip("a.txt", 8);
      const fakeCreateRes = makeResponse();
      await dispatch({
        method: "POST",
        path: "/workspaces/ws-1/sessions/sess-1/attachments",
        url: new URL("http://localhost/workspaces/ws-1/sessions/sess-1/attachments"),
        req: makeRequest({
          name: "fake.usdz",
          mimeType: "model/vnd.usdz+zip",
          sizeBytes: fakeUsdz.length,
          purpose: "chat_attachment",
        }) as never,
        res: fakeCreateRes as never,
      });
      expect(fakeCreateRes.statusCode).toBe(201);
      const { uploadId: fakeId } = JSON.parse(fakeCreateRes.body) as { uploadId: string };

      const fakePutRes = makeResponse();
      await dispatch({
        method: "PUT",
        path: `/workspaces/ws-1/sessions/sess-1/attachments/${fakeId}/content`,
        url: new URL(
          `http://localhost/workspaces/ws-1/sessions/sess-1/attachments/${fakeId}/content`,
        ),
        req: makeRawRequest(fakeUsdz) as never,
        res: fakePutRes as never,
      });
      expect(fakePutRes.statusCode).toBe(415);
      expect(JSON.parse(fakePutRes.body)).toEqual({
        error: "Upload MIME type mismatch: declared model/vnd.usdz+zip, detected application/zip",
      });
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });
});
