import { existsSync, mkdirSync, readdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { afterAll, afterEach, beforeAll, expect, it, vi } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { ModelRuntime, SettingsManager } from "@earendil-works/pi-coding-agent";
import { fauxAssistantMessage, fauxProvider } from "@earendil-works/pi-ai/providers/faux";
import { DurableHarness } from "../src/durable-harness.js";
import { createDurableSearchSource } from "../src/durable-search-source.js";
import { durableStoreDir } from "../src/durable-store.js";
import { SearchIndex } from "../src/search-index.js";
import {
  RemoteSqliteClient,
  STATE_DATABASE,
  isLeaseLost,
  type WireRequest,
} from "../src/state-store/remote-sqlite.js";
import { ReferenceStateStore } from "../src/state-store/reference-server.js";
import type { Storage } from "../src/storage.js";
import type { Session } from "../src/types.js";
import { makeTempDir } from "./harness/temp-dir.js";

/**
 * Durable stores on a state store (`OPPI_STATE_STORE_URL`): a store's conversations live in the
 * store, not in the data directory, so a new disk with only the store's meta.json opens them again.
 */
const STORE_ID = "remote-store";
const TOKEN = "test-state-store-durable-token";
let store: ReferenceStateStore;
let storeDir: string;
let url: string;
let client: RemoteSqliteClient;
const owners = new Set<DurableHarness>();

beforeAll(async () => {
  storeDir = makeTempDir("oppi-state-store-durable-");
  store = new ReferenceStateStore({ directory: storeDir, token: TOKEN });
  url = await store.listen();
  client = await serverClient();
});
afterEach(async () => {
  await Promise.all([...owners].map((owner) => owner.closeAll().catch(() => undefined)));
  owners.clear();
  vi.restoreAllMocks();
});
afterAll(async () => {
  await store.close();
});

/**
 * A server process's client: `owner` stands for the process (this one's by default), and its start
 * claims `state` (the state mirror's restore), which gives the epoch its store claims carry.
 */
async function serverClient(owner?: string, fetchImpl?: typeof fetch): Promise<RemoteSqliteClient> {
  const started = new RemoteSqliteClient({
    url,
    token: TOKEN,
    ...(owner ? { owner } : {}),
    ...(fetchImpl ? { fetch: fetchImpl } : {}),
  });
  await started.database(STATE_DATABASE).claim();
  return started;
}

async function models(dir: string, replies: string[]): Promise<void> {
  const runtime = await ModelRuntime.create({
    authPath: join(dir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dir, "models-cache.json"),
    refreshOnCreate: false,
  });
  const faux = fauxProvider();
  faux.setResponses(replies.map((reply) => fauxAssistantMessage(reply)));
  runtime.registerNativeProvider(faux.provider);
  await runtime.setRuntimeApiKey("faux", "test-only-faux-credential");
  await runtime.refresh({ allowNetwork: false });
  vi.spyOn(ModelRuntime, "create").mockResolvedValue(runtime);
  vi.spyOn(SettingsManager, "create").mockReturnValue(
    SettingsManager.inMemory({ compaction: { enabled: false } }),
  );
}

async function open(dataDir: string, storeClient = client, storeId = STORE_ID) {
  const owner = new DurableHarness(dataDir, undefined, storeClient);
  owners.add(owner);
  const host = await owner.openHost(storeId, { cwd: dataDir });
  return { owner, host, harness: (await host.open()).harness };
}

const agent = (cwd: string) => ({
  agent: { model: { provider: "faux", modelId: "faux-1" }, cwd },
});

const storedFiles = () => readdirSync(storeDir).filter((name) => name.endsWith(".sqlite"));

it("keeps a store's conversation in the state store, opens it from a new disk, and drops it on delete", async () => {
  const first = makeTempDir("oppi-state-store-disk-a-");
  await models(first, ["Stored remotely."]);
  const a = await open(first);
  const root = await a.harness.root(context, {
    agent: { model: { provider: "faux", modelId: "faux-1" }, cwd: first },
  });
  await (await root.submit({ type: "input", content: "Remember me" }, context)).wait(context);
  await a.owner.closeAll();
  owners.delete(a.owner);
  expect(existsSync(join(durableStoreDir(first, STORE_ID), "session.sqlite"))).toBe(false);
  expect(storedFiles()).toContain(`${encodeURIComponent(`durable/${STORE_ID}`)}.sqlite`);

  // A new disk: only meta.json comes back (the state mirror's part); the conversation is stored.
  const second = makeTempDir("oppi-state-store-disk-b-");
  const b = await open(second);
  const again = await b.harness.root(context);
  expect(again.id).toBe(root.id);
  const text = JSON.stringify((await again.context(context)).messages);
  expect(text).toContain("Remember me");
  expect(text).toContain("Stored remotely.");

  await b.owner.deleteStore(STORE_ID);
  expect(storedFiles()).not.toContain(`${encodeURIComponent(`durable/${STORE_ID}`)}.sqlite`);
  expect(existsSync(durableStoreDir(second, STORE_ID))).toBe(false);
});

it("refuses a store that still lives in a local session.sqlite instead of opening it empty", async () => {
  const dataDir = makeTempDir("oppi-state-store-local-");
  const owner = new DurableHarness(dataDir, undefined, client);
  owners.add(owner);
  const directory = durableStoreDir(dataDir, "local-store");
  // A store an earlier server kept on this disk.
  mkdirSync(directory, { recursive: true });
  writeFileSync(join(directory, "session.sqlite"), "");
  await expect(owner.openStoreStorage("local-store", directory)).rejects.toThrow(
    /does not copy local ones/,
  );
});

it("hands a store to the server that opens it last: the first seals without taking it back", async () => {
  const storeId = "handoff-store";
  const diskA = makeTempDir("oppi-state-store-server-a-");
  await models(diskA, ["First reply.", "Reply to B."]);
  const a = await open(diskA, await serverClient("server-a"), storeId);
  const rootA = await a.harness.root(context, agent(diskA));
  await (
    await rootA.submit({ type: "input", content: "Before the handoff" }, context)
  ).wait(context);

  // An overlapping deploy: a second server opens the same store and claims it.
  const diskB = makeTempDir("oppi-state-store-server-b-");
  const b = await open(diskB, await serverClient("server-b"), storeId);

  // The first server's next write fails, and it stops instead of reopening (which would claim).
  await expect(rootA.submit({ type: "input", content: "Late from A" }, context)).rejects.toThrow();
  await vi.waitFor(() => expect(a.owner.lostLock(storeId)).toBeDefined());
  await expect(a.host.open()).rejects.toThrow(/another server/);

  const rootB = await b.harness.root(context);
  await (await rootB.submit({ type: "input", content: "From B" }, context)).wait(context);
  const text = JSON.stringify((await rootB.context(context)).messages);
  expect(text).toContain("Before the handoff");
  expect(text).toContain("Reply to B.");
  expect(text).not.toContain("Late from A");
  await b.owner.deleteStore(storeId);
});

it("reopens a store after this server's own lost commit answer and goes on", async () => {
  const storeId = "lost-answer-store";
  const disk = makeTempDir("oppi-state-store-lost-answer-");
  await models(disk, ["One.", "Two.", "Three."]);
  let loseNext = false;
  const losing: typeof fetch = async (input, init) => {
    const response = await fetch(input, init);
    const commit = (JSON.parse(String(init?.body)) as { commit?: boolean }).commit === true;
    if (!loseNext || !commit) return response;
    loseNext = false;
    await response.body?.cancel();
    throw new TypeError("connection reset");
  };
  const lossy = await serverClient("server-lossy", losing);
  const owner = new DurableHarness(disk, undefined, lossy);
  owners.add(owner);
  const recovered = new Promise<unknown>((resolve) => {
    owner.onHostRecovered = async (_host, failure) => resolve(failure ?? "recovered");
  });
  const host = await owner.openHost(storeId, { cwd: disk });
  const root = await (await host.open()).harness.root(context, agent(disk));
  await (await root.submit({ type: "input", content: "First input" }, context)).wait(context);

  loseNext = true;
  await root
    .submit({ type: "input", content: "Second input" }, context)
    .then(
      (submission) => submission.wait(context),
      () => undefined,
    )
    .catch(() => undefined);
  expect(await recovered).toBe("recovered");
  expect(owner.lostLock(storeId)).toBeUndefined();

  const again = await (await host.open()).harness.root(context);
  await (await again.submit({ type: "input", content: "Third input" }, context)).wait(context);
  const text = JSON.stringify((await again.context(context)).messages);
  expect(text).toContain("First input");
  expect(text).toContain("Third input");
  await owner.deleteStore(storeId);
});

it("fences an older server for good: its rebuilt runtime neither reopens a store a newer one took nor claims one first", async () => {
  const storeId = "fenced-store";
  const newStoreId = "fenced-new-store";
  const diskA = makeTempDir("oppi-state-store-fence-a-");
  const diskB = makeTempDir("oppi-state-store-fence-b-");
  await models(diskA, ["From A.", "From B."]);
  const a = await open(diskA, await serverClient("fence-a"), storeId);
  const rootA = await a.harness.root(context, agent(diskA));
  await (await rootA.submit({ type: "input", content: "Before B" }, context)).wait(context);

  // A newer server starts (a higher epoch) and opens that store and one A never opened.
  const b = await open(diskB, await serverClient("fence-b"), storeId);
  await b.owner.openHost(newStoreId, { cwd: diskB });

  // The older server's fallback restart: a new runtime and client in the same process.
  await a.owner.closeAll().catch(() => undefined);
  owners.delete(a.owner);
  const sent: WireRequest[] = [];
  const recording: typeof fetch = async (input, init) => {
    sent.push(JSON.parse(String(init?.body)) as WireRequest);
    return fetch(input, init);
  };
  const rebuilt = new DurableHarness(
    diskA,
    undefined,
    new RemoteSqliteClient({ url, token: TOKEN, owner: "fence-a", fetch: recording }),
  );
  owners.add(rebuilt);
  // (a) The store it had claimed: no claim again; the newer server's lease refuses it.
  const reopened = await rebuilt.openHost(storeId).catch((error: unknown) => error);
  expect(isLeaseLost(reopened)).toBe(true);
  expect(rebuilt.lostLock(storeId)).toBeDefined();
  expect(sent.filter((request) => request.claim)).toEqual([]);
  // (b) A store it opens for the first time: its claim carries the older epoch and is refused.
  const first = await rebuilt.openHost(newStoreId, { cwd: diskA }).catch((error: unknown) => error);
  expect(isLeaseLost(first)).toBe(true);
  expect(sent.filter((request) => request.claim).map((request) => request.database)).toEqual([
    `durable/${newStoreId}`,
  ]);

  // The newer server goes on with both.
  const rootB = await b.harness.root(context);
  await (
    await rootB.submit({ type: "input", content: "From the newer server" }, context)
  ).wait(context);
  const text = JSON.stringify((await rootB.context(context)).messages);
  expect(text).toContain("Before B");
  expect(text).toContain("From B.");
  await b.owner.deleteStore(storeId);
  await b.owner.deleteStore(newStoreId);
});

it("leaves an unchanged store closed in the next start's search catch-up: no open, no claim", async () => {
  const storeId = "search-store";
  const disk = makeTempDir("oppi-state-store-search-");
  await models(disk, ["Pangolin reply."]);
  const sent: WireRequest[] = [];
  const recording: typeof fetch = async (input, init) => {
    sent.push(JSON.parse(String(init?.body)) as WireRequest);
    return fetch(input, init);
  };
  const writer = await open(disk, await serverClient("search-writer"), storeId);
  const root = await writer.harness.root(context, agent(disk));
  await (
    await root.submit({ type: "input", content: "Remember the pangolin" }, context)
  ).wait(context);
  await writer.owner.closeAll();
  owners.delete(writer.owner);

  const session = {
    id: "search-session",
    workspaceId: "ws-1",
    name: "Search",
    status: "stopped",
    createdAt: Date.now(),
    lastActivity: Date.now(),
    messageCount: 0,
    tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
    cost: 0,
    serverDurable: { storeId, conversationId: root.id as number },
  } satisfies Session;
  const indexDir = makeTempDir("oppi-state-store-search-index-");
  /** One server start: its own process (owner), runtime and search index catch-up. */
  const boot = async (owner: string) => {
    const runtime = new DurableHarness(disk, undefined, await serverClient(owner, recording));
    owners.add(runtime);
    const index = new SearchIndex(indexDir, (id) => (id === session.id ? session : undefined));
    const storage = {
      getSession: (id: string) => (id === session.id ? session : undefined),
      getDataDir: () => disk,
    } as unknown as Storage;
    index.durableSource = createDurableSearchSource(storage, async () => runtime);
    sent.length = 0;
    try {
      const result = await index.startBackgroundSync([session], { budgetMs: 0 });
      return {
        result,
        hits: index.search("pangolin").map((hit) => hit.sessionId),
        requests: sent.filter((request) => request.database === `durable/${storeId}`),
      };
    } finally {
      index.close();
      await runtime.closeAll();
      owners.delete(runtime);
    }
  };

  const indexed = await boot("search-first-start");
  expect(indexed.hits).toEqual([session.id]);
  expect(indexed.requests.some((request) => request.claim)).toBe(true);

  const again = await boot("search-second-start");
  expect(again.result).toMatchObject({ skipped: 1 });
  expect(again.hits).toEqual([session.id]);
  // One probe for the revision: no claim, no statement, so the store never opened.
  expect(again.requests).toHaveLength(1);
  expect(again.requests[0]).not.toHaveProperty("claim");
  expect(again.requests[0]).not.toHaveProperty("statements");
});
