/**
 * Client for relay API v1 server calls (protocol/push/spec.md §3.2, §5).
 *
 * Sends go to the primary; network errors, timeouts, and 5xx move to the standby. Only a
 * `410` from the primary prunes: a standby may not share the primary's permissions.
 */

import { PUSH_ENVELOPE_LAYOUTS, pushEnvelopeSuite, type SealedPushEnvelope } from "./envelope.js";

const DEFAULT_TIMEOUT_MS = 10_000;

/**
 * Defense in depth, the relay's own shape check (spec §3.2): base64url of exactly the length
 * byte 0's suite has. The type already guarantees a sealed envelope.
 */
function isEnvelopeShaped(envelope: string): boolean {
  const bytes = Buffer.from(envelope, "base64url");
  const suite = pushEnvelopeSuite(bytes[0]);
  if (!suite) return false;
  const length = PUSH_ENVELOPE_LAYOUTS[suite].envelopeBytes;
  return bytes.length === length && envelope.length === Math.ceil((length * 4) / 3);
}

export type RelaySendResult =
  | { status: "delivered" }
  /** The relay holds no such permission or registration. `prune`: the primary said so. */
  | { status: "gone"; prune: boolean }
  /**
   * A deterministic refusal (bad request, quota, relay at capacity): no failover.
   * `retryAfterSeconds` on a `429` quota, or on a `503 relay_capacity` with a whole-second
   * `Retry-After` of at most a day.
   */
  | { status: "rejected"; httpStatus: number; error?: string; retryAfterSeconds?: number }
  /** No relay accepted the push (network, timeout, 5xx). */
  | { status: "unavailable" };

export interface RelayPushRequest {
  envelope: SealedPushEnvelope;
  collapseId?: string;
  ttl?: number;
}

/**
 * A Live Activity push (spec "Live Activity"): an event, counts, the card's timer, and the top
 * line sealed like an alert, nothing else. The relay builds the APNs payload from a fixed
 * template and stamps the event's time.
 */
export interface LiveActivityPush {
  event: "start" | "update" | "end";
  running: number;
  needsYou: number;
  /** Threads that were on the card and have stopped since it came up. */
  finished?: number;
  /** Unix seconds the card's timer counts from. */
  since?: number;
  /** What has waited longest, sealed to this phone; only while `needsYou` is above zero. */
  top?: SealedPushEnvelope;
  /** Something new waits on the person: APNs priority 10. */
  urgent?: boolean;
  /** The card turns stale this many seconds after the push, unless another comes first. */
  staleAfter?: number;
}

export type LiveActivitySendResult =
  | Exclude<RelaySendResult, { status: "unavailable" }>
  /**
   * No relay delivered it. `charged`: a relay counted it against the phone's quota before APNs
   * failed (`502 apns_unavailable`); a network failure or timeout charged nothing.
   */
  | { status: "unavailable"; charged: boolean }
  /** The relay holds no token for this event, or the phone lists no card for this server. */
  | { status: "no_activity" };

export interface RelayClientOptions {
  fetch?: typeof fetch;
  timeoutMs?: number;
}

export class RelayClient {
  private readonly fetchImpl: typeof fetch;
  private readonly timeoutMs: number;

  constructor(
    private readonly origins: readonly string[],
    options: RelayClientOptions = {},
  ) {
    if (origins.length === 0) throw new Error("relay client needs at least one origin");
    this.fetchImpl = options.fetch ?? fetch;
    this.timeoutMs = options.timeoutMs ?? DEFAULT_TIMEOUT_MS;
  }

  async push(sendToken: string, request: RelayPushRequest): Promise<RelaySendResult> {
    if (!isEnvelopeShaped(request.envelope)) {
      throw new Error("refusing to send a push that is not a sealed v1 envelope");
    }
    const body = JSON.stringify({
      envelope: request.envelope,
      ...(request.collapseId ? { collapseId: request.collapseId } : {}),
      ...(request.ttl !== undefined ? { ttl: request.ttl } : {}),
    });

    for (const [index, origin] of this.origins.entries()) {
      const response = await this.request(origin, "/v1/push", "POST", sendToken, body);
      if (!response) continue;
      const capacity = response.status === 503 ? await capacityPause(response) : undefined;
      if (capacity) return { status: "rejected", httpStatus: 503, ...capacity };
      if (response.status >= 500) {
        await discard(response);
        continue;
      }
      if (response.status === 200) {
        await discard(response);
        return { status: "delivered" };
      }
      if (response.status === 410) {
        await discard(response);
        return { status: "gone", prune: index === 0 };
      }
      const retryAfterSeconds = quotaPause(response);
      return {
        status: "rejected",
        httpStatus: response.status,
        error: await errorCode(response),
        ...(retryAfterSeconds !== undefined ? { retryAfterSeconds } : {}),
      };
    }
    return { status: "unavailable" };
  }

  async liveActivity(sendToken: string, push: LiveActivityPush): Promise<LiveActivitySendResult> {
    // Field by field, so nothing but the fixed schema can reach the relay. The top line is the
    // one string, and only a sealed envelope can be one.
    if (push.top !== undefined && !isEnvelopeShaped(push.top)) {
      throw new Error("refusing to send a card line that is not a sealed v1 envelope");
    }
    const body = JSON.stringify({
      event: push.event,
      running: push.running,
      needsYou: push.needsYou,
      ...(push.finished !== undefined ? { finished: push.finished } : {}),
      ...(push.since !== undefined ? { since: push.since } : {}),
      ...(push.top !== undefined ? { top: push.top } : {}),
      ...(push.urgent ? { urgent: true } : {}),
      ...(push.staleAfter !== undefined ? { staleAfter: push.staleAfter } : {}),
    });
    let charged = false;
    for (const [index, origin] of this.origins.entries()) {
      const response = await this.request(origin, "/v1/live-activity", "POST", sendToken, body);
      if (!response) continue;
      const capacity = response.status === 503 ? await capacityPause(response) : undefined;
      if (capacity) return { status: "rejected", httpStatus: 503, ...capacity };
      if (response.status >= 500) {
        if (response.status === 502 && (await errorCode(response)) === "apns_unavailable") {
          charged = true;
        } else {
          await discard(response);
        }
        continue;
      }
      if (response.status === 200) {
        await discard(response);
        return { status: "delivered" };
      }
      if (response.status === 410) {
        await discard(response);
        return { status: "gone", prune: index === 0 };
      }
      const error = await errorCode(response);
      if (response.status === 409 && error === "no_activity") return { status: "no_activity" };
      const retryAfterSeconds = quotaPause(response);
      return {
        status: "rejected",
        httpStatus: response.status,
        error,
        ...(retryAfterSeconds !== undefined ? { retryAfterSeconds } : {}),
      };
    }
    return { status: "unavailable", charged };
  }

  /** Best effort: release a permission this server no longer uses. */
  async deletePermission(sendToken: string): Promise<boolean> {
    for (const origin of this.origins) {
      const response = await this.request(origin, "/v1/permission", "DELETE", sendToken);
      if (!response) continue;
      await discard(response);
      if (response.status < 500) return response.status === 204;
    }
    return false;
  }

  private async request(
    origin: string,
    path: string,
    method: "POST" | "DELETE",
    sendToken: string,
    body?: string,
  ): Promise<Response | null> {
    try {
      return await this.fetchImpl(`${origin}${path}`, {
        method,
        headers: {
          authorization: `Bearer ${sendToken}`,
          ...(body ? { "content-type": "application/json" } : {}),
        },
        body,
        redirect: "error",
        signal: AbortSignal.timeout(this.timeoutMs),
      });
    } catch {
      return null;
    }
  }
}

/** A `429` quota's pause: a positive whole `Retry-After`. */
function quotaPause(response: Response): number | undefined {
  if (response.status !== 429) return undefined;
  const seconds = Number(response.headers.get("retry-after") ?? "");
  return Number.isInteger(seconds) && seconds > 0 ? seconds : undefined;
}

/** The longest pause a relay at capacity may ask for: it answers with the next UTC midnight. */
const CAPACITY_PAUSE_MAX_SECONDS = 24 * 60 * 60;

/**
 * A relay's own capacity limit: `503 {"error":"relay_capacity"}` with `Retry-After` in whole
 * seconds, at most a day. Any other `503` (a proxy, an HTTP-date, a huge value) is an outage:
 * the caller fails over. Reads the body, so the caller must not read it again.
 */
async function capacityPause(
  response: Response,
): Promise<{ error: string; retryAfterSeconds: number } | undefined> {
  const header = response.headers.get("retry-after") ?? "";
  const retryAfterSeconds = /^\d{1,6}$/.test(header) ? Number(header) : 0;
  if (retryAfterSeconds < 1 || retryAfterSeconds > CAPACITY_PAUSE_MAX_SECONDS) {
    await discard(response);
    return undefined;
  }
  const error = await errorCode(response);
  return error === "relay_capacity" ? { error, retryAfterSeconds } : undefined;
}

/** Frees the connection of a response whose body is not read. */
async function discard(response: Response): Promise<void> {
  try {
    await response.body?.cancel();
  } catch {
    // Already consumed or closed.
  }
}

async function errorCode(response: Response): Promise<string | undefined> {
  try {
    const parsed = (await response.json()) as { error?: unknown };
    return typeof parsed.error === "string" ? parsed.error.slice(0, 64) : undefined;
  } catch {
    return undefined;
  }
}
