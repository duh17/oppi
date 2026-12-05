/**
 * State store benchmark (`OPPI_STATE_STORE_URL`): what a remote store costs a durable session, and what
 * the engine does when the store fails. Run: `npm run bench:state-store`.
 *
 * Latency: pi-durable `SqliteStorage` on a local file against the reference state store over
 * loopback HTTP, with a round trip of 0, 5, 10 and 20 ms added in the client's fetch (half before
 * the request, half after the answer), as between a container and the Durable Object it talks to.
 *   commit_<storage>_p50_ms / _p95_ms   one single-entry commit (100 in a row)
 *   turn_<storage>_p50_ms               one Harness run: a tool call and an answer (faux model)
 *
 * Failures (a Harness on the store, faux model):
 *   unreachable  the store stops while a tool runs; it comes back and the Harness reopens
 *   slow_commit  the store stores a submission but answers after the client's timeout
 *   killed_store the store's process is killed while a reply streams (a commit per partial)
 * Each prints what the caller saw, the reports, and what the reopened store holds; every store
 * file passes `PRAGMA integrity_check`.
 */
import { spawn, type ChildProcess } from "node:child_process";
import { mkdtempSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { createModels } from "@earendil-works/pi-ai/models";
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxToolCall,
  type FauxResponseStep,
} from "@earendil-works/pi-ai/providers/faux";
import {
  Harness,
  createRegistry,
  defineExtension,
  defineTool,
  type Conversation,
  type Report,
  type Storage,
} from "@earendil-works/pi-durable";
import { SqliteStorage } from "@earendil-works/pi-durable/storage/sqlite";
import { openNodeSqliteStorage } from "@earendil-works/pi-durable/storage/sqlite/node";
import { commitWrites } from "@earendil-works/pi-durable/testing";
import { obj } from "@earendil-works/pi-schema";
import {
  RemoteSqliteClient,
  STATE_STORE_TOKEN_ENV,
  STATE_DATABASE,
  type RemoteSqliteClientOptions,
  type RemoteSqliteDatabase,
} from "../src/state-store/remote-sqlite.js";
import { ReferenceStateStore } from "../src/state-store/reference-server.js";

const COMMITS = 100;
const TURNS = 20;
const RTTS = [0, 5, 10, 20];
const root = mkdtempSync(join(tmpdir(), "oppi-state-store-bench-"));
let databases = 0;
const token = "bench-state-store-token";
// The store process the killed_store case spawns reads it too.
process.env[STATE_STORE_TOKEN_ENV] = token;
const client = (options: Omit<RemoteSqliteClientOptions, "token">) =>
  new RemoteSqliteClient({ ...options, token });
/** Database `name` with this process's lease, as a server's start and first open take it. */
async function claimed(remote: RemoteSqliteClient, name: string): Promise<RemoteSqliteDatabase> {
  await remote.database(STATE_DATABASE).claim();
  const database = remote.database(name);
  await database.claim();
  return database;
}

const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const percentile = (values: number[], p: number) => {
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.floor((p / 100) * sorted.length))]!;
};
const metric = (name: string, value: number | string) =>
  console.log(`METRIC ${name}=${typeof value === "number" ? value.toFixed(2) : value}`);

/** fetch with `rttMs` added: half before the request, half after the answer. */
function withRtt(rttMs: number): typeof fetch {
  return async (input, init) => {
    if (rttMs > 0) await sleep(rttMs / 2);
    const response = await fetch(input, init);
    const body = await response.arrayBuffer();
    if (rttMs > 0) await sleep(rttMs / 2);
    return new Response(body, { status: response.status, headers: response.headers });
  };
}

async function openStorage(kind: string, url: string, fetchImpl?: typeof fetch): Promise<Storage> {
  if (kind === "local") return openNodeSqliteStorage(join(root, `local-${++databases}.sqlite`));
  const remote = client({ url, ...(fetchImpl ? { fetch: fetchImpl } : {}) });
  return SqliteStorage.open(await claimed(remote, `bench/${++databases}`));
}

async function commitLatency(storage: Storage): Promise<number[]> {
  await commitWrites(storage, [{ type: "conversation", value: { id: 1 as never } }], context);
  const times: number[] = [];
  for (let index = 0; index < COMMITS + 10; index++) {
    const id = await storage.mintId();
    const started = performance.now();
    await commitWrites(
      storage,
      [
        {
          type: "entry",
          value: { id, conversationId: 1, kind: "message", data: { text: `entry ${index}` } },
        } as never,
      ],
      context,
    );
    if (index >= 10) times.push(performance.now() - started);
  }
  return times;
}

const stepTool = (gate: () => Promise<void>) =>
  defineTool({
    name: "step",
    description: "One step",
    parameters: obj({}),
    execute: async () => {
      await gate();
      return { output: [{ type: "text", text: "step done" }] };
    },
  });

async function openHarness(
  storage: Storage,
  responses: FauxResponseStep[],
  options: { gate?: () => Promise<void>; persistWithinMs?: number; tokensPerSecond?: number } = {},
) {
  const models = createModels();
  const faux = fauxProvider(
    options.tokensPerSecond ? { tokensPerSecond: options.tokensPerSecond } : {},
  );
  faux.setResponses(responses);
  models.setProvider(faux.provider);
  const registry = createRegistry();
  registry.install(
    defineExtension({ name: "bench", tools: [stepTool(options.gate ?? (async () => {}))] }),
  );
  const reports: string[] = [];
  const harness = await Harness.open(
    storage,
    {
      models,
      registry,
      settings: {
        compaction: { enabled: false },
        ...(options.persistWithinMs === undefined
          ? {}
          : { progress: { persistWithinMs: options.persistWithinMs } }),
      },
      onReport: (report: Report) => reports.push(report.kind),
    },
    context,
  );
  const conversation = await harness.root(context, {
    agent: { model: { provider: "faux", modelId: "faux-1" } },
  });
  return { harness, conversation, faux, reports };
}

const toolTurn = (): FauxResponseStep[] => [
  fauxAssistantMessage([fauxToolCall("step", {})], { stopReason: "toolUse" }),
  fauxAssistantMessage("Done."),
];

async function turnLatency(storage: Storage): Promise<number[]> {
  const responses = Array.from({ length: TURNS + 2 }, toolTurn).flat();
  const { harness, conversation } = await openHarness(storage, responses);
  const times: number[] = [];
  for (let index = 0; index < TURNS + 2; index++) {
    const started = performance.now();
    await (
      await conversation.submit({ type: "input", content: `turn ${index}` }, context)
    ).wait(context);
    if (index >= 2) times.push(performance.now() - started);
  }
  await harness.close(context);
  return times;
}

/** Entry kinds and short texts of a conversation, oldest first. */
async function transcript(conversation: Conversation): Promise<string> {
  const messages = (await conversation.context(context)).messages;
  return messages
    .map((message) => {
      const content = (message as { content?: unknown }).content;
      const text =
        typeof content === "string"
          ? content
          : Array.isArray(content)
            ? content
                .map((part: { type: string; text?: string; name?: string }) =>
                  part.type === "text"
                    ? part.text
                    : part.type === "toolCall"
                      ? `call ${part.name}`
                      : part.type,
                )
                .join(" ")
            : "";
      return `${message.role}:${text.replace(/\s+/g, " ").slice(0, 60)}`;
    })
    .join(" | ");
}

function integrity(directory: string): string {
  return readdirSync(directory)
    .filter((name) => name.endsWith(".sqlite"))
    .map((name) => {
      const db = new DatabaseSync(join(directory, name), { readOnly: true });
      const result = (db.prepare("PRAGMA integrity_check").get() as { integrity_check: string })
        .integrity_check;
      db.close();
      return result;
    })
    .every((result) => result === "ok")
    ? "ok"
    : "FAILED";
}

async function failureUnreachable(): Promise<void> {
  const directory = mkdtempSync(join(root, "unreachable-"));
  let store = new ReferenceStateStore({ directory, token });
  const url = await store.listen();
  const port = Number(new URL(url).port);
  let release!: () => void;
  let entered!: () => void;
  const inTool = new Promise<void>((resolve) => (entered = resolve));
  const gate = () => {
    entered();
    return new Promise<void>((resolve) => (release = resolve));
  };
  const unreachable = () => client({ url, timeoutMs: 2_000 });
  const name = "failure/unreachable";
  const first = await openHarness(
    await SqliteStorage.open(await claimed(unreachable(), name)),
    [...toolTurn(), fauxAssistantMessage("Recovered after the store came back.")],
    { gate },
  );
  const submission = await first.conversation.submit(
    { type: "input", content: "run the step", requestId: "unreachable-1" },
    context,
  );
  await inTool;
  await store.close();
  const stoppedAt = performance.now();
  release();
  const seen = await submission.wait(context).then(
    (record) => `settled ${record.status}`,
    (error: unknown) =>
      `rejected ${(error as Error).name}: ${(error as Error).message.slice(0, 120)}`,
  );
  const closed = await first.harness.closed;
  console.log(
    `unreachable: caller ${seen}; harness closed ${closed.kind} after ${(performance.now() - stoppedAt).toFixed(0)} ms; reports ${first.reports.join(",")}`,
  );
  store = new ReferenceStateStore({ directory, token });
  await store.listen(port);
  const second = await openHarness(await SqliteStorage.open(await claimed(unreachable(), name)), [
    fauxAssistantMessage("Recovered after the store came back."),
  ]);
  second.harness.resume();
  const again = await second.harness.submission(submission.id, context);
  const settled = await again!.wait(context);
  console.log(
    `unreachable: after reopen ${settled.status}; transcript ${await transcript(second.conversation)}; reports ${second.reports.join(",") || "none"}`,
  );
  await second.harness.close(context);
  await store.close();
  console.log(`unreachable: integrity ${integrity(directory)}`);
}

async function failureSlowCommit(): Promise<void> {
  const directory = mkdtempSync(join(root, "slow-"));
  const store = new ReferenceStateStore({ directory, token });
  const url = await store.listen();
  let slowNext = false;
  const slow: typeof fetch = async (input, init) => {
    const response = await fetch(input, init);
    if (!slowNext) return response;
    slowNext = false;
    // The store stored it; the answer comes after the client gave up.
    await new Promise<void>((resolve, reject) => {
      const timer = setTimeout(resolve, 1_500);
      init?.signal?.addEventListener("abort", () => {
        clearTimeout(timer);
        reject(init.signal!.reason);
      });
    });
    return response;
  };
  const name = "failure/slow";
  const first = await openHarness(
    await SqliteStorage.open(await claimed(client({ url, timeoutMs: 500, fetch: slow }), name)),
    [fauxAssistantMessage("Answered once.")],
  );
  slowNext = true;
  const started = performance.now();
  const seen = await first.conversation
    .submit({ type: "input", content: "slow input", requestId: "slow-1" }, context)
    .then(
      () => "admitted",
      (error: unknown) =>
        `rejected ${(error as Error).name}: ${(error as Error).message.slice(0, 120)}`,
    );
  const closed = await first.harness.closed;
  console.log(
    `slow_commit: caller ${seen} after ${(performance.now() - started).toFixed(0)} ms; harness closed ${closed.kind}; reports ${first.reports.join(",")}`,
  );
  const second = await openHarness(await SqliteStorage.open(await claimed(client({ url }), name)), [
    fauxAssistantMessage("Answered once."),
  ]);
  // The client retries with the same request id, as Oppi's controller does with a turn id.
  const retried = await second.conversation.submit(
    { type: "input", content: "slow input", requestId: "slow-1" },
    context,
  );
  const settled = await retried.wait(context);
  console.log(
    `slow_commit: retry ${settled.status}; transcript ${await transcript(second.conversation)}`,
  );
  await second.harness.close(context);
  await store.close();
  console.log(`slow_commit: integrity ${integrity(directory)}`);
}

function startStoreProcess(
  directory: string,
  port: number,
): Promise<{ child: ChildProcess; url: string }> {
  const child = spawn(
    process.execPath,
    [
      "--import",
      "tsx",
      "scripts/state-store-reference.ts",
      "--dir",
      directory,
      "--port",
      String(port),
    ],
    { stdio: ["ignore", "pipe", "inherit"] },
  );
  return new Promise((resolve, reject) => {
    child.once("exit", (code) => reject(new Error(`store exited ${code}`)));
    child.stdout!.on("data", (chunk: Buffer) => {
      const match = /state store (\S+)/.exec(chunk.toString());
      if (match) resolve({ child, url: match[1]! });
    });
  });
}

async function failureKilledStore(): Promise<void> {
  const directory = mkdtempSync(join(root, "killed-"));
  const started = await startStoreProcess(directory, 0);
  const port = Number(new URL(started.url).port);
  const name = "failure/killed";
  const long = "A streamed answer with many partial commits. ".repeat(40);
  const first = await openHarness(
    await SqliteStorage.open(await claimed(client({ url: started.url, timeoutMs: 2_000 }), name)),
    [fauxAssistantMessage(long)],
    { persistWithinMs: 0, tokensPerSecond: 400 },
  );
  const submission = await first.conversation.submit(
    { type: "input", content: "stream something long", requestId: "killed-1" },
    context,
  );
  await sleep(400);
  started.child.kill("SIGKILL");
  const seen = await submission.wait(context).then(
    (record) => `settled ${record.status}`,
    (error: unknown) => `rejected ${(error as Error).name}`,
  );
  const closed = await first.harness.closed;
  console.log(
    `killed_store: caller ${seen}; harness closed ${closed.kind}; reports ${first.reports.join(",")}; integrity right after kill ${integrity(directory)}`,
  );
  const restarted = await startStoreProcess(directory, port);
  const second = await openHarness(
    await SqliteStorage.open(await claimed(client({ url: restarted.url }), name)),
    [fauxAssistantMessage("Retried answer after the store restarted.")],
  );
  second.harness.resume();
  const again = await second.harness.submission(submission.id, context);
  const settled = await again!.wait(context);
  console.log(
    `killed_store: after reopen ${settled.status}; transcript ${await transcript(second.conversation)}; reports ${second.reports.join(",") || "none"}`,
  );
  await second.harness.close(context);
  restarted.child.kill("SIGTERM");
  console.log(`killed_store: integrity ${integrity(directory)}`);
}

async function main(): Promise<void> {
  const store = new ReferenceStateStore({
    directory: mkdtempSync(join(root, "latency-")),
    token,
  });
  const url = await store.listen();
  const storages = [
    { label: "local", kind: "local" as const },
    ...RTTS.map((rtt) => ({ label: `remote_rtt${rtt}`, kind: "remote" as const, rtt })),
  ];
  for (const entry of storages) {
    const fetchImpl = entry.kind === "remote" ? withRtt(entry.rtt) : undefined;
    const commits = await commitLatency(await openStorage(entry.kind, url, fetchImpl));
    metric(`commit_${entry.label}_p50_ms`, percentile(commits, 50));
    metric(`commit_${entry.label}_p95_ms`, percentile(commits, 95));
    const turns = await turnLatency(await openStorage(entry.kind, url, fetchImpl));
    metric(`turn_${entry.label}_p50_ms`, percentile(turns, 50));
    metric(`turn_${entry.label}_p95_ms`, percentile(turns, 95));
  }
  await store.close();
  await failureUnreachable();
  await failureSlowCommit();
  await failureKilledStore();
}

try {
  await main();
} finally {
  rmSync(root, { recursive: true, force: true });
}
