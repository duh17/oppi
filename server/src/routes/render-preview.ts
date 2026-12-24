import type { IncomingMessage } from "node:http";
import { basename, isAbsolute, join, relative, resolve } from "node:path";

import { isRecord } from "../shared/json-shape.js";
import { canonicalRealPath, expandHome, isPathWithinRoot } from "../shared/path-utils.js";
import {
  MAX_RENDER_MARKDOWN_BYTES,
  MAX_RENDER_PAGE_BYTES,
  RENDER_DRAW_MS,
  RENDER_PAGES,
  RenderPreviewRefusal,
  parseStatePost,
  type RenderRequestInput,
} from "../render-preview.js";
import { isDeviceAccessPrincipal } from "../request-principal.js";
import type {
  RenderCaller,
  RenderCreateRequest,
  RenderDocumentSubject,
  RenderIdiom,
  RenderSurface,
  Workspace,
} from "../types.js";
import { answerStatusError } from "./http.js";
import type { RouteContext, RouteDispatcher, RouteHelpers } from "./types.js";

const BASE = "/render/requests";
const REQUEST_PATH = /^\/render\/requests\/([^/]+)$/;
const STATE_PATH = /^\/render\/requests\/([^/]+)\/state$/;
const PAGE_PATH = /^\/render\/requests\/([^/]+)\/pages\/([^/]+)$/;
/** A create carries up to 256 KB of Markdown, which JSON escaping can grow. */
const MAX_CREATE_BODY_BYTES = 2 * 1024 * 1024;
/** A state post: `done` carries the device's report. */
const MAX_STATE_BODY_BYTES = 256 * 1024;
const MAX_WAIT_S = 25;
/** A window narrower than any phone, or wider than any screen, is a mistake. */
const WINDOW_POINTS = { min: 320, max: 2048 } as const;
const IDIOMS = new Set<string>(["phone", "pad", "mac"]);
const SURFACES = new Set<string>(["chat", "page"]);

/**
 * Render preview (`render-preview.ts`). Every row is `auth: "owner"`; each handler narrows by
 * principal, and anything else gets the 404 of a request that is not there.
 *
 * - The owner (the local socket `oppi render` uses) creates (`POST /render/requests`), reads
 *   and long-polls (`GET /render/requests/{id}?wait=25&after=<revision>`), downloads a page
 *   (`GET …/pages/{n}`) and cancels (`DELETE …`). A paired device can do none of these: it
 *   cannot make another device draw.
 * - The chosen device alone reads the request (`GET …`), posts its state (`POST …/state`) and
 *   uploads pages (`PUT …/pages/{n}`, `image/png`). The owner cannot answer for a device.
 */
export function createRenderPreviewRoutes(
  ctx: RouteContext,
  helpers: RouteHelpers,
): RouteDispatcher {
  return async ({ method, path, url, req, res, principal }) => {
    if (path !== BASE && !path.startsWith(`${BASE}/`)) return false;
    const broker = ctx.renderPreview;
    if (!broker) return false;
    const owner = principal?.kind === "owner";
    const deviceId = isDeviceAccessPrincipal(principal) ? principal.deviceId : undefined;
    try {
      if (path === BASE) {
        if (method !== "POST" || !owner) return false;
        const body = await readJsonBody(req, helpers, MAX_CREATE_BODY_BYTES);
        helpers.json(res, broker.create(createInput(ctx, body)), 201);
        return true;
      }

      const request = REQUEST_PATH.exec(path);
      if (request) {
        const id = requestId(request[1]);
        if (method === "GET" && deviceId !== undefined) {
          helpers.json(res, broker.deviceRead(id, deviceId));
          return true;
        }
        if (!owner) return false;
        if (method === "DELETE") {
          helpers.json(res, broker.cancel(id));
          return true;
        }
        if (method !== "GET") return false;
        const waitS = Math.min(MAX_WAIT_S, Math.max(0, Number(url.searchParams.get("wait")) || 0));
        if (waitS > 0) {
          const afterParam = url.searchParams.get("after");
          const after =
            afterParam !== null && Number.isInteger(Number(afterParam))
              ? Number(afterParam)
              : broker.ownerView(id).revision;
          const gone = new AbortController();
          const abort = (): void => gone.abort();
          res.on("close", abort);
          await broker.waitForChange(id, after, waitS * 1000, gone.signal);
          res.off("close", abort);
          if (res.destroyed) return true;
        }
        helpers.json(res, broker.ownerView(id));
        return true;
      }

      const state = STATE_PATH.exec(path);
      if (state) {
        if (method !== "POST" || deviceId === undefined) return false;
        const id = requestId(state[1]);
        const body = await readJsonBody(req, helpers, MAX_STATE_BODY_BYTES);
        const post = parseStatePost(body);
        if (typeof post === "string") throw new RenderPreviewRefusal(400, post);
        helpers.json(res, { id, state: broker.post(id, deviceId, post) });
        return true;
      }

      const page = PAGE_PATH.exec(path);
      if (page) {
        const id = requestId(page[1]);
        const n = Number(page[2]);
        if (method === "GET" && owner) {
          const png = await broker.readPage(id, n);
          res.writeHead(200, {
            "Content-Type": "image/png",
            "Content-Length": String(png.byteLength),
            "Cache-Control": "no-store",
          });
          res.end(png);
          return true;
        }
        if (method !== "PUT" || deviceId === undefined) return false;
        const type = req.headers["content-type"]?.split(";")[0]?.trim().toLowerCase();
        if (type !== "image/png") throw new RenderPreviewRefusal(415, "A page is image/png.");
        const data = await readRawBody(req, MAX_RENDER_PAGE_BYTES, "A page is at most 4 MB.");
        await broker.putPage(id, deviceId, n, data);
        helpers.json(res, { n, bytes: data.byteLength });
        return true;
      }
      return false;
    } catch (error) {
      if (answerStatusError(helpers, res, error)) return true;
      throw error;
    }
  };
}

/** The path's request id; a malformed `%` escape names no request. */
function requestId(raw: string | undefined): string {
  try {
    return decodeURIComponent(raw ?? "");
  } catch {
    throw new RenderPreviewRefusal(404, `No render request ${raw ?? ""}.`);
  }
}

/** Reads a JSON body, answering 413 by its declared length before reading it. */
async function readJsonBody(
  req: IncomingMessage,
  helpers: RouteHelpers,
  maxBytes: number,
): Promise<unknown> {
  if (Number(req.headers["content-length"]) > maxBytes) {
    throw new RenderPreviewRefusal(413, "The request body is too large.");
  }
  try {
    return await helpers.parseBody<unknown>(req, { maxBytes });
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    throw new RenderPreviewRefusal(message === "Request body too large" ? 413 : 400, message);
  }
}

/** A raw body up to `maxBytes`; a longer one is refused by its declared length or cut off. */
function readRawBody(req: IncomingMessage, maxBytes: number, tooLarge: string): Promise<Buffer> {
  if (Number(req.headers["content-length"]) > maxBytes) {
    return Promise.reject(new RenderPreviewRefusal(413, tooLarge));
  }
  return new Promise((resolve, reject) => {
    const chunks: Buffer[] = [];
    let total = 0;
    req.on("data", (chunk: Buffer) => {
      total += chunk.byteLength;
      if (total > maxBytes) {
        reject(new RenderPreviewRefusal(413, tooLarge));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on("end", () => resolve(Buffer.concat(chunks)));
    req.on("error", reject);
  });
}

function createInput(ctx: RouteContext, body: unknown): RenderRequestInput {
  if (!isRecord(body)) throw new RenderPreviewRefusal(400, "The body is a JSON object.");
  const { markdown, file, folder, window, prefer, surface, device, callerSessionId } = body;
  const pages = body.pages ?? RENDER_PAGES.default;
  const drawMs = body.timeoutMs ?? RENDER_DRAW_MS.default;
  const refuse = (message: string): never => {
    throw new RenderPreviewRefusal(400, message);
  };
  if (typeof markdown !== "string") refuse("markdown is the document's text.");
  if (Buffer.byteLength(markdown as string) > MAX_RENDER_MARKDOWN_BYTES) {
    throw new RenderPreviewRefusal(413, "The document is over 256 KB of Markdown.");
  }
  if (typeof file !== "string" || file === "") refuse("file is the argument as given.");
  if (typeof folder !== "string" || !isAbsolute(folder)) refuse("folder is an absolute path.");
  if (
    typeof window !== "number" ||
    !Number.isInteger(window) ||
    window < WINDOW_POINTS.min ||
    window > WINDOW_POINTS.max
  ) {
    refuse(`window is a width of ${WINDOW_POINTS.min} to ${WINDOW_POINTS.max} points.`);
  }
  if (prefer !== undefined && (typeof prefer !== "string" || !IDIOMS.has(prefer))) {
    refuse("prefer is phone, pad or mac.");
  }
  if (typeof surface !== "string" || !SURFACES.has(surface)) refuse("surface is chat or page.");
  if (device !== undefined && (typeof device !== "string" || device.trim() === "")) {
    refuse("device is a device's name or id, or phone, ipad or mac.");
  }
  if (!Number.isInteger(pages) || (pages as number) < 1 || (pages as number) > RENDER_PAGES.max) {
    refuse(`pages is 1 to ${RENDER_PAGES.max}.`);
  }
  if (
    !Number.isInteger(drawMs) ||
    (drawMs as number) < RENDER_DRAW_MS.min ||
    (drawMs as number) > RENDER_DRAW_MS.max
  ) {
    refuse(`timeoutMs is ${RENDER_DRAW_MS.min} to ${RENDER_DRAW_MS.max}.`);
  }
  if (callerSessionId !== undefined && typeof callerSessionId !== "string") {
    refuse("callerSessionId is a session id.");
  }
  const { caller, workspace } = resolveCaller(ctx, callerSessionId as string | undefined);
  const subject: RenderDocumentSubject = {
    kind: "document",
    markdown: markdown as string,
    ...placeDocument(ctx, { file: file as string, folder: folder as string }, workspace),
    surface: surface as RenderSurface,
  };
  return {
    caller,
    subject,
    window: window as number,
    ...(prefer !== undefined ? { prefer: prefer as RenderIdiom } : {}),
    ...(device !== undefined ? { device: (device as string).trim() } : {}),
    pages: pages as number,
    drawMs: drawMs as number,
  };
}

/**
 * The caller from the server's own records. The session id is the CLI's claim
 * (`OPPI_CALLER_SESSION_ID`): it must exist, be running, and not run in a sandbox workspace.
 */
function resolveCaller(
  ctx: RouteContext,
  sessionId: string | undefined,
): { caller: RenderCaller; workspace?: Workspace } {
  if (sessionId === undefined) return { caller: { kind: "cli" } };
  const session = ctx.storage.getSession(sessionId);
  // 400, not 404: a create answers 404 only on a server without these routes.
  if (!session) throw new RenderPreviewRefusal(400, `No session ${sessionId}.`);
  if (session.status === "stopped" || session.status === "error") {
    throw new RenderPreviewRefusal(409, `Session ${sessionId} has ended.`);
  }
  const workspace = session.workspaceId ? ctx.storage.getWorkspace(session.workspaceId) : undefined;
  if (workspace?.runtime === "sandbox") {
    throw new RenderPreviewRefusal(
      403,
      "A session in a sandbox workspace cannot ask an app to draw.",
    );
  }
  const agentId = session.launch?.agentId;
  const agent = agentId ? ctx.storage.getAgentDefinitionStore().getAgent(agentId) : undefined;
  return {
    caller: {
      kind: "session",
      sessionId,
      ...(session.name ? { sessionName: session.name } : {}),
      ...(agentId ? { agentId } : {}),
      ...(agent ? { agentName: agent.name } : {}),
      ...(workspace ? { workspaceId: workspace.id, workspaceName: workspace.name } : {}),
    },
    ...(workspace ? { workspace } : {}),
  };
}

/**
 * Where the document's relative paths read from: the calling session's workspace, else the
 * workspace whose folder holds the file (the innermost). The file is named relative to that
 * folder when inside it, else by its host path; stdin has no file.
 *
 * Both sides are compared with their symlinks resolved: the CLI's folder is `resolve`d, not
 * realpath'd, so it keeps whatever links the caller's path went through (or none, from a shell
 * that already followed them), and a mount may be spelled through a link too (`/tmp` on macOS
 * is `/private/tmp`). The same folder spelled two ways must still be held by its workspace.
 */
function placeDocument(
  ctx: RouteContext,
  document: Pick<RenderCreateRequest, "file" | "folder">,
  sessionWorkspace: Workspace | undefined,
): Pick<RenderDocumentSubject, "workspaceId" | "sourceFilePath"> {
  const folder = realFolder(document.folder);
  const path = document.file === "-" ? undefined : join(folder, basename(document.file));
  const within = path ?? folder;
  let held: { workspace: Workspace; root: string } | undefined;
  for (const workspace of sessionWorkspace ? [sessionWorkspace] : ctx.storage.listWorkspaces()) {
    const root = realFolder(expandHome(workspace.hostMount));
    if (isPathWithinRoot(within, root) && (!held || root.length > held.root.length)) {
      held = { workspace, root };
    }
  }
  const workspace = sessionWorkspace ?? held?.workspace;
  return {
    ...(workspace ? { workspaceId: workspace.id } : {}),
    ...(path ? { sourceFilePath: held ? relative(held.root, path) : path } : {}),
  };
}

/** `folder` absolute with its symlinks resolved; as written when it does not exist here. */
function realFolder(folder: string): string {
  const absolute = resolve(folder);
  return canonicalRealPath(absolute) ?? absolute;
}
