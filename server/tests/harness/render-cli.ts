import { vi } from "vitest";

import { parseCliArgs } from "../../src/cli/args.js";
import { cmdRender } from "../../src/cli/commands/render.js";
import type { LocalApiConnection } from "../../src/cli/local-api-client.js";
import { OPPI_CALLER_SESSION_ID_ENV } from "../../src/session-caller-identity.js";

/**
 * Runs `oppi render <argv>` in this process as the CLI runs it: stdout lines, the stderr it
 * writes (the server's own log lines left out), and its exit code. `callerSessionId` is set as
 * a session's tool call sets it, in `OPPI_CALLER_SESSION_ID`; without it the variable is empty.
 */
export async function runRender(
  connection: LocalApiConnection,
  argv: string[],
  callerSessionId?: string,
): Promise<{ lines: string[]; stderr: string; exitCode: number }> {
  const { positional, flags } = parseCliArgs(["render", ...argv]);
  const out: string[] = [];
  const err: string[] = [];
  const log = vi.spyOn(console, "log").mockImplementation((line: unknown) => {
    out.push(String(line));
  });
  const write = vi.spyOn(process.stderr, "write").mockImplementation((chunk: unknown) => {
    err.push(String(chunk));
    return true;
  });
  const exitCode = process.exitCode;
  vi.stubEnv(OPPI_CALLER_SESSION_ID_ENV, callerSessionId ?? "");
  try {
    await cmdRender(connection, positional, flags);
    return {
      lines: out.join("\n").split("\n"),
      stderr: err.filter((chunk) => !chunk.startsWith("{")).join(""),
      exitCode: Number(process.exitCode ?? 0),
    };
  } finally {
    log.mockRestore();
    write.mockRestore();
    vi.unstubAllEnvs();
    process.exitCode = exitCode;
  }
}
