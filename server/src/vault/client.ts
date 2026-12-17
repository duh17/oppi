import { createConnection, type Socket } from "node:net";
import type { Credential } from "@earendil-works/pi-ai";
import { VaultError, VaultUnavailableError } from "./errors.js";
import type { VaultPaths } from "./paths.js";
import { peerUidOfSocket } from "./peer-credentials.js";
import type {
  VaultBrokerStatus,
  VaultMigrationState,
  VaultControlRequest,
  VaultControlResponse,
  VaultCredentialSummary,
} from "./types.js";

const MAX_RESPONSE_BYTES = 16 * 1024 * 1024;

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
    if (this.options.paths?.mode === "production" && this.options.expectedPeerUid === undefined) {
      throw new VaultUnavailableError(
        "Credential vault unavailable: expected broker peer uid is unknown",
      );
    }
    return new Promise((resolve, reject) => {
      const socket = createConnection(this.options.socketPath);
      const timer = setTimeout(() => {
        socket.destroy();
        reject(new VaultUnavailableError());
      }, this.timeoutMs);
      timer.unref();
      socket.once("connect", () => {
        clearTimeout(timer);
        void peerUidOfSocket(socket, this.options.paths, {
          testMode: this.options.testMode === true,
        })
          .then((uid) => {
            const requirePeerCheck =
              this.options.paths?.mode === "production" ||
              this.options.expectedPeerUid !== undefined;
            if (requirePeerCheck && (uid === undefined || uid !== this.options.expectedPeerUid)) {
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

  async put(providerId: string, credential: Credential): Promise<void> {
    await this.request<{ stored: true }>({ op: "put", providerId, credential });
  }

  async delete(providerId: string): Promise<void> {
    await this.request<{ deleted: true }>({ op: "delete", providerId });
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
  ): Promise<void> {
    await this.request<{ stored: true }>({
      op: "migrationPut",
      providerId,
      credential,
      sourceHash,
    });
  }

  async completeMigration(): Promise<void> {
    await this.request<{ completed: true }>({ op: "migrationComplete" });
  }
}
