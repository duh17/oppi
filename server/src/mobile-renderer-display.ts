import type { ToolDisplay } from "./types.js";
import { asRecord } from "./json-shape.js";

// The SF Symbol each tool's rows lead with, declared by the producer that owns the tool. Clients
// draw the symbol they are given and never choose one by tool name.

/** Tools Oppi and Pi ship, by name: code mode, ask, and Pi's file tools. */
const TOOL_ICONS: Readonly<Record<string, string>> = {
  codemode: "function",
  ask: "questionmark.bubble",
  read: "doc.text",
  write: "doc.text",
  edit: "doc.text",
  ls: "doc.text",
  find: "doc.text",
  grep: "doc.text",
};
/** Oppi's plugins whose tools share a namespace (`subagent__spawn`): what precedes the `__`. */
const NAMESPACE_ICONS: Readonly<Record<string, string>> = {
  subagent: "person.2",
  background_job: "gearshape.2",
};
/**
 * The app's phone tools (its `PhoneTool.symbol`): reached as the built-in MCP server `phone`
 * (`mcp__phone__<tool>`) from a server, and by their own names on This iPhone, the one host where
 * those names are the phone's (`phoneToolPrefix: ""`). `protocol/phone-tools.json` (`icons`) keeps
 * it equal to `PhoneTool.symbol`.
 */
export const PHONE_TOOL_ICONS: Readonly<Record<string, string>> = {
  calendar_list: "calendar",
  calendar_events: "calendar",
  calendar_create_event: "calendar.badge.plus",
};
/** How a server names the phone's tools. */
const SERVER_PHONE_TOOL_PREFIX = "mcp__phone__";
/** A phone tool's call that failed because no iPhone with phone tools was open (`errorCode` in its details). */
const PHONE_OFFLINE_ICON = "iphone.slash";

/** The icon Oppi names for this tool itself: a phone tool's, a tool's own, or its namespace's. */
function toolIcon(
  name: string,
  result: Record<string, unknown> | undefined,
  phoneToolPrefix: string,
): string | undefined {
  const phone = name.startsWith(phoneToolPrefix)
    ? PHONE_TOOL_ICONS[name.slice(phoneToolPrefix.length)]
    : undefined;
  if (phone) return result?.errorCode === "phone_offline" ? PHONE_OFFLINE_ICON : phone;
  const separator = name.indexOf("__");
  return (
    TOOL_ICONS[name] ?? (separator > 0 ? NAMESPACE_ICONS[name.slice(0, separator)] : undefined)
  );
}

/** The icon of any MCP server's tool (`mcp__<server>__<tool>`, as Pi names them) Oppi names none for. */
export function genericToolIcon(name: string): string | undefined {
  return name.startsWith("mcp__") && name.indexOf("__", 5) > 5 ? "puzzlepiece" : undefined;
}

export interface ToolIconOptions {
  /** The icon when Oppi names none for the tool: its renderer's, else `genericToolIcon`. */
  fallback?: string;
  /** What precedes a phone tool's own name here (`SERVER_PHONE_TOOL_PREFIX` by default). */
  phoneToolPrefix?: string;
}

/** One producer-only name rule. Pi's public definitions drop raw MCP titles,
 * icons and serverInfo; do not guess titles from description or serverInfo.name.
 * See createMcpToolDefinition/createMcpToolName in Pi's MCP adapter.
 * `icons` scopes the phone's tool names and gives the icon to use when Oppi names none
 * (`MobileRendererRegistry.toolDisplay` passes both).
 */
export function resolveToolDisplay(
  name: string,
  definition?: { label?: string; namespace?: { name: string } },
  details?: unknown,
  configuredServerNames: readonly string[] = [],
  icons: ToolIconOptions = {},
): ToolDisplay | undefined {
  let title: string | undefined;
  let group: string | undefined;
  if (definition?.namespace?.name.startsWith("mcp__") && definition.label) {
    const slash = definition.label.indexOf("/");
    if (slash > 0 && slash < definition.label.length - 1) {
      group = definition.label.slice(0, slash);
      title = definition.label.slice(slash + 1);
    }
  }
  const result = asRecord(details);
  if (!title && typeof result?.server === "string" && typeof result.tool === "string") {
    group = result.server;
    title = result.tool;
  }
  if (!title && name.startsWith("mcp__")) {
    const separator = name.indexOf("__", 5);
    if (separator > 5 && separator + 2 < name.length) {
      group = name.slice(5, separator);
      // Pi replaces each non-identifier character with `_`. Restore a configured
      // spelling only for a unique match; never guess across colliding names.
      const matches = configuredServerNames.filter(
        (server) => server.replace(/[^A-Za-z0-9_]/g, "_") === group,
      );
      if (matches.length === 1) group = matches[0];
      title = name.slice(separator + 2);
    }
  }
  const icon =
    toolIcon(name, result, icons.phoneToolPrefix ?? SERVER_PHONE_TOOL_PREFIX) ?? icons.fallback;
  const named = !!title?.trim() && !(title === name && !group);
  if (!named && !icon) return undefined;
  return {
    ...(named ? { title, ...(group?.trim() ? { group } : {}) } : {}),
    ...(icon ? { icon } : {}),
  };
}
