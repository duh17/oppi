import assert from "node:assert/strict";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { it } from "node:test";
import { BACKGROUND_CONTEXT, type Ctx, withAbortSignal } from "@earendil-works/pi-roam/v1";
import type { HttpRequest } from "@earendil-works/pi-roam/v1/server";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { SourceRateLimiter } from "../core/oppi.js";
import { keepLedger, lastTotals } from "../phone/context.ts";
import { consumeUploads, createUpload, mentionsOf, receiveUpload } from "../phone/files.ts";
import { Pages } from "../phone/pages.ts";
import { toolOutput } from "../phone/server.ts";
import { providersIn } from "../phone/session.ts";

const held = <T>(value: T) => ({ value, watch: async () => ({ value, start() {}, stop: async () => ({ kind: "stopped" }), closed: new Promise(() => {}) }) });
/** What says where a made-up session works: on machine `m1`. */
const worksOnM1 = (name: string | undefined) => {
  if (name === "pi.things.things-list") return { list: held({ rows: [{ thing: "a1", kind: "pi.sessions.agent" }] }), release() {} };
  if (name === "pi.sessions.agent") return { settings: held({ rows: [] }), location: held({ machine: "m1", folder: "/work" }), main: held("1"), release() {} };
  return undefined;
};

it("bounds context ledgers map with LRU eviction", () => {
  const ctx = { principal: { kind: "person", person: "p1" } } as unknown as Ctx;
  const usage = (n: number) => ({
    docs: {
      "pi.usage": {
        models: { "p/m": { input: n, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: n, cost: { total: 1 } } },
      },
    },
  });
  for (let i = 0; i < 600; i += 1) keepLedger(ctx, `s_${i}`, usage(i + 1));
  assert.equal(lastTotals(ctx, "s_599").tokens.total, 600);
  // Oldest entries past the 500 cap must have been evicted.
  assert.equal(lastTotals(ctx, "s_0").tokens.total, 0);
});

it("bounds SourceRateLimiter keys and avoids O(N^2) per-call pruning", () => {
  const limiter = new SourceRateLimiter(60_000, 10);
  const start = performance.now();
  for (let i = 0; i < 10_000; i += 1) limiter.tooMany(`10.0.${Math.floor(i / 256)}.${i % 256}`);
  const elapsed = performance.now() - start;
  const hits = (limiter as unknown as { hits: Map<string, number[]> }).hits;
  assert.ok(hits.size <= 4096, `expected <= 4096 keys, got ${hits.size}`);
  assert.ok(elapsed < 1000, `expected fast bounded calls, took ${elapsed.toFixed(1)}ms`);
});

it("streams receiveUpload chunks instead of buffering the entire upload in memory", async () => {
  let resolveChunk1: (() => void) | undefined;
  const chunk1Arrived = new Promise<void>((resolve) => {
    resolveChunk1 = resolve;
  });
  let received = "";
  const server = createServer((req, res) => {
    req.on("data", (chunk: Buffer) => {
      received += chunk.toString("utf8");
      if (received.includes("first-")) resolveChunk1?.();
    });
    req.on("end", () => {
      res.writeHead(200, { "content-type": "application/json" });
      res.end("{}");
    });
  }).listen(0, "127.0.0.1");
  await new Promise((resolve) => server.once("listening", resolve));
  const { port } = server.address() as AddressInfo;

  const fakeCtx = {
    get: async (contract: { name?: string }) => {
      const works = worksOnM1(contract?.name);
      if (works) return works;
      if (contract?.name === "pi.files.files") {
        return { attach: async () => ({ url: "/upload/slot", path: "/uploads/a.txt" }) };
      }
      // sessionAt(ctx, session) calls ctx.get(Workspace, ...)
      return { info: { value: { workspace: "s1", kind: SessionWorkspace.name } }, release() {} };
    },
  } as unknown as Ctx;

  try {
    const created = await createUpload("s1", { name: "a.txt", sizeBytes: 12, mimeType: "text/plain" }, fakeCtx);
    const id = String(created.uploadId);
    const request = {
      params: { session: "s1", attachment: id },
      async *body() {
        yield Buffer.from("first-");
        // If receiveUpload buffers the whole body before calling fetch(), chunk1Arrived never resolves.
        await Promise.race([
          chunk1Arrived,
          new Promise((_, reject) => setTimeout(() => reject(new Error("upload buffered instead of streaming")), 500)),
        ]);
        yield Buffer.from("second");
      },
    } as unknown as HttpRequest;

    const result = await receiveUpload(request, port, fakeCtx, async () => true);
    assert.equal(received, "first-second");
    assert.equal((result.attachment as { sizeBytes: number }).sizeBytes, 12);
  } finally {
    server.closeAllConnections();
    server.close();
  }
});

it("bounds Pages sessions and evicts the oldest when full", () => {
  const pages = new Pages();
  try {
    pages.seen("phone", Date.now() + 600_000);
    const first = pages.redeem(pages.link("phone", "s1" as never, "/w/a"))?.session;
    assert.ok(first);
    let destroyed = 0;
    first.open.add({ destroy: () => { destroyed += 1; } });
    for (let i = 0; i < 600; i += 1) pages.redeem(pages.link("phone", "s1" as never, `/w/${i}`));
    assert.equal(pages.byToken(first.token), undefined);
    assert.equal(destroyed, 1);
  } finally {
    pages.end();
  }
});

it("bounds pending uploads map when many uploads are created", async () => {
  const fakeCtx = {
    get: async () => ({ info: { value: { workspace: "s1", kind: SessionWorkspace.name } } }),
  } as unknown as Ctx;
  for (const sizeBytes of [undefined, null, "", 0]) await createUpload("s1", { name: "a.txt", sizeBytes }, fakeCtx);
  for (const sizeBytes of [" ", "5", true, [5], -1, 1.5])
    await assert.rejects(createUpload("s1", { name: "a.txt", sizeBytes } as never, fakeCtx), /Invalid file size/);
  const first = await createUpload("s1", { name: "a.txt", sizeBytes: 5, mimeType: "text/plain" }, fakeCtx);
  for (let i = 0; i < 550; i += 1) {
    await createUpload("s1", { name: `f_${i}.txt`, sizeBytes: 5, mimeType: "text/plain" }, fakeCtx);
  }
  await assert.rejects(
    () =>
      receiveUpload(
        { params: { session: "s1", attachment: String(first.uploadId) }, async *body() {} } as unknown as HttpRequest,
        1,
        fakeCtx,
        async () => true,
      ),
    /gone/,
  );
});

it("refuses cut or errored uploads with a clear error and consumes attachments only after accept", async () => {
  const server = createServer((req, res) => {
    req.resume();
    req.on("end", () => {
      res.writeHead(200);
      res.end();
    });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address() as AddressInfo;
  try {
    const fakeCtx = {
      get: async (contract: { name?: string }) => {
        if (contract?.name === "pi.things.workspace") return { info: { value: { workspace: "s1", kind: SessionWorkspace.name } }, release() {} };
        const works = worksOnM1(contract?.name);
        if (works) return works;
        if (contract?.name === "pi.files.files") return { attach: async () => ({ url: "/put", path: "/tmp/file.bin" }) };
        throw new Error(`unexpected ${contract?.name}`);
      },
    } as unknown as Ctx;

    // 1. Cut upload (announced 12 bytes, only 6 sent) must be refused and not usable.
    const cut = await createUpload("s1", { name: "cut.txt", sizeBytes: 12, mimeType: "text/plain" }, fakeCtx);
    const cutId = String(cut.uploadId);
    await assert.rejects(
      () =>
        receiveUpload(
          {
            params: { session: "s1", attachment: cutId },
            headers: new Headers({ "content-length": "12" }),
            async *body() {
              yield Buffer.from("only-6");
            },
          } as unknown as HttpRequest,
          port,
          fakeCtx,
          async () => true,
        ),
      /cut short|incomplete|expected 12/i,
    );
    assert.throws(() => mentionsOf("s1", [{ id: cutId, name: "cut.txt" }]), /didn't finish uploading/);

    // 2. Mid-stream body error must surface a clear error, not generic "fetch failed".
    const broken = await createUpload("s1", { name: "err.txt", sizeBytes: 12, mimeType: "text/plain" }, fakeCtx);
    const brokenId = String(broken.uploadId);
    await assert.rejects(
      () =>
        receiveUpload(
          {
            params: { session: "s1", attachment: brokenId },
            async *body() {
              yield Buffer.from("part");
              throw new Error("the body could not be read whole");
            },
          } as unknown as HttpRequest,
          port,
          fakeCtx,
          async () => true,
        ),
      /cut short|could not be read whole/i,
    );

    // 3. Complete upload stays reusable across retries until consumeUploads is called after submit succeeds.
    const ok = await createUpload("s1", { name: "ok.txt", sizeBytes: 5, mimeType: "text/plain" }, fakeCtx);
    const okId = String(ok.uploadId);
    await receiveUpload(
      {
        params: { session: "s1", attachment: okId },
        headers: new Headers({ "content-length": "5" }),
        async *body() {
          yield Buffer.from("hello");
        },
      } as unknown as HttpRequest,
      port,
      fakeCtx,
      async () => true,
    );
    assert.equal(mentionsOf("s1", [{ id: okId, name: "ok.txt" }]).length, 1);
    // Simulate failed submit() followed by retry: attachment must still be available.
    assert.equal(mentionsOf("s1", [{ id: okId, name: "ok.txt" }]).length, 1);
    // Once accepted, consumeUploads removes it so replay is rejected.
    consumeUploads([{ id: okId, name: "ok.txt" }]);
    assert.throws(() => mentionsOf("s1", [{ id: okId, name: "ok.txt" }]), /didn't finish uploading/);
  } finally {
    server.closeAllConnections();
    server.close();
  }
});

it("bounds toolOutput transcript pages scanned on an unknown call ID", async () => {
  let scannedPages = 0;
  const fakeCtx = {
    get: async (contract: { name?: string }) => {
      if (contract?.name === "pi.things.workspace") {
        return { info: { value: { workspace: "s1", kind: SessionWorkspace.name } } };
      }
      if (contract?.name === "pi.things.things-list") {
        return {
          list: {
            value: { rows: [{ thing: "a1", kind: "pi.sessions.agent" }] },
            watch: async () => ({ value: { rows: [{ thing: "a1", kind: "pi.sessions.agent" }] }, start: () => {}, stop: async () => {} }),
          },
        };
      }
      if (contract?.name === "pi.sessions.agent") {
        return {
          main: {
            value: 1,
            watch: async () => ({ value: 1, start: () => {}, stop: async () => {} }),
          },
        };
      }
      // AgentConversation
      return {
        granted: new Set(["read"]),
        entries: async ({ maxEntry }: { maxEntry?: number }) => {
          scannedPages += 1;
          const start = maxEntry ?? 100_000;
          return {
            items: Array.from({ length: 100 }, (_, i) => ({ id: start - i, model: [] })),
            more: start - 100 > 1,
          };
        },
      };
    },
  } as unknown as Ctx;

  const result = await toolOutput({ params: { session: "s1", call: "missing_call_id" } } as unknown as HttpRequest, fakeCtx);
  assert.equal(result, undefined);
  assert.equal(scannedPages, 500);
});

it("bounds waiting for model providers to finish loading and returns ready models", async () => {
  const complete = {
    value: false,
    watch: async (ctx: Ctx) => {
      let end = (_: { kind: "stopped" | "aborted" }) => {};
      const closed = new Promise<{ kind: "stopped" | "aborted" }>((resolve) => {
        end = resolve;
      });
      if (ctx.abortSignal?.aborted) end({ kind: "aborted" });
      else ctx.abortSignal?.addEventListener("abort", () => end({ kind: "aborted" }), { once: true });
      return {
        value: false,
        start: () => {},
        stop: async () => {
          end({ kind: "stopped" });
          return { kind: "stopped" as const };
        },
        closed,
      };
    },
  };
  const readyRow = {
    provider: "prov-1",
    providerName: "Faux",
    name: "Faux",
    models: [{ model: "faux-1", name: "Faux 1", contextWindow: 128_000, reasoning: false }],
  };
  const makeCtx = (base: Ctx) =>
    Object.assign(Object.create(base), {
      get: async () => ({
        granted: new Set(["worker"]),
        complete,
        list: async () => [readyRow],
      }),
    }) as Ctx;

  const providers = await providersIn(makeCtx(BACKGROUND_CONTEXT as Ctx), "w1" as never, "own", 50);
  assert.deepEqual(providers.map(({ id, models }) => [id, models.length]), [["faux", 1]]);

  const caller = new AbortController();
  caller.abort(new Error("caller aborted"));
  await assert.rejects(
    providersIn(makeCtx(withAbortSignal(caller.signal, BACKGROUND_CONTEXT) as Ctx), "w1" as never, "own", 5_000),
  );
});
