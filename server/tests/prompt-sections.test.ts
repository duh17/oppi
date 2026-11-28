import { describe, expect, it } from "vitest";

import { DURABLE_MCP_EXTENSION_PREFIX } from "../src/durable-mcp.js";
import {
  classicAppendParts,
  classicPromptSections,
  durablePromptSections,
  promptSectionSnapshots,
  promptSectionText,
  providerOverlay,
} from "../src/prompt-sections.js";

describe("durable prompt sections", () => {
  const extensions = [
    { name: "oppi.background-jobs", sections: [{ key: "background-jobs" }] },
    { name: "codemode", sections: [{ key: "codemode" }] },
    { name: `${DURABLE_MCP_EXTENSION_PREFIX}s1`, sections: [{ key: "mcp_servers" }] },
    { name: "notebook", sections: [{ key: "notebook" }, { key: "notebook-todo-guidelines" }] },
  ];

  it("keeps prompt order and attributes each key to what controls it", () => {
    const sections = {
      "background-jobs": "<background-jobs>\nproc\n</background-jobs>",
      oppi_append: "Answer in haiku.\n\nGuide text",
      project_context: "<project_context>\nfiles\n</project_context>",
      skills: "<skills>\nlist\n</skills>",
      codemode: "<codemode>\ntools\n</codemode>",
      notebook: "<notebook>\nindex\n</notebook>",
      mcp_servers: "<mcp_servers>\nservers\n</mcp_servers>",
      instructions: "Base prompt",
    };
    const rows = durablePromptSections({
      sections,
      extensions,
      appends: [
        { part: "workspace", text: "Answer in haiku." },
        { part: "output-guide", text: "Guide text" },
      ],
      agentName: "Worker",
    });
    expect(rows.map(({ key, source }) => ({ key, source }))).toEqual([
      { key: "background-jobs", source: { kind: "plugin", name: "oppi.background-jobs" } },
      { key: "oppi_append/workspace", source: { kind: "workspace", name: "" } },
      { key: "oppi_append/output-guide", source: { kind: "oppi", name: "Mobile Output Guide" } },
      { key: "project_context", source: { kind: "agents", name: "" } },
      { key: "skills", source: { kind: "skills", name: "" } },
      { key: "codemode", source: { kind: "pi", name: "codemode" } },
      { key: "notebook", source: { kind: "plugin", name: "notebook" } },
      { key: "mcp_servers", source: { kind: "mcp", name: "" } },
      { key: "instructions", source: { kind: "agent", name: "Worker" } },
    ]);
    // Each row is sized by the text it reads; Oppi's appends by their own part.
    for (const row of rows) expect(row.chars).toBe(promptSectionText(rows, row.key).text.length);
    expect(promptSectionText(rows, "oppi_append/workspace").text).toBe("Answer in haiku.");
    expect(promptSectionText(rows, "codemode").text).toBe(sections.codemode);
    // A session without an Agent got Pi's base prompt, not a default Agent's.
    const plain = durablePromptSections({
      sections: { instructions: "Base prompt" },
      extensions,
      appends: [],
    });
    expect(plain[0]?.source).toEqual({ kind: "pi", name: "" });
  });

  it("keeps Oppi's appends whole when the sent section no longer matches the current settings", () => {
    const rows = durablePromptSections({
      sections: { oppi_append: "Old workspace prompt\n\nGuide text" },
      extensions,
      appends: [
        { part: "workspace", text: "New workspace prompt" },
        { part: "output-guide", text: "Guide text" },
      ],
    });
    expect(promptSectionSnapshots(rows)).toEqual([
      { key: "oppi_append", chars: 32, source: { kind: "oppi", name: "" } },
    ]);
    expect(promptSectionText(rows, "oppi_append").text).toBe("Old workspace prompt\n\nGuide text");
  });
});

describe("classic prompt sections", () => {
  const sections = {
    preamble: "You are a coding assistant.",
    tools: "<tools>\n- read\n</tools>",
    addendum: "<addendum>\nGlobal append\n\nAnswer in haiku.\n\nBe terse.\n</addendum>",
    cwd: "<cwd>\n/work\n</cwd>",
  };
  const text = Object.values(sections).join("\n\n");
  const appends = classicAppendParts({
    base: ["Global append"],
    oppi: [{ part: "workspace", text: "Answer in haiku." }],
    agent: { name: "Reviewer", text: "Be terse." },
  });

  it("splits the addendum into Pi's, the workspace's and the Agent's appends, which join back to the prompt", () => {
    const rows = classicPromptSections({
      sections,
      text,
      recorded: text,
      preamble: { kind: "pi", name: "" },
      appends,
    });
    // The first and last append carry the addendum's tag lines.
    expect(promptSectionSnapshots(rows)).toEqual([
      { key: "preamble", chars: 27, source: { kind: "pi", name: "" } },
      { key: "tools", chars: 23, source: { kind: "pi", name: "" } },
      {
        key: "addendum/APPEND_SYSTEM.md",
        chars: "<addendum>\nGlobal append".length,
        source: { kind: "pi", name: "APPEND_SYSTEM.md" },
      },
      { key: "addendum/workspace", chars: 16, source: { kind: "workspace", name: "" } },
      {
        key: "addendum/agent",
        chars: "Be terse.\n</addendum>".length,
        source: { kind: "agent", name: "Reviewer" },
      },
      { key: "cwd", chars: 18, source: { kind: "pi", name: "" } },
    ]);
    // Whole prompt joins the rows' texts with blank lines: that is the prompt, tags included.
    expect(rows.map((row) => row.text).join("\n\n")).toBe(text);
  });

  it("shows a before_agent_start edit as what it added, and the prompt the model got as its text", () => {
    const recorded = `${text}\n\n<extra>\nAdded by a hook.\n</extra>`;
    const rows = classicPromptSections({
      sections,
      text,
      recorded,
      preamble: { kind: "pi", name: "" },
      appends,
    });
    expect(promptSectionSnapshots(rows).at(-1)).toEqual({
      key: "before_agent_start",
      chars: recorded.length - text.length,
      source: { kind: "extensions", name: "" },
    });
    expect(promptSectionText(rows, "before_agent_start").text).toBe(recorded);
    // An edit that cuts the prompt reports a negative size.
    const cut = classicPromptSections({
      sections,
      text,
      recorded: "Short.",
      preamble: { kind: "pi", name: "" },
      appends,
    });
    expect(promptSectionSnapshots(cut).at(-1)?.chars).toBe(6 - text.length);
    // Before the first request nothing is recorded, so nothing is attributed to extensions.
    const unsent = classicPromptSections({
      sections,
      text,
      recorded: undefined,
      preamble: { kind: "pi", name: "" },
      appends,
    });
    expect(unsent.some((row) => row.source.kind === "extensions")).toBe(false);
  });
});

describe("provider overlay", () => {
  it("marks a provider an extension streams itself as not recorded, with no size or text", () => {
    const models = {
      getRegisteredProviderConfig: (provider: string) =>
        provider === "anthropic" ? { streamSimple: () => undefined as never } : undefined,
    };
    const rows = providerOverlay(models as never, "anthropic");
    expect(promptSectionSnapshots(rows)).toEqual([
      { key: "provider-overlay", source: { kind: "provider", name: "anthropic" } },
    ]);
    expect(() => promptSectionText(rows, "provider-overlay")).toThrow(/no section/);
    expect(providerOverlay(models as never, "openai")).toEqual([]);
  });
});
