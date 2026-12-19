// The Context panel's stats for a durable conversation. Free of Node and server-only imports: the
// device runtime bundle (clients/apple/PiDeviceKit) runs this module too.
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { getSystemMessageText, type Message } from "@earendil-works/pi-ai";
import { estimateContextTokens } from "@earendil-works/pi-ai/utils/estimate";
import { getCurrentSystemMessage } from "@earendil-works/pi-ai/utils/transcript";
import type { ModelRuntime } from "@earendil-works/pi-coding-agent";
import {
  ProviderDoc,
  type Conversation,
  type EntryRecord,
  type Harness,
  type UsageState,
} from "@earendil-works/pi-durable";
import { ProjectContextDoc } from "../plugins/project-context/contract.js";
import type { AgentBackend } from "./agent-backend.js";
import { computeCacheWaste, type CacheMissModelPriceSource } from "./cache-miss.js";
import { OppiAgentDoc } from "./durable-agent-doc.js";
import { enabledTools } from "./durable-direct-tools.js";
import type { PresentedResources } from "./durable-prompt-sections.js";
import { splitCanonicalModelId } from "./canonical-model-id.js";
import type { PiMessage } from "./pi-events.js";
import {
  durablePromptSections,
  promptSectionSnapshots,
  providerPromptRows,
  providerPromptSections,
  type PromptPart,
  type PromptSection,
} from "./prompt-sections.js";
import {
  addUsageToModelBreakdown,
  estimateTokensFromChars,
  estimateToolDeclarationTokens,
  sortedModelUsage,
  TOOLS_SUMMARIES_USAGE_KEY,
  TOOLS_SUMMARIES_USAGE_LABEL,
  type ContextToolSnapshot,
  type ContextToolSource,
  type SessionModelUsageSnapshot,
} from "./session-stats.js";

/** Inputs needed to compute the Context panel's prompt rows for a durable conversation. */
interface DurablePromptRowsTarget {
  harness: Harness;
  conversation: Conversation;
  modelRuntime: Pick<ModelRuntime, "getRegisteredProviderConfig">;
  resources: Pick<PresentedResources, "appends" | "contextFiles" | "skills">;
  addendumParts: () => readonly PromptPart[];
}

/** Inputs needed to build the Session Stats snapshot for a durable conversation. */
interface DurableSessionStatsTarget extends DurablePromptRowsTarget {
  sessionId: string;
  entries: readonly EntryRecord[];
  messages: readonly PiMessage[];
  usage: UsageState | undefined;
  registry: CacheMissModelPriceSource;
  cacheMissHistory: readonly unknown[];
  compaction: { enabled: boolean; reserveTokens: number };
  mcpServerOf?: (toolName: string) => string | undefined;
}

/**
 * Public pi-ai estimator over the context from the newest head: the latest applicable
 * non-error assistant usage plus trailing message estimates.
 */
export function durableContextTokens(entries: readonly EntryRecord[]): number {
  const head = [...entries].reverse().find((entry) => entry.head !== undefined);
  const headId = head?.head ?? Number.NEGATIVE_INFINITY;
  const active = head
    ? [
        head,
        ...entries.filter(
          (entry) => entry.id >= headId && entry.id !== head.id && entry.head === undefined,
        ),
      ]
    : entries;
  return estimateContextTokens(
    active
      .flatMap((entry): readonly Message[] => entry.model ?? [])
      .filter(
        (message) =>
          message.role !== "assistant" || !["aborted", "error"].includes(message.stopReason),
      ),
  ).tokens;
}

/** The panel's prompt rows, with the size of the prompt a provider reported sending. */
export async function readDurablePromptRows(
  target: DurablePromptRowsTarget,
  entries: readonly EntryRecord[],
  agent: Awaited<ReturnType<Conversation["agent"]>>,
): Promise<{ rows: PromptSection[]; reportedChars?: number }> {
  const system = getCurrentSystemMessage(entries.flatMap((entry) => entry.model ?? []));
  const [launched, providerSession] = await Promise.all([
    target.harness.snapshot(OppiAgentDoc, target.conversation.id, BACKGROUND_CONTEXT),
    // The identity the provider's stream code sees as `sessionId` (`ensureProviderSessionId`).
    target.harness.snapshot(ProviderDoc, target.conversation.id, BACKGROUND_CONTEXT),
  ]);
  const provider = providerPromptSections({
    models: target.modelRuntime,
    provider: agent.model?.provider,
    sessionId: providerSession?.sessionId,
  });
  return {
    rows: providerPromptRows(
      durablePromptSections({
        sections: system?.sections ?? {},
        extensions: agent.extensions,
        appends: target.resources.appends,
        addendum: target.addendumParts(),
        ...(launched?.agent ? { agentName: launched.agent.name } : {}),
        ...(launched?.replacePrompt ? { replacePrompt: true } : {}),
      }),
      provider,
    ),
    ...(provider.replacesPrompt ? { reportedChars: provider.chars } : {}),
  };
}

/**
 * Offered tools, then those not in context: the ones only codemode scripts call and the deferred
 * ones `tool_search` can load, each under its extension.
 */
function contextTools(
  agent: Awaited<ReturnType<Conversation["agent"]>>,
  mcpServerOf?: (toolName: string) => string | undefined,
): ContextToolSnapshot[] {
  const source = (name: string): ContextToolSource => {
    const server = mcpServerOf?.(name);
    if (server !== undefined) return { kind: "mcp", name: server };
    const extension = agent.extensions.find((candidate) =>
      candidate.tools?.some((tool) => tool.name === name),
    );
    return { kind: "extension", name: extension?.name ?? "" };
  };
  const offered = new Set(agent.tools.map((tool) => tool.name));
  return [
    ...agent.tools.map((tool) => ({ tool, inContext: true })),
    ...enabledTools(agent)
      .filter((tool) => !offered.has(tool.name))
      .map((tool) => ({ tool, inContext: false })),
  ].map(({ tool, inContext }) => ({
    name: tool.name,
    tokens: estimateToolDeclarationTokens(tool),
    inContext,
    source: source(tool.name),
  }));
}

/** A conversation's tokens and cost so far (`pi.usage`): its models' and its tool summaries'. */
export function durableUsageTotals(usage: UsageState | undefined): {
  tokens: { input: number; output: number; cacheRead: number; cacheWrite: number; total: number };
  cost: number;
} {
  const tokens = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 };
  let cost = 0;
  for (const value of [
    ...Object.values(usage?.models ?? {}),
    ...Object.values(usage?.tools ?? {}),
  ]) {
    tokens.input += value.input;
    tokens.output += value.output;
    tokens.cacheRead += value.cacheRead;
    tokens.cacheWrite += value.cacheWrite;
    tokens.total += value.totalTokens;
    cost += value.cost.total;
  }
  return { tokens, cost };
}

/** Build the Context panel and usage breakdown for a durable conversation. */
export async function buildDurableSessionStats(
  target: DurableSessionStatsTarget,
): Promise<Awaited<ReturnType<AgentBackend["getSessionStats"]>>> {
  const { entries, messages, usage } = target;
  const byModel = new Map<string, SessionModelUsageSnapshot>();
  for (const [key, value] of Object.entries(usage?.models ?? {})) {
    // `pi.usage` keys models as `provider/modelId`.
    const split = splitCanonicalModelId(key);
    addUsageToModelBreakdown(byModel, key, split?.modelId ?? key, split?.provider, value);
  }
  for (const value of Object.values(usage?.tools ?? {}))
    addUsageToModelBreakdown(
      byModel,
      TOOLS_SUMMARIES_USAGE_KEY,
      TOOLS_SUMMARIES_USAGE_LABEL,
      undefined,
      value,
    );
  const { tokens, cost } = durableUsageTotals(usage);
  // The effective prompt is the replay of the active context's `pi.system` entries, unless a
  // provider extension reports the prompt it sends: that is what the model got.
  const agent = await target.conversation.agent(BACKGROUND_CONTEXT);
  const prompt = await readDurablePromptRows(target, entries, agent);
  const system = getCurrentSystemMessage(entries.flatMap((entry) => entry.model ?? []));
  const systemPromptChars =
    prompt.reportedChars ?? (system ? getSystemMessageText(system).length : 0);
  const agentsFiles = target.resources.contextFiles.map((file) => ({
    path: file.path,
    chars: file.content.length,
    tokens: estimateTokensFromChars(file.content.length),
  }));
  const agentsChars = agentsFiles.reduce((sum, file) => sum + file.chars, 0);
  const skillsListingChars =
    (await target.harness.snapshot(ProjectContextDoc, target.conversation.id, BACKGROUND_CONTEXT))
      ?.skills?.length ?? 0;
  // The Harness compacts at the context window minus this reserve.
  const { compaction } = target;
  return {
    cacheWaste: computeCacheWaste(target.cacheMissHistory, target.registry),
    modelBreakdown: sortedModelUsage(byModel),
    contextComposition: {
      piSystemPromptChars: systemPromptChars,
      piSystemPromptTokens: estimateTokensFromChars(systemPromptChars),
      agentsChars,
      agentsTokens: agentsFiles.reduce((sum, file) => sum + file.tokens, 0),
      agentsFiles,
      skillsListingChars,
      skillsListingTokens: estimateTokensFromChars(skillsListingChars),
      tools: contextTools(agent, target.mcpServerOf),
      ...(compaction.enabled ? { compactionReserveTokens: compaction.reserveTokens } : {}),
      promptSections: promptSectionSnapshots(prompt.rows),
    },
    loadedResources: {
      skills: target.resources.skills.map((skill) => ({
        name: skill.name,
        description: skill.description,
        path: skill.baseDir,
      })),
      extensions: agent.extensions.map((extension) => ({ name: extension.name, path: "" })),
    },
    sessionId: target.sessionId,
    sessionFile: undefined,
    userMessages: messages.filter((message) => message.role === "user").length,
    assistantMessages: messages.filter((message) => message.role === "assistant").length,
    toolCalls: messages.reduce(
      (count, message) =>
        count +
        (Array.isArray(message.content)
          ? message.content.filter((block: { type?: string }) => block.type === "toolCall").length
          : 0),
      0,
    ),
    toolResults: messages.filter((message) => message.role === "toolResult").length,
    totalMessages: messages.length,
    tokens,
    cost,
  };
}
