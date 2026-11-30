import { DatabaseSync } from "node:sqlite";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import type { ConversationId, Harness } from "@earendil-works/pi-durable";
import { ModelRuntime, SettingsManager } from "@earendil-works/pi-coding-agent";
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxToolCall,
  type FauxResponseStep,
} from "@earendil-works/pi-ai/providers/faux";
import { DurableUI, type UINotification } from "../src/durable-ui.js";
import { SessionManager } from "../src/sessions.js";
import { Storage } from "../src/storage.js";
import type { ServerMessage, Session } from "../src/types.js";
import { featuresOn } from "./harness/durable-features.js";
import { makeTempDir } from "./harness/temp-dir.js";

const managers: SessionManager[] = [];
const previousAgentDir = process.env.PI_CODING_AGENT_DIR;

beforeEach(() => {
  process.env.PI_CODING_AGENT_DIR = makeTempDir("oppi-durable-slots-agent-");
});
afterEach(async () => {
  await Promise.all(managers.splice(0).map((manager) => manager.close()));
  vi.restoreAllMocks();
  if (previousAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
  else process.env.PI_CODING_AGENT_DIR = previousAgentDir;
});

function createDurableSession(storage: Storage, name: string): Session {
  const session = storage.createSession(name, "faux/faux-1");
  session.serverDurable = { storeId: session.id };
  storage.saveSession(session);
  return session;
}

async function fixture(responses: FauxResponseStep[]) {
  const dir = makeTempDir("oppi-durable-slots-");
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
    }),
  );
  const storage = new Storage(dir);
  // Background jobs and the SQL explorer ship off: these tests turn them on.
  storage.mutateConfig(() => ({
    experimental: { serverDurable: true, durableExtensions: featuresOn() },
  }));
  const workspace = storage.createWorkspace({ name: "Stored slots", hostMount: dir });
  const session = createDurableSession(storage, "Stored slots");
  session.workspaceId = workspace.id;
  storage.saveSession(session);
  const manager = new SessionManager(storage);
  managers.push(manager);
  await manager.resumeDurableSessions();
  return { dir, models, faux, storage, workspace, session, manager };
}

/**
 * Conversations saved by 0.54.0 hold the pill and the Data widget in their `DurableUI` document,
 * and a client replays that document when it attaches. The plugins clear those slots the next time
 * they write for the conversation; this seeds the stored entries and reads what a client attaching
 * afterwards is sent.
 */
describe("slots stored before the panel and the tool rows", () => {
  type Held = Extract<ServerMessage, { type: "extension_ui_notification" }>;

  /** What 0.54.0 stored: a pill with a status and a native widget, and the Data widget. */
  const STORED: Record<string, UINotification> = {
    "status:background-jobs": {
      id: "background-jobs:status",
      method: "setStatus",
      statusKey: "background-jobs",
      statusText: "1 job · 12s",
      extensionScopeId: "repo:background-jobs",
      extensionDisplayName: "Background Jobs",
    },
    "widget:background-jobs": {
      id: "background-jobs:widget",
      method: "setWidget",
      widgetKey: "background-jobs",
      widgetLines: ["1 job"],
      nativeSurface: {
        version: 1,
        id: "widget:background-jobs",
        source: "widget",
        presentation: { style: "surfacePanel", title: "1 job", subtitle: "sleep 300" },
        blocks: [{ type: "activityList", id: "jobs", rows: [] }],
        fallback: { lines: ["1 job"] },
      },
      extensionScopeId: "repo:background-jobs",
      extensionDisplayName: "Background Jobs",
    },
    "widget:data": {
      id: "sql-explorer:data",
      method: "setWidget",
      widgetKey: "data",
      widgetLines: ["sales.db", "3 rows"],
      nativeSurface: {
        version: 1,
        id: "widget:data",
        source: "widget",
        presentation: { style: "surfacePanel", title: "sales.db", subtitle: "3 rows" },
        blocks: [{ type: "table", id: "result", columns: ["name"], rows: [["apples"]] }],
        fallback: { lines: ["sales.db"] },
      },
      extensionScopeId: "repo:sql-explorer",
      extensionDisplayName: "Data",
    },
  };

  async function seed(f: Awaited<ReturnType<typeof fixture>>): Promise<void> {
    const runtime = await (
      f.manager as unknown as {
        durableHarness: Promise<{
          host(id: string): { open(): Promise<{ harness: Harness }> } | undefined;
        }>;
      }
    ).durableHarness;
    const { harness } = await runtime.host(f.session.id)!.open();
    const id = f.storage.getSession(f.session.id)!.serverDurable!.conversationId as ConversationId;
    const conversation = (await harness.conversation(id, context))!;
    await conversation.commit(async (tx) => {
      Object.assign((await tx.doc(DurableUI, id)).notifications, structuredClone(STORED));
    }, context);
  }

  /** The slots a client that attaches now is told to draw, by their key. */
  function drawn(f: Awaited<ReturnType<typeof fixture>>): string[] {
    return f.manager
      .getPendingUIRequestMessages(f.session.id)
      .filter((message): message is Held => message.type === "extension_ui_notification")
      .filter(
        (message) =>
          message.statusText ||
          message.nativeSurface ||
          message.widgetLines?.some((line) => line.length > 0),
      )
      .map((message) => message.statusKey ?? message.widgetKey ?? "")
      .sort();
  }

  async function sessionWithStoredSlots(responses: FauxResponseStep[]) {
    const f = await fixture(responses);
    await f.manager.startSession(f.session.id, f.workspace);
    await seed(f);
    await until(() => drawn(f).length === 3, "the stored slots to reach a client");
    expect(drawn(f)).toEqual(["background-jobs", "background-jobs", "data"]);
    return f;
  }

  async function until(predicate: () => boolean, label: string): Promise<void> {
    const deadline = Date.now() + 10_000;
    while (!predicate()) {
      if (Date.now() > deadline) throw new Error(`Timed out waiting for ${label}`);
      await new Promise((resolve) => setTimeout(resolve, 25));
    }
  }

  it("clears the stored pill when the background jobs plugin next writes for the conversation", async () => {
    const f = await sessionWithStoredSlots([
      fauxAssistantMessage(
        [fauxToolCall("background_job", { action: "start", command: "sleep 1" })],
        { stopReason: "toolUse" },
      ),
      fauxAssistantMessage("STARTED"),
      fauxAssistantMessage("DONE"),
    ]);
    await f.manager.sendPrompt(f.session.id, "Start the job");
    // Only the Data widget is left: the pill is gone from what a client attaching now is sent.
    await until(() => drawn(f).join() === "data", "the pill to be cleared");
  }, 30_000);

  it("clears the stored Data widget when sqlite_query next runs", async () => {
    const db = join(makeTempDir("oppi-stored-data-"), "sales.db");
    const sqlite = new DatabaseSync(db);
    sqlite.exec("CREATE TABLE sales (name TEXT); INSERT INTO sales VALUES ('apples')");
    sqlite.close();
    const f = await sessionWithStoredSlots([
      fauxAssistantMessage(
        [fauxToolCall("sqlite_query", { path: db, sql: "SELECT name FROM sales" })],
        { stopReason: "toolUse" },
      ),
      fauxAssistantMessage("QUERIED"),
    ]);
    await f.manager.sendPrompt(f.session.id, "Query the database");
    await until(() => !drawn(f).includes("data"), "the Data widget to be cleared");
    // The query's rows are the tool result, not a widget.
    expect(drawn(f)).toEqual(["background-jobs", "background-jobs"]);
  }, 30_000);
});
