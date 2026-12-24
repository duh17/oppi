import { basename } from "node:path";

import {
  DefaultResourceLoader,
  SettingsManager,
  getAgentDir,
  type PromptTemplate,
} from "@earendil-works/pi-coding-agent";

import { getCommitDetail } from "./git-commits.js";
import { gitTrustForWorkspace } from "./git-safe.js";
import { HttpStatusError } from "./http-status-error.js";
import { resolveInstalledPiResources } from "./installed-pi-resources.js";
import { SandboxProjectFiles } from "./sandbox-project-files.js";
import { normalizePath } from "./shared/path-utils.js";
import { getGitStatus } from "./git-status.js";
import { workspaceMountRoot } from "./session-work-root.js";
import { buildWorkspaceReviewFilesResponse } from "./workspace-review.js";
import { resolveWorkspaceWorktree } from "./worktrees.js";
import type { Session, Workspace, WorkspaceQuickActionOption } from "./types.js";

export class WorkspaceQuickActionSessionError extends HttpStatusError {}

type QuickActionSelectedFile = {
  path: string;
};

type QuickActionCommitContext = {
  sha: string;
  message: string;
};

type QuickActionSessionSelection = {
  files: QuickActionSelectedFile[];
  visiblePrompt: string;
  sessionName: string;
  promptTemplateName: string;
};

export async function loadWorkspacePromptTemplates(
  workspace: Workspace,
  dataDir: string,
): Promise<PromptTemplate[]> {
  const cwd = workspaceMountRoot(workspace, { create: true });
  const agentDir = getAgentDir();
  const sandboxFiles =
    workspace.runtime === "sandbox"
      ? new SandboxProjectFiles({ cwd, agentDir, dataDir })
      : undefined;
  const settingsManager = SettingsManager.create(cwd, agentDir, { projectTrusted: !sandboxFiles });
  await sandboxFiles?.provideSettings(settingsManager);
  const { prompts } = await resolveInstalledPiResources({ cwd, agentDir, settingsManager });
  const scopes = new Map(
    ((await sandboxFiles?.confinePrompts(prompts)) ?? prompts)
      .filter((resource) => resource.enabled)
      .map((resource) => [resource.path, resource.metadata.scope]),
  );
  // The loader resolves packages too, and installs missing ones, so it gets no settings: it only
  // reads the prompt files found above, whose scope it then cannot know.
  const loader = new DefaultResourceLoader({
    cwd,
    agentDir,
    settingsManager: SettingsManager.inMemory({}, { projectTrusted: false }),
    additionalPromptTemplatePaths: [...scopes.keys()],
    noExtensions: true,
    noSkills: true,
    noPromptTemplates: true,
    noThemes: true,
    noContextFiles: true,
    ...(sandboxFiles ? { promptsOverride: sandboxFiles.keepConfined } : {}),
  });
  await loader.reload();
  return loader.getPrompts().prompts.map((prompt) => ({
    ...prompt,
    sourceInfo: {
      ...prompt.sourceInfo,
      scope: scopes.get(prompt.filePath) ?? prompt.sourceInfo.scope,
    },
  }));
}

function substitutePromptTemplateArgs(content: string, args: string[]): string {
  let result = content;

  result = result.replace(/\$(\d+)/g, (_, num: string) => {
    const index = Number.parseInt(num, 10) - 1;
    return args[index] ?? "";
  });

  result = result.replace(
    /\$\{@:(\d+)(?::(\d+))?\}/g,
    (_, startStr: string, lengthStr?: string) => {
      const start = Math.max(0, Number.parseInt(startStr, 10) - 1);
      if (lengthStr) {
        const length = Number.parseInt(lengthStr, 10);
        return args.slice(start, start + length).join(" ");
      }
      return args.slice(start).join(" ");
    },
  );

  const allArgs = args.join(" ");
  return result.replace(/\$ARGUMENTS/g, allArgs).replace(/\$@/g, allArgs);
}

function displayTemplateName(name: string): string {
  return name
    .split(/[-_\s]+/g)
    .filter(Boolean)
    .map((part) => part.charAt(0).toUpperCase() + part.slice(1))
    .join(" ");
}

function appendCommitContext(prompt: string, commit: QuickActionCommitContext | undefined): string {
  const trimmed = prompt.trim();
  if (!commit) {
    return trimmed;
  }

  const block = [
    "Selected commit:",
    `- SHA: ${commit.sha}`,
    `- Message: ${commit.message}`,
    "Use this commit as the source context for the selected files.",
  ].join("\n");

  return trimmed ? `${trimmed}\n\n${block}` : block;
}

function uniqueNormalizedPaths(paths: string[]): string[] {
  return Array.from(
    new Set(paths.map((p) => normalizePath(p)).filter((value) => value.length > 0)),
  );
}

async function resolveQuickActionReviewWorkspace(
  workspace: Workspace,
  selectedSession: Session | undefined,
  options: { dataDir?: string; worktreeId?: string } = {},
): Promise<Workspace> {
  const worktreeId = options.worktreeId?.trim() || selectedSession?.worktreeId?.trim();
  if (!worktreeId) {
    return workspace;
  }

  const worktree = await resolveWorkspaceWorktree(workspace, worktreeId, options);
  if (!worktree?.path) {
    throw new WorkspaceQuickActionSessionError(409, "Workspace worktree unavailable");
  }

  return { ...workspace, hostMount: worktree.path };
}

export async function loadWorkspaceQuickActionOptions(
  workspace: Workspace,
  options: { selectedSession?: Session; dataDir: string; worktreeId?: string },
): Promise<WorkspaceQuickActionOption[]> {
  const reviewWorkspace = await resolveQuickActionReviewWorkspace(
    workspace,
    options.selectedSession,
    {
      dataDir: options.dataDir,
      worktreeId: options.worktreeId,
    },
  );
  const templates = await loadWorkspacePromptTemplates(reviewWorkspace, options.dataDir);
  return templates.map((template): WorkspaceQuickActionOption => ({
    id: `prompt:${template.name}`,
    title: displayTemplateName(template.name),
    commandName: template.name,
    description: template.description,
    argumentHint: template.argumentHint,
    source: "prompt",
    sourceScope: template.sourceInfo.scope,
    promptTemplateName: template.name,
  }));
}

export async function prepareWorkspaceQuickActionSession(args: {
  workspaceId: string;
  workspace: Workspace;
  paths: string[];
  selectedSession?: Session;
  worktreeId?: string;
  commitSha?: string;
  promptTemplateName: string;
  dataDir: string;
}): Promise<QuickActionSessionSelection> {
  const { workspace, paths, selectedSession } = args;
  const promptTemplateName = args.promptTemplateName?.trim();
  const commitSha = args.commitSha?.trim();

  if (!promptTemplateName) {
    throw new WorkspaceQuickActionSessionError(400, "promptTemplateName required");
  }

  const reviewWorkspace = await resolveQuickActionReviewWorkspace(workspace, selectedSession, {
    dataDir: args.dataDir,
    worktreeId: args.worktreeId,
  });

  // reviewWorkspace.hostMount may be a worktree checkout; trust follows the workspace.
  const gitTrust = gitTrustForWorkspace(workspace);
  let workspaceGitStatus: Awaited<ReturnType<typeof getGitStatus>> | undefined;
  if (!commitSha) {
    workspaceGitStatus = await getGitStatus(reviewWorkspace.hostMount, gitTrust);
    if (!workspaceGitStatus.isGitRepo) {
      throw new WorkspaceQuickActionSessionError(409, "Workspace is not a git repository");
    }
  }

  const templates = await loadWorkspacePromptTemplates(reviewWorkspace, args.dataDir);
  const template = templates.find((candidate) => candidate.name === promptTemplateName);
  if (!template) {
    throw new WorkspaceQuickActionSessionError(
      400,
      `Unknown prompt template: ${promptTemplateName}`,
    );
  }

  const uniquePaths = uniqueNormalizedPaths(paths);

  if (uniquePaths.length === 0) {
    throw new WorkspaceQuickActionSessionError(400, "paths array required");
  }

  const requestedFiles: QuickActionSelectedFile[] = [];
  let commitContext: QuickActionCommitContext | undefined;

  if (commitSha) {
    let commitDetail: Awaited<ReturnType<typeof getCommitDetail>>;
    try {
      commitDetail = await getCommitDetail(reviewWorkspace.hostMount, gitTrust, commitSha);
    } catch (error) {
      const message = error instanceof Error ? error.message : "Commit not found";
      const status = message === "Invalid commit SHA" ? 400 : 404;
      throw new WorkspaceQuickActionSessionError(status, message);
    }

    commitContext = {
      sha: commitDetail.sha,
      message: commitDetail.message,
    };

    const commitFilesByPath = new Map(
      commitDetail.files.map((file) => [normalizePath(file.path), file] as const),
    );
    const missingPaths: string[] = [];

    for (const path of uniquePaths) {
      const file = commitFilesByPath.get(path);
      if (!file) {
        missingPaths.push(path);
        continue;
      }
      requestedFiles.push(file);
    }

    if (missingPaths.length > 0) {
      throw new WorkspaceQuickActionSessionError(
        400,
        `Selected files are not part of commit ${commitDetail.sha}: ${missingPaths.join(", ")}`,
      );
    }
  } else {
    if (!workspaceGitStatus) {
      throw new WorkspaceQuickActionSessionError(409, "Workspace is not a git repository");
    }

    const review = buildWorkspaceReviewFilesResponse({
      workspaceId: args.workspaceId,
      gitStatus: workspaceGitStatus,
      selectedSession,
      workspaceRoot: reviewWorkspace.hostMount,
    });

    const reviewFilesByPath = new Map(
      review.files.map((file) => [normalizePath(file.path), file] as const),
    );
    const missingPaths: string[] = [];

    for (const path of uniquePaths) {
      const file = reviewFilesByPath.get(path);
      if (!file) {
        missingPaths.push(path);
        continue;
      }
      requestedFiles.push(file);
    }

    if (missingPaths.length > 0) {
      throw new WorkspaceQuickActionSessionError(
        400,
        `Selected files are no longer available in the current review: ${missingPaths.join(", ")}`,
      );
    }
  }

  const title = displayTemplateName(promptTemplateName);
  const onlyFile = requestedFiles.length === 1 ? requestedFiles[0] : undefined;
  const sessionName = (
    commitContext
      ? `${title}: ${commitContext.sha}`
      : onlyFile
        ? `${title}: ${basename(onlyFile.path)}`
        : `${title}: ${requestedFiles.length} files`
  ).slice(0, 160);
  const visiblePrompt = appendCommitContext(
    substitutePromptTemplateArgs(
      template.content.trim(),
      requestedFiles.map((file) => file.path),
    ),
    commitContext,
  );

  return {
    files: requestedFiles,
    visiblePrompt,
    sessionName,
    promptTemplateName,
  };
}
