import { describeAgentConfigurationFailure } from "./agent-launch-errors.js";
import {
  AgentLaunchService,
  defaultSessionEngine,
  type AgentDefinition,
} from "./agent-launch-service.js";
import { ScheduleDispatchError } from "./schedule-run-metrics.js";
import type {
  AgentScheduleDispatchHooks,
  ExistingSessionDispatchInput,
  NewSessionDispatchInput,
} from "./agent-schedules.js";
import type { AppEventEmitter } from "./app-event-stream.js";
import type { Storage } from "./storage.js";
import type { AiSharing } from "./shared/types/protocol.js";
import type { ChatAttachmentRef, Session, Workspace } from "./types.js";

export interface AgentScheduleDispatchDeps {
  storage: Pick<
    Storage,
    | "claimSessionLaunchRecovery"
    | "createSession"
    | "deleteSession"
    | "findSessionByLaunchIdempotencyKey"
    | "getDataDir"
    | "getAgentScheduleStore"
    | "getAgentDefinitionStore"
    | "getSession"
    | "getWorkspace"
    | "saveSession"
  >;
  sessions: {
    durableSessionsAvailable(): boolean;
    startSession(sessionId: string, workspace?: Workspace): Promise<Session>;
    sendPrompt(
      sessionId: string,
      message: string,
      opts?: {
        attachments?: ChatAttachmentRef[];
        streamingBehavior?: "steer" | "followUp";
        requestId?: string;
        sharing?: AiSharing;
      },
    ): Promise<unknown>;
  };
  ensureSessionContextWindow: (session: Session) => Session;
  appEvents?: Pick<AppEventEmitter, "emitSessionCreated" | "emitSessionSummary">;
}

export function createAgentScheduleDispatchHooks(
  deps: AgentScheduleDispatchDeps,
  leaseOwner: string,
  /** What the device of the person who tapped Run Now allowed; a due run has none. */
  sharing?: AiSharing,
): AgentScheduleDispatchHooks {
  return {
    launchNewSession: (input) => launchNewSession(deps, leaseOwner, input, sharing),
    sendExistingSessionInput: (input) => sendExistingSessionInput(deps, input, sharing),
  };
}

async function launchNewSession(
  deps: AgentScheduleDispatchDeps,
  leaseOwner: string,
  input: NewSessionDispatchInput,
  sharing: AiSharing | undefined,
): Promise<unknown> {
  const workspace = deps.storage.getWorkspace(input.action.workspaceId);
  if (!workspace) throw new ScheduleDispatchError("other", "Workspace not found");

  const launchService = new AgentLaunchService({
    storage: deps.storage,
    sessions: deps.sessions,
    ensureSessionContextWindow: deps.ensureSessionContextWindow,
  });
  const scheduledAgent = resolveScheduledAgent(deps, input);
  // The Agent's required engine, else the action's, else the server's default at this run. A
  // durable-only Agent launches durable, and session start refuses it while Durable Sessions is off.
  const namedEngine = scheduledAgent.agent.launchConstraints?.requiredEngine ?? input.action.engine;
  const result = await launchService.launch({
    agent: scheduledAgent.agent,
    ...(scheduledAgent.agentId ? { agentId: scheduledAgent.agentId } : {}),
    ...(scheduledAgent.agentVersion ? { agentVersion: scheduledAgent.agentVersion } : {}),
    target: {
      workspace,
      ...(input.action.worktreeId ? { worktreeId: input.action.worktreeId } : {}),
    },
    prompt: input.action.prompt,
    ...(sharing ? { sharing } : {}),
    idempotencyKey: input.run.idempotencyKey,
    leaseOwner,
    source: "schedule",
    ...(scheduledAgent.agent.sessionDefaults?.model ? { modelPolicy: "required" as const } : {}),
    schedule: {
      scheduleId: input.schedule.id,
      runId: input.run.id,
      slotKey: input.run.slotKey,
    },
    sessionName: input.action.name,
    // A durable session resolves the saved Agent when it first attaches (`resolveDurableAgent`).
    engine: namedEngine ?? defaultSessionEngine(deps.sessions.durableSessionsAvailable()),
    engineDefaulted: namedEngine === undefined,
  });
  if (result.kind === "launch_delivery_unknown") {
    throw new ScheduleDispatchError("other", "launch_delivery_unknown");
  }
  if (result.kind === "launch_in_progress") {
    throw new ScheduleDispatchError("launch_in_progress");
  }
  if (
    result.promptDispatch !== "delivered" &&
    (input.action.prompt.trim().length > 0 || result.failure)
  ) {
    // A pre-start configuration failure may discard an unannounced shell. Do
    // not publish an app-event row or return a dangling session ID.
    if (!result.discarded) deps.appEvents?.emitSessionCreated(result.session);
    throw new ScheduleDispatchError(
      "other",
      result.failure
        ? describeAgentConfigurationFailure(result.failure)
        : (result.session.launch?.promptError ?? "prompt_not_sent"),
    );
  }
  deps.appEvents?.emitSessionCreated(result.createdSession);
  if (result.summarySession) deps.appEvents?.emitSessionSummary(result.summarySession);
  return {
    sessionId: result.session.id,
    promptDispatch: result.promptDispatch,
    existing: result.kind === "existing",
  };
}

function resolveScheduledAgent(
  deps: AgentScheduleDispatchDeps,
  input: NewSessionDispatchInput,
): { agent: AgentDefinition; agentId?: string; agentVersion?: number } {
  if (!input.action.agentId) {
    return {
      agent: {
        name: input.action.name?.trim() || `Schedule ${input.schedule.id}`,
        sessionDefaults: {
          ...(input.action.model ? { model: input.action.model } : {}),
          ...(input.action.thinkingLevel ? { thinkingLevel: input.action.thinkingLevel } : {}),
        },
      },
    };
  }

  const agent = deps.storage.getAgentDefinitionStore().resolveAgent(input.action.agentId);
  if (!agent || agent.status === "archived") throw new Error("Agent not found");
  return {
    agent: {
      ...agent.definition,
      sessionDefaults: {
        ...(agent.definition.sessionDefaults ?? {}),
        ...(input.action.model ? { model: input.action.model } : {}),
        ...(input.action.thinkingLevel ? { thinkingLevel: input.action.thinkingLevel } : {}),
      },
    },
    agentId: agent.id,
    agentVersion: agent.version,
  };
}

async function sendExistingSessionInput(
  deps: AgentScheduleDispatchDeps,
  input: ExistingSessionDispatchInput,
  sharing: AiSharing | undefined,
): Promise<unknown> {
  const session = deps.storage.getSession(input.action.sessionId);
  if (!session) throw new Error("Session not found");
  if (session.workspaceId !== input.action.workspaceId) {
    throw new Error("Session does not belong to schedule workspace");
  }
  // Delivery "Auto" (no streamingBehavior) is a follow-up: sendPrompt runs it as
  // a plain prompt when the session is idle and queues it after the current turn
  // when busy. The busy check happens inside serialized admission, so a turn that
  // starts between the schedule firing and the send cannot fail the run.
  await deps.sessions.sendPrompt(input.action.sessionId, input.action.prompt, {
    requestId: input.run.idempotencyKey,
    streamingBehavior: input.action.streamingBehavior ?? "followUp",
    ...(sharing ? { sharing } : {}),
  });
  return { sessionId: input.action.sessionId, promptDispatch: "delivered" };
}
