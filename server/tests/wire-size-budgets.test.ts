/**
 * Deterministic wire-size budgets for the Apple client's hot paths.
 *
 * Uses the server's real projection, broadcast, route, and durable-stream code paths
 * against a fixed-seed synthetic 300-turn session and 50-session workspace.
 */

import { EventEmitter } from "node:events";
import { createServer, request as httpRequest, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { join } from "node:path";
import { brotliDecompressSync } from "node:zlib";

import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxText,
  fauxThinking,
  fauxToolCall,
  type FauxProviderHandle,
} from "@earendil-works/pi-ai/providers/faux";
import { ModelRuntime } from "@earendil-works/pi-coding-agent";
import {
  Harness,
  createRegistry,
  defineExtension,
  defineTool,
  type Conversation,
  type ConversationId,
  type JsonObject,
} from "@earendil-works/pi-durable";
import { NodeExecutionEnv } from "@earendil-works/pi-durable/env/node";
import { openNodeSqliteStorage } from "@earendil-works/pi-durable/storage/sqlite/node";
import { CodingTools } from "@earendil-works/pi-durable/tools";
import { obj, str } from "@earendil-works/pi-schema";
import { afterAll, beforeAll, describe, expect, it, vi } from "vitest";
import { WebSocket } from "ws";

import { AppEventStreamMux } from "../src/app-event-stream.js";
import { DevicePairing } from "../src/device-pairing.js";
import { tellClassicFrame } from "../src/durable-backend.js";
import { DurableClassicEvents } from "../src/durable-classic-events.js";
import {
  CONVERSATION_FRAME_INTERVAL_MS,
  CONVERSATION_OLDER_LIMIT,
  CONVERSATION_SNAPSHOT_LIMIT,
  attachConversationStream,
  readOlderConversationEntries,
} from "../src/durable-conversation-stream.js";
import { EventRing } from "../src/event-ring.js";
import { DEFAULT_ICON_CHOICE } from "../src/icon-choice.js";
import { MobileRendererRegistry } from "../src/mobile-renderer.js";
import { PiTuiMirrorRuntime } from "../src/pi-tui-mirror-runtime.js";
import { ProviderAuthManager } from "../src/provider-auth/provider-auth-manager.js";
import { RouteHandler } from "../src/routes/index.js";
import type { RouteContext } from "../src/routes/types.js";
import { SessionRuntimes } from "../src/runtime-router.js";
import { ServerResourceService } from "../src/server-resource-service.js";
import {
  SessionAgentEventCoordinator,
  type SessionAgentEventState,
} from "../src/session-agent-events.js";
import {
  SessionBroadcaster,
  type BroadcastSessionState,
  type SessionCatchUpResponse,
  type SessionMessageSubscriber,
} from "../src/session-broadcast.js";
import { SessionEventProcessor } from "../src/session-events.js";
import { SessionTurnCoordinator } from "../src/session-turns.js";
import { SessionManager } from "../src/sessions.js";
import { SkillRegistry } from "../src/skills.js";
import { Storage } from "../src/storage.js";
import { BoundSessionStreamMux, type StreamContext } from "../src/stream.js";
import { ToolOutputSnapshots } from "../src/tool-output-sidecar.js";
import { TurnDedupeCache } from "../src/turn-cache.js";
import type {
  ConversationStreamServerMessage,
  ServerMessage,
  Session,
  SessionSummary,
  Workspace,
} from "../src/types.js";
import { makeUnconfiguredVoiceBackendHealth } from "./harness/route-test-helpers.js";
import { makeTempDir } from "./harness/temp-dir.js";

// ─── Wire-size budgets ───

interface WireBudget {
  scenario: string;
  /** Maximum raw serialized UTF-8 bytes the app receives for this path. */
  budgetBytes: number;
  /** Maximum bytes of an HTTP JSON body the server sends Brotli-encoded to `accept-encoding: br`. */
  brotliBudgetBytes?: number;
}

/**
 * Budgets are today's measured values rounded up by ~5%.
 * When a change shrinks a path, lower its budget in the same commit so future
 * work cannot silently regress the win.
 */
const WIRE_SIZE_BUDGETS = [
  { scenario: "durable_cold_open_snapshot", budgetBytes: 291_600 },
  { scenario: "durable_older_page", budgetBytes: 291_400 },
  { scenario: "http_sessions_recent", budgetBytes: 79_600, brotliBudgetBytes: 4_950 },
  { scenario: "http_workspace_sessions", budgetBytes: 79_600, brotliBudgetBytes: 5_000 },
  { scenario: "app_event_stream_connect", budgetBytes: 128 },
  { scenario: "classic_turn_stream", budgetBytes: 120_800 },
  { scenario: "durable_turn_stream", budgetBytes: 99_700 },
  {
    scenario: "classic_reconnect_catchup_20_events",
    budgetBytes: 7_500,
    brotliBudgetBytes: 1_750,
  },
  { scenario: "durable_resume_20_entries", budgetBytes: 78_300 },
] as const satisfies readonly WireBudget[];

/** The app's `attach.previewBytes` for snapshots, resumes and older pages (`ChatSessionManager.tracePagePreviewBytes`). */
const APP_TRACE_PAGE_PREVIEW_BYTES = 4096;

type ScenarioName = (typeof WIRE_SIZE_BUDGETS)[number]["scenario"];

const BUDGET_BY_SCENARIO = new Map<ScenarioName, WireBudget>(
  WIRE_SIZE_BUDGETS.map((entry) => [entry.scenario, entry]),
);

// ─── Deterministic synthetic generators ───

const SEED = 0x4e45_4f4e;
const FIXED_TIMESTAMP_MS = 1_770_000_000_000;
const FIXED_WORKSPACE_ID = "wireBudg";
const LONG_SESSION_TURNS = 300;
const WORKSPACE_SESSION_COUNT = 50;
const DURABLE_RESUME_BEHIND_ENTRIES = 20;

/** Classic events a durable session's socket must not receive (`restatedByConversationStream`). */
const RESTATED_CLASSIC_EVENTS = new Set([
  "text_delta",
  "thinking_delta",
  "message_end",
  "tool_start",
  "tool_update",
  "tool_output",
  "tool_end",
  "custom_card",
  "compaction_start",
  "compaction_end",
  "retry_start",
  "retry_end",
  "queue_state",
  "queue_item_started",
  "cache_miss",
]);

function useFakeDateOnly(): void {
  vi.useFakeTimers({ toFake: ["Date"] });
  vi.setSystemTime(FIXED_TIMESTAMP_MS);
}

/** Mulberry32 deterministic PRNG so measurements never drift across runs. */
function makeRng(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b_79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4_294_967_296;
  };
}

const TOKENS = [
  "session",
  "stream",
  "timeline",
  "workspace",
  "diff",
  "render",
  "socket",
  "buffer",
  "commit",
  "handler",
  "reducer",
  "snapshot",
  "cursor",
  "projection",
  "cache",
  "delta",
  "frame",
  "status",
  "guard",
  "module",
  "route",
  "client",
  "server",
  "payload",
  "encoder",
  "header",
  "verify",
  "branch",
  "worker",
  "index",
];

function nextInt(rng: () => number, min: number, maxInclusive: number): number {
  return min + Math.floor(rng() * (maxInclusive - min + 1));
}

function syntheticProse(rng: () => number, targetBytes: number, prefix: string): string {
  const parts: string[] = [prefix];
  let len = Buffer.byteLength(prefix, "utf8");
  let sentence = 0;
  while (len < targetBytes) {
    const words: string[] = [];
    const wordCount = nextInt(rng, 8, 14);
    for (let i = 0; i < wordCount; i += 1) {
      words.push(TOKENS[nextInt(rng, 0, TOKENS.length - 1)]!);
    }
    const line = `Step ${sentence}: ${words.join(" ")} (#${nextInt(rng, 100, 9999)}).\n`;
    parts.push(line);
    len += Buffer.byteLength(line, "utf8");
    sentence += 1;
  }
  return parts.join("").slice(0, targetBytes);
}

function syntheticBashOutput(rng: () => number, targetBytes: number, runId: number): string {
  const lines: string[] = [`$ npm test -- --run suite-${runId}\n`];
  let len = Buffer.byteLength(lines[0]!, "utf8");
  let idx = 0;
  while (len < targetBytes) {
    const mod = TOKENS[nextInt(rng, 0, TOKENS.length - 1)]!;
    const sub = TOKENS[nextInt(rng, 0, TOKENS.length - 1)]!;
    const ms = nextInt(rng, 1, 450);
    const line = ` ✓ tests/${mod}-${sub}.test.ts > handles ${mod} case #${idx} (${ms}ms) [${nextInt(rng, 1000, 9999)}]\n`;
    lines.push(line);
    len += Buffer.byteLength(line, "utf8");
    idx += 1;
  }
  return lines.join("").slice(0, targetBytes);
}

function syntheticReadOutput(rng: () => number, targetBytes: number, filePath: string): string {
  const lines: string[] = [`// ${filePath}\n`];
  let len = Buffer.byteLength(lines[0]!, "utf8");
  let lineNo = 1;
  while (len < targetBytes) {
    const fn = TOKENS[nextInt(rng, 0, TOKENS.length - 1)]!;
    const arg = TOKENS[nextInt(rng, 0, TOKENS.length - 1)]!;
    const line = `${String(lineNo).padStart(4, " ")}: export function ${fn}_${lineNo}(${arg}: number): number { return (${arg} * ${nextInt(rng, 3, 97)}) + ${lineNo}; }\n`;
    lines.push(line);
    len += Buffer.byteLength(line, "utf8");
    lineNo += 1;
  }
  return lines.join("").slice(0, targetBytes);
}

function syntheticEditDiff(
  rng: () => number,
  targetBytes: number,
  filePath: string,
): {
  oldText: string;
  newText: string;
  diff: string;
} {
  const blockCount = Math.max(4, Math.floor(targetBytes / 180));
  const oldLines: string[] = [];
  const newLines: string[] = [];
  const diffLines: string[] = [`--- a/${filePath}`, `+++ b/${filePath}`];
  for (let i = 0; i < blockCount; i += 1) {
    const k = TOKENS[nextInt(rng, 0, TOKENS.length - 1)]!;
    const v1 = nextInt(rng, 100, 999);
    const v2 = v1 + nextInt(rng, 1, 50);
    const oldLine = `const ${k}_${i} = computeValue(${v1}, "${TOKENS[nextInt(rng, 0, TOKENS.length - 1)]}");`;
    const newLine = `const ${k}_${i} = computeValue(${v2}, "${TOKENS[nextInt(rng, 0, TOKENS.length - 1)]}");`;
    oldLines.push(oldLine);
    newLines.push(newLine);
    diffLines.push(`-${String(i + 10).padStart(3, " ")} ${oldLine}`);
    diffLines.push(`+${String(i + 10).padStart(3, " ")} ${newLine}`);
  }
  return {
    oldText: oldLines.join("\n"),
    newText: newLines.join("\n"),
    diff: diffLines.join("\n").slice(0, targetBytes),
  };
}

class RecordingWebSocket extends EventEmitter {
  readyState: number = WebSocket.OPEN;
  readonly rawFrames: string[] = [];

  send(data: string | Buffer): void {
    this.rawFrames.push(typeof data === "string" ? data : data.toString("utf8"));
  }

  ping(): void {}

  terminate(): void {
    this.readyState = WebSocket.CLOSED;
  }

  close(code = 1000): void {
    this.readyState = WebSocket.CLOSED;
    this.emit("close", code, Buffer.from(""));
  }

  totalBytes(): number {
    return this.rawFrames.reduce((sum, frame) => sum + Buffer.byteLength(frame, "utf8"), 0);
  }
}

/**
 * Typed SessionManager subclass for route and focused-stream fixtures so RouteContext and
 * StreamContext stay strictly typed without `as unknown as` casts.
 */
interface BenchSessionOverrides {
  activeById: ReadonlyMap<string, Session>;
  broadcaster?: SessionBroadcaster;
  subscribersBySessionId?: ReadonlyMap<string, Set<SessionMessageSubscriber>>;
  connectedIds?: ReadonlySet<string>;
}

class BenchSessionManager extends SessionManager {
  constructor(
    storage: Storage,
    private readonly bench: BenchSessionOverrides,
  ) {
    super(storage);
  }

  override getActiveSessionIds(): Set<string> {
    return new Set(this.bench.activeById.keys());
  }

  override getActiveSession(sessionId: string): Session | undefined {
    return this.bench.activeById.get(sessionId);
  }

  override isSessionConnected(sessionId: string): boolean {
    return this.bench.connectedIds?.has(sessionId) ?? this.bench.activeById.has(sessionId);
  }

  override async startSession(sessionId: string): Promise<Session> {
    const active = this.bench.activeById.get(sessionId);
    if (!active) throw new Error(`Bench session not found: ${sessionId}`);
    return active;
  }

  override subscribe(sessionId: string, callback: SessionMessageSubscriber): () => void {
    const set = this.bench.subscribersBySessionId?.get(sessionId);
    if (!set) return () => {};
    set.add(callback);
    return () => set.delete(callback);
  }

  override subscribeStartupUI(): () => void {
    return () => {};
  }

  override getCurrentSeq(sessionId: string): number {
    return this.bench.broadcaster?.getCurrentSeq(sessionId) ?? 0;
  }

  override getCatchUp(sessionId: string, sinceSeq: number): SessionCatchUpResponse | null {
    return this.bench.broadcaster?.getCatchUp(sessionId, sinceSeq) ?? null;
  }

  override getPendingUIRequestMessages(): ServerMessage[] {
    return [];
  }

  override async awaitsNextTurn(): Promise<boolean> {
    return false;
  }
}

function makeTurnPayloads(): {
  thinkingText: string;
  answerText: string;
  bashOutput: string;
} {
  const rng = makeRng(SEED ^ 0x55aa_1234);
  return {
    thinkingText: syntheticProse(rng, 2_048, "Turn thinking: "),
    answerText: syntheticProse(rng, 4_096, "Turn answer: "),
    bashOutput: syntheticBashOutput(rng, 20_480, 99),
  };
}

/**
 * GET as the app does (`accept-encoding: br`): `brotliBytes` is the body as received, `raw` the
 * decoded JSON.
 */
function httpGetBrotli(
  port: number,
  path: string,
): Promise<{ status: number; raw: Buffer; brotliBytes: number }> {
  return new Promise((resolve, reject) => {
    const headers = { "accept-encoding": "br" };
    const req = httpRequest({ host: "127.0.0.1", port, path, method: "GET", headers }, (res) => {
      const chunks: Buffer[] = [];
      res.on("data", (chunk: Buffer) => chunks.push(chunk));
      res.on("end", () => {
        const body = Buffer.concat(chunks);
        const encoding = res.headers["content-encoding"];
        if (encoding !== "br") {
          reject(new Error(`${path}: expected a Brotli body, got ${encoding ?? "identity"}`));
          return;
        }
        resolve({
          status: res.statusCode ?? 0,
          raw: brotliDecompressSync(body),
          brotliBytes: body.length,
        });
      });
      res.on("error", reject);
    });
    req.on("error", reject);
    req.end();
  });
}

// ─── Shared synthetic fixtures & measurements ───

interface Measurement {
  scenario: ScenarioName;
  measuredBytes: number;
  budgetBytes: number;
  brotliBytes?: number;
  brotliBudgetBytes?: number;
  note: string;
}

const measurements: Measurement[] = [];

function recordAndAssert(
  scenario: ScenarioName,
  measuredBytes: number,
  note: string,
  brotliBytes?: number,
): void {
  const budget = BUDGET_BY_SCENARIO.get(scenario)!;
  measurements.push({
    scenario,
    measuredBytes,
    budgetBytes: budget.budgetBytes,
    ...(brotliBytes !== undefined ? { brotliBytes } : {}),
    ...(budget.brotliBudgetBytes !== undefined
      ? { brotliBudgetBytes: budget.brotliBudgetBytes }
      : {}),
    note,
  });
  expect(measuredBytes, `${scenario} raw bytes exceeded budget`).toBeLessThanOrEqual(
    budget.budgetBytes,
  );
  if (budget.brotliBudgetBytes !== undefined && brotliBytes !== undefined) {
    expect(brotliBytes, `${scenario} Brotli bytes exceeded budget`).toBeLessThanOrEqual(
      budget.brotliBudgetBytes,
    );
  }
}

let tempDir: string;
let faux: FauxProviderHandle;
let durableHarness: Harness;
let durableConversation: Conversation;
let durableTurnConversation: Conversation;
let snapshotFirstEntryId = 0;
let snapshotLastEntryId = 0;
let resumeAfterEntryId = 0;

let storage: Storage;
let routeSessions: BenchSessionManager;
let workspace: Workspace;
let httpServer: Server;
let httpPort: number;
let workspaceSessions: Session[];
let sessionListNowMs: number;
let catchUpBroadcaster: SessionBroadcaster;
let catchUpSession: Session;
const durableTurnPayloads = makeTurnPayloads();

beforeAll(async () => {
  useFakeDateOnly();
  tempDir = makeTempDir("oppi-wire-size-budgets-");
  const rng = makeRng(SEED);

  // 1. Seed a 300-turn durable conversation + a faux-provider Harness for live durable turns.
  const models = await ModelRuntime.create({
    authPath: join(tempDir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(tempDir, "models-cache.json"),
    refreshOnCreate: false,
  });
  faux = fauxProvider({
    api: "faux-wire-budget",
    tokensPerSecond: 200,
    tokenSize: { min: 5, max: 5 },
    models: [{ id: "faux-1", name: "Faux Model", reasoning: true }],
  });
  models.registerNativeProvider(faux.provider);
  await models.setRuntimeApiKey("faux", "test-only-faux-credential");
  await models.refresh({ allowNetwork: false });

  // Deterministic 20 KB tool (never spawns real bash), streaming 4 progressive chunks.
  const benchBashTool = defineTool({
    name: "bash",
    description: "Deterministic synthetic bash tool for wire-size budget measurements.",
    parameters: obj({ command: str() }, { open: true }),
    async execute(_args, api) {
      const output = durableTurnPayloads.bashOutput;
      for (let step = 0; step < 4; step += 1) {
        const start = Math.floor((output.length * step) / 4);
        const end = Math.floor((output.length * (step + 1)) / 4);
        await new Promise<void>((resolve) => setTimeout(resolve, 200));
        api.output(output.slice(start, end));
      }
      return { output: [{ type: "text", text: output }] };
    },
  });
  const registry = createRegistry();
  const codingWithoutBash = (CodingTools.tools ?? []).filter((tool) => tool.name !== "bash");
  registry.install(
    defineExtension({
      name: "wire-bench-tools",
      tools: [...codingWithoutBash, benchBashTool],
    }),
  );

  durableHarness = await Harness.open(
    await openNodeSqliteStorage(join(tempDir, "durable-long.sqlite")),
    {
      models,
      registry,
      now: () => Date.now(),
      env: () => new NodeExecutionEnv({ cwd: tempDir }),
      settings: { compaction: { enabled: false } },
    },
    context,
  );
  durableConversation = await durableHarness.createConversation(
    {
      ownership: { kind: "ownerless" },
      agent: {
        model: { provider: "anthropic", modelId: "claude-sonnet-4-20250514" },
        tools: [...codingWithoutBash, benchBashTool],
        cwd: tempDir,
      },
    },
    context,
  );
  durableTurnConversation = await durableHarness.createConversation(
    {
      ownership: { kind: "ownerless" },
      agent: {
        model: { provider: "faux", modelId: "faux-1" },
        tools: [benchBashTool],
        cwd: tempDir,
      },
    },
    context,
  );

  const toolKinds = ["bash", "read", "edit"] as const;
  await durableConversation.commit(async (tx) => {
    for (let turn = 0; turn < LONG_SESSION_TURNS; turn += 1) {
      const ts = FIXED_TIMESTAMP_MS + turn * 15_000;
      const toolKind = toolKinds[turn % toolKinds.length]!;
      const toolCallId = `call_${String(turn).padStart(4, "0")}`;
      // Skew sizes deterministically across 2 KB - 60 KB (realistic heavy + light mix).
      const roll = rng();
      const toolBytes =
        roll < 0.55
          ? nextInt(rng, 2_000, 10_000)
          : roll < 0.85
            ? nextInt(rng, 10_001, 28_000)
            : nextInt(rng, 28_001, 60_000);

      await tx.appendEntry(durableConversation.id, {
        kind: "pi.user",
        model: [
          {
            role: "user",
            content: `Turn ${turn}: inspect ${toolKind} behavior in src/module-${turn % 17}.ts and verify wire budgets.`,
            timestamp: ts,
          },
        ],
      });

      const filePath = `src/features/module-${turn % 17}.ts`;
      const thinkingText = syntheticProse(rng, nextInt(rng, 250, 900), `Thinking ${turn}: `);
      const answerText = syntheticProse(rng, nextInt(rng, 200, 700), `Summary ${turn}: `);

      let args: JsonObject;
      let resultText: string;
      let details: JsonObject | undefined;
      if (toolKind === "bash") {
        args = { command: `npm test -- --run suite-${turn}` };
        resultText = syntheticBashOutput(rng, toolBytes, turn);
      } else if (toolKind === "read") {
        args = { path: filePath, offset: 1, limit: 250 };
        resultText = syntheticReadOutput(rng, toolBytes, filePath);
      } else {
        const edited = syntheticEditDiff(rng, Math.min(toolBytes, 12_000), filePath);
        args = { path: filePath, oldText: edited.oldText, newText: edited.newText };
        resultText = `Successfully replaced text in ${filePath}.`;
        details = { diff: edited.diff, firstChangedLine: 10 };
      }

      await tx.appendEntry(durableConversation.id, {
        kind: "pi.assistant",
        model: [
          {
            role: "assistant",
            content: [
              { type: "thinking", thinking: thinkingText },
              { type: "text", text: answerText },
              { type: "toolCall", id: toolCallId, name: toolKind, arguments: args },
            ],
            api: "anthropic-messages",
            provider: "anthropic",
            model: "claude-sonnet-4-20250514",
            usage: {
              input: 12_000 + turn * 200,
              output: 450,
              cacheRead: 8_000,
              cacheWrite: 0,
              totalTokens: 20_450 + turn * 200,
              cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
            },
            stopReason: "toolUse",
            timestamp: ts + 1_000,
          },
        ],
      });

      await tx.appendEntry(durableConversation.id, {
        kind: "pi.tool-result",
        model: [
          {
            role: "toolResult",
            toolCallId,
            toolName: toolKind,
            content: [{ type: "text", text: resultText }],
            isError: false,
            ...(details ? { details } : {}),
            timestamp: ts + 3_000,
          },
        ],
      });
    }
  }, context);

  const activeEntries = (await durableConversation.context(context)).entries;
  snapshotLastEntryId = activeEntries.at(-1)!.id;
  snapshotFirstEntryId = activeEntries[activeEntries.length - CONVERSATION_SNAPSHOT_LIMIT]!.id;
  resumeAfterEntryId = activeEntries[activeEntries.length - 1 - DURABLE_RESUME_BEHIND_ENTRIES]!.id;

  // 2. Seed a real SQLite Storage with 1 workspace (fixed ID) and 50 realistic sessions
  //    (45 server-durable = default engine, 5 classic).
  const dataDir = join(tempDir, "oppi-data");
  storage = new Storage(dataDir);
  storage.mutateConfig(() => ({
    experimental: { serverDurable: true },
  }));
  sessionListNowMs = Date.now();
  workspace = {
    id: FIXED_WORKSPACE_ID,
    name: "Oppi Monorepo",
    description: "Primary workspace for wire-size budget regression checks",
    icon: DEFAULT_ICON_CHOICE,
    systemPromptMode: "append",
    hostMount: tempDir,
    runtime: "host",
    createdAt: sessionListNowMs - 86_400_000,
    updatedAt: sessionListNowMs - 86_400_000,
  };
  storage.saveWorkspace(workspace);

  workspaceSessions = [];
  for (let i = 0; i < WORKSPACE_SESSION_COUNT; i += 1) {
    const id = `sess-${String(i).padStart(3, "0")}`;
    const status: Session["status"] = i === 0 ? "busy" : i < 3 ? "ready" : "stopped";
    // Keep 45/50 (90%) sessions server-durable (default engine); leave sess-002 (active) and
    // 4 stopped sessions classic so classic catch-up also uses an authentic classic fixture.
    const isDurable = i !== 2 && i < 46;
    const touchedCount = nextInt(rng, 4, 32);
    const changedFiles = Array.from(
      { length: touchedCount },
      (_, idx) => `server/src/features/area-${(i + idx) % 12}/file-${idx}.ts`,
    );
    const lastActivity = sessionListNowMs - (i + 1) * 60_000;
    const session: Session = {
      id,
      workspaceId: workspace.id,
      workspaceName: workspace.name,
      name: `Refactor ${TOKENS[i % TOKENS.length]} pipeline #${i}`,
      status,
      programStatus:
        status === "busy"
          ? { state: "working", message: "Running unit test suite", since: lastActivity - 30_000 }
          : status === "ready"
            ? { state: "idle", since: lastActivity }
            : { state: "done", message: "Completed wire audit", since: lastActivity },
      createdAt: lastActivity - 1_800_000,
      lastActivity,
      model: "anthropic/claude-sonnet-4-20250514",
      thinkingLevel: "medium",
      messageCount: nextInt(rng, 6, 90),
      tokens: {
        input: nextInt(rng, 10_000, 180_000),
        output: nextInt(rng, 1_500, 24_000),
        cacheRead: nextInt(rng, 20_000, 250_000),
        cacheWrite: nextInt(rng, 2_000, 18_000),
      },
      contextTokens: nextInt(rng, 18_000, 140_000),
      contextWindow: 200_000,
      cost: Number((0.05 + i * 0.03).toFixed(4)),
      firstMessage: `Inspect ${TOKENS[i % TOKENS.length]} wire payloads and trim redundant fields`,
      lastMessage: `Updated ${touchedCount} files and verified tests pass cleanly.`,
      changeStats: {
        mutatingToolCalls: touchedCount + 4,
        filesChanged: touchedCount,
        changedFiles,
        compactionCount: i % 4 === 0 ? 1 : 0,
      },
      ...(isDurable ? { serverDurable: { storeId: id, conversationId: 1 } } : {}),
      launch: {
        source: "agent",
        agentId: "agent-perf",
        agentVersion: 2,
        agentIcon: { kind: "symbol", name: "bolt.fill" },
        status: "accepted",
        requestedAt: lastActivity - 1_805_000,
      },
    };
    storage.saveSession(session);
    workspaceSessions.push(session);
  }

  // 3. Seed a live SessionBroadcaster with 20 realistic missed classic events for catch-up.
  catchUpSession = structuredClone(workspaceSessions[2]!);
  const catchUpActive: BroadcastSessionState = {
    session: catchUpSession,
    subscribers: new Set(),
    seq: 0,
    runtimeEpoch: "epoch-wire-budget",
    eventRing: new EventRing(500),
  };
  const catchUpMap = new Map([[catchUpSession.id, catchUpActive]]);
  catchUpBroadcaster = new SessionBroadcaster({
    getActiveSession: (key) => catchUpMap.get(key),
    emitSessionEvent: () => {},
    saveSession: () => {},
  });

  const missedEvents: ServerMessage[] = [
    { type: "agent_start" },
    ...Array.from({ length: 8 }, (_, idx): ServerMessage[] => {
      const callId = `missed_call_${String(idx).padStart(2, "0")}`;
      const tool = idx % 2 === 0 ? "bash" : "read";
      const args =
        tool === "bash"
          ? { command: `npx vitest run tests/module-${idx}.test.ts` }
          : { path: `server/src/module-${idx}.ts`, offset: 1, limit: 120 };
      return [
        {
          type: "tool_start",
          tool,
          args,
          toolCallId: callId,
          callSegments: [
            { text: `${tool} `, style: "bold" },
            { text: `module-${idx}`, style: "accent" },
          ],
        },
        {
          type: "tool_end",
          tool,
          toolCallId: callId,
          isError: false,
          resultSegments: [{ text: "ok", style: "success" }],
          outputAvailability: { complete: true, totalBytes: 4096 },
        },
      ];
    }).flat(),
    {
      type: "message_end",
      role: "assistant",
      content: syntheticProse(rng, 900, "Reconnect summary: "),
      assistantContent: [
        {
          kind: "thinking",
          contentIndex: 0,
          content: syntheticProse(rng, 450, "Reconnect reasoning: "),
        },
        {
          kind: "text",
          contentIndex: 1,
          content: syntheticProse(rng, 900, "Reconnect summary: "),
        },
      ],
    },
    { type: "agent_end" },
    { type: "agent_settled" },
  ];
  expect(missedEvents).toHaveLength(20);
  for (const event of missedEvents) {
    catchUpBroadcaster.broadcast(catchUpSession.id, event);
  }

  // 4. Stand up an in-process HTTP server backed by the real RouteHandler and typed RouteContext.
  const activeById = new Map(workspaceSessions.slice(0, 3).map((s) => [s.id, s]));
  routeSessions = new BenchSessionManager(storage, {
    activeById,
    broadcaster: catchUpBroadcaster,
  });
  const piTuiMirror = new PiTuiMirrorRuntime(storage, {
    mobileRenderers: routeSessions.mobileRenderer,
  });
  const sessionRuntimes = new SessionRuntimes(storage, routeSessions, piTuiMirror);
  const routeCtx: RouteContext = {
    storage,
    sessions: routeSessions,
    sessionRuntimes,
    skillRegistry: new SkillRegistry([]),
    serverResources: new ServerResourceService({
      dataDir,
      agentDir: join(tempDir, "agent"),
    }),
    providerAuth: new ProviderAuthManager({ modelRuntime: models }),
    ensureSessionContextWindow: (s) => s,
    resolveWorkspaceForSession: (s) => (s.workspaceId === workspace.id ? workspace : undefined),
    refreshModelCatalog: async () => {},
    getModelCatalog: () => [],
    voiceBackendHealth: makeUnconfiguredVoiceBackendHealth(),
    serverStartedAt: FIXED_TIMESTAMP_MS,
    serverVersion: "0.0.0-test",
    piVersion: "0.0.0-test",
    pairing: new DevicePairing({ storage }),
  };

  const router = new RouteHandler(routeCtx);
  httpServer = createServer((req, res) => {
    const url = new URL(req.url ?? "/", "http://127.0.0.1");
    void router.dispatch(req.method ?? "GET", url.pathname, url, req, res, { kind: "owner" });
  });
  await new Promise<void>((resolve) => httpServer.listen(0, "127.0.0.1", resolve));
  httpPort = (httpServer.address() as AddressInfo).port;
});

afterAll(async () => {
  vi.useRealTimers();
  if (httpServer) {
    await new Promise<void>((resolve) => httpServer.close(() => resolve()));
  }
  await routeSessions?.close();
  await durableHarness?.close(context);

  // Print measured-vs-budget summary table to test output.
  if (measurements.length > 0) {
    const header =
      "scenario                            | measured (B) | budget (B)   | headroom | brotli (B) | br budget | note";
    const sep =
      "------------------------------------+--------------+--------------+----------+------------+-----------+-----";
    const rows = measurements.map((m) => {
      const pct = (((m.budgetBytes - m.measuredBytes) / m.budgetBytes) * 100).toFixed(1);
      const br = m.brotliBytes !== undefined ? String(m.brotliBytes).padStart(10) : "         -";
      const brBudget =
        m.brotliBudgetBytes !== undefined ? String(m.brotliBudgetBytes).padStart(9) : "        -";
      return `${m.scenario.padEnd(35)} | ${String(m.measuredBytes).padStart(12)} | ${String(m.budgetBytes).padStart(12)} | ${(pct + "%").padStart(8)} | ${br} | ${brBudget} | ${m.note}`;
    });
    process.stdout.write(`\n[wire-size-budgets]\n${header}\n${sep}\n${rows.join("\n")}\n\n`);
  }
});

// ─── Tests ───

describe("wire-size budgets", () => {
  it("1. durable conversation stream cold open: first snapshot frame", async () => {
    const frames: ConversationStreamServerMessage[] = [];
    const sub = await attachConversationStream({
      harness: durableHarness,
      conversationId: durableConversation.id as ConversationId,
      renderers: new MobileRendererRegistry(),
      previewBytes: APP_TRACE_PAGE_PREVIEW_BYTES,
      send: (frame) => frames.push(frame),
    });
    try {
      const snapshot = frames.find((f) => f.type === "snapshot");
      expect(snapshot).toBeDefined();
      if (!snapshot || snapshot.type !== "snapshot") return;
      expect(snapshot.entries.length).toBe(CONVERSATION_SNAPSHOT_LIMIT);
      expect(snapshot.hasOlder).toBe(true);
      expect(snapshot.entries[0]!.id).toBe(snapshotFirstEntryId);
      expect(snapshot.entries.at(-1)!.id).toBe(snapshotLastEntryId);

      const bytes = Buffer.byteLength(JSON.stringify(snapshot), "utf8");
      recordAndAssert("durable_cold_open_snapshot", bytes, `${snapshot.entries.length} entries`);
    } finally {
      sub.dispose();
    }
  });

  it("2. durable conversation stream: one older page", async () => {
    expect(snapshotFirstEntryId).toBeGreaterThan(1);
    const olderFrame = await readOlderConversationEntries({
      harness: durableHarness,
      conversationId: durableConversation.id as ConversationId,
      renderers: new MobileRendererRegistry(),
      beforeEntryId: snapshotFirstEntryId,
      previewBytes: APP_TRACE_PAGE_PREVIEW_BYTES,
    });
    expect(olderFrame.type).toBe("older");
    expect(olderFrame.entries.length).toBe(CONVERSATION_OLDER_LIMIT);
    expect(olderFrame.hasOlder).toBe(true);

    const bytes = Buffer.byteLength(JSON.stringify(olderFrame), "utf8");
    recordAndAssert("durable_older_page", bytes, `${olderFrame.entries.length} entries`);
  });

  it("3a. session inbox: GET /sessions/recent?recentDays=3", async () => {
    const { status, raw, brotliBytes } = await httpGetBrotli(
      httpPort,
      "/sessions/recent?recentDays=3",
    );
    expect(status).toBe(200);
    const parsed = JSON.parse(raw.toString("utf8")) as { sessions: SessionSummary[] };
    expect(parsed.sessions).toHaveLength(WORKSPACE_SESSION_COUNT);
    const durableCount = parsed.sessions.filter((s) => s.engine === "durable").length;
    expect(durableCount).toBe(45);

    recordAndAssert(
      "http_sessions_recent",
      raw.length,
      `${WORKSPACE_SESSION_COUNT} summaries (${durableCount} durable)`,
      brotliBytes,
    );
  });

  it("3b. workspace list: GET /workspaces/:id/sessions", async () => {
    const sinceMs = sessionListNowMs - 3 * 24 * 60 * 60 * 1000;
    const untilMs = sessionListNowMs + 60_000;
    const path = `/workspaces/${workspace.id}/sessions?status=active,stopped&sinceMs=${sinceMs}&untilMs=${untilMs}`;
    const { status, raw, brotliBytes } = await httpGetBrotli(httpPort, path);
    expect(status).toBe(200);
    const parsed = JSON.parse(raw.toString("utf8")) as {
      active: SessionSummary[];
      stopped: SessionSummary[];
    };
    const all = [...parsed.active, ...parsed.stopped];
    expect(all).toHaveLength(WORKSPACE_SESSION_COUNT);
    expect(all.filter((s) => s.engine === "durable")).toHaveLength(45);

    recordAndAssert(
      "http_workspace_sessions",
      raw.length,
      `${parsed.active.length} active, ${parsed.stopped.length} stopped`,
      brotliBytes,
    );
  });

  it("4. app event stream connect: app_events_connected + immediate bootstrap frames", () => {
    const activeSessions = new Map(workspaceSessions.slice(0, 3).map((s) => [s.id, s]));

    const mux = new AppEventStreamMux({
      storage: {
        getSession: (id: string) => storage.getSession(id),
      },
      sessionRuntimes: {
        getActiveSessionIds: () => new Set(activeSessions.keys()),
        getActiveSession: (id: string) => activeSessions.get(id),
        getSessionSnapshot: (id: string) => activeSessions.get(id) ?? storage.getSession(id),
        getPendingUIRequestMessages: () => [],
      },
      ensureSessionContextWindow: (s) => s,
      trackConnection: () => {},
      untrackConnection: () => {},
      now: () => FIXED_TIMESTAMP_MS,
    });

    const ws = new RecordingWebSocket();
    // The app always connects with `resume=1`; a first connect has no cursor to resume from.
    mux.handleWebSocket(ws as unknown as WebSocket, undefined, undefined, {});
    try {
      const parsed = ws.rawFrames.map((raw) => JSON.parse(raw) as { type: string });
      expect(parsed[0]?.type).toBe("app_events_connected");

      recordAndAssert("app_event_stream_connect", ws.totalBytes(), `${ws.rawFrames.length} frames`);
    } finally {
      ws.close();
    }
  });

  it("5a. classic turn stream: one assistant turn (~4 KB text + ~2 KB thinking + 20 KB bash result)", async () => {
    vi.useFakeTimers();
    vi.setSystemTime(FIXED_TIMESTAMP_MS);
    let streamSessions: BenchSessionManager | undefined;
    try {
      const { thinkingText, answerText, bashOutput } = makeTurnPayloads();

      const turnStorage = new Storage(join(tempDir, "classic-turn-data"));
      turnStorage.saveWorkspace(workspace);
      const session: Session = {
        ...structuredClone(workspaceSessions[0]!),
        id: "sess-classic-turn-bench",
        status: "ready",
        contextTokens: 32_000,
        contextWindow: 200_000,
      };
      delete session.serverDurable;
      turnStorage.saveSession(session);

      const subscribers = new Set<SessionMessageSubscriber>();
      const activeBroadcast: BroadcastSessionState = {
        session,
        subscribers,
        seq: 0,
        runtimeEpoch: "epoch-turn-bench",
        eventRing: new EventRing(500),
      };
      const broadcastMap = new Map([[session.id, activeBroadcast]]);
      const broadcaster = new SessionBroadcaster({
        getActiveSession: (key) => broadcastMap.get(key),
        emitSessionEvent: () => {},
        saveSession: () => {},
      });

      const mobileRenderers = new MobileRendererRegistry();
      const eventProcessor = new SessionEventProcessor({
        mobileRenderers,
        storage: turnStorage,
        broadcast: (key, msg) => broadcaster.broadcast(key, msg),
        persistSessionNow: () => {},
        markSessionDirty: () => {},
      });

      const activeState: SessionAgentEventState = {
        session,
        subscribers,
        pendingUIRequests: new Map(),
        toolOutputSnapshots: new ToolOutputSnapshots(),
        toolNames: new Map(),
        streamingToolUpdatesSeen: new Map(),
        shellPreviewLastSent: new Map(),
        toolFullOutputPaths: new Map(),
        cacheMissTracker: {},
        notices: {
          cacheMisses: false,
          cacheWarming: false,
          compactionCosts: false,
          reasoningDrops: false,
        },
        turnCache: new TurnDedupeCache(),
        pendingTurnStarts: [],
      };
      const stateMap = new Map([[session.id, activeState]]);
      const turnCoordinator = new SessionTurnCoordinator({
        broadcast: (key, msg) => broadcaster.broadcast(key, msg),
      });
      const agentEvents = new SessionAgentEventCoordinator({
        getActiveSession: (key) => stateMap.get(key),
        eventProcessor,
        stopCoordinator: { finishPendingStopOnAgentEnd: () => {} },
        turnCoordinator,
        broadcast: (key, msg) => broadcaster.broadcast(key, msg),
        resetIdleTimer: () => {},
      });

      streamSessions = new BenchSessionManager(turnStorage, {
        activeById: new Map([[session.id, session]]),
        broadcaster,
        subscribersBySessionId: new Map([[session.id, subscribers]]),
      });
      const piTuiMirror = new PiTuiMirrorRuntime(turnStorage, {
        mobileRenderers: streamSessions.mobileRenderer,
      });
      const streamRuntimes = new SessionRuntimes(turnStorage, streamSessions, piTuiMirror);

      const streamCtx: StreamContext = {
        storage: turnStorage,
        sessions: streamSessions,
        sessionRuntimes: streamRuntimes,
        resolveWorkspaceForSession: () => workspace,
        ensureSessionContextWindow: (s) => s,
        handleClientMessage: async () => {},
        trackConnection: () => {},
        untrackConnection: () => {},
      };

      const mux = new BoundSessionStreamMux(streamCtx);
      const ws = new RecordingWebSocket();
      await mux.handleWebSocket(workspace.id, session.id, ws as unknown as WebSocket);
      // Clear connect handshake frames so we measure only the assistant turn's streaming traffic.
      ws.rawFrames.length = 0;

      const emit = (event: Record<string, unknown>, advanceMs = 0): void => {
        if (advanceMs > 0) vi.advanceTimersByTime(advanceMs);
        agentEvents.handlePiEvent(session.id, event as never);
      };

      emit({ type: "agent_start" });
      emit({ type: "message_start", message: { role: "assistant", content: [] } });

      // Stream 2 KB thinking in ~20-byte chunks (realistic LLM token cadence).
      const chunkSize = 20;
      for (let off = 0; off < thinkingText.length; off += chunkSize) {
        emit(
          {
            type: "message_update",
            assistantMessageEvent: {
              type: "thinking_delta",
              contentIndex: 0,
              delta: thinkingText.slice(off, off + chunkSize),
            },
          },
          15,
        );
      }

      // Stream bash tool call + 20 KB output across 4 progressive updates + final result.
      const toolCallId = "call_bash_turn";
      const bashArgs = { command: "npm test -- --run suite-99" };
      emit(
        {
          type: "message_update",
          assistantMessageEvent: {
            type: "toolcall_delta",
            contentIndex: 1,
            partial: {
              content: [
                {},
                { type: "toolCall", id: toolCallId, name: "bash", arguments: bashArgs },
              ],
            },
          },
        },
        20,
      );
      emit({ type: "tool_execution_start", toolCallId, toolName: "bash", args: bashArgs }, 20);
      for (let step = 1; step <= 4; step += 1) {
        const partialLen = Math.floor((bashOutput.length * step) / 4);
        emit(
          {
            type: "tool_execution_update",
            toolCallId,
            toolName: "bash",
            partialResult: { content: [{ type: "text", text: bashOutput.slice(0, partialLen) }] },
          },
          200,
        );
      }
      emit(
        {
          type: "tool_execution_end",
          toolCallId,
          toolName: "bash",
          isError: false,
          result: { content: [{ type: "text", text: bashOutput }] },
        },
        50,
      );

      // Stream 4 KB assistant text in ~20-byte chunks.
      for (let off = 0; off < answerText.length; off += chunkSize) {
        emit(
          {
            type: "message_update",
            assistantMessageEvent: {
              type: "text_delta",
              contentIndex: 2,
              delta: answerText.slice(off, off + chunkSize),
            },
          },
          15,
        );
      }

      emit(
        {
          type: "message_end",
          message: {
            role: "assistant",
            content: [
              { type: "thinking", thinking: thinkingText },
              { type: "toolCall", id: toolCallId, name: "bash", arguments: bashArgs },
              { type: "text", text: answerText },
            ],
            usage: {
              input: 32_000,
              output: 1_550,
              cacheRead: 12_000,
              cacheWrite: 0,
              totalTokens: 45_550,
            },
          },
        },
        10,
      );
      emit({ type: "agent_end", messages: [] }, 10);
      vi.advanceTimersByTime(100);

      expect(ws.rawFrames.length).toBeGreaterThan(0);
      expect(
        ws.rawFrames.some((raw) => (JSON.parse(raw) as { type: string }).type === "agent_end"),
      ).toBe(true);
      recordAndAssert("classic_turn_stream", ws.totalBytes(), `${ws.rawFrames.length} frames`);
      ws.close();
    } finally {
      await streamSessions?.close();
      vi.useRealTimers();
      useFakeDateOnly();
    }
  });

  it("5b. durable turn stream: conversation-stream frames + pass-through classic frames", async () => {
    vi.useFakeTimers();
    vi.setSystemTime(FIXED_TIMESTAMP_MS);
    let streamSessions: BenchSessionManager | undefined;
    let classicEvents: DurableClassicEvents | undefined;
    let sub: Awaited<ReturnType<typeof attachConversationStream>> | undefined;
    const ws = new RecordingWebSocket();
    try {
      const { thinkingText, answerText } = durableTurnPayloads;
      faux.setResponses([
        fauxAssistantMessage(
          [
            fauxThinking(thinkingText),
            fauxToolCall(
              "bash",
              { command: "npm test -- --run suite-99" },
              { id: "call_bash_turn" },
            ),
          ],
          { stopReason: "toolUse" },
        ),
        fauxAssistantMessage([fauxText(answerText)], { stopReason: "stop" }),
      ]);

      const turnStorage = new Storage(join(tempDir, "durable-turn-data"));
      turnStorage.saveWorkspace(workspace);
      const session: Session = {
        ...structuredClone(workspaceSessions[0]!),
        id: "sess-durable-turn-bench",
        status: "ready",
        contextTokens: 32_000,
        contextWindow: 200_000,
        serverDurable: {
          storeId: "sess-durable-turn-bench",
          conversationId: durableTurnConversation.id,
        },
      };
      turnStorage.saveSession(session);

      const subscribers = new Set<SessionMessageSubscriber>();
      const activeBroadcast: BroadcastSessionState = {
        session,
        subscribers,
        seq: 0,
        runtimeEpoch: "epoch-durable-turn-bench",
        eventRing: new EventRing(500),
      };
      const broadcastMap = new Map([[session.id, activeBroadcast]]);
      const broadcaster = new SessionBroadcaster({
        getActiveSession: (key) => broadcastMap.get(key),
        emitSessionEvent: () => {},
        saveSession: () => {},
      });

      const mobileRenderers = new MobileRendererRegistry();
      const eventProcessor = new SessionEventProcessor({
        mobileRenderers,
        storage: turnStorage,
        broadcast: (key, msg) => broadcaster.broadcast(key, msg),
        persistSessionNow: () => {},
        markSessionDirty: () => {},
      });
      const activeState: SessionAgentEventState = {
        session,
        subscribers,
        pendingUIRequests: new Map(),
        toolOutputSnapshots: new ToolOutputSnapshots(),
        toolNames: new Map(),
        streamingToolUpdatesSeen: new Map(),
        shellPreviewLastSent: new Map(),
        toolFullOutputPaths: new Map(),
        cacheMissTracker: {},
        notices: {
          cacheMisses: false,
          cacheWarming: false,
          compactionCosts: false,
          reasoningDrops: false,
        },
        turnCache: new TurnDedupeCache(),
        pendingTurnStarts: [],
      };
      const stateMap = new Map([[session.id, activeState]]);
      const turnCoordinator = new SessionTurnCoordinator({
        broadcast: (key, msg) => broadcaster.broadcast(key, msg),
      });
      const agentEvents = new SessionAgentEventCoordinator({
        getActiveSession: (key) => stateMap.get(key),
        eventProcessor,
        stopCoordinator: { finishPendingStopOnAgentEnd: () => {} },
        turnCoordinator,
        broadcast: (key, msg) => broadcaster.broadcast(key, msg),
        resetIdleTimer: () => {},
      });

      streamSessions = new BenchSessionManager(turnStorage, {
        activeById: new Map([[session.id, session]]),
        broadcaster,
        subscribersBySessionId: new Map([[session.id, subscribers]]),
      });
      const piTuiMirror = new PiTuiMirrorRuntime(turnStorage, {
        mobileRenderers: streamSessions.mobileRenderer,
      });
      const streamRuntimes = new SessionRuntimes(turnStorage, streamSessions, piTuiMirror);

      const streamCtx: StreamContext = {
        storage: turnStorage,
        sessions: streamSessions,
        sessionRuntimes: streamRuntimes,
        resolveWorkspaceForSession: () => workspace,
        ensureSessionContextWindow: (s) => s,
        handleClientMessage: async () => {},
        trackConnection: () => {},
        untrackConnection: () => {},
      };

      const mux = new BoundSessionStreamMux(streamCtx);
      await mux.handleWebSocket(workspace.id, session.id, ws as unknown as WebSocket);
      // Clear connect handshake frames; measure only turn traffic.
      ws.rawFrames.length = 0;

      // Wire DurableClassicEvents into SessionAgentEventCoordinator -> BoundSessionStreamMux
      // so every classic frame restatedByConversationStream does NOT drop is measured.
      classicEvents = await DurableClassicEvents.open(
        durableHarness,
        durableTurnConversation,
        () => ({}),
      );
      let classicSettled = false;
      classicEvents.start(async (frame) => {
        tellClassicFrame(
          frame,
          () => classicEvents!.isCompacting,
          (state) => agentEvents.handleRunState(session.id, state),
          (piEvent) => agentEvents.handlePiEvent(session.id, piEvent),
        );
        if (frame.settled) classicSettled = true;
      });

      // Attach conversation stream and discard the initial empty snapshot.
      const streamFrames: ConversationStreamServerMessage[] = [];
      sub = await attachConversationStream({
        harness: durableHarness,
        conversationId: durableTurnConversation.id as ConversationId,
        renderers: mobileRenderers,
        send: (frame) => streamFrames.push(frame),
      });
      expect(streamFrames).toHaveLength(1);
      expect(streamFrames[0]?.type).toBe("snapshot");
      streamFrames.length = 0;

      // Drive the turn under fake timers so provider pacing and 100 ms room flushes are exact.
      const submission = await durableTurnConversation.submit(
        { type: "input", content: "Run suite-99 and explain the results." },
        context,
      );
      let turnDone = false;
      const donePromise = submission
        .wait(context)
        .then(() => durableTurnConversation.waitForIdle(context))
        .then(() => {
          turnDone = true;
        });

      const maxSteps = 2_000;
      for (let step = 0; step < maxSteps && (!turnDone || !classicSettled); step += 1) {
        await vi.advanceTimersByTimeAsync(25);
      }
      expect(turnDone).toBe(true);
      expect(classicSettled).toBe(true);
      await donePromise;
      // Flush any trailing 100 ms conversation-stream room timer.
      await vi.advanceTimersByTimeAsync(CONVERSATION_FRAME_INTERVAL_MS * 3);

      // Verify conversation stream delivered live updates + committed turn entries
      // (user, initial system prompt, assistant toolCall, 20 KB toolResult, final assistant text).
      const updates = streamFrames.filter((f) => f.type === "update");
      expect(updates.length).toBeGreaterThan(0);
      const committedEntries = updates.flatMap((f) => f.entries ?? []);
      const kinds = committedEntries.map((e) => e.kind);
      expect(kinds).toEqual(expect.arrayContaining(["pi.user", "pi.tool-result", "pi.assistant"]));
      expect(kinds.at(-1)).toBe("pi.assistant");

      // Verify BoundSessionStreamMux dropped all restated classic events and still passed
      // through the run boundary frames.
      const classicTypes = ws.rawFrames.map((raw) => (JSON.parse(raw) as { type: string }).type);
      expect(JSON.stringify(streamFrames)).not.toContain(tempDir);
      expect(JSON.stringify(ws.rawFrames)).not.toContain(tempDir);
      expect(classicTypes.filter((t) => RESTATED_CLASSIC_EVENTS.has(t))).toEqual([]);
      expect(classicTypes).toContain("agent_start");
      expect(classicTypes).toContain("agent_end");
      expect(classicTypes).toContain("agent_settled");

      const conversationBytes = streamFrames.reduce(
        (sum, frame) => sum + Buffer.byteLength(JSON.stringify(frame), "utf8"),
        0,
      );
      const classicPassThroughBytes = ws.totalBytes();
      const totalBytes = conversationBytes + classicPassThroughBytes;

      recordAndAssert(
        "durable_turn_stream",
        totalBytes,
        `${streamFrames.length} conv (${conversationBytes} B) + ${ws.rawFrames.length} classic (${classicPassThroughBytes} B)`,
      );
    } finally {
      ws.close();
      sub?.dispose();
      await classicEvents?.stop();
      await streamSessions?.close();
      vi.useRealTimers();
      useFakeDateOnly();
    }
  });

  it("6a. classic reconnect catch-up: GET /workspaces/:id/sessions/:id/events?since=0 (20 missed events)", async () => {
    const path = `/workspaces/${workspace.id}/sessions/${catchUpSession.id}/events?since=0`;
    const { status, raw, brotliBytes } = await httpGetBrotli(httpPort, path);
    expect(status).toBe(200);
    const parsed = JSON.parse(raw.toString("utf8")) as {
      events: unknown[];
      catchUpComplete: boolean;
      currentSeq: number;
    };
    expect(parsed.events).toHaveLength(20);
    expect(parsed.catchUpComplete).toBe(true);
    expect(parsed.currentSeq).toBe(20);

    recordAndAssert(
      "classic_reconnect_catchup_20_events",
      raw.length,
      `${parsed.events.length} events`,
      brotliBytes,
    );
  });

  it("6b. durable resume: attachConversationStream with afterEntryId 20 entries behind head", async () => {
    expect(resumeAfterEntryId).toBeGreaterThan(0);
    expect(snapshotLastEntryId - resumeAfterEntryId).toBe(DURABLE_RESUME_BEHIND_ENTRIES);

    const frames: ConversationStreamServerMessage[] = [];
    const sub = await attachConversationStream({
      harness: durableHarness,
      conversationId: durableConversation.id as ConversationId,
      renderers: new MobileRendererRegistry(),
      afterEntryId: resumeAfterEntryId,
      previewBytes: APP_TRACE_PAGE_PREVIEW_BYTES,
      send: (frame) => frames.push(frame),
    });
    try {
      expect(frames.length).toBeGreaterThan(0);
      expect(frames[0]?.type).toBe("update");
      const resumedEntries = frames.flatMap((f) => (f.type === "update" ? (f.entries ?? []) : []));
      expect(resumedEntries).toHaveLength(DURABLE_RESUME_BEHIND_ENTRIES);
      expect(sub.cursor).toBe(snapshotLastEntryId);

      const totalBytes = frames.reduce(
        (sum, frame) => sum + Buffer.byteLength(JSON.stringify(frame), "utf8"),
        0,
      );
      recordAndAssert(
        "durable_resume_20_entries",
        totalBytes,
        `${frames.length} frames, ${resumedEntries.length} entries`,
      );
    } finally {
      sub.dispose();
    }
  });
});
