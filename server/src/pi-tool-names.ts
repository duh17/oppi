/**
 * The two tool names Pi's own extensions register off, and that its `defaultTools` setting turns on.
 *
 * They live in a module with no Pi import so that both readers agree on one list: the Agent
 * compiler (`agent-capabilities.ts`), which derives `codemode` and `tool_search` from MCP exposures
 * and from an Agent's own tool set, and `pi-global-config.ts`, which reads the Pi Tools setting and
 * loads Pi's dist.
 */
export const PI_DISCOVERY_TOOL_NAMES = ["codemode", "tool_search"] as const;

/**
 * The tools a server-durable request offers the model directly while it offers `codemode`, with
 * any tool scripts cannot call: every other tool (a plugin's, an extension's, an MCP server's) is
 * reached from codemode scripts (`durable-direct-tools.ts`). Classic sessions offer every tool
 * directly.
 */
export const DURABLE_DIRECT_TOOL_NAMES = ["read", "write", "edit", "bash", "codemode"] as const;
