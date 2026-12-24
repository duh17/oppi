import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import type { ModelRegistry } from "@earendil-works/pi-coding-agent";
import {
  AgentDoc,
  type AgentState,
  type Conversation,
  type Harness,
} from "@earendil-works/pi-durable";
import {
  modelCandidatesFromRegistry,
  modelUnavailableMessage,
  resolveModelRequest,
} from "./model-resolution.js";
import { type ThinkingLevel } from "./shared/thinking-levels.js";

/**
 * Model and thinking choice of one conversation, persisted through `configure()`.
 * `SessionHost.models` keeps one per open conversation.
 */
export class DurableModels {
  constructor(
    private readonly harness: Harness,
    private readonly conversation: Conversation,
    private readonly registry: ModelRegistry,
  ) {}

  /** The committed choice, not an attachment's view of it. */
  async current(): Promise<Pick<AgentState, "model" | "thinkingLevel">> {
    const agent = await this.harness.snapshot(AgentDoc, this.conversation.id, BACKGROUND_CONTEXT);
    return { model: agent?.model, thinkingLevel: agent?.thinkingLevel };
  }

  available(): ReturnType<ModelRegistry["getAvailable"]> {
    return this.registry.getAvailable();
  }

  /**
   * Select `provider/modelId` (or a unique id) from the picker catalog Pi's enabledModels scope,
   * which is the one `SdkBackend.setModel` uses; `error` when no catalog model matches.
   */
  async select(
    modelId: string,
    enabledModels?: readonly string[],
  ): Promise<
    { provider: string; id: string; name: string; thinkingLevel?: string } | { error: string }
  > {
    const candidates = modelCandidatesFromRegistry(this.registry, enabledModels);
    const model = resolveModelRequest(modelId, candidates)?.candidate.model;
    if (!model) return { error: modelUnavailableMessage(modelId, candidates) };
    await this.conversation.configure(
      { model: { provider: model.provider, modelId: model.id } },
      BACKGROUND_CONTEXT,
    );
    const { thinkingLevel } = await this.current();
    return { provider: model.provider, id: model.id, name: model.name, thinkingLevel };
  }

  async selectThinking(level: ThinkingLevel): Promise<void> {
    await this.conversation.configure({ thinkingLevel: level }, BACKGROUND_CONTEXT);
  }
}
