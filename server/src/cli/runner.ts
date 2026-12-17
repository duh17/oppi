import * as c from "../ansi.js";
import { safeErrorMessage } from "../log-utils.js";
import { CliUsageError, parseCliArgs, RUNNER_COMMANDS } from "./args.js";
import { cmdAgent } from "./commands/agent.js";
import { cmdConfig } from "./commands/config.js";
import { cmdDataSource } from "./commands/datasource.js";
import { cmdDictionary } from "./commands/dictionary.js";
import { cmdExtensions } from "./commands/extensions.js";
import { cmdMcp } from "./commands/mcp.js";
import { cmdPin } from "./commands/pin.js";
import { cmdSchedule } from "./commands/schedule.js";
import { cmdSession } from "./commands/session.js";
import { cmdStream } from "./commands/stream.js";
import { cmdView } from "./commands/view.js";
import { cmdVault } from "./commands/vault.js";
import { cmdWait } from "./commands/wait.js";
import { createAbortError, throwIfAborted } from "./local-api-client.js";
import { cmdWorkspace } from "./commands/workspace.js";
import { cmdWorktree } from "./commands/worktree.js";
import { createCliConfigStorage, createCliConnectionConfig } from "./connection-config.js";
import {
  helpPathFor,
  isNestedHelpRequest,
  rejectUnsupportedFlags,
  resolveHelpTopic,
  usageExitCodeForArgs,
  writeCliHelpOutput,
} from "./help.js";
import { cmdModels } from "./commands/models.js";
import { cmdQuota } from "./quota.js";
import {
  captureCliOutput,
  captureHumanCliOutput,
  CliExitSignal,
  setCapturedCliExitCode,
  type CliJsonEnvelope,
  writeHumanLine,
  writeJsonEnvelope,
} from "./output.js";
import { cmdStatus } from "./status.js";
import { isRecord } from "../json-shape.js";

export type CliRunOptions = Readonly<{
  dataDir?: string;
  cwd?: string;
  callerSessionId?: string;
  captureHuman?: boolean;
  forceJson?: boolean;
  signal?: AbortSignal;
  onLiveSnapshot?: (text: string) => void;
}>;

export type CliRunResult = Readonly<{
  ok: boolean;
  exitCode: number;
  stdout: string;
  humanOutput: string;
  json?: CliJsonEnvelope;
  error?: { message: string; status?: number };
}>;

export async function runCli(
  args: readonly string[],
  options: CliRunOptions = {},
): Promise<CliRunResult> {
  throwIfAborted(options.signal);
  const invocationArgs = options.forceJson ? ensureJsonFlag(args) : [...args];
  if (!options.captureHuman) {
    await executeCliCommand(invocationArgs, options);
    throwIfAborted(options.signal);
    return { ok: true, exitCode: 0, stdout: "", humanOutput: "" };
  }

  const captured = await captureCliOutput(
    async () => {
      try {
        await executeCliCommand(invocationArgs, options);
        throwIfAborted(options.signal);
      } catch (error: unknown) {
        if (options.signal?.aborted) throw createAbortError(options.signal);
        // A command asked to exit; the host process stays up. Its own output stands, and a
        // missing envelope becomes the standard error below.
        if (error instanceof CliExitSignal) {
          setCapturedCliExitCode(error.exitCode);
          return;
        }
        const message = safeErrorMessage(error);
        writeJsonEnvelope({ ok: false, error: { message } });
        setCapturedCliExitCode(
          error instanceof CliUsageError ? usageExitCodeForArgs(invocationArgs) : 1,
        );
        captureHumanCliOutput(() => writeHumanLine(c.red(`  Error: ${message}`)));
      }
    },
    { includeHuman: true },
  );
  const json = parseCliJsonEnvelope(captured.stdout);
  if (!json) {
    const error = { message: "CLI command did not produce a valid JSON envelope" };
    return {
      ok: false,
      exitCode: captured.exitCode || 1,
      stdout: `${JSON.stringify({ ok: false, error }, null, 2)}\n`,
      humanOutput: captured.humanStdout || renderCapturedError(error.message),
      error,
    };
  }

  const error = json.ok ? undefined : json.error;
  return {
    ok: captured.exitCode === 0 && json.ok,
    exitCode: error ? captured.exitCode || 1 : captured.exitCode,
    stdout: captured.stdout,
    humanOutput:
      captured.humanStdout || (error ? renderCapturedError(error.message) : captured.humanStdout),
    json,
    ...(error ? { error } : {}),
  };
}

async function executeCliCommand(args: readonly string[], options: CliRunOptions): Promise<void> {
  const parsed = parseCliArgs([...args]);
  const { command, flags, positional } = parsed;
  if (isNestedHelpRequest(command, positional, flags)) {
    const topic = resolveHelpTopic(helpPathFor(command, positional));
    if (!topic) {
      writeJsonEnvelope({
        ok: false,
        error: { message: "No help topic for the requested command" },
      });
      setCapturedCliExitCode(1);
      captureHumanCliOutput(() => writeHumanLine(c.red("No help topic for the requested command")));
      return;
    }
    writeCliHelpOutput(topic, flags.json === "true");
    return;
  }
  // Other commands fall through to "Unknown command" below.
  if (RUNNER_COMMANDS.has(command) && rejectUnsupportedFlags(parsed)) return;

  const dataDir = options.dataDir ?? process.env.OPPI_DATA_DIR ?? undefined;
  const connection = createCliConnectionConfig(dataDir);
  switch (command) {
    case "status":
      cmdStatus(connection, flags.json === "true");
      return;
    case "quota":
      await cmdQuota(connection, flags.json === "true", options.signal);
      return;
    case "models":
      await cmdModels(connection, positional, flags, options.signal);
      return;
    case "agent":
      await cmdAgent(connection, positional[0], positional.slice(1), flags);
      return;
    case "dictionary":
      await cmdDictionary(connection, positional[0], flags);
      return;
    case "workspace":
      await cmdWorkspace(connection, positional[0], positional.slice(1), flags);
      return;
    case "worktree":
      await cmdWorktree(connection, positional[0], positional.slice(1), flags);
      return;
    case "session":
      await cmdSession(
        connection,
        positional[0],
        positional.slice(1),
        flags,
        options.cwd ?? process.cwd(),
        options.callerSessionId || options.signal || options.onLiveSnapshot
          ? {
              ...(options.callerSessionId ? { callerSessionId: options.callerSessionId } : {}),
              ...(options.signal ? { signal: options.signal } : {}),
              ...(options.onLiveSnapshot ? { onLiveSnapshot: options.onLiveSnapshot } : {}),
            }
          : undefined,
      );
      return;
    case "schedule":
      await cmdSchedule(connection, positional[0], positional.slice(1), flags);
      return;
    case "pin":
      await cmdPin(
        connection,
        positional[0],
        positional.slice(1),
        flags,
        options.cwd ?? process.cwd(),
      );
      return;
    case "stream":
      await cmdStream(connection, positional[0], positional.slice(1), flags);
      return;
    case "datasource":
      await cmdDataSource(connection, positional[0], positional.slice(1), flags);
      return;
    case "view":
      await cmdView(connection, positional[0], positional.slice(1), flags, options.signal);
      return;
    case "render": {
      // Loaded only here: the checker reads its tables and the Vega engine when it loads.
      const { cmdRender } = await import("./commands/render.js");
      await cmdRender(connection, positional, flags, options.callerSessionId);
      return;
    }
    case "extensions":
      await cmdExtensions(connection, positional[0], positional.slice(1), flags, options.signal);
      return;
    case "mcp":
      await cmdMcp(connection, positional[0], positional.slice(1), flags, options.signal);
      return;
    case "wait":
      await cmdWait(
        connection,
        positional[0],
        positional.slice(1),
        flags,
        options.signal,
        options.callerSessionId,
      );
      return;
    case "config":
      cmdConfig(createCliConfigStorage(dataDir), positional[0], positional.slice(1), flags);
      return;
    case "vault":
      await cmdVault(connection, positional[0], positional.slice(1), flags, options.signal);
      return;
    default:
      writeJsonEnvelope({ ok: false, error: { message: `Unknown command: ${command}` } });
      setCapturedCliExitCode(1);
      captureHumanCliOutput(() => writeHumanLine(c.red(`Unknown command: ${command}`)));
  }
}

function ensureJsonFlag(args: readonly string[]): string[] {
  const separator = args.indexOf("--");
  const flagArgs = separator === -1 ? args : args.slice(0, separator);
  const positionalArgs = separator === -1 ? [] : args.slice(separator);
  const normalized: string[] = [];

  for (let index = 0; index < flagArgs.length; index += 1) {
    const arg = flagArgs[index];
    if (arg !== "--json") {
      if (arg !== undefined) normalized.push(arg);
      continue;
    }

    const value = flagArgs[index + 1];
    if (value && !value.startsWith("--")) index += 1;
  }

  return [...normalized, "--json", ...positionalArgs];
}

function renderCapturedError(message: string): string {
  return c.withAnsiCapture(() => `${c.red(`  Error: ${message}`)}\n`);
}

function parseCliJsonEnvelope(stdout: string): CliJsonEnvelope | undefined {
  if (!stdout.trim()) return undefined;
  try {
    const value: unknown = JSON.parse(stdout);
    if (!isRecord(value)) return undefined;
    if (value.ok === true && isRecord(value.data)) {
      return value as CliJsonEnvelope;
    }
    if (
      value.ok === false &&
      isRecord(value.error) &&
      typeof value.error.message === "string" &&
      (value.error.status === undefined || typeof value.error.status === "number")
    ) {
      return value as CliJsonEnvelope;
    }
  } catch {}
  return undefined;
}
