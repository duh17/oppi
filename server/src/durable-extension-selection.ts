import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { AgentDoc, type Conversation, type Extension } from "@earendil-works/pi-durable";
import { CodingTools, FitImages } from "./coding-tools.js";
import { toolAllowed, toolNamespaces } from "./durable-agent.js";
import type { OppiAgentState } from "./durable-agent-doc.js";
import type { SessionHost } from "./durable-harness.js";
import type { DurableMcp } from "./durable-mcp.js";
import { enabledTools, syncDirectTools } from "./durable-direct-tools.js";

/** Owner plugins switched on that this runtime allows, or of the exact selection `doc` launched with. */
export function selectedPackageExtensions(
  host: SessionHost,
  doc: OppiAgentState | undefined,
  sandbox: boolean,
  hostExtensionIds: readonly string[],
): Extension[] {
  const exact = doc?.extensions?.packages;
  return exact
    ? host.runtime.loadedPackages
        .filter(
          (loaded) =>
            exact.includes(loaded.name) && host.runtime.isExtensionEnabled(loaded.extension.name),
        )
        .map((loaded) => loaded.extension)
    : host.runtime.packageExtensionsFor(sandbox ? "sandbox" : "host", hostExtensionIds);
}

/**
 * Select in a bound conversation the extensions it gets now, from its stored `doc`: the built-ins
 * and owner plugins switched on, and this attachment's MCP. The edit replaces the previous one, so
 * a plugin switched off since is dropped. An attach and `/reload` run it.
 */
export async function selectBoundExtensions(
  conversation: Conversation,
  host: SessionHost,
  target: {
    doc: OppiAgentState | undefined;
    sessionId: string;
    sandbox: boolean;
    hostExtensionIds: readonly string[];
    mcp: DurableMcp | undefined;
    piTools: ReadonlySet<string>;
  },
): Promise<void> {
  const { doc, mcp } = target;
  // A child without the `allowNestedDelegation` grant has no `subagent` tool.
  const spawn = doc?.spawn === true;
  // Asked again each time: push may have turned on or off since the last one.
  const notifies = host.runtime.offersNotify(target.sessionId);
  // A read-only Agent is offered codemode only through an admitted MCP server.
  const codemode = doc?.extensions?.codemode !== false;
  // A saved Agent's session launched before Agents chose built-ins has none recorded.
  const attached = host.runtime.attachedBuiltIns(
    target.sandbox ? "sandbox" : "host",
    spawn,
    notifies,
    doc?.builtIns ?? (doc?.agent ? "allowed" : undefined),
  );
  const builtIns = [...attached, ...(codemode ? [host.runtime.codemode] : [])];
  const packageExtensions = selectedPackageExtensions(
    host,
    doc,
    target.sandbox,
    target.hostExtensionIds,
  );
  // Bound conversations store exact extension/tool names. Enroll the native
  // UI ports and this attachment's MCP extension too, without overriding
  // their launch tool policy.
  await conversation.configure(
    {
      extensions: {
        // `fit-images` too: a conversation bound before it joined the defaults gets it.
        add: [FitImages, ...builtIns, ...packageExtensions, ...(mcp?.selection ?? [])],
        // The host default selection includes all three.
        remove: [
          ...(spawn || !host.runtime.sessionsExtension ? [] : [host.runtime.sessionsExtension]),
          ...(notifies || !host.runtime.notifyExtension ? [] : [host.runtime.notifyExtension]),
          ...(codemode ? [] : [host.runtime.codemode]),
        ],
      },
    },
    BACKGROUND_CONTEXT,
  );
  const agent = await conversation.agent(BACKGROUND_CONTEXT);
  // The conversation's stored policy, so a tool its Agent turned off is not added back.
  const policy = doc?.tools;
  const selected = new Set(enabledTools(agent).map((tool) => tool.name));
  // As Pi's `/reload`: a tool the Pi Tools setting newly enables joins; one it no longer
  // enables stays until the session ends.
  const sources = [CodingTools, ...builtIns, ...packageExtensions];
  // A policy stored before a tool became a namespace of per-action tools (`subagent`) names them.
  const namespaces = toolNamespaces(sources);
  const additions = sources
    .flatMap((extension) => extension.tools ?? [])
    .filter(
      (tool) =>
        !selected.has(tool.name) && toolAllowed(policy, tool.name, target.piTools, namespaces),
    );
  // Append names instead of rewriting the list from resolved tools: MCP tools a
  // previous attachment offered are not registered until their servers reconnect.
  if (additions.length)
    await conversation.commit(async (tx) => {
      const state = await tx.doc(AgentDoc, conversation.id);
      if (!Array.isArray(state.tools)) return;
      for (const tool of additions)
        if (!state.tools.includes(tool.name)) state.tools.push(tool.name);
    }, BACKGROUND_CONTEXT);
  await syncDirectTools(conversation);
}
