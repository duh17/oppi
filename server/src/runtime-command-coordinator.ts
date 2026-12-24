import {
  runtimeCommandFailure,
  runtimeCommandSuccess,
  unsupportedRuntimeCommandError,
  type RuntimeClientCommand,
  type RuntimeCommand,
} from "./agent-runtime-transport.js";
import { AiSharingRequiredError } from "./shared/ai-sharing.js";
import type { ServerMessage } from "./types.js";

export interface RuntimeCommandExecutionContext {
  commandType: string;
  request: RuntimeClientCommand;
  data: unknown;
  executeCommand: (command: RuntimeCommand) => Promise<unknown>;
}

export interface RuntimeCommandCoordinatorDeps {
  runtimeName: string;
  isCommandSupported: (commandType: string) => boolean;
  unsupportedReason?: (commandType: string) => string | undefined;
  normalizeError: (commandType: string, rawError: string) => string;
  broadcast: (sessionId: string, message: ServerMessage) => void;
  onCommandSuccess?: (
    sessionId: string,
    context: RuntimeCommandExecutionContext,
  ) => void | Promise<void>;
  /**
   * Managed runtime historically throws preflight errors so direct HTTP/test
   * callers can handle them. Mirror runtime reports them as command_result
   * frames because the bridge owns command completion.
   */
  preflightFailureMode?: "throw" | "broadcast";
}

export class RuntimeCommandCoordinator {
  constructor(private readonly deps: RuntimeCommandCoordinatorDeps) {}

  async forwardClientCommand(
    sessionId: string,
    message: RuntimeClientCommand,
    requestId: string | undefined,
    executeCommand: (command: RuntimeCommand) => Promise<unknown>,
  ): Promise<void> {
    const commandType = message.type;

    try {
      if (!this.deps.isCommandSupported(commandType)) {
        throw unsupportedRuntimeCommandError(
          this.deps.runtimeName,
          commandType,
          this.deps.unsupportedReason?.(commandType),
        );
      }
    } catch (error) {
      if (this.deps.preflightFailureMode === "throw") {
        throw error;
      }
      this.broadcastFailure(sessionId, commandType, requestId, error);
      return;
    }

    try {
      const data = await executeCommand(message);
      const context: RuntimeCommandExecutionContext = {
        commandType,
        request: message,
        data,
        executeCommand,
      };
      await this.deps.onCommandSuccess?.(sessionId, context);
      this.deps.broadcast(sessionId, runtimeCommandSuccess(commandType, requestId, context.data));
    } catch (error) {
      this.broadcastFailure(sessionId, commandType, requestId, error);
    }
  }

  private broadcastFailure(
    sessionId: string,
    commandType: string,
    requestId: string | undefined,
    error: unknown,
  ): void {
    const rawError = error instanceof Error ? error.message : String(error);
    const sharing = error instanceof AiSharingRequiredError ? error : undefined;
    this.deps.broadcast(
      sessionId,
      runtimeCommandFailure(
        commandType,
        requestId,
        sharing ? rawError : this.deps.normalizeError(commandType, rawError),
        sharing?.code,
        sharing?.required,
      ),
    );
  }
}
