import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import { afterEach, describe, expect, it, vi } from "vitest";
import { McpCli, type McpCliProcess } from "../src/mcp-cli.js";
import { makeTempDir } from "./harness/temp-dir.js";

/** The command deadline these cases give the CLI; the timeout cases advance it by hand. */
const COMMAND_TIMEOUT_MS = 5000;
/** McpCli's SIGTERM grace before it escalates to SIGKILL. */
const KILL_GRACE_MS = 1500;

function alive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

/**
 * The helper's pid, as soon as Pi starts it. Startup is the host's to decide: measured here
 * at 0.3 s warm and 1.1 s with sixteen suites spawning at once, and past the 4 s a fixed
 * wait allowed on a gate host that was building the Apple lanes in parallel. So the helper's
 * start ends the wait, not a deadline; a CLI that settles without starting one ends it with
 * the outcome instead.
 */
async function helperPid(pidFile: string, settled: Promise<unknown>): Promise<number> {
  let outcome: unknown;
  let settledFirst = false;
  void settled.then((value) => {
    outcome = value;
    settledFirst = true;
  });
  while (!existsSync(pidFile)) {
    if (settledFirst) {
      throw new Error(
        `Pi MCP CLI settled before starting the server helper: ${JSON.stringify(outcome)}`,
      );
    }
    await sleep(10);
  }
  return Number(readFileSync(pidFile, "utf8"));
}

describe("MCP CLI subprocess supervision", () => {
  afterEach(() => {
    // A timeout case that throws leaves its frozen clock in place; the next one needs it back.
    vi.useRealTimers();
  });

  it.each([
    ["timeout", "default-term", "stdio"],
    ["timeout", "ignore-term", "stdio"],
    ["cancel", "default-term", "stdio"],
    ["cancel", "ignore-term", "stdio"],
    ["timeout", "ignore-term", "synchronous-reference"],
    ["shutdown", "ignore-term", "stdio"],
  ])(
    "%s leaves no server helper alive (%s, %s)",
    async (reason, term, transport) => {
      const agentDir = makeTempDir("oppi-mcp-stdio-");
      const pidFile = join(agentDir, "fixture.pid");
      const args = [resolve("tests/fixtures/mcp-hang.cjs"), pidFile, term];
      writeFileSync(
        join(agentDir, "mcp.json"),
        JSON.stringify({
          mcpServers: {
            hang:
              transport === "stdio"
                ? { command: process.execPath, args }
                : {
                    url: "http://127.0.0.1:1/mcp",
                    // Pi blocks in synchronous !command resolution. This helper shares
                    // the CLI group and must still be killed after the CLI itself closes.
                    headers: {
                      Authorization: `!${[process.execPath, ...args].map((arg) => `'${arg.replaceAll("'", "'\\''")}'`).join(" ")}`,
                    },
                  },
          },
        }),
      );
      const cli = new McpCli(agentDir);
      let command: McpCliProcess | undefined;
      let pid: number | undefined;
      try {
        // A timeout's clock runs only when this test advances it, so the helper exists
        // before the deadline can fire and no host load can time the scenario out.
        if (reason === "timeout") vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
        command = cli.start(["list", "--json"], cli.globalCwd, { timeoutMs: COMMAND_TIMEOUT_MS });
        // Handle rejection immediately while synchronizing with real fixture startup.
        const result = command.done.catch((error: unknown) => error);
        pid = await helperPid(pidFile, result);
        expect(Number.isSafeInteger(pid) && pid > 1).toBe(true);
        expect(alive(pid)).toBe(true);
        if (reason === "timeout") {
          await vi.advanceTimersByTimeAsync(COMMAND_TIMEOUT_MS);
          await vi.advanceTimersByTimeAsync(KILL_GRACE_MS);
        }
        // A shutdown interrupts the SIGTERM grace period. Its timer is faked and never
        // advanced, so a shutdown that waited the grace out would never settle.
        if (reason === "shutdown") vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
        if (reason === "cancel" || reason === "shutdown") {
          command.stop();
          command.stop(); // Repeated cancellation must not abandon the original snapshot.
          if (reason === "shutdown") command.stop(true);
        }
        const settled = await result;
        vi.useRealTimers();
        if (reason === "timeout")
          expect(settled).toMatchObject({ status: 504, message: "Pi MCP command timed out" });
        else expect(settled).toMatchObject({ code: 1 });
        // Child close alone is not proof: Pi launches the server in a detached group.
        const fixturePid = pid;
        await expect.poll(() => alive(fixturePid), { timeout: 3000 }).toBe(false);
      } finally {
        vi.useRealTimers();
        command?.stop();
        // Only this test's PID, even on a red run. Keep its temp config as evidence.
        if (pid && alive(pid)) process.kill(pid, "SIGKILL");
        await command?.done.catch(() => {});
        cli.dispose();
      }
    },
    20_000,
  );
});
