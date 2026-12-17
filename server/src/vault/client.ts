import { createConnection, type Socket } from "node:net";
import { resolve as resolvePath } from "node:path";
import type { AuthInteraction, AuthType, Credential } from "@earendil-works/pi-ai";
import type { VaultPendingApprovalSummary } from "./approvals.js";
import type { VaultBrokerKeyInfo } from "./approvers.js";
import { VaultError, VaultUnavailableError } from "./errors.js";
import type { VaultPaths } from "./paths.js";
import { peerUidOfSocket, verifyVaultSocketPath } from "./peer-credentials.js";
import type {
  VaultApproveResult,
  VaultBrokerStatus,
  VaultMigrationState,
  VaultControlRequest,
  VaultControlResponse,
  VaultCredentialSummary,
  VaultEnrollCandidateResult,
  VaultPendingCreationResult,
  VaultSignInClientFrame,
  VaultSignInRequest,
  VaultSignInResult,
  VaultSignInServerFrame,
  VaultWriteGateResult,
} from "./types.js";

const MAX_RESPONSE_BYTES = 16 * 1024 * 1024;
const SIGN_IN_CANCEL_GRACE_MS = 2_500;

export interface VaultSignInOptions {
  providerId: string;
  method: AuthType;
  interaction: AuthInteraction;
  deviceId?: string;
  agentName?: string;
  timeoutMs?: number;
}

export interface VaultBrokerClientOptions {
  socketPath: string;
  paths?: VaultPaths;
  /** Role user uid the server requires of the broker socket peer (LOCAL_PEERCRED). */
  expectedPeerUid?: number;
  testMode?: boolean;
  timeoutMs?: number;
}

export class VaultBrokerClient {
  private readonly timeoutMs: number;

  constructor(private readonly options: VaultBrokerClientOptions) {
    this.timeoutMs = options.timeoutMs ?? 10_000;
  }

  private async connectSocket(): Promise<Socket> {
    const { paths, expectedPeerUid, socketPath } = this.options;
    if (paths?.mode === "production" && expectedPeerUid === undefined) {
      throw new VaultUnavailableError(
        "Credential vault unavailable: expected broker peer uid is unknown",
      );
    }
    const resolvedSocketPath = resolvePath(socketPath);
    const requirePeerCheck = paths?.mode === "production" || expectedPeerUid !== undefined;
    if (requirePeerCheck && expectedPeerUid !== undefined) {
      const pathCheck = verifyVaultSocketPath(paths, resolvedSocketPath, expectedPeerUid);
      if (!pathCheck.trusted) {
        if (pathCheck.missing) {
          throw new VaultUnavailableError();
        }
        throw new VaultError(
          "forbidden",
          `Vault broker socket ownership check failed: ${pathCheck.reason}`,
        );
      }
    }
    return new Promise((resolve, reject) => {
      const socket = createConnection(resolvedSocketPath);
      const timer = setTimeout(() => {
        socket.destroy();
        reject(new VaultUnavailableError());
      }, this.timeoutMs);
      timer.unref();
      socket.once("connect", () => {
        clearTimeout(timer);
        if (!requirePeerCheck) {
          resolve(socket);
          return;
        }
        void peerUidOfSocket(socket, paths, {
          testMode: this.options.testMode === true,
        })
          .then((uid) => {
            // The path ownership chain was verified before connect (Node has no getpeereid);
            // a wrong peer uid still fails closed where the runtime can read it (Bun, tests).
            if (uid !== undefined && uid !== expectedPeerUid) {
              socket.destroy();
              reject(
                new VaultError("forbidden", "Vault broker peer uid does not match the role user"),
              );
              return;
            }
            resolve(socket);
          })
          .catch((error: unknown) => {
            socket.destroy();
            reject(
              new VaultError(
                "forbidden",
                error instanceof Error ? error.message : "Could not verify vault broker peer",
              ),
            );
          });
      });
      socket.once("error", () => {
        clearTimeout(timer);
        reject(new VaultUnavailableError());
      });
    });
  }

  async request<T>(request: VaultControlRequest): Promise<T> {
    let socket: Socket;
    try {
      socket = await this.connectSocket();
    } catch (error) {
      if (error instanceof VaultError) throw error;
      throw new VaultUnavailableError();
    }
    return new Promise<T>((resolve, reject) => {
      let buffer = "";
      let settled = false;
      const fail = (error: Error): void => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        socket.destroy();
        reject(error);
      };
      const timer = setTimeout(() => fail(new VaultUnavailableError()), this.timeoutMs);
      timer.unref();
      socket.setEncoding("utf8");
      socket.on("data", (chunk: string) => {
        buffer += chunk;
        if (Buffer.byteLength(buffer) > MAX_RESPONSE_BYTES) {
          fail(new VaultError("refused", "Vault broker response is too large"));
          return;
        }
        const newline = buffer.indexOf("\n");
        if (newline < 0) return;
        const line = buffer.slice(0, newline);
        try {
          const response = JSON.parse(line) as VaultControlResponse;
          if (!response.ok) {
            clearTimeout(timer);
            settled = true;
            socket.end();
            reject(new VaultError(response.code, response.error));
            return;
          }
          clearTimeout(timer);
          settled = true;
          socket.end();
          resolve(response.result as T);
        } catch {
          fail(new VaultError("unavailable", "Vault broker answered an invalid response"));
        }
      });
      socket.once("error", () => fail(new VaultUnavailableError()));
      socket.once("close", () => {
        if (!settled) fail(new VaultUnavailableError());
      });
      socket.write(`${JSON.stringify(request)}\n`);
    });
  }

  async health(): Promise<boolean> {
    try {
      await this.request<{ ok: true }>({ op: "health" });
      return true;
    } catch {
      return false;
    }
  }

  async brokerKey(): Promise<VaultBrokerKeyInfo> {
    return this.request<VaultBrokerKeyInfo>({ op: "brokerKey" });
  }

  async enrollCandidate(publicKeyX963: string, label: string): Promise<VaultEnrollCandidateResult> {
    return this.request<VaultEnrollCandidateResult>({
      op: "enrollCandidate",
      publicKeyX963,
      label,
    });
  }

  async approvals(): Promise<VaultPendingApprovalSummary[]> {
    return this.request<VaultPendingApprovalSummary[]>({ op: "approvals" });
  }

  async requestRouteApproval(waitingKey: string): Promise<VaultPendingCreationResult> {
    return this.request<VaultPendingCreationResult>({
      op: "requestRouteApproval",
      waitingKey,
    });
  }

  async sealedPut(input: {
    providerId: string;
    enc: string;
    ct: string;
  }): Promise<VaultPendingCreationResult> {
    return this.request<VaultPendingCreationResult>({
      op: "sealedPut",
      providerId: input.providerId,
      enc: input.enc,
      ct: input.ct,
    });
  }

  async approve(input: {
    id: string;
    approverId: string;
    signature: string;
  }): Promise<VaultApproveResult> {
    return this.request<VaultApproveResult>({
      op: "approve",
      id: input.id,
      approverId: input.approverId,
      signature: input.signature,
    });
  }

  async removeRoute(filter: {
    providerId?: string;
    origin?: string;
    pathPrefix?: string;
  }): Promise<{ removed: number }> {
    return this.request<{ removed: number }>({
      op: "removeRoute",
      ...(filter.providerId ? { providerId: filter.providerId } : {}),
      ...(filter.origin ? { origin: filter.origin } : {}),
      ...(filter.pathPrefix ? { pathPrefix: filter.pathPrefix } : {}),
    });
  }

  async put(providerId: string, credential: Credential): Promise<VaultWriteGateResult> {
    return this.request<VaultWriteGateResult>({ op: "put", providerId, credential });
  }

  async delete(providerId: string): Promise<VaultWriteGateResult> {
    return this.request<VaultWriteGateResult>({ op: "delete", providerId });
  }

  async list(): Promise<VaultCredentialSummary[]> {
    return this.request<VaultCredentialSummary[]>({ op: "list" });
  }

  async ensureFresh(providerId: string, minValidityMs = 0): Promise<Credential | undefined> {
    const result = await this.request<{ credential: Credential | null }>({
      op: "ensureFresh",
      providerId,
      minValidityMs,
    });
    return result.credential ?? undefined;
  }

  async status(): Promise<VaultBrokerStatus> {
    return this.request<VaultBrokerStatus>({ op: "status" });
  }

  async migrationState(): Promise<VaultMigrationState> {
    return this.request<VaultMigrationState>({ op: "migrationState" });
  }

  /** Store a credential the migration took from auth.json, journaled by the entry's hash. */
  async migrationPut(
    providerId: string,
    credential: Credential,
    sourceHash: string,
  ): Promise<VaultWriteGateResult> {
    return this.request<VaultWriteGateResult>({
      op: "migrationPut",
      providerId,
      credential,
      sourceHash,
    });
  }

  async completeMigration(): Promise<void> {
    await this.request<{ completed: true }>({ op: "migrationComplete" });
  }

  /**
   * Run an interactive sign-in flow inside the broker over the control socket. Streams events and
   * prompts to `options.interaction`, sends answers back, and returns only `{ providerId, type }`.
   */
  async signIn(options: VaultSignInOptions): Promise<VaultSignInResult> {
    const signal = options.interaction.signal;
    if (signal?.aborted) {
      throw new VaultError("cancelled", "Login cancelled");
    }
    let socket: Socket;
    try {
      socket = await this.connectSocket();
    } catch (error) {
      if (error instanceof VaultError) throw error;
      throw new VaultUnavailableError();
    }
    if (signal?.aborted) {
      socket.destroy();
      throw new VaultError("cancelled", "Login cancelled");
    }

    return new Promise<VaultSignInResult>((resolve, reject) => {
      let buffer = "";
      let settled = false;
      let clientCancelled = false;
      let cancelGraceTimer: NodeJS.Timeout | undefined;
      const promptControllers = new Map<string, AbortController>();

      const writeClientFrame = (frame: VaultSignInClientFrame): void => {
        if (settled || socket.destroyed || !socket.writable) return;
        try {
          socket.write(`${JSON.stringify(frame)}\n`);
        } catch {
          /* socket closed concurrently */
        }
      };

      const abortAllPrompts = (message: string): void => {
        for (const [id, controller] of promptControllers) {
          promptControllers.delete(id);
          controller.abort(new Error(message));
        }
      };

      const cleanup = (): void => {
        if (cancelGraceTimer) {
          clearTimeout(cancelGraceTimer);
          cancelGraceTimer = undefined;
        }
        signal?.removeEventListener("abort", onSignalAbort);
        abortAllPrompts("Sign-in ended");
      };

      const finishOk = (result: VaultSignInResult): void => {
        if (settled) return;
        settled = true;
        cleanup();
        socket.end();
        resolve(result);
      };

      const finishErr = (error: Error): void => {
        if (settled) return;
        settled = true;
        cleanup();
        socket.destroy();
        reject(error);
      };

      const onSignalAbort = (): void => {
        if (settled || clientCancelled) return;
        clientCancelled = true;
        abortAllPrompts("Login cancelled");
        writeClientFrame({ type: "cancel", reason: "Login cancelled" });
        cancelGraceTimer = setTimeout(() => {
          finishErr(new VaultError("cancelled", "Login cancelled"));
        }, SIGN_IN_CANCEL_GRACE_MS);
        cancelGraceTimer.unref();
      };

      signal?.addEventListener("abort", onSignalAbort, { once: true });

      const handleLine = (line: string): void => {
        if (settled || !line.trim()) return;
        let frame: VaultSignInServerFrame;
        try {
          frame = JSON.parse(line) as VaultSignInServerFrame;
        } catch {
          finishErr(new VaultError("unavailable", "Vault broker answered an invalid response"));
          return;
        }
        if (typeof frame !== "object" || frame === null || Array.isArray(frame)) {
          finishErr(new VaultError("unavailable", "Vault broker answered an invalid response"));
          return;
        }
        if ("ok" in frame) {
          if (!frame.ok) {
            finishErr(new VaultError(frame.code, frame.error));
            return;
          }
          const result = frame.result as Partial<VaultSignInResult> | undefined;
          if (
            typeof result?.providerId !== "string" ||
            (result.type !== "oauth" && result.type !== "api_key")
          ) {
            finishErr(new VaultError("unavailable", "Vault broker answered an invalid response"));
            return;
          }
          finishOk({
            providerId: result.providerId,
            type: result.type,
            ...(typeof result.pendingApproval === "string"
              ? { pendingApproval: result.pendingApproval }
              : {}),
          });
          return;
        }
        if (frame.type === "event") {
          try {
            options.interaction.notify(frame.event);
          } catch (error) {
            const message = error instanceof Error ? error.message : String(error);
            writeClientFrame({ type: "cancel", reason: message });
            finishErr(new VaultError("failed", message));
          }
          return;
        }
        if (frame.type === "prompt") {
          const promptController = new AbortController();
          promptControllers.set(frame.id, promptController);
          const promptSignal = signal
            ? AbortSignal.any([signal, promptController.signal])
            : promptController.signal;
          let promptPromise: Promise<string>;
          try {
            promptPromise = Promise.resolve(
              options.interaction.prompt({ ...frame.prompt, signal: promptSignal }),
            );
          } catch (error) {
            promptPromise = Promise.reject(
              error instanceof Error ? error : new Error(String(error)),
            );
          }
          promptPromise.then(
            (value) => {
              promptControllers.delete(frame.id);
              if (settled || promptController.signal.aborted || signal?.aborted) return;
              writeClientFrame({
                type: "prompt_response",
                id: frame.id,
                value: String(value),
              });
            },
            (error: unknown) => {
              promptControllers.delete(frame.id);
              if (settled || promptController.signal.aborted || signal?.aborted) return;
              writeClientFrame({
                type: "prompt_error",
                id: frame.id,
                error: error instanceof Error ? error.message : String(error),
              });
            },
          );
          return;
        }
        if (frame.type === "prompt_cancel") {
          const controller = promptControllers.get(frame.id);
          if (controller) {
            promptControllers.delete(frame.id);
            controller.abort(new Error("Authentication prompt cancelled"));
          }
          return;
        }
        finishErr(new VaultError("unavailable", "Vault broker answered an invalid response"));
      };

      socket.setEncoding("utf8");
      socket.on("data", (chunk: string) => {
        if (settled) return;
        buffer += chunk;
        if (Buffer.byteLength(buffer) > MAX_RESPONSE_BYTES) {
          finishErr(new VaultError("refused", "Vault broker response is too large"));
          return;
        }
        while (!settled) {
          const newline = buffer.indexOf("\n");
          if (newline < 0) break;
          const line = buffer.slice(0, newline);
          buffer = buffer.slice(newline + 1);
          handleLine(line);
        }
      });
      socket.once("error", () => {
        if (!settled) {
          finishErr(
            clientCancelled
              ? new VaultError("cancelled", "Login cancelled")
              : new VaultUnavailableError(),
          );
        }
      });
      socket.once("close", () => {
        if (!settled) {
          finishErr(
            clientCancelled
              ? new VaultError("cancelled", "Login cancelled")
              : new VaultUnavailableError(),
          );
        }
      });

      const request: VaultSignInRequest = {
        op: "signIn",
        providerId: options.providerId,
        method: options.method,
        ...(options.deviceId ? { deviceId: options.deviceId } : {}),
        ...(options.agentName ? { agentName: options.agentName } : {}),
        ...(options.timeoutMs !== undefined ? { timeoutMs: options.timeoutMs } : {}),
      };
      socket.write(`${JSON.stringify(request)}\n`);
    });
  }
}
