import {
  applyForwardedCommandResultToSession,
  runtimeCommandFailure,
  type RuntimeClientCommand,
  type RuntimeCommand,
} from "./agent-runtime-transport.js";
import {
  navigationCreatedBranchSummary,
  resetCacheMissTracker,
  type CacheMissTrackerState,
} from "./cache-miss.js";
import { parsePiStateSnapshot, type PiStateSnapshot } from "./pi-events.js";
import { createLogger } from "./logger.js";
import {
  RuntimeCommandCoordinator,
  type RuntimeCommandExecutionContext,
} from "./runtime-command-coordinator.js";
import {
  readOptionalBoolean,
  readOptionalString,
  readShareSessionAction,
  readShareSessionRedactionPolicy,
} from "./session-command-parse.js";
import { lifecyclePhase, turnRunning } from "./session-lifecycle-state.js";
import { normalizeCommandError } from "./session-protocol.js";
import { shareSession } from "./session-share.js";
import { composeModelId, type SessionStateActiveSession } from "./session-state.js";
import { readSessionTreeFilterMode, serializeSessionTree } from "./session-tree.js";
import type { AgentBackend } from "./agent-backend.js";
import type { ThinkingLevel } from "./shared/thinking-levels.js";
import type { Session, ServerMessage } from "./types.js";
import type { SessionRuntimeTransactionPermit } from "./session-runtime-transaction.js";

const log = createLogger({ base: { component: "session_commands" } });

export interface CommandSessionState extends SessionStateActiveSession {
  session: Session;
  sdkBackend: AgentBackend;
  cacheMissTracker?: CacheMissTrackerState;
}

export interface SessionCommandCoordinatorDeps {
  getActiveSession: (key: string) => CommandSessionState | undefined;
  persistSessionNow: (key: string, session: Session) => void;
  broadcast: (key: string, message: ServerMessage) => void;
  applyPiStateSnapshot: (session: Session, state: PiStateSnapshot | null | undefined) => boolean;
  getContextWindowResolver: () => ((modelId: string) => number) | null;
  reloadRuntimeConfig?: () => void;
}

type CommandType = RuntimeCommand["type"];

/** The handler of one command type, given that type's parsed variant. */
type CommandHandler<T extends CommandType> = (
  backend: AgentBackend,
  cmd: Extract<RuntimeCommand, { type: T }>,
) => unknown | Promise<unknown>;

type CommandHandlers<T extends CommandType> = { readonly [K in T]: CommandHandler<K> };

/** `table`'s handler for `command`, bound to it; undefined when the table has none. */
function boundHandler(
  table: Partial<CommandHandlers<CommandType>>,
  command: RuntimeCommand,
): ((backend: AgentBackend) => unknown) | undefined {
  if (!Object.hasOwn(table, command.type)) return undefined;
  // A lookup by a union's tag loses the pairing between the tag and its variant; the table's
  // type keeps each handler on its own variant.
  const handler = table[command.type] as
    ((backend: AgentBackend, cmd: RuntimeCommand) => unknown) | undefined;
  return handler && ((backend) => handler(backend, command));
}

interface QueuedCompactCommand {
  message: RuntimeClientCommand;
  requestId?: string;
}

const IDLE_ONLY_COMMANDS = new Set(["compact", "navigate_tree", "reload"]);
function assertIdleForCommand(active: CommandSessionState, commandType: string): void {
  if (!IDLE_ONLY_COMMANDS.has(commandType)) {
    return;
  }

  if (lifecyclePhase(active.session).name !== "idle" || turnRunning(active)) {
    throw new Error(`${commandType} requires an idle session`);
  }
}

export class SessionCommandCoordinator {
  private readonly runtimeCommandCoordinator: RuntimeCommandCoordinator;
  private readonly queuedCompactCommands = new Map<string, QueuedCompactCommand[]>();

  constructor(private readonly deps: SessionCommandCoordinatorDeps) {
    this.runtimeCommandCoordinator = new RuntimeCommandCoordinator({
      runtimeName: "oppi runtime",
      isCommandSupported: (commandType) => this.isAllowedCommand(commandType),
      normalizeError: normalizeCommandError,
      broadcast: (key, message) => this.deps.broadcast(key, message),
      onCommandSuccess: (key, context) => this.handleForwardedCommandSuccess(key, context),
      preflightFailureMode: "throw",
    });
  }

  // `parseClientCommand` has checked each command's required fields (a server-authored one
  // passes the same check in `SessionManager.runCommand`); they are trimmed here, as the check
  // trimmed them. Optional fields arrive as sent, so they are still read tolerantly.
  private static readonly SERVER_LOGIC_HANDLERS: CommandHandlers<
    | "get_state"
    | "get_session_stats"
    | "get_prompt_section"
    | "set_model"
    | "run_card_action"
    | "set_thinking_level"
    | "reload"
    | "set_session_name"
  > = {
    get_state: (backend) => backend.getStateSnapshot(),
    get_session_stats: (backend) => backend.getSessionStats(),
    get_prompt_section: (backend, cmd) => backend.promptSection(cmd.key.trim()),

    set_model: async (backend, cmd) => {
      const model = composeModelId(cmd.provider.trim(), cmd.modelId.trim());
      const result = await backend.setModel(
        model,
        cmd.persist === true || cmd.sharing
          ? {
              ...(cmd.persist === true ? { persist: true } : {}),
              ...(cmd.sharing ? { sharing: cmd.sharing } : {}),
            }
          : undefined,
      );
      if (!result.success) {
        throw new Error(result.error);
      }
      return result;
    },

    run_card_action: (backend, cmd) => {
      if (!backend.runCardAction) throw new Error("This session's cards have no actions");
      return backend.runCardAction(cmd.entry, cmd.action.trim(), cmd.model?.trim());
    },

    set_thinking_level: async (backend, cmd) => {
      // The parser accepted the trimmed value as a thinking level.
      const level = cmd.level.trim() as ThinkingLevel;
      if (cmd.persist === true) {
        await backend.setThinkingLevel(level, { persist: true });
      } else {
        await backend.setThinkingLevel(level);
      }
      return { level };
    },

    reload: (backend) => backend.reloadResources(),

    set_session_name: (backend, cmd) => {
      const name = cmd.name.trim();
      backend.setSessionName(name);
      return { name };
    },
  };

  private static readonly SESSION_PASSTHROUGH_HANDLERS: CommandHandlers<
    | "get_messages"
    | "get_fork_messages"
    | "get_session_tree"
    | "navigate_tree"
    | "get_commands"
    | "share_session"
    | "compact"
  > = {
    get_messages: (session) => session.messages(),
    get_fork_messages: async (session) => ({ messages: await session.forkMessages() }),
    get_session_tree: async (session, cmd) => {
      const tree = session.branchTree ? await session.branchTree() : session.sessionTree?.();
      if (!tree) throw new Error("This session has no tree");
      return serializeSessionTree(tree, readSessionTreeFilterMode(cmd.filterMode));
    },
    navigate_tree: (session, cmd) =>
      session.navigateTree(cmd.targetId.trim(), {
        summarize: readOptionalBoolean(cmd.summarize),
        customInstructions: readOptionalString(cmd.customInstructions),
        replaceInstructions: readOptionalBoolean(cmd.replaceInstructions),
        label: readOptionalString(cmd.label),
      }),
    get_commands: (session) => session.commands(),
    share_session: (session, cmd) =>
      shareSession(
        session,
        {},
        {
          action: readShareSessionAction(cmd),
          redactionPolicy: readShareSessionRedactionPolicy(cmd),
        },
      ),

    compact: (session, cmd) => session.compact(readOptionalString(cmd.customInstructions)),
  };

  private static readonly ALLOWED_COMMANDS = new Set<string>([
    ...Object.keys(SessionCommandCoordinator.SERVER_LOGIC_HANDLERS),
    ...Object.keys(SessionCommandCoordinator.SESSION_PASSTHROUGH_HANDLERS),
  ]);

  isAllowedCommand(commandType: string): boolean {
    return SessionCommandCoordinator.ALLOWED_COMMANDS.has(commandType);
  }

  sendCommand(
    key: string,
    command: Record<string, unknown>,
    permit?: SessionRuntimeTransactionPermit,
    onPreflightAccepted?: () => void,
  ): void | Promise<unknown> {
    const active = this.deps.getActiveSession(key);
    if (!active) return;
    return this.routeSdkCommand(active.sdkBackend, command, permit, onPreflightAccepted);
  }

  async sendCommandAsync(key: string, command: RuntimeCommand): Promise<unknown> {
    const active = this.deps.getActiveSession(key);
    if (!active) {
      throw new Error("Session not active");
    }

    assertIdleForCommand(active, command.type);
    return this.executeCommand(active, command);
  }

  resumeQueuedCompactions(key: string): void {
    const queued = this.queuedCompactCommands.get(key);
    if (!queued) {
      return;
    }

    this.queuedCompactCommands.delete(key);
    void this.executeQueuedCompactions(key, queued);
  }

  cancelQueuedCompactions(key: string): void {
    const queued = this.queuedCompactCommands.get(key);
    if (!queued) {
      return;
    }

    this.queuedCompactCommands.delete(key);
    for (const pending of queued) {
      this.deps.broadcast(
        key,
        runtimeCommandFailure(
          "compact",
          pending.requestId,
          "Session ended before queued compact could run",
        ),
      );
    }
  }

  /** A compact waits for a running turn to settle; one sent during another compaction fails. */
  private shouldQueueCompact(active: CommandSessionState, commandType: string): boolean {
    const compactingOnly =
      active.sdkBackend.isCompacting && lifecyclePhase(active.session).name === "idle";
    return commandType === "compact" && turnRunning(active) && !compactingOnly;
  }

  private enqueueCompact(
    key: string,
    message: RuntimeClientCommand,
    requestId: string | undefined,
  ): void {
    const queued = this.queuedCompactCommands.get(key) ?? [];
    queued.push({ message, requestId });
    this.queuedCompactCommands.set(key, queued);
  }

  private async executeQueuedCompactions(
    key: string,
    queued: QueuedCompactCommand[],
  ): Promise<void> {
    for (const pending of queued) {
      const active = this.deps.getActiveSession(key);
      if (!active || active.session.status !== "ready") {
        this.deps.broadcast(
          key,
          runtimeCommandFailure(
            "compact",
            pending.requestId,
            "Session ended before queued compact could run",
          ),
        );
        continue;
      }

      await this.runtimeCommandCoordinator.forwardClientCommand(
        key,
        pending.message,
        pending.requestId,
        (command) => this.sendCommandAsync(key, command),
      );
    }
  }

  private async executeCommand(
    active: CommandSessionState,
    command: RuntimeCommand,
  ): Promise<unknown> {
    const type = command.type;
    if (type === "reload") {
      return active.sdkBackend.reloadResources(this.deps.reloadRuntimeConfig);
    }

    const backendHandler = boundHandler(SessionCommandCoordinator.SERVER_LOGIC_HANDLERS, command);
    if (backendHandler) {
      return backendHandler(active.sdkBackend);
    }

    const sessionHandler = boundHandler(
      SessionCommandCoordinator.SESSION_PASSTHROUGH_HANDLERS,
      command,
    );
    if (!sessionHandler) {
      throw new Error(`Unhandled SDK command: ${type}`);
    }

    const result = await sessionHandler(active.sdkBackend);
    if (
      type === "navigate_tree" &&
      active.cacheMissTracker &&
      navigationCreatedBranchSummary(result)
    ) {
      resetCacheMissTracker(active.cacheMissTracker);
    }
    return result;
  }

  async forwardClientCommand(
    key: string,
    message: RuntimeClientCommand,
    requestId: string | undefined,
    sendCommandAsync: (key: string, command: RuntimeCommand) => Promise<unknown>,
  ): Promise<void> {
    const active = this.deps.getActiveSession(key);
    if (!active) {
      throw new Error(`Session not active: ${key}`);
    }

    const commandType = message.type;
    if (this.shouldQueueCompact(active, commandType)) {
      this.enqueueCompact(key, message, requestId);
      return;
    }

    await this.runtimeCommandCoordinator.forwardClientCommand(key, message, requestId, (command) =>
      sendCommandAsync(key, command),
    );
  }

  private async handleForwardedCommandSuccess(
    key: string,
    context: RuntimeCommandExecutionContext,
  ): Promise<void> {
    const active = this.deps.getActiveSession(key);
    if (!active) {
      throw new Error(`Session not active: ${key}`);
    }

    const { commandType: cmdType, request, data: rpcData, executeCommand } = context;

    if (cmdType === "get_state") {
      const snapshot = parsePiStateSnapshot(rpcData);
      if (snapshot && this.deps.applyPiStateSnapshot(active.session, snapshot)) {
        this.deps.persistSessionNow(key, active.session);
        // Broadcast updated session so clients see model/thinking/name changes
        this.deps.broadcast(key, { type: "state", session: active.session });
      }
    }

    const resultApplication = applyForwardedCommandResultToSession({
      session: active.session,
      commandType: cmdType,
      request,
      data: rpcData,
      contextWindowResolver: this.deps.getContextWindowResolver(),
    });
    if (resultApplication.changed) {
      this.deps.persistSessionNow(key, active.session);
    }

    // Session-branching commands mutate pi session identity/file in-place.
    // Refresh state immediately so reconnect/resume uses the new branch.
    if (cmdType === "navigate_tree") {
      try {
        const refreshed = await executeCommand({ type: "get_state" });
        const snapshot = parsePiStateSnapshot(refreshed);
        if (snapshot && this.deps.applyPiStateSnapshot(active.session, snapshot)) {
          this.deps.persistSessionNow(key, active.session);
          this.deps.broadcast(key, { type: "state", session: active.session });
        }
      } catch (stateErr) {
        const message = stateErr instanceof Error ? stateErr.message : String(stateErr);
        log.warn("session_commands.state_refresh.failed", {
          sessionId: active.session.id,
          commandType: cmdType,
          error: message,
        });
      }
    }

    // Broadcast updated session state after model/thinking/name changes
    // so clients see the change immediately without waiting for next agent event
    if (resultApplication.shouldBroadcastState) {
      this.deps.broadcast(key, { type: "state", session: active.session });
    }
  }

  private routeSdkCommand(
    backend: AgentBackend,
    command: Record<string, unknown>,
    permit?: SessionRuntimeTransactionPermit,
    onPreflightAccepted?: () => void,
  ): void | Promise<unknown> {
    const type = command.type as string;
    switch (type) {
      case "prompt":
      case "steer":
      case "follow_up": {
        type PromptOptions = NonNullable<Parameters<AgentBackend["prompt"]>[1]>;
        const options: PromptOptions = {
          images: command.images as PromptOptions["images"],
          context: command.context as PromptOptions["context"],
          agentMessage: command.agentMessage as PromptOptions["agentMessage"],
          streamingBehavior:
            type === "steer"
              ? "steer"
              : type === "follow_up"
                ? "followUp"
                : (command.streamingBehavior as PromptOptions["streamingBehavior"]),
          clientTurnId: command.clientTurnId as string | undefined,
          sharing: command.sharing as PromptOptions["sharing"],
          queueDisplay: command.queueDisplay as PromptOptions["queueDisplay"],
          ...(onPreflightAccepted ? { onPreflightAccepted } : {}),
        };
        return permit
          ? backend.prompt(command.message as string, options, permit)
          : backend.prompt(command.message as string, options);
      }
      case "abort":
        return backend.abort();
      default:
        log.warn("session_commands.unhandled_fire_and_forget_command", {
          commandType: type,
        });
    }
  }
}
