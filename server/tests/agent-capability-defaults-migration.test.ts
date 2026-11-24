import { describe, expect, it } from "vitest";

import {
  agentCapabilityDefaults,
  withExplicitCapabilities,
} from "../src/agent-capability-defaults-migration.js";
import type { ServerExtensionSummary } from "../src/server-resource-service.js";

// When a bare Agent became plain Pi, every stored Agent got what omission gave it written in, so
// none loses anything.

function row(
  name: string,
  options: {
    source?: "built-in" | "owner";
    state?: "on" | "off";
    tools?: string[];
    required?: boolean;
    selectable?: boolean;
    classic?: boolean;
  } = {},
): ServerExtensionSummary {
  return {
    id: `extension_${name}`,
    name,
    kind: options.source === "built-in" ? "builtIn" : "directory",
    provenance: { kind: "piAgent", label: "~/.pi/agent/extensions" },
    state: options.state ?? "on",
    warnings: [],
    isRemovable: false,
    kinds:
      options.classic === false || options.source === "built-in"
        ? ["plugin"]
        : ["plugin", "pi-extension"],
    source: options.source ?? "owner",
    plugin: {
      required: options.required ?? false,
      enabled: (options.state ?? "on") === "on",
      runtimes: ["host"],
      tools: options.tools ?? [`${name}_tool`],
      hooks: [],
      sections: [],
      wraps: [],
      tasks: [],
      kept: false,
    },
    ...(options.selectable === false ? {} : { agentSelectable: true }),
  };
}

const defaults = agentCapabilityDefaults(
  [
    row("oppi-file-tools", { source: "built-in", required: true }),
    row("ask", { source: "built-in" }),
    row("background-jobs", { source: "built-in" }),
    // The owner's link of the built-in is the built-in.
    row("background-jobs"),
    row("oppi-sql-explorer", { source: "built-in" }),
    row("oppi-godot", { source: "built-in", state: "off" }),
    row("oppi-control", { source: "built-in" }),
    row("webtools"),
    row("drafts", { state: "off" }),
    row("durable-only", { classic: false, selectable: false }),
    // A hook with no tools, as a permission gate is: still what the Agent had.
    row("permission-gate", { tools: [] }),
    // A classic extension with no plugin: only a classic session loads it.
    {
      ...row("status-bar", { tools: [] }),
      kinds: ["pi-extension"],
      plugin: undefined,
    },
    // A project's own extension is that project's.
    { ...row("project-tool"), source: "project" },
  ],
  ["gmail", "xcode"],
);

describe("the rewrite to explicit capabilities", () => {
  it("counts every plugin that is on, background jobs and hooks included, without a switch's package or the core", () => {
    expect(defaults).toEqual({
      builtIns: ["background-jobs", "oppi-sql-explorer"],
      plugins: [
        "background-jobs",
        "oppi-sql-explorer",
        "permission-gate",
        "status-bar",
        "webtools",
      ],
      durablePlugins: [
        "background-jobs",
        "durable-only",
        "oppi-sql-explorer",
        "permission-gate",
        "webtools",
      ],
      mcpServers: ["gmail", "xcode"],
    });
  });

  it("writes in what a bare Agent had, background jobs included, and the durable plugins for a durable-only one", () => {
    expect(withExplicitCapabilities({ name: "Scout" }, defaults)).toEqual({
      name: "Scout",
      capabilities: {
        ask: true,
        notify: true,
        subagent: true,
        plugins: [
          "background-jobs",
          "oppi-sql-explorer",
          "permission-gate",
          "status-bar",
          "webtools",
        ],
        mcp: { gmail: "all", xcode: "all" },
      },
      context: { sessionHistory: true },
    });
    expect(
      withExplicitCapabilities(
        { name: "Gemini", launchConstraints: { requiredEngine: "durable" } },
        defaults,
      ),
    ).toEqual({
      name: "Gemini",
      launchConstraints: { requiredEngine: "durable" },
      capabilities: {
        ask: true,
        notify: true,
        subagent: true,
        plugins: [
          "background-jobs",
          "durable-only",
          "oppi-sql-explorer",
          "permission-gate",
          "webtools",
        ],
        mcp: { gmail: "all", xcode: "all" },
      },
      context: { sessionHistory: true },
    });
  });

  it("keeps every stated value and adds the built-ins an Agent that can edit files had", () => {
    expect(
      withExplicitCapabilities(
        {
          name: "Elena",
          capabilities: { notify: false, plugins: ["webtools", "background-jobs"], mcp: {} },
          context: { sessionHistory: false },
        },
        defaults,
      ),
    ).toEqual({
      name: "Elena",
      capabilities: {
        notify: false,
        ask: true,
        subagent: true,
        plugins: ["webtools", "background-jobs", "oppi-sql-explorer"],
        mcp: {},
      },
      context: { sessionHistory: false },
    });
  });

  it("leaves a read-only Agent's plugins as it named them, and a complete one untouched", () => {
    const reviewer = {
      name: "Reviewer",
      capabilities: {
        tools: ["read", "bash"],
        ask: false,
        notify: false,
        subagent: false,
        plugins: ["background-jobs"],
        mcp: {},
      },
      context: { sessionHistory: false },
    };
    expect(withExplicitCapabilities(reviewer, defaults)).toBeUndefined();
  });
});
