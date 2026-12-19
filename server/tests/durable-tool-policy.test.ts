import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterEach, describe, expect, it } from "vitest";
import { defineExtension, type ToolRegistration } from "@earendil-works/pi-durable";
import { CodingTools } from "@earendil-works/pi-durable/tools";
import {
  durableCapabilities,
  effectiveAllowedTools,
  resolveDurableAgent,
  selectedPiTools,
  sessionPiTools,
  toolAllowed,
  toolNamespaces,
  type DurableToolNarrowing,
} from "../src/durable-agent.js";
import {
  compileAgentCapabilities,
  type CompiledAgentCapabilities,
} from "../src/agent-capabilities.js";
import type { AgentDefinition, AgentMcpServerFact } from "../src/agent-definition.js";
import { DurableMcp } from "../src/durable-mcp.js";
import { McpToolCache, mcpToolCachePath } from "../src/mcp-tool-cache.js";
import { bindOppiHost } from "../src/durable-extension-api.js";
import { fileToolsHost } from "../src/durable-file-tools-host.js";
import type { Session } from "../src/types.js";
import { DurableAsk } from "../plugins/ask/server.js";

// The file tools' entry reads the host when it is evaluated, as the loader's import does.
bindOppiHost({
  files: fileToolsHost,
  sessions: () => undefined,
  control: () => undefined,
  notify: () => undefined,
});
const { DurableFileTools } = await import("../plugins/file-tools/server.js");

type Policy = NonNullable<NonNullable<Session["launch"]>["tools"]>;

/** A Pi Tools setting that enables every tool it governs, so only the policy decides. */
const EVERY_PI_TOOL: ReadonlySet<string> = new Set([
  "read",
  "bash",
  "edit",
  "write",
  "grep",
  "find",
  "ls",
  "codemode",
  "tool_search",
]);
const Codemode = defineExtension({
  name: "codemode",
  tools: [{ name: "codemode" } as unknown as ToolRegistration],
});

const dirs: string[] = [];
afterEach(() => {
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

/** A real stdio MCP server: one `echo` tool, so a direct server offers exactly one name. */
const ECHO_SERVER = fileURLToPath(new URL("./fixtures/mcp-echo-server.mjs", import.meta.url));

/**
 * An MCP root holding `servers`, opened for `policy` as a durable session opens it: Pi's own
 * reading of the launch policy (`effectiveAllowedTools`), never the raw `allowed` list.
 */
async function openMcp(
  policy: Policy,
  piTools: ReadonlySet<string> = EVERY_PI_TOOL,
  servers: Record<string, unknown> = { echo: { command: "/nonexistent/mcp-server" } },
): Promise<DurableMcp | undefined> {
  const agentDir = mkdtempSync(join(tmpdir(), "oppi-durable-tool-policy-"));
  dirs.push(agentDir);
  writeFileSync(join(agentDir, "mcp.json"), JSON.stringify({ mcpServers: servers }));
  return DurableMcp.open({
    sessionId: "s1",
    cwd: agentDir,
    agentDir,
    projectTrusted: false,
    allowed: effectiveAllowedTools(policy),
    ...(policy.excluded ? { excluded: policy.excluded } : {}),
    piTools: selectedPiTools(policy, piTools),
    providerToken: async () => undefined,
    toolCache: new McpToolCache(mcpToolCachePath(agentDir), "host"),
    install: () => {},
    uninstall: () => {},
  });
}

/** The tools a sandbox session launched with `policy` starts with, narrowed as a spawn asks. */
function toolsFor(policy: Policy, narrow?: DurableToolNarrowing): string[] {
  const { change } = resolveDurableAgent({
    ...(narrow ? { narrow } : {}),
    policy,
    runtime: "sandbox",
    base: [CodingTools, DurableFileTools, DurableAsk],
    loaded: [],
    classic: { bundled: new Set(), names: new Map() },
    enabled: () => true,
    piTools: EVERY_PI_TOOL,
    codemode: Codemode,
    sessions: defineExtension({ name: "oppi.sessions" }),
    spawn: false,
    grant: false,
    notify: defineExtension({ name: "oppi.notify" }),
    notifies: false,
  });
  return change.tools.map((tool) => tool.name).sort();
}

describe("durable tool policy, as Pi's createAgentSession", () => {
  it("noTools builtin drops Pi's built-in tools and keeps extension tools", () => {
    expect(toolsFor({ noTools: "builtin" })).toEqual(["ask"]);
  });

  it("noTools all enables nothing; an allow list is the enabled set, minus excluded", () => {
    expect(toolsFor({ noTools: "all" })).toEqual([]);
    expect(toolsFor({ noTools: "all", allowed: ["ask", "read"] })).toEqual(["ask", "read"]);
    expect(toolsFor({ noTools: "builtin", allowed: ["read", "ask"], excluded: ["ask"] })).toEqual([
      "read",
    ]);
  });

  it("offers the Pi tools the Pi Tools setting enables; an allow list overrides the setting", () => {
    const offered = (piTools: readonly string[], policy?: Policy): string[] =>
      resolveDurableAgent({
        ...(policy ? { policy } : {}),
        runtime: "host",
        base: [CodingTools, DurableFileTools, DurableAsk, Codemode],
        loaded: [],
        classic: { bundled: new Set(), names: new Map() },
        enabled: () => true,
        piTools: new Set(piTools),
        codemode: Codemode,
        sessions: defineExtension({ name: "oppi.sessions" }),
        spawn: false,
        grant: false,
        notify: defineExtension({ name: "oppi.notify" }),
        notifies: false,
      })
        .change.tools.map((tool) => tool.name)
        .sort();
    // Pi's defaults: no ls, find, grep, or codemode; an extension's tool is always on.
    expect(offered(["read", "bash", "edit", "write"])).toEqual([
      "ask",
      "bash",
      "edit",
      "read",
      "write",
    ]);
    expect(offered(["read", "bash", "codemode", "grep"])).toEqual([
      "ask",
      "bash",
      "codemode",
      "grep",
      "read",
    ]);
    // An allow list is the enabled set, past what the setting turns on or off.
    expect(offered(["read"], { allowed: ["write", "codemode", "ask"] })).toEqual([
      "ask",
      "codemode",
      "write",
    ]);
  });

  it("gives an Agent codemode through its own tools or an admitted MCP server", () => {
    const launch = (compiled: CompiledAgentCapabilities) =>
      resolveDurableAgent({
        saved: { id: "agent-1", version: 1, definition: { name: "Exact" } },
        compiled,
        runtime: "host",
        base: [CodingTools, DurableAsk, Codemode],
        loaded: [],
        enabled: () => true,
        piTools: EVERY_PI_TOOL,
        codemode: Codemode,
        sessions: defineExtension({ name: "oppi.sessions" }),
        spawn: false,
        grant: false,
        notify: defineExtension({ name: "oppi.notify" }),
        notifies: false,
      });
    const withServer = launch({
      tools: ["read", "bash"],
      readOnly: true,
      excluded: ["write", "edit"],
      discovery: ["codemode"],
      plugins: [],
      mcp: { enabled: true, servers: ["gmail"] },
      contextFiles: true,
      sessionHistory: true,
      ask: true,
      notify: true,
      subagent: true,
      warnings: [],
    });
    expect(withServer.change.tools.map((tool) => tool.name)).toContain("codemode");
    expect(withServer.doc.extensions).toEqual({ packages: [], mcp: true, codemode: true });

    const without = launch({
      tools: ["read", "bash"],
      readOnly: true,
      excluded: ["write", "edit", "codemode"],
      discovery: [],
      plugins: [],
      mcp: { enabled: false, servers: [] },
      contextFiles: true,
      sessionHistory: true,
      ask: true,
      notify: true,
      subagent: true,
      warnings: [],
    });
    expect(without.change.extensions.map((extension) => extension.name)).not.toContain("codemode");
    expect(without.change.tools.map((tool) => tool.name)).not.toContain("codemode");
    expect(without.doc.extensions).toEqual({ packages: [], mcp: false, codemode: false });
  });

  it("grants codemode an Agent names, and withholds it from one that does not", () => {
    // The plan comes from the compiler, not hand-built, and both durable-backend and
    // durable-threads resolve the session's Pi tools through `sessionPiTools`.
    const narrowSetting: ReadonlySet<string> = new Set(["read", "bash", "edit", "write"]);
    const sessionTools = (definition: AgentDefinition, mcpServers: AgentMcpServerFact[]) => {
      const compiled = compileAgentCapabilities({
        definition,
        engine: "durable",
        runtime: "host",
        mcpServers,
        piToolNames: [...EVERY_PI_TOOL],
      });
      const piTools = sessionPiTools(compiled, narrowSetting);
      return resolveDurableAgent({
        saved: { id: "agent-1", version: 1, definition },
        compiled,
        runtime: "host",
        base: [CodingTools, DurableAsk, Codemode],
        loaded: [],
        enabled: () => true,
        piTools,
        codemode: Codemode,
        sessions: defineExtension({ name: "oppi.sessions" }),
        spawn: false,
        grant: false,
        notify: defineExtension({ name: "oppi.notify" }),
        notifies: false,
      }).change.tools.map((tool) => tool.name);
    };
    const gmail = [
      { name: "gmail", enabled: true, exposures: ["codemode" as const], tools: ["search"] },
    ];
    const named: AgentDefinition = {
      name: "Batching",
      capabilities: { tools: ["read", "bash", "codemode"], plugins: [], mcp: {} },
    };
    const unnamed: AgentDefinition = {
      name: "Sealed",
      capabilities: { tools: ["read", "bash"], plugins: [], mcp: {} },
    };
    expect(sessionTools(named, [])).toContain("codemode");
    expect(sessionTools(unnamed, [])).not.toContain("codemode");
    // An MCP server that needs codemode still brings it to an Agent that did not name it.
    const withServer: AgentDefinition = {
      name: "Mail triage",
      capabilities: { tools: ["read", "bash"], plugins: [], mcp: { gmail: "all" } },
    };
    expect(sessionTools(withServer, gmail)).toContain("codemode");
    // Following the Pi Tools setting falls back to the provided setting set.
    expect(sessionPiTools(undefined, narrowSetting)).toBe(narrowSetting);
    const inherit = compileAgentCapabilities({
      definition: { name: "Worker" },
      engine: "durable",
      runtime: "host",
      mcpServers: gmail,
      piToolNames: [...EVERY_PI_TOOL],
    });
    expect(sessionPiTools(inherit, narrowSetting)).toBe(narrowSetting);
  });

  it("narrows a spawn's tools and never widens them past the parent's", () => {
    // readOnly keeps Pi's read and bash, whatever the parent offers beyond them.
    expect(toolsFor({}, { parentTools: ["read", "bash", "ask", "ls"], readOnly: true })).toEqual([
      "bash",
      "read",
    ]);
    // An intersection: a tool the parent lacks is dropped, an excluded one is dropped.
    expect(toolsFor({}, { parentTools: ["read", "ask"], tools: ["read", "ask", "ls"] })).toEqual([
      "ask",
      "read",
    ]);
    expect(toolsFor({}, { parentTools: ["read", "ask"], excludeTools: ["ask"] })).toEqual(["read"]);
    // readOnly and tools intersect: readOnly never adds the tools the caller did not name.
    expect(
      toolsFor(
        {},
        { parentTools: ["read", "bash", "ask"], tools: ["read", "ask"], readOnly: true },
      ),
    ).toEqual(["read"]);
  });

  it("hides and keeps tools by pattern, as a classic session does", () => {
    // `mcp__*` is what an Agent that admits no server compiles to; it hides every MCP tool and
    // keeps the session's own.
    expect(toolAllowed({ excluded: ["mcp__*"] }, "mcp__gmail__search", EVERY_PI_TOOL)).toBe(false);
    expect(toolAllowed({ excluded: ["mcp__*"] }, "read", EVERY_PI_TOOL)).toBe(true);
    // A server's own pattern hides that server, and only it.
    expect(toolAllowed({ excluded: ["mcp__gmail__*"] }, "mcp__gmail__search", EVERY_PI_TOOL)).toBe(
      false,
    );
    expect(toolAllowed({ excluded: ["mcp__gmail__*"] }, "mcp__notion__ping", EVERY_PI_TOOL)).toBe(
      true,
    );
    // `*` matches every name, in an allow list and in an exclusion list alike.
    expect(toolAllowed({ allowed: ["*"] }, "read", EVERY_PI_TOOL)).toBe(true);
    expect(toolAllowed({ allowed: ["*"] }, "mcp__gmail__search", EVERY_PI_TOOL)).toBe(true);
    expect(toolAllowed({ excluded: ["*"] }, "read", EVERY_PI_TOOL)).toBe(false);
  });

  it("reads a list of only +name / -name entries as an edit to the session's Pi tools", () => {
    // The selection this session starts from: Pi's defaultTools for the Pi Tools setting, or the
    // Agent's own set, whatever `piTools` holds.
    const starting: ReadonlySet<string> = new Set(["read", "edit"]);
    // `+name` adds to it; `-name` removes one and keeps the rest.
    expect(toolAllowed({ allowed: ["+bash"] }, "bash", starting)).toBe(true);
    expect(toolAllowed({ allowed: ["+bash"] }, "codemode", starting)).toBe(false);
    expect(toolAllowed({ allowed: ["-read"] }, "read", starting)).toBe(false);
    expect(toolAllowed({ allowed: ["-read"] }, "edit", starting)).toBe(true);
    // Such a list is not an allow list, so an extension's tool is untouched.
    expect(toolAllowed({ allowed: ["-read"] }, "ask", starting)).toBe(true);
    // Under `noTools: all` there is no selection to edit, so the result is the whole allow list.
    expect(toolAllowed({ noTools: "all", allowed: ["+bash"] }, "bash", starting)).toBe(true);
    expect(toolAllowed({ noTools: "all", allowed: ["+bash"] }, "read", starting)).toBe(false);
    // `--no-builtin-tools --tools +read` names `read` back, as a classic session does; the plain
    // `--no-builtin-tools` still drops it.
    expect(toolAllowed({ noTools: "builtin", allowed: ["+read"] }, "read", starting)).toBe(true);
    expect(toolAllowed({ noTools: "builtin", allowed: ["+read"] }, "edit", starting)).toBe(false);
    expect(toolAllowed({ noTools: "builtin" }, "read", starting)).toBe(false);
    // An empty list allows nothing; it is not a list of modifiers.
    expect(toolAllowed({ allowed: [] }, "read", starting)).toBe(false);
  });

  it("hides an MCP tool by pattern, for an Agent that admits no server", () => {
    // What the compiler hands a durable session: `mcp: {}` denies every server by `mcp__*`.
    const compiled = compileAgentCapabilities({
      definition: {
        name: "Sealed",
        capabilities: { tools: ["read", "bash"], plugins: [], mcp: {} },
      },
      engine: "durable",
      runtime: "host",
      piToolNames: [...EVERY_PI_TOOL],
    });
    const policy: Policy = { excluded: [...compiled.excluded] };
    expect(compiled.excluded).toContain("mcp__*");
    expect(toolAllowed(policy, "mcp__gmail__search", EVERY_PI_TOOL)).toBe(false);
    expect(toolAllowed(policy, "list_mcp_resources", EVERY_PI_TOOL)).toBe(false);
    expect(toolAllowed(policy, "read", EVERY_PI_TOOL)).toBe(true);
  });

  it("honours a spawn's exclude pattern, not only the names it lists", () => {
    const tools = ["mcp__gmail__search", "mcp__notion__ping"].map(
      (name) => ({ name }) as unknown as ToolRegistration,
    );
    const spawned = (narrow: DurableToolNarrowing): string[] =>
      resolveDurableAgent({
        narrow,
        runtime: "host",
        base: [defineExtension({ name: "mcp-for-test", tools })],
        loaded: [],
        classic: { bundled: new Set(), names: new Map() },
        enabled: () => true,
        piTools: EVERY_PI_TOOL,
        codemode: Codemode,
        sessions: defineExtension({ name: "oppi.sessions" }),
        spawn: false,
        grant: false,
        notify: defineExtension({ name: "oppi.notify" }),
        notifies: false,
      }).change.tools.map((kept) => kept.name);
    const parentTools = ["mcp__gmail__search", "mcp__notion__ping"];
    expect(spawned({ parentTools, excludeTools: ["mcp__gmail__search"] })).toEqual([
      "mcp__notion__ping",
    ]);
    expect(spawned({ parentTools, excludeTools: ["mcp__*"] })).toEqual([]);
  });

  it("matches a tool by its code-mode namespace in every allow and exclude list", () => {
    // As `subagent` and `background_job` became namespaces of per-action tools.
    const tool = (name: string) => ({ name }) as unknown as ToolRegistration;
    const Jobs = defineExtension({
      name: "jobs-for-test",
      namespace: { name: "background_job", description: "Jobs." },
      tools: [tool("background_job__start"), tool("background_job__cancel")],
    });
    const Agents = defineExtension({
      name: "agents-for-test",
      namespace: { name: "subagent", description: "Children." },
      tools: [tool("subagent__spawn"), tool("subagent__wait")],
    });
    const launched = (policy?: Policy, narrow?: DurableToolNarrowing) =>
      resolveDurableAgent({
        ...(policy ? { policy } : {}),
        ...(narrow ? { narrow } : {}),
        runtime: "host",
        base: [CodingTools, Jobs, Agents],
        loaded: [],
        enabled: () => true,
        piTools: new Set(["read", "bash"]),
        codemode: Codemode,
        sessions: defineExtension({ name: "oppi.sessions" }),
        spawn: false,
        grant: false,
        notify: defineExtension({ name: "oppi.notify" }),
        notifies: false,
      });
    const names = (result: ReturnType<typeof launched>) =>
      result.change.tools.map((kept) => kept.name).sort();
    // `oppi session create --tools read,bash,background_job`.
    expect(names(launched({ allowed: ["read", "bash", "background_job"] }))).toEqual([
      "background_job__cancel",
      "background_job__start",
      "bash",
      "read",
    ]);
    // `excludeTools: ["subagent"]` on a session and on a spawn.
    expect(names(launched({ excluded: ["subagent"] }))).toEqual([
      "background_job__cancel",
      "background_job__start",
      "bash",
      "read",
    ]);
    const parentTools = ["read", "bash", "background_job__start", "subagent__spawn"];
    expect(names(launched(undefined, { parentTools, excludeTools: ["subagent"] }))).toEqual([
      "background_job__start",
      "bash",
      "read",
    ]);
    // A narrowed child stored before the upgrade, attached again: its allow list still grants them.
    const stored: Policy = { allowed: ["read", "subagent", "background_job"] };
    const namespaces = toolNamespaces([Jobs, Agents]);
    for (const name of ["subagent__spawn", "subagent__wait", "background_job__start"])
      expect(toolAllowed(stored, name, EVERY_PI_TOOL, namespaces), name).toBe(true);
    expect(toolAllowed(stored, "bash", EVERY_PI_TOOL, namespaces)).toBe(false);
  });

  it("gives codemode to an Agent turning on a script-only capability, unless a spawn excludes it", () => {
    const definition: AgentDefinition = {
      name: "Asker",
      capabilities: { tools: ["read", "bash"], ask: true, plugins: [], mcp: {} },
    };
    const compiled = durableCapabilities(
      compileAgentCapabilities({
        definition,
        engine: "durable",
        runtime: "host",
        piToolNames: [...EVERY_PI_TOOL],
      }),
    );
    const spawned = (narrow?: DurableToolNarrowing) =>
      resolveDurableAgent({
        saved: { id: "agent-1", version: 1, definition },
        compiled,
        ...(narrow ? { narrow } : {}),
        runtime: "host",
        base: [CodingTools, Codemode],
        loaded: [],
        enabled: () => true,
        piTools: sessionPiTools(compiled, EVERY_PI_TOOL),
        codemode: Codemode,
        sessions: defineExtension({ name: "oppi.sessions" }),
        ask: DurableAsk,
        spawn: false,
        grant: false,
        notify: defineExtension({ name: "oppi.notify" }),
        notifies: false,
      })
        .change.tools.map((tool) => tool.name)
        .sort();
    expect(spawned()).toEqual(["ask", "bash", "codemode", "read"]);
    // An explicit exclusion wins: no codemode, so `ask` stays a direct tool.
    expect(
      spawned({ parentTools: ["read", "bash", "ask", "codemode"], excludeTools: ["codemode"] }),
    ).toEqual(["ask", "bash", "read"]);
  });

  it("excludeTools removes only what it names, so a later MCP tool is not dropped", () => {
    const narrow: DurableToolNarrowing = {
      parentTools: ["read", "write", "ask"],
      excludeTools: ["write"],
    };
    expect(toolsFor({}, narrow)).toEqual(["ask", "read"]);
    const { change, doc } = resolveDurableAgent({
      narrow,
      runtime: "sandbox",
      base: [CodingTools, DurableFileTools, DurableAsk],
      loaded: [],
      classic: { bundled: new Set(), names: new Map() },
      enabled: () => true,
      piTools: EVERY_PI_TOOL,
      codemode: Codemode,
      sessions: defineExtension({ name: "oppi.sessions" }),
      spawn: false,
      grant: false,
      notify: defineExtension({ name: "oppi.notify" }),
      notifies: false,
    });
    expect(change.tools.map((tool) => tool.name).sort()).toEqual(["ask", "read"]);
    // The policy is not an allow list: a tool this session only gets at attach still passes.
    expect(toolAllowed(doc.tools, "write", EVERY_PI_TOOL)).toBe(false);
    expect(toolAllowed(doc.tools, "mcp_echo_run", EVERY_PI_TOOL)).toBe(true);
    expect(toolAllowed(doc.tools, "notify", EVERY_PI_TOOL)).toBe(true);
    // What the parent did not offer is excluded by name, so nothing can widen the child later.
    for (const absent of ["bash", "edit", "ls"])
      expect(toolAllowed(doc.tools, absent, EVERY_PI_TOOL), absent).toBe(false);
  });

  it("caps a saved Agent's package tool at spawn when the parent lacks it", () => {
    // The child's own package offers `pkg_only`; the spawning session never had that tool.
    const packageTool = { name: "pkg_only" } as unknown as ToolRegistration;
    const pkg = defineExtension({ name: "pkg", tools: [packageTool] });
    const extensionId = "pkg.ext";
    const { change, doc } = resolveDurableAgent({
      saved: {
        id: "agent-1",
        version: 1,
        definition: {
          name: "Packaged",
          resources: { extensionIds: [extensionId] },
          sessionDefaults: { excludeTools: ["write"] },
        },
      },
      // It names its package, so the child would get `pkg_only` but for the parent's cap.
      compiled: {
        readOnly: false,
        excluded: [],
        discovery: [],
        mcp: { enabled: false },
        plugins: ["pkg"],
        contextFiles: true,
        sessionHistory: false,
        ask: true,
        notify: false,
        subagent: false,
        warnings: [],
      },
      narrow: { parentTools: ["read", "ask"], excludeTools: ["bash"] },
      runtime: "sandbox",
      base: [CodingTools, DurableAsk],
      ask: DurableAsk,
      loaded: [
        {
          name: "pkg",
          extension: pkg,
          runtimes: ["sandbox"],
          root: "/tmp/pkg",
          entry: "/tmp/pkg/durable.js",
          extensionIds: [extensionId],
        },
      ],
      classic: { bundled: new Set(), names: new Map() },
      enabled: () => true,
      piTools: EVERY_PI_TOOL,
      codemode: Codemode,
      sessions: defineExtension({ name: "oppi.sessions" }),
      spawn: false,
      grant: false,
      notify: defineExtension({ name: "oppi.notify" }),
      notifies: false,
    });
    // It starts with the parent's intersection only.
    expect(change.tools.map((tool) => tool.name).sort()).toEqual(["ask", "read"]);
    // The stored policy carries the cap, so an attach that loads `pkg` cannot add it back.
    expect(toolAllowed(doc.tools, "pkg_only", EVERY_PI_TOOL)).toBe(false);
    expect(doc.tools?.excluded).toContain("pkg_only");
    // A tool that only exists at attach is still allowed.
    expect(toolAllowed(doc.tools, "mcp_echo_run", EVERY_PI_TOOL)).toBe(true);
  });

  it("selects a saved Agent's plugins by plugin name, whatever its extension is called", () => {
    // The package `digest-sources-v2` registers the extension `digest-sources`.
    const digest = defineExtension({
      name: "digest-sources",
      tools: [{ name: "hacker_news" } as unknown as ToolRegistration],
    });
    const launch = (plugins: string[], agentOptsIn: boolean) =>
      resolveDurableAgent({
        saved: { id: "agent-1", version: 1, definition: { name: "Reviewer" } },
        compiled: {
          tools: ["read", "bash"],
          readOnly: true,
          excluded: [],
          discovery: [],
          mcp: { enabled: false },
          plugins,
          contextFiles: true,
          sessionHistory: true,
          ask: false,
          notify: false,
          subagent: false,
          warnings: [],
        },
        runtime: "host",
        // A top-level launch starts from every owner plugin; a child from its parent's selection.
        base: [CodingTools, digest],
        loaded: [
          {
            name: "digest-sources-v2",
            extension: digest,
            runtimes: ["host", "sandbox"],
            extensionIds: [],
          } as never,
        ],
        agentOptsIn,
        enabled: () => true,
        piTools: new Set(["read", "bash"]),
        codemode: Codemode,
        sessions: defineExtension({ name: "oppi.sessions" }),
        spawn: false,
        grant: false,
        notify: defineExtension({ name: "oppi.notify" }),
        notifies: false,
      });
    for (const agentOptsIn of [true, false]) {
      const unpinned = launch(["background-jobs"], agentOptsIn);
      expect(unpinned.change.extensions.map((extension) => extension.name)).not.toContain(
        "digest-sources",
      );
      expect(unpinned.change.tools.map((tool) => tool.name).sort()).toEqual(["bash", "read"]);
      expect(unpinned.doc.extensions?.packages).toEqual([]);
      const pinned = launch(["digest-sources-v2"], agentOptsIn);
      expect(pinned.change.tools.map((tool) => tool.name)).toContain("hacker_news");
      // An attach selects the stored packages by plugin name.
      expect(pinned.doc.extensions?.packages).toEqual(["digest-sources-v2"]);
      // Edit Agent saves a plugin row by its extension's name, the name a session selects it by.
      const byExtension = launch(["digest-sources"], agentOptsIn);
      expect(byExtension.change.tools.map((tool) => tool.name)).toContain("hacker_news");
      expect(byExtension.doc.extensions?.packages).toEqual(["digest-sources-v2"]);
    }
  });

  it("gives a sandbox a host-only package only by an Agent's plugin selection or the workspace's opt-in", () => {
    const hostTool = { name: "host_only" } as unknown as ToolRegistration;
    // The package `host-pkg` registers the extension `host-pkg-ext`.
    const pkg = defineExtension({ name: "host-pkg-ext", tools: [hostTool] });
    const packagesOf = (
      runtime: "host" | "sandbox",
      plugins?: string[],
      hostExtensionIds?: string[],
      agentOptsIn = true,
    ) =>
      resolveDurableAgent({
        saved: { id: "agent-1", version: 1, definition: { name: "Agent" } },
        compiled: {
          readOnly: false,
          excluded: [],
          discovery: [],
          mcp: { enabled: true },
          // What the compiler makes of an Agent that names none.
          plugins: plugins ?? [],
          contextFiles: true,
          sessionHistory: true,
          ask: true,
          notify: true,
          subagent: true,
          warnings: [],
        },
        runtime,
        base: [CodingTools],
        loaded: [
          {
            name: "host-pkg",
            extension: pkg,
            // Host only: it acts on the host, outside any VM.
            runtimes: ["host"],
            root: "/tmp/pkg",
            entry: "/tmp/pkg/server.ts",
            extensionIds: ["host-pkg.ext"],
          } as never,
        ],
        ...(hostExtensionIds ? { hostExtensionIds } : {}),
        agentOptsIn,
        enabled: () => true,
        piTools: EVERY_PI_TOOL,
        codemode: Codemode,
        sessions: defineExtension({ name: "oppi.sessions" }),
        spawn: false,
        grant: false,
        notify: defineExtension({ name: "oppi.notify" }),
        notifies: false,
      }).change.tools.map((tool) => tool.name);

    // A bare Agent names no plugin, so it gets none, on the host or in a sandbox that opted in.
    expect(packagesOf("host")).not.toContain("host_only");
    expect(packagesOf("sandbox", undefined, ["host-pkg.ext"])).not.toContain("host_only");
    expect(packagesOf("host", ["host-pkg"])).toContain("host_only");
    // The Agent names the plugin, and an owner's launch opts its sandbox into it.
    expect(packagesOf("sandbox", ["host-pkg"])).toContain("host_only");
    // An Agent a sandbox's model picked (`subagent spawn`) needs the workspace's opt-in.
    expect(packagesOf("sandbox", ["host-pkg"], [], false)).not.toContain("host_only");
    expect(packagesOf("sandbox", ["host-pkg"], ["host-pkg.ext"], false)).toContain("host_only");
    // Named by its extension's name, as Edit Agent saves it, the owner's launch opts in the same.
    expect(packagesOf("sandbox", ["host-pkg-ext"])).toContain("host_only");
    // A named plugin list is exact: the workspace's opt-in does not add a package to it.
    expect(packagesOf("sandbox", [], ["host-pkg.ext"])).not.toContain("host_only");
  });

  it("caps a narrowed child at its parent's Pi tools, so an attach with the Pi Tools setting cannot add one back", () => {
    // The parent offers no bash (its own Agent excluded it); the child spawns with another Agent.
    const parentTools = ["read", "edit", "write"];
    const { change, doc } = resolveDurableAgent({
      saved: { id: "agent-b", version: 1, definition: { name: "B" } },
      narrow: { parentTools, excludeTools: ["write"] },
      runtime: "host",
      base: [CodingTools, DurableFileTools, Codemode],
      loaded: [],
      classic: { bundled: new Set(), names: new Map() },
      enabled: () => true,
      piTools: new Set(parentTools),
      codemode: Codemode,
      sessions: defineExtension({ name: "oppi.sessions" }),
      spawn: false,
      grant: false,
      notify: defineExtension({ name: "oppi.notify" }),
      notifies: false,
    });
    expect(change.tools.map((tool) => tool.name).sort()).toEqual(["edit", "read"]);
    // At attach, the server's Pi Tools setting enables every Pi tool; the policy still says no.
    for (const absent of ["bash", "write", "grep", "codemode"])
      expect(toolAllowed(doc.tools, absent, EVERY_PI_TOOL), absent).toBe(false);
  });

  it("stores the narrowed list as the tool policy, so a later attach cannot widen it", async () => {
    const { doc, change } = resolveDurableAgent({
      narrow: { parentTools: ["read", "bash", "ask"], readOnly: true },
      runtime: "sandbox",
      base: [CodingTools, DurableFileTools, DurableAsk],
      loaded: [],
      classic: { bundled: new Set(), names: new Map() },
      enabled: () => true,
      piTools: EVERY_PI_TOOL,
      codemode: Codemode,
      sessions: defineExtension({ name: "oppi.sessions" }),
      spawn: false,
      grant: false,
      notify: defineExtension({ name: "oppi.notify" }),
      notifies: false,
    });
    expect(change.tools.map((tool) => tool.name).sort()).toEqual(["bash", "read"]);
    expect(doc.tools).toEqual({ allowed: ["read", "bash"] });
  });

  it("opens MCP for noTools builtin and for an allow list under noTools all, not for all alone", async () => {
    const open = (policy: Policy) => openMcp(policy);

    expect(await open({ noTools: "all" })).toBeUndefined();
    for (const policy of [
      { noTools: "builtin" },
      { noTools: "all", allowed: ["mcp__echo__ping"] },
    ] as const) {
      const mcp = await open(policy);
      expect(mcp, JSON.stringify(policy)).toBeDefined();
      await mcp?.close();
    }
  });

  it("keeps MCP reachable for a --tools -bash session, as a classic session does", async () => {
    // `-bash` edits the session's Pi tools; it is no allow list, so it hides no MCP tool. Classic
    // hands Pi the same list, whose `allowedToolNames` is undefined in exactly this case.
    const policy: Policy = { allowed: ["-bash"] };
    expect(effectiveAllowedTools(policy)).toBeUndefined();
    const piTools: ReadonlySet<string> = new Set(["read", "bash", "codemode", "tool_search"]);
    const agent = { tools: [] as string[] };
    const mcp = await openMcp(policy, piTools, {
      // A direct server, whose tools are offered to the model, and a codemode one.
      echo: { command: process.execPath, args: [ECHO_SERVER], exposure: "direct" },
      docs: { command: process.execPath, args: [ECHO_SERVER], exposure: "codemode" },
    });
    expect(mcp).toBeDefined();
    try {
      mcp!.attach({
        id: "c1",
        commit: async (run: (tx: unknown) => Promise<unknown>) =>
          run({ doc: async () => ({ tools: agent.tools, modelTools: [] }) }),
        agent: async () => ({ tools: agent.tools.map((name) => ({ name })) }),
      } as never);
      await mcp!.waitForStartup(10_000);
      await mcp!.beforePrompt();
      // The direct tool and codemode, which the Pi selection still has; beside codemode, scripts
      // find tools with `api()`, so there is no `tool_search`.
      expect(agent.tools).toContain("mcp__echo__echo");
      expect(agent.tools).toContain("codemode");
      expect(agent.tools).not.toContain("tool_search");
    } finally {
      await mcp!.close();
    }
  }, 30_000);

  it("allows nothing for a tool list Pi refuses, since a stored session cannot report it", () => {
    // Launch refuses either list (the session-create route asks Pi's `getToolListError` first);
    // a session stored before that check still has to read as a list nobody can use.
    for (const allowed of [["read", "+bash"], ["+mcp__*"], ["-*"]]) {
      expect(effectiveAllowedTools({ allowed }), JSON.stringify(allowed)).toEqual([]);
      for (const name of ["read", "bash", "mcp__gmail__search"])
        expect(toolAllowed({ allowed }, name, EVERY_PI_TOOL), `${name} ${allowed}`).toBe(false);
    }
  });
});
