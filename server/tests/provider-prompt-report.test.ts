/**
 * A throwaway extension that streams a provider itself, in a throwaway classic session: what the
 * Context inspector's rows say about the prompt that extension sends. The extension declares
 * through `oppi:provider-prompt:v1` (linked from docs/oppi-server.md), so these tests load it the way a
 * real one loads and read the inspector's own commands, `get_session_stats` and
 * `get_prompt_section`.
 */
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it, vi } from "vitest";

import { SdkBackend } from "../src/sdk-backend.js";
import type { Session, Workspace } from "../src/types.js";
import { makeTempDir } from "./harness/temp-dir.js";
import { panelWholePrompt, type PromptRow } from "./helpers/whole-prompt.js";

function makeSession(overrides: Partial<Session> = {}): Session {
  return {
    id: "sess-provider-prompt",
    workspaceId: "w1",
    status: "starting",
    createdAt: Date.now(),
    lastActivity: Date.now(),
    messageCount: 0,
    tokens: { input: 0, cacheRead: 0, cacheWrite: 0 },
    cost: 0,
    ephemeral: true,
    ...overrides,
  };
}

/** The sections the reporting extension sends, in the order it lays them out. */
const SENT = [
  { key: "base", source: "Base prompt", text: "You are Claude Code." },
  // Oppi's AGENTS files group adds this part of the prompt, so its row joins that group.
  { key: "agents", group: "agents", source: "AGENTS", text: "Use tabs." },
  { key: "runtime", text: "Working directory: /w" },
] as const;

/**
 * A global Pi extension that takes over `provider`'s stream and, unless `sections` says
 * otherwise, says what prompt it sends. `sections: null` declares without reporting yet; no
 * declaration at all is an extension that rewrites the prompt silently.
 */
function writeExtension(
  agentDir: string,
  options: {
    provider: string;
    /** The declaration's `sections` body: a reporter's rows, or none for no declaration. */
    sections: "reported" | "silent" | "undeclared";
  },
): void {
  const declaration = {
    reported: `pi.events.emit("oppi:provider-prompt:v1", {
      providerId: "${options.provider}",
      name: "Pi Tiers",
      sections: () => ${JSON.stringify(SENT)},
    });`,
    silent: `pi.events.emit("oppi:provider-prompt:v1", {
      providerId: "${options.provider}",
      name: "Pi Tiers",
      sections: () => null,
    });`,
    undeclared: "",
  }[options.sections];
  const extensions = join(agentDir, "extensions");
  mkdirSync(extensions, { recursive: true });
  writeFileSync(
    join(extensions, "pi-tiers.ts"),
    `export default function (pi) {
  pi.registerProvider("${options.provider}", {
    name: "Pi Tiers",
    api: "anthropic-messages",
    baseUrl: "https://example.invalid",
    apiKey: "test-only-key",
    models: [{
      id: "tier-model", name: "Tier Model", input: ["text"], reasoning: false,
      contextWindow: 200_000, maxTokens: 4_096,
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
    }],
    streamSimple() {
      throw new Error("this test never sends a request");
    },
  });
  ${declaration}
}
`,
  );
}

/** A session whose model is `provider`'s, with the throwaway extension loaded beside it. */
async function start(options: {
  provider: string;
  sections: "reported" | "silent" | "undeclared";
}): Promise<{
  backend: SdkBackend;
  session: Session;
  cleanup: () => Promise<void>;
}> {
  const cwd = makeTempDir("oppi-provider-prompt-cwd-");
  const agentDir = makeTempDir("oppi-provider-prompt-agent-");
  const previousAgentDir = process.env.PI_CODING_AGENT_DIR;
  writeFileSync(join(agentDir, "auth.json"), "{}");
  writeExtension(agentDir, options);
  process.env.PI_CODING_AGENT_DIR = agentDir;
  const cleanup = async () => {
    if (previousAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
    else process.env.PI_CODING_AGENT_DIR = previousAgentDir;
    rmSync(cwd, { recursive: true, force: true });
    rmSync(agentDir, { recursive: true, force: true });
  };
  const session = makeSession({ model: `${options.provider}/tier-model` });
  try {
    const backend = await SdkBackend.create({
      session,
      workspace: {
        id: "w1",
        name: "Provider Prompt",
        runtime: "host",
        hostMount: cwd,
      } as Workspace,
      onEvent: vi.fn(),
      onEnd: vi.fn(),
    });
    return {
      backend,
      session,
      cleanup: async () => {
        await backend.dispose();
        await cleanup();
      },
    };
  } catch (error) {
    await cleanup();
    throw error;
  }
}

async function promptRows(backend: SdkBackend): Promise<PromptRow[]> {
  const contextComposition = (
    (await backend.getSessionStats()) as unknown as {
      contextComposition: { promptSections: PromptRow[] };
    }
  ).contextComposition;
  return contextComposition.promptSections;
}

/** A classic session builds its rows in memory, so its section text comes back at once. */
const read = (backend: SdkBackend) => (key: string) => backend.promptSection(key).text;

describe("the prompt a provider's extension sends", () => {
  it("shows the sections a reporting extension says it sent, in wire order, with source and size", async () => {
    const f = await start({ provider: "rewritten-reported", sections: "reported" });
    try {
      expect(f.backend.session.model?.provider).toBe("rewritten-reported");
      const rows = await promptRows(f.backend);
      expect(rows).toEqual([
        {
          key: "base",
          chars: 20,
          group: "base",
          source: { kind: "provider", name: "Base prompt" },
        },
        // The row the report files under AGENTS files is listed with that group, not the base prompt.
        {
          key: "agents",
          chars: 9,
          group: "agents",
          source: { kind: "provider", name: "AGENTS" },
        },
        // A section that names no source is the extension's own.
        {
          key: "runtime",
          chars: 21,
          group: "base",
          source: { kind: "provider", name: "Pi Tiers" },
        },
      ]);
      // The reported rows are the prompt the model got: Pi's sections are not listed beside them.
      expect(rows.some((row) => row.source.kind === "pi")).toBe(false);
      // The panel's whole prompt is that prompt, joined as Pi joins sections.
      expect(await panelWholePrompt(rows, read(f.backend))).toBe(
        SENT.map((section) => section.text).join("\n\n"),
      );
      // The window's split counts the prompt the model got, not the one Pi built before the rewrite.
      const composition = (
        (await f.backend.getSessionStats()) as unknown as {
          contextComposition: { piSystemPromptChars: number; piSystemPromptTokens: number };
        }
      ).contextComposition;
      expect(composition.piSystemPromptChars).toBe(
        SENT.reduce((total, section) => total + section.text.length, 0),
      );
      expect(composition.piSystemPromptTokens).toBe(
        Math.max(1, Math.round(composition.piSystemPromptChars / 4)),
      );
      expect(await f.backend.promptSection("agents")).toEqual({ key: "agents", text: "Use tabs." });
    } finally {
      await f.cleanup();
    }
  });

  it("says a declared extension has not reported yet, naming it", async () => {
    const f = await start({ provider: "rewritten-silent", sections: "silent" });
    try {
      const rows = await promptRows(f.backend);
      expect(rows.at(-1)).toEqual({
        key: "provider-overlay",
        source: { kind: "provider", name: "Pi Tiers" },
      });
      // Before it reports, the rows are what Pi built; the last one says what is missing.
      expect(rows.some((row) => row.source.kind === "pi")).toBe(true);
      expect(await panelWholePrompt(rows, read(f.backend))).toBe(f.backend.session.systemPrompt);
    } finally {
      await f.cleanup();
    }
  });

  it("says an extension rewrote the prompt without reporting, naming the provider", async () => {
    const f = await start({ provider: "rewritten-undeclared", sections: "undeclared" });
    try {
      const rows = await promptRows(f.backend);
      expect(rows.at(-1)).toEqual({
        key: "provider-overlay",
        source: { kind: "provider", name: "rewritten-undeclared" },
      });
    } finally {
      await f.cleanup();
    }
  });
});
