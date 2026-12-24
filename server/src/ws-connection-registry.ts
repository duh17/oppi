/**
 * Every WebSocket the server holds open: the set it counts and closes on shutdown, the principal
 * each authenticated socket was admitted with, which devices are present, and each socket's
 * access deadline. `server.ts` wires the streams to it; nothing here speaks a stream's protocol.
 */

import { WebSocket } from "ws";
import type { AuthGateRequest } from "./auth-module.js";
import type { RequestPrincipal } from "./request-principal.js";
import {
  WS_CLOSE_AUTH_EXPIRED,
  WS_CLOSE_REASON_AUTH_EXPIRED,
} from "./shared/storage/device-auth.js";
import {
  SocketAccessDeadlines,
  type RenewStreamAccess,
  type SocketAccessDeadlinesDeps,
} from "./stream-auth-renewal.js";

/** How soon a socket kept past its token for a Live Voice call closes after the call ends. */
const LIVE_VOICE_EXPIRY_RECHECK_MS = 5_000;

export interface WsConnectionRegistryDeps extends Pick<
  SocketAccessDeadlinesDeps,
  "validateAccessToken" | "gate" | "metrics"
> {
  /** A device became present or stopped being present. */
  presenceChanged: (deviceId: string) => void;
  /** The device's last presence socket closed; `heardAt` is when it last heard from the app. */
  deviceLeft: (deviceId: string, leave: { heardAt: number; dropped: boolean }) => void;
  /** The dictation stream on a socket, which finishes a recording take past the deadline. */
  dictation: {
    isRecording: (ws: WebSocket) => boolean;
    markAuthExpired: (ws: WebSocket) => void;
    /** A renewal moved the socket's deadline; new takes are checked against it. */
    extendAccess: (ws: WebSocket, expiresAt: number) => void;
  };
  /**
   * The socket is the live controller of a Live Voice call. Like a recording dictation socket,
   * it closes when the call ends instead (a reconnect would restart the call's voice backend),
   * and it cannot start or attach another call. Revoking the device or rotating owner
   * credentials still closes it at once.
   */
  holdsLiveVoiceCall: (ws: WebSocket) => boolean;
}

export class WsConnectionRegistry {
  /** Every open socket, for lifecycle and resource accounting. */
  private readonly connections = new Set<WebSocket>();
  private readonly principals = new Map<WebSocket, RequestPrincipal>();
  /** Paired device behind each open app-event or focused session stream: its push presence. */
  private readonly presenceSocketDevices = new Map<WebSocket, string>();
  /** When each present device last sent a frame (message or pong) on any presence socket. */
  private readonly presenceHeardAt = new Map<string, number>();
  private readonly access: SocketAccessDeadlines;
  /** Answer a stream's `auth_renew` frame against the socket's deadline. */
  readonly renewAccess: RenewStreamAccess;

  constructor(private readonly deps: WsConnectionRegistryDeps) {
    this.access = new SocketAccessDeadlines({
      principals: this.principals,
      validateAccessToken: deps.validateAccessToken,
      gate: deps.gate,
      expire: (ws) => this.closeForAccessExpiry(ws),
      extended: (ws, expiresAt) => deps.dictation.extendAccess(ws, expiresAt),
      metrics: deps.metrics,
    });
    this.renewAccess = (ws, token, stream) => this.access.renew(ws, token, stream);
  }

  get count(): number {
    return this.connections.size;
  }

  track(ws: WebSocket): void {
    this.connections.add(ws);
  }

  untrack(ws: WebSocket): void {
    this.connections.delete(ws);
  }

  closeActive(code: number, reason: string): void {
    for (const ws of this.connections) {
      if (ws.readyState === WebSocket.OPEN || ws.readyState === WebSocket.CLOSING) {
        ws.close(code, reason);
      }
    }
  }

  /**
   * Record an authenticated socket's principal and arm its access deadline. `gateRequest` is what
   * `auth.module` admitted a network socket with; the owner Unix socket skips the gate.
   */
  admit(ws: WebSocket, principal: RequestPrincipal, gateRequest?: AuthGateRequest): void {
    this.principals.set(ws, principal);
    ws.on("close", (code) => {
      this.access.forget(ws);
      this.principals.delete(ws);
      this.forgetPresence(ws, code);
    });
    this.access.track(ws, gateRequest);
  }

  principalOf(ws: WebSocket): RequestPrincipal | undefined {
    return this.principals.get(ws);
  }

  /** Stop every deadline timer, so none keeps a stopped server alive. */
  clearAccessDeadlines(): void {
    this.access.clear();
  }

  /**
   * A device holding an app-event or focused session stream sees state changes itself, so
   * Needs you pushes and the Live Activity skip it. Owner (local socket) streams belong to no
   * device and never silence anyone's pushes.
   */
  notePresence(ws: WebSocket): void {
    const principal = this.principals.get(ws);
    if (principal?.kind !== "device") return;
    const wasPresent = this.isDevicePresent(principal.deviceId);
    const deviceId = principal.deviceId;
    if (!this.presenceSocketDevices.has(ws)) {
      const heard = (): void => {
        this.presenceHeardAt.set(deviceId, Date.now());
      };
      heard();
      ws.on("ping", heard);
      ws.on("pong", heard);
      ws.on("message", heard);
    }
    this.presenceSocketDevices.set(ws, principal.deviceId);
    if (!wasPresent) this.deps.presenceChanged(principal.deviceId);
  }

  isDevicePresent(deviceId: string): boolean {
    for (const presentDeviceId of this.presenceSocketDevices.values()) {
      if (presentDeviceId === deviceId) return true;
    }
    return false;
  }

  closeDevice(deviceId: string): void {
    for (const [ws, principal] of this.principals) {
      if (principal.kind === "device" && principal.deviceId === deviceId) {
        ws.close(1008, "Device revoked");
      }
    }
  }

  closeAllDevices(): void {
    for (const [ws, principal] of this.principals) {
      if (principal.kind === "device") ws.close(1008, "Owner credentials rotated");
    }
  }

  /**
   * `closeCode` is the WebSocket close code. 1006 (no close frame: the ping timeout
   * terminates the socket, or the network broke) is a drop; 1000, 1001 and 1005 (no status) are
   * the app closing the stream. While it runs in the background the app posts its own alert for
   * the dialogs it shows as an ask but not for an `editor`, so the notifier decides per pending
   * dialog method what each kind of leave pushes.
   */
  private forgetPresence(ws: WebSocket, closeCode: number): void {
    const deviceId = this.presenceSocketDevices.get(ws);
    if (!this.presenceSocketDevices.delete(ws) || deviceId === undefined) return;
    if (this.isDevicePresent(deviceId)) return;
    const heardAt = this.presenceHeardAt.get(deviceId) ?? Date.now();
    this.presenceHeardAt.delete(deviceId);
    this.deps.presenceChanged(deviceId);
    this.deps.deviceLeft(deviceId, { heardAt, dropped: closeCode === 1006 });
  }

  /** Past the socket's access deadline: close it, or return when to look again (a hold). */
  private closeForAccessExpiry(ws: WebSocket): number | undefined {
    if (ws.readyState !== WebSocket.OPEN && ws.readyState !== WebSocket.CONNECTING) {
      return undefined;
    }
    if (this.deps.dictation.isRecording(ws)) {
      this.deps.dictation.markAuthExpired(ws);
      return undefined;
    }
    if (this.deps.holdsLiveVoiceCall(ws)) return LIVE_VOICE_EXPIRY_RECHECK_MS;
    ws.close(WS_CLOSE_AUTH_EXPIRED, WS_CLOSE_REASON_AUTH_EXPIRED);
    return undefined;
  }
}
