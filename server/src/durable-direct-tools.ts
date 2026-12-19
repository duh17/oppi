import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import {
  AgentDoc,
  type Agent,
  type Conversation,
  type ToolRegistration,
} from "@earendil-works/pi-durable";
import { CODEMODE_TOOL_NAME } from "@earendil-works/pi-durable/codemode";
import { DURABLE_DIRECT_TOOL_NAMES } from "./pi-tool-names.js";

/**
 * The tools a server-durable conversation may use: those its requests offer, those codemode
 * scripts call, and the deferred ones, each once, in that order. A request that offers codemode
 * offers only `DURABLE_DIRECT_TOOL_NAMES`, so what a conversation has is this list, not
 * `agent.tools`.
 */
export function enabledTools(agent: Agent): ToolRegistration[] {
  const seen = new Set<string>();
  return [...agent.tools, ...agent.callable, ...agent.deferred].filter((tool) => {
    if (seen.has(tool.name)) return false;
    seen.add(tool.name);
    return true;
  });
}

/**
 * Offer conversation `conversation` only the direct tools (and those scripts cannot call) while it
 * has codemode, so every other tool is script-only (callable from codemode, listed in its section, found with `api()`); offer
 * every tool directly when it does not, so nothing becomes unreachable. Runs when a conversation
 * is created, at attach and `/reload`, and before each prompt of a session with MCP, after
 * whatever may have turned codemode on or off (the Pi Tools setting, an Agent, an MCP server's
 * exposure). Writes only when the filter changes.
 */
export async function syncDirectTools(conversation: Conversation): Promise<void> {
  const agent = await conversation.agent(BACKGROUND_CONTEXT);
  const codemode = enabledTools(agent).some((tool) => tool.name === CODEMODE_TOOL_NAME);
  // A tool scripts cannot call (`callers` without `tools`, such as `fresh_start`, whose hand-off
  // only a model's call applies) stays direct, or nothing could reach it. Read from the selected
  // extensions, not `agent.tools`: a stored list already leaves out one selected since.
  const modelOnly = agent.extensions.flatMap((extension) =>
    (extension.tools ?? []).flatMap((tool) =>
      tool.callers !== undefined && !tool.callers.includes("tools") ? [tool.name] : [],
    ),
  );
  await conversation.commit(async (tx) => {
    const state = await tx.doc(AgentDoc, conversation.id);
    // Only those the stored tool filter enables, as pi-durable filters them.
    const filter = state.tools;
    const offered = [
      ...new Set([
        ...DURABLE_DIRECT_TOOL_NAMES,
        ...modelOnly.filter((name) =>
          filter === undefined
            ? true
            : Array.isArray(filter)
              ? filter.includes(name)
              : !filter.remove?.includes(name),
        ),
      ]),
    ];
    const stored = state.modelTools;
    if (!codemode) {
      // Every tool direct. No other Oppi code stores `modelTools` as a list, and `tool_search`
      // only appends to one while it is offered, which it never is beside codemode.
      if (Array.isArray(stored)) delete state.modelTools;
      return;
    }
    if (!Array.isArray(stored) || stored.join("\n") !== offered.join("\n"))
      state.modelTools = offered;
  }, BACKGROUND_CONTEXT);
}
