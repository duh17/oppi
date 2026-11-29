import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";

import * as c from "../../ansi.js";
import { redactCredentialValue } from "../../credential-redaction.js";
import {
  checkDocument,
  NO_RENDERER_REASON,
  NOT_ASKED_REASON,
  reportExitCode,
  reportLines,
} from "../../view-check/report.js";
import type { LocalApiConnection } from "../local-api-client.js";
import {
  captureHumanCliOutput,
  setCapturedCliExitCode,
  writeHumanLine,
  writeHumanLineRaw,
  writeJsonEnvelope,
  writeStderrLine,
} from "../output.js";

const USAGE = "Usage: oppi render <file | -> [--root <dir>] [--json] [--no-image]";

/** A flag that takes no value swallows the word after it (`--json note.md`): that word is the file. */
const VALUELESS_FLAGS = ["json", "no-image"] as const;

/**
 * `oppi render <file | ->`: how the app would draw a Markdown document. The checker
 * (`view-check/`) runs here, in the CLI's process, and prints a verdict per chart, table and map;
 * the first line says what became of the picture, which no server can ask an app for yet.
 * `--json` prints the report (`protocol/render-preview.json`, `report`). Exits 1 when a block is
 * a card or invalid or a control has an error, 2 for usage; no picture is never a failure.
 */
export async function cmdRender(
  connection: LocalApiConnection,
  args: string[],
  flags: Record<string, string>,
): Promise<void> {
  const files = [...args];
  for (const name of VALUELESS_FLAGS) {
    const value = flags[name];
    if (value !== undefined && value !== "true") files.unshift(value);
  }
  const json = flags.json !== undefined;
  const root = flags.root;
  const file = files[0];
  if (file === undefined || files.length > 1 || root === "true") return usageError(USAGE, json);

  let text: string;
  try {
    text = readFileSync(file === "-" ? 0 : file, "utf8");
  } catch (error) {
    const reason = error instanceof Error ? error.message : String(error);
    return usageError(`Cannot read ${file === "-" ? "stdin" : file}: ${reason}`, json);
  }
  const report = await checkDocument({
    text,
    file,
    folder: file === "-" ? process.cwd() : dirname(resolve(file)),
    ...(root !== undefined ? { root } : {}),
    connection,
    pictureReason: flags["no-image"] !== undefined ? NOT_ASKED_REASON : NO_RENDERER_REASON,
  });
  // Redacted like every line the CLI prints: a file or a server's answer may quote a credential.
  if (json) writeHumanLineRaw(JSON.stringify(redactCredentialValue(report), null, 2));
  else for (const line of reportLines(report)) writeHumanLine(line);
  setCapturedCliExitCode(reportExitCode(report));
}

function usageError(message: string, json: boolean): void {
  if (json) writeJsonEnvelope({ ok: false, error: { message } });
  writeStderrLine(c.red(`  Error: ${message}`));
  captureHumanCliOutput(() => writeHumanLine(c.red(`  Error: ${message}`)));
  setCapturedCliExitCode(2);
}
