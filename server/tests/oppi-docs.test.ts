import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import * as PiSdk from "@earendil-works/pi-coding-agent";

import { OPPI_CLI_SYSTEM_PROMPT_HINT } from "../src/oppi-cli-prompt.js";
import {
  buildMobileOutputGuide,
  buildOppiSystemPromptAppend,
  getOppiDocsPath,
} from "../src/oppi-docs.js";
import { SdkBackend } from "../src/sdk-backend.js";
import type { Session, Workspace } from "../src/types.js";

function makeSession(overrides: Partial<Session> = {}): Session {
  return {
    id: `sess-${Date.now()}`,
    workspaceId: "w1",
    status: "starting",
    createdAt: Date.now(),
    lastActivity: Date.now(),
    messageCount: 0,
    tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
    cost: 0,
    ...overrides,
  };
}

describe("Oppi documentation prompt hint", () => {
  let cwd: string | undefined;

  afterEach(() => {
    if (cwd) {
      rmSync(cwd, { recursive: true, force: true });
      cwd = undefined;
    }
  });

  it("names the packaged docs folder and only pages and folders that exist in it", () => {
    const docsPath = getOppiDocsPath();
    const hint = buildOppiSystemPromptAppend();

    expect(docsPath).toBeDefined();
    expect(hint).toContain(docsPath);
    const pages = hint?.match(/[\w/-]+\.md\b/g) ?? [];
    expect(pages.length).toBeGreaterThan(0);
    for (const page of pages) expect(existsSync(join(docsPath!, page)), page).toBe(true);
    const folders = (hint?.match(/^- [\w-]+\/(?=:)/gm) ?? []).map((line) => line.slice(2));
    expect(folders.length).toBeGreaterThan(0);
    for (const folder of folders) expect(existsSync(join(docsPath!, folder)), folder).toBe(true);
  });

  it("keeps the optional capability guide behind saved-Agent replacement authority", async () => {
    cwd = mkdtempSync(join(tmpdir(), "oppi-agent-replace-prompt-"));
    const backend = await SdkBackend.create({
      session: makeSession({ launch: { status: "launching", requestedAt: 1, agentId: "agent-1" } }),
      workspace: {
        id: "w1",
        name: "Agent Replace Test",
        runtime: "host",
        hostMount: cwd,
        systemPrompt: "Workspace-specific note.",
      } as Workspace,
      agentDefinition: {
        name: "Replacement Agent",
        instructions: { mode: "replace", text: "Saved-Agent replacement authority." },
      },
      getPromptHints: () => ({ oppiDocsPrompt: { enabled: true } }),
      getMobileOutputGuideSettings: () => ({ enabled: true, revision: 1 }),
      onEvent: () => {},
      onEnd: () => {},
    });

    try {
      const resourceLoader = (
        backend as unknown as {
          runtime: { services: { resourceLoader: PiSdk.ResourceLoader } };
        }
      ).runtime.services.resourceLoader;
      expect(resourceLoader.getSystemPrompt()).toBe("Saved-Agent replacement authority.");
      expect(resourceLoader.getAppendSystemPrompt()).toEqual([
        buildOppiSystemPromptAppend(),
        "Workspace-specific note.",
      ]);
      expect(resourceLoader.getAppendSystemPrompt()).not.toContain(buildMobileOutputGuide());
    } finally {
      await backend.dispose();
    }
  });

  it("orders the docs hint, CLI hint, workspace prompt, then the guide in host sessions", async () => {
    cwd = mkdtempSync(join(tmpdir(), "oppi-docs-prompt-"));
    mkdirSync(cwd, { recursive: true });
    writeFileSync(join(cwd, "README.md"), "# Workspace\n");

    const backend = await SdkBackend.create({
      session: makeSession(),
      workspace: {
        id: "w1",
        name: "Docs Prompt Test",
        runtime: "host",
        hostMount: cwd,
        systemPrompt: "Workspace-specific note.",
      } as Workspace,
      getPromptHints: () => ({
        oppiDocsPrompt: { enabled: true },
        oppiCliPrompt: { enabled: true },
      }),
      getMobileOutputGuideSettings: () => ({ enabled: true, revision: 1 }),
      onEvent: () => {},
      onEnd: () => {},
    });

    try {
      const resourceLoader = (
        backend as unknown as {
          runtime: { services: { resourceLoader: PiSdk.ResourceLoader } };
        }
      ).runtime.services.resourceLoader;
      expect(resourceLoader.getAppendSystemPrompt()).toEqual([
        buildOppiSystemPromptAppend(),
        OPPI_CLI_SYSTEM_PROMPT_HINT,
        "Workspace-specific note.",
        buildMobileOutputGuide(),
      ]);
    } finally {
      await backend.dispose();
    }
  });
});

// The guide is prompt text paid on every session, so the document grammar is a few lines: a file
// shows in place with ![[path]], a chart reads `data.url` or `data.values`, and a layout div puts
// blocks side by side. It never teaches fence attributes the app does not read, nor a command only
// this repo's checkout has.
describe("Mobile Output Guide document grammar", () => {
  it("teaches embeds, both routes to a chart's data and layout divs, and nothing the app ignores", () => {
    const guide = buildMobileOutputGuide();
    const lines = guide.split("\n");
    const block = lines.find((line) => line.startsWith("- ```vega-lite"));
    expect(block).toContain("data.url");
    expect(block).toContain("data.values");
    const embeds = lines.find((line) => line.includes("![[path]]"));
    expect(embeds).toContain("CSV/TSV tables");
    expect(embeds).toContain("GeoJSON/TopoJSON maps");
    // One rule for both readings agents mix up: a file beside the note, in an embed and a data.url.
    expect(embeds).toContain("`./data/x.csv`");
    expect(embeds).toContain("data.url");
    expect(embeds).toContain("`~/…`");
    expect(guide).toContain("::: {layout-ncol=2}");
    for (const removed of ["src=", "id=", "select=", '"name"'])
      expect(guide, `the guide teaches ${removed}`).not.toContain(removed);
    expect(lines.filter((line) => line.includes("check-view.ts"))).toEqual([]);
  });
});

// The guide teaches agents the oppi:// links they write. Each one, with its placeholders filled, must
// be a decoding vector in protocol/links.json, whose every vector Apple PaneLinkCodecTests decodes:
// a link the guide shows always opens in the app.
describe("Mobile Output Guide links", () => {
  const SAMPLES: Record<string, string> = {
    "full-session-id": "11111111-1111-4111-8111-111111111111",
  };
  const vectors = (
    JSON.parse(readFileSync(new URL("../../protocol/links.json", import.meta.url), "utf8")) as {
      vectors: { input: string; route?: unknown }[];
    }
  ).vectors;

  it("shows only links the app's link codec decodes", () => {
    const links = buildMobileOutputGuide().match(/oppi:\/\/[^\s)]+/g) ?? [];
    expect(links.length).toBeGreaterThan(0);
    for (const link of links) {
      const example = link.replace(/<([^>]+)>/g, (_, name: string) => {
        const sample = SAMPLES[name];
        if (sample === undefined) throw new Error(`No sample value for <${name}> in ${link}`);
        return sample;
      });
      const vector = vectors.find((candidate) => candidate.input === example);
      expect(
        vector?.route,
        `${example} is not a decoding vector in protocol/links.json`,
      ).toBeDefined();
    }
  });
});
