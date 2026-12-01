/**
 * The Blender MCP add-on's socket on 127.0.0.1, and the fixed Python this plugin runs there.
 *
 * The protocol is the one the `blender` MCP server (mcp-for-blender) speaks: one JSON command
 * `{"type": "execute_code", "params": {"code": …}}`, and one JSON reply with no framing, complete
 * once it parses: `{"status": "success", "result": {"executed": true, "result": <stdout>}}` or
 * `{"status": "error", "message": …}`. The add-on runs it on Blender's main thread between other
 * clients' commands, so a busy Blender answers late.
 *
 * The code is `viewport.py` and one call whose arguments are numbers, a capture name from a fixed
 * list, and the plugin's own token: nothing a model wrote reaches Blender through this plugin.
 */
import { readFileSync } from "node:fs";
import { connect } from "node:net";

const VIEWPORT_PY = readFileSync(new URL("./viewport.py", import.meta.url), "utf8");

export interface ViewportStart {
  /** The frame listener's port on 127.0.0.1. */
  readonly port: number;
  /** The token the frame connection must send first: 32 hex digits. */
  readonly token: string;
  readonly fps: number;
  readonly width: number;
  readonly capture: Capture;
}

/** How Blender captures the 3D view (`viewport.py`). */
export type Capture = "viewport" | "offscreen";

/** Python that starts the viewport stream to the frame listener (`viewport.py`'s `start`). */
export function startCode({ port, token, fps, width, capture }: ViewportStart): string {
  for (const value of [port, fps, width])
    if (!Number.isInteger(value) || value <= 0) throw new Error(`Not a positive integer: ${value}`);
  if (!/^[0-9a-f]{32}$/.test(token)) throw new Error("The token must be 32 hex digits");
  if (capture !== "viewport" && capture !== "offscreen") throw new Error("Unknown capture");
  return `${VIEWPORT_PY}\nimport json\nprint(json.dumps(start(port=${port}, token="${token}", fps=${fps}, width=${width}, capture="${capture}")))\n`;
}

/**
 * Runs `code` in Blender through the add-on on 127.0.0.1:`port`; resolves with what it printed.
 * Rejects with a reason to show the owner: nothing listens, no answer within `timeoutMs`, or the
 * code raised.
 */
export function runInBlender(port: number, code: string, timeoutMs: number): Promise<string> {
  return new Promise((resolve, reject) => {
    const socket = connect({ host: "127.0.0.1", port });
    let reply = "";
    const fail = (reason: string): void => {
      socket.destroy();
      reject(new Error(reason));
    };
    socket.setTimeout(timeoutMs, () =>
      fail(`Blender did not answer within ${Math.round(timeoutMs / 1000)} s`),
    );
    socket.on("connect", () =>
      socket.write(JSON.stringify({ type: "execute_code", params: { code } })),
    );
    socket.on("error", (error: NodeJS.ErrnoException) =>
      fail(
        error.code === "ECONNREFUSED"
          ? `Blender is not running, or its MCP add-on is not listening on 127.0.0.1:${port}`
          : `Blender's MCP add-on on 127.0.0.1:${port}: ${error.message}`,
      ),
    );
    socket.on("close", () =>
      fail(`Blender's MCP add-on on 127.0.0.1:${port} closed the connection without an answer`),
    );
    socket.on("data", (chunk: Buffer) => {
      reply += chunk.toString("utf8");
      let parsed: { status?: unknown; message?: unknown; result?: { result?: unknown } };
      try {
        parsed = JSON.parse(reply) as typeof parsed;
      } catch {
        return; // Not all of it yet.
      }
      socket.removeAllListeners("close");
      socket.setTimeout(0);
      socket.end();
      if (parsed.status === "success") resolve(String(parsed.result?.result ?? ""));
      else reject(new Error(`Blender: ${errorMessage(parsed.message)}`));
    });
  });
}

/** The add-on sends a Python exception as JSON text in `message`. */
function errorMessage(message: unknown): string {
  const text = String(message ?? "unknown error");
  try {
    const error = JSON.parse(text) as { exception_type?: unknown; message?: unknown };
    if (typeof error.message === "string")
      return `${String(error.exception_type ?? "Error")}: ${error.message}`;
  } catch {
    // Plain text.
  }
  return text;
}
