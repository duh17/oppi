import { chmodSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import type { IncomingMessage } from "node:http";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";

import * as c from "../../ansi.js";
import { redactCredentialValue } from "../../credential-redaction.js";
import { callerSessionIdFromEnvironment } from "../../session-caller-identity.js";
import type {
  RenderCreateRequest,
  RenderIdiom,
  RenderRequestState,
  RenderRequestView,
} from "../../types.js";
import {
  checkDocument,
  MAC_WINDOW,
  NO_RENDERER_REASON,
  NOT_ASKED_REASON,
  reportExitCode,
  reportLines,
  withDrawing,
  type RenderReport,
} from "../../view-check/report.js";
import {
  localApiRequest,
  localApiStream,
  type LocalApiConnection,
  type LocalApiError,
} from "../local-api-client.js";
import {
  captureHumanCliOutput,
  setCapturedCliExitCode,
  writeHumanLine,
  writeHumanLineRaw,
  writeJsonEnvelope,
  writeStderrLine,
} from "../output.js";

const USAGE =
  "Usage: oppi render <file | -> [--root <dir>] [--width phone|ipad|mac|<points>] [--surface chat|page] [--device <name | id | phone | ipad | mac>] [--pages <1-8>] [--out <dir>] [--timeout <5-30>] [--json] [--no-image]";

/** A flag that takes no value swallows the word after it (`--json note.md`): that word is the file. */
const VALUELESS_FLAGS = ["json", "no-image"] as const;

/** `--width`: the window each names, and the idiom asked first. */
const WIDTHS: Record<string, { window: number; prefer: RenderIdiom }> = {
  phone: { window: 393, prefer: "phone" },
  ipad: { window: 744, prefer: "pad" },
  mac: { window: MAC_WINDOW, prefer: "mac" },
};
const WINDOW_POINTS = { min: 320, max: 2048 } as const;
const FINAL_STATES = new Set<RenderRequestState>(["done", "failed", "cancelled", "no_renderer"]);
/** The server's long-poll cap. */
const MAX_POLL_S = 25;

interface PictureAsk {
  create: Omit<RenderCreateRequest, "markdown" | "file" | "folder">;
  out?: string;
}

/**
 * `oppi render <file | ->`: how the app draws a Markdown document. The checker (`view-check/`)
 * runs first, here in the CLI's process, and prints a verdict per chart, table and map. Then the
 * server asks a connected Oppi app to draw it (`render-preview.ts`), which draws without asking
 * anyone: the CLI long-polls until the request ends (the server's clocks bound every state),
 * downloads the PNG pages to `--out` (else a 0700 folder per request under the temp folder), and
 * merges the device's outcome per block into the report.
 * The first line says what became of the picture, or why there is none; a server that cannot ask
 * or is not running still gives the report. `--json` prints the report
 * (`protocol/render-preview.json`, `report`). Exits 1 when a block draws as a card or is invalid
 * or a control has an error, 2 for usage; no picture is never a failure.
 */
export async function cmdRender(
  connection: LocalApiConnection,
  args: string[],
  flags: Record<string, string>,
  /** The session whose tool call runs this command: the request's caller. */
  callerSessionId = callerSessionIdFromEnvironment(),
): Promise<void> {
  const files = [...args];
  for (const name of VALUELESS_FLAGS) {
    const value = flags[name];
    if (value !== undefined && value !== "true") files.unshift(value);
  }
  const json = flags.json !== undefined;
  const noImage = flags["no-image"] !== undefined;
  const root = flags.root;
  const file = files[0];
  if (file === undefined || files.length > 1 || root === "true") return usageError(USAGE, json);
  const ask = pictureAsk(flags, callerSessionId);
  if (typeof ask === "string") return usageError(ask, json);

  let text: string;
  try {
    text = readFileSync(file === "-" ? 0 : file, "utf8");
  } catch (error) {
    return usageError(`Cannot read ${file === "-" ? "stdin" : file}: ${errorMessage(error)}`, json);
  }
  const folder = file === "-" ? process.cwd() : dirname(resolve(file));

  // The checker always runs first: its report stands whatever becomes of the picture.
  const checked = await checkDocument({
    text,
    file,
    folder,
    ...(root !== undefined ? { root } : {}),
    connection,
    pictureReason: noImage ? NOT_ASKED_REASON : NO_RENDERER_REASON,
  });
  const report = noImage
    ? checked
    : await addPicture(connection, checked, ask, { markdown: text, file, folder });
  // Redacted like every line the CLI prints: a file or a server's answer may quote a credential.
  if (json) writeHumanLineRaw(JSON.stringify(redactCredentialValue(report), null, 2));
  else for (const line of reportLines(report)) writeHumanLine(line);
  setCapturedCliExitCode(reportExitCode(report));
}

/** The flags that shape the picture, or a usage message. */
function pictureAsk(
  flags: Record<string, string>,
  callerSessionId: string | undefined,
): PictureAsk | string {
  const widthFlag = flags.width ?? "phone";
  const named = WIDTHS[widthFlag];
  const points = Number(widthFlag);
  if (
    !named &&
    !(Number.isInteger(points) && points >= WINDOW_POINTS.min && points <= WINDOW_POINTS.max)
  ) {
    return `--width is phone, ipad, mac, or a window width of ${WINDOW_POINTS.min} to ${WINDOW_POINTS.max} points`;
  }
  const surface = flags.surface ?? "chat";
  if (surface !== "chat" && surface !== "page") return "--surface is chat or page";
  const device = flags.device;
  if (device === "true" || device?.trim() === "") {
    return "--device names a device, or phone, ipad or mac";
  }
  const pages = integerFlag(flags.pages, 4, 1, 8);
  if (pages === undefined) return "--pages is 1 to 8";
  const timeout = integerFlag(flags.timeout, 10, 5, 30);
  if (timeout === undefined) return "--timeout is 5 to 30 seconds";
  const out = flags.out;
  if (out === "true") return "--out names a folder";
  return {
    create: {
      window: named?.window ?? points,
      ...(named ? { prefer: named.prefer } : {}),
      surface,
      ...(device !== undefined ? { device: device.trim() } : {}),
      pages,
      timeoutMs: timeout * 1000,
      ...(callerSessionId ? { callerSessionId } : {}),
    },
    ...(out !== undefined ? { out } : {}),
  };
}

function integerFlag(
  value: string | undefined,
  fallback: number,
  min: number,
  max: number,
): number | undefined {
  if (value === undefined) return fallback;
  const number = Number(value);
  return Number.isInteger(number) && number >= min && number <= max ? number : undefined;
}

/** Ask the server for a picture and wait until the request ends; the server bounds each state. */
async function addPicture(
  connection: LocalApiConnection,
  report: RenderReport,
  ask: PictureAsk,
  document: Pick<RenderCreateRequest, "markdown" | "file" | "folder">,
): Promise<RenderReport> {
  let view: RenderRequestView;
  try {
    view = await localApiRequest<RenderRequestView>(connection, "/render/requests", {
      method: "POST",
      body: { ...document, ...ask.create } satisfies RenderCreateRequest,
    });
  } catch (error) {
    return { ...report, picture: { state: "none", reason: refusalReason(error) } };
  }

  while (!FINAL_STATES.has(view.state)) {
    try {
      view = await localApiRequest<RenderRequestView>(
        connection,
        `${requestPath(view.id)}?wait=${MAX_POLL_S}&after=${view.revision}`,
      );
    } catch (error) {
      return {
        ...report,
        picture: {
          state: "none",
          requestId: view.id,
          reason: `Lost the server while waiting: ${errorMessage(error)}`,
        },
      };
    }
  }

  if (view.state !== "done" || !view.report) {
    return {
      ...report,
      picture: {
        state: "none",
        requestId: view.id,
        reason: view.reason ?? `The request ${view.state}.`,
      },
    };
  }
  let paths: Map<number, string>;
  try {
    paths = await downloadPages(connection, view, ask.out);
  } catch (error) {
    return {
      ...report,
      picture: {
        state: "none",
        requestId: view.id,
        reason: `The pages could not be saved: ${errorMessage(error)}`,
      },
    };
  }
  return withDrawing(report, {
    requestId: view.id,
    device: view.device?.name ?? "",
    report: view.report,
    paths,
  });
}

/** Write each page to `out`, else to a folder of its own under the temp folder, owner-only. */
async function downloadPages(
  connection: LocalApiConnection,
  view: RenderRequestView,
  out: string | undefined,
): Promise<Map<number, string>> {
  const folder = out !== undefined ? resolve(out) : join(tmpdir(), "oppi-render", view.id);
  mkdirSync(folder, { recursive: true, mode: 0o700 });
  if (out === undefined) chmodSync(folder, 0o700);
  const paths = new Map<number, string>();
  for (const page of view.report?.pages ?? []) {
    const response = await localApiStream(connection, `${requestPath(view.id)}/pages/${page.n}`);
    const path = join(folder, `page-${page.n}.png`);
    writeFileSync(path, await readAll(response), { mode: 0o600 });
    paths.set(page.n, path);
  }
  return paths;
}

function readAll(response: IncomingMessage): Promise<Buffer> {
  return new Promise((resolveRead, reject) => {
    const chunks: Buffer[] = [];
    response.on("data", (chunk: Buffer) => chunks.push(chunk));
    response.on("end", () => resolveRead(Buffer.concat(chunks)));
    response.on("error", reject);
  });
}

/**
 * Why the server gave no request. A server that is not running, or that predates render preview
 * (no route: 404), gets the report's own reason; any other refusal is the server's sentence.
 */
function refusalReason(error: unknown): string {
  const status = (error as LocalApiError).status;
  if (status === undefined || status === 404) return NO_RENDERER_REASON;
  return errorMessage(error);
}

function requestPath(id: string): string {
  return `/render/requests/${encodeURIComponent(id)}`;
}

function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

function usageError(message: string, json: boolean): void {
  if (json) writeJsonEnvelope({ ok: false, error: { message } });
  writeStderrLine(c.red(`  Error: ${message}`));
  captureHumanCliOutput(() => writeHumanLine(c.red(`  Error: ${message}`)));
  setCapturedCliExitCode(2);
}
