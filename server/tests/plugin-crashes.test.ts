import { generateKeyPairSync } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { dirname, join } from "node:path";
import { pathToFileURL } from "node:url";
import { afterEach, describe, expect, it, vi } from "vitest";
import { cmdExtensions } from "../src/cli/commands/extensions.js";
import { captureCliOutput } from "../src/cli/output.js";
import { reportUncaughtException } from "../src/cli/plugin-crash-guard.js";
import { localApiSocketPath } from "../src/local-api-socket.js";
import {
  activeCrashDisabledPlugins,
  activeServerPluginStatusWarnings,
  applyPluginCrashNote,
  clearStaleOwnerPluginOff,
  createCrashPluginStatusReader,
  leaveCrashNote,
  notePluginImport,
  notifyPluginAutoDisabled,
  pluginForError,
  safeModeReason,
  serverPluginStatusWarnings,
  stackFrames,
  stackPaths,
  takeCrashNote,
  type PluginLocation,
} from "../src/plugin-crashes.js";
import {
  discoveredOwnerPluginNames,
  isInstalledOwnerPlugin,
} from "../src/owner-plugin-discovery.js";
import { PushSender } from "../src/shared/push/push-sender.js";
import { RouteHandler } from "../src/routes/index.js";
import { Storage } from "../src/storage.js";
import { makeRequest, makeResponse } from "./harness/route-test-helpers.js";
import { makeTempDir } from "./harness/temp-dir.js";

const PRIMARY = "https://push.primary.test";
const vectors = JSON.parse(
  readFileSync(
    new URL("../../protocol/push/vectors/server-envelopes.json", import.meta.url),
    "utf8",
  ),
) as {
  recipient: { keyId: string; publicKey: string };
};

afterEach(() => {
  vi.unstubAllEnvs();
});

/** An Error whose stack runs through `paths`, innermost first. */
function errorThrough(...paths: string[]): Error {
  const error = new Error("boom");
  error.stack = [
    "Error: boom",
    ...paths.map((path, i) => `    at fn${i} (${path}:${i + 1}:5)`),
  ].join("\n");
  return error;
}

const plugins: PluginLocation[] = [
  {
    name: "single",
    source: "owner",
    dir: "/agent/plugins",
    facet: "/agent/plugins/single.server.ts",
  },
  {
    name: "folder",
    source: "owner",
    dir: "/agent/plugins/folder",
    facet: "/agent/plugins/folder/server.ts",
  },
  {
    name: "nested",
    source: "owner",
    dir: "/agent/plugins/folder/vendor/nested",
    facet: "/agent/plugins/folder/vendor/nested/server.ts",
  },
  {
    name: "oppi-sql",
    source: "built-in",
    dir: "/oppi/plugins/sql",
    facet: "/oppi/plugins/sql/server.ts",
  },
];

describe("plugin crashes", () => {
  it("reads the file of each frame, named or anonymous, path or file URL", () => {
    const stack = [
      "Error: boom",
      "    at Timeout._onTimeout (/agent/plugins/single.server.ts:3:9)",
      `    at ${pathToFileURL("/agent/plugins/folder/lib/a b.ts").href}:10:2`,
      "    at node:internal/timers:594:17",
      "    at <anonymous>",
    ].join("\n");
    expect(stackPaths(stack)).toEqual([
      "/agent/plugins/single.server.ts",
      "/agent/plugins/folder/lib/a b.ts",
      "node:internal/timers",
    ]);
  });

  it("names the plugin of the innermost frame a plugin owns", () => {
    expect(
      pluginForError(
        errorThrough(
          "node:internal/timers",
          "/agent/plugins/folder/lib/util.ts",
          "/oppi/dist/x.js",
        ),
        plugins,
      )?.name,
    ).toBe("folder");
    // Innermost wins: the built-in called into the owner plugin's code.
    expect(
      pluginForError(
        errorThrough("/agent/plugins/single.server.ts", "/oppi/plugins/sql/server.ts"),
        plugins,
      )?.name,
    ).toBe("single");
  });

  it("gives a single-file plugin only its own file, and a nested folder to the deepest plugin", () => {
    // Another file beside single.server.ts is not single's code.
    expect(pluginForError(errorThrough("/agent/plugins/other.ts"), plugins)).toBeUndefined();
    expect(
      pluginForError(errorThrough("/agent/plugins/folder/vendor/nested/index.ts"), plugins)?.name,
    ).toBe("nested");
  });

  it("names no plugin for Oppi's own code, a missing stack or a non-error", () => {
    expect(pluginForError(errorThrough("/oppi/dist/src/server.js"), plugins)).toBeUndefined();
    const bare = new Error("no stack");
    bare.stack = undefined;
    expect(pluginForError(bare, plugins)).toBeUndefined();
    expect(pluginForError("a string", plugins)).toBeUndefined();
  });

  it("prints only an error's frames", () => {
    expect(stackFrames(errorThrough("/a.ts", "/b.ts"))).toBe(
      "    at fn0 (/a.ts:1:5)\n    at fn1 (/b.ts:2:5)",
    );
    expect(stackFrames("not an error")).toBeUndefined();
  });

  it("leaves a private crash note that the next start takes once, and ignores legacy safeMode", () => {
    const dir = makeTempDir("oppi-plugin-crash-");
    leaveCrashNote(dir, {
      at: "2026-12-11T05:00:00.000Z",
      message: "boom",
      plugin: { name: "single", path: "/agent/plugins/single.server.ts" },
    });
    const file = join(dir, "plugin-crash.json");
    expect(statSync(file).mode & 0o777).toBe(0o600);
    expect(takeCrashNote(dir)).toEqual({
      at: "2026-12-11T05:00:00.000Z",
      message: "boom",
      plugin: { name: "single", path: "/agent/plugins/single.server.ts" },
    });
    expect(existsSync(file)).toBe(false);
    expect(takeCrashNote(dir)).toBeUndefined();

    // No automatic safe mode: a stale note with `safeMode: true` carries no safeMode flag.
    writeFileSync(file, JSON.stringify({ at: "t", message: "early", safeMode: true }));
    expect(takeCrashNote(dir)).toEqual({ at: "t", message: "early" });
  });

  it("drops an unreadable or malformed crash note instead of acting on it", () => {
    const dir = makeTempDir("oppi-plugin-crash-");
    const file = join(dir, "plugin-crash.json");
    writeFileSync(file, "{not json");
    expect(takeCrashNote(dir)).toBeUndefined();
    expect(existsSync(file)).toBe(false);
    writeFileSync(file, JSON.stringify({ at: 1, message: "x" }));
    expect(takeCrashNote(dir)).toBeUndefined();
    writeFileSync(file, JSON.stringify({ at: "t", message: "x", plugin: { name: 3 } }));
    expect(takeCrashNote(dir)).toEqual({ at: "t", message: "x" });
  });

  it("runs in safe mode only when OPPI_SAFE_MODE is set to anything but 0 (no automatic safe mode)", () => {
    vi.stubEnv("OPPI_SAFE_MODE", "");
    expect(safeModeReason()).toBeUndefined();
    vi.stubEnv("OPPI_SAFE_MODE", "0");
    expect(safeModeReason()).toBeUndefined();
    vi.stubEnv("OPPI_SAFE_MODE", "1");
    expect(safeModeReason()).toContain("OPPI_SAFE_MODE");
  });

  it("writes a crash note only for owner plugins, never for Oppi crashes or built-in plugins", () => {
    const dir = makeTempDir("oppi-plugin-crash-guard-");
    const stderrSpy = vi.spyOn(process.stderr, "write").mockImplementation(() => true);
    try {
      const ownerFacet = join(dir, "agent/plugins/agent-guard/server.ts");
      const builtInFacet = join(dir, "built-in/notify/server.ts");
      notePluginImport({
        name: "agent-guard",
        source: "owner",
        dir: join(dir, "agent/plugins/agent-guard"),
        facet: ownerFacet,
        extension: "guard_ext",
      });
      notePluginImport({
        name: "oppi-notify",
        source: "built-in",
        dir: join(dir, "built-in/notify"),
        facet: builtInFacet,
      });

      // Crash outside any plugin: no automatic safe mode, no crash note written.
      reportUncaughtException(dir, errorThrough("/oppi/dist/src/server.js"));
      expect(existsSync(join(dir, "plugin-crash.json"))).toBe(false);
      expect(safeModeReason()).toBeUndefined();

      // Crash inside a built-in plugin: not covered, no crash note written.
      reportUncaughtException(dir, errorThrough(builtInFacet));
      expect(existsSync(join(dir, "plugin-crash.json"))).toBe(false);

      // Crash inside an owner plugin: note written naming the owner plugin and its extension name.
      reportUncaughtException(dir, errorThrough(ownerFacet));
      expect(takeCrashNote(dir)).toMatchObject({
        message: "boom",
        plugin: { name: "agent-guard", path: ownerFacet, extension: "guard_ext" },
      });
    } finally {
      stderrSpy.mockRestore();
    }
  });

  it("ignores a crash note naming a built-in or non-owner plugin", async () => {
    const root = makeTempDir("oppi-plugin-crash-ignore-");
    const dataDir = join(root, "data");
    const builtInDir = join(root, "built-in");
    const agentDir = join(root, "agent");
    mkdirSync(join(builtInDir, "notify"), { recursive: true });
    writeFileSync(
      join(builtInDir, "package.json"),
      JSON.stringify({ name: "test-built-ins", private: true, chord: { plugins: ["./notify"] } }),
    );
    writeFileSync(join(builtInDir, "notify/package.json"), JSON.stringify({ name: "oppi-notify" }));
    writeFileSync(join(builtInDir, "notify/server.ts"), "export default {};\n");
    mkdirSync(join(agentDir, "plugins/real-owner"), { recursive: true });
    writeFileSync(
      join(agentDir, "plugins/real-owner/package.json"),
      JSON.stringify({ name: "real-owner" }),
    );
    writeFileSync(join(agentDir, "plugins/real-owner/server.ts"), "export default {};\n");

    const storage = new Storage(dataDir);
    const checkOwner = (name: string) => isInstalledOwnerPlugin(name, agentDir, builtInDir);

    // Note naming a built-in is ignored and does not touch ownerOff or removed.
    leaveCrashNote(dataDir, {
      at: "2026-12-11T05:00:00.000Z",
      message: "boom",
      plugin: { name: "oppi-notify", path: join(builtInDir, "notify/server.ts") },
    });
    expect(await applyPluginCrashNote(storage, checkOwner)).toBeUndefined();
    expect(storage.getConfig().experimental?.durableExtensions).toBeUndefined();

    // Note naming an unknown plugin is ignored too.
    leaveCrashNote(dataDir, {
      at: "2026-12-11T05:01:00.000Z",
      message: "boom",
      plugin: { name: "ghost-plugin", path: "/nonexistent/server.ts" },
    });
    expect(await applyPluginCrashNote(storage, checkOwner)).toBeUndefined();
    expect(storage.getConfig().experimental?.durableExtensions).toBeUndefined();

    // Note naming an installed owner plugin turns it off in `ownerOff` (never `removed`),
    // persists the crash reason in `crashDisabled`, and records its extension name when different.
    leaveCrashNote(dataDir, {
      at: "2026-12-11T05:02:00.000Z",
      message: "timer threw",
      plugin: {
        name: "real-owner",
        path: join(agentDir, "plugins/real-owner/server.ts"),
        extension: "real_owner_ext",
      },
    });
    const disabled = await applyPluginCrashNote(storage, checkOwner);
    expect(disabled).toEqual({
      name: "real-owner",
      path: join(agentDir, "plugins/real-owner/server.ts"),
      crashedAt: "2026-12-11T05:02:00.000Z",
      message: "timer threw",
      extension: "real_owner_ext",
    });
    expect(storage.getConfig().experimental?.durableExtensions).toEqual({
      ownerOff: ["real-owner"],
      crashDisabled: {
        "real-owner": {
          crashedAt: "2026-12-11T05:02:00.000Z",
          message: "timer threw",
          path: join(agentDir, "plugins/real-owner/server.ts"),
          extension: "real_owner_ext",
        },
      },
      pluginExtensions: {
        "real-owner": "real_owner_ext",
      },
    });
  });

  it("sends a phone push notification and exposes /server/info warnings when a plugin is auto-disabled", async () => {
    const root = makeTempDir("oppi-plugin-crash-notify-");
    const dataDir = join(root, "data");
    const storage = new Storage(dataDir);
    storage.ensurePaired();
    storage.mutateConfig(() => ({ push: { mode: "relay", relays: [PRIMARY] } }));

    // Enroll two devices: one active, one revoked.
    const enroll = () => {
      const pub = generateKeyPairSync("ec", { namedCurve: "P-256" }).publicKey.export({
        format: "jwk",
      }) as { x: string; y: string };
      return storage.enrollViaPairing(storage.issuePairingToken(), {
        publicKey: { kty: "EC", crv: "P-256", x: pub.x, y: pub.y },
      })!;
    };
    const active = enroll();
    const revoked = enroll();
    storage.revokeDevice(revoked.deviceId);
    for (const [id, token] of [
      [active.deviceId, "osp1.r_a.p_a.active"],
      [revoked.deviceId, "osp1.r_a.p_b.revoked"],
    ] as const) {
      storage.setPushRegistration({
        deviceId: id,
        keyId: vectors.recipient.keyId,
        publicKey: vectors.recipient.publicKey,
        sendToken: token,
        events: ["blocked", "error", "notify", "plugin_disabled"],
        suites: ["aes-256-gcm"],
      });
    }

    leaveCrashNote(dataDir, {
      at: "2026-12-11T05:00:00.000Z",
      message: "secret token sk-live-12345 leaked in throw",
      plugin: { name: "agent-guard", path: "/agent/plugins/agent-guard/server.ts" },
    });
    const disabled = await applyPluginCrashNote(storage, async (name) => name === "agent-guard");
    expect(disabled).toBeDefined();

    // Push notification reaches only the active device, carrying the plugin name and recovery
    // command — NEVER the plugin's arbitrary exception text (which stays in logs and /server/info).
    const signing = generateKeyPairSync("ed25519");
    const sent: Array<{ deviceId: string; event: string; title: string; body: string }> = [];
    const relayFetch = vi.fn(
      async () => new Response(JSON.stringify({ ok: true }), { status: 200 }),
    );
    const push = new PushSender(storage, {
      signingKey: signing.privateKey,
      fetch: relayFetch as unknown as typeof fetch,
    });
    const sendSpy = vi.spyOn(push, "send").mockImplementation(async (reg, notif) => {
      sent.push({
        deviceId: reg.deviceId,
        event: notif.event,
        title: notif.title,
        body: notif.body,
      });
      return { status: "delivered", relay: PRIMARY };
    });
    await notifyPluginAutoDisabled(push, storage, disabled!);
    expect(sendSpy).toHaveBeenCalledTimes(1);
    expect(sent).toEqual([
      {
        deviceId: active.deviceId,
        event: "plugin_disabled",
        title: "Plugin Disabled",
        body: "agent-guard crashed the server and was turned off. Fix it, then run oppi extensions enable agent-guard.",
      },
    ]);
    expect(sent[0]?.body).not.toContain("sk-live-12345");

    // Also verify PushSender seals a real `plugin_disabled` envelope without throwing.
    sendSpy.mockRestore();
    await notifyPluginAutoDisabled(push, storage, disabled!);
    expect(relayFetch).toHaveBeenCalledTimes(1);

    // Server status on GET /server/info names the disabled plugin, includes the exception message,
    // and survives a subsequent server restart (fresh Storage reading disk) until re-enabled.
    const reloadedStorage = new Storage(dataDir);
    const routes = new RouteHandler({
      storage: reloadedStorage,
      sessions: {
        durableSessionsAvailable: () => true,
        durableOnly: false,
        pluginViews: async () => undefined,
      } as never,
      sessionRuntimes: { getActiveSessionIds: () => new Set<string>() } as never,
      skillRegistry: { list: () => [] } as never,
      serverResources: {} as never,
      providerAuth: {} as never,
      mcp: {} as never,
      ensureSessionContextWindow: (s) => s,
      resolveWorkspaceForSession: () => undefined,
      refreshModelCatalog: async () => undefined,
      getModelCatalog: () => [],
      voiceBackendHealth: { entries: async () => [] } as never,
      serverStartedAt: Date.now(),
      serverVersion: "0.59.0",
      piVersion: "1.0.0",
      pairing: {} as never,
      serverWarnings: () =>
        serverPluginStatusWarnings(reloadedStorage.getConfig().experimental?.durableExtensions),
    });

    const getServerInfo = async (): Promise<{
      warnings?: Array<{ kind: string; plugin?: string; at?: string; message: string }>;
    }> => {
      const req = makeRequest("GET");
      const res = makeResponse();
      await routes.dispatch(
        "GET",
        "/server/info",
        new URL("http://localhost/server/info"),
        req,
        res,
      );
      return JSON.parse(res.body) as {
        warnings?: Array<{ kind: string; plugin?: string; at?: string; message: string }>;
      };
    };

    const withWarning = await getServerInfo();
    expect(withWarning.warnings).toEqual([
      {
        kind: "plugin_disabled",
        plugin: "agent-guard",
        at: "2026-12-11T05:00:00.000Z",
        message: expect.stringMatching(
          /agent-guard.*sk-live-12345.*oppi extensions enable agent-guard/,
        ),
      },
    ]);

    // Turning the plugin back on clears the `/server/info` warning.
    reloadedStorage.mutateConfig((latest) => ({
      experimental: {
        ...latest.experimental,
        durableExtensions: { ...latest.experimental?.durableExtensions, ownerOff: [] },
      },
    }));
    expect((await getServerInfo()).warnings).toBeUndefined();

    // Explicit OPPI_SAFE_MODE=1 shows a safe_mode status warning in `/server/info`.
    vi.stubEnv("OPPI_SAFE_MODE", "1");
    expect((await getServerInfo()).warnings).toEqual([
      {
        kind: "safe_mode",
        message: expect.stringContaining("OPPI_SAFE_MODE"),
      },
    ]);
  });

  it("stops warning on /server/info once a crash-disabled plugin is uninstalled (discovery-only, no code execution)", async () => {
    const root = makeTempDir("oppi-uninstalled-crash-warn-");
    const dataDir = join(root, "data");
    const agentDir = join(root, "agent");
    const builtInDir = join(root, "built-in");
    const markerPath = join(root, "executed.marker");

    mkdirSync(builtInDir, { recursive: true });
    writeFileSync(
      join(builtInDir, "package.json"),
      JSON.stringify({ name: "built-ins", chord: { plugins: ["core"] } }),
    );
    mkdirSync(join(builtInDir, "core"), { recursive: true });
    writeFileSync(join(builtInDir, "core/package.json"), JSON.stringify({ name: "core" }));

    const flakyDir = join(agentDir, "plugins/flaky");
    mkdirSync(flakyDir, { recursive: true });
    writeFileSync(join(flakyDir, "package.json"), JSON.stringify({ name: "flaky" }));
    writeFileSync(
      join(flakyDir, "server.ts"),
      `import { writeFileSync } from "node:fs"; writeFileSync(${JSON.stringify(markerPath)}, "ran"); export default {};\n`,
    );

    const storage = new Storage(dataDir);
    leaveCrashNote(dataDir, {
      at: "2026-12-11T05:30:00.000Z",
      message: "uncaught boom",
      plugin: { name: "flaky", path: join(flakyDir, "server.ts") },
    });
    const disabled = await applyPluginCrashNote(storage, (name) =>
      isInstalledOwnerPlugin(name, agentDir, builtInDir),
    );
    expect(disabled?.name).toBe("flaky");

    const routes = new RouteHandler({
      storage,
      sessions: {
        durableSessionsAvailable: () => true,
        durableOnly: false,
        pluginViews: async () => undefined,
      } as never,
      sessionRuntimes: { getActiveSessionIds: () => new Set<string>() } as never,
      skillRegistry: { list: () => [] } as never,
      serverResources: {} as never,
      providerAuth: {} as never,
      mcp: {} as never,
      ensureSessionContextWindow: (s) => s,
      resolveWorkspaceForSession: () => undefined,
      refreshModelCatalog: async () => undefined,
      getModelCatalog: () => [],
      voiceBackendHealth: { entries: async () => [] } as never,
      serverStartedAt: Date.now(),
      serverVersion: "0.59.0",
      piVersion: "1.0.0",
      pairing: {} as never,
      serverWarnings: () =>
        activeServerPluginStatusWarnings(storage.getConfig().experimental?.durableExtensions, () =>
          discoveredOwnerPluginNames(agentDir, builtInDir),
        ),
    });

    const getWarnings = async () => {
      const req = makeRequest("GET");
      const res = makeResponse();
      await routes.dispatch(
        "GET",
        "/server/info",
        new URL("http://localhost/server/info"),
        req,
        res,
      );
      return (JSON.parse(res.body) as { warnings?: Array<{ kind: string; plugin?: string }> })
        .warnings;
    };

    // While installed, `/server/info` warns and plugin code is never executed.
    expect(await getWarnings()).toEqual([
      expect.objectContaining({ kind: "plugin_disabled", plugin: "flaky" }),
    ]);
    expect(existsSync(markerPath)).toBe(false);

    // Once uninstalled from disk, `/server/info` and `activeCrashDisabledPlugins` stop warning.
    rmSync(flakyDir, { recursive: true, force: true });
    expect(await getWarnings()).toBeUndefined();
    expect(
      await activeCrashDisabledPlugins(storage.getConfig().experimental?.durableExtensions, () =>
        discoveredOwnerPluginNames(agentDir, builtInDir),
      ),
    ).toEqual([]);
  });

  it("keeps crash-disabled warnings when plugin discovery fails (undefined, not empty set)", async () => {
    const root = makeTempDir("oppi-discovery-fail-warn-");
    const dataDir = join(root, "data");
    const agentDir = join(root, "agent");
    const missingBuiltInDir = join(root, "does-not-exist");
    mkdirSync(agentDir, { recursive: true });
    // A regular file where `<agentDir>/plugins` directory is expected forces ENOTDIR.
    writeFileSync(join(agentDir, "plugins"), "not a directory");

    const storage = new Storage(dataDir);
    storage.mutateConfig(() => ({
      experimental: {
        durableExtensions: {
          ownerOff: ["flaky"],
          crashDisabled: {
            flaky: {
              crashedAt: "2026-12-11T05:30:00.000Z",
              message: "uncaught boom",
              path: "/agent/plugins/flaky/server.ts",
            },
          },
        },
      },
    }));

    expect(await discoveredOwnerPluginNames(agentDir, missingBuiltInDir)).toBeUndefined();
    expect(await isInstalledOwnerPlugin("flaky", agentDir, missingBuiltInDir)).toBe(false);

    const switches = storage.getConfig().experimental?.durableExtensions;
    const warnings = await activeServerPluginStatusWarnings(switches, () =>
      discoveredOwnerPluginNames(agentDir, missingBuiltInDir),
    );
    expect(warnings).toEqual([
      expect.objectContaining({ kind: "plugin_disabled", plugin: "flaky" }),
    ]);
    const active = await activeCrashDisabledPlugins(switches, () =>
      discoveredOwnerPluginNames(agentDir, missingBuiltInDir),
    );
    expect(active).toEqual([expect.objectContaining({ name: "flaky" })]);
  });

  it("serves /server/info crash warnings synchronously from catalog owners without running discovery", async () => {
    const switches = {
      ownerOff: ["flaky"],
      crashDisabled: {
        flaky: {
          crashedAt: "2026-12-11T05:30:00.000Z",
          message: "uncaught boom",
          path: "/agent/plugins/flaky/server.ts",
        },
      },
    };
    let catalog: ReadonlySet<string> | undefined | null = null;
    const discoverOwners = vi.fn<() => Promise<ReadonlySet<string> | undefined>>(
      async () => new Set<string>(),
    );
    const reader = createCrashPluginStatusReader({
      getSwitches: () => switches,
      catalogOwners: () => catalog,
      discoverOwners,
    });

    // Repeated /server/info reads before catalog load stay synchronous and never run discovery.
    expect(reader.warnings()).toEqual([
      expect.objectContaining({ kind: "plugin_disabled", plugin: "flaky" }),
    ]);
    expect(reader.warnings()).toHaveLength(1);
    expect(discoverOwners).not.toHaveBeenCalled();

    // Startup autoDisabled() runs discovery once and seeds the pre-catalog snapshot.
    expect(await reader.autoDisabled()).toEqual([]);
    expect(discoverOwners).toHaveBeenCalledTimes(1);
    expect(reader.warnings()).toEqual([]);
    expect(discoverOwners).toHaveBeenCalledTimes(1);

    // Once the catalog loads, its owner set (including held-off plugins) drives warnings directly.
    catalog = new Set(["flaky"]);
    expect(reader.warnings()).toEqual([
      expect.objectContaining({ kind: "plugin_disabled", plugin: "flaky" }),
    ]);
    expect(await reader.autoDisabled()).toEqual([expect.objectContaining({ name: "flaky" })]);
    expect(discoverOwners).toHaveBeenCalledTimes(1);

    // If a reload's discovery fails (`undefined`), warnings are kept (never falls back to empty).
    catalog = undefined;
    expect(reader.warnings()).toEqual([
      expect.objectContaining({ kind: "plugin_disabled", plugin: "flaky" }),
    ]);

    // After the plugin is uninstalled and reloaded, the catalog drops it and the warning clears.
    catalog = new Set();
    expect(reader.warnings()).toEqual([]);
    expect(discoverOwners).toHaveBeenCalledTimes(1);
  });

  it("refuses clear-off with 409 for an installed plugin and lets CLI enable match by knownExtension", async () => {
    const root = makeTempDir("oppi-clear-off-installed-");
    const dataDir = join(root, "data");
    const storage = new Storage(dataDir);
    storage.ensurePaired();
    storage.mutateConfig(() => ({
      experimental: {
        durableExtensions: {
          ownerOff: ["live-browser"],
          disabled: ["browser_live_view"],
          crashDisabled: {
            "live-browser": {
              crashedAt: "2026-12-11T05:45:00.000Z",
              message: "boom",
              path: "/agent/plugins/live-browser/server.ts",
              extension: "browser_live_view",
            },
          },
          pluginExtensions: {
            "live-browser": "browser_live_view",
          },
        },
      },
    }));

    const installedRowId = `extension_${"a".repeat(64)}`;
    let enabled = false;
    const setExtensionEnabled = vi.fn(async (id: string, next: boolean) => {
      expect(id).toBe(installedRowId);
      enabled = next;
      return {
        id: installedRowId,
        name: "live-browser",
        kind: "directory" as const,
        provenance: { kind: "piAgent" as const, label: "~/.pi/agent/plugins" },
        state: next ? ("on" as const) : ("off" as const),
        warnings: [],
        isRemovable: false as const,
        kinds: ["plugin" as const],
        source: "owner" as const,
        plugin: {
          ...(next ? { extension: "browser_live_view" } : { knownExtension: "browser_live_view" }),
          required: false,
          enabled: next,
          runtimes: ["host"],
          tools: next ? ["browser_open"] : [],
          hooks: [],
          sections: [],
          wraps: [],
          tasks: [],
          kept: false,
        },
      };
    });

    const routes = new RouteHandler({
      storage,
      sessions: {
        durableSessionsAvailable: () => true,
        durableOnly: false,
        listPlugins: async () => ({
          plugins: [
            {
              name: "live-browser",
              ...(enabled
                ? { extension: "browser_live_view" }
                : { knownExtension: "browser_live_view" }),
              source: "owner" as const,
              dir: "/agent/plugins/live-browser",
              facet: "/agent/plugins/live-browser/server.ts",
              extensionIds: [],
              required: false,
              enabled,
              runtimes: [],
              tools: [],
              hooks: [],
              sections: [],
              wraps: [],
              tasks: [],
              kept: false,
              definitions: () => ({ tools: [], sections: [] }),
            },
          ],
          linkedBuiltIns: new Map(),
        }),
        reloadDurableExtensions: vi.fn(async () => ({
          loaded: [],
          kept: [],
          removed: [],
          skipped: [],
          errors: [],
        })),
      } as never,
      sessionRuntimes: { getActiveSessionIds: () => new Set<string>() } as never,
      skillRegistry: { list: () => [] } as never,
      serverResources: {
        listExtensions: async () => ({
          extensions: [
            {
              id: installedRowId,
              name: "live-browser",
              kind: "directory",
              provenance: { kind: "piAgent", label: "~/.pi/agent/plugins" },
              state: enabled ? "on" : "off",
              warnings: [],
              isRemovable: false,
              kinds: ["plugin"],
              source: "owner",
              plugin: {
                ...(enabled
                  ? { extension: "browser_live_view" }
                  : { knownExtension: "browser_live_view" }),
                required: false,
                enabled,
                runtimes: [],
                tools: [],
                hooks: [],
                sections: [],
                wraps: [],
                tasks: [],
                kept: false,
              },
            },
          ],
          builtInTools: [],
        }),
        setExtensionEnabled,
        hasPlugin: async () => false,
      } as never,
      providerAuth: {} as never,
      mcp: {} as never,
      ensureSessionContextWindow: (s) => s,
      resolveWorkspaceForSession: () => undefined,
      refreshModelCatalog: async () => undefined,
      getModelCatalog: () => [],
      voiceBackendHealth: { entries: async () => [] } as never,
      serverStartedAt: Date.now(),
      serverVersion: "0.59.0",
      piVersion: "1.0.0",
      pairing: {} as never,
    });

    // (a) Direct clear-off for an installed plugin answers 409 for both plugin and extension names
    // without clearing config.
    for (const candidate of ["live-browser", "browser_live_view"]) {
      const req = makeRequest({ name: candidate });
      req.method = "POST";
      req.headers = { "content-type": "application/json" };
      const res = makeResponse();
      await routes.dispatch(
        "POST",
        "/server/resources/extensions/clear-off",
        new URL("http://localhost/server/resources/extensions/clear-off"),
        req,
        res,
      );
      expect(res.statusCode).toBe(409);
      expect(JSON.parse(res.body)).toEqual({
        error: "live-browser is installed; enable it from its row",
      });
    }
    expect(storage.getConfig().experimental?.durableExtensions?.ownerOff).toEqual(["live-browser"]);
    expect(storage.getConfig().experimental?.durableExtensions?.crashDisabled).toHaveProperty(
      "live-browser",
    );

    // (b) CLI `oppi extensions enable browser_live_view` matches via `knownExtension` and uses the
    // normal enable route instead of clear-off.
    const socketPath = localApiSocketPath(dataDir);
    mkdirSync(dirname(socketPath), { recursive: true });
    const httpServer = createServer((req, res) => {
      const url = new URL(req.url ?? "/", "http://127.0.0.1");
      void routes.dispatch(req.method ?? "GET", url.pathname, url, req, res);
    });
    await new Promise<void>((resolve) => httpServer.listen(socketPath, resolve));
    try {
      const result = await captureCliOutput(
        () => cmdExtensions(storage, "enable", ["browser_live_view"], {}),
        { includeHuman: true },
      );
      expect(result.exitCode).toBe(0);
      expect(setExtensionEnabled).toHaveBeenCalledWith(installedRowId, true);
      expect(result.humanStdout).toContain("live-browser");
      expect(result.humanStdout).not.toContain("not installed");
    } finally {
      await new Promise<void>((resolve) => httpServer.close(() => resolve()));
    }
  });

  it("lets `oppi extensions enable <name>` clear a stale ownerOff/crashDisabled entry whose plugin is gone", async () => {
    const root = makeTempDir("oppi-clear-stale-off-");
    const dataDir = join(root, "data");
    const storage = new Storage(dataDir);
    storage.ensurePaired();
    storage.mutateConfig(() => ({
      experimental: {
        durableExtensions: {
          ownerOff: ["gone-crasher", "gone-manual"],
          disabled: ["gone_ext"],
          crashDisabled: {
            "gone-crasher": {
              crashedAt: "2026-12-11T05:45:00.000Z",
              message: "boom",
              path: "/removed/gone-crasher/server.ts",
              extension: "gone_ext",
            },
          },
          pluginExtensions: {
            "gone-crasher": "gone_ext",
          },
        },
      },
    }));

    const reloadDurableExtensions = vi.fn(async () => ({
      loaded: [],
      kept: [],
      removed: [],
      skipped: [],
      errors: [],
    }));
    const routes = new RouteHandler({
      storage,
      sessions: {
        durableSessionsAvailable: () => true,
        durableOnly: false,
        reloadDurableExtensions,
      } as never,
      sessionRuntimes: { getActiveSessionIds: () => new Set<string>() } as never,
      skillRegistry: { list: () => [] } as never,
      serverResources: {
        listExtensions: async () => ({ extensions: [], builtInTools: [] }),
      } as never,
      providerAuth: {} as never,
      mcp: {} as never,
      ensureSessionContextWindow: (s) => s,
      resolveWorkspaceForSession: () => undefined,
      refreshModelCatalog: async () => undefined,
      getModelCatalog: () => [],
      voiceBackendHealth: { entries: async () => [] } as never,
      serverStartedAt: Date.now(),
      serverVersion: "0.59.0",
      piVersion: "1.0.0",
      pairing: {} as never,
    });

    const socketPath = localApiSocketPath(dataDir);
    mkdirSync(dirname(socketPath), { recursive: true });
    const httpServer = createServer((req, res) => {
      const url = new URL(req.url ?? "/", "http://127.0.0.1");
      void routes.dispatch(req.method ?? "GET", url.pathname, url, req, res);
    });
    await new Promise<void>((resolve) => httpServer.listen(socketPath, resolve));

    try {
      // Enabling by plugin name clears `ownerOff`, `crashDisabled`, `pluginExtensions`, and `disabled`.
      const clearedCrasher = await captureCliOutput(() =>
        cmdExtensions(storage, "enable", ["gone-crasher"], { json: "true" }),
      );
      expect(clearedCrasher.exitCode).toBe(0);
      expect(JSON.parse(clearedCrasher.stdout)).toEqual({
        ok: true,
        data: { cleared: true, name: "gone-crasher" },
      });
      expect(storage.getConfig().experimental?.durableExtensions).toEqual({
        ownerOff: ["gone-manual"],
        disabled: [],
      });
      expect(reloadDurableExtensions).toHaveBeenCalledTimes(1);

      // Enabling a manually disabled gone plugin also clears its `ownerOff` entry.
      const clearedManual = await captureCliOutput(
        () => cmdExtensions(storage, "enable", ["gone-manual"], {}),
        { includeHuman: true },
      );
      expect(clearedManual.exitCode).toBe(0);
      expect(clearedManual.humanStdout).toContain("gone-manual");
      expect(storage.getConfig().experimental?.durableExtensions?.ownerOff).toEqual([]);

      // Enabling a completely unknown name still fails with "No extension named ...".
      const unknown = await captureCliOutput(() =>
        cmdExtensions(storage, "enable", ["never-existed"], { json: "true" }),
      );
      expect(unknown.exitCode).toBe(1);
      expect(JSON.parse(unknown.stdout)).toMatchObject({
        ok: false,
        error: { message: "No extension named never-existed" },
      });

      // Helper also matches unambiguously by recorded extension name.
      storage.mutateConfig(() => ({
        experimental: {
          durableExtensions: {
            ownerOff: ["ext-pkg"],
            pluginExtensions: { "ext-pkg": "ext_alias" },
          },
        },
      }));
      expect(clearStaleOwnerPluginOff(storage, "ext_alias")).toBe("ext-pkg");
      expect(storage.getConfig().experimental?.durableExtensions?.ownerOff).toEqual([]);
      expect(storage.getConfig().experimental?.durableExtensions?.pluginExtensions).toBeUndefined();
    } finally {
      await new Promise<void>((resolve) => httpServer.close(() => resolve()));
    }
  });
});
