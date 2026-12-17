// ─── Push ───

/** Session events that push (protocol/push/spec.md §5). Pairing events: `PushSubject`. */
export type SessionPushEvent = "blocked" | "error" | "notify" | "live_stream_started";

/** Every alert event (spec §2.4). */
export type PushEvent =
  SessionPushEvent | "pairing_approval" | "device_enrolled" | "plugin_disabled" | "vault_changed";

/**
 * An HPKE suite a push envelope can carry (spec §2.1). `chacha20-poly1305` is the suite every
 * envelope used before the server moved to `aes-256-gcm`, which Bun's `node:crypto` has; both
 * use an X25519 key. `xwing-aes-256-gcm` is the post-quantum hybrid: the X-Wing KEM (ML-KEM-768
 * with X25519) and AES-256-GCM.
 */
export type PushSuite = "chacha20-poly1305" | "aes-256-gcm" | "xwing-aes-256-gcm";

/** `relay` (default): end-to-end-encrypted pushes through a push relay. `off`: no pushes. */
export type PushMode = "off" | "relay";

export interface PushConfig {
  mode: PushMode;
  /** `[primary, standby]` relay origins. Omitted means Oppi's relay (`OPPI_PUSH_RELAY`). */
  relays?: string[];
}

/** Body of `PUT /me/push-registration` (spec §5). */
export interface PushRegistrationRequest {
  keyId: string;
  /** Base64url of the raw X25519 public key (32 bytes). */
  publicKey: string;
  /** Relay send permission minted by the phone for this server. */
  sendToken: string;
  /** Relay origin the send token was minted at; must be this server's primary. */
  relay: string;
  issuedAt: number;
  /** Base64url P-256 `r || s` by the device's enrolled key. */
  signature: string;
  /**
   * The phone shows Oppi's Live Activity and gave the relay its tokens, so this server may
   * drive the card while the phone is away (spec "Live Activity"). A hint outside the signature: the relay
   * holds the real tokens and refuses when it has none.
   */
  liveActivity?: boolean;
  /**
   * The alert events this app can open. The server seals and sends no other: a push the
   * phone cannot read would show only the fixed fallback. Outside the signature, like
   * `liveActivity`: changing it only withholds alerts, which a proxy could do by dropping them.
   */
  events: string[];
  /**
   * The envelope suites this app can open. The server seals with the one it prefers of them and
   * sends no alert to a device that listed none it seals; omitted means none. Outside the
   * signature, like `events`: leaving one out only withholds alerts or downgrades them.
   */
  suites?: string[];
  /** `kid` of `pqPublicKey`. The three `pq` fields come together or not at all. */
  pqKeyId?: string;
  /** Base64url of the raw X-Wing public key (1,216 bytes), for suite `xwing-aes-256-gcm`. */
  pqPublicKey?: string;
  /**
   * Base64url P-256 `r || s` by the device's enrolled key over the post-quantum message
   * (`pushRegistrationPqMessage`). A second signature, not a line in the first, so an older
   * server, which rebuilds the first message exactly, still accepts the registration.
   */
  pqSignature?: string;
}

/**
 * One paired device's push registration. Owned by that device: revoking it removes the
 * registration, and a relay `410` from the primary prunes it.
 */
export interface PushRegistration {
  /** `DeviceRecord.id` of the registering device. */
  deviceId: string;
  keyId: string;
  /** Base64url of the raw X25519 public key. */
  publicKey: string;
  sendToken: string;
  registeredAt: number;
  /** The phone accepts Live Activity pushes (`PushRegistrationRequest.liveActivity`). */
  liveActivity?: boolean;
  /** The listed events this server sends (`PushRegistrationRequest.events`). */
  events: PushEvent[];
  /**
   * The listed envelope suites this phone can open (`PushRegistrationRequest.suites`). Empty
   * for a registration made before the app named them: it gets no alert until it registers
   * again, because the server cannot seal one it could read.
   */
  suites: PushSuite[];
  /** `kid` of `pqPublicKey`; present exactly when `pqPublicKey` is. */
  pqKeyId?: string;
  /** Base64url of the raw X-Wing public key, which suite `xwing-aes-256-gcm` seals to. */
  pqPublicKey?: string;
}
