import { applyImmutable, type Op } from "@earendil-works/chord/delta";
import { WebSocket } from "ws";
import * as c from "../../ansi.js";
import { isRecord } from "../../json-shape.js";
import { localApiSocketPath } from "../../local-api-socket.js";
import { SCREENS_VERSION, screenPageText } from "../../plugin-screens.js";
import type { ScreenPage, ScreensServerMessage } from "../../types.js";
import { createLocalApiCommandContext } from "../command-support.js";
import type { LocalApiConnection } from "../local-api-client.js";
import {
  captureHumanCliOutput,
  setCapturedCliExitCode,
  writeHumanLine,
  writeJsonEnvelope,
  writeStderrLine,
} from "../output.js";
import { apiStatus } from "../resources.js";
import { resolveSessionIdTargets } from "../session-id-target.js";

const USAGE =
  "Usage: oppi view show <id> [--scope server|workspace:<id>|session:<id>] [--page <path>] [--json]";

/** How long a page may stay loading before the command gives up. */
const PAGE_DEADLINE_MS = 15_000;

/**
 * `oppi view show <id>`: one plugin page as text, the same text an app that does not know a row
 * kind falls back to. It watches the page over `WS /screens/stream` as the app does, takes the
 * first value that is not loading, and prints the page's text floor (`screenPageText`): the
 * author's page `fallback`, or the title, headers, footers and each row's `fallback` or computed
 * floor. The ids are
 * `capabilities.screens.entries` from `/server/info`, the server menu's pages included. A chat
 * view and the chat's index (`oppi.chat`) take `--scope session:<id>`, a unique prefix of the
 * session id too.
 */
export async function cmdView(
  connection: LocalApiConnection,
  action: string | undefined,
  args: string[],
  flags: Record<string, string>,
  signal?: AbortSignal,
): Promise<void> {
  const json = flags.json === "true";
  const { call, output } = createLocalApiCommandContext(connection, json, signal);
  try {
    const [id, ...rest] = args;
    if (action !== "show" || !id || rest.length > 0) throw new Error(USAGE);
    const scope = await fullScope(flags.scope ?? "server", call);
    const page = flags.page ?? "list";
    const info = await call<{ capabilities?: { screens?: { entries?: unknown } } }>("/server/info");
    const entries = info.capabilities?.screens?.entries;
    const known = Array.isArray(entries) ? entries.filter((e) => typeof e === "string") : [];
    if (!known.includes(id))
      throw new Error(
        known.length > 0
          ? `No view "${id}" on this server. Its views: ${known.join(", ")}`
          : `No view "${id}": this server has no views.`,
      );
    const value = await firstPage(connection, { entry: id, scope, page }, signal);
    const text = screenPageText(value);
    output({ id, scope, page, text }, () => writeHumanLine(text));
  } catch (error) {
    const message = error instanceof Error ? error.message : "View request failed";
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

/** Watches `target` on the local socket and answers its first page that is not loading. */
function firstPage(
  connection: LocalApiConnection,
  target: { entry: string; scope: string; page: string },
  signal: AbortSignal | undefined,
): Promise<ScreenPage> {
  const token = connection.getToken();
  if (!token)
    return Promise.reject(
      new Error("No owner bearer token configured. Run 'oppi init' or 'oppi pair' first."),
    );
  const socketPath = localApiSocketPath(connection.getDataDir());
  const ws = new WebSocket(`ws+unix:${socketPath}:/screens/stream`, {
    headers: { Authorization: `Bearer ${token}` },
  });
  return new Promise<ScreenPage>((resolve, reject) => {
    let current: unknown;
    const finish = (error: Error | undefined, page?: ScreenPage): void => {
      clearTimeout(timer);
      signal?.removeEventListener("abort", aborted);
      ws.removeAllListeners();
      ws.on("error", () => undefined);
      ws.close();
      if (error) reject(error);
      else resolve(page as ScreenPage);
    };
    const timer = setTimeout(
      () => finish(new Error(`The page was still loading after ${PAGE_DEADLINE_MS / 1000}s.`)),
      PAGE_DEADLINE_MS,
    );
    const aborted = (): void => finish(new Error("Operation aborted"));
    signal?.addEventListener("abort", aborted, { once: true });
    ws.once("unexpected-response", (_request, response) =>
      finish(new Error(`The screens stream answered HTTP ${response.statusCode}.`)),
    );
    ws.once("error", (error) => finish(error));
    ws.once("close", () => finish(new Error("The server closed the screens stream.")));
    ws.once("open", () =>
      ws.send(JSON.stringify({ type: "watch", watch: "cli", ...target, v: SCREENS_VERSION })),
    );
    ws.on("message", (data) => {
      let message: ScreensServerMessage;
      try {
        message = JSON.parse(String(data)) as ScreensServerMessage;
      } catch {
        return;
      }
      if (!("watch" in message) || message.watch !== "cli") return;
      switch (message.type) {
        case "value":
          current = message.value;
          break;
        case "ops":
          current = applyImmutable(current, message.ops as Op[]);
          break;
        case "failed":
          return finish(new Error(message.message));
        case "ended":
          return finish(new Error(message.message ?? endedWords(message.reason, target)));
      }
      if (isRecord(current) && !(isRecord(current.state) && current.state.kind === "loading"))
        finish(undefined, current as unknown as ScreenPage);
    });
  });
}

/** `session:<prefix>` with the full session id the stream needs; any other scope as given. */
async function fullScope(
  scope: string,
  call: Parameters<typeof resolveSessionIdTargets>[1],
): Promise<string> {
  if (!scope.startsWith("session:")) return scope;
  const [sessionId] = await resolveSessionIdTargets([scope.slice("session:".length)], call);
  return `session:${sessionId}`;
}

function endedWords(
  reason: string,
  target: { entry: string; scope: string; page: string },
): string {
  switch (reason) {
    case "off":
      return `${target.entry} is turned off on this server (Server Settings › Features).`;
    case "gone":
      return `${target.entry} has no page "${target.page}" in scope ${target.scope}.`;
    default:
      return `${target.entry} does not serve scope ${target.scope} or page "${target.page}" to this version.`;
  }
}
