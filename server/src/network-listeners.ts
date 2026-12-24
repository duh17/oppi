/**
 * The network listeners of one server. They share one port, one transport (HTTP or HTTPS
 * with the same certificate), and the same request and upgrade handlers.
 *
 * - `host` set in config: one listener at exactly that address, as configured. `0.0.0.0`
 *   reaches every interface, the local network included.
 * - `host` unset (the default): `127.0.0.1` and `::1` for clients on this Mac, plus this
 *   machine's Tailscale addresses for phones and iPads. Nothing listens on the local
 *   network. A Tailscale address that is missing at startup (a LaunchAgent can start before
 *   Tailscale connects) is looked up again every 30 seconds until one is bound.
 */
import type { IncomingMessage, Server as HttpServer } from "node:http";
import type { Server as HttpsServer } from "node:https";
import { networkInterfaces } from "node:os";
import type { Duplex } from "node:stream";

import { createLogger } from "./logger.js";
import { allowsTrustedPrivateHttpBind } from "./proxy-config.js";
import { isLoopbackHostname } from "./shared/loopback-host.js";
import { tlsSchemeForConfig } from "./tls.js";
import type { ServerConfig } from "./types.js";

export type TransportServer = HttpServer | HttpsServer;

const LOOPBACK_ADDRESSES = ["127.0.0.1", "::1"] as const;
const TAILSCALE_RETRY_MS = 30_000;

const log = createLogger({ base: { component: "server" } });

/** How messages name the listener address: the configured host, or the default pair. */
export function listenerHostLabel(config: Pick<ServerConfig, "host">): string {
  return config.host ?? "loopback and Tailscale addresses";
}

export function normalizeBindHost(host: string): string {
  const trimmed = host.trim().toLowerCase();
  if (trimmed.startsWith("[") && trimmed.endsWith("]")) {
    return trimmed.slice(1, -1);
  }
  return trimmed;
}

export function isWildcardBindHost(host: string): boolean {
  return host === "0.0.0.0" || host === "::";
}

/**
 * Startup-only warnings for insecure server bind + transport posture.
 *
 * These warnings are advisory. Startup validation separately blocks unsafe
 * non-loopback HTTP unless the operator explicitly opts into that posture.
 */
function allowInsecureNetworkHttp(config: ServerConfig): boolean {
  return config.tls?.mode === "disabled" && config.tls.allowInsecureNetworkHttp === true;
}

/** An unset host adds the Tailscale addresses, so it is checked like any network bind. */
export function bindsLoopbackOnly(config: ServerConfig): boolean {
  return config.host !== undefined && isLoopbackHostname(normalizeBindHost(config.host));
}

export function validateStartupSecurityConfig(config: ServerConfig): string | null {
  const loopbackOnly = bindsLoopbackOnly(config);
  const bindLabel = listenerHostLabel(config);

  if (!loopbackOnly && !config.token) {
    return `Cannot bind to ${bindLabel} without a token configured. Set token in config or use --host 127.0.0.1`;
  }

  if (
    !loopbackOnly &&
    tlsSchemeForConfig(config) === "http" &&
    !allowInsecureNetworkHttp(config) &&
    !allowsTrustedPrivateHttpBind(config)
  ) {
    return `Cannot bind to ${bindLabel} with TLS disabled. Use tls.mode=self-signed|tailscale|manual, bind to 127.0.0.1, set publicUrl plus proxy.trustedPeers, or explicitly set tls.allowInsecureNetworkHttp=true.`;
  }

  return null;
}

export function formatStartupSecurityWarnings(config: ServerConfig): string[] {
  const warnings: string[] = [];
  const loopbackOnly = bindsLoopbackOnly(config);
  const bindLabel = listenerHostLabel(config);

  if (config.host !== undefined && isWildcardBindHost(normalizeBindHost(config.host))) {
    warnings.push(
      `host=${config.host} listens on all interfaces; ensure access is constrained by firewall rules.`,
    );
  }

  if (!loopbackOnly && tlsSchemeForConfig(config) === "http") {
    if (allowsTrustedPrivateHttpBind(config)) {
      warnings.push(
        `TLS is disabled while binding to ${bindLabel}; trusted-proxy HTTP is in effect (publicUrl + proxy.trustedPeers). Traffic between Oppi and the proxy is unencrypted.`,
      );
    } else {
      const suffix = allowInsecureNetworkHttp(config)
        ? " tls.allowInsecureNetworkHttp=true permits this insecure network bind."
        : " Startup will refuse this unless tls.allowInsecureNetworkHttp=true is set.";
      warnings.push(
        `TLS is disabled while binding to ${bindLabel}; traffic is unencrypted.${suffix}`,
      );
    }
  }

  return warnings;
}

/**
 * Whether an interface of this machine has the address now. Asked before binding because
 * the bind error cannot tell: Bun reports every failed listen as EADDRINUSE.
 */
function addressIsLocal(address: string): boolean {
  return Object.values(networkInterfaces()).some((entries) =>
    entries?.some((entry) => entry.address.split("%")[0] === address),
  );
}

export function closeListeningServer(server: TransportServer | undefined): Promise<void> {
  if (!server?.listening) return Promise.resolve();
  server.closeIdleConnections?.();
  return new Promise((resolve, reject) => {
    server.close((error) => (error ? reject(error) : resolve()));
  });
}

export class NetworkListeners {
  private readonly servers = new Map<string, TransportServer>();
  private retryTimer?: NodeJS.Timeout;
  private closed = false;

  constructor(
    private readonly options: {
      scheme: "http" | "https";
      createServer: () => TransportServer;
      onUpgrade: (req: IncomingMessage, socket: Duplex, head: Buffer) => void;
      /** This machine's Tailscale IPs; empty when Tailscale is missing or stopped. */
      tailscaleAddresses: () => Promise<string[]>;
    },
  ) {}

  async listen(host: string | undefined, port: number): Promise<void> {
    if (host !== undefined) {
      await this.bind(host, port);
      return;
    }
    await this.bind(LOOPBACK_ADDRESSES[0], port);
    // Port 0 picks a free port once; every other address shares it.
    const sharedPort = this.port ?? port;
    await this.bindIfAvailable(LOOPBACK_ADDRESSES[1], sharedPort);
    await this.bindTailscale(sharedPort);
  }

  get port(): number | undefined {
    for (const server of this.servers.values()) {
      const address = server.address();
      if (address && typeof address === "object") return address.port;
    }
    return undefined;
  }

  get listening(): boolean {
    for (const server of this.servers.values()) {
      if (server.listening) return true;
    }
    return false;
  }

  /** Addresses with a listener, in bind order. */
  get addresses(): string[] {
    return [...this.servers.keys()];
  }

  async close(): Promise<void> {
    this.closed = true;
    clearTimeout(this.retryTimer);
    this.retryTimer = undefined;
    const results = await Promise.allSettled([...this.servers.values()].map(closeListeningServer));
    const failure = results.find(
      (result): result is PromiseRejectedResult => result.status === "rejected",
    );
    if (failure) throw failure.reason;
  }

  private async bind(address: string, port: number): Promise<void> {
    const server = this.options.createServer();
    server.on("upgrade", this.options.onUpgrade);
    await new Promise<void>((resolve, reject) => {
      const onError = (error: Error): void => reject(error);
      server.once("error", onError);
      server.listen(port, address, () => {
        server.off("error", onError);
        resolve();
      });
    });
    if (this.closed) {
      // stop() ran while this bind was in flight (a Tailscale retry).
      await closeListeningServer(server);
      return;
    }
    this.servers.set(address, server);
    log.info("server.listening", {
      scheme: this.options.scheme,
      host: address,
      port: this.port ?? port,
    });
  }

  /** False when the address is not on this machine; a failed bind of a local address throws. */
  private async bindIfAvailable(address: string, port: number): Promise<boolean> {
    if (!addressIsLocal(address)) {
      log.info("server.listen_address_absent", { host: address, port });
      return false;
    }
    await this.bind(address, port);
    return true;
  }

  private async bindTailscale(port: number): Promise<void> {
    let bound = false;
    for (const address of await this.options.tailscaleAddresses()) {
      if (this.closed) return;
      if (this.servers.has(address) || (await this.bindIfAvailable(address, port))) bound = true;
    }
    if (!bound) this.scheduleTailscaleRetry(port);
  }

  private scheduleTailscaleRetry(port: number): void {
    if (this.closed) return;
    this.retryTimer = setTimeout(() => {
      this.retryTimer = undefined;
      this.bindTailscale(port).catch((error: unknown) => {
        // A conflict on a Tailscale address must not end the lookups for good.
        log.error("server.tailscale_listener.failed", {
          error: error instanceof Error ? error.message : String(error),
        });
        this.scheduleTailscaleRetry(port);
      });
    }, TAILSCALE_RETRY_MS);
    this.retryTimer.unref();
  }
}
