import { chmodSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";

import { HostFacilityReader, probeQemu } from "../src/host-facilities.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { createIdentityRoutes } from "../src/routes/identity.js";
import type { RouteContext } from "../src/routes/types.js";
import type { ServerConfig } from "../src/types/config.js";
import { makeResponse, makeUnconfiguredVoiceBackendHealth } from "./harness/route-test-helpers.js";
import { makeTempDir } from "./harness/temp-dir.js";

function gate(): { promise: Promise<void>; open: () => void } {
  let open: () => void = () => {};
  const promise = new Promise<void>((resolve) => {
    open = resolve;
  });
  return { promise, open };
}

describe("host facilities", () => {
  const path = process.env.PATH;
  afterEach(() => {
    process.env.PATH = path;
  });

  /** A PATH of one folder holding `qemu-system-aarch64` as `script`, or nothing. */
  function qemuOnPath(script?: string): void {
    const bin = makeTempDir("oppi-host-qemu-");
    if (script !== undefined) {
      const qemu = join(bin, "qemu-system-aarch64");
      writeFileSync(qemu, `#!/bin/sh\n${script}\n`);
      chmodSync(qemu, 0o755);
    }
    process.env.PATH = bin;
  }

  it("finds QEMU that answers, misses it only where no QEMU is on PATH, and reads a broken one as unknown", async () => {
    qemuOnPath("echo 'QEMU emulator version 9.2.0'");
    expect(await probeQemu()).toBe("installed");
    qemuOnPath();
    expect(await probeQemu()).toBe("missing");
    qemuOnPath("exit 3");
    expect(await probeQemu()).toBe("unknown");
  });

  it("answers at once with the last read, reads again in the background, and reads a failed probe as present", async () => {
    let installed = false;
    let fail = false;
    let hold = gate();
    let reads = 0;
    const reader = new HostFacilityReader({
      sandbox: async () => {
        reads += 1;
        await hold.promise;
        if (fail) throw new Error("probe broke");
        return installed;
      },
    });

    // Before the first read ends there is nothing to say, and the request does not wait for it.
    expect(reader.current()).toBeUndefined();
    expect(reader.current()).toBeUndefined();
    expect(reads).toBe(1);
    hold.open();
    await reader.refresh();
    expect(reader.current()).toEqual({ sandbox: false });

    // The host gains QEMU: the read that starts the probe still answers the old value.
    installed = true;
    hold = gate();
    expect(reader.current()).toEqual({ sandbox: false });
    hold.open();
    await reader.refresh();
    expect(reader.current()).toEqual({ sandbox: true });

    installed = false;
    fail = true;
    await reader.refresh();
    expect(reader.current()).toEqual({ sandbox: true });
  });
});

describe("capabilities.host in GET /server/info", () => {
  async function info(
    hostFacilities?: RouteContext["hostFacilities"],
    config: Partial<ServerConfig> = {},
  ) {
    const ctx = {
      storage: {
        getConfig: () => ({ configVersion: 2, ...config }),
        listWorkspaces: () => [],
        listSessions: () => [],
        getDataDir: () => makeTempDir("oppi-host-info-"),
      },
      sessions: { durableSessionsAvailable: () => false },
      sessionRuntimes: { getActiveSessionIds: () => new Set() },
      skillRegistry: { list: () => [] },
      getModelCatalog: () => [],
      voiceBackendHealth: makeUnconfiguredVoiceBackendHealth(),
      serverStartedAt: Date.now(),
      serverVersion: "test",
      piVersion: "test",
      hostFacilities,
    } as unknown as RouteContext;
    const res = makeResponse();
    await createIdentityRoutes(
      ctx,
      createRouteHelpers(),
    )({
      method: "GET",
      path: "/server/info",
      url: new URL("http://localhost/server/info"),
      req: {} as never,
      res: res as never,
    });
    expect(res.statusCode).toBe(200);
    return JSON.parse(res.body) as { capabilities: { host?: unknown } };
  }

  it("says whether the host has QEMU and a device-reachable shell, and nothing before the first read", async () => {
    expect((await info(() => ({ sandbox: false }))).capabilities.host).toEqual({
      version: 1,
      sandbox: false,
      shell: true,
    });
    expect((await info(() => undefined)).capabilities.host).toBeUndefined();
  });

  it("reports the shell as unreachable only when terminal.hostShell is false", async () => {
    expect(
      (await info(() => ({ sandbox: true }), { terminal: { hostShell: false } })).capabilities.host,
    ).toEqual({ version: 1, sandbox: true, shell: false });
    expect(
      (await info(() => ({ sandbox: true }), { terminal: { hostShell: true } })).capabilities.host,
    ).toEqual({ version: 1, sandbox: true, shell: true });
  });

  it("reports the shell as unreachable before the first probe when terminal.hostShell is false", async () => {
    // The shell is the owner's config, known before the QEMU probe ends: a client that asks right
    // after startup hears `shell: false` instead of reading a missing `host` as reachable.
    expect(
      (await info(() => undefined, { terminal: { hostShell: false } })).capabilities.host,
    ).toEqual({ version: 1, sandbox: true, shell: false });
  });
});
