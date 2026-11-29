/**
 * A sandbox session cannot read live-document sources. Their routes need the owner's token or a
 * paired device's, which live in the server's data directory and the owner's local socket, neither
 * of which a sandbox VM mounts; this boots a real VM with the default egress (Allowed Hosts never
 * edited: every public host) and shows it has no `oppi` command and that no request it makes to
 * this host reaches a server listening on every interface, by address or by name.
 *
 * Requires QEMU and a Gondolin guest image; skipped, not passed, without them.
 */
import { createServer, type Server } from "node:http";
import { mkdtempSync, rmSync } from "node:fs";
import { networkInterfaces, tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, beforeAll, describe, expect, it } from "vitest";

import { GondolinManager } from "../src/gondolin-manager.js";
import type { GondolinVm } from "../src/gondolin-ops.js";
import type { Workspace } from "../src/types.js";
import { realVmSkipReason } from "./helpers/real-vm.js";

const vmSkipReason = await realVmSkipReason();
if (vmSkipReason) console.log(`[sources-sandbox] Skipping: ${vmSkipReason}`);
const describeVm = describe.skipIf(vmSkipReason !== undefined);

describeVm("sources from a sandbox", { timeout: 120_000 }, () => {
  let hostDir: string;
  let manager: GondolinManager;
  let vm: GondolinVm;
  let server: Server;
  let port: number;
  const seen: string[] = [];

  beforeAll(async () => {
    // Stands in for the Oppi server: answers every request, and records it.
    server = createServer((req, res) => {
      seen.push(req.url ?? "");
      res.writeHead(200, { "Content-Type": "text/csv" });
      res.end("t,v\n1,2\n");
    });
    await new Promise<void>((resolve) => server.listen(0, "0.0.0.0", resolve));
    port = (server.address() as { port: number }).port;

    hostDir = mkdtempSync(join(tmpdir(), "oppi-sources-sandbox-"));
    const workspace: Workspace = {
      id: "sources-sandbox",
      name: "Sources sandbox",
      runtime: "sandbox",
      createdAt: Date.now(),
      updatedAt: Date.now(),
    };
    manager = new GondolinManager();
    vm = await manager.ensureWorkspaceVm(workspace, hostDir, () => []);
  }, 90_000);

  afterAll(async () => {
    if (manager) await manager.stopAll();
    if (hostDir) rmSync(hostDir, { recursive: true, force: true });
    await new Promise((resolve) => server?.close(resolve));
  }, 30_000);

  it("has no oppi command", async () => {
    const result = await vm.exec("command -v oppi || echo none");
    expect(result.stdout.trim()).toBe("none");
  });

  it("reaches no server on this host, by any of its addresses or names", async () => {
    const addresses = Object.values(networkInterfaces())
      .flat()
      .filter((entry) => entry?.family === "IPv4")
      .map((entry) => entry!.address);
    const targets = [
      ...new Set([...addresses, "localhost", "host.docker.internal", "192.168.127.1"]),
    ];
    for (const host of targets) {
      const result = await vm.exec(
        `curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://${host}:${port}/data-sources || true`,
      );
      // No answer, or the sandbox's own refusal: never the host server's 200.
      expect(result.stdout.trim(), host).toMatch(/^(000|[45]\d\d)$/);
    }
    expect(seen).toEqual([]);
  });
});
