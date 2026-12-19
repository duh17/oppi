import { existsSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { afterEach, beforeAll, describe, expect, it, vi } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { ModelRuntime, SettingsManager } from "@earendil-works/pi-coding-agent";
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxToolCall,
  type FauxResponseStep,
} from "@earendil-works/pi-ai/providers/faux";
import type { NotifyInput } from "../plugins/notify/contract.js";
import {
  BASE_PROMPT_FIELDS,
  BasePromptDoc,
  type BasePrompt,
} from "../plugins/project-context/contract.js";
import { AgentDoc, type ConversationId, type Harness } from "@earendil-works/pi-durable";
import { SessionHost } from "../src/durable-harness.js";
import { OppiAgentDoc } from "../src/durable-agent-doc.js";
import type { GondolinVm } from "../src/gondolin-ops.js";
import { LiveVoiceSpeech, type RunOutcome } from "../src/live-voice-speech.js";
import { SdkBackend } from "../src/sdk-backend.js";
import { SessionManager } from "../src/sessions.js";
import { applySetting } from "../src/settings/config-settings.js";
import { Storage } from "../src/storage.js";
import type { ServerConfig, ServerMessage, Session } from "../src/types.js";
import { buildMobileOutputGuide, buildOppiSystemPromptAppend } from "../src/oppi-docs.js";
import { OPPI_CLI_SYSTEM_PROMPT_HINT } from "../src/oppi-cli-prompt.js";
import { getCurrentSystemPrompt } from "@earendil-works/pi-ai/utils/transcript";
import { bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS } from "./harness/durable-boot.js";
import { makeTempDir } from "./harness/temp-dir.js";
import { toolArguments, toolNamed } from "./helpers/tool-arguments.js";
import { DurableNotify } from "../plugins/notify/server.js";
import { DurableLiveVoice } from "../plugins/live-voice/server.js";

// What each kind of durable session selects, pinned by name: the built-in extensions, the tools
// offered, and the prompt sections, in order, when the conversation is created and after it
// attaches again (a bound conversation's `{ add }` edit). Loading built-ins from packages must
// not change any of it.

/**
 * Every workspace session selects the file tools and codemode; the Pi Tools setting (Pi's
 * defaults here: read, bash, edit, write) decides which of their tools it offers, so neither
 * ls, find, grep, nor codemode is offered. Note the reattached sessions: their `{ add }` edit
 * applies to the Harness default selection.
 */
/**
 * The `project-context` sections: Pi's base prompt, AGENTS files, the addendum, Skills, then
 * Oppi's appends.
 */
const PROMPT_SECTIONS = [
  "preamble",
  "tools",
  "rules",
  "docs",
  "project_context",
  "addendum",
  "skills",
  "oppi_append",
];

/**
 * A bare session is plain Pi: Pi's tools, the core built-ins (file tools, project context), the
 * working words, and codemode. Every feature built-in ships off. `server-telemetry` and
 * `server-usage` are the switches of the Server Metrics and Usage sources
 * (`plugins/metrics-screen`, `plugins/usage-screen`): a source must have an extension to be
 * turned off by, an enabled built-in joins every session of a runtime it lists, and these offer
 * a session no tool and no prompt text. So does `live-streams`, the Live chat view's switch.
 */
const PLAIN_PI = [
  "coding-tools",
  "fit-images",
  "project-context",
  "oppi.file-tools",
  "working-words",
  "live-streams",
  "server-telemetry",
  "server-usage",
  "codemode",
];
const PLAIN_PI_TOOLS = ["read", "write", "edit", "bash"];
/** `internal-urls` is selected but renders nothing for a bare session (`describe`). */
/** The conversation's `instructions`, its working directory, close the prompt. */
const PLAIN_PI_SECTIONS = [...PROMPT_SECTIONS, "internal-urls", "codemode", "instructions"];

const PINNED = {
  host: {
    created: {
      stored: PLAIN_PI,
      extensions: PLAIN_PI,
      tools: PLAIN_PI_TOOLS,
      sections: PLAIN_PI_SECTIONS,
    },
    reattached: {
      stored: {
        add: PLAIN_PI.filter((name) => name !== "coding-tools"),
        remove: ["oppi.notify"],
      },
      extensions: PLAIN_PI,
      tools: PLAIN_PI_TOOLS,
      sections: PLAIN_PI_SECTIONS,
    },
  },
  sandbox: {
    created: {
      stored: PLAIN_PI,
      extensions: PLAIN_PI,
      tools: PLAIN_PI_TOOLS,
      sections: PLAIN_PI_SECTIONS,
    },
    reattached: {
      stored: {
        add: PLAIN_PI.filter((name) => name !== "coding-tools"),
        remove: ["oppi.notify"],
      },
      extensions: PLAIN_PI,
      tools: PLAIN_PI_TOOLS,
      sections: PLAIN_PI_SECTIONS,
    },
  },
  child: {
    created: {
      stored: PLAIN_PI,
      extensions: PLAIN_PI,
      tools: PLAIN_PI_TOOLS,
      sections: PLAIN_PI_SECTIONS,
    },
    reattached: {
      stored: {
        add: PLAIN_PI.filter((name) => name !== "coding-tools"),
        remove: ["oppi.sessions", "oppi.notify"],
      },
      extensions: PLAIN_PI,
      tools: PLAIN_PI_TOOLS,
      sections: PLAIN_PI_SECTIONS,
    },
  },
};

const managers: SessionManager[] = [];
const previousAgentDir = process.env.PI_CODING_AGENT_DIR;
// The first durable runtime in a worker imports every built-in plugin; boot that once here, on
// its own budget, instead of inside whichever test runs first.
beforeAll(bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS);
afterEach(async () => {
  await Promise.all(managers.splice(0).map((manager) => manager.close()));
  vi.restoreAllMocks();
  if (previousAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
  else process.env.PI_CODING_AGENT_DIR = previousAgentDir;
});

/** `defaultTools` is the Pi Tools setting; Pi's default when unset. */
async function fixture(
  responses: FauxResponseStep[] = [],
  defaultTools?: string[],
  config?: Partial<ServerConfig>,
) {
  const dir = makeTempDir("oppi-durable-selection-");
  // No user packages: only Oppi's own extensions.
  process.env.PI_CODING_AGENT_DIR = join(dir, "agent");
  const models = await ModelRuntime.create({
    authPath: join(dir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dir, "models-cache.json"),
    refreshOnCreate: false,
  });
  const faux = fauxProvider();
  faux.setResponses(responses);
  models.registerNativeProvider(faux.provider);
  await models.setRuntimeApiKey("faux", "test-only-faux-credential");
  await models.refresh({ allowNetwork: false });
  vi.spyOn(ModelRuntime, "create").mockResolvedValue(models);
  vi.spyOn(SettingsManager, "create").mockImplementation(() =>
    SettingsManager.inMemory({
      defaultProvider: "faux",
      defaultModel: "faux-1",
      defaultThinkingLevel: "off",
      compaction: { enabled: false },
      ...(defaultTools ? { defaultTools } : {}),
    }),
  );
  const opening = vi.spyOn(SessionHost.prototype, "open");
  const storage = new Storage(dir);
  storage.mutateConfig(() => ({ experimental: { serverDurable: true }, ...config }));
  const manager = new SessionManager(storage);
  managers.push(manager);
  await manager.resumeDurableSessions();
  return { dir, storage, manager, opening };
}

type Fixture = Awaited<ReturnType<typeof fixture>>;

/** A VM that only answers the calls attaching a sandbox session makes. */
const vm: GondolinVm = {
  fs: {
    mkdir: async () => {},
    access: async () => {},
    readFile: async () => {
      throw new Error("ENOENT");
    },
    writeFile: async () => {},
  },
  exec: (argv) =>
    Object.assign(
      Promise.resolve({
        ok: true,
        exitCode: 0,
        stdout: argv.includes("oppi-realpath") ? `${argv.at(-1)}\0` : "",
        stdoutBuffer: argv.includes("oppi-realpath")
          ? Buffer.from(`${argv.at(-1)}\0`)
          : Buffer.alloc(0),
      }),
      { async *output() {}, write() {}, end() {} },
    ),
};

async function selection(f: Fixture, sessionId: string) {
  const harness: Harness = (await f.opening.mock.results.at(-1)!.value).harness;
  const id = f.storage.getSession(sessionId)!.serverDurable!.conversationId as ConversationId;
  const agent = await (await harness.conversation(id, context))!.agent(context);
  const stored = await harness.snapshot(AgentDoc, id, context);
  return {
    stored: stored?.extensions,
    extensions: agent.extensions.map((extension) => extension.name),
    tools: agent.tools.map((tool) => tool.name),
    sections: agent.sections.map((section) => section.key),
  };
}

/** The selection when the session's conversation is created, then after it attaches again. */
async function createdAndReattached(
  f: Fixture,
  session: Session,
  workspace?: Parameters<SessionManager["startSession"]>[1],
) {
  await f.manager.startSession(session.id, workspace);
  const created = await selection(f, session.id);
  await f.manager.stopSession(session.id);
  await f.manager.startSession(session.id, workspace);
  const reattached = await selection(f, session.id);
  await f.manager.stopSession(session.id);
  return { created, reattached };
}

function workspaceSession(f: Fixture, runtime: "host" | "sandbox", launch?: Session["launch"]) {
  const workspace = f.storage.createWorkspace({ name: runtime, hostMount: f.dir });
  if (runtime === "sandbox") {
    workspace.runtime = "sandbox";
    f.storage.updateWorkspace(workspace.id, { runtime: "sandbox" });
  }
  const session = f.storage.createSession(runtime, "faux/faux-1");
  session.serverDurable = { storeId: session.id };
  session.workspaceId = workspace.id;
  if (launch) session.launch = launch;
  f.storage.saveSession(session);
  return { workspace, session };
}

describe("durable built-in selection", () => {
  it("pins extensions, tools, and sections per runtime", async () => {
    const f = await fixture();
    vi.spyOn(SdkBackend, "ensureSandboxWorkspaceVm").mockResolvedValue(vm);
    const host = workspaceSession(f, "host");
    const sandbox = workspaceSession(f, "sandbox");
    // A delegated child without the nested-delegation grant: no `subagent`.
    const child = workspaceSession(f, "host", {
      source: "agent",
      parentSessionId: host.session.id,
      target: { server: true },
      status: "accepted",
      requestedAt: Date.now(),
    } as unknown as Session["launch"]);
    const pinned = {
      host: await createdAndReattached(f, host.session, host.workspace),
      sandbox: await createdAndReattached(f, sandbox.session, sandbox.workspace),
      child: await createdAndReattached(f, child.session, child.workspace),
    };
    expect(pinned).toEqual(PINNED);
  }, 30_000);

  it("selects a feature built-in once the server turns it on, and Pi's bash again once it is off", async () => {
    const f = await fixture([], undefined, {
      experimental: {
        serverDurable: true,
        durableExtensions: { enabled: ["ask", "background-jobs", "oppi.sessions"] },
      },
    });
    const { session, workspace } = workspaceSession(f, "host");
    await f.manager.startSession(session.id, workspace);
    const on = await selection(f, session.id);
    expect(on.tools).toEqual([
      "read",
      "write",
      "edit",
      "bash",
      "ask",
      "background_job__start",
      "background_job__cancel",
      "subagent__spawn",
      "subagent__send",
      "subagent__wait",
      "subagent__stop",
      "subagent__list",
    ]);
    expect(on.sections).toEqual(
      expect.arrayContaining(["ask-guidelines", "background-jobs", "sessions"]),
    );
    await f.manager.stopSession(session.id);

    // Turned off again: a bound session drops it at its next attach, and `bash` is Pi's.
    await f.manager.setPluginEnabled("background-jobs", false);
    await f.manager.startSession(session.id, workspace);
    const off = await selection(f, session.id);
    expect(off.extensions).not.toContain("background-jobs");
    expect(off.tools).toEqual([
      "read",
      "write",
      "edit",
      "bash",
      "ask",
      "subagent__spawn",
      "subagent__send",
      "subagent__wait",
      "subagent__stop",
      "subagent__list",
    ]);
    await f.manager.stopSession(session.id);
  }, 30_000);

  it("gives a bound host session a host-only built-in turned on after it was created, never a sandbox one", async () => {
    const f = await fixture();
    vi.spyOn(SdkBackend, "ensureSandboxWorkspaceVm").mockResolvedValue(vm);
    const host = workspaceSession(f, "host");
    const sandbox = workspaceSession(f, "sandbox");
    const attach = async ({ session, workspace }: typeof host) => {
      await f.manager.startSession(session.id, workspace);
      const selected = await selection(f, session.id);
      await f.manager.stopSession(session.id);
      return { extensions: selected.extensions, tools: selected.tools };
    };
    await attach(host);
    await attach(sandbox);

    // `rex-panes` ships off and lists only the host runtime.
    await f.manager.setPluginEnabled("rex-panes", true);
    expect(await attach(host)).toEqual({
      extensions: expect.arrayContaining(["rex-panes"]),
      tools: [...PLAIN_PI_TOOLS, "rex_start", "rex_send", "rex_read"],
    });
    expect(await attach(sandbox)).toEqual({ extensions: PLAIN_PI, tools: PLAIN_PI_TOOLS });

    await f.manager.setPluginEnabled("rex-panes", false);
    expect(await attach(host)).toEqual({ extensions: PLAIN_PI, tools: PLAIN_PI_TOOLS });
  }, 30_000);

  it("offers only the direct tools beside codemode, and the Pi tools the Pi Tools setting enables to its scripts", async () => {
    const f = await fixture(
      [
        fauxAssistantMessage([fauxToolCall("grep", { pattern: "needle" })], {
          stopReason: "toolUse",
        }),
        fauxAssistantMessage(
          [
            fauxToolCall("codemode", {
              code: [
                'const found = await tools.grep({ pattern: "needle" });',
                'const text = await tools.read({ path: "notes.txt" });',
                'console.log("SCRIPT", typeof found, text.trim());',
              ].join("\n"),
            }),
          ],
          { stopReason: "toolUse" },
        ),
        fauxAssistantMessage([fauxToolCall("write", { path: "x.txt", content: "no" })], {
          stopReason: "toolUse",
        }),
        fauxAssistantMessage("Done."),
      ],
      ["+grep", "+codemode", "-write"],
    );
    const { session, workspace } = workspaceSession(f, "host");
    writeFileSync(join(f.dir, "notes.txt"), "a needle in the hay\n");

    await f.manager.startSession(session.id, workspace);
    const created = await selection(f, session.id);
    // `write` is off; grep is the scripts' only.
    expect(created.tools).toEqual(["read", "edit", "bash", "codemode"]);
    const harness: Harness = (await f.opening.mock.results.at(-1)!.value).harness;
    const id = f.storage.getSession(session.id)!.serverDurable!.conversationId as ConversationId;
    const agent = await (await harness.conversation(id, context))!.agent(context);
    const callable = agent.callable.map((tool) => tool.name);
    expect(callable).toEqual(expect.arrayContaining(["grep", "read"]));
    expect(callable).not.toContain("write");
    expect(callable).not.toContain("ls");

    const ended = new Promise<void>((resolve) => {
      const unsubscribe = f.manager.subscribe(session.id, (message: ServerMessage) => {
        if (message.type !== "agent_end") return;
        unsubscribe();
        resolve();
      });
    });
    await f.manager.sendPrompt(session.id, "Find the needle");
    await ended;
    // The codemode section the model read says those tools are scripts', and how to find them.
    const sent = await (await harness.conversation(id, context))!.context(context);
    expect(JSON.stringify(sent.messages)).toContain("not offered as direct calls");
    const page = await (await harness.conversation(id, context))!.entries(
      {},
      50,
      undefined,
      context,
    );
    const results = page.items
      .map((entry) => entry.model?.[0])
      .filter((message) => message?.role === "toolResult")
      .map((message) => JSON.stringify(message?.content));
    expect(results).toEqual(
      expect.arrayContaining([
        // The model is not offered grep.
        expect.stringContaining("Tool grep is not available"),
        // A script calls it, and read, as nested calls, over the host workspace.
        expect.stringContaining("SCRIPT string a needle in the hay"),
        // The setting's `-write` leaves the model without it.
        expect.stringContaining("Tool write is not available"),
      ]),
    );
    expect(existsSync(join(f.dir, "x.txt"))).toBe(false);
    await f.manager.stopSession(session.id);
  });

  it("runs a sandbox session's codemode script tools in its VM", async () => {
    const f = await fixture(
      [
        fauxAssistantMessage(
          [
            fauxToolCall("codemode", {
              code: 'const run = await tools.bash({ command: "echo from-script" }); console.log("EXIT", run.exitCode);',
            }),
          ],
          { stopReason: "toolUse" },
        ),
        fauxAssistantMessage("Done."),
      ],
      ["+codemode"],
    );
    const commands: string[] = [];
    vi.spyOn(SdkBackend, "ensureSandboxWorkspaceVm").mockResolvedValue({
      ...vm,
      exec: (argv, options) => {
        const command = [...(argv as string[])].join(" ");
        if (!command.includes("oppi-exec")) return vm.exec(argv, options);
        // A guest shell: its process identity line, then the command's output.
        commands.push(command);
        const result = { ok: true, exitCode: 0, stdout: "", stdoutBuffer: Buffer.alloc(0) };
        return Object.assign(Promise.resolve(result), {
          async *output() {
            yield { stream: "stdout" as const, data: Buffer.from("42 12345\nfrom-script\n") };
          },
          write() {},
          end() {},
        });
      },
    });
    const { session, workspace } = workspaceSession(f, "sandbox");
    await f.manager.startSession(session.id, workspace);
    expect((await selection(f, session.id)).tools).toContain("codemode");

    const ended = new Promise<void>((resolve) => {
      const unsubscribe = f.manager.subscribe(session.id, (message: ServerMessage) => {
        if (message.type !== "agent_end") return;
        unsubscribe();
        resolve();
      });
    });
    await f.manager.sendPrompt(session.id, "Run it");
    await ended;
    // The script's nested bash ran in the guest, not on the host.
    expect(commands.some((command) => command.includes("echo from-script"))).toBe(true);
    const harness: Harness = (await f.opening.mock.results.at(-1)!.value).harness;
    const id = f.storage.getSession(session.id)!.serverDurable!.conversationId as ConversationId;
    const page = await (await harness.conversation(id, context))!.entries(
      {},
      50,
      undefined,
      context,
    );
    const result = page.items
      .map((entry) => entry.model?.[0])
      .find((message) => message?.role === "toolResult");
    expect(JSON.stringify(result?.content)).toContain("EXIT 0");
    await f.manager.stopSession(session.id);
  });

  it("offers notify only while the server does, and sends a call through it", async () => {
    const f = await fixture([
      fauxAssistantMessage(
        [fauxToolCall("notify", { title: "Report ready", body: "Read the summary." })],
        { stopReason: "toolUse" },
      ),
      fauxAssistantMessage("Sent."),
    ]);
    let offered = true;
    const sent: Array<[string, NotifyInput]> = [];
    f.manager.notifyPort = {
      offersNotify: () => offered,
      notify: async (sessionId, input) => {
        sent.push([sessionId, input]);
        return { status: "sent", devices: 1 };
      },
    };
    const { session, workspace } = workspaceSession(f, "host");

    await f.manager.startSession(session.id, workspace);
    const created = await selection(f, session.id);
    expect(created.extensions).toContain("oppi.notify");
    expect(created.tools).toContain("notify");
    expect(created.sections).toContain("notify-guidelines");

    const ended = new Promise<void>((resolve) => {
      const unsubscribe = f.manager.subscribe(session.id, (message: ServerMessage) => {
        if (message.type !== "agent_end") return;
        unsubscribe();
        resolve();
      });
    });
    await f.manager.sendPrompt(session.id, "Write the report");
    await ended;
    expect(sent).toEqual([[session.id, { title: "Report ready", body: "Read the summary." }]]);
    const harness: Harness = (await f.opening.mock.results.at(-1)!.value).harness;
    const id = f.storage.getSession(session.id)!.serverDurable!.conversationId as ConversationId;
    const page = await (await harness.conversation(id, context))!.entries(
      {},
      50,
      undefined,
      context,
    );
    const result = page.items
      .map((entry) => entry.model?.[0])
      .find((message) => message?.role === "toolResult");
    expect(result).toMatchObject({
      toolName: "notify",
      isError: false,
      content: [{ type: "text", text: "Notification sent to 1 device." }],
    });
    await f.manager.stopSession(session.id);

    // Push turned off: the next attach drops the tool.
    offered = false;
    await f.manager.startSession(session.id, workspace);
    const reattached = await selection(f, session.id);
    expect(reattached.extensions).not.toContain("oppi.notify");
    expect(reattached.tools).not.toContain("notify");
    await f.manager.stopSession(session.id);
  });

  it("starts a session for a config that still names the removed Godot plugin and switch", async () => {
    const f = await fixture([], undefined, {
      experimental: { serverDurable: true, durableExtensions: { enabled: ["oppi.godot"] } },
      features: { godotPane: true },
    } as Partial<ServerConfig>);
    const { session, workspace } = workspaceSession(f, "host");
    await f.manager.startSession(session.id, workspace);
    const created = await selection(f, session.id);
    expect(created.extensions).not.toContain("oppi.godot");
    expect(created.tools.filter((tool) => tool.startsWith("godot_"))).toEqual([]);
    await f.manager.stopSession(session.id);
  });

  it("gives a saved Agent a built-in it names even when an old switch left it disabled", async () => {
    // A version-3 config that still lists the SQL explorer under `disabled` from before it shipped
    // off: an Agent that names it gets it, and switching it on drops the stale entry.
    const f = await fixture([], undefined, {
      experimental: { serverDurable: true, durableExtensions: { disabled: ["sql-explorer"] } },
    });
    const agent = f.storage.getAgentDefinitionStore().createAgent({
      name: "Analyst",
      capabilities: { plugins: ["oppi-sql-explorer"] },
    });
    const { session, workspace } = workspaceSession(f, "host", {
      status: "launching",
      requestedAt: 1,
      agentId: agent.id,
      agentVersion: 1,
    } as Session["launch"]);
    const { created, reattached } = await createdAndReattached(f, session, workspace);
    expect(created.tools).toContain("sqlite_query");
    expect(reattached.tools).toContain("sqlite_query");
    await f.manager.setPluginEnabled("sql-explorer", true);
    expect(f.storage.getConfig().experimental?.durableExtensions).toEqual({
      disabled: [],
      enabled: ["sql-explorer"],
    });
  });

  it("keeps the built-ins of a saved Agent's session launched before Agents chose them", async () => {
    const f = await fixture();
    const agent = f.storage.getAgentDefinitionStore().createAgent({
      name: "Crew",
      capabilities: { tools: ["read", "bash"], plugins: ["background-jobs"] },
    });
    const { session, workspace } = workspaceSession(f, "host", {
      status: "launching",
      requestedAt: 1,
      agentId: agent.id,
      agentVersion: 1,
    } as Session["launch"]);
    await f.manager.startSession(session.id, workspace);
    await f.manager.stopSession(session.id);
    // As such a session's document reads: no `builtIns`, and a stored selection without them.
    const harness: Harness = (await f.opening.mock.results.at(-1)!.value).harness;
    const id = f.storage.getSession(session.id)!.serverDurable!.conversationId as ConversationId;
    const conversation = (await harness.conversation(id, context))!;
    await conversation.commit(async (tx) => {
      delete (await tx.doc(OppiAgentDoc, id)).builtIns;
      const stored = await tx.doc(AgentDoc, id);
      stored.extensions = (stored.extensions as string[]).filter(
        (name) => name !== "background-jobs",
      );
    }, context);
    // Background jobs is off for sessions without an Agent; this one had it, and keeps it.
    await f.manager.startSession(session.id, workspace);
    expect((await selection(f, session.id)).extensions).toContain("background-jobs");
    await f.manager.stopSession(session.id);
  });

  it("gives a read-only saved Agent launched top-level exactly the tools and plugins it pins", async () => {
    const f = await fixture();
    // As the server does: the built-in inventory reaches the manager after it was constructed.
    f.manager.builtinPluginFacts = async () => [
      { name: "oppi-sql-explorer", tools: ["sqlite_schema", "sqlite_query"] },
      {
        name: "background-jobs",
        tools: ["background_job__start", "background_job__cancel", "bash"],
      },
    ];
    const agent = f.storage.getAgentDefinitionStore().createAgent({
      name: "Reviewer",
      capabilities: {
        tools: ["read", "bash"],
        ask: false,
        notify: false,
        subagent: false,
        plugins: ["background-jobs"],
        mcp: {},
      },
    });
    const { session, workspace } = workspaceSession(f, "host", {
      status: "launching",
      requestedAt: 1,
      agentId: agent.id,
      agentVersion: 1,
    } as Session["launch"]);
    const { created, reattached } = await createdAndReattached(f, session, workspace);
    // The plugin's tools bring codemode: only the direct ones are offered, its scripts call the rest.
    expect(created.tools.sort()).toEqual(["bash", "codemode", "read"]);
    expect(reattached.tools.sort()).toEqual(["bash", "codemode", "read"]);
    const harness: Harness = (await f.opening.mock.results.at(-1)!.value).harness;
    const id = f.storage.getSession(session.id)!.serverDurable!.conversationId as ConversationId;
    const resolved = await (await harness.conversation(id, context))!.agent(context);
    expect(
      [...new Set([...resolved.tools, ...resolved.callable].map((tool) => tool.name))].sort(),
    ).toEqual(["background_job__cancel", "background_job__start", "bash", "codemode", "read"]);
  });

  it("gives speak only during a Live Voice call and says each reply's opening as it is written", async () => {
    const f = await fixture([
      fauxAssistantMessage([fauxToolCall("speak", { text: "On it." })], {
        stopReason: "toolUse",
      }),
      fauxAssistantMessage("Checked the logs. Nothing failed.\n\n- `server.log`: clean"),
      fauxAssistantMessage("All five tests pass."),
    ]);
    const spoken: string[] = [];
    const ended: RunOutcome[] = [];
    const speech = new LiveVoiceSpeech({
      speak: (_sessionId, text) => spoken.push(text),
      speakSentence: (_sessionId, _replyId, text) => spoken.push(text),
      openingWritten: () => {},
      runEnded: (_sessionId, outcome) => ended.push(outcome),
    });
    f.manager.liveVoiceSpeech = speech;
    const { session, workspace } = workspaceSession(f, "host");
    const voiced = (s: Awaited<ReturnType<typeof selection>>) =>
      s.extensions.includes("oppi.live-voice") &&
      s.tools.includes("speak") &&
      s.sections.includes("live-voice");
    const run = async (prompt: string) => {
      const done = new Promise<void>((resolve) => {
        const unsubscribe = f.manager.subscribe(session.id, (message: ServerMessage) => {
          if (message.type !== "agent_end") return;
          unsubscribe();
          resolve();
        });
      });
      await f.manager.sendPrompt(session.id, prompt);
      await done;
    };

    await f.manager.startSession(session.id, workspace);
    expect(voiced(await selection(f, session.id))).toBe(false);

    speech.setCallAttached(session.id, true);
    await vi.waitFor(async () => expect(voiced(await selection(f, session.id))).toBe(true));
    // A restart mid-call keeps the voice: the attach's `{ add }` edit drops it, the toggle restores it.
    await f.manager.stopSession(session.id);
    await f.manager.startSession(session.id, workspace);
    await vi.waitFor(async () => expect(voiced(await selection(f, session.id))).toBe(true));

    // A heads-up with speak, then the reply's spoken opening, sentence by sentence.
    await run("check the logs");
    expect(spoken).toEqual(["On it.", "Checked the logs.", "Nothing failed."]);
    expect(ended.at(-1)).toEqual({ kind: "final", spoken: "Checked the logs. Nothing failed." });

    await run("did the tests pass");
    expect(spoken.slice(3)).toEqual(["All five tests pass."]);
    expect(ended.at(-1)).toEqual({ kind: "final", spoken: "All five tests pass." });

    speech.setCallAttached(session.id, false);
    await vi.waitFor(async () => expect(voiced(await selection(f, session.id))).toBe(false));
    await f.manager.stopSession(session.id);
  });
});

// Argument shapes models sent these tools in recorded durable sessions.
describe("notify and speak arguments", () => {
  it("take the recorded shapes and reject a field the tool does not have", () => {
    const notify = toolNamed(DurableNotify.tools, "notify");
    const call = { title: "Oppi installed", body: "Release build is on your phone." };
    expect(toolArguments(notify, call)).toEqual(call);
    expect(() => toolArguments(notify, { ...call, urgent: true })).toThrow("urgent: unknown field");

    const speak = toolNamed(DurableLiveVoice.tools, "speak");
    expect(toolArguments(speak, { text: "Checking the logs." })).toEqual({
      text: "Checking the logs.",
    });
    expect(() => toolArguments(speak, { text: "Checking.", voice: "calm" })).toThrow(
      "voice: unknown field",
    );
  });
});

// Oppi's appends to a durable session's prompt, from the owner a classic session also uses
// (`oppiAppendSystemPrompt`), read from what the model is actually sent.
describe("durable prompt appends", () => {
  const WORKSPACE_PROMPT = "WORKSPACE_PROMPT_MARKER";
  const GUIDE = buildMobileOutputGuide();
  const DOCS = buildOppiSystemPromptAppend()!;

  /** Faux steps that record each request's rendered system prompt. */
  function capturing(count: number) {
    const prompts: string[] = [];
    const steps: FauxResponseStep[] = Array.from({ length: count }, () => (request) => {
      prompts.push(getCurrentSystemPrompt(request.messages));
      return fauxAssistantMessage("ok");
    });
    return { prompts, steps };
  }

  async function turn(f: Fixture, sessionId: string) {
    const ended = new Promise<void>((resolve) => {
      const unsubscribe = f.manager.subscribe(sessionId, (message: ServerMessage) => {
        if (message.type !== "agent_end") return;
        unsubscribe();
        resolve();
      });
    });
    await f.manager.sendPrompt(sessionId, "hello");
    await ended;
  }

  const HINTS_ON = { oppiDocsPrompt: { enabled: true }, oppiCliPrompt: { enabled: true } };

  function setGuide(f: Fixture, enabled: boolean) {
    const current = f.storage.getMobileOutputGuideSettings();
    expect(applySetting(f.storage, "mobileOutputGuide", { enabled }, current.revision).ok).toBe(
      true,
    );
  }

  function withWorkspacePrompt(f: Fixture, runtime: "host" | "sandbox") {
    const created = workspaceSession(f, runtime);
    created.workspace.systemPrompt = WORKSPACE_PROMPT;
    f.storage.updateWorkspace(created.workspace.id, { systemPrompt: WORKSPACE_PROMPT });
    return created;
  }

  it("renders the docs hint, CLI hint, workspace prompt, then the guide on the host; a sandbox gets no hints", async () => {
    expect(DOCS).toEqual(expect.any(String));
    const { prompts, steps } = capturing(2);
    const f = await fixture(steps, undefined, HINTS_ON);
    vi.spyOn(SdkBackend, "ensureSandboxWorkspaceVm").mockResolvedValue(vm);
    setGuide(f, true);
    const host = withWorkspacePrompt(f, "host");
    const sandbox = withWorkspacePrompt(f, "sandbox");
    for (const { session, workspace } of [host, sandbox]) {
      await f.manager.startSession(session.id, workspace);
      await turn(f, session.id);
      await f.manager.stopSession(session.id);
    }
    const [hostPrompt, sandboxPrompt] = prompts as [string, string];

    const order = [DOCS, OPPI_CLI_SYSTEM_PROMPT_HINT, WORKSPACE_PROMPT, GUIDE].map((text) =>
      hostPrompt.indexOf(text),
    );
    expect(order.every((index) => index >= 0)).toBe(true);
    expect([...order].sort((a, b) => a - b)).toEqual(order);

    // A sandbox prompt never names host paths: no docs hint, no host `oppi` CLI.
    expect(sandboxPrompt.indexOf(WORKSPACE_PROMPT)).toBeGreaterThanOrEqual(0);
    expect(sandboxPrompt.indexOf(GUIDE)).toBeGreaterThan(sandboxPrompt.indexOf(WORKSPACE_PROMPT));
    expect(sandboxPrompt).not.toContain(DOCS);
    expect(sandboxPrompt).not.toContain(OPPI_CLI_SYSTEM_PROMPT_HINT);
  });

  it("keeps the docs and CLI hints and the workspace prompt but drops the guide under a saved Agent's replacement prompt", async () => {
    const { prompts, steps } = capturing(1);
    const f = await fixture(steps, undefined, HINTS_ON);
    setGuide(f, true);
    const agent = f.storage.getAgentDefinitionStore().createAgent({
      name: "Replacer",
      instructions: { mode: "replace", text: "REPLACEMENT_MARKER" },
    });
    const created = workspaceSession(f, "host", {
      status: "launching",
      requestedAt: 1,
      agentId: agent.id,
      agentVersion: 1,
    } as Session["launch"]);
    created.workspace.systemPrompt = WORKSPACE_PROMPT;
    f.storage.updateWorkspace(created.workspace.id, { systemPrompt: WORKSPACE_PROMPT });
    await f.manager.startSession(created.session.id, created.workspace);
    await turn(f, created.session.id);
    await f.manager.stopSession(created.session.id);

    const order = [DOCS, OPPI_CLI_SYSTEM_PROMPT_HINT, WORKSPACE_PROMPT].map((text) =>
      prompts[0]!.indexOf(text),
    );
    expect(order.every((index) => index >= 0)).toBe(true);
    expect([...order].sort((a, b) => a - b)).toEqual(order);
    expect(prompts[0]).not.toContain(GUIDE);
    // The prompt opens with the Agent's replacement prompt (no Pi default sections) and closes
    // with the working directory.
    expect(prompts[0]!.startsWith("REPLACEMENT_MARKER\n\n")).toBe(true);
    expect(prompts[0]).toMatch(/\n\n<instructions>\nWorking directory: [^\n]+\n<\/instructions>$/);
    expect(prompts[0]).not.toContain("<tools>");
    expect(prompts[0]).not.toContain("<rules>");
  });

  it("keeps a saved Agent's replacement prompt in a branch from the first message", async () => {
    const { prompts, steps } = capturing(2);
    const f = await fixture(steps);
    const agent = f.storage.getAgentDefinitionStore().createAgent({
      name: "Replacer",
      instructions: { mode: "replace", text: "REPLACEMENT_MARKER" },
    });
    const { session, workspace } = workspaceSession(f, "host", {
      status: "launching",
      requestedAt: 1,
      agentId: agent.id,
      agentVersion: 1,
    } as Session["launch"]);
    await f.manager.startSession(session.id, workspace);
    await turn(f, session.id);
    // The first message has no entry to branch from: the branch is a new conversation.
    const { nodes } = (await f.manager.runCommand(session.id, {
      type: "get_session_tree",
      filterMode: "no-tools",
    })) as { nodes: { id: string; textPreview?: string }[] };
    const first = nodes.find((node) => node.textPreview === "hello")!;
    await f.manager.runCommand(session.id, { type: "navigate_tree", targetId: first.id });
    await turn(f, session.id);
    await f.manager.stopSession(session.id);

    expect(prompts[1]).toBe(prompts[0]);
    expect(prompts[1]!.startsWith("REPLACEMENT_MARKER\n\n")).toBe(true);
  });

  it("keeps a saved Agent's appended text that starts with the workspace prompt", async () => {
    const { prompts, steps } = capturing(1);
    const f = await fixture(steps);
    const own = `${WORKSPACE_PROMPT} is also the Agent's own rule.`;
    const agent = f.storage.getAgentDefinitionStore().createAgent({
      name: "Appender",
      instructions: { mode: "append", text: own },
    });
    const created = workspaceSession(f, "host", {
      status: "launching",
      requestedAt: 1,
      agentId: agent.id,
      agentVersion: 1,
    } as Session["launch"]);
    created.workspace.systemPrompt = WORKSPACE_PROMPT;
    f.storage.updateWorkspace(created.workspace.id, { systemPrompt: WORKSPACE_PROMPT });
    // Created, then attached again: the second attach runs the old-instructions cleanup.
    await f.manager.startSession(created.session.id, created.workspace);
    await f.manager.stopSession(created.session.id);
    await f.manager.startSession(created.session.id, created.workspace);
    await turn(f, created.session.id);
    await f.manager.stopSession(created.session.id);

    expect(prompts[0]).toContain(`<addendum>\n${own}\n</addendum>`);
  });

  // Pi's base prompt as an older server build stored it, naming that build's folder.
  const STALE_PI_BASE = [
    "You are a coding assistant running inside pi, a coding agent harness. Stale wording.",
    "<docs>\n- Main documentation: /srv/oppi/server/dist/.builds/20261202-010937/node_modules/@earendil-works/pi-coding-agent/README.md\n</docs>",
  ].join("\n\n");
  const OWN = "AGENT_APPEND_MARKER";
  const REPLACEMENT = "AGENT_REPLACEMENT_MARKER";

  // Each stored layout an older release left, from a conversation's new-layout state: its
  // `BasePromptDoc` and its `instructions` (the working directory line).
  const OLDER_LAYOUTS: {
    name: string;
    instructions: { mode: "append" | "replace"; text: string };
    rewrite: (base: BasePrompt, runtime: string) => { base: BasePrompt; instructions: string };
  }[] = [
    {
      name: "the whole prompt in instructions, with Pi's base from an older build",
      instructions: { mode: "append", text: OWN },
      rewrite: (_base, runtime) => ({
        base: {},
        instructions: `${STALE_PI_BASE}\n\n${runtime}\n\n${WORKSPACE_PROMPT}\n\n${OWN}`,
      }),
    },
    {
      name: "a replacing Agent's prompt in instructions",
      instructions: { mode: "replace", text: REPLACEMENT },
      rewrite: (_base, runtime) => ({ base: {}, instructions: `${REPLACEMENT}\n\n${runtime}` }),
    },
    {
      name: "the base prompt stored, the Agent's text still in instructions",
      instructions: { mode: "append", text: OWN },
      rewrite: ({ addendum: _moved, ...base }) => ({ base, instructions: OWN }),
    },
  ];

  it.each(OLDER_LAYOUTS)(
    "lays out a conversation stored with $name as a new one, once",
    async ({ instructions, rewrite }) => {
      const { prompts, steps } = capturing(5);
      const f = await fixture(steps, undefined, HINTS_ON);
      const agent = f.storage.getAgentDefinitionStore().createAgent({
        name: "Layout",
        instructions,
      });
      const { session, workspace } = workspaceSession(f, "host", {
        status: "launching",
        requestedAt: 1,
        agentId: agent.id,
        agentVersion: 1,
      } as Session["launch"]);
      workspace.systemPrompt = WORKSPACE_PROMPT;
      f.storage.updateWorkspace(workspace.id, { systemPrompt: WORKSPACE_PROMPT });
      await f.manager.startSession(session.id, workspace);
      await turn(f, session.id);

      // Stored as the older release left it, and sent so once in this attach.
      const harness: Harness = (await f.opening.mock.results.at(-1)!.value).harness;
      const id = f.storage.getSession(session.id)!.serverDurable!.conversationId as ConversationId;
      const stored = async () => ({
        base: await harness.snapshot(BasePromptDoc, id, context),
        instructions: (await harness.snapshot(AgentDoc, id, context))?.instructions,
      });
      const fresh = await stored();
      const older = rewrite(fresh.base!, fresh.instructions!);
      await (await harness.conversation(id, context))!.commit(async (tx) => {
        const base = await tx.doc(BasePromptDoc, id);
        for (const field of BASE_PROMPT_FIELDS) delete base[field];
        Object.assign(base, older.base);
        (await tx.doc(AgentDoc, id)).instructions = older.instructions;
      }, context);
      await turn(f, session.id);
      await f.manager.stopSession(session.id);

      // Each later attach sends the converged prompt, byte for byte, and writes nothing.
      // Pi 1.9's pi-durable patches sections in place and appends returning sections rather
      // than rewriting the whole prompt order, so the converged prompt keeps the same sections
      // as a fresh conversation (and stays byte-stable across attaches).
      for (let attach = 0; attach < 3; attach++) {
        await f.manager.startSession(session.id, workspace);
        await turn(f, session.id);
        await f.manager.stopSession(session.id);
        expect(await stored()).toEqual(fresh);
      }
      expect(prompts[1]).not.toBe(prompts[0]);
      expect(prompts.slice(2)).toEqual([prompts[2], prompts[2], prompts[2]]);
      expect(prompts[2]).not.toContain(".builds/");
      expect(prompts[2]!.split(instructions.text)).toHaveLength(2);
      expect(prompts[2]!.split(WORKSPACE_PROMPT)).toHaveLength(2);
      expect(prompts[0]).not.toContain(".builds/");
      expect(prompts[0]!.split(instructions.text)).toHaveLength(2);
      expect(prompts[0]!.split(WORKSPACE_PROMPT)).toHaveLength(2);
    },
  );

  // A branch forks `pi.agent` as of its entry but `BasePromptDoc` as it is now: one from before
  // the conversion gets the older `instructions` beside the layout they were moved into.
  it.each(OLDER_LAYOUTS)(
    "sends the new prompt in a branch from before a conversation stored with $name was laid out",
    async ({ instructions, rewrite }) => {
      const { prompts, steps } = capturing(4);
      const f = await fixture(steps, undefined, HINTS_ON);
      const agent = f.storage.getAgentDefinitionStore().createAgent({
        name: "Layout",
        instructions,
      });
      const { session, workspace } = workspaceSession(f, "host", {
        status: "launching",
        requestedAt: 1,
        agentId: agent.id,
        agentVersion: 1,
      } as Session["launch"]);
      workspace.systemPrompt = WORKSPACE_PROMPT;
      f.storage.updateWorkspace(workspace.id, { systemPrompt: WORKSPACE_PROMPT });
      await f.manager.startSession(session.id, workspace);
      await turn(f, session.id);

      const harness: Harness = (await f.opening.mock.results.at(-1)!.value).harness;
      const id = f.storage.getSession(session.id)!.serverDurable!.conversationId as ConversationId;
      const fresh = {
        base: (await harness.snapshot(BasePromptDoc, id, context))!,
        instructions: (await harness.snapshot(AgentDoc, id, context))!.instructions!,
      };
      const older = rewrite(fresh.base, fresh.instructions);
      await (await harness.conversation(id, context))!.commit(async (tx) => {
        const base = await tx.doc(BasePromptDoc, id);
        for (const field of BASE_PROMPT_FIELDS) delete base[field];
        Object.assign(base, older.base);
        (await tx.doc(AgentDoc, id)).instructions = older.instructions;
      }, context);
      await turn(f, session.id);
      await f.manager.stopSession(session.id);
      // Attached again: laid out as a new conversation.
      await f.manager.startSession(session.id, workspace);
      await turn(f, session.id);

      const { nodes } = (await f.manager.runCommand(session.id, {
        type: "get_session_tree",
        filterMode: "no-tools",
      })) as { nodes: { id: string; textPreview?: string }[] };
      // Branching at the first message after the conversion continues from the reply before it.
      const afterConversion = nodes.filter((node) => node.textPreview === "hello")[2]!;
      await f.manager.runCommand(session.id, {
        type: "navigate_tree",
        targetId: afterConversion.id,
      });
      await turn(f, session.id);
      await f.manager.stopSession(session.id);

      expect(prompts[2]).not.toBe(prompts[1]);
      expect(prompts[3]).toBe(prompts[2]);
      expect(prompts[2]!.split(instructions.text)).toHaveLength(2);
      expect(prompts[2]!.split(WORKSPACE_PROMPT)).toHaveLength(2);
    },
  );

  it("leaves out the docs and CLI hints while oppiDocsPrompt and oppiCliPrompt are off, and the guide while its setting is off", async () => {
    const { prompts, steps } = capturing(1);
    const f = await fixture(steps, undefined, {
      oppiDocsPrompt: { enabled: false },
      oppiCliPrompt: { enabled: false },
    });
    const { session, workspace } = withWorkspacePrompt(f, "host");
    await f.manager.startSession(session.id, workspace);
    await turn(f, session.id);
    await f.manager.stopSession(session.id);

    expect(prompts[0]).toContain(WORKSPACE_PROMPT);
    expect(prompts[0]).not.toContain(DOCS);
    expect(prompts[0]).not.toContain(OPPI_CLI_SYSTEM_PROMPT_HINT);
    expect(prompts[0]).not.toContain(GUIDE);
    // Nor anything of Oppi's internal URLs: a bare session's prompt is Pi's.
    expect(prompts[0]).not.toContain("<internal-urls>");
  });

  it("names internal URLs only where they were opted into", async () => {
    const { prompts, steps } = capturing(3);
    const f = await fixture(steps, undefined, HINTS_ON);
    const agents = f.storage.getAgentDefinitionStore();
    const reader = agents.createAgent({ name: "Reader", context: { sessionHistory: true } });
    const launch = (agentId?: string) =>
      workspaceSession(
        f,
        "host",
        agentId
          ? ({ status: "launching", requestedAt: 1, agentId, agentVersion: 1 } as Session["launch"])
          : undefined,
      );
    for (const { session, workspace } of [launch(), launch(reader.id)]) {
      await f.manager.startSession(session.id, workspace);
      await turn(f, session.id);
      await f.manager.stopSession(session.id);
    }
    // A bare session is not told of session history; ssh:// comes with the docs hint, its opt-in.
    expect(prompts[0]).not.toContain("history://<id>");
    expect(prompts[0]).toContain("ssh://<host>");
    // An Agent that turned session history on is told of it, and of ssh:// under the docs hint.
    expect(prompts[1]).toContain("history://<id>");
    expect(prompts[1]).toContain("ssh://<host>");
    // Without the docs hint, no ssh://.
    f.storage.mutateConfig(() => ({ oppiDocsPrompt: { enabled: false } }));
    const again = launch(reader.id);
    await f.manager.startSession(again.session.id, again.workspace);
    await turn(f, again.session.id);
    await f.manager.stopSession(again.session.id);
    expect(prompts[2]).toContain("history://<id>");
    expect(prompts[2]).not.toContain("ssh://<host>");
  });

  it("gives a bound conversation a Mobile Output Guide change on its next turn after it attaches again or reloads", async () => {
    const { prompts, steps } = capturing(3);
    const f = await fixture(steps);
    const { session, workspace } = withWorkspacePrompt(f, "host");
    await f.manager.startSession(session.id, workspace);
    await turn(f, session.id);

    // As a classic session: the setting applies when the runtime is built again.
    setGuide(f, true);
    await f.manager.stopSession(session.id);
    await f.manager.startSession(session.id, workspace);
    await turn(f, session.id);

    setGuide(f, false);
    await f.manager.runCommand(session.id, { type: "reload" });
    await turn(f, session.id);
    await f.manager.stopSession(session.id);

    expect(prompts.map((prompt) => prompt.includes(GUIDE))).toEqual([false, true, false]);
  });
});
