import { describe, expect, it } from "vitest";

import { createEventBus } from "@earendil-works/pi-coding-agent";

import { DURABLE_MCP_EXTENSION_PREFIX } from "../src/durable-mcp-extension.js";
import {
  addendumParts,
  classicPromptSections,
  declareProviderPromptReporter,
  dropProviderPromptSource,
  durablePromptSections,
  EXTENSION_PROVIDER_PROMPT_CHANNEL,
  parseProviderPromptReporter,
  promptSectionSnapshots,
  promptSectionText,
  providerPromptRows,
  providerPromptSections,
  providerPromptSource,
  trackProviderPromptReporters,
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
      project_context: "<project_context>\nfiles\n</project_context>",
      skills: "<skills>\nlist\n</skills>",
      oppi_append: "Answer in haiku.\n\nGuide text",
      "background-jobs": "<background-jobs>\nproc\n</background-jobs>",
      codemode: "<codemode>\ntools\n</codemode>",
      notebook: "<notebook>\nindex\n</notebook>",
      mcp_servers: "<mcp_servers>\nservers\n</mcp_servers>",
      instructions: "<instructions>\nWorking directory: /work\n</instructions>",
    };
    const rows = durablePromptSections({
      sections,
      extensions,
      appends: [
        { part: "workspace", text: "Answer in haiku." },
        { part: "output-guide", text: "Guide text" },
      ],
      addendum: [],
      agentName: "Worker",
    });
    expect(rows.map(({ key, source }) => ({ key, source }))).toEqual([
      { key: "project_context", source: { kind: "agents", name: "" } },
      { key: "skills", source: { kind: "skills", name: "" } },
      { key: "oppi_append/workspace", source: { kind: "workspace", name: "" } },
      { key: "oppi_append/output-guide", source: { kind: "oppi", name: "Mobile Output Guide" } },
      { key: "background-jobs", source: { kind: "plugin", name: "oppi.background-jobs" } },
      { key: "codemode", source: { kind: "pi", name: "codemode" } },
      { key: "notebook", source: { kind: "plugin", name: "notebook" } },
      { key: "mcp_servers", source: { kind: "mcp", name: "" } },
      { key: "instructions", source: { kind: "pi", name: "" } },
    ]);
    // Each row is sized by the text it reads; Oppi's appends by their own part.
    for (const row of rows) expect(row.chars).toBe(promptSectionText(rows, row.key).text.length);
    expect(promptSectionText(rows, "oppi_append/workspace").text).toBe("Answer in haiku.");
    expect(promptSectionText(rows, "codemode").text).toBe(sections.codemode);
  });

  it("keeps Oppi's appends whole when the sent section no longer matches the current settings", () => {
    const rows = durablePromptSections({
      sections: { oppi_append: "Old workspace prompt\n\nGuide text" },
      extensions,
      appends: [
        { part: "workspace", text: "New workspace prompt" },
        { part: "output-guide", text: "Guide text" },
      ],
      addendum: [],
    });
    expect(promptSectionSnapshots(rows)).toEqual([
      { key: "oppi_append", chars: 32, source: { kind: "oppi", name: "" } },
    ]);
    expect(promptSectionText(rows, "oppi_append").text).toBe("Old workspace prompt\n\nGuide text");
  });

  it("attributes the base prompt to Pi, or to a replacing Agent, the addendum to APPEND_SYSTEM.md then the Agent, and the working directory to Pi", () => {
    const instructions = "<instructions>\nWorking directory: /work\n</instructions>";
    const baseSections = {
      preamble: "You are a coding assistant.",
      tools: "<tools>\n- read\n</tools>",
      rules: "<rules>\n- Be concise\n</rules>",
      docs: "<docs>\nPi docs\n</docs>",
      addendum: "<addendum>\nGlobal append\n\nBe terse.\n</addendum>",
      instructions,
    };
    const both = addendumParts({
      base: ["Global append"],
      oppi: [],
      agent: { name: "Worker", text: "Be terse." },
    });
    const plain = durablePromptSections({
      sections: baseSections,
      extensions,
      appends: [],
      addendum: both,
      agentName: "Worker",
    });
    expect(plain.map(({ key, source }) => ({ key, source }))).toEqual([
      { key: "preamble", source: { kind: "pi", name: "" } },
      { key: "tools", source: { kind: "pi", name: "" } },
      { key: "rules", source: { kind: "pi", name: "" } },
      { key: "docs", source: { kind: "pi", name: "" } },
      { key: "addendum/APPEND_SYSTEM.md", source: { kind: "pi", name: "APPEND_SYSTEM.md" } },
      { key: "addendum/agent", source: { kind: "agent", name: "Worker" } },
      { key: "instructions", source: { kind: "pi", name: "" } },
    ]);
    expect(plain.map((row) => row.text).join("\n\n")).toBe(
      Object.values(baseSections).join("\n\n"),
    );

    // An Agent that appends nothing: the addendum is all APPEND_SYSTEM.md.
    const globalOnly = durablePromptSections({
      sections: { addendum: "<addendum>\nGlobal append\n</addendum>" },
      extensions,
      appends: [],
      addendum: addendumParts({ base: ["Global append"], oppi: [] }),
      agentName: "Worker",
    });
    expect(promptSectionSnapshots(globalOnly)).toEqual([
      {
        key: "addendum/APPEND_SYSTEM.md",
        chars: "<addendum>\nGlobal append\n</addendum>".length,
        source: { kind: "pi", name: "APPEND_SYSTEM.md" },
      },
    ]);

    // Sent before APPEND_SYSTEM.md changed: one row, the Agent's when it appends text.
    const stale = { addendum: "<addendum>\nOld global append\n\nBe terse.\n</addendum>" };
    const whole = (addendum: Parameters<typeof durablePromptSections>[0]["addendum"]) =>
      promptSectionSnapshots(
        durablePromptSections({ sections: stale, extensions, appends: [], addendum }),
      ).map(({ key, source }) => ({ key, source }));
    expect(whole(both)).toEqual([{ key: "addendum", source: { kind: "agent", name: "Worker" } }]);
    expect(whole([])).toEqual([
      { key: "addendum", source: { kind: "pi", name: "APPEND_SYSTEM.md" } },
    ]);

    const replaced = durablePromptSections({
      sections: { preamble: "Agent prompt", instructions },
      extensions,
      appends: [],
      addendum: [],
      agentName: "Reviewer",
      replacePrompt: true,
    });
    expect(replaced.map(({ key, source }) => ({ key, source }))).toEqual([
      { key: "preamble", source: { kind: "agent", name: "Reviewer" } },
      { key: "instructions", source: { kind: "pi", name: "" } },
    ]);
  });
});

describe("classic prompt sections", () => {
  const sections = {
    preamble: "You are a coding assistant.",
    tools: "<tools>\n- read\n</tools>",
    addendum: "<addendum>\nGlobal append\n\nBe terse.\n\nAnswer in haiku.\n</addendum>",
    cwd: "<cwd>\n/work\n</cwd>",
  };
  const text = Object.values(sections).join("\n\n");
  const appends = addendumParts({
    base: ["Global append"],
    oppi: [{ part: "workspace", text: "Answer in haiku." }],
    agent: { name: "Reviewer", text: "Be terse." },
  });

  it("splits the addendum into Pi's, the Agent's, and the workspace's appends, which join back to the prompt", () => {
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
      { key: "addendum/agent", chars: 9, source: { kind: "agent", name: "Reviewer" } },
      {
        key: "addendum/workspace",
        chars: "Answer in haiku.\n</addendum>".length,
        source: { kind: "workspace", name: "" },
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

describe("a provider an extension streams itself", () => {
  /** A runtime with `streamSimple` registered for the ids a test names, as an extension does. */
  const models = {
    getRegisteredProviderConfig: (provider: string) =>
      provider.startsWith("rewritten") ? { streamSimple: () => undefined as never } : undefined,
  } as never;

  it("marks a rewritten prompt with no report as not reported, naming the extension", () => {
    const rows = providerPromptSections({
      models,
      provider: "rewritten-undeclared",
      sessionId: "s1",
    });
    expect(promptSectionSnapshots(rows.sections)).toEqual([
      { key: "provider-overlay", source: { kind: "provider", name: "rewritten-undeclared" } },
    ]);
    expect(rows.replacesPrompt).toBe(false);
    // Nothing is recorded to read, so the row opens nothing.
    expect(() => promptSectionText(rows.sections, "provider-overlay")).toThrow(/no section/);
    // A provider no extension streams is no row at all.
    expect(
      providerPromptSections({ models, provider: "openai", sessionId: "s1" }).sections,
    ).toEqual([]);
  });

  it("keeps the declaration an extension emits as it loads, naming it before its first request", () => {
    const bus = createEventBus();
    trackProviderPromptReporters(bus);
    bus.emit(EXTENSION_PROVIDER_PROMPT_CHANNEL, {
      providerId: "rewritten-early",
      name: "Anthropic (Trenchcoat)",
      sections: () => null,
    });
    expect(
      providerPromptSections({ models, provider: "rewritten-early", sessionId: "s2" }).sections,
    ).toEqual([
      { key: "provider-overlay", source: { kind: "provider", name: "Anthropic (Trenchcoat)" } },
    ]);
  });

  it("lists the sections the extension reports, in wire order, and they are the whole prompt", () => {
    const sent = new Map<
      string,
      readonly { key: string; group?: string; source?: string; text: string }[]
    >();
    const reporter = parseProviderPromptReporter({
      providerId: "rewritten-tiers",
      name: "Anthropic (Trenchcoat)",
      sections: (sessionId: string | undefined) => sent.get(sessionId ?? ""),
    });
    expect(reporter).toBeDefined();
    declareProviderPromptReporter(reporter!);

    sent.set("s3", [
      { key: "base", source: "OMP base", text: "You are Claude Code." },
      // The AGENTS files group adds this part of the prompt, so the panel lists it there.
      { key: "agents", group: "agents", source: "AGENTS", text: "Project notes." },
      // A section that names no source is the extension's own, and no group is the base prompt.
      { key: "runtime", text: "Working directory: /w" },
    ]);
    const reported = providerPromptSections({
      models,
      provider: "rewritten-tiers",
      sessionId: "s3",
    });
    expect(reported.replacesPrompt).toBe(true);
    expect(promptSectionSnapshots(reported.sections)).toEqual([
      {
        key: "base",
        chars: 20,
        group: "base",
        source: { kind: "provider", name: "OMP base" },
      },
      {
        key: "agents",
        chars: 14,
        group: "agents",
        source: { kind: "provider", name: "AGENTS" },
      },
      {
        key: "runtime",
        chars: 21,
        group: "base",
        source: { kind: "provider", name: "Anthropic (Trenchcoat)" },
      },
    ]);
    // Its rows are the prompt, so their characters are what the window card's split counts.
    expect(reported.chars).toBe(20 + 14 + 21);
    expect(
      providerPromptSections({ models, provider: "rewritten-tiers", sessionId: "s4" }).chars,
    ).toBeUndefined();
    expect(promptSectionText(reported.sections, "agents").text).toBe("Project notes.");
    // The reported rows are the prompt the model got, so Pi's are not listed beside them.
    const built = classicPromptSections({
      sections: { preamble: "Pi's prompt" },
      text: "Pi's prompt",
      recorded: undefined,
      preamble: { kind: "pi", name: "" },
      appends: [],
    });
    expect(providerPromptRows(built, reported).map((row) => row.key)).toEqual([
      "base",
      "agents",
      "runtime",
    ]);
    // Another session of the same provider has sent nothing yet: Pi's rows stay, one row says so.
    const waiting = providerPromptSections({
      models,
      provider: "rewritten-tiers",
      sessionId: "s4",
    });
    expect(providerPromptRows(built, waiting).map((row) => row.key)).toEqual([
      "preamble",
      "provider-overlay",
    ]);
  });

  it("keeps one extension's declaration per session, so two sessions of it each read their own", () => {
    // One extension, loaded in two classic sessions: same name, same provider, two loads.
    const rows = new Map<string, string>([
      ["session-a", "Rows for A."],
      ["session-b", "Rows for B."],
    ]);
    const declareFor = (sourceId: string) =>
      declareProviderPromptReporter(
        {
          providerId: "rewritten-two-sessions",
          name: "Tiers",
          // A load's stream code only answers for the session it streams.
          sections: (sessionId) =>
            sourceId === `load-${sessionId ?? ""}`
              ? [{ key: "base", text: rows.get(sessionId ?? "") ?? "" }]
              : undefined,
        },
        providerPromptSource(sourceId),
      );
    declareFor("load-session-a");
    declareFor("load-session-b");

    expect(
      promptSectionText(
        providerPromptSections({
          models,
          provider: "rewritten-two-sessions",
          sessionId: "session-a",
        }).sections,
        "base",
      ).text,
    ).toBe("Rows for A.");
    expect(
      promptSectionText(
        providerPromptSections({
          models,
          provider: "rewritten-two-sessions",
          sessionId: "session-b",
        }).sections,
        "base",
      ).text,
    ).toBe("Rows for B.");
    // A session neither load streams has one not-reported row, named by the provider because two
    // declarations exist and Oppi cannot tell which one streams it.
    expect(
      providerPromptSections({ models, provider: "rewritten-two-sessions", sessionId: "session-c" })
        .sections,
    ).toEqual([
      { key: "provider-overlay", source: { kind: "provider", name: "rewritten-two-sessions" } },
    ]);
  });

  it("replaces a load's own declaration when it reloads, and forgets one whose load is gone", () => {
    const source = providerPromptSource("load-reloading");
    const declare = (key: string, text: string): void =>
      declareProviderPromptReporter(
        {
          providerId: "rewritten-reload",
          name: "Tiers",
          // This load streams s9 only, so any other session is still waiting for its first request.
          sections: (sessionId) => (sessionId === "s9" ? [{ key, text }] : undefined),
        },
        source,
      );
    declare("before", "The first load's rows.");
    declare("after", "The reloaded rows.");
    // One declaration: the reload replaced its own load's, and a session that has not sent yet is
    // named by the extension.
    expect(
      providerPromptSections({
        models,
        provider: "rewritten-reload",
        sessionId: "s9",
      }).sections.map((row) => row.key),
    ).toEqual(["after"]);
    expect(
      providerPromptSections({ models, provider: "rewritten-reload", sessionId: "s8" }).sections,
    ).toEqual([{ key: "provider-overlay", source: { kind: "provider", name: "Tiers" } }]);

    dropProviderPromptSource(source);
    expect(
      providerPromptSections({ models, provider: "rewritten-reload", sessionId: "s9" }).sections,
    ).toEqual([
      { key: "provider-overlay", source: { kind: "provider", name: "rewritten-reload" } },
    ]);
  });

  it("shows the not-reported row when a report cannot be read", () => {
    const source = providerPromptSource("load-broken");
    declareProviderPromptReporter(
      {
        providerId: "rewritten-broken",
        name: "Broken",
        sections: () => {
          throw new Error("no");
        },
      },
      source,
    );
    expect(
      providerPromptSections({ models, provider: "rewritten-broken", sessionId: "s5" }).sections,
    ).toEqual([{ key: "provider-overlay", source: { kind: "provider", name: "Broken" } }]);
    // A shape Oppi cannot place is no report either: a repeated key would list one section twice,
    // and a group the panel has no home for would silently file it under the base prompt.
    for (const rows of [
      [{ key: "again" }, { key: "again", text: "twice" }],
      [{ key: "again", group: "mcp", text: "no such group" }],
    ]) {
      declareProviderPromptReporter(
        { providerId: "rewritten-broken", name: "Broken", sections: () => rows as never },
        source,
      );
      expect(
        providerPromptSections({ models, provider: "rewritten-broken", sessionId: "s5" }).sections,
      ).toEqual([{ key: "provider-overlay", source: { kind: "provider", name: "Broken" } }]);
    }
  });
});
