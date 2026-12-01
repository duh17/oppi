import * as c from "../../ansi.js";
import type { SourceListResponse } from "../../types.js";
import { createLocalApiCommandContext } from "../command-support.js";
import { dataSourceLines } from "../data-source-lines.js";
import type { LocalApiConnection } from "../local-api-client.js";
import {
  captureHumanCliOutput,
  setCapturedCliExitCode,
  writeHumanLine,
  writeJsonEnvelope,
  writeStderrLine,
} from "../output.js";
import { apiStatus } from "../resources.js";

const USAGE = "Usage: oppi datasource list [--json]";

/** How an agent puts one in a reply or a note, once under the list. */
const USE_IN_A_DOCUMENT = [
  "In a reply or note: ![](datasource:<path>) embeds a table, or a map for .geojson.",
  'A vega-lite chart reads one as data: {"data": {"url": "datasource:<path>?<param>=<value>"}}; its columns are the fields.',
  "Check how the app draws the page with oppi render <file> before you send it.",
  "Docs: docs/extensions/data-sources.md#in-a-document",
];

/**
 * `oppi datasource list`: the enabled data sources a document can read, from `GET /data-sources`
 * (the list the app's server answers), each as the path to write, its parameters and columns.
 * `--json` is that answer as it came.
 */
export async function cmdDataSource(
  connection: LocalApiConnection,
  action: string | undefined,
  args: string[],
  flags: Record<string, string>,
): Promise<void> {
  const json = flags.json === "true";
  const { call, output } = createLocalApiCommandContext(connection, json);
  try {
    if ((action ?? "list") !== "list" || args.length > 0) throw new Error(USAGE);
    const result = await call<SourceListResponse>("/data-sources");
    output({ ...result }, () => {
      if (result.dataSources.length === 0) {
        writeHumanLine(
          "  No data sources. An extension that adds them may be off: oppi extensions list",
        );
        return;
      }
      for (const source of result.dataSources) {
        const [path, ...rest] = dataSourceLines(source);
        writeHumanLine(`  ${c.bold(path ?? "")}`);
        for (const line of rest) writeHumanLine(`  ${line}`);
      }
      writeHumanLine("");
      for (const line of USE_IN_A_DOCUMENT) writeHumanLine(c.dim(`  ${line}`));
    });
  } catch (error) {
    const message = error instanceof Error ? error.message : "Data source request failed";
    if (json) {
      writeJsonEnvelope({
        ok: false,
        error: { message, ...(apiStatus(error) ? { status: apiStatus(error) } : {}) },
      });
    }
    writeStderrLine(c.red(`  Error: ${message}`));
    captureHumanCliOutput(() => writeHumanLine(c.red(`  Error: ${message}`)));
    setCapturedCliExitCode(1);
  }
}
