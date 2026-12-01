/**
 * `~/.pi/agent/live-blender.json` (or under `PI_CODING_AGENT_DIR`), read at each Blender call so
 * an edit applies to the next one. A missing or unreadable file, or a missing or invalid key, is
 * the default.
 *
 * ```json
 * {
 *   "servers": ["blender"],
 *   "tools": [],
 *   "stream": "blender",
 *   "port": 9876,
 *   "fps": 15,
 *   "width": 1280,
 *   "idleSeconds": 60,
 *   "capture": "viewport"
 * }
 * ```
 */
import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import type { Capture } from "./blender.ts";

export interface LiveBlenderConfig {
  /** MCP servers (names in `mcp.json`) whose tool calls are Blender work. */
  readonly servers: readonly string[];
  /** More tool names that are Blender work, `*` matching any run of characters. */
  readonly tools: readonly string[];
  /** The live stream to publish to; `<stream>-2` to `-4` while another program publishes there. */
  readonly stream: string;
  /** The port of the Blender MCP add-on's socket on 127.0.0.1. */
  readonly port: number;
  /** Frames a second Blender draws for the stream. */
  readonly fps: number;
  /** The largest frame width; the height follows the 3D view's shape. */
  readonly width: number;
  /** How long the stream stays on after the last Blender call, in seconds. */
  readonly idleSeconds: number;
  /**
   * `viewport` reads back the picture Blender rendered for the 3D view; `offscreen` renders it
   * again, colour managed and with overlays, at a second render's cost (`viewport.py`).
   */
  readonly capture: Capture;
}

export const DEFAULT_CONFIG: LiveBlenderConfig = {
  servers: ["blender"],
  tools: [],
  stream: "blender",
  port: 9876,
  fps: 15,
  width: 1280,
  idleSeconds: 60,
  capture: "viewport",
};

/** Pi's agent directory: `PI_CODING_AGENT_DIR`, else `~/.pi/agent`. */
export function agentDir(env: NodeJS.ProcessEnv = process.env): string {
  const dir = env.PI_CODING_AGENT_DIR;
  if (!dir) return join(homedir(), ".pi", "agent");
  return dir === "~" || dir.startsWith("~/") ? join(homedir(), dir.slice(2)) : dir;
}

function strings(value: unknown, fallback: readonly string[]): readonly string[] {
  return Array.isArray(value) && value.every((item) => typeof item === "string")
    ? value.map((item: string) => item.trim()).filter(Boolean)
    : fallback;
}

function integer(value: unknown, min: number, max: number, fallback: number): number {
  return typeof value === "number" && Number.isInteger(value) && value >= min && value <= max
    ? value
    : fallback;
}

export function readConfig(dir: string = agentDir()): LiveBlenderConfig {
  let parsed: Record<string, unknown>;
  try {
    const value: unknown = JSON.parse(readFileSync(join(dir, "live-blender.json"), "utf8"));
    if (!value || typeof value !== "object" || Array.isArray(value)) return DEFAULT_CONFIG;
    parsed = value as Record<string, unknown>;
  } catch {
    return DEFAULT_CONFIG;
  }
  const stream = typeof parsed.stream === "string" ? parsed.stream.trim() : "";
  return {
    servers: strings(parsed.servers, DEFAULT_CONFIG.servers),
    tools: strings(parsed.tools, DEFAULT_CONFIG.tools),
    stream: stream || DEFAULT_CONFIG.stream,
    port: integer(parsed.port, 1, 65_535, DEFAULT_CONFIG.port),
    fps: integer(parsed.fps, 1, 60, DEFAULT_CONFIG.fps),
    // x264 takes even sizes only; the Blender side rounds the height.
    width: integer(parsed.width, 160, 3_840, DEFAULT_CONFIG.width) & ~1,
    idleSeconds: integer(parsed.idleSeconds, 1, 3_600, DEFAULT_CONFIG.idleSeconds),
    capture:
      parsed.capture === "viewport" || parsed.capture === "offscreen"
        ? parsed.capture
        : DEFAULT_CONFIG.capture,
  };
}

function escape(text: string): string {
  return text.replace(/[.+?^${}()|[\]\\]/g, "\\$&");
}

/** Whether tool `name` matches `pattern`, whose `*` matches any run of characters. */
export function toolMatches(pattern: string, name: string): boolean {
  return new RegExp(`^${pattern.split("*").map(escape).join(".*")}$`).test(name);
}

/**
 * Whether a call is Blender work by `config`: a tool of one of its MCP servers, or a name its
 * `tools` patterns match. A code mode script's nested call has the same name as a direct one.
 */
export function blenderCall(config: LiveBlenderConfig, name: string): boolean {
  // Pi names an MCP server's tools `mcp__<server>__<tool>`, every character outside
  // `[A-Za-z0-9_]` replaced by `_`, and keeps that prefix when it shortens a long name with a hash.
  const byServer = config.servers.some((server) =>
    name.startsWith(`mcp__${server.replace(/[^A-Za-z0-9_]/g, "_")}__`),
  );
  return byServer || config.tools.some((pattern) => toolMatches(pattern, name));
}
