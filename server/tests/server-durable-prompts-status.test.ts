import { execFileSync } from "node:child_process";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it, vi } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import {
  fauxAssistantMessage,
  fauxText,
  fauxToolCall,
  fauxThinking,
  type FauxResponseStep,
} from "@earendil-works/pi-ai/providers/faux";
import { Harness, type ConversationId } from "@earendil-works/pi-durable";
import {
  getCurrentSystemMessage,
  getCurrentSystemPrompt,
} from "@earendil-works/pi-ai/utils/transcript";
import { DurableBackend, DurableNotSupportedError } from "../src/durable-backend.js";
import {
  declareProviderPromptReporter,
  dropProviderPromptSource,
  providerPromptSource,
} from "../src/prompt-sections.js";
import { Storage } from "../src/storage.js";
import { SessionManager } from "../src/sessions.js";
import { DurableHarness, SessionHost } from "../src/durable-harness.js";
import { DURABLE_FAILURE_ENTRY_KIND } from "../src/durable-failure-cards.js";
import { readDurableSessionEntries } from "../src/durable-history.js";
import { DurableBranchesDoc } from "../src/durable-branches.js";
import { shareAvailability } from "../src/session-share.js";
import { queueOrphanedSessionsForRestart } from "../src/session-restart-resume.js";
import type { PromptContextItem, Session } from "../src/types.js";
import { renderPromptContext } from "../src/prompt-context.js";
import type { ProgramStatusSync } from "../src/program-status.js";
import type { ServerTelemetry } from "../src/telemetry/server-telemetry.js";
import { LayoutFiles } from "../src/layout-files.js";
import { DurableClassicEvents, type ClassicFrame } from "../src/durable-classic-events.js";
import { DurableAsk } from "../plugins/ask/server.js";
import { makeTempDir } from "./harness/temp-dir.js";
import {
  TURN_METRICS,
  answer,
  backend,
  compactionSettings,
  createDurableSession,
  fixture,
  installServerDurableHooks,
  managers,
  observe,
  openHarness,
  statusesOf,
} from "./helpers/server-durable-harness.js";

installServerDurableHooks();

describe("server durable managed runtime: prompts, navigation, and program status", () => {
  it("projects a tool-using prompt through the existing pipeline and keeps the client turn id unique", async () => {
    const f = await fixture([
      fauxAssistantMessage(
        [
          fauxThinking("Inspect with a tool"),
          fauxToolCall(
            "write",
            { path: "proof.txt", content: "DURABLE_TOOL_OK" },
            { id: "proof-write" },
          ),
        ],
        { stopReason: "toolUse" },
      ),
      fauxAssistantMessage("DURABLE_FINAL_OK"),
    ]);
    await f.manager.startSession(f.session.id, f.workspace);
    const projection = observe(f.manager, f.session.id);
    const end = projection.next((message) => message.type === "agent_end");
    await f.manager.sendPrompt(f.session.id, "Write proof.txt, then report success", {
      clientTurnId: "apple-turn-1",
    });
    await end;
    expect(readFileSync(join(f.dir, "proof.txt"), "utf8")).toBe("DURABLE_TOOL_OK");
    expect(projection.messages.map((message) => message.type)).toEqual(
      expect.arrayContaining([
        "agent_start",
        "thinking_delta",
        "tool_start",
        "tool_end",
        "text_delta",
        "message_end",
        "agent_end",
      ]),
    );
    expect(projection.messages).toContainEqual(
      expect.objectContaining({
        type: "message_end",
        role: "assistant",
        content: "DURABLE_FINAL_OK",
        entryId: expect.any(String),
      }),
    );
    const count = f.manager.getActiveSession(f.session.id)!.messageCount;
    await f.manager.sendPrompt(f.session.id, "Write proof.txt, then report success", {
      clientTurnId: "apple-turn-1",
    });
    expect(f.manager.getActiveSession(f.session.id)!.messageCount).toBe(count);
    const history = (await f.manager.runCommand(f.session.id, { type: "get_messages" })) as {
      role: string;
    }[];
    expect(history.filter((message) => message.role === "user")).toHaveLength(1);
    expect(f.faux.state.callCount).toBe(2);
    expect(f.storage.getSession(f.session.id)?.serverDurable?.conversationId).toBeGreaterThan(0);
    projection.unsubscribe();
  });

  it("persists model and thinking configuration on the conversation and reports usage", async () => {
    const f = await fixture([fauxAssistantMessage("CONFIG_OK")]);
    await f.manager.startSession(f.session.id, f.workspace);
    expect(
      await f.manager.runCommand(f.session.id, {
        type: "set_model",
        provider: "faux",
        modelId: "faux-1",
      }),
    ).toMatchObject({ success: true, provider: "faux", id: "faux-1" });
    expect(
      await f.manager.runCommand(f.session.id, { type: "set_thinking_level", level: "high" }),
    ).toEqual({ level: "high" });
    const snapshot = await f.manager.runCommand(f.session.id, { type: "get_state" });
    expect(snapshot).toMatchObject({
      model: { provider: "faux", id: "faux-1" },
      thinkingLevel: "high",
      isStreaming: false,
    });
    const projection = observe(f.manager, f.session.id);
    const end = projection.next((message) => message.type === "agent_end");
    await f.manager.sendPrompt(f.session.id, "Report configuration");
    await end;
    const stats = await f.manager.runCommand(f.session.id, { type: "get_session_stats" });
    expect(stats).toMatchObject({
      userMessages: 1,
      assistantMessages: 1,
      totalMessages: expect.any(Number),
      tokens: { total: expect.any(Number) },
      cacheWaste: { missedTokens: 0, missCount: 0 },
      modelBreakdown: [expect.objectContaining({ provider: "faux", model: "faux-1" })],
      contextComposition: {
        piSystemPromptTokens: expect.any(Number),
        agentsTokens: 0,
        agentsFiles: [],
        skillsListingTokens: 0,
        // Offered tools sit under the extension that registers them; the client
        // matches a path-less extension row to its tools by name.
        tools: expect.arrayContaining([
          expect.objectContaining({
            inContext: true,
            source: { kind: "extension", name: DurableAsk.name },
          }),
        ]),
      },
      loadedResources: {
        skills: [],
        extensions: expect.arrayContaining([{ name: DurableAsk.name, path: "" }]),
      },
    });
    const composition = (stats as { contextComposition: { piSystemPromptTokens: number } })
      .contextComposition;
    expect(composition.piSystemPromptTokens).toBeGreaterThan(0);
    projection.unsubscribe();
  });

  it("presents AGENTS files and Skills like an SDK session, expands /skill:, and reloads them", async () => {
    vi.spyOn(shareAvailability, "available").mockReturnValue(true);
    const prompts: string[] = [];
    const users: string[] = [];
    const capture =
      (text: string): FauxResponseStep =>
      (transcript) => {
        prompts.push(getCurrentSystemPrompt(transcript.messages));
        const user = transcript.messages.findLast((message) => message.role === "user");
        users.push(
          typeof user?.content === "string" ? user.content : JSON.stringify(user?.content),
        );
        return fauxAssistantMessage(text);
      };
    const f = await fixture([capture("FIRST"), capture("SECOND")]);
    const skillDir = join(process.env.PI_CODING_AGENT_DIR!, "skills", "release-notes");
    mkdirSync(skillDir, { recursive: true });
    writeFileSync(
      join(skillDir, "SKILL.md"),
      "---\nname: release-notes\ndescription: Write release notes.\n---\nList user-visible changes only.\n",
    );
    writeFileSync(join(f.dir, "AGENTS.md"), "Use tabs.");
    await f.manager.startSession(f.session.id, f.workspace);
    const projection = observe(f.manager, f.session.id);

    let end = projection.next((message) => message.type === "agent_end");
    await f.manager.sendPrompt(f.session.id, "/skill:release-notes for 1.2");
    await end;
    expect(prompts[0]).toContain(
      `<project_context>\nProject-specific instructions and guidelines:\n\n<project_instructions path="${join(f.dir, "AGENTS.md")}">\nUse tabs.\n</project_instructions>\n</project_context>`,
    );
    expect(prompts[0]).toContain("<name>release-notes</name>");
    expect(prompts[0]).toContain(`<location>${join(skillDir, "SKILL.md")}</location>`);
    expect(users[0]).toBe(
      `<skill name="release-notes" location="${join(skillDir, "SKILL.md")}">\nReferences are relative to ${skillDir}.\n\nList user-visible changes only.\n</skill>\n\nfor 1.2`,
    );
    // Only what a durable session runs: no fork, tree, new, resume, templates or extension commands.
    const listed = (await f.manager.runCommand(f.session.id, { type: "get_commands" })) as {
      commands: Array<{ name: string; source: string }>;
    };
    expect(listed.commands.map((command) => command.name).sort()).toEqual([
      "compact",
      "reload",
      "share",
      "skill:release-notes",
    ]);
    expect(listed.commands).toContainEqual(
      expect.objectContaining({ name: "skill:release-notes", source: "skill" }),
    );
    expect(await f.manager.runCommand(f.session.id, { type: "get_session_stats" })).toMatchObject({
      contextComposition: {
        agentsFiles: [{ path: join(f.dir, "AGENTS.md"), chars: "Use tabs.".length }],
        skillsListingTokens: expect.any(Number),
      },
      loadedResources: {
        skills: [{ name: "release-notes", description: "Write release notes.", path: skillDir }],
      },
    });

    // Reload replaces the stored sections; the next request sends the new context.
    writeFileSync(join(f.dir, "AGENTS.md"), "Use spaces.");
    await f.manager.runCommand(f.session.id, { type: "reload" });
    end = projection.next((message) => message.type === "agent_end");
    await f.manager.sendPrompt(f.session.id, "Again");
    await end;
    expect(prompts[1]).toContain("Use spaces.");
    expect(prompts[1]).not.toContain("Use tabs.");
    projection.unsubscribe();
  });

  it("shows each durable session the rows its own provider reports, not another session's", async () => {
    const f = await fixture([fauxAssistantMessage("A"), fauxAssistantMessage("B")]);
    // A provider an extension streams itself, as the tiering extension does for Anthropic: the
    // durable sessions reach it through the server's shared runtime, so the registration and the
    // report are the same shape they have in a live server.
    const stream = f.faux.provider.streamSimple;
    f.models.registerProvider("tiers", {
      name: "Tiers",
      api: f.faux.api as never,
      baseUrl: "https://tiers.example.invalid",
      apiKey: "test-only-tiers-credential",
      models: [
        {
          id: "tier-model",
          name: "Tier Model",
          reasoning: false,
          input: ["text"],
          cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
          contextWindow: 200_000,
          maxTokens: 8_000,
        },
      ],
      streamSimple: (model, transcript, options) => stream(model, transcript, options),
    });
    const source = providerPromptSource("durable-two-sessions");
    declareProviderPromptReporter(
      {
        providerId: "tiers",
        name: "Tiers",
        // One report per provider identity, which is what the stream code sees as `sessionId`.
        sections: (sessionId) =>
          sessionId === undefined
            ? undefined
            : [{ key: "base", source: "Base prompt", text: `Prompt of ${sessionId}.` }],
      },
      source,
    );
    f.session.model = "tiers/tier-model";
    f.storage.saveSession(f.session);
    const second = createDurableSession(f.storage, "Durable proof two");
    second.model = "tiers/tier-model";
    second.workspaceId = f.workspace.id;
    f.storage.saveSession(second);
    try {
      const rows = async (sessionId: string) => {
        const stats = (await f.manager.runCommand(sessionId, {
          type: "get_session_stats",
        })) as {
          contextComposition: {
            piSystemPromptChars: number;
            promptSections: Array<{ key: string; chars?: number; group?: string; source: object }>;
          };
        };
        const text = (
          (await f.manager.runCommand(sessionId, { type: "get_prompt_section", key: "base" })) as {
            text: string;
          }
        ).text;
        return { ...stats.contextComposition, text };
      };

      for (const session of [f.session, second]) {
        await f.manager.startSession(session.id, f.workspace);
        const projection = observe(f.manager, session.id);
        const end = projection.next((message) => message.type === "agent_end");
        await f.manager.sendPrompt(session.id, "Hello");
        await end;
        projection.unsubscribe();
      }

      const first = await rows(f.session.id);
      const other = await rows(second.id);
      for (const report of [first, other]) {
        expect(report.promptSections).toEqual([
          {
            key: "base",
            chars: report.text.length,
            group: "base",
            source: { kind: "provider", name: "Base prompt" },
          },
        ]);
        // The window's split counts the prompt the model got, which here is only the report.
        expect(report.piSystemPromptChars).toBe(report.text.length);
      }
      expect(first.text).toMatch(/^Prompt of \S+\.$/);
      expect(other.text).toMatch(/^Prompt of \S+\.$/);
      // Two sessions of one provider: each reads the report its own request produced.
      expect(first.text).not.toBe(other.text);
    } finally {
      dropProviderPromptSource(source);
    }
  });

  it("lists the prompt the model got section by section, with each one's source and text", async () => {
    let sent: Record<string, string | null> = {};
    const f = await fixture([
      (transcript) => {
        sent = getCurrentSystemMessage(transcript.messages)?.sections ?? {};
        return fauxAssistantMessage("SECTIONS");
      },
    ]);
    writeFileSync(join(f.dir, "AGENTS.md"), "Use tabs.");
    await f.manager.startSession(f.session.id, {
      ...f.workspace,
      systemPrompt: "Answer in haiku.",
    });
    const projection = observe(f.manager, f.session.id);
    const end = projection.next((message) => message.type === "agent_end");
    await f.manager.sendPrompt(f.session.id, "Hello");
    await end;
    projection.unsubscribe();

    const stats = (await f.manager.runCommand(f.session.id, { type: "get_session_stats" })) as {
      contextComposition: {
        promptSections: Array<{ key: string; chars?: number; source: object }>;
      };
    };
    const rows = stats.contextComposition.promptSections;
    // Every section the model got, in its order; Oppi's appends one row each.
    expect([...new Set(rows.map((row) => row.key.split("/")[0]))]).toEqual(Object.keys(sent));
    const byKey = new Map(rows.map((row) => [row.key, row]));
    expect(byKey.get("project_context")).toEqual({
      key: "project_context",
      chars: sent.project_context!.length,
      source: { kind: "agents", name: "" },
    });
    expect(byKey.get("oppi_append/workspace")).toEqual({
      key: "oppi_append/workspace",
      chars: sent.oppi_append!.length,
      source: { kind: "workspace", name: "" },
    });
    // No Agent: Pi's base prompt opens the prompt, before Oppi's appends and plugin guidelines,
    // and the working directory closes it.
    expect(rows[0]?.key).toBe("preamble");
    expect(byKey.get("preamble")?.source).toEqual({ kind: "pi", name: "" });
    expect(rows.at(-1)).toEqual({
      key: "instructions",
      chars: sent.instructions!.length,
      source: { kind: "pi", name: "" },
    });
    expect(byKey.get("ask-guidelines")?.source).toEqual({ kind: "plugin", name: DurableAsk.name });
    // The text is read on demand and is exactly what the model got.
    expect(
      await f.manager.runCommand(f.session.id, {
        type: "get_prompt_section",
        key: "project_context",
      }),
    ).toEqual({ key: "project_context", text: sent.project_context });
    expect(
      await f.manager.runCommand(f.session.id, {
        type: "get_prompt_section",
        key: "oppi_append/workspace",
      }),
    ).toEqual({ key: "oppi_append/workspace", text: sent.oppi_append });
    await expect(
      f.manager.runCommand(f.session.id, { type: "get_prompt_section", key: "missing" }),
    ).rejects.toThrow(/no section "missing"/);
  });

  it("stores pane context in the user message the model reads and shows only the typed text", async () => {
    const users: string[] = [];
    const f = await fixture([
      (transcript) => {
        const user = transcript.messages.findLast((message) => message.role === "user");
        users.push(
          typeof user?.content === "string" ? user.content : JSON.stringify(user?.content),
        );
        return fauxAssistantMessage("Renamed.");
      },
    ]);
    const context: PromptContextItem[] = [
      {
        id: "c1",
        source: "file",
        path: "Sources/App.swift",
        startLine: 12,
        endLine: 14,
        quote: "let total = items.count",
        note: "Rename total.",
      },
      {
        id: "c2",
        source: "file",
        path: "docs/field-guide.pdf",
        startPage: 2,
        quote: "Tents go above the tree line.",
        note: "Still true?",
      },
    ];
    await f.manager.startSession(f.session.id, f.workspace);
    const projection = observe(f.manager, f.session.id);
    const end = projection.next((message) => message.type === "agent_end");
    await f.manager.sendPrompt(f.session.id, "Please fix these.", {
      context,
      clientTurnId: "context-turn",
    });
    await end;

    // The model reads the block, then the typed text, in the stored user message.
    expect(users).toEqual([`${renderPromptContext(context)}\n\nPlease fix these.`]);
    // Live and in history, the transcript shows the typed text and each place with its quote
    // and note, never the rendered block.
    expect(
      projection.messages.find(
        (message) => message.type === "message_end" && message.role === "user",
      ),
    ).toMatchObject({ content: "Please fix these.", context });
    const trace = (await f.manager.durableAccess.getServerDurableTrace(f.session.id, "full"))!;
    const user = trace.find((event) => event.type === "user")!;
    expect(user).toMatchObject({ text: "Please fix these.", context });
    expect(JSON.stringify(user)).not.toContain("<pane-context>");

    // A resend of the same turn is the same input; other context under its id is a conflict.
    await expect(
      f.manager.sendPrompt(f.session.id, "Please fix these.", {
        context,
        clientTurnId: "context-turn",
      }),
    ).resolves.toBeUndefined();
    await expect(
      f.manager.sendPrompt(f.session.id, "Please fix these.", {
        context: context.slice(0, 1),
        clientTurnId: "context-turn",
      }),
    ).rejects.toThrow("clientTurnId conflict");
    expect(f.faux.state.callCount).toBe(1);
    projection.unsubscribe();
  });

  it("lists, previews, and branches a message with pane context by its typed text", async () => {
    const f = await fixture([fauxAssistantMessage("FIRST"), fauxAssistantMessage("SECOND")]);
    await f.manager.startSession(f.session.id, f.workspace);
    const ask = async (text: string, context?: PromptContextItem[]) => {
      const observed = observe(f.manager, f.session.id);
      const settled = observed.next((message) => message.type === "agent_settled");
      await f.manager.sendPrompt(f.session.id, text, context ? { context } : undefined);
      await settled;
      observed.unsubscribe();
    };
    await ask("first question");
    await ask("Rename it.", [
      { source: "file", path: "a.ts", startLine: 2, quote: "let x = 1", note: "This one." },
    ]);

    // Fork points: the typed text, never the model-only block.
    const { messages } = (await f.manager.runCommand(f.session.id, {
      type: "get_fork_messages",
    })) as { messages: Array<{ entryId: string; text: string }> };
    expect(messages.map((point) => point.text)).toEqual(["first question", "Rename it."]);

    // The session tree's preview of the same row.
    const tree = (await f.manager.runCommand(f.session.id, {
      type: "get_session_tree",
      filterMode: "no-tools",
    })) as { nodes: Array<{ id: string; textPreview?: string }> };
    expect(tree.nodes.map((node) => node.textPreview)).toEqual([
      "first question",
      "FIRST",
      "Rename it.",
      "SECOND",
    ]);

    // Branching at it gives the composer back the typed text.
    expect(
      await f.manager.runCommand(f.session.id, {
        type: "navigate_tree",
        targetId: messages[1]!.entryId,
      }),
    ).toEqual({ cancelled: false, editorText: "Rename it." });
  });

  it("shows a queued input's pane context in the queue, quotes included, until Stop takes it back", async () => {
    const f = await fixture([fauxAssistantMessage("A long answer that keeps the turn busy.")], {
      slow: true,
    });
    await f.manager.startSession(f.session.id, f.workspace);
    const projection = observe(f.manager, f.session.id);
    const delta = projection.next((message) => message.type === "text_delta");
    await f.manager.sendPrompt(f.session.id, "Stream slowly");
    await delta;
    const context: PromptContextItem[] = [
      { id: "c1", source: "file", path: "a.ts", startLine: 3, quote: "x = 1", note: "Why?" },
    ];
    await f.manager.sendFollowUp(f.session.id, "Then this.", { context, clientTurnId: "q1" });
    expect((await f.manager.getMessageQueue(f.session.id)).followUp).toEqual([
      expect.objectContaining({ message: "Then this.", context }),
    ]);
    expect((await f.manager.takeMessageQueue(f.session.id)).followUp).toEqual([
      expect.objectContaining({ message: "Then this.", context }),
    ]);
    await f.manager.sendAbort(f.session.id);
    projection.unsubscribe();
  });

  it("aborts a stream and queued follow-up using native inbox withdrawal, then remains stopped after reopening", async () => {
    const f = await fixture(
      [fauxAssistantMessage("A long answer that must be interrupted before it finishes.")],
      { slow: true },
    );
    await f.manager.startSession(f.session.id, f.workspace);
    const projection = observe(f.manager, f.session.id);
    const delta = projection.next((message) => message.type === "text_delta");
    await f.manager.sendPrompt(f.session.id, "Stream slowly", { clientTurnId: "stop-turn" });
    await delta;
    await f.manager.sendFollowUp(f.session.id, "Do not run this", { clientTurnId: "queued-turn" });
    expect((await f.manager.getMessageQueue(f.session.id)).followUp).toHaveLength(1);
    const confirmed = projection.next((message) => message.type === "stop_confirmed");
    await f.manager.sendAbort(f.session.id);
    await confirmed;
    // The stop confirms at the run's end, then the run settles the session ready.
    await vi.waitFor(() => expect(statusesOf(projection.messages).at(-1)).toBe("ready"));
    const confirmedAt = projection.messages.findIndex(
      (message) => message.type === "stop_confirmed",
    );
    expect(statusesOf(projection.messages.slice(0, confirmedAt))).not.toContain("ready");
    expect(await f.manager.getMessageQueue(f.session.id)).toMatchObject({
      steering: [],
      followUp: [],
    });
    expect(
      projection.messages.filter((message) => message.type === "queue_state").at(-1),
    ).toMatchObject({ queue: { steering: [], followUp: [] } });
    expect(projection.messages.filter((message) => message.type === "stop_failed")).toHaveLength(0);
    await f.manager.stopSession(f.session.id);
    projection.unsubscribe();
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    const storage = new Storage(f.dir);
    queueOrphanedSessionsForRestart(storage);
    const restarted = new SessionManager(storage);
    managers.push(restarted);
    await restarted.resumeDurableSessions();
    expect(restarted.isActive(f.session.id)).toBe(false);
    expect(storage.getSession(f.session.id)?.status).toBe("stopped");
    expect(f.faux.state.callCount).toBe(1);
    await restarted.startSession(f.session.id, f.workspace);
    await expect(
      restarted.sendPrompt(f.session.id, "Do not run this", { clientTurnId: "queued-turn" }),
    ).resolves.toBeUndefined();
    await expect(
      restarted.sendPrompt(f.session.id, "Changed withdrawn input", {
        clientTurnId: "queued-turn",
      }),
    ).rejects.toThrow("clientTurnId conflict");
    expect((await restarted.getMessageQueue(f.session.id)).followUp).toEqual([]);
    expect(f.faux.state.callCount).toBe(1);
  });

  it("reserves internal request IDs before client prompt admission", async () => {
    const f = await fixture([fauxAssistantMessage("Normal client prompt accepted")]);
    const harness = await openHarness(f.dir, f.models);
    const runtime = await backend(harness, f.models, f.session, f.dir);
    const accepted = vi.fn();
    await expect(
      runtime.prompt("Preempt a continuation", {
        clientTurnId: "oppi-spawn:known-task",
        onPreflightAccepted: accepted,
      }),
    ).rejects.toThrow("reserved durable requestId namespace");
    expect(accepted).not.toHaveBeenCalled();
    expect(await runtime.messages()).toHaveLength(0);
    expect(f.faux.state.callCount).toBe(0);
    await runtime.prompt("Normal prompt", { clientTurnId: "ordinary-client-id" });
    await harness.waitForIdle(context);
    expect((await runtime.messages()).filter((m) => m.role === "user")).toHaveLength(1);
    await runtime.dispose();
  });

  it("reads messages and the system prompt from the whole active context of a long conversation", async () => {
    const f = await fixture([fauxAssistantMessage("First answer")]);
    const harness = await openHarness(f.dir, f.models);
    const runtime = await backend(harness, f.models, f.session, f.dir);
    await runtime.prompt("First prompt", { clientTurnId: "long-context" });
    await harness.waitForIdle(context);
    const before = await runtime.getSessionStats();
    expect(before.contextComposition?.piSystemPromptChars).toBeGreaterThan(0);
    const id = f.session.serverDurable!.conversationId! as ConversationId;
    const conversation = (await harness.conversation(id, context))!;
    // Far more entries than a conversation view window holds (newest 50 to 100).
    await conversation.commit(async (tx) => {
      for (let index = 0; index < 150; index += 1)
        await tx.appendEntry(id, {
          kind: "pi.user",
          model: [{ role: "user", content: `filler ${index}`, timestamp: index }],
        });
    }, context);
    const messages = await runtime.messages();
    expect(messages.filter((message) => message.role === "user")).toHaveLength(151);
    expect(messages[0]).toMatchObject({ role: "user", content: "First prompt" });
    const stats = await runtime.getSessionStats();
    expect(stats.userMessages).toBe(151);
    expect(stats.contextComposition?.piSystemPromptChars).toBe(
      before.contextComposition?.piSystemPromptChars,
    );
    await runtime.dispose();
  });

  describe("tree navigation", () => {
    type TreeNode = {
      id: string;
      parentId: string | null;
      role?: string;
      textPreview?: string;
      isLeafPath: boolean;
    };
    async function ask(manager: SessionManager, sessionId: string, text: string) {
      const observed = observe(manager, sessionId);
      const settled = observed.next((message) => message.type === "agent_settled");
      await manager.sendPrompt(sessionId, text);
      await settled;
      observed.unsubscribe();
    }
    async function tree(f: Awaited<ReturnType<typeof fixture>>) {
      const result = (await f.manager.runCommand(f.session.id, {
        type: "get_session_tree",
        filterMode: "no-tools",
      })) as { leafId: string | null; nodes: TreeNode[] };
      const byText = (text: string) => result.nodes.find((node) => node.textPreview === text)!;
      return { ...result, byText };
    }
    const navigate = (f: Awaited<ReturnType<typeof fixture>>, targetId: string) =>
      f.manager.runCommand(f.session.id, { type: "navigate_tree", targetId }) as Promise<{
        cancelled: boolean;
        editorText?: string;
      }>;
    const bound = (f: Awaited<ReturnType<typeof fixture>>) =>
      f.storage.getSession(f.session.id)!.serverDurable!.conversationId!;
    async function branchesOf(f: Awaited<ReturnType<typeof fixture>>) {
      const durable = await (f.manager as unknown as { durableHarness: Promise<DurableHarness> })
        .durableHarness;
      const { harness } = await (await durable.openHost(f.session.id, { cwd: f.dir })).open();
      return {
        harness,
        record: await harness.snapshot(DurableBranchesDoc, f.session.id, context),
      };
    }
    const context_ = async (f: Awaited<ReturnType<typeof fixture>>) =>
      (await f.manager.durableAccess.getServerDurableTrace(f.session.id, "context"))!
        .filter((event) => event.type === "user" || event.type === "assistant")
        .map((event) => `${event.type}:${event.text}`);

    it("branches the same session at earlier messages and shows every branch in one tree", async () => {
      const f = await fixture([
        fauxAssistantMessage("ANSWER_ONE"),
        fauxAssistantMessage("ANSWER_TWO"),
        fauxAssistantMessage("BRANCH_ANSWER"),
        fauxAssistantMessage("AFTER_ONE_ANSWER"),
        fauxAssistantMessage("FRESH_ANSWER"),
      ]);
      await f.manager.startSession(f.session.id, f.workspace);
      await ask(f.manager, f.session.id, "first question");
      await ask(f.manager, f.session.id, "second question");
      const root = bound(f);
      const linear = await tree(f);
      expect(linear.nodes.map((node) => node.textPreview)).toEqual([
        "first question",
        "ANSWER_ONE",
        "second question",
        "ANSWER_TWO",
      ]);
      expect(linear.leafId).toBe(linear.byText("ANSWER_TWO").id);
      const ids = {
        first: linear.byText("first question").id,
        answerOne: linear.byText("ANSWER_ONE").id,
        second: linear.byText("second question").id,
        answerTwo: linear.byText("ANSWER_TWO").id,
      };

      // A user message: the session continues before it, in a new branch of the same session,
      // and its text comes back for the composer.
      expect(await navigate(f, ids.second)).toEqual({
        cancelled: false,
        editorText: "second question",
      });
      const branch = bound(f);
      expect(branch).not.toBe(root);
      expect((await branchesOf(f)).record).toEqual({
        conversation: branch,
        branches: [root, branch],
      });
      expect(await context_(f)).toEqual(["user:first question", "assistant:ANSWER_ONE"]);
      await ask(f.manager, f.session.id, "branch question");
      expect(await context_(f)).toEqual([
        "user:first question",
        "assistant:ANSWER_ONE",
        "user:branch question",
        "assistant:BRANCH_ANSWER",
      ]);

      // Both branches in one tree: the new one hangs below the answer it continues from, and
      // the earlier branch stays, off the current path.
      const forked = await tree(f);
      expect(forked.byText("branch question").parentId).toBe(ids.answerOne);
      expect(forked.byText("second question").parentId).toBe(ids.answerOne);
      expect(forked.byText("ANSWER_TWO").isLeafPath).toBe(false);
      expect(forked.byText("BRANCH_ANSWER").isLeafPath).toBe(true);
      expect(forked.leafId).toBe(forked.byText("BRANCH_ANSWER").id);
      // The earlier branch's own history is untouched.
      const { harness } = await branchesOf(f);
      const rootEntries = await readDurableSessionEntries(harness, root as ConversationId);
      expect(rootEntries.map((entry) => entry.id)).toContain(ids.answerTwo);
      expect(JSON.stringify(rootEntries)).not.toContain("branch question");

      // Another message at the end of an existing branch switches back to it: no new branch.
      expect(await navigate(f, ids.answerTwo)).toEqual({ cancelled: false });
      expect(bound(f)).toBe(root);
      expect((await branchesOf(f)).record?.branches).toEqual([root, branch]);
      expect(await context_(f)).toEqual([
        "user:first question",
        "assistant:ANSWER_ONE",
        "user:second question",
        "assistant:ANSWER_TWO",
      ]);
      // Choosing where the session already is changes nothing.
      expect(await navigate(f, ids.answerTwo)).toEqual({ cancelled: false });
      expect(bound(f)).toBe(root);

      // Another message no branch ends at: a new branch continues after it.
      await navigate(f, ids.answerOne);
      const afterOne = bound(f);
      expect([root, branch]).not.toContain(afterOne);
      await ask(f.manager, f.session.id, "after one");
      expect(await context_(f)).toEqual([
        "user:first question",
        "assistant:ANSWER_ONE",
        "user:after one",
        "assistant:AFTER_ONE_ANSWER",
      ]);

      // The first message: a fresh conversation, still this session's branch; choosing it
      // again finds that empty branch instead of making another.
      expect(await navigate(f, ids.first)).toEqual({
        cancelled: false,
        editorText: "first question",
      });
      const fresh = bound(f);
      expect(await context_(f)).toEqual([]);
      await navigate(f, ids.answerTwo);
      expect(await navigate(f, ids.first)).toMatchObject({ editorText: "first question" });
      expect(bound(f)).toBe(fresh);
      expect((await branchesOf(f)).record?.branches).toEqual([root, branch, afterOne, fresh]);
      await ask(f.manager, f.session.id, "fresh question");
      const all = await tree(f);
      expect(all.byText("fresh question").parentId).toBeNull();
      expect(all.nodes.filter((node) => node.parentId === ids.answerOne)).toHaveLength(3);
      expect(all.leafId).toBe(all.byText("FRESH_ANSWER").id);

      await expect(navigate(f, "999999")).rejects.toThrow("not in this session's tree");
      await expect(
        f.manager.runCommand(f.session.id, {
          type: "navigate_tree",
          targetId: ids.answerOne,
          summarize: true,
        }),
      ).rejects.toBeInstanceOf(DurableNotSupportedError);
    }, 20_000);

    it("navigates only an idle session, and keeps the branch left the session's", async () => {
      const f = await fixture([fauxAssistantMessage("ANSWER_ONE")], { slow: true });
      await f.manager.startSession(f.session.id, f.workspace);
      await ask(f.manager, f.session.id, "first question");
      const root = bound(f);
      const answerOne = (await tree(f)).byText("ANSWER_ONE").id;
      f.faux.setResponses([
        fauxAssistantMessage(`LONG_ANSWER ${"x".repeat(30)}`),
        fauxAssistantMessage("NEW_BRANCH_ANSWER"),
      ]);
      const observed = observe(f.manager, f.session.id);
      const streaming = observed.next((message) => message.type === "text_delta");
      const settled = observed.next((message) => message.type === "agent_settled");
      await f.manager.sendPrompt(f.session.id, "long question");
      await streaming;
      // As classic: a tree navigation waits for an idle session.
      await expect(navigate(f, answerOne)).rejects.toThrow("requires an idle session");
      expect(bound(f)).toBe(root);
      await settled;
      observed.unsubscribe();

      await navigate(f, answerOne);
      const branch = bound(f);
      expect(f.storage.getSession(f.session.id)!.serverDurable?.branches).toEqual([root, branch]);
      // Stored, so a stop's fence after a restart still reaches the branch left.
      expect(new Storage(f.dir).getSession(f.session.id)!.serverDurable?.branches).toEqual([
        root,
        branch,
      ]);
      // Work still landing on the branch left (a background job, a subagent's report) finds
      // the session that owns it.
      expect(f.storage.findSessionByDurableConversation(f.session.id, root)?.id).toBe(f.session.id);
      await ask(f.manager, f.session.id, "new question");
      const { harness } = await branchesOf(f);
      const left = JSON.stringify(await readDurableSessionEntries(harness, root as ConversationId));
      expect(left).not.toContain("new question");
      expect(await context_(f)).toEqual([
        "user:first question",
        "assistant:ANSWER_ONE",
        "user:new question",
        "assistant:NEW_BRANCH_ANSWER",
      ]);
    }, 30_000);

    it("refuses a navigation once the store admitted a prompt the status does not show yet", async () => {
      const f = await fixture([fauxAssistantMessage("ANSWER_ONE")], { slow: true });
      await f.manager.startSession(f.session.id, f.workspace);
      await ask(f.manager, f.session.id, "first question");
      const root = bound(f);
      const answerOne = (await tree(f)).byText("ANSWER_ONE").id;
      const backend = (
        f.manager as unknown as {
          active: Map<string, { sdkBackend: DurableBackend }>;
        }
      ).active.get(f.session.id)!.sdkBackend;
      f.faux.setResponses([fauxAssistantMessage("ANSWER_TWO")]);
      const settled = observe(f.manager, f.session.id).next((m) => m.type === "agent_settled");
      // Admitted, before its run's start reaches the session: only the store knows.
      await backend.prompt("second question");
      await expect(backend.navigateTree(answerOne)).rejects.toThrow("requires an idle session");
      expect(bound(f)).toBe(root);
      await settled;
    }, 20_000);

    it("ends the session when it cannot attach to the new branch", async () => {
      const f = await fixture([fauxAssistantMessage("ANSWER_ONE")]);
      await f.manager.startSession(f.session.id, f.workspace);
      await ask(f.manager, f.session.id, "first question");
      const observed = observe(f.manager, f.session.id);
      vi.spyOn(DurableBackend, "create").mockRejectedValueOnce(new Error("sandbox VM gone"));
      await expect(navigate(f, (await tree(f)).byText("first question").id)).rejects.toThrow(
        "sandbox VM gone",
      );
      expect(observed.messages).toContainEqual(
        expect.objectContaining({
          type: "error",
          error: expect.stringContaining("could not switch branches: sandbox VM gone"),
        }),
      );
      expect(f.manager.isActive(f.session.id)).toBe(false);
      observed.unsubscribe();
    }, 20_000);

    it("binds a restarted session to the branch its record names", async () => {
      const f = await fixture([fauxAssistantMessage("ANSWER_ONE"), fauxAssistantMessage("LATER")]);
      await f.manager.startSession(f.session.id, f.workspace);
      await ask(f.manager, f.session.id, "first question");
      const root = bound(f);
      await navigate(f, (await tree(f)).byText("first question").id);
      const branch = bound(f);
      await f.manager.stopSession(f.session.id);
      // A crash after the navigation's commit, before the row was saved.
      const row = f.storage.getSession(f.session.id)!;
      row.serverDurable = { ...row.serverDurable, conversationId: root, branches: undefined };
      f.storage.saveSession(row);
      await f.manager.startSession(f.session.id, f.workspace);
      expect(bound(f)).toBe(branch);
      await ask(f.manager, f.session.id, "later question");
      expect(await context_(f)).toEqual(["user:later question", "assistant:LATER"]);
    }, 20_000);
  });

  /** A run that fails after its one retry, with a follow-up queued during the backoff. */
  async function failWithQueuedFollowUp(options?: { autoStop?: boolean }) {
    const f = await fixture(
      [
        fauxAssistantMessage("", { stopReason: "error", errorMessage: "429 overloaded" }),
        fauxAssistantMessage("", { stopReason: "error", errorMessage: "429 still overloaded" }),
        fauxAssistantMessage("FOLLOW_UP_ANSWER"),
      ],
      { settings: { retry: { enabled: true, maxRetries: 1, baseDelayMs: 1_000 } } },
    );
    if (options?.autoStop) {
      const row = f.storage.getSession(f.session.id)!;
      row.launch = { ...row.launch, autoStop: true };
      f.storage.saveSession(row);
    }
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    const backoff = observed.next((message) => message.type === "retry_start");
    await f.manager.sendPrompt(f.session.id, "fail twice");
    await backoff;
    await f.manager.sendPrompt(f.session.id, "queued behind the failure", {
      streamingBehavior: "followUp",
    });
    return { f, observed };
  }

  it("starts a follow-up queued behind a run that fails, after its error, as classic does", async () => {
    const { f, observed } = await failWithQueuedFollowUp();
    // Retries run out and the run fails; nothing else is sent, yet the follow-up is answered.
    await observed.next(
      (message) =>
        message.type === "message_end" && JSON.stringify(message).includes("FOLLOW_UP_ANSWER"),
    );
    await vi.waitFor(() =>
      expect(observed.messages.some((message) => message.type === "agent_settled")).toBe(true),
    );
    expect(f.faux.state.callCount).toBe(3);
    expect(observed.messages.filter((message) => message.type === "retry_end")).toEqual([
      expect.objectContaining({ success: false, finalError: "429 still overloaded" }),
    ]);
    expect((await f.manager.getMessageQueue(f.session.id)).followUp).toEqual([]);
    // Settled once, after the follow-up's run: the failed run hands over to it.
    const types = observed.messages.map((message) => message.type);
    expect(types.filter((type) => type === "agent_settled")).toHaveLength(1);
    expect(types.lastIndexOf("agent_settled")).toBeGreaterThan(types.lastIndexOf("agent_start"));
    // Status holds busy from the failed run into the follow-up's, then settles ready once.
    expect(statusesOf(observed.messages)).toEqual(["busy", "ready"]);
    expect(f.manager.getActiveSession(f.session.id)?.status).toBe("ready");

    // The failure card is the failed run's last row, before the input it did not cause.
    const harness = (
      f.manager as unknown as { active: Map<string, { sdkBackend: { harness: Harness } }> }
    ).active.get(f.session.id)!.sdkBackend.harness;
    const id = f.storage.getSession(f.session.id)!.serverDurable!.conversationId as ConversationId;
    const page = await (await harness.conversation(id, context))!.entries(
      {},
      500,
      undefined,
      context,
    );
    const entries = [...page.items].reverse();
    const at = (match: (entry: (typeof entries)[number]) => boolean): number =>
      entries.findIndex(match);
    const failedAnswer = entries.findLastIndex(
      (entry) =>
        entry.model?.[0]?.role === "assistant" &&
        (entry.model[0] as { stopReason?: string }).stopReason === "error",
    );
    const card = at((entry) => entry.kind === DURABLE_FAILURE_ENTRY_KIND);
    const queued = at((entry) =>
      JSON.stringify(entry.model ?? []).includes("queued behind the failure"),
    );
    const answered = at((entry) => JSON.stringify(entry.model ?? []).includes("FOLLOW_UP_ANSWER"));
    expect(failedAnswer).toBeGreaterThanOrEqual(0);
    expect([failedAnswer < card, card < queued, queued < answered]).toEqual([true, true, true]);
    observed.unsubscribe();
  });

  it("runs the follow-up queued behind a failed run before an autoStop session stops", async () => {
    const { f, observed } = await failWithQueuedFollowUp({ autoStop: true });
    const answered = observed.next(
      (message) =>
        message.type === "message_end" && JSON.stringify(message).includes("FOLLOW_UP_ANSWER"),
    );
    await answered;
    expect(f.faux.state.callCount).toBe(3);
    // Then it settles, once, and stops as autoStop asks.
    await vi.waitFor(() => expect(f.manager.isActive(f.session.id)).toBe(false), {
      timeout: 8_000,
    });
    expect(observed.messages.filter((message) => message.type === "agent_settled")).toHaveLength(1);
    observed.unsubscribe();
  });

  describe("program status", () => {
    /**
     * Each program status change the session told the push and Live Activity notifiers, as
     * `state kind message`. Pushes and Live Activity updates follow these changes alone.
     */
    function programStatusesOf(manager: SessionManager, sessionId: string): string[] {
      const told: string[] = [];
      manager.on("program_status_change", (session: Session, change: ProgramStatusSync) => {
        if (session.id !== sessionId) return;
        const { state, kind, message } = change.current;
        told.push([state, kind, message].filter(Boolean).join(" "));
      });
      return told;
    }

    async function settled(f: Awaited<ReturnType<typeof fixture>>): Promise<void> {
      await vi.waitFor(() => {
        const active = f.manager.getActiveSession(f.session.id);
        expect(active?.status).toBe("ready");
        expect(active?.programStatus?.state).not.toBe("working");
      });
    }

    it("works, then is done when a run answers", async () => {
      const f = await fixture([fauxAssistantMessage("ANSWER")]);
      await f.manager.startSession(f.session.id, f.workspace);
      const told = programStatusesOf(f.manager, f.session.id);
      const observed = observe(f.manager, f.session.id);
      await answer(f, observed, "question");
      await settled(f);
      expect(told).toEqual(["working Durable proof", "done Durable proof"]);
      observed.unsubscribe();
    });

    it("stays working through retries and fails with the last error", async () => {
      const failure = (text: string) =>
        fauxAssistantMessage("", { stopReason: "error", errorMessage: text });
      const f = await fixture(
        [failure("429 overloaded"), failure("429 overloaded again"), failure("429 gave up")],
        { settings: { retry: { enabled: true, maxRetries: 2, baseDelayMs: 20 } } },
      );
      await f.manager.startSession(f.session.id, f.workspace);
      const told = programStatusesOf(f.manager, f.session.id);
      const observed = observe(f.manager, f.session.id);
      await answer(f, observed, "retry");
      await settled(f);
      expect(told).toEqual(["working Durable proof", "error 429 gave up"]);
      observed.unsubscribe();
    });

    it("fails with a run's failure that has no errored answer, until a Dismiss", async () => {
      const f = await fixture([
        fauxAssistantMessage([fauxToolCall("bash", { command: "true" }, { id: "round" })], {
          stopReason: "toolUse",
        }),
      ]);
      await f.manager.startSession(f.session.id, f.workspace);
      // One tool round at most: the run runs its tools, then ends `turn_limit`, with no answer.
      await f.manager.durableAccess.withDurableConversation(f.session.id, async (harness, id) =>
        (await harness.conversation(id, context))!.configure({ maxTurns: 1 }, context),
      );
      const told = programStatusesOf(f.manager, f.session.id);
      await f.manager.sendPrompt(f.session.id, "Loop");
      await vi.waitFor(() => expect(told).toEqual(["working Durable proof", "error 1 turn"]));
      expect(f.manager.dismissError(f.session.id)?.changed).toBe(true);
      expect(told.at(-1)).toBe("idle");
    });

    it("is done after a stopped run", async () => {
      const f = await fixture([fauxAssistantMessage("A long answer cut off by a stop.")], {
        slow: true,
      });
      await f.manager.startSession(f.session.id, f.workspace);
      const told = programStatusesOf(f.manager, f.session.id);
      const observed = observe(f.manager, f.session.id);
      const delta = observed.next((message) => message.type === "text_delta");
      await f.manager.sendPrompt(f.session.id, "Stream slowly");
      await delta;
      await f.manager.sendAbort(f.session.id);
      await settled(f);
      expect(told).toEqual(["working Durable proof", "done Durable proof"]);
      observed.unsubscribe();
    });

    it("stays working from a failed run into the follow-up it continues with", async () => {
      const { f, observed } = await failWithQueuedFollowUp();
      const told = programStatusesOf(f.manager, f.session.id);
      await observed.next(
        (message) =>
          message.type === "message_end" && JSON.stringify(message).includes("FOLLOW_UP_ANSWER"),
      );
      await settled(f);
      expect(told).toEqual(["done Durable proof"]);
      observed.unsubscribe();
    });

    it("shows a manual compaction, then done or its error", async () => {
      const f = await fixture(
        [
          fauxAssistantMessage("Old context ".repeat(50)),
          fauxAssistantMessage("Latest"),
          fauxAssistantMessage("## Goal\nSummary"),
          fauxAssistantMessage("More context ".repeat(50)),
          fauxAssistantMessage("", { stopReason: "error", errorMessage: "invalid summary" }),
        ],
        { settings: compactionSettings },
      );
      await f.manager.startSession(f.session.id, f.workspace);
      const observed = observe(f.manager, f.session.id);
      await answer(f, observed, "first");
      await answer(f, observed, "second");
      await settled(f);
      const told = programStatusesOf(f.manager, f.session.id);
      await f.manager.runCommand(f.session.id, { type: "compact" });
      await settled(f);
      expect(told).toEqual(["working Compacting context", "done Durable proof"]);
      told.length = 0;
      await answer(f, observed, "third");
      await settled(f);
      const end = observed.next((message) => message.type === "compaction_end");
      await expect(f.manager.runCommand(f.session.id, { type: "compact" })).rejects.toThrow();
      await end;
      await settled(f);
      expect(told).toEqual([
        "working Durable proof",
        "done Durable proof",
        "working Compacting context",
        "error Summarization failed: invalid summary",
      ]);
      observed.unsubscribe();
    });

    it("runs a follow-up sent during a manual compaction without failing on the compaction", async () => {
      let entered!: () => void;
      let release!: () => void;
      const summarizing = new Promise<void>((resolve) => {
        entered = resolve;
      });
      const held = new Promise<void>((resolve) => {
        release = resolve;
      });
      const f = await fixture(
        [
          fauxAssistantMessage("Old context ".repeat(50)),
          fauxAssistantMessage("Latest"),
          async () => {
            entered();
            await held;
            return fauxAssistantMessage("", {
              stopReason: "error",
              errorMessage: "invalid summary",
            });
          },
          fauxAssistantMessage("QUEUED ANSWER"),
        ],
        { settings: compactionSettings },
      );
      await f.manager.startSession(f.session.id, f.workspace);
      const observed = observe(f.manager, f.session.id);
      await answer(f, observed, "first");
      await answer(f, observed, "second");
      await settled(f);
      const told = programStatusesOf(f.manager, f.session.id);
      const compact = expect(
        f.manager.runCommand(f.session.id, { type: "compact" }),
      ).rejects.toThrow();
      await summarizing;
      await f.manager.sendPrompt(f.session.id, "queued behind the compaction", {
        streamingBehavior: "followUp",
      });
      const answered = observed.next(
        (message) => message.type === "message_end" && JSON.stringify(message).includes("QUEUED"),
      );
      release();
      await compact;
      await answered;
      await settled(f);
      // The follow-up's run starts while the compaction runs; its answer, not the failed
      // compaction, is the outcome.
      expect(told).toEqual([
        "working Compacting context",
        "working Durable proof",
        "done Durable proof",
      ]);
      observed.unsubscribe();
    });

    it("tells a compaction that failed before a new run in the same value first", async () => {
      // A value that ends an idle compaction and shows a new run: the watch folds commits into
      // one value, which a live session cannot be made to do on cue, so the test hands the
      // backend that frame itself.
      let listener!: (frame: ClassicFrame) => Promise<void>;
      const start = DurableClassicEvents.prototype.start;
      vi.spyOn(DurableClassicEvents.prototype, "start").mockImplementation(function (
        this: DurableClassicEvents,
        next,
      ) {
        listener = next;
        return start.call(this, next);
      });
      const f = await fixture([fauxAssistantMessage("ANSWER")]);
      await f.manager.startSession(f.session.id, f.workspace);
      const observed = observe(f.manager, f.session.id);
      await answer(f, observed, "first");
      await settled(f);
      const told = programStatusesOf(f.manager, f.session.id);
      const frame = (fields: Partial<ClassicFrame>): ClassicFrame => ({
        events: [],
        appended: [],
        placed: [],
        compactionsEnded: [],
        inboxChanged: false,
        runStarted: false,
        newRun: false,
        runEnded: false,
        settled: false,
        taskFailures: [],
        ...fields,
      });
      await listener(frame({ compacting: true }));
      await listener(
        frame({
          compacting: false,
          compactionsEnded: [
            { reason: "manual", aborted: false, errorMessage: "Summarization failed: boom" },
          ],
          runStarted: true,
          newRun: true,
          events: [{ type: "agent_start" }] as ClassicFrame["events"],
        }),
      );
      // The run settles without an answer: its outcome is its own, not the compaction's.
      await listener(
        frame({
          runEnded: true,
          settled: true,
          events: [
            { type: "agent_end", messages: [], willRetry: false },
            { type: "agent_settled" },
          ] as ClassicFrame["events"],
        }),
      );
      expect(told).toEqual([
        "working Compacting context",
        "error Summarization failed: boom",
        "working Durable proof",
        "done Durable proof",
      ]);
      observed.unsubscribe();
    });

    it("is idle after a cancelled manual compaction", async () => {
      let entered!: () => void;
      const summarizing = new Promise<void>((resolve) => {
        entered = resolve;
      });
      const opening = vi.spyOn(SessionHost.prototype, "open");
      const f = await fixture(
        [
          fauxAssistantMessage("Old context ".repeat(50)),
          fauxAssistantMessage("Latest"),
          async (_transcript, options) => {
            entered();
            return new Promise((_resolve, reject) => {
              options!.signal!.addEventListener("abort", () => reject(options!.signal!.reason), {
                once: true,
              });
            });
          },
        ],
        { settings: compactionSettings },
      );
      await f.manager.startSession(f.session.id, f.workspace);
      const observed = observe(f.manager, f.session.id);
      await answer(f, observed, "first");
      await answer(f, observed, "second");
      await settled(f);
      const told = programStatusesOf(f.manager, f.session.id);
      const end = observed.next((message) => message.type === "compaction_end");
      const rejected = expect(
        f.manager.runCommand(f.session.id, { type: "compact" }),
      ).rejects.toThrow();
      await summarizing;
      const { harness } = await opening.mock.results[0]!.value;
      const task = (await harness.inspect(context)).tasks.find(
        (item: { record: { kind: string } }) => item.record.kind === "pi.compaction",
      );
      await harness.abortTask(task!.record.id, context);
      await end;
      await rejected;
      await settled(f);
      expect(told).toEqual(["working Compacting context", "idle"]);
      observed.unsubscribe();
    });

    it("fails a run whose blocking compaction fails, with the compaction's error", async () => {
      const f = await fixture(
        [
          fauxAssistantMessage("Old context ".repeat(200)),
          fauxAssistantMessage("", { stopReason: "error", errorMessage: "invalid summary" }),
        ],
        {
          settings: {
            compaction: { enabled: true, keepRecentTokens: 1, reserveTokens: 127_900 },
            retry: { enabled: false },
          },
        },
      );
      await f.manager.startSession(f.session.id, f.workspace);
      const observed = observe(f.manager, f.session.id);
      await answer(f, observed, "first");
      await settled(f);
      const told = programStatusesOf(f.manager, f.session.id);
      const end = observed.next((message) => message.type === "compaction_end");
      await f.manager.sendPrompt(f.session.id, "needs room");
      await end;
      await settled(f);
      expect(told).toEqual([
        "working Durable proof",
        "working Compacting context",
        "working Durable proof",
        "error Summarization failed: invalid summary",
      ]);
      observed.unsubscribe();
    });

    it("shows a run's overflow compaction, then done with its retried answer", async () => {
      const f = await fixture(
        [
          fauxAssistantMessage("Old context ".repeat(50)),
          fauxAssistantMessage("", {
            stopReason: "error",
            errorMessage: "prompt is too long: 999999 tokens",
          }),
          fauxAssistantMessage("Overflow summary"),
          fauxAssistantMessage("FRESH ANSWER"),
        ],
        { settings: compactionSettings },
      );
      await f.manager.startSession(f.session.id, f.workspace);
      const observed = observe(f.manager, f.session.id);
      await answer(f, observed, "first");
      await settled(f);
      const told = programStatusesOf(f.manager, f.session.id);
      await answer(f, observed, "overflow");
      await settled(f);
      expect(told).toEqual([
        "working Durable proof",
        "working Compacting context",
        "working Durable proof",
        "done Durable proof",
      ]);
      observed.unsubscribe();
    });
  });

  it("records turn telemetry, change stats, git status and layout cards for its tool calls", async () => {
    const repo = makeTempDir("oppi-server-durable-repo-");
    execFileSync("git", ["init", "-q"], { cwd: repo });
    const metrics: string[] = [];
    const telemetry = {
      record(name: string, fields: Record<string, unknown>, tags: Record<string, unknown>) {
        if (!TURN_METRICS.has(name)) return;
        // Durations vary run to run: only whether one was measured.
        const shown = { ...fields, ...("duration_ms" in fields ? { duration_ms: "ms" } : {}) };
        metrics.push(`${name} ${JSON.stringify(shown)} ${JSON.stringify(tags)}`);
      },
    } as unknown as ServerTelemetry;
    const call = (name: string, args: Record<string, unknown>, id: string) =>
      fauxAssistantMessage([fauxToolCall(name, args, { id })], { stopReason: "toolUse" });
    const f = await fixture(
      [
        call("write", { path: "note.txt", content: "hello\n" }, "write-note"),
        call("edit", { path: "note.txt", edits: [{ oldText: "hello", newText: "world" }] }, "edit"),
        call("edit", { path: "note.txt", edits: [{ oldText: "absent", newText: "x" }] }, "miss"),
        call("bash", { command: "echo hi" }, "bash"),
        call("write", { path: ".oppi/layouts/board.json", content: "{}" }, "layout"),
        fauxAssistantMessage([fauxThinking("Done thinking."), fauxText("DONE")]),
        fauxAssistantMessage("", { stopReason: "error", errorMessage: "429 overloaded" }),
        fauxAssistantMessage("RECOVERED"),
        fauxAssistantMessage("## Goal\nSummary"),
      ],
      { settings: compactionSettings, hostMount: repo, metrics: telemetry },
    );
    f.manager.layoutFiles = new LayoutFiles(f.storage, { emitWorkspaceLayoutsChanged() {} });
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    const layout = observed.next((message) => message.type === "layout_proposal");
    await answer(f, observed, "work");
    await layout;
    await observed.next((message) => message.type === "git_status");
    await answer(f, observed, "retry");
    const compacted = observed.next((message) => message.type === "compaction_end");
    await f.manager.runCommand(f.session.id, { type: "compact" });
    await compacted;
    await vi.waitFor(() => expect(f.manager.getActiveSession(f.session.id)?.status).toBe("ready"));

    const summaryStats: string[] = [];
    for (const message of observed.messages) {
      if (message.type !== "session_summary") continue;
      const shown = JSON.stringify(message.summary.changeStats ?? null);
      if (shown !== summaryStats.at(-1)) summaryStats.push(shown);
    }
    const tags = '{"runtime":"durable","provider":"faux","model":"faux-1","thinking":"off"';
    const usage = (output: number) =>
      `server.turn_usage {"input_tokens":0,"output_tokens":${output},"cost_usd_micros":0} ${tags}}`;
    const tool = (name: string, status: string) =>
      `server.tool_call {"duration_ms":"ms"} ${tags},"tool":"${name}","status":"${status}"}`;
    const ttft = `server.turn_ttft {"duration_ms":"ms"} ${tags}}`;
    expect(metrics).toEqual([
      usage(12),
      tool("write", "ok"),
      usage(18),
      tool("edit", "ok"),
      usage(18),
      tool("edit", "error"),
      usage(7),
      tool("bash", "ok"),
      usage(14),
      tool("write", "ok"),
      ttft,
      usage(5),
      `server.turn {"duration_ms":"ms","tool_calls":5} ${tags},"status":"ok"}`,
      `server.auto_retry {"attempt":1} ${tags}}`,
      usage(0),
      ttft,
      usage(3),
      `server.turn {"duration_ms":"ms","tool_calls":0} ${tags},"status":"ok"}`,
      `server.compaction {"duration_ms":"ms"} ${tags},"status":"ok"}`,
    ]);
    const changedFiles = ["note.txt", ".oppi/layouts/board.json"];
    expect(f.manager.getActiveSession(f.session.id)?.changeStats).toEqual({
      changedFiles,
      compactionCount: 1,
      filesChanged: 2,
      mutatingToolCalls: 4,
    });
    // Each change reaches the session list as it happens.
    const stats = (calls: number, files: string[], compactions?: number) =>
      JSON.stringify({
        mutatingToolCalls: calls,
        ...(compactions ? { compactionCount: compactions } : {}),
        filesChanged: files.length,
        changedFiles: files,
      });
    expect(summaryStats).toEqual([
      "null",
      stats(1, ["note.txt"]),
      stats(2, ["note.txt"]),
      stats(3, ["note.txt"]),
      stats(4, changedFiles),
      stats(4, changedFiles, 1),
    ]);
    const gitStatus = observed.messages.filter((message) => message.type === "git_status");
    expect(gitStatus.at(-1)).toMatchObject({
      worktreeId: "main",
      status: {
        isGitRepo: true,
        files: [
          { path: ".oppi/", status: "??" },
          { path: "note.txt", status: "??", addedLines: 1 },
        ],
      },
    });
    expect(observed.messages.filter((message) => message.type === "layout_proposal")).toMatchObject(
      [
        {
          toolCallId: "layout",
          name: "board",
          path: ".oppi/layouts/board.json",
          worktreeId: "main",
          file: { state: "invalid" },
        },
      ],
    );
    observed.unsubscribe();
  });
});
