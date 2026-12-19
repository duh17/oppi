import { mkdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { fauxAssistantMessage, fauxProvider } from "@earendil-works/pi-ai/providers/faux";
import { AgentDoc, InboxDoc, LiveDoc } from "@earendil-works/pi-durable";
import { OppiAgentDoc } from "../src/durable-agent-doc.js";
import { durableStoreDir } from "../src/durable-store.js";
import { BasePromptDoc } from "../plugins/project-context/contract.js";
import { AgentLaunchService, DelegationPolicyError } from "../src/agent-launch-service.js";
import { createAgentRoutes } from "../src/routes/agents.js";
import { createAgentScheduleDispatchHooks } from "../src/agent-schedule-dispatch.js";
import type {
  ExistingSessionDispatchInput,
  NewSessionDispatchInput,
} from "../src/agent-schedules.js";
import { Storage } from "../src/storage.js";
import { importPiDist } from "../src/pi-private.js";
import { MODEL_PROVIDER_REQUIRED, RequiredModelUnavailableError } from "../src/model-resolution.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { createIdentityRoutes } from "../src/routes/identity.js";
import { createSessionRoutes } from "../src/routes/sessions.js";
import type { RouteContext } from "../src/routes/types.js";
import type { Session } from "../src/types.js";
import {
  makeRequest,
  makeResponse,
  makeUnconfiguredVoiceBackendHealth,
} from "./harness/route-test-helpers.js";
import {
  conversationOf,
  fixture,
  gate,
  installDurableSessionsHooks,
  model,
  observe,
  otherRepo,
  spawnCall,
  toolCall,
  toolResults,
  until,
  userTexts,
  type Fixture,
} from "./helpers/durable-sessions-harness.js";

installDurableSessionsHooks();

describe("durable host caller identity", () => {
  /** The model of these tests: bash prints the caller identity its env carries; "Delegate" spawns. */
  const probingModel = (spawnArgs: Record<string, unknown> = {}) =>
    model(({ last, text }) => {
      const toolName = (last as { toolName?: string }).toolName;
      if (toolName === "bash") return fauxAssistantMessage("CHECKED");
      if (toolName?.startsWith("subagent__")) return fauxAssistantMessage("PARENT_DONE");
      if (text.includes("Delegate"))
        return spawnCall({ name: "Probe", task: "PROBE_TASK", ...spawnArgs });
      return toolCall("bash", { command: 'printf "%s" "$OPPI_CALLER_SESSION_ID"' });
    });

  /** The launch service `oppi session create` goes through, over the fixture's Storage. */
  const launchService = (f: Fixture) =>
    new AgentLaunchService({
      storage: f.storage,
      sessions: {
        startSession: (sessionId, workspace) => f.manager.startSession(sessionId, workspace),
        sendPrompt: (sessionId, message) => f.manager.sendPrompt(sessionId, message),
      },
      ensureSessionContextWindow: (session) => session,
    });

  /**
   * Run the parent's bash, spawn a child, and return both sessions with the caller identity each
   * host env gave its bash. The parent's bash runs first so the child's id can only be its own.
   */
  async function probe(f: Fixture) {
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const parentBash = async () =>
      (await toolResults(harness, parentConversation)).find((result) => result.toolName === "bash");
    await f.manager.sendPrompt(f.parent.id, "Check the caller");
    await until(async () => (await parentBash()) !== undefined, "the parent's bash");
    await f.manager.sendPrompt(f.parent.id, "Delegate the check");
    await until(() => f.storage.listSessions().length === 2, "the child session");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);
    const childBash = async () =>
      (await toolResults(harness, childConversation)).find((result) => result.toolName === "bash");
    await until(async () => (await childBash()) !== undefined, "the child's bash");
    return {
      child,
      parentCaller: (await parentBash())!.text,
      childCaller: (await childBash())!.text,
    };
  }

  it("gives a conversation's host bash its own session's caller identity, not its owner's", async () => {
    const f = await fixture(probingModel());
    const { child, parentCaller, childCaller } = await probe(f);

    expect(parentCaller).toBe(f.parent.id);
    // The child's bash attributes a launch to the child, not to the session that spawned it.
    expect(childCaller).toBe(child.id);
    expect(childCaller).not.toBe(parentCaller);
  });

  it("refuses the launch a child without the grant asks for through its bash", async () => {
    const f = await fixture(probingModel());
    const { child, childCaller } = await probe(f);

    // `oppi session create` run from that bash: the caller id is the parent of the launch.
    await expect(
      launchService(f).launch({
        agent: { name: "Grandchild" },
        target: { workspace: f.workspace },
        parentSessionId: childCaller,
        prompt: "no",
      }),
    ).rejects.toThrow(DelegationPolicyError);
    expect(
      f.storage
        .listSessions()
        .map((session) => session.id)
        .sort(),
    ).toEqual([f.parent.id, child.id].sort());
  });

  it("parents the launch a child with the grant asks for through its bash", async () => {
    const f = await fixture(probingModel({ allowNestedDelegation: true }));
    const { child, childCaller } = await probe(f);

    const result = await launchService(f).launch({
      agent: { name: "Grandchild" },
      target: { workspace: f.workspace },
      parentSessionId: childCaller,
    });
    if (result.kind !== "created") throw new Error(`unexpected ${result.kind}`);
    // The caller is the child, so the launch is parented and takes the child's auto-stop default.
    expect(result.session.launch).toMatchObject({
      parentSessionId: child.id,
      allowsNestedDelegation: true,
      autoStop: true,
    });
    expect(f.storage.listSessions().map((session) => session.id)).toContain(result.session.id);
  });
});

describe("a durable session on a server with no usable model", () => {
  const noDefault = { defaultProvider: undefined, defaultModel: undefined };

  it.each([
    // A new install: no provider and no Pi default, so the session starts without a model, and
    // after sign-in takes the first enabled one, not the registry's first.
    {
      provider: "none" as const,
      settings: { ...noDefault, enabledModels: ["faux/faux-2"] },
      refusedFor: "unknown",
      takes: "faux-2",
    },
    // Pi's default model is configured and its provider signed out: the session starts on it.
    { provider: "signed-out" as const, settings: {}, refusedFor: "faux", takes: "faux-1" },
  ])(
    "starts, refuses a prompt with a code and Pi's own words, and answers once a provider is signed in: $provider",
    async ({ provider, settings, refusedFor, takes }) => {
      const f = await fixture([fauxAssistantMessage("ANSWER_AFTER_SIGN_IN")], {
        provider,
        settings,
      });
      // What a first session is: it names no model.
      const session = f.storage.createSession("First session");
      session.serverDurable = { storeId: session.id };
      session.workspaceId = f.workspace.id;
      f.storage.saveSession(session);
      const transcript = async () =>
        (await f.manager.durableAccess.getServerDurableTrace(session.id, "full")) ?? [];

      // Opening the chat starts the session, as it starts a classic one.
      expect((await f.manager.startSession(session.id, f.workspace)).status).toBe("ready");

      // The text classic Pi refuses the same prompt with (`AgentSession.prompt`).
      const { formatNoApiKeyFoundMessage } = await importPiDist("core/auth-guidance.js", [
        "formatNoApiKeyFoundMessage",
      ]);
      const refusal = (formatNoApiKeyFoundMessage as (provider: string) => string)(refusedFor);
      await expect(f.manager.sendPrompt(session.id, "Hello")).rejects.toMatchObject({
        code: MODEL_PROVIDER_REQUIRED,
        message: refusal,
      });
      // Refused before anything was stored, and the session stays open for the next try.
      expect(await transcript()).toEqual([]);
      expect(f.manager.isActive(session.id)).toBe(true);

      await f.signIn();
      const end = observe(f.manager, session.id).next((message) => message.type === "agent_end");
      await f.manager.sendPrompt(session.id, "Hello again");
      await end;
      expect(
        (await transcript())
          .filter((event) => event.type === "assistant")
          .map((event) => event.text),
      ).toEqual(["ANSWER_AFTER_SIGN_IN"]);
      const agent = await (
        await f.openStore(session.id)
      ).snapshot(AgentDoc, conversationOf(f.storage, session), context);
      expect(agent?.model).toEqual({ provider: "faux", modelId: takes });
      // The session row names it too, as the row of a session that started with a model does.
      await until(
        () => f.storage.getSession(session.id)?.model === `faux/${takes}`,
        "the session row's model",
      );
    },
  );

  /** What a new session of `f` starts on, named `model` on its row or naming none. */
  async function startsOn(
    f: Fixture,
    row: { model?: string; required?: boolean } = {},
  ): Promise<{ model?: string; thinkingLevel?: string }> {
    const session = f.storage.createSession("First model", row.model);
    session.serverDurable = { storeId: session.id };
    session.workspaceId = f.workspace.id;
    if (row.required) session.launch = { modelPolicy: "required" };
    f.storage.saveSession(session);
    await f.manager.startSession(session.id, f.workspace);
    const agent = await (
      await f.openStore(session.id)
    ).snapshot(AgentDoc, conversationOf(f.storage, session), context);
    return {
      ...(agent?.model ? { model: `${agent.model.provider}/${agent.model.modelId}` } : {}),
      ...(agent?.thinkingLevel ? { thinkingLevel: agent.thinkingLevel } : {}),
    };
  }

  // As a classic session picks its first model (`SdkBackend.create`).
  it.each([
    {
      because: "the first admitted model, when enabledModels leave Pi's default out",
      settings: { enabledModels: ["faux/faux-2"] },
      starts: "faux-2",
    },
    {
      because: "Pi's default, when enabledModels admit it",
      settings: { defaultModel: "faux-2", enabledModels: ["faux/*"] },
      starts: "faux-2",
    },
    {
      because: "the first admitted model, without a default",
      settings: { ...noDefault, enabledModels: ["faux/faux-2"] },
      starts: "faux-2",
    },
    {
      because: "the model a plain pattern matches, as Pi resolves it",
      settings: { ...noDefault, enabledModels: ["ux-2"] },
      starts: "faux-2",
    },
    {
      because:
        "Pi's choice with no default (the first available), when enabledModels admit nothing",
      settings: { ...noDefault, enabledModels: ["other/none"] },
      starts: "faux-1",
    },
  ])("starts a session that names no model on $because", async ({ settings, starts }) => {
    expect((await startsOn(await fixture([], { settings }))).model).toBe(`faux/${starts}`);
  });

  it("starts a session that names no model on Pi's default from an unscoped provider", async () => {
    // enabledModels names `faux`, so Pi's scoped set holds only its models; the starred
    // default lives on `other`, which no pattern names and the picker shows whole.
    const f = await fixture([], {
      settings: { defaultProvider: "other", defaultModel: "other-1", enabledModels: ["faux/*"] },
    });
    const other = fauxProvider({ provider: "other", models: [{ id: "other-1" }] });
    f.models.registerNativeProvider(other.provider);
    await f.models.refresh({ allowNetwork: false });

    expect((await startsOn(f)).model).toBe("other/other-1");
  });

  it("starts a new install's first session on the model Pi chose for its provider", async () => {
    // The state after Model Providers: a built-in provider signed in, no Pi default, no
    // enabledModels. The provider's first catalog entry is not the model Pi starts on.
    const f = await fixture([], { provider: "none", settings: noDefault });
    await f.models.setRuntimeApiKey("openai", "test-only-openai-credential");
    await f.models.refresh({ allowNetwork: false });
    const { defaultModelPerProvider } = await importPiDist("core/model-resolver.js", [
      "defaultModelPerProvider",
    ]);
    const chosen = (defaultModelPerProvider as Record<string, string>).openai;
    expect(f.models.getAvailableSnapshot()[0]?.id).not.toBe(chosen);

    expect((await startsOn(f)).model).toBe(`openai/${chosen}`);
  });

  // As classic: a session's own level, else the pattern's, else the model's, else Pi's default.
  it.each([
    {
      because: "the level its enabledModels pattern names",
      settings: { enabledModels: ["faux/faux-2:high"] },
      starts: { model: "faux/faux-2", thinkingLevel: "high" },
    },
    {
      because: "the level Pi's settings keep for its model",
      settings: { modelThinkingLevels: { "faux/faux-1": "low" } },
      starts: { model: "faux/faux-1", thinkingLevel: "low" },
    },
    {
      because: "Pi's default level, when neither names one",
      settings: { defaultThinkingLevel: "medium", modelThinkingLevels: { "faux/faux-2": "low" } },
      starts: { model: "faux/faux-1", thinkingLevel: "medium" },
    },
  ])("starts a session that names no thinking level on $because", async ({ settings, starts }) => {
    expect(await startsOn(await fixture([], { settings }))).toEqual(starts);
  });

  it("starts a session on Pi's built-in thinking level when its settings keep none", async () => {
    // A new install's Pi settings name no level; a classic session then starts on Pi's own.
    const { DEFAULT_THINKING_LEVEL } = await importPiDist("core/defaults.js", [
      "DEFAULT_THINKING_LEVEL",
    ]);
    const f = await fixture([], { settings: { defaultThinkingLevel: undefined } });
    expect((await startsOn(f)).thinkingLevel).toBe(DEFAULT_THINKING_LEVEL);
  });

  it("falls back, as classic does, when the model a session names does not resolve", async () => {
    // A quick-action session inherits its source session's model, which may be gone by now.
    const f = await fixture([]);
    expect((await startsOn(f, { model: "faux/retired" })).model).toBe("faux/faux-1");
  });

  it("fails a launch that requires a model no provider can serve", async () => {
    const f = await fixture([], { provider: "none" });
    const start = startsOn(f, { model: "faux/faux-1", required: true });
    await expect(start).rejects.toBeInstanceOf(RequiredModelUnavailableError);
  });
});

describe("a durable session's set_model", () => {
  it("sets a model from a provider enabledModels does not name", async () => {
    // `other/none` names no provider, so the picker keeps every provider whole.
    const f = await fixture([], { settings: { enabledModels: ["other/none"] } });
    await f.manager.startSession(f.parent.id, f.workspace);

    expect(
      await f.manager.runCommand(f.parent.id, {
        type: "set_model",
        provider: "faux",
        modelId: "faux-2",
      }),
    ).toMatchObject({ success: true, provider: "faux", id: "faux-2" });
  });

  it("refuses a model its named provider scopes out, as classic does", async () => {
    const f = await fixture([], { settings: { enabledModels: ["faux/faux-1"] } });
    await f.manager.startSession(f.parent.id, f.workspace);

    await expect(
      f.manager.runCommand(f.parent.id, {
        type: "set_model",
        provider: "faux",
        modelId: "faux-2",
      }),
    ).rejects.toThrow(
      'Model "faux/faux-2" is not in the model catalog. Close matches: faux/faux-1',
    );
  });
});

describe("durable engine on create requests", () => {
  async function route(
    f: Fixture,
    method: "GET" | "POST",
    path: string,
    body?: Record<string, unknown>,
  ) {
    const routeContext = {
      storage: f.storage,
      sessions: f.manager,
      sessionRuntimes: f.manager,
      ensureSessionContextWindow: (session: Session) => session,
    } as unknown as RouteContext;
    const res = makeResponse();
    const url = new URL(`http://localhost${path}`);
    const routes =
      path === "/server/info"
        ? createIdentityRoutes(
            {
              ...routeContext,
              skillRegistry: { list: () => [] },
              getModelCatalog: () => [],
              voiceBackendHealth: makeUnconfiguredVoiceBackendHealth(),
              serverStartedAt: Date.now(),
              serverVersion: "test",
              piVersion: "test",
            } as unknown as RouteContext,
            createRouteHelpers(),
          )
        : path.startsWith("/agents/")
          ? createAgentRoutes(routeContext, createRouteHelpers())
          : createSessionRoutes(routeContext, createRouteHelpers());
    // List handlers read their query from req.url.
    const req = Object.assign(makeRequest(body), { url: path });
    await routes({ method, path: url.pathname, url, req: req as never, res: res as never });
    return { status: res.statusCode, body: JSON.parse(res.body) as Record<string, unknown> };
  }

  it("starts durable only on request, binds on the first prompt, and its child stays durable", async () => {
    const f = await fixture(
      model(({ last, text }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK scout", name: "Scout", wait: true });
        return fauxAssistantMessage("CHILD_ANSWER");
      }),
    );
    const created = await route(f, "POST", `/workspaces/${f.workspace.id}/sessions`, {
      prompt: "Delegate the scouting",
      engine: "durable",
    });
    expect(created.status).toBe(201);
    const sessionId = (created.body.session as Session).id;
    const conversation = conversationOf(f.storage, sessionId);
    expect(conversation).toBeDefined();
    const harness = await f.openStore(sessionId);
    await until(
      async () =>
        (await toolResults(harness, conversation)).length === 1 &&
        (await harness.snapshot(LiveDoc, conversation, context))?.run === undefined,
      "the durable parent finishing its spawn",
    );
    expect(await userTexts(harness, conversation)).toEqual(["Delegate the scouting"]);

    const child = f.storage
      .listSessions()
      .find((session) => session.launch?.parentSessionId === sessionId)!;
    expect(conversationOf(f.storage, child)).toBeDefined();

    // Every summary the app reads names the engine, workspace list rows included.
    const list = await route(f, "GET", `/workspaces/${f.workspace.id}/sessions?status=active`);
    const rows = list.body.active as Array<{ id: string; engine?: string }>;
    expect(rows.find((row) => row.id === sessionId)?.engine).toBe("durable");

    // Stopped rows come from the SQLite projection, not the live runtime. The child stopped
    // once it answered.
    await until(() => f.storage.getSession(child.id)?.status === "stopped", "the child stopping");
    await f.manager.stopSession(sessionId);
    const stopped = await route(
      f,
      "GET",
      `/workspaces/${f.workspace.id}/sessions?status=stopped&sinceMs=0&untilMs=${Date.now() + 60_000}`,
    );
    const stoppedRows = stopped.body.stopped as Array<{ id: string; engine?: string }>;
    expect(stoppedRows.find((row) => row.id === sessionId)?.engine).toBe("durable");
    expect(stoppedRows.find((row) => row.id === child.id)?.engine).toBe("durable");
  });

  it("launches a saved Agent durable through the one resolver, and records it in meta.json", async () => {
    const f = await fixture(model(() => fauxAssistantMessage("AGENT_ANSWER")));
    const agents = f.storage.getAgentDefinitionStore();
    const agent = agents.createAgent({
      name: "Scout",
      instructions: { mode: "append", text: "SCOUT_RULES" },
      sessionDefaults: { model: "faux/faux-2" },
      // A read-only Agent: the compiled policy (no write/edit) is what reaches the session.
      capabilities: { tools: ["read", "bash"], subagent: true, plugins: [], mcp: {} },
    });
    const created = await route(f, "POST", `/agents/${agent.id}/sessions`, {
      prompt: { text: "Scout around" },
      target: { workspaceId: f.workspace.id },
      engine: "durable",
    });
    expect(created.status).toBe(201);
    const sessionId = (created.body.session as Session).id;
    const conversation = conversationOf(f.storage, sessionId);
    const harness = await f.openStore(sessionId);
    await until(
      async () => (await userTexts(harness, conversation)).includes("Scout around"),
      "the agent's first prompt",
    );
    const stored = await harness.snapshot(AgentDoc, conversation, context);
    expect(stored?.model).toEqual({ provider: "faux", modelId: "faux-2" });
    expect(stored?.tools).toContain("subagent__spawn");
    expect(stored?.tools).toContain("bash");
    expect(stored?.tools).not.toContain("write");
    expect(stored?.tools).not.toContain("edit");
    // Pi's own base prompt in `preamble`, then the Agent's append in `addendum`.
    expect(await harness.snapshot(BasePromptDoc, conversation, context)).toMatchObject({
      preamble: expect.stringMatching(/^You are a coding assistant running inside pi/),
      addendum: "SCOUT_RULES",
    });
    expect(await harness.snapshot(OppiAgentDoc, conversation, context)).toMatchObject({
      agent: { id: agent.id, version: 1, name: "Scout" },
      spawn: true,
      grant: false,
      tools: { excluded: expect.arrayContaining(["write", "edit"]) },
    });
    const meta = JSON.parse(
      readFileSync(join(durableStoreDir(f.dir, sessionId), "meta.json"), "utf8"),
    ) as { agent?: unknown };
    expect(meta.agent).toEqual({ id: agent.id, version: 1 });

    // A selection the durable engine cannot fully honor still starts: MCP and tool search
    // come with `builtin:mcp`, codemode with `builtin:codemode`, a Pi package whose durable
    // version Oppi bundles is that built-in, and classic-only Extensions are named as skipped.
    // The twin is a link to a checkout of the built-in `ask` plugin: a package of its name.
    const agentDir = process.env.PI_CODING_AGENT_DIR!;
    const twin = join(agentDir, "extensions", "my-ask");
    mkdirSync(twin, { recursive: true });
    writeFileSync(
      join(twin, "package.json"),
      JSON.stringify({ name: "ask", pi: { extensions: ["./index.ts"] } }),
    );
    writeFileSync(join(twin, "index.ts"), "export default function () {}\n");
    writeFileSync(join(twin, "server.ts"), "export default {};\n");
    const classicOnly = join(agentDir, "extensions", "commit-trailer.ts");
    writeFileSync(classicOnly, "export default function () {}\n");
    expect((await f.manager.reloadDurableExtensions())?.skipped).toEqual([
      expect.objectContaining({ entry: realpathSync(twin), plugin: "ask" }),
    ]);
    // An Agent names servers, not Pi built-ins: MCP comes with the servers it admits, and a name
    // that cannot load is a statement about plugins, never a silent skip.
    writeFileSync(
      join(agentDir, "mcp.json"),
      JSON.stringify({
        mcpServers: { notes: { command: process.execPath, args: ["-e", "process.exit(0)"] } },
      }),
    );
    const plugged = agents.createAgent({
      name: "Plugged",
      capabilities: { plugins: [], mcp: { notes: "all" } },
    });
    const started = await route(f, "POST", `/agents/${plugged.id}/sessions`, {
      prompt: { text: "Plugged in" },
      target: { workspaceId: f.workspace.id },
      engine: "durable",
    });
    expect(started.status).toBe(201);
    const pluggedId = (started.body.session as Session).id;
    const pluggedConversation = conversationOf(f.storage, pluggedId);
    const pluggedHarness = await f.openStore(pluggedId);
    await until(
      async () => (await userTexts(pluggedHarness, pluggedConversation)).includes("Plugged in"),
      "the plugged agent's first prompt",
    );
    expect(
      (await pluggedHarness.snapshot(OppiAgentDoc, pluggedConversation, context))?.extensions,
    ).toEqual({ packages: [], mcp: true, codemode: true });
    // Nothing is skipped, so the row carries no launch warning to keep across attaches.
    expect(f.storage.getSession(pluggedId)?.warnings ?? []).toEqual([]);
    await f.manager.stopSession(pluggedId);
    await f.manager.startSession(pluggedId, f.workspace);
    expect(f.storage.getSession(pluggedId)?.warnings ?? []).toEqual([]);
  });

  it("checks a saved Agent's workspaces for the other workspace its session spawns a child in", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        // No `agent`: the child would be a copy of its parent, the Agent included. The Agent's
        // Subagents switch brings codemode, so the subagent tools are its scripts'.
        if (text.includes("Reach"))
          return toolCall("codemode", {
            code:
              'return await tools.subagent__spawn({ name: "Away", task: "AWAY_TASK", ' +
              'workspace: "Other", wait: true });',
          });
        return fauxAssistantMessage("AWAY_ANSWER");
      }),
      { git: true },
    );
    const repo = otherRepo();
    const other = f.storage.createWorkspace({ name: "Other", hostMount: repo });
    const agents = f.storage.getAgentDefinitionStore();
    const agent = agents.createAgent({
      name: "Homebody",
      instructions: { mode: "append", text: "HOMEBODY_RULES" },
      capabilities: { tools: ["read", "bash"], subagent: true, plugins: [], mcp: {} },
      launchConstraints: { allowedWorkspaceIds: [f.workspace.id] },
    });
    const created = await route(f, "POST", `/agents/${agent.id}/sessions`, {
      prompt: { text: "Reach out" },
      target: { workspaceId: f.workspace.id },
      engine: "durable",
    });
    expect(created.status).toBe(201);
    const sessionId = (created.body.session as Session).id;
    const conversation = conversationOf(f.storage, sessionId);
    const harness = await f.openStore(sessionId);
    const spawned = async (count: number) => {
      await until(
        async () =>
          (await toolResults(harness, conversation)).length === count &&
          (await harness.snapshot(LiveDoc, conversation, context))?.run === undefined,
        `spawn ${count}`,
      );
      return (await toolResults(harness, conversation))[count - 1]!;
    };

    // The Agent may not run in the other workspace, so neither may a child that would run as it.
    const refused = await spawned(1);
    expect(refused).toMatchObject({ toolName: "codemode", isError: true });
    expect(refused.text).toContain("Agent Homebody cannot run in this host workspace (Other)");
    expect(f.storage.listSessions().some((session) => session.name === "Away")).toBe(false);

    // Once the Agent permits that workspace, the child runs there as the Agent.
    agents.updateAgent(agent.id, {
      launchConstraints: { allowedWorkspaceIds: [f.workspace.id, other.id] },
    });
    await f.manager.sendPrompt(sessionId, "Reach out again");
    const reached = await spawned(2);
    expect(reached).toMatchObject({ toolName: "codemode", isError: false });
    expect(reached.text).toContain("AWAY_ANSWER");
    const child = f.storage.listSessions().find((session) => session.name === "Away")!;
    expect(child).toMatchObject({ workspaceId: other.id, launch: { agentId: agent.id } });
    const childAgent = await harness.snapshot(AgentDoc, conversationOf(f.storage, child), context);
    expect(realpathSync(childAgent!.cwd!)).toBe(realpathSync(repo));
    expect(
      (await harness.snapshot(BasePromptDoc, conversationOf(f.storage, child), context))?.addendum,
    ).toMatch(/HOMEBODY_RULES$/);
  });

  it("starts a plain durable session with only the tools its --tools or --no-tools names", async () => {
    const f = await fixture(model(() => fauxAssistantMessage("PLAIN_ANSWER")));
    for (const [policy, expected] of [
      [{ tools: ["read"] }, ["read"]],
      [{ noTools: "all" }, []],
    ] as const) {
      const created = await route(f, "POST", `/workspaces/${f.workspace.id}/sessions`, {
        prompt: "Look around",
        engine: "durable",
        ...policy,
      });
      expect(created.status).toBe(201);
      const sessionId = (created.body.session as Session).id;
      const conversation = conversationOf(f.storage, sessionId);
      const harness = await f.openStore(sessionId);
      await until(
        async () => (await userTexts(harness, conversation)).includes("Look around"),
        "the plain session's first prompt",
      );
      expect((await harness.snapshot(AgentDoc, conversation, context))?.tools).toEqual(expected);
    }
  });

  it("keeps a tool an Agent turned off out of its durable session when it attaches again", async () => {
    const f = await fixture(model(() => fauxAssistantMessage("QUIET_ANSWER")));
    const agent = f.storage.getAgentDefinitionStore().createAgent({
      name: "Quiet",
      capabilities: { ask: false },
    });
    const created = await route(f, "POST", `/agents/${agent.id}/sessions`, {
      prompt: { text: "Work quietly" },
      target: { workspaceId: f.workspace.id },
      engine: "durable",
    });
    expect(created.status).toBe(201);
    const sessionId = (created.body.session as Session).id;
    const conversation = conversationOf(f.storage, sessionId);
    const tools = async () =>
      (await (await f.openStore(sessionId)).snapshot(AgentDoc, conversation, context))?.tools;
    await until(
      async () =>
        (await userTexts(await f.openStore(sessionId), conversation)).includes("Work quietly"),
      "the agent's first prompt",
    );
    expect(await tools()).toContain("read");
    expect(await tools()).not.toContain("ask");

    await f.manager.stopSession(sessionId);
    await f.manager.startSession(sessionId, f.workspace);
    expect(await tools()).toContain("read");
    expect(await tools()).not.toContain("ask");
  });

  it.each([true, false])(
    "runs a durable-only Agent's schedule durable, never classic (durable on: %s)",
    async (durableOn) => {
      const f = await fixture(
        model(() => fauxAssistantMessage("SCHEDULED_ANSWER")),
        {
          serverDurable: durableOn,
        },
      );
      const agent = f.storage.getAgentDefinitionStore().createAgent({
        name: "Gemini",
        launchConstraints: { requiredEngine: "durable" },
      });
      const launch = createAgentScheduleDispatchHooks(
        { storage: f.storage, sessions: f.manager, ensureSessionContextWindow: (s) => s },
        "test-runner",
      ).launchNewSession({
        run: { id: "run-1", idempotencyKey: "schedule-run-1", slotKey: "slot-1" },
        schedule: { id: "schedule-1" },
        action: {
          type: "new_session",
          workspaceId: f.workspace.id,
          prompt: "Nightly check",
          agentId: agent.id,
        },
      } as unknown as NewSessionDispatchInput);
      if (!durableOn) {
        await expect(launch).rejects.toThrow(
          "Agent Gemini runs only on the durable engine, and durable sessions are off on this server",
        );
        const agentSessions = f.storage
          .listSessions()
          .filter((s) => s.launch?.agentId === agent.id);
        expect(agentSessions).not.toHaveLength(0);
        expect(agentSessions.every((s) => s.serverDurable !== undefined)).toBe(true);
        return;
      }
      const result = (await launch) as { sessionId: string };
      expect(conversationOf(f.storage, result.sessionId)).toBeDefined();
    },
  );

  it("runs a durable new-session schedule as its saved Agent", async () => {
    const f = await fixture(model(() => fauxAssistantMessage("SCHEDULED_ANSWER")));
    const agent = f.storage.getAgentDefinitionStore().createAgent({
      name: "Nightly",
      instructions: { mode: "replace", text: "NIGHTLY_PROMPT" },
    });
    const hooks = createAgentScheduleDispatchHooks(
      {
        storage: f.storage,
        sessions: f.manager,
        ensureSessionContextWindow: (session) => session,
      },
      "test-runner",
    );
    const result = (await hooks.launchNewSession({
      run: { id: "run-1", idempotencyKey: "schedule-run-1", slotKey: "slot-1" },
      schedule: { id: "schedule-1" },
      action: {
        type: "new_session",
        workspaceId: f.workspace.id,
        prompt: "Nightly check",
        agentId: agent.id,
        engine: "durable",
      },
    } as unknown as NewSessionDispatchInput)) as { sessionId: string };
    const conversation = conversationOf(f.storage, result.sessionId);
    expect(conversation).toBeDefined();
    const harness = await f.openStore(result.sessionId);
    const stored = await harness.snapshot(AgentDoc, conversation, context);
    expect(await harness.snapshot(BasePromptDoc, conversation, context)).toEqual({
      preamble: "NIGHTLY_PROMPT",
    });
    expect(stored?.instructions).toMatch(/^Working directory: [^\n]+$/);
    expect(await harness.snapshot(OppiAgentDoc, conversation, context)).toMatchObject({
      agent: { id: agent.id, version: 1, name: "Nightly" },
      replacePrompt: true,
    });
    expect(f.storage.getSession(result.sessionId)?.launch).toMatchObject({
      source: "schedule",
      agentId: agent.id,
    });
  });

  describe("existing-session schedule delivery", () => {
    const dispatch = (f: Fixture, sessionId: string, prompt: string, streamingBehavior?: "steer") =>
      createAgentScheduleDispatchHooks(
        {
          storage: f.storage,
          sessions: f.manager,
          ensureSessionContextWindow: (session) => session,
        },
        "test-runner",
      ).sendExistingSessionInput({
        run: { id: `run-${prompt}`, idempotencyKey: `schedule-run-${prompt}`, slotKey: prompt },
        schedule: { id: "schedule-1" },
        action: {
          type: "existing_session",
          workspaceId: f.workspace.id,
          sessionId,
          prompt,
          ...(streamingBehavior ? { streamingBehavior } : {}),
        },
      } as unknown as ExistingSessionDispatchInput);
    const inbox = async (f: Fixture, sessionId: string) =>
      (
        await (
          await f.openStore(sessionId)
        ).snapshot(InboxDoc, conversationOf(f.storage, sessionId), context)
      )?.items.map((item) => [item.mode, item.mode === "write" ? undefined : item.content]);

    it("Auto queues a follow-up behind a busy durable session instead of failing", async () => {
      const turnGate = gate();
      const f = await fixture(
        model(async ({ text, signal }) => {
          if (text.includes("LONG_TURN")) await turnGate.wait(signal);
          return fauxAssistantMessage(`ANSWER ${text}`);
        }),
      );
      await f.manager.startSession(f.parent.id, f.workspace);
      await f.manager.sendPrompt(f.parent.id, "LONG_TURN");
      const harness = await f.harness();
      const conversation = conversationOf(f.storage, f.parent);
      await until(
        async () => (await harness.snapshot(LiveDoc, conversation, context))?.run !== undefined,
        "the long turn running",
      );

      await expect(dispatch(f, f.parent.id, "SCHEDULED")).resolves.toEqual({
        sessionId: f.parent.id,
        promptDispatch: "delivered",
      });
      expect(await inbox(f, f.parent.id)).toEqual([["followUp", "SCHEDULED"]]);

      turnGate.open();
      await until(
        async () => (await userTexts(harness, conversation)).includes("SCHEDULED"),
        "the follow-up running after the turn",
      );
    });

    it("Auto sends a plain prompt to an idle durable session", async () => {
      const f = await fixture(model(({ text }) => fauxAssistantMessage(`ANSWER ${text}`)));
      await f.manager.startSession(f.parent.id, f.workspace);
      await dispatch(f, f.parent.id, "SCHEDULED");
      const harness = await f.harness();
      await until(
        async () =>
          (await userTexts(harness, conversationOf(f.storage, f.parent))).includes("SCHEDULED"),
        "the prompt running",
      );
      expect(await inbox(f, f.parent.id)).toEqual([]);
    });

    it("Auto resolves a race between two sends: one prompt, one follow-up, no failure", async () => {
      const turnGate = gate();
      const f = await fixture(
        model(async ({ text, signal }) => {
          if (text.includes("FIRST")) await turnGate.wait(signal);
          return fauxAssistantMessage(`ANSWER ${text}`);
        }),
      );
      await f.manager.startSession(f.parent.id, f.workspace);
      // Both see an idle session when they are issued; only one can start the turn.
      const results = await Promise.allSettled([
        dispatch(f, f.parent.id, "FIRST"),
        dispatch(f, f.parent.id, "SECOND"),
      ]);
      expect(results.map((result) => result.status)).toEqual(["fulfilled", "fulfilled"]);
      expect(await inbox(f, f.parent.id)).toEqual([["followUp", "SECOND"]]);
      turnGate.open();
    });

    it("an explicit Steer still steers a busy session", async () => {
      const turnGate = gate();
      const f = await fixture(
        model(async ({ text, signal }) => {
          if (text.includes("LONG_TURN")) {
            await turnGate.wait(signal);
            return toolCall("read", { path: "FILE" });
          }
          return fauxAssistantMessage(`ANSWER ${text}`);
        }),
      );
      await f.manager.startSession(f.parent.id, f.workspace);
      await f.manager.sendPrompt(f.parent.id, "LONG_TURN");
      const harness = await f.harness();
      await until(
        async () =>
          (await harness.snapshot(LiveDoc, conversationOf(f.storage, f.parent), context))?.run !==
          undefined,
        "the long turn running",
      );
      await dispatch(f, f.parent.id, "REDIRECT", "steer");
      expect(await inbox(f, f.parent.id)).toEqual([["steer", "REDIRECT"]]);
    });
  });

  /** Creates a session with `engine` (or none) and returns whether it was enrolled durable. */
  async function createdDurable(f: Fixture, body: Record<string, unknown>): Promise<boolean> {
    const created = await route(f, "POST", `/workspaces/${f.workspace.id}/sessions`, body);
    expect(created.status).toBe(201);
    const session = f.storage.getSession((created.body.session as Session).id)!;
    return session.serverDurable !== undefined;
  }

  it("starts a create that names no engine durable, and one that names classic classic", async () => {
    const f = await fixture([]);
    expect(await createdDurable(f, { name: "Engine omitted" })).toBe(true);
    expect(await createdDurable(f, { name: "Engine classic", engine: "classic" })).toBe(false);

    const list = await route(f, "GET", `/workspaces/${f.workspace.id}/sessions?status=active`);
    const rows = list.body.active as Array<{ name?: string; engine?: string }>;
    const engineOf = (name: string) => rows.find((row) => row.name === name)?.engine;
    expect(engineOf("Engine omitted")).toBe("durable");
    expect(engineOf("Engine classic")).toBeUndefined();

    // What Build 59 and older read to offer the engine choice is gone: they omit `engine` for a
    // Classic launch, which this server would start durable.
    const capabilities = (await route(f, "GET", "/server/info")).body.capabilities;
    expect(capabilities.sessionEngines).toEqual({ version: 1, default: "durable" });
    expect(capabilities).not.toHaveProperty("durableSessions");
  });

  describe("under the durable-only profile", () => {
    // Durable Sessions off in the config: the profile turns it on regardless.
    const durableOnly = () => fixture([], { serverDurable: false, profile: "durable-only" });

    it("starts every create durable and says Durable is its only engine", async () => {
      const f = await durableOnly();
      expect(await createdDurable(f, { name: "Engine omitted" })).toBe(true);
      expect(await createdDurable(f, { name: "Engine durable", engine: "durable" })).toBe(true);

      const info = await route(f, "GET", "/server/info");
      expect(info.body.capabilities.sessionEngines).toEqual({
        version: 1,
        default: "durable",
        engines: ["durable"],
      });
      expect(info.body.capabilities).not.toHaveProperty("profile");
    });

    it("applies a profile written while the server runs only at the next restart", async () => {
      const f = await fixture([]);
      f.storage.mutateConfig(() => ({ profile: "durable-only" }));

      const info = await route(f, "GET", "/server/info");
      expect(info.body.capabilities.sessionEngines).toEqual({ version: 1, default: "durable" });
      expect(await createdDurable(f, { name: "Still classic", engine: "classic" })).toBe(false);
    });

    it.each([
      { what: "a classic create", body: { engine: "classic" }, says: "classic engine is off" },
      { what: "an Incognito create", body: { ephemeral: true }, says: "Incognito sessions" },
      {
        what: "an Incognito create that names durable",
        body: { ephemeral: true, engine: "durable" },
        says: "Incognito sessions",
      },
      {
        what: "a terminal Pi session import that names classic",
        body: { piSessionFile: "/tmp/never-read.jsonl", engine: "classic" },
        says: "classic engine is off",
      },
    ])("refuses $what before saving a session", async ({ body, says }) => {
      const f = await durableOnly();
      const before = f.storage.listSessions().length;
      const created = await route(f, "POST", `/workspaces/${f.workspace.id}/sessions`, {
        prompt: "Should not start",
        ...body,
      });
      expect(created.status).toBe(409);
      expect(created.body.error).toContain(says);
      expect(created.body.error).toContain("durable-only");
      expect(f.storage.listSessions()).toHaveLength(before);
    });

    it("refuses to resume a classic session it already holds", async () => {
      const f = await durableOnly();
      const classic = f.storage.createSession("Classic from before", "faux/faux-1");
      classic.workspaceId = f.workspace.id;
      classic.status = "stopped";
      f.storage.saveSession(classic);

      const resumed = await route(
        f,
        "POST",
        `/workspaces/${f.workspace.id}/sessions/${classic.id}/resume`,
      );
      expect(resumed.status).toBe(409);
      expect(resumed.body.error).toContain("classic engine is off");
      expect(f.storage.getSession(classic.id)?.status).toBe("stopped");
      expect(f.manager.getActiveSession(classic.id)).toBeUndefined();

      const before = f.storage.listSessions().length;
      const forked = await route(
        f,
        "POST",
        `/workspaces/${f.workspace.id}/sessions/${classic.id}/fork`,
        { entryId: "any-entry" },
      );
      expect(forked.status).toBe(409);
      expect(forked.body.error).toContain("classic engine is off");
      expect(f.storage.listSessions()).toHaveLength(before);
    });
  });

  it("keeps what the durable engine cannot carry classic when no engine is named", async () => {
    const f = await fixture([]);
    expect(await createdDurable(f, { ephemeral: true })).toBe(false);
  });

  it.each([false, "unset"] as const)(
    "starts every create classic while Durable Sessions is off (serverDurable %s), and rejects one that names durable",
    async (serverDurable) => {
      const f = await fixture([], { serverDurable });
      expect(await createdDurable(f, { name: "Engine omitted" })).toBe(false);
      const before = f.storage.listSessions().length;
      const created = await route(f, "POST", `/workspaces/${f.workspace.id}/sessions`, {
        prompt: "Should not start",
        engine: "durable",
      });
      expect(created.status).toBe(409);
      expect(created.body.error).toContain("experimental.serverDurable");
      expect(f.storage.listSessions()).toHaveLength(before);
      const invalid = await route(f, "POST", `/workspaces/${f.workspace.id}/sessions`, {
        engine: "fast",
      });
      expect(invalid.status).toBe(400);
      const info = await route(f, "GET", "/server/info");
      expect(info.body.capabilities.sessionEngines).toEqual({ version: 1, default: "classic" });
    },
  );

  it("refuses durable requests the durable engine cannot run, before saving a session", async () => {
    const f = await fixture([]);
    const before = f.storage.listSessions().length;

    const incognito = await route(f, "POST", `/workspaces/${f.workspace.id}/sessions`, {
      prompt: "Should not start",
      engine: "durable",
      ephemeral: true,
    });
    expect(incognito.status).toBe(400);
    expect(incognito.body.error).toContain("Incognito sessions");
    expect(f.storage.listSessions()).toHaveLength(before);
  });

  it("refuses an idempotent replay that names the other engine, and answers one that names none", async () => {
    const f = await fixture([]);
    const create = (launchIdempotencyKey: string, engine?: string) =>
      route(f, "POST", `/workspaces/${f.workspace.id}/sessions`, {
        launchIdempotencyKey,
        ...(engine ? { engine } : {}),
      });

    expect((await create("durable-key", "durable")).status).toBe(201);
    expect((await create("durable-key", "durable")).status).toBe(200);
    const classicReplay = await create("durable-key", "classic");
    expect(classicReplay.status).toBe(409);
    expect(classicReplay.body.error).toContain("different engine");

    const classic = await create("classic-key", "classic");
    expect(classic.status).toBe(201);
    const durableReplay = await create("classic-key", "durable");
    expect(durableReplay.status).toBe(409);
    expect(durableReplay.body.error).toContain("different engine");

    // A replay that names no engine asks for the server's default, which is durable here. It
    // gets the session its key made: the default may have changed since the first request.
    const defaulted = await create("classic-key");
    expect(defaulted.status).toBe(200);
    expect((defaulted.body.session as Session).id).toBe((classic.body.session as Session).id);
  });
});
