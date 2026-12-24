import type { IncomingMessage, ServerResponse } from "node:http";

import { getAgentDir } from "@earendil-works/pi-coding-agent";

import {
  completeHostPath,
  createHostWorkspaceDirectory,
  discoverProjects,
  getHostPathStatus,
  scanDirectories,
} from "../host.js";
import { resolveResourceCwd } from "../pi-resources.js";
import { projectTrustState } from "../project-trust.js";
import { piResourceFolder, sandboxMounts, type PiResourceFolder } from "../pi-resource-folder.js";
import { runPiResources } from "../pi-resources-process.js";
import { sandboxMountRoots } from "../sandbox-host-extensions.js";
import { workspaceMountRoot } from "../session-work-root.js";
import {
  httpStatusForPiResourceError,
  WorkspaceResourceScopeError,
} from "../settings/pi-resource-errors.js";
import type { ProjectTrustState } from "../types.js";
import { answerStatusError } from "./http.js";
import type { RouteContext, RouteDispatcher, RouteHelpers } from "./types.js";

function errorMessage(err: unknown, fallback: string): string {
  return err instanceof Error ? err.message : fallback;
}

export function createSkillRoutes(ctx: RouteContext, helpers: RouteHelpers): RouteDispatcher {
  function resolveScopedResourceCwd(options: { workspaceId?: string; cwd?: string }): {
    cwd?: string;
    workspaceScoped: boolean;
    /** Present for a host folder; sandbox sessions and the unscoped catalog have no gate. */
    projectTrust?: ProjectTrustState;
  } {
    if (options.workspaceId === undefined) {
      const cwd = options.cwd?.trim() ? resolveResourceCwd(options.cwd) : undefined;
      return {
        cwd,
        workspaceScoped: false,
        projectTrust: cwd ? projectTrustState(cwd, getAgentDir()) : undefined,
      };
    }

    const workspaceId = options.workspaceId.trim();
    if (!workspaceId) {
      throw new WorkspaceResourceScopeError("workspaceId must not be empty", 400);
    }

    const workspace = ctx.storage.getWorkspace(workspaceId);
    if (!workspace) {
      throw new WorkspaceResourceScopeError("Workspace not found", 404);
    }

    const cwd = workspaceMountRoot(workspace, { create: true });
    return {
      cwd,
      workspaceScoped: true,
      projectTrust:
        workspace.runtime === "sandbox" ? undefined : projectTrustState(cwd, getAgentDir()),
    };
  }

  async function handleListSkills(url: URL, res: ServerResponse): Promise<void> {
    try {
      const { cwd, projectTrust } = resolveScopedResourceCwd({
        workspaceId: url.searchParams.get("workspaceId") ?? undefined,
        cwd: url.searchParams.get("cwd") ?? undefined,
      });
      if (cwd) {
        helpers.json(res, {
          skills: await runPiResources(
            resourceFolder(cwd),
            "listSkills",
            projectTrust !== "distrusted",
          ),
        });
        return;
      }
      helpers.json(res, { skills: ctx.skillRegistry.list() });
    } catch (err: unknown) {
      helpers.error(
        res,
        httpStatusForPiResourceError(err, 400),
        errorMessage(err, "Failed to resolve Pi skills for cwd"),
      );
    }
  }

  async function handleListExtensions(url: URL, res: ServerResponse): Promise<void> {
    try {
      const { cwd, projectTrust } = resolveScopedResourceCwd({
        workspaceId: url.searchParams.get("workspaceId") ?? undefined,
        cwd: url.searchParams.get("cwd") ?? undefined,
      });
      // listFromResolvedResources already dedupes by extension name.
      const extensions = (
        await runPiResources(resourceFolder(cwd), "listExtensions", projectTrust !== "distrusted")
      ).map((ext) => ({
        ...ext,
        enabled: ext.enabled ?? true,
        source: "pi" as const,
      }));

      // Workspace settings show this once for skills, extensions, and MCP servers.
      helpers.json(res, projectTrust ? { extensions, projectTrust } : { extensions });
    } catch (err: unknown) {
      helpers.error(
        res,
        httpStatusForPiResourceError(err, 400),
        errorMessage(err, "Failed to resolve Pi extensions for cwd"),
      );
    }
  }

  async function handleGetSkillDetail(name: string, url: URL, res: ServerResponse): Promise<void> {
    try {
      const cwd = url.searchParams.get("cwd") ?? undefined;
      if (cwd) {
        const detail = await runPiResources(resourceFolder(cwd), "skillDetail", name);
        if (!detail) {
          helpers.error(res, 404, "Skill not found");
          return;
        }
        helpers.json(res, detail);
        return;
      }

      const detail = ctx.skillRegistry.getDetail(name);
      if (!detail) {
        helpers.error(res, 404, "Skill not found");
        return;
      }
      helpers.json(res, detail);
    } catch (err: unknown) {
      helpers.error(
        res,
        httpStatusForPiResourceError(err, 400),
        errorMessage(err, "Failed to load skill detail"),
      );
    }
  }

  async function handleGetSkillFile(name: string, url: URL, res: ServerResponse): Promise<void> {
    const filePath = url.searchParams.get("path");
    if (!filePath) {
      helpers.error(res, 400, "path parameter required");
      return;
    }

    try {
      const cwd = url.searchParams.get("cwd") ?? undefined;
      if (cwd) {
        const content = await runPiResources(resourceFolder(cwd), "skillFile", name, filePath);
        if (content === undefined) {
          helpers.error(res, 404, "File not found");
          return;
        }
        helpers.json(res, { content });
        return;
      }

      const content = ctx.skillRegistry.getFileContent(name, filePath);
      if (content === undefined) {
        helpers.error(res, 404, "File not found");
        return;
      }
      helpers.json(res, { content });
    } catch (err: unknown) {
      helpers.error(
        res,
        httpStatusForPiResourceError(err, 400),
        errorMessage(err, "Failed to load skill file"),
      );
    }
  }

  function resourceFolder(path: string | undefined): PiResourceFolder {
    return piResourceFolder(resolveResourceCwd(path), ctx.storage.listWorkspaces());
  }

  /** True for a directory that is the mount of a sandbox workspace. */
  function sandboxMountMatcher(): (dir: string) => boolean {
    const mounts = new Set(sandboxMounts(ctx.storage.listWorkspaces()));
    return (dir) => sandboxMountRoots(dir).some((place) => mounts.has(place));
  }

  async function handleListDirectories(url: URL, res: ServerResponse): Promise<void> {
    const root = url.searchParams.get("root");
    const isSandboxMount = sandboxMountMatcher();
    const dirs = root
      ? await scanDirectories(root, isSandboxMount)
      : await discoverProjects(isSandboxMount);
    helpers.json(res, { directories: dirs });
  }

  function handleGetHostPathStatus(url: URL, res: ServerResponse): void {
    const path = url.searchParams.get("path")?.trim();
    if (!path) {
      helpers.json(res, {
        status: {
          path: "",
          resolvedPath: "",
          exists: false,
          isDirectory: false,
          isFile: false,
          issue: "missing",
          message: "Path required",
        },
      });
      return;
    }

    helpers.json(res, { status: getHostPathStatus(path) });
  }

  function handleListHostPathCompletions(url: URL, res: ServerResponse): void {
    const prefix = url.searchParams.get("prefix") ?? "";
    const limit = Number.parseInt(url.searchParams.get("limit") ?? "20", 10) || 20;
    helpers.json(res, { completions: completeHostPath(prefix, limit) });
  }

  async function handleSetPiResourceEnabled(
    req: IncomingMessage,
    res: ServerResponse,
  ): Promise<void> {
    const body = await helpers.parseBody<{
      workspaceId?: unknown;
      cwd?: unknown;
      type?: unknown;
      path?: unknown;
      enabled?: unknown;
    }>(req);

    const type = body.type;
    if (type !== "skills" && type !== "extensions") {
      helpers.error(res, 400, "type must be skills or extensions");
      return;
    }
    if (typeof body.path !== "string" || body.path.trim().length === 0) {
      helpers.error(res, 400, "path required");
      return;
    }
    if (typeof body.enabled !== "boolean") {
      helpers.error(res, 400, "enabled boolean required");
      return;
    }

    if (body.workspaceId !== undefined && typeof body.workspaceId !== "string") {
      helpers.error(res, 400, "workspaceId must be a string");
      return;
    }

    try {
      const scope = resolveScopedResourceCwd({
        workspaceId: typeof body.workspaceId === "string" ? body.workspaceId : undefined,
        cwd: typeof body.cwd === "string" ? body.cwd : undefined,
      });
      // Toggles write project settings, which Pi ignores for a distrusted project.
      if (scope.projectTrust === "distrusted") {
        helpers.error(res, 409, "Pi ignores this project's settings because it is not trusted");
        return;
      }
      await runPiResources(resourceFolder(scope.cwd), "setEnabled", {
        type,
        path: body.path,
        enabled: body.enabled,
        preferProjectScope: scope.workspaceScoped || scope.cwd !== undefined,
      });
      helpers.json(res, { ok: true });
    } catch (err: unknown) {
      helpers.error(
        res,
        httpStatusForPiResourceError(err, 400),
        errorMessage(err, "Failed to update Pi resource settings"),
      );
    }
  }

  async function handleCreateHostPath(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const body = await helpers.parseBody<{ path?: unknown; confirmed?: unknown }>(req);
    if (body.confirmed !== true) {
      helpers.error(res, 400, "Directory creation requires explicit confirmation");
      return;
    }
    if (typeof body.path !== "string" || body.path.trim().length === 0) {
      helpers.error(res, 400, "path required");
      return;
    }

    try {
      const result = createHostWorkspaceDirectory(body.path);
      helpers.json(res, result, result.created ? 201 : 200);
    } catch (err: unknown) {
      if (answerStatusError(helpers, res, err)) return;
      const message = err instanceof Error ? err.message : "Failed to create directory";
      helpers.error(res, 500, message);
    }
  }

  return async ({ method, path, url, req, res }) => {
    if (path === "/skills" && method === "GET") {
      await handleListSkills(url, res);
      return true;
    }

    if (path === "/extensions" && method === "GET") {
      await handleListExtensions(url, res);
      return true;
    }

    if (path === "/pi/resources/enabled" && method === "POST") {
      await handleSetPiResourceEnabled(req, res);
      return true;
    }

    // Skill detail + file access
    const skillFileMatch = path.match(/^\/skills\/([^/]+)\/file$/);
    if (skillFileMatch && method === "GET") {
      await handleGetSkillFile(skillFileMatch[1], url, res);
      return true;
    }

    const skillDetailMatch = path.match(/^\/skills\/([^/]+)$/);
    if (skillDetailMatch && method === "GET") {
      await handleGetSkillDetail(skillDetailMatch[1], url, res);
      return true;
    }

    // Host discovery
    if (path === "/host/directories" && method === "GET") {
      await handleListDirectories(url, res);
      return true;
    }

    if (path === "/host/path/status" && method === "GET") {
      handleGetHostPathStatus(url, res);
      return true;
    }

    if (path === "/host/path/completions" && method === "GET") {
      handleListHostPathCompletions(url, res);
      return true;
    }

    if (path === "/host/path/create" && method === "POST") {
      await handleCreateHostPath(req, res);
      return true;
    }

    return false;
  };
}
