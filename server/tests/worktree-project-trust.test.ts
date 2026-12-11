import { execFileSync } from "node:child_process";
import { mkdirSync, realpathSync, symlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import {
  ModelRuntime,
  ProjectTrustStore,
  type AgentSession,
} from "@earendil-works/pi-coding-agent";
import { fauxAssistantMessage, fauxProvider } from "@earendil-works/pi-ai/providers/faux";
import type { ConversationId } from "@earendil-works/pi-durable";
import { BasePromptDoc } from "../plugins/project-context/contract.js";
import type { DurableHarness } from "../src/durable-harness.js";
import {
  PROJECT_TRUST_OPTIONS,
  projectTrustState,
  syncUntrustedProjectWarning,
  untrustedProjectResourcesWarning,
  untrustedProjectSkippedResources,
} from "../src/project-trust.js";
import { SdkBackend, type SdkBackendConfig } from "../src/sdk-backend.js";
import { SessionManager } from "../src/sessions.js";
import { Storage } from "../src/storage.js";
import type { Session, Workspace } from "../src/types.js";
import { createWorkspaceWorktree, managedWorktreeMainCheckout } from "../src/worktrees.js";
import { bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS } from "./harness/durable-boot.js";
import { makeTempDir } from "./harness/temp-dir.js";

beforeAll(bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS);

function gitIn(cwd: string, args: string[]): string {
  return execFileSync("git", args, { cwd, encoding: "utf8" }).trim();
}

function initRepoWithProjectResources(): string {
  const repo = realpathSync(makeTempDir("oppi-wt-trust-repo-"));
  gitIn(repo, ["init", "--initial-branch=main"]);
  gitIn(repo, ["config", "user.email", "oppi-test@example.invalid"]);
  gitIn(repo, ["config", "user.name", "Oppi Test"]);
  mkdirSync(join(repo, ".pi", "skills", "proj-skill"), { recursive: true });
  mkdirSync(join(repo, ".pi", "prompts"), { recursive: true });
  mkdirSync(join(repo, ".pi", "extensions"), { recursive: true });
  mkdirSync(join(repo, "apps", "x"), { recursive: true });
  writeFileSync(join(repo, "apps", "x", "README.md"), "# app x\n");
  writeFileSync(
    join(repo, ".pi", "settings.json"),
    JSON.stringify({ defaultThinkingLevel: "low" }),
  );
  writeFileSync(join(repo, ".pi", "mcp.json"), JSON.stringify({ mcpServers: {} }));
  writeFileSync(
    join(repo, ".pi", "skills", "proj-skill", "SKILL.md"),
    "---\nname: proj-skill\ndescription: Project skill\n---\nBody\n",
  );
  writeFileSync(join(repo, ".pi", "prompts", "check.md"), "Check the project.\n");
  writeFileSync(join(repo, ".pi", "extensions", "noop.ts"), "export default function() {}\n");
  writeFileSync(join(repo, ".pi", "SYSTEM.md"), "PROJECT_TRUST_SYSTEM_PROMPT\n");
  gitIn(repo, ["add", "."]);
  gitIn(repo, ["commit", "-m", "initial with project resources"]);
  return repo;
}

function sessionOf(backend: SdkBackend): AgentSession {
  return (backend as unknown as { piSession: AgentSession }).piSession;
}

describe("worktree project trust helpers", () => {
  let agentDir: string;
  let previousHome: string | undefined;

  beforeEach(() => {
    agentDir = makeTempDir("oppi-trust-helpers-agent-");
    previousHome = process.env.HOME;
  });

  afterEach(() => {
    if (previousHome === undefined) delete process.env.HOME;
    else process.env.HOME = previousHome;
  });

  it("maps only Oppi-managed worktrees back to their main checkout git root", async () => {
    const dataDir = realpathSync(makeTempDir("oppi-trust-data-"));
    const repoRoot = initRepoWithProjectResources();
    const subfolder = join(repoRoot, "apps", "x");
    const otherFolder = realpathSync(makeTempDir("oppi-trust-other-"));

    const workspace: Workspace = {
      id: "ws-1",
      name: "Repo",
      hostMount: repoRoot,
      runtime: "host",
      skills: [],
      createdAt: Date.now(),
      updatedAt: Date.now(),
    };
    const subWorkspace: Workspace = {
      ...workspace,
      id: "ws-sub",
      hostMount: subfolder,
    };
    const otherWorkspace: Workspace = {
      ...workspace,
      id: "ws-2",
    };

    const wt = await createWorkspaceWorktree(workspace, { branch: "feat/root-map" }, { dataDir });
    const subWt = await createWorkspaceWorktree(
      subWorkspace,
      { branch: "feat/sub-map" },
      { dataDir },
    );
    const otherWt = await createWorkspaceWorktree(
      otherWorkspace,
      { branch: "feat/other-ws" },
      { dataDir },
    );

    const symlinkWorktree = join(dataDir, "worktrees", workspace.id, "wt_symlink-escape");
    symlinkSync(otherFolder, symlinkWorktree);

    // Worktree root and deeper subfolders map into the repo's git root.
    expect(await managedWorktreeMainCheckout(workspace, wt.path, dataDir)).toBe(repoRoot);
    expect(await managedWorktreeMainCheckout(workspace, join(wt.path, "apps", "x"), dataDir)).toBe(
      subfolder,
    );

    // A workspace rooted at a subfolder still maps its worktree root to the git root, not the subfolder.
    expect(await managedWorktreeMainCheckout(subWorkspace, subWt.path, dataDir)).toBe(repoRoot);
    expect(
      await managedWorktreeMainCheckout(subWorkspace, join(subWt.path, "apps", "x"), dataDir),
    ).toBe(subfolder);

    // Non-worktree paths, sandboxes, symlink escapes, `..` escapes, and other workspaces must not inherit.
    expect(await managedWorktreeMainCheckout(workspace, repoRoot, dataDir)).toBeUndefined();
    expect(await managedWorktreeMainCheckout(workspace, otherFolder, dataDir)).toBeUndefined();
    expect(await managedWorktreeMainCheckout(undefined, wt.path, dataDir)).toBeUndefined();
    expect(
      await managedWorktreeMainCheckout({ ...workspace, runtime: "sandbox" }, wt.path, dataDir),
    ).toBeUndefined();
    expect(await managedWorktreeMainCheckout(workspace, symlinkWorktree, dataDir)).toBeUndefined();
    expect(
      await managedWorktreeMainCheckout(workspace, join(wt.path, "..", "..", "outside"), dataDir),
    ).toBeUndefined();
    expect(
      await managedWorktreeMainCheckout(
        workspace,
        join(dataDir, "worktrees", workspace.id, "..", otherWorkspace.id, otherWt.id),
        dataDir,
      ),
    ).toBeUndefined();
    expect(await managedWorktreeMainCheckout(workspace, otherWt.path, dataDir)).toBeUndefined();
  });

  it("drops earlier untrusted-project warnings when trust later succeeds", () => {
    const session: { warnings?: string[] } = {
      warnings: [
        "Other warning",
        "This project is not trusted; did not load project settings, MCP servers.",
      ],
    };

    expect(syncUntrustedProjectWarning(session, undefined)).toBe(false);
    expect(session.warnings).toEqual(["Other warning"]);

    const onlyTrust: { warnings?: string[] } = {
      warnings: ["This project is not trusted; did not load project settings."],
    };
    expect(syncUntrustedProjectWarning(onlyTrust, undefined)).toBe(false);
    expect(onlyTrust.warnings).toBeUndefined();
  });

  it("inherits the main checkout decision over an ancestor of the worktree path", () => {
    const parentOfWorktree = realpathSync(makeTempDir("oppi-trust-wt-parent-"));
    const worktreeDir = join(parentOfWorktree, "wt_feat");
    const mainCheckout = realpathSync(makeTempDir("oppi-trust-main-"));
    mkdirSync(worktreeDir, { recursive: true });

    const store = new ProjectTrustStore(agentDir);
    store.set(parentOfWorktree, true);
    store.set(mainCheckout, false);

    // Without inheritance, walking up from worktreeDir hits parentOfWorktree (trusted).
    expect(projectTrustState(worktreeDir, agentDir)).toBe("trusted");
    // With inheritance from mainCheckout, mainCheckout's distrusted decision wins.
    expect(projectTrustState(worktreeDir, agentDir, mainCheckout)).toBe("distrusted");

    // An explicit decision saved directly on the worktree still applies.
    store.set(worktreeDir, true);
    expect(projectTrustState(worktreeDir, agentDir, mainCheckout)).toBe("trusted");
  });

  it("lists skipped project resources and ignores ~/.agents/skills", () => {
    const fakeHome = realpathSync(makeTempDir("oppi-trust-home-"));
    process.env.HOME = fakeHome;
    mkdirSync(join(fakeHome, ".agents", "skills"), { recursive: true });

    const cleanDir = join(fakeHome, "clean-project");
    mkdirSync(cleanDir, { recursive: true });
    expect(untrustedProjectSkippedResources(cleanDir)).toEqual([]);
    expect(untrustedProjectResourcesWarning(cleanDir)).toBeUndefined();

    const projectDir = join(fakeHome, "repo");
    mkdirSync(join(projectDir, ".pi", "extensions"), { recursive: true });
    mkdirSync(join(projectDir, ".pi", "prompts"), { recursive: true });
    mkdirSync(join(projectDir, ".pi", "themes"), { recursive: true });
    mkdirSync(join(projectDir, ".agents", "skills"), { recursive: true });
    writeFileSync(join(projectDir, ".pi", "settings.json"), "{}");
    writeFileSync(join(projectDir, ".pi", "mcp.json"), "{}");
    writeFileSync(join(projectDir, ".pi", "APPEND_SYSTEM.md"), "extra");

    expect(untrustedProjectSkippedResources(projectDir)).toEqual([
      "project settings",
      "MCP servers",
      "extensions",
      "skills",
      "prompts",
      "themes",
      "system prompt",
    ]);
    expect(untrustedProjectResourcesWarning(projectDir)).toBe(
      "This project is not trusted; did not load project settings, MCP servers, extensions, skills, prompts, themes, system prompt.",
    );
  });
});

describe("worktree project trust in classic and durable sessions", () => {
  let agentDir: string;
  let dataDir: string;
  let previousAgentDir: string | undefined;
  const backends: SdkBackend[] = [];
  const managers: SessionManager[] = [];

  async function installFauxModel(): Promise<ModelRuntime> {
    const models = await ModelRuntime.create({
      authPath: join(agentDir, "auth.json"),
      modelsPath: null,
      modelsStorePath: join(agentDir, "models-cache.json"),
      refreshOnCreate: false,
    });
    const faux = fauxProvider({ models: [{ id: "faux-1" }] });
    faux.setResponses([fauxAssistantMessage("ok")]);
    models.registerNativeProvider(faux.provider);
    await models.setRuntimeApiKey("faux", "test-only-faux-credential");
    await models.refresh({ allowNetwork: false });
    vi.spyOn(ModelRuntime, "create").mockResolvedValue(models);
    return models;
  }

  beforeEach(async () => {
    agentDir = realpathSync(makeTempDir("oppi-wt-trust-agent-"));
    dataDir = realpathSync(makeTempDir("oppi-wt-trust-data-"));
    previousAgentDir = process.env.PI_CODING_AGENT_DIR;
    process.env.PI_CODING_AGENT_DIR = agentDir;
    writeFileSync(
      join(agentDir, "settings.json"),
      JSON.stringify({
        defaultProvider: "faux",
        defaultModel: "faux-1",
        defaultThinkingLevel: "off",
        compaction: { enabled: false },
      }),
    );
    await installFauxModel();
  });

  afterEach(async () => {
    await Promise.all(backends.splice(0).map((backend) => backend.dispose()));
    await Promise.all(managers.splice(0).map((manager) => manager.close()));
    vi.restoreAllMocks();
    if (previousAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
    else process.env.PI_CODING_AGENT_DIR = previousAgentDir;
  });

  function makeWorkspaceAndSession(
    storage: Storage,
    repo: string,
    options: { durable?: boolean; worktreeId?: string } = {},
  ): { workspace: Workspace; session: Session } {
    const workspace = storage.createWorkspace({ name: "TrustedRepo", hostMount: repo });
    const session = storage.createSession("Worktree Trust Test", "faux/faux-1");
    session.workspaceId = workspace.id;
    if (options.worktreeId) session.worktreeId = options.worktreeId;
    if (options.durable) session.serverDurable = { storeId: session.id };
    storage.saveSession(session);
    return { workspace, session };
  }

  describe("durable backend", () => {
    async function startDurable(
      hostMount: string,
      options: { worktree?: boolean; withViewer?: boolean; branch?: string },
    ) {
      const storage = new Storage(dataDir);
      storage.mutateConfig(() => ({ experimental: { serverDurable: true } }));
      const { workspace, session } = makeWorkspaceAndSession(storage, hostMount, { durable: true });
      let worktreePath: string | undefined;
      if (options.worktree) {
        const wt = await createWorkspaceWorktree(
          workspace,
          { branch: options.branch ?? "feat/trust-test" },
          { dataDir },
        );
        worktreePath = wt.path;
        session.worktreeId = wt.id;
        storage.saveSession(session);
      }
      const manager = new SessionManager(storage);
      managers.push(manager);
      const dialogs: string[] = [];
      if (options.withViewer) {
        manager.subscribeStartupUI(session.id, (message) => {
          if (message.type !== "extension_ui_request" || message.method !== "select") return;
          dialogs.push(message.title ?? "");
          void manager.respondToUIRequest(session.id, {
            type: "extension_ui_response",
            id: message.id,
            value: PROJECT_TRUST_OPTIONS[1],
          });
        });
      }
      await manager.startSession(session.id, workspace);
      const stored = storage.getSession(session.id)!;
      const runtime = await (manager as unknown as { durableHarness?: Promise<DurableHarness> })
        .durableHarness;
      const host = runtime!.host(stored.serverDurable!.storeId)!;
      const { harness } = await host.open();
      const conversationId = stored.serverDurable!.conversationId as ConversationId;
      const basePrompt = await harness.snapshot(BasePromptDoc, conversationId, BACKGROUND_CONTEXT);
      return { storage, manager, workspace, stored, dialogs, basePrompt, worktreePath };
    }

    it("trusts an Oppi worktree of a trusted main checkout without prompting", async () => {
      const repo = initRepoWithProjectResources();
      new ProjectTrustStore(agentDir).set(repo, true);

      const { stored, dialogs, basePrompt } = await startDurable(repo, {
        worktree: true,
        withViewer: true,
      });

      expect(dialogs).toEqual([]);
      expect(basePrompt?.preamble).toContain("PROJECT_TRUST_SYSTEM_PROMPT");
      expect(stored.warnings ?? []).toEqual([]);
    });

    it("distrusts an Oppi worktree of an untrusted main checkout without prompting and records skipped resources", async () => {
      const repo = initRepoWithProjectResources();
      new ProjectTrustStore(agentDir).set(repo, false);

      const { stored, dialogs, basePrompt } = await startDurable(repo, {
        worktree: true,
        withViewer: true,
      });

      expect(dialogs).toEqual([]);
      expect(basePrompt?.preamble ?? "").not.toContain("PROJECT_TRUST_SYSTEM_PROMPT");
      expect(stored.warnings).toEqual([
        "This project is not trusted; did not load project settings, MCP servers, extensions, skills, prompts, system prompt.",
      ]);
    });

    it("keeps headless starts trusted when no decision is saved anywhere", async () => {
      const repo = initRepoWithProjectResources();

      const { stored, dialogs, basePrompt } = await startDurable(repo, {
        worktree: true,
        withViewer: false,
      });

      expect(dialogs).toEqual([]);
      expect(basePrompt?.preamble).toContain("PROJECT_TRUST_SYSTEM_PROMPT");
      expect(stored.warnings ?? []).toEqual([]);
    });

    it("leaves a non-worktree folder unchanged (prompts with viewer, warns when untrusted)", async () => {
      const repo = initRepoWithProjectResources();

      const prompted = await startDurable(repo, { worktree: false, withViewer: true });
      expect(prompted.dialogs).toEqual([expect.stringContaining("Trust project folder?")]);
      expect(prompted.basePrompt?.preamble).toContain("PROJECT_TRUST_SYSTEM_PROMPT");
      expect(prompted.stored.warnings ?? []).toEqual([]);

      new ProjectTrustStore(agentDir).set(repo, false);
      const untrusted = await startDurable(repo, { worktree: false, withViewer: true });
      expect(untrusted.dialogs).toEqual([]);
      expect(untrusted.basePrompt?.preamble ?? "").not.toContain("PROJECT_TRUST_SYSTEM_PROMPT");
      expect(untrusted.stored.warnings).toEqual([
        "This project is not trusted; did not load project settings, MCP servers, extensions, skills, prompts, system prompt.",
      ]);
    });

    it("inherits trust from the repo git root when the workspace folder is a subfolder", async () => {
      const repo = initRepoWithProjectResources();
      const subfolder = join(repo, "apps", "x");
      const store = new ProjectTrustStore(agentDir);

      // Distrusted repo root + trusted subfolder -> worktree loads repo root .pi/ so it must NOT be trusted.
      store.set(repo, false);
      store.set(subfolder, true);
      const distrustedRoot = await startDurable(subfolder, {
        worktree: true,
        withViewer: true,
        branch: "feat/sub-distrusted-root",
      });
      expect(distrustedRoot.dialogs).toEqual([]);
      expect(distrustedRoot.basePrompt?.preamble ?? "").not.toContain(
        "PROJECT_TRUST_SYSTEM_PROMPT",
      );
      expect(distrustedRoot.stored.warnings).toEqual([
        "This project is not trusted; did not load project settings, MCP servers, extensions, skills, prompts, system prompt.",
      ]);

      // Reverse: trusted repo root + distrusted subfolder -> worktree IS trusted.
      store.set(repo, true);
      store.set(subfolder, false);
      const trustedRoot = await startDurable(subfolder, {
        worktree: true,
        withViewer: true,
        branch: "feat/sub-trusted-root",
      });
      expect(trustedRoot.dialogs).toEqual([]);
      expect(trustedRoot.basePrompt?.preamble).toContain("PROJECT_TRUST_SYSTEM_PROMPT");
      expect(trustedRoot.stored.warnings ?? []).toEqual([]);
    });

    it("drops an earlier untrusted-project warning when trust resolves yes on a later resume", async () => {
      const repo = initRepoWithProjectResources();
      const store = new ProjectTrustStore(agentDir);
      store.set(repo, false);

      const first = await startDurable(repo, {
        worktree: true,
        withViewer: true,
        branch: "feat/resume-clear-warning",
      });
      expect(first.stored.warnings).toEqual([
        "This project is not trusted; did not load project settings, MCP servers, extensions, skills, prompts, system prompt.",
      ]);

      await first.manager.stopSession(first.stored.id);
      const saved = first.storage.getSession(first.stored.id)!;
      saved.warnings = ["Unrelated warning", ...(saved.warnings ?? [])];
      first.storage.saveSession(saved);

      store.set(repo, true);
      await first.manager.startSession(saved.id, first.workspace);
      expect(first.storage.getSession(saved.id)!.warnings).toEqual(["Unrelated warning"]);
    });
  });

  describe("classic backend", () => {
    async function startClassic(
      hostMount: string,
      options: { worktree?: boolean; hasUI?: boolean; branch?: string },
    ) {
      const storage = new Storage(dataDir);
      const { workspace, session } = makeWorkspaceAndSession(storage, hostMount);
      if (options.worktree) {
        const wt = await createWorkspaceWorktree(
          workspace,
          { branch: options.branch ?? "feat/classic-trust" },
          { dataDir },
        );
        session.worktreeId = wt.id;
        storage.saveSession(session);
      }
      const dialogs: string[] = [];
      let bridge: Parameters<NonNullable<SdkBackendConfig["onUIBridgeReady"]>>[0];
      const backend = await SdkBackend.create({
        session,
        workspace,
        dataDir,
        hasUI: () => options.hasUI ?? false,
        onUIBridgeReady: (ready) => {
          if (ready) bridge = ready;
        },
        onEvent: (event) => {
          if (event.type !== "extension_ui_request" || event.method !== "select") return;
          dialogs.push(event.title ?? "");
          bridge?.respond({ id: event.id, value: PROJECT_TRUST_OPTIONS[1] });
        },
        onEnd: vi.fn(),
      });
      backends.push(backend);
      return { backend, workspace, session, dialogs };
    }

    it("trusts an Oppi worktree of a trusted main checkout without prompting", async () => {
      const repo = initRepoWithProjectResources();
      new ProjectTrustStore(agentDir).set(repo, true);

      const { backend, session, dialogs } = await startClassic(repo, {
        worktree: true,
        hasUI: true,
      });

      expect(dialogs).toEqual([]);
      expect(sessionOf(backend).settingsManager.isProjectTrusted()).toBe(true);
      expect(session.warnings ?? []).toEqual([]);
    });

    it("distrusts an Oppi worktree of an untrusted main checkout without prompting and records skipped resources", async () => {
      const repo = initRepoWithProjectResources();
      new ProjectTrustStore(agentDir).set(repo, false);

      const { backend, session, dialogs } = await startClassic(repo, {
        worktree: true,
        hasUI: true,
      });

      expect(dialogs).toEqual([]);
      expect(sessionOf(backend).settingsManager.isProjectTrusted()).toBe(false);
      expect(session.warnings).toEqual([
        "This project is not trusted; did not load project settings, MCP servers, extensions, skills, prompts, system prompt.",
      ]);
    });

    it("keeps headless starts trusted when no decision is saved anywhere", async () => {
      const repo = initRepoWithProjectResources();

      const { backend, session, dialogs } = await startClassic(repo, {
        worktree: true,
        hasUI: false,
      });

      expect(dialogs).toEqual([]);
      expect(sessionOf(backend).settingsManager.isProjectTrusted()).toBe(true);
      expect(session.warnings ?? []).toEqual([]);
    });

    it("leaves a non-worktree folder unchanged", async () => {
      const repo = initRepoWithProjectResources();

      const prompted = await startClassic(repo, { worktree: false, hasUI: true });
      expect(prompted.dialogs).toEqual([expect.stringContaining("Trust project folder?")]);
      expect(sessionOf(prompted.backend).settingsManager.isProjectTrusted()).toBe(true);
      expect(prompted.session.warnings ?? []).toEqual([]);

      new ProjectTrustStore(agentDir).set(repo, false);
      const untrusted = await startClassic(repo, { worktree: false, hasUI: true });
      expect(untrusted.dialogs).toEqual([]);
      expect(sessionOf(untrusted.backend).settingsManager.isProjectTrusted()).toBe(false);
      expect(untrusted.session.warnings).toEqual([
        "This project is not trusted; did not load project settings, MCP servers, extensions, skills, prompts, system prompt.",
      ]);
    });

    it("inherits trust from the repo git root when the workspace folder is a subfolder", async () => {
      const repo = initRepoWithProjectResources();
      const subfolder = join(repo, "apps", "x");
      const store = new ProjectTrustStore(agentDir);

      // Distrusted repo root + trusted subfolder -> worktree loads repo root .pi/ so it must NOT be trusted.
      store.set(repo, false);
      store.set(subfolder, true);
      const distrustedRoot = await startClassic(subfolder, {
        worktree: true,
        hasUI: true,
        branch: "feat/classic-sub-distrusted-root",
      });
      expect(distrustedRoot.dialogs).toEqual([]);
      expect(sessionOf(distrustedRoot.backend).settingsManager.isProjectTrusted()).toBe(false);
      expect(distrustedRoot.session.warnings).toEqual([
        "This project is not trusted; did not load project settings, MCP servers, extensions, skills, prompts, system prompt.",
      ]);

      // Reverse: trusted repo root + distrusted subfolder -> worktree IS trusted.
      store.set(repo, true);
      store.set(subfolder, false);
      const trustedRoot = await startClassic(subfolder, {
        worktree: true,
        hasUI: true,
        branch: "feat/classic-sub-trusted-root",
      });
      expect(trustedRoot.dialogs).toEqual([]);
      expect(sessionOf(trustedRoot.backend).settingsManager.isProjectTrusted()).toBe(true);
      expect(trustedRoot.session.warnings ?? []).toEqual([]);
    });

    it("drops an earlier untrusted-project warning when trust resolves yes on a later resume", async () => {
      const repo = initRepoWithProjectResources();
      const store = new ProjectTrustStore(agentDir);
      store.set(repo, false);

      const first = await startClassic(repo, {
        worktree: true,
        hasUI: true,
        branch: "feat/classic-resume-clear-warning",
      });
      expect(first.session.warnings).toEqual([
        "This project is not trusted; did not load project settings, MCP servers, extensions, skills, prompts, system prompt.",
      ]);

      await first.backend.dispose();
      first.session.warnings = ["Unrelated warning", ...(first.session.warnings ?? [])];

      store.set(repo, true);
      const resumed = await SdkBackend.create({
        session: first.session,
        workspace: first.workspace,
        dataDir,
        hasUI: () => true,
        onEvent: vi.fn(),
        onEnd: vi.fn(),
      });
      backends.push(resumed);

      expect(sessionOf(resumed).settingsManager.isProjectTrusted()).toBe(true);
      expect(first.session.warnings).toEqual(["Unrelated warning"]);
    });
  });
});
