import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  realpathSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { spawnSync } from "node:child_process";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import {
  api,
  applyAppleE2EBootstrapEnv,
  bindE2EAccessTokenFile,
  currentE2EAccessToken,
  dockerStartupCleanupCommand,
  E2EPairingError,
  enrollE2EDevice,
  e2eWorkspaceHostMount,
  isRetryablePairingFailure,
  listWorkspaceSessions,
  nativeE2ETlsPosture,
  nativeStartupStepsForTarget,
  pairDevice,
  refreshE2EAccessToken,
  resetE2EAuthSessions,
} from "../e2e/harness.js";
import { DEFAULT_E2E_MODEL, isEntrypoint, writeE2EModelLane } from "../e2e/model-lane.js";

function requestPath(url: string | URL): string {
  return new URL(String(url), "http://127.0.0.1").pathname;
}

function requestAuth(init?: RequestInit): string | undefined {
  const headers = init?.headers;
  if (!headers || headers instanceof Headers || Array.isArray(headers)) {
    if (headers instanceof Headers) return headers.get("Authorization") ?? undefined;
    if (Array.isArray(headers)) {
      const match = headers.find(([key]) => key.toLowerCase() === "authorization");
      return match?.[1];
    }
    return undefined;
  }
  const record = headers as Record<string, string>;
  return record.Authorization ?? record.authorization;
}

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

describe("E2E harness helpers", () => {
  // startServer() picks the port; these tests mock fetch and never start one.
  beforeEach(() => {
    vi.stubEnv("E2E_PORT", "17760");
  });

  afterEach(() => {
    resetE2EAuthSessions();
    vi.unstubAllGlobals();
    vi.unstubAllEnvs();
  });

  it("gives the isolated E2E agent only the default lane key and scopes it to that model", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-e2e-lane-"));
    try {
      const source = join(root, "source");
      const isolated = join(root, "isolated");
      mkdirSync(source);
      writeFileSync(
        join(source, "auth.json"),
        JSON.stringify({
          "opencode-go": { type: "api_key", key: "oc-go-test-key" },
          xai: { type: "api_key", key: "xai-secret" },
        }),
      );

      await writeE2EModelLane(isolated, source, DEFAULT_E2E_MODEL);

      expect(JSON.parse(readFileSync(join(isolated, "auth.json"), "utf8"))).toEqual({
        "opencode-go": { type: "api_key", key: "oc-go-test-key" },
      });
      expect(statSync(join(isolated, "auth.json")).mode & 0o777).toBe(0o600);
      expect(JSON.parse(readFileSync(join(isolated, "settings.json"), "utf8"))).toEqual({
        enabledModels: [DEFAULT_E2E_MODEL],
      });
      // OpenCode Go is a built-in Pi provider resolved from an API key: the lane
      // links no extension and needs no models.json.
      expect(existsSync(join(isolated, "extensions"))).toBe(false);
      expect(existsSync(join(isolated, "models.json"))).toBe(false);

      writeFileSync(
        join(source, "auth.json"),
        JSON.stringify({ xai: { type: "api_key", key: "x" } }),
      );
      await expect(
        writeE2EModelLane(join(root, "other"), source, DEFAULT_E2E_MODEL),
      ).rejects.toThrow(/No opencode-go API key/);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  it("refuses a provider signed in with OAuth instead of copying its access token", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-e2e-lane-oauth-"));
    try {
      const source = join(root, "source");
      const isolated = join(root, "isolated");
      mkdirSync(source);
      writeFileSync(
        join(source, "auth.json"),
        JSON.stringify({
          anthropic: {
            type: "oauth",
            access: "fake-access-token",
            refresh: "fake-refresh-token",
            expires: Date.now() + 3_600_000,
          },
        }),
      );

      await expect(
        writeE2EModelLane(isolated, source, "anthropic/claude-haiku-4-5"),
      ).rejects.toThrow(
        "[e2e] anthropic is signed in with OAuth; the E2E lane takes only an API key",
      );
      expect(existsSync(isolated)).toBe(false);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  it("copies a models.json provider as written, leaving a command key unrun, and refuses unknown models", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-e2e-lane-models-"));
    try {
      const source = join(root, "source");
      const isolated = join(root, "isolated");
      mkdirSync(source);
      // Running this key command would leave a marker file behind.
      const marker = join(root, "key-command-ran");
      const local = {
        baseUrl: "http://127.0.0.1:9/v1",
        api: "openai-completions",
        apiKey: `!touch ${marker}; echo secret`,
        models: [{ id: "local-model" }, { id: "other-model" }],
      };
      writeFileSync(
        join(source, "models.json"),
        JSON.stringify({ providers: { local, unrelated: { ...local, apiKey: "unrelated-key" } } }),
      );
      writeFileSync(
        join(source, "auth.json"),
        JSON.stringify({ xai: { type: "api_key", key: "xai-secret" } }),
      );

      await writeE2EModelLane(isolated, source, "local/local-model");

      expect(JSON.parse(readFileSync(join(isolated, "models.json"), "utf8"))).toEqual({
        providers: { local },
      });
      expect(statSync(join(isolated, "models.json")).mode & 0o777).toBe(0o600);
      expect(existsSync(join(isolated, "auth.json"))).toBe(false);
      expect(existsSync(marker)).toBe(false);
      expect(JSON.parse(readFileSync(join(isolated, "settings.json"), "utf8"))).toEqual({
        enabledModels: ["local/local-model"],
      });

      await expect(
        writeE2EModelLane(join(root, "missing-model"), source, "local/no-such-model"),
      ).rejects.toThrow(/Model local\/no-such-model not found/);
      await expect(
        writeE2EModelLane(join(root, "missing-provider"), source, "nowhere/local-model"),
      ).rejects.toThrow(/Model nowhere\/local-model not found/);
      expect(existsSync(join(root, "missing-model"))).toBe(false);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  it("recognizes the lane CLI as the entrypoint through a symlinked checkout path", () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-e2e-entry-"));
    try {
      // A checkout under /tmp reaches this file through a symlink, so argv[1] and
      // import.meta.url spell the same file differently.
      const real = join(root, "real");
      const linked = join(root, "linked");
      mkdirSync(real);
      writeFileSync(join(real, "model-lane.ts"), "// placeholder\n");
      symlinkSync(real, linked);

      expect(realpathSync(join(linked, "model-lane.ts"))).toBe(
        realpathSync(join(real, "model-lane.ts")),
      );
      expect(
        isEntrypoint(
          join(linked, "model-lane.ts"),
          pathToFileURL(join(real, "model-lane.ts")).href,
        ),
      ).toBe(true);
      // A lexical compare, the shape of the old bug, would answer false here.
      expect(join(linked, "model-lane.ts")).not.toBe(join(real, "model-lane.ts"));
      expect(isEntrypoint(undefined, pathToFileURL(join(real, "model-lane.ts")).href)).toBe(false);
      expect(
        isEntrypoint(join(real, "harness.ts"), pathToFileURL(join(real, "model-lane.ts")).href),
      ).toBe(false);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  it("writes the lane from a symlinked script path instead of exiting without auth", () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-e2e-lane-cli-"));
    try {
      const source = join(root, "source");
      const isolated = join(root, "isolated");
      mkdirSync(source);
      writeFileSync(
        join(source, "auth.json"),
        JSON.stringify({ "opencode-go": { type: "api_key", key: "oc-go-cli-key" } }),
      );

      const script = join(dirname(fileURLToPath(import.meta.url)), "../e2e/model-lane.ts");
      const linkedDir = join(root, "linked");
      symlinkSync(dirname(script), linkedDir);
      const run = spawnSync(
        process.execPath,
        [join(linkedDir, "model-lane.ts"), "write", isolated],
        {
          encoding: "utf8",
          env: { ...process.env, E2E_SOURCE_PI_AGENT_DIR: source, E2E_MODEL: DEFAULT_E2E_MODEL },
        },
      );

      expect(run.stderr).toBe("");
      expect(run.status).toBe(0);
      expect(run.stdout.trim()).toBe(DEFAULT_E2E_MODEL);
      expect(JSON.parse(readFileSync(join(isolated, "auth.json"), "utf8"))).toEqual({
        "opencode-go": { type: "api_key", key: "oc-go-cli-key" },
      });
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  it("provides a server-visible workspace mount in native and Docker E2E modes", () => {
    vi.stubEnv("E2E_NATIVE", "1");
    vi.stubEnv("E2E_NATIVE_DATA_DIR", "/tmp/isolated-e2e");
    expect(e2eWorkspaceHostMount()).toBe("/tmp/isolated-e2e/workspace");

    vi.stubEnv("E2E_NATIVE", "0");
    expect(e2eWorkspaceHostMount()).toBe("/root/workspace");
  });

  it("builds source targets before checking the native server entrypoint", () => {
    expect(nativeStartupStepsForTarget("/repo/server", "/repo/server")).toEqual([
      "build",
      "assertEntrypoint",
    ]);
    expect(nativeStartupStepsForTarget("/repo/package", "/repo/server")).toEqual([
      "assertEntrypoint",
    ]);
  });

  it("clears the Docker E2E data volume before a fresh startup", () => {
    expect(dockerStartupCleanupCommand("/tmp/docker-compose.e2e.yml")).toBe(
      "docker compose -f /tmp/docker-compose.e2e.yml down -v --timeout 60",
    );
  });

  it("fails fast when the requested session-list status array is missing", async () => {
    vi.stubGlobal(
      "fetch",
      vi.fn(async () => new Response(JSON.stringify({ sessions: [] }), { status: 200 })),
    );

    await expect(listWorkspaceSessions("device-token", "w1", "active")).rejects.toThrow(
      "missing active session list",
    );
  });

  it("returns the requested session-list status rows", async () => {
    vi.stubGlobal(
      "fetch",
      vi.fn(
        async () =>
          new Response(JSON.stringify({ active: [{ id: "s1" }] }), {
            status: 200,
          }),
      ),
    );

    await expect(listWorkspaceSessions("device-token", "w1", "active")).resolves.toEqual([
      { id: "s1" },
    ]);
  });

  it("refreshes an expired enrollment before authenticated HTTP and uses the new bearer", async () => {
    const calls: Array<{ path: string; auth?: string; body?: Record<string, unknown> }> = [];
    vi.stubGlobal(
      "fetch",
      vi.fn(async (url: string | URL, init?: RequestInit) => {
        const path = requestPath(url);
        const auth = requestAuth(init);
        const body =
          typeof init?.body === "string"
            ? (JSON.parse(init.body) as Record<string, unknown>)
            : undefined;
        calls.push({ path, auth, body });
        expect(String(url)).not.toContain("at_");
        expect(String(url)).not.toContain("BEGIN");
        if (path === "/pair") {
          return jsonResponse({
            accessToken: "at_old",
            deviceId: "dev_1",
            expiresAt: Date.now() - 1_000,
          });
        }
        if (path === "/auth/challenge") {
          return jsonResponse({
            nonce: "nonce-1",
            audience: "oppi:refresh:v1",
            expiresAt: Date.now() + 60_000,
          });
        }
        if (path === "/auth/refresh") {
          expect(typeof body?.signature).toBe("string");
          expect(String(body?.signature).length).toBeGreaterThan(0);
          expect(body?.deviceId).toBe("dev_1");
          expect(body?.nonce).toBe("nonce-1");
          return jsonResponse({
            accessToken: "at_new",
            expiresAt: Date.now() + 600_000,
          });
        }
        if (path === "/me") {
          if (auth === "Bearer at_new") return jsonResponse({ user: "owner" });
          return new Response("expired", { status: 401 });
        }
        return new Response("missing stub", { status: 500 });
      }),
    );

    const token = await pairDevice("pt_test", "e2e-refresh");
    expect(token).toBe("at_old");
    const me = await api("GET", "/me", token);
    expect(me.status).toBe(200);
    expect(me.json).toEqual({ user: "owner" });
    expect(calls.some((call) => call.path === "/auth/challenge")).toBe(true);
    expect(calls.some((call) => call.path === "/auth/refresh")).toBe(true);
    const meCalls = calls.filter((call) => call.path === "/me");
    expect(meCalls.at(-1)?.auth).toBe("Bearer at_new");
  });

  it("coalesces concurrent refresh for one enrolled device", async () => {
    let releaseChallenge: (() => void) | undefined;
    let sawChallenge!: () => void;
    const challengeEntered = new Promise<void>((resolve) => {
      sawChallenge = resolve;
    });
    const challengeHold = new Promise<void>((resolve) => {
      releaseChallenge = resolve;
    });
    let challengeCalls = 0;
    vi.stubGlobal(
      "fetch",
      vi.fn(async (url: string | URL, init?: RequestInit) => {
        const path = requestPath(url);
        const auth = requestAuth(init);
        if (path === "/pair") {
          return jsonResponse({
            accessToken: "at_old",
            deviceId: "dev_1",
            expiresAt: Date.now() - 1_000,
          });
        }
        if (path === "/auth/challenge") {
          challengeCalls += 1;
          sawChallenge();
          await challengeHold;
          return jsonResponse({
            nonce: "nonce-1",
            audience: "oppi:refresh:v1",
            expiresAt: Date.now() + 60_000,
          });
        }
        if (path === "/auth/refresh") {
          return jsonResponse({
            accessToken: "at_new",
            expiresAt: Date.now() + 600_000,
          });
        }
        if (path === "/me" && auth === "Bearer at_new") {
          return jsonResponse({ user: "owner" });
        }
        if (path === "/workspaces" && auth === "Bearer at_new") {
          return jsonResponse({ workspaces: [] });
        }
        return new Response("expired", { status: 401 });
      }),
    );

    const token = await pairDevice("pt_test", "e2e-refresh-coalesce");
    const first = api("GET", "/me", token);
    const second = api("GET", "/workspaces", token);
    await challengeEntered;
    await Promise.resolve();
    await Promise.resolve();
    expect(challengeCalls).toBe(1);
    releaseChallenge?.();
    const [me, workspaces] = await Promise.all([first, second]);
    expect(me.status).toBe(200);
    expect(workspaces.status).toBe(200);
    expect(challengeCalls).toBe(1);
  });

  it("retries one authenticated HTTP 401 after a forced refresh", async () => {
    let meCalls = 0;
    vi.stubGlobal(
      "fetch",
      vi.fn(async (url: string | URL, init?: RequestInit) => {
        const path = requestPath(url);
        const auth = requestAuth(init);
        if (path === "/pair") {
          return jsonResponse({
            accessToken: "at_live",
            deviceId: "dev_1",
            expiresAt: Date.now() + 600_000,
          });
        }
        if (path === "/auth/challenge") {
          return jsonResponse({
            nonce: "nonce-2",
            audience: "oppi:refresh:v1",
            expiresAt: Date.now() + 60_000,
          });
        }
        if (path === "/auth/refresh") {
          return jsonResponse({
            accessToken: "at_rotated",
            expiresAt: Date.now() + 600_000,
          });
        }
        if (path === "/me") {
          meCalls += 1;
          if (auth === "Bearer at_rotated") return jsonResponse({ user: "owner" });
          return new Response("unknown_token", { status: 401 });
        }
        return new Response("missing stub", { status: 500 });
      }),
    );

    const token = await pairDevice("pt_test", "e2e-refresh-401");
    const me = await api("GET", "/me", token);
    expect(me.status).toBe(200);
    expect(meCalls).toBe(2);
    expect(await refreshE2EAccessToken(token)).toBe("at_rotated");
  });

  it("does not treat a successful /pair mutation as retryable", async () => {
    vi.stubGlobal(
      "fetch",
      vi.fn(async (url: string | URL) => {
        if (requestPath(url) === "/pair") {
          return jsonResponse({ ok: true });
        }
        return new Response("missing stub", { status: 500 });
      }),
    );

    const error = await enrollE2EDevice("pt_test", "e2e-pair-malformed").catch(
      (caught: unknown) => caught,
    );
    expect(error).toBeInstanceOf(E2EPairingError);
    expect((error as E2EPairingError).retryable).toBe(false);
  });

  it("pairing invite retry does not call pairDevice again after a non-retryable enrollment", async () => {
    let pairCalls = 0;
    vi.stubGlobal(
      "fetch",
      vi.fn(async (url: string | URL) => {
        if (requestPath(url) === "/pair") {
          pairCalls += 1;
          return jsonResponse({ ok: true });
        }
        return new Response("missing stub", { status: 500 });
      }),
    );

    // Mirrors server/e2e/pairing-flow.e2e.test.ts: retry only retryable pairing failures.
    const pairWithInviteRetry = async (): Promise<string> => {
      try {
        return await pairDevice("pt_first", "e2e-pairing-test");
      } catch (error) {
        if (!isRetryablePairingFailure(error)) throw error;
        return await pairDevice("pt_second", "e2e-pairing-test");
      }
    };

    await expect(pairWithInviteRetry()).rejects.toBeInstanceOf(E2EPairingError);
    expect(pairCalls).toBe(1);
  });

  it("treats a failed /pair status as retryable", async () => {
    vi.stubGlobal(
      "fetch",
      vi.fn(async (url: string | URL) => {
        if (requestPath(url) === "/pair") {
          return new Response(JSON.stringify({ error: "Invalid or expired pairing token" }), {
            status: 401,
          });
        }
        return new Response("missing stub", { status: 500 });
      }),
    );

    const error = await enrollE2EDevice("pt_test", "e2e-pair-401").catch(
      (caught: unknown) => caught,
    );
    expect(error).toBeInstanceOf(E2EPairingError);
    expect((error as E2EPairingError).retryable).toBe(true);
  });

  it("does not retry /pair after a transport failure", async () => {
    vi.stubGlobal(
      "fetch",
      vi.fn(async () => {
        throw new TypeError("fetch failed");
      }),
    );

    const error = await enrollE2EDevice("pt_test", "e2e-pair-transport").catch(
      (caught: unknown) => caught,
    );
    expect(error).toBeInstanceOf(E2EPairingError);
    expect((error as E2EPairingError).retryable).toBe(false);
    expect(isRetryablePairingFailure(error)).toBe(false);
  });

  it("resolves the current harness bearer before a WebSocket handshake caller uses it", async () => {
    vi.stubGlobal(
      "fetch",
      vi.fn(async (url: string | URL) => {
        const path = requestPath(url);
        if (path === "/pair") {
          return jsonResponse({
            accessToken: "at_old",
            deviceId: "dev_1",
            expiresAt: Date.now() - 1_000,
          });
        }
        if (path === "/auth/challenge") {
          return jsonResponse({
            nonce: "nonce-ws",
            audience: "oppi:refresh:v1",
            expiresAt: Date.now() + 60_000,
          });
        }
        if (path === "/auth/refresh") {
          return jsonResponse({
            accessToken: "at_handshake",
            expiresAt: Date.now() + 600_000,
          });
        }
        return new Response("missing stub", { status: 500 });
      }),
    );

    const token = await pairDevice("pt_test", "e2e-ws-bearer");
    expect(token).toBe("at_old");
    await expect(currentE2EAccessToken(token)).resolves.toBe("at_handshake");
  });

  it("rewrites the Apple script-bearer file when the harness rotates at_", async () => {
    const dir = mkdtempSync(join(tmpdir(), "e2e-at-"));
    const file = join(dir, "device-token.txt");
    try {
      vi.stubGlobal(
        "fetch",
        vi.fn(async (url: string | URL) => {
          const path = requestPath(url);
          if (path === "/pair") {
            return jsonResponse({
              accessToken: "at_old",
              deviceId: "dev_1",
              expiresAt: Date.now() - 1_000,
            });
          }
          if (path === "/auth/challenge") {
            return jsonResponse({
              nonce: "nonce-file",
              audience: "oppi:refresh:v1",
              expiresAt: Date.now() + 60_000,
            });
          }
          if (path === "/auth/refresh") {
            return jsonResponse({
              accessToken: "at_file",
              expiresAt: Date.now() + 600_000,
            });
          }
          return new Response("missing stub", { status: 500 });
        }),
      );

      const token = await pairDevice("pt_test", "e2e-file-bearer");
      bindE2EAccessTokenFile(token, file);
      expect(readFileSync(file, "utf8")).toBe("at_old");
      await expect(currentE2EAccessToken(token)).resolves.toBe("at_file");
      expect(readFileSync(file, "utf8")).toBe("at_file");
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("replaces the Apple script-bearer file atomically in the same directory", async () => {
    const dir = mkdtempSync(join(tmpdir(), "e2e-at-atomic-"));
    const file = join(dir, "device-token.txt");
    try {
      vi.stubGlobal(
        "fetch",
        vi.fn(async (url: string | URL) => {
          const path = requestPath(url);
          if (path === "/pair") {
            return jsonResponse({
              accessToken: "at_old",
              deviceId: "dev_1",
              expiresAt: Date.now() - 1_000,
            });
          }
          if (path === "/auth/challenge") {
            return jsonResponse({
              nonce: "nonce-atomic",
              audience: "oppi:refresh:v1",
              expiresAt: Date.now() + 60_000,
            });
          }
          if (path === "/auth/refresh") {
            return jsonResponse({
              accessToken: "at_atomic",
              expiresAt: Date.now() + 600_000,
            });
          }
          return new Response("missing stub", { status: 500 });
        }),
      );

      const token = await pairDevice("pt_test", "e2e-file-atomic");
      bindE2EAccessTokenFile(token, file);
      const before = statSync(file);
      expect(readFileSync(file, "utf8")).toBe("at_old");

      await expect(currentE2EAccessToken(token)).resolves.toBe("at_atomic");
      const after = statSync(file);
      expect(readFileSync(file, "utf8")).toBe("at_atomic");
      expect(after.ino).not.toBe(before.ino);
      expect(readdirSync(dir).filter((name) => name.endsWith(".tmp"))).toEqual([]);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("writes every Apple script-bearer generation as 0600", async () => {
    const dir = mkdtempSync(join(tmpdir(), "e2e-at-mode-"));
    const file = join(dir, "device-token.txt");
    try {
      vi.stubGlobal(
        "fetch",
        vi.fn(async (url: string | URL) => {
          const path = requestPath(url);
          if (path === "/pair") {
            return jsonResponse({
              accessToken: "at_old",
              deviceId: "dev_1",
              expiresAt: Date.now() - 1_000,
            });
          }
          if (path === "/auth/challenge") {
            return jsonResponse({
              nonce: "nonce-mode",
              audience: "oppi:refresh:v1",
              expiresAt: Date.now() + 60_000,
            });
          }
          if (path === "/auth/refresh") {
            return jsonResponse({
              accessToken: "at_mode",
              expiresAt: Date.now() + 600_000,
            });
          }
          return new Response("missing stub", { status: 500 });
        }),
      );

      const token = await pairDevice("pt_test", "e2e-file-mode");
      bindE2EAccessTokenFile(token, file);
      expect(statSync(file).mode & 0o777).toBe(0o600);
      expect(readFileSync(file, "utf8")).toBe("at_old");

      await expect(currentE2EAccessToken(token)).resolves.toBe("at_mode");
      expect(statSync(file).mode & 0o777).toBe(0o600);
      expect(readFileSync(file, "utf8")).toBe("at_mode");
      expect(readdirSync(dir).filter((name) => name.endsWith(".tmp"))).toEqual([]);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("canonical Apple bootstrap defaults native TLS to self-signed HTTPS", () => {
    const e2eDir = join(dirname(fileURLToPath(import.meta.url)), "../e2e");
    const cli = readFileSync(join(e2eDir, "harness-cli.ts"), "utf8");
    const readme = readFileSync(join(e2eDir, "README.md"), "utf8");
    expect(cli).not.toMatch(/E2E_TLS_MODE\s*\?\?=\s*["']disabled["']/);
    expect(readme).not.toMatch(/use `disabled` for iOS harnesses that need HTTP/);
    expect(readme).toMatch(/Apple `\/pair` and `\/auth\/\*` require HTTPS/);
    const env: NodeJS.ProcessEnv = {};
    applyAppleE2EBootstrapEnv(env);
    expect(nativeE2ETlsPosture(env)).toEqual({
      tlsMode: "self-signed",
      transportScheme: "https",
    });
  });
});
