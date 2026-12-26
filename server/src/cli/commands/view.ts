import { applyImmutable, type Op } from "@earendil-works/chord/delta";
import { WebSocket } from "ws";
import * as c from "../../ansi.js";
import { isRecord } from "../../shared/json-shape.js";
import { localApiSocketPath } from "../../local-api-socket.js";
import { SCREENS_VERSION, screenPageText } from "../../shared/plugin-screens.js";
import type {
  ScreenNav,
  ScreenOrder,
  ScreenPage,
  ScreensClientMessage,
  ScreensServerMessage,
  ScreenValue,
} from "../../types.js";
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

const SHOW_USAGE =
  "oppi view show <id> [--scope server|workspace:<id>|session:<id>] [--page <path>] [--json]";
const RUN_USAGE =
  "oppi view run <id> <action> [<field>=<value> | <field>:=true|false ...] [--row <id> | --section <id>] [--order <json>] [--scope …] [--page <path>] [--json]";
const USAGE = `Usage: ${SHOW_USAGE}\n       ${RUN_USAGE}`;

/** How long a page may stay loading, or an action run, before the command gives up. */
const PAGE_DEADLINE_MS = 15_000;

/**
 * `oppi view show <id>`: one plugin page as text, the same text an app that does not know a row
 * kind falls back to. It watches the page over `WS /screens/stream` as the app does, takes the
 * first value that is not loading, and prints the page's text floor (`screenPageText`): the
 * author's page `fallback`, or the title, headers, footers and each row's `fallback` or computed
 * floor. `--json` adds the page itself, ids included, for `oppi view run`.
 *
 * `oppi view run <id> <action>`: runs one of the view's actions as the app's tap does, on the page
 * it watches, then prints the page as the action left it. `<field>=<value>` pairs are its input,
 * as a form sends its draft (`:=` for true or false). An action a row or a section's header menu
 * offers takes `--row` or `--section`, and its input only chooses among that row's or section's
 * entries (the server reads their values from its page, never from the command); `--order` is
 * Edit's new order for the page's edit action, as JSON (`[{"section":"a","items":["x","y"]}]`).
 *
 * The ids are `capabilities.screens.entries` from `/server/info`, the server menu's pages
 * included. A chat view and the chat's index (`oppi.chat`) take `--scope session:<id>`, a unique
 * prefix of the session id too.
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
    const [id, name, ...input] = args;
    const runs = action === "run";
    if ((action !== "show" && !runs) || !id || (runs ? !name : name !== undefined))
      throw new Error(USAGE);
    const act = runs ? actOf(name as string, input, flags) : undefined;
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
    const watched = await watchPage(connection, { entry: id, scope, page }, signal);
    try {
      if (!act) {
        const value = watched.page();
        const text = screenPageText(value);
        output({ id, scope, page, text, value }, () => writeHumanLine(text));
        return;
      }
      const result = await watched.act(act);
      if (!result.ok) throw new Error(result.message ?? `${act.action} did not run.`);
      // A result that closes the page leaves nothing to print but where it went.
      const value = result.nav?.kind === "pop" ? undefined : await watched.reread();
      const text = value ? screenPageText(value) : undefined;
      output(
        {
          id,
          scope,
          page,
          action: act.action,
          ...(result.nav ? { nav: result.nav } : {}),
          ...(text !== undefined ? { text } : {}),
        },
        () => {
          writeHumanLine(`${act.action}: done${result.nav ? ` (${navWords(result.nav)})` : ""}`);
          if (text !== undefined) writeHumanLine(`\n${text}`);
        },
      );
    } finally {
      watched.close();
    }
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

type Act = Omit<Extract<ScreensClientMessage, { type: "act" }>, "type" | "watch" | "call">;

/** The `act` a `run` sends: its input as a form's draft, and the row, section or order it names. */
function actOf(action: string, input: string[], flags: Record<string, string>): Act {
  if (flags.row !== undefined && flags.section !== undefined)
    throw new Error("Name --row or --section, not both.");
  const values: ScreenValue[] = input.map((pair) => {
    const flag = /^([^=:]+):=(true|false)$/.exec(pair);
    if (flag) return { field: flag[1] as string, value: flag[2] === "true" };
    const equals = pair.indexOf("=");
    if (equals <= 0) throw new Error(`Input "${pair}" is not <field>=<value>.\n${USAGE}`);
    return { field: pair.slice(0, equals), value: pair.slice(equals + 1) };
  });
  let order: ScreenOrder[] | undefined;
  if (flags.order !== undefined) {
    let parsed: unknown;
    try {
      parsed = JSON.parse(flags.order);
    } catch {
      throw new Error('--order is not JSON: [{"section":"<id>","items":["<id>", …]}, …]');
    }
    if (
      !Array.isArray(parsed) ||
      !parsed.every(
        (entry) =>
          isRecord(entry) &&
          typeof entry.section === "string" &&
          Array.isArray(entry.items) &&
          entry.items.every((item) => typeof item === "string"),
      )
    )
      throw new Error('--order lists sections and their items: [{"section":"<id>","items":[…]}]');
    order = parsed as ScreenOrder[];
  }
  return {
    action,
    ...(flags.row !== undefined ? { row: flags.row } : {}),
    ...(flags.section !== undefined ? { section: flags.section } : {}),
    ...(values.length > 0 ? { values } : {}),
    ...(order ? { order } : {}),
  };
}

function navWords(nav: ScreenNav): string {
  return nav.kind === "pop" ? "closes the page" : `opens page ${nav.page}`;
}

type ActResult = Extract<ScreensServerMessage, { type: "result" }>;

/** A page watched on the local socket: the page as it is now, and actions run on it. */
interface WatchedPage {
  page(): ScreenPage;
  act(act: Act): Promise<ActResult>;
  /**
   * The page as the server holds it now, watched afresh: an action answers once its page has
   * drawn, but the frames of that draw may reach the socket after the answer.
   */
  reread(): Promise<ScreenPage>;
  close(): void;
}

/** Watches `target` on the local socket; resolves once it has a page that is not loading. */
function watchPage(
  connection: LocalApiConnection,
  target: { entry: string; scope: string; page: string },
  signal: AbortSignal | undefined,
): Promise<WatchedPage> {
  const token = connection.getToken();
  if (!token)
    return Promise.reject(
      new Error("No owner bearer token configured. Run 'oppi init' or 'oppi pair' first."),
    );
  const socketPath = localApiSocketPath(connection.getDataDir());
  const ws = new WebSocket(`ws+unix:${socketPath}:/screens/stream`, {
    headers: { Authorization: `Bearer ${token}` },
  });
  let current: unknown;
  let shown: ScreenPage | undefined;
  /** This watch's id; a reread watches again under the next. */
  let watchId = "cli";
  let watches = 0;
  const startWatch = (): void => {
    watches += 1;
    watchId = `cli-${watches}`;
    current = undefined;
    shown = undefined;
    ws.send(JSON.stringify({ type: "watch", watch: watchId, ...target, v: SCREENS_VERSION }));
  };
  /** What the command waits on now: the first page, then an action's result. */
  let waiting:
    { resolve: (value: ActResult | undefined) => void; reject: (error: Error) => void } | undefined;
  let timer: NodeJS.Timeout | undefined;
  const close = (): void => {
    clearTimeout(timer);
    signal?.removeEventListener("abort", aborted);
    ws.removeAllListeners();
    ws.on("error", () => undefined);
    ws.close();
  };
  const fail = (error: Error): void => {
    const pending = waiting;
    waiting = undefined;
    close();
    pending?.reject(error);
  };
  const aborted = (): void => fail(new Error("Operation aborted"));
  const wait = (what: string): Promise<ActResult | undefined> =>
    new Promise((resolve, reject) => {
      waiting = { resolve, reject };
      clearTimeout(timer);
      timer = setTimeout(
        () => fail(new Error(`${what} after ${PAGE_DEADLINE_MS / 1000}s.`)),
        PAGE_DEADLINE_MS,
      );
    });
  const settle = (value: ActResult | undefined): void => {
    const pending = waiting;
    waiting = undefined;
    clearTimeout(timer);
    pending?.resolve(value);
  };
  signal?.addEventListener("abort", aborted, { once: true });
  ws.once("unexpected-response", (_request, response) =>
    fail(new Error(`The screens stream answered HTTP ${response.statusCode}.`)),
  );
  ws.once("error", (error) => fail(error));
  ws.once("close", () => fail(new Error("The server closed the screens stream.")));
  ws.once("open", startWatch);
  ws.on("message", (data) => {
    let message: ScreensServerMessage;
    try {
      message = JSON.parse(String(data)) as ScreensServerMessage;
    } catch {
      return;
    }
    if (message.type === "result") {
      if (message.call === "cli") settle(message);
      return;
    }
    if (!("watch" in message) || message.watch !== watchId) return;
    switch (message.type) {
      case "value":
        current = message.value;
        break;
      case "ops":
        current = applyImmutable(current, message.ops as Op[]);
        break;
      case "failed":
        return fail(new Error(message.message));
      case "ended":
        return fail(new Error(message.message ?? endedWords(message.reason, target)));
    }
    if (isRecord(current) && !(isRecord(current.state) && current.state.kind === "loading")) {
      const first = shown === undefined;
      shown = current as unknown as ScreenPage;
      if (first) settle(undefined);
    }
  });
  const handle: WatchedPage = {
    page: () => shown as ScreenPage,
    act: (act) => {
      const result = wait(`${act.action} had not answered`);
      ws.send(JSON.stringify({ type: "act", watch: watchId, call: "cli", ...act }));
      return result as Promise<ActResult>;
    },
    reread: async () => {
      const page = wait("The page was still loading");
      ws.send(JSON.stringify({ type: "unwatch", watch: watchId }));
      startWatch();
      await page;
      return shown as ScreenPage;
    },
    close,
  };
  return wait("The page was still loading").then(() => handle);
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
      return `${target.entry} is turned off on this server (Server Settings).`;
    case "gone":
      return `${target.entry} has no page "${target.page}" in scope ${target.scope}.`;
    default:
      return `${target.entry} does not serve scope ${target.scope} or page "${target.page}" to this version.`;
  }
}
