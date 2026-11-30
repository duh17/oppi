/**
 * A sandbox session cannot publish to the host's live streams, or get a stream's key.
 *
 * The RTMP ingest and Oppi's API listen on the host's loopback. Gondolin maps the guest's gateway
 * address to the host's 127.0.0.1, so this boots a real VM with egress as a never-edited
 * workspace has it (all HTTP and TLS allowed) and sends, from the guest, what a producer and the
 * CLI would: an RTMP handshake, and an HTTP request for the stream list. Two loopback listeners on
 * the host, in place of the ingest and the API, must see nothing. The VM's network passes only
 * HTTP and TLS, and those never to loopback or private addresses. The key file and the local API
 * socket live in Oppi's data folder, which no sandbox mounts (`gondolin-manager.test.ts`).
 *
 * Requires QEMU and a guest image. Skipped automatically when this host cannot boot a VM.
 */
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createServer as createHttpServer, type Server as HttpServer } from "node:http";
import { createServer, type Server } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, beforeAll, describe, expect, it } from "vitest";

import { GondolinManager } from "../src/gondolin-manager.js";
import type { GondolinVm } from "../src/gondolin-ops.js";
import type { Workspace } from "../src/types.js";
import { realVmSkipReason } from "./helpers/real-vm.js";

const vmSkipReason = await realVmSkipReason();
if (vmSkipReason) console.log(`[sandbox-live-streams] Skipping: ${vmSkipReason}`);
const describeVm = describe.skipIf(vmSkipReason !== undefined);

/** A host loopback listener that records every byte any connection sends it. */
async function loopbackListener(): Promise<{
  server: Server;
  port: number;
  received: () => number;
}> {
  let bytes = 0;
  const server = createServer((socket) => {
    socket.on("data", (chunk: Buffer) => (bytes += chunk.length));
    socket.on("error", () => {});
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const address = server.address();
  if (!address || typeof address === "string") throw new Error("no port");
  return { server, port: address.port, received: () => bytes };
}

/**
 * Guest script: connect to `host:port` and send an RTMP C0+C1 (version 3, then 1536 bytes), as
 * ffmpeg's publish starts. Prints what the connection saw, then `done`.
 */
const RTMP_PROBE = `
const net = require("net");
const [host, port] = process.argv.slice(2);
const socket = net.connect(Number(port), host);
let got = 0;
socket.on("connect", () => {
  console.log("connected");
  socket.write(Buffer.concat([Buffer.from([3]), Buffer.alloc(1536, 7)]));
});
socket.on("data", (data) => (got += data.length));
socket.on("error", (error) => console.log("error " + error.code));
socket.on("close", () => { console.log("closed got=" + got); console.log("done"); process.exit(0); });
setTimeout(() => { console.log("timeout got=" + got); console.log("done"); process.exit(0); }, 8000);
`;

describeVm("a sandbox VM and the host's live streams", { timeout: 120_000 }, () => {
  let hostDir: string;
  let manager: GondolinManager;
  let vm: GondolinVm;
  let ingest: Awaited<ReturnType<typeof loopbackListener>>;
  let api: HttpServer;
  let apiPort = 0;
  let apiRequests = 0;
  let gateway = "";

  beforeAll(async () => {
    hostDir = mkdtempSync(join(tmpdir(), "sandbox-live-streams-"));
    manager = new GondolinManager();
    const workspace: Workspace = {
      id: "stream-guard",
      name: "Stream guard",
      runtime: "sandbox",
      // Allowed Hosts never edited: every HTTP and TLS host is allowed.
      sandboxConfig: {},
      createdAt: Date.now(),
      updatedAt: Date.now(),
    };
    vm = await manager.ensureWorkspaceVm(workspace, hostDir, () => []);

    ingest = await loopbackListener();
    api = createHttpServer((_req, res) => {
      apiRequests += 1;
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ streams: [{ name: "sim", url: "rtmp://127.0.0.1/live/sim-key" }] }));
    });
    await new Promise<void>((resolve) => api.listen(0, "127.0.0.1", resolve));
    const address = api.address();
    if (!address || typeof address === "string") throw new Error("no port");
    apiPort = address.port;

    const route = await vm.exec("ip route show default");
    gateway = /via (\d+\.\d+\.\d+\.\d+)/.exec(route.stdout)?.[1] ?? "";
  }, 90_000);

  afterAll(async () => {
    if (manager) await manager.stopAll();
    ingest?.server.close();
    api?.close();
    if (hostDir) rmSync(hostDir, { recursive: true, force: true });
  }, 30_000);

  it("finds the gateway that leads to the host", () => {
    expect(gateway).toMatch(/^\d+\.\d+\.\d+\.\d+$/);
  });

  it("SAFE: an RTMP publish from the guest never reaches a loopback listener on the host", async () => {
    writeFileSync(join(hostDir, "rtmp-probe.cjs"), RTMP_PROBE);
    for (const host of [gateway, "localhost", "host.docker.internal"]) {
      const result = await vm.exec(`node /workspace/rtmp-probe.cjs ${host} ${ingest.port}`);
      // The probe ran to its end in the guest.
      expect(result.stdout, `${host}: ${result.stderr}`).toContain("done");
      expect(result.stdout).not.toMatch(/got=[1-9]/);
    }
    expect(ingest.received()).toBe(0);
  });

  it("SAFE: an HTTP request from the guest never reaches Oppi's API on the host's loopback", async () => {
    for (const host of [gateway, "localhost", "127.0.0.1"]) {
      const result = await vm.exec(
        `curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://${host}:${apiPort}/media/v1/streams || true`,
      );
      // No answer from the host's listener: refused, blocked by the sandbox, or out of time.
      expect(result.stdout.trim(), host).not.toBe("200");
    }
    expect(apiRequests).toBe(0);
  });
});
