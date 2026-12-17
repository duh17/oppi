# Oppi Push: Envelope v1 and Relay API v1

Status: v1, unreleased. Implemented by `server/src/push/`, `relay/`, and
`clients/apple/OppiCore/Push/` with the `OppiNotificationService` extension. The
Live Activity (section 3.6) rides the same registrations and send tokens; its counts and timer
are not encrypted, and its one line of text is a sealed envelope like any alert.

Oppi pushes are end-to-end encrypted. A paired Oppi server encrypts each notification to a
key that only the phone holds and signs it with the server's identity key. The relay and
Apple Push Notification service (APNs) carry ciphertext they cannot read. There is no
plaintext push path: a device without a registered push key gets no push.

Push is opt-in on the phone: the user turns on push for a server in the app. The server
offers it by default (`push.mode` `relay`, through Oppi's relay); its operator can set
`push.mode` to `off`.

```mermaid
sequenceDiagram
  participant App as Oppi app
  participant Relay as Push relay
  participant Srv as Oppi server
  participant APNs
  participant NSE as Notification Service Extension
  App->>Relay: POST /v1/challenge
  App->>Relay: POST /v1/registrations (APNs token, App Attest or unsupported)
  App->>Relay: POST /v1/registrations/{id}/permissions
  App->>Srv: PUT /me/push-registration (X25519 and X-Wing push public keys + send token, signed by device key)
  Srv-->>App: server Ed25519 public key
  Srv->>Relay: POST /v1/push (Bearer send token, sealed envelope)
  Relay->>APNs: fixed alert template + envelope
  APNs->>NSE: mutable-content alert
  NSE->>NSE: verify signature, decrypt, check freshness, redact, show
```

## 1. Keys

| Key | Owner | Algorithm | Purpose |
| --- | --- | --- | --- |
| Server identity key | Oppi server (`identity_ed25519`) | Ed25519 | Signs every envelope. The app pins its fingerprint `sha256:<base64url(SHA-256(raw public key))>` at pairing. |
| Device key | App (Secure Enclave when available) | ECDSA P-256 | Existing pairing key. Signs the push registration so a TLS-terminating proxy cannot swap the push keys or send token. |
| Push key | App, one per paired server | X25519 | HPKE recipient key for `0x01` and `0x02` (2.1). The 32-byte raw private key lives in the keychain shared with the extension, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. Never leaves the phone. |
| Post-quantum push key | App, one per paired server | X-Wing (ML-KEM-768 with X25519) | HPKE recipient key for `0x03`. Stored like the X25519 key; its private key is the 32-byte seed (`XWingMLKEM768X25519.PrivateKey.seedRepresentation`). Never leaves the phone. |
| App Attest key | App (Secure Enclave) | ECDSA P-256 | Proves a genuine Oppi build to the relay at registration; signs relay management requests. |

`keyId` (`kid`) is the first 16 bytes of `SHA-256` of the raw push public key (32 bytes for
X25519, 1,216 for X-Wing); text form is base64url without padding (22 characters).

The app registers both push keys with every server. They are separate keys: CryptoKit does
not expose the X25519 half of an X-Wing key, and a server that cannot seal X-Wing (§5) needs
a 32-byte X25519 key. Neither is in the Secure Enclave, which has no X-Wing key, and the
extension must open pushes while the phone is locked.

The app rotates each push key after 30 days at its next registration, each kind on its own,
and keeps the previous private key of that kind until the following rotation, so pushes
sealed to it while the new registration propagates still open. The server stores only the
latest public key of each kind per device.

## 2. Envelope v1

All lengths are bytes. Base64url is RFC 4648 §5 without padding.

Byte 0, `version`, names the HPKE suite (2.1). The suite fixes the length of `enc`, and with
it the envelope's layout and length:

| `version` | KEM, AEAD | `enc` | Envelope | Base64url |
| --- | --- | --- | --- | --- |
| `0x01` | X25519, ChaCha20-Poly1305 | 32 | **641** | **855** |
| `0x02` | X25519, AES-256-GCM | 32 | **641** | **855** |
| `0x03` | X-Wing, AES-256-GCM | 1,120 | **1,729** | **2,306** |

| Offset | Length | Field |
| --- | --- | --- |
| 0 | 1 | `version` |
| 1 | 16 | `kid` |
| 17 | 32, or 1,120 for `0x03` | `enc`: HPKE encapsulated key (2.1) |
| 49, or 1,137 for `0x03` | 528 | `ct`: HPKE ciphertext of the 512-byte padded plaintext plus a 16-byte tag |
| 577, or 1,665 for `0x03` | 64 | `sig`: Ed25519 signature |

Every envelope of a suite has exactly that suite's length, so size reveals nothing about
content; it tells only the suite, which byte 0 already shows. Both AEADs append a 16-byte
tag, so `0x01` and `0x02` share one layout; the signature covers `version`, so nothing on the
way can swap the suite.

The server seals `0x03` for a phone that registered an X-Wing key and `0x02` for any other
(§5).

### 2.1 Encryption

HPKE (RFC 9180) base mode, single shot, with the ciphersuite `version` names:

- KEM: DHKEM(X25519, HKDF-SHA256) `0x0020` for `version` `0x01` and `0x02`; X-Wing
  (ML-KEM-768 with X25519) `0x647a` for `0x03`.
- KDF: HKDF-SHA256, `0x0001`.
- AEAD: ChaCha20-Poly1305 `0x0003` for `version` `0x01`, AES-256-GCM `0x0002` for `0x02`
  and `0x03`.

The server seals AES-256-GCM only, `0x02` or `0x03`: Bun's `node:crypto` has `aes-256-gcm`
and no ChaCha20-Poly1305, so the server's AEAD cannot be the other one. The app opens all
three, so an app and a server that drifted apart still read each other's pushes: envelopes
sealed before the switch to AES-256-GCM are `0x01`. CryptoKit spells `0x01`
`HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly`, and `0x02` has no named constant there:
`HPKE.Ciphersuite(kem: .Curve25519_HKDF_SHA256, kdf: .HKDF_SHA256, aead: .AES_GCM_256)`. For
both, the push public key is the raw 32-byte X25519 key
(`Curve25519.KeyAgreement.PublicKey.rawRepresentation`). Both ends reject an all-zero X25519
shared secret (RFC 9180 §7.1.4).

X-Wing (`0x03`) is `draft-connolly-cfrg-xwing-kem-11`, which `draft-ietf-hpke-pq-05` names
`MLKEM768-X25519` under the same KEM id. The recipient key is the raw 1,216-byte X-Wing
public key: the ML-KEM-768 encapsulation key (1,184 bytes), then the X25519 key (32).
CryptoKit spells the suite `HPKE.Ciphersuite.XWingMLKEM768X25519_SHA256_AES_GCM_256` and the
key `XWingMLKEM768X25519.PublicKey.rawRepresentation`. `enc` is the X-Wing ciphertext: the
ML-KEM-768 ciphertext (1,088 bytes), then the sender's ephemeral X25519 public key (32).
X-Wing is not a DHKEM: its shared secret is the HPKE shared secret, with no
`ExtractAndExpand` step. `kid` is the first 16 bytes of `SHA-256` of the 1,216-byte key.
`0x03` pins the bytes of those drafts; a final RFC with other bytes would get a new
`version`.

Every suite uses the same `info` and `aad`:

- `info` = UTF-8 `oppi-push-envelope-v1`
- `aad` = envelope bytes `[0, 17)` (`version || kid`)

### 2.2 Signature

`sig` = Ed25519 over UTF-8 `oppi-push-envelope-v1-sig`, one `0x00` byte, then every envelope
byte before `sig`: `[0, 577)`, or `[0, 1665)` for `0x03`. The signature covers the version,
`kid`, `enc`, and `ct`.

### 2.3 Padded plaintext

512 bytes: `uint16 big-endian length || UTF-8 JSON (length bytes) || zero bytes`.
`length` is at most 510. A receiver rejects a longer length or any nonzero padding byte.

### 2.4 Plaintext JSON

```json
{
  "v": 1,
  "ts": 1760000000000,
  "event": "blocked",
  "kind": "permission",
  "sessionId": "s_123",
  "workspaceId": "w_456",
  "title": "Needs Approval",
  "subtitle": "Fix the flaky test",
  "body": "Waiting for your approval."
}
```

| Field | Rule |
| --- | --- |
| `v` | `1` |
| `ts` | Server time in Unix milliseconds when sealed. |
| `event` | `blocked`, `error`, `notify`, `live_stream_started`, `pairing_approval`, `device_enrolled`, `plugin_disabled`, or `vault_changed` |
| `kind` | `blocked` only: `permission`, `question`, or `auth` |
| `sessionId` | Session the push is about; omitted for `pairing_approval`, `device_enrolled`, `plugin_disabled`, and `vault_changed` |
| `workspaceId` | Present when the session has a workspace |
| `approvalId` | `pairing_approval` only: the pending approval (`pa_...`) |
| `deviceId` | `device_enrolled` only: the newly paired device |
| `plugin` | `plugin_disabled` only: the owner plugin name that crashed and was auto-disabled |
| `providerId` | `vault_changed` only: the credential vault provider id that changed or has an approval waiting, or `summary` when excess alerts in one poll fold into a single summary |
| `title`, `body` | Display text. For `blocked`, the title is fixed ("Needs Approval", "Question", "Sign-in Needed") and the body is what the session waits on: the first line of the dialog title (lines below it often carry a command, diff, or tool input and never leave the server) or an `ask`'s first question, else the fixed body in 2.6. For `notify`, the agent's own words (title at most 80 code points, body at most 200). For `live_stream_started`, the title is `Live Stream Started` and the body `<Agent or session name> started streaming <stream>` |
| `subtitle` | Session name. Session events always keep it: the server caps the name at 40 code points and 96 JSON bytes and shortens the body, ending it in an ellipsis (U+2026), until the JSON fits 510 bytes. Pairing events have none |

Pairing pushes carry no session:

```json
{
  "v": 1,
  "ts": 1760000000000,
  "event": "pairing_approval",
  "approvalId": "pa_123",
  "title": "Approve New Device?",
  "body": "iPad wants to pair (invite, 100.64.0.7)."
}
```

`pairing_approval` goes to every active paired device with a push registration when a new
device waits for approval: title `Approve New Device?`, body
`<name> wants to pair (<method>, <source>).` `device_enrolled` goes to every other active
paired device with a push registration after any device enrolls: title `New Device Paired`,
body `<name> paired (<method>, <source>).`, and `ts` is the enrollment time. `method` is
`invite`, `tailscale`, or `custom`; `source` is the client IP, the Tailscale login, or the
custom approver's source, and the parenthesis holds only the method when there is none.
`plugin_disabled` goes to every active paired device with a push registration when an owner
plugin that crashed the server is auto-disabled at the next start: title `Plugin Disabled`,
body `<name> crashed the server and was turned off. Fix it, then run oppi extensions enable <name>.`
The plugin's exception message never leaves the server in a push (it stays in server logs and
`/server/info`).
`vault_changed` goes to every active paired device with a push registration when the vault
broker records a credential change (`put` or `delete`) or a new pending approval: title
`Credential Vault`, body `<providerId>: credential stored.`, `<providerId>: credential removed.`,
or `<providerId>: approval waiting.`. When more than 3 alerts are ready in one poll, the server
sends at most 3 individual provider alerts and folds the excess into one fixed summary alert
(`providerId: "summary"`, body `1 more vault change.` or `<N> more vault changes.`). Secret values
never leave the broker; key suffixes, account names, and request details never enter a push, and
the alert carries no approve action (approvals stay in the app, one request at a time).
A phone receives only the events it listed when it registered (5), so it never gets a push
it would have to show as the fixed fallback.

Receivers ignore unknown fields. There is no sequence number: the server keeps no per-push
state, and replay protection uses the envelope's `enc` (§2.5 step 7).

### 2.5 Receiver checks (Notification Service Extension)

In order. Any failure shows the fixed fallback (§4) and nothing from the push.

1. `e` in the APNs payload decodes to bytes whose `version` this app opens (`0x01`, `0x02`,
   or `0x03`; else `version`) and whose length is exactly that version's: 641 bytes, or 1,729
   for `0x03` (else `size`).
2. A push key with this `kid` exists on the phone, of the kind `version` names: X-Wing for
   `0x03`, X25519 for the others. A key of the other kind counts as no key. Its record names
   the paired server and holds that server's Ed25519 public key, checked against the pinned
   fingerprint when stored.
3. `sig` verifies with that server's public key.
4. HPKE open succeeds with the ciphersuite `version` names.
5. Padding and JSON are valid and `v` is `1`.
6. Freshness: `ts` is no more than 3,900 s old (relay TTL 3,600 s plus 300 s clock skew) and
   no more than 300 s in the future.
7. Replay: the message ID is `enc` for `0x01` and `0x02`, and `SHA-256(enc)` for `0x03`,
   whose `enc` is 1,120 bytes. The sender draws a fresh ephemeral X25519 key, and for X-Wing
   a fresh ML-KEM encapsulation, for every push, and the signature covers it, so a repeated
   `enc` is a replay. Per `kid`, the extension keeps the message ID of every push it accepted
   in the last 4,200 s (the 3,900 s
   maximum age plus the 300 s by which `ts` may be ahead, so an accepted push is remembered for
   as long as it can pass step 6) and rejects a repeat. Older entries are pruned. Because
   nothing depends on server state, re-registering the same key, a restored server config, or
   APNs reordering never rejects a real push.

   The ledger is an App Group file. If it cannot be read or decoded, the extension logs that,
   resets it, and continues: a replay of a push accepted within the last 4,200 s could then
   show once more, which is better than every later push showing the fallback. If the ledger
   cannot be saved, the push is rejected.

   Known limit: pruning uses the phone's wall clock. If the clock runs more than 300 s fast
   while a later push is accepted, that write can prune an earlier push's `enc`; after the
   clock is corrected, a replay of the earlier push is fresh again and shows once more. The
   replay can only repeat a genuine alert the phone already showed, so v1 accepts this rather
   than keeping a monotonic clock across reboots.

The extension logs each fallback's rejection reason (`size`, `version`, `unknownKey`,
`signature`, `decrypt`, `plaintext`, `stale`, `replay`, or a timeout) with `os.Logger`,
subsystem `dev.chenda.Oppi`, category `Push`. It never logs plaintext or key material.

### 2.6 Redaction

When App Lock is on, or a scoped lock (server, workspace, or session) covers the push's
session, the extension shows a redacted alert built only from `event` and `kind`: the
event title and the fixed event body below, no subtitle, and nothing else from the
plaintext.

| Event | Title | Body |
| --- | --- | --- |
| `blocked`/`permission` | Needs Approval | Waiting for your approval. |
| `blocked`/`question` | Question | Waiting for your answer. |
| `blocked`/`auth` | Sign-in Needed | Waiting for you to sign in. |
| `error` | Session Failed | Stopped with an error. |
| `notify` | Agent Message | Open Oppi to read it. |
| `live_stream_started` | Live Stream Started | An agent started a live stream. |
| `pairing_approval` | Approve New Device? | A new device is waiting for your approval. |
| `device_enrolled` | New Device Paired | A new device was paired with your server. |
| `plugin_disabled` | Plugin Disabled | A plugin crashed and was turned off. |
| `vault_changed` | Credential Vault | A vault credential changed or is waiting for approval. |

The pairing and server rows apply under App Lock or a server-scope lock; they have no workspace or
session, so narrower scoped locks do not cover them.

## 3. Relay API v1

JSON over HTTPS. A relay refuses a plaintext request rather than redirecting it, and refuses
TLS below 1.2 on its hostname: a redirected client has already sent its secret in cleartext.
Oppi's own relay requires TLS 1.3 and sends `Strict-Transport-Security`. Request bodies are
at most 8 KiB (`413 body_too_large`). Unknown request fields fail with `400 unknown_field`.
Errors are `{"error": "<code>"}`. Secrets travel only in the `Authorization` header, never in
a URL.

Any call may answer `503 {"error": "relay_capacity"}` with `Retry-After` set to the seconds
until the next 00:00 UTC. The relay sends it only when its host refuses work for the rest of
the UTC day (on Cloudflare's Workers Free plan, a used-up daily Durable Object allowance:
requests, rows read, rows written, or duration), so a caller may hold off until then. Any
other internal failure is `500 internal` without `Retry-After`. A Worker that is itself out of
requests for the day never runs, and Cloudflare answers with its own error page.

### 3.1 App calls

**`POST /v1/challenge`** → `200 {"challenge": "<base64url 32 bytes>", "expiresAt": <ms>}`.
Valid until `expiresAt`, 300 s. Rate-limited per client address in memory (`429
rate_limited`); the relay stores no addresses. The app treats the challenge as opaque.

The relay stores no challenge. It is the 32 bytes `expiresAt || nonce || tag`: `expiresAt`
in 6 bytes (Unix ms, big-endian), a 10-byte random nonce, and `tag`, the first 16 bytes of
HMAC-SHA256 over the first 16 bytes. The HMAC key is derived with HKDF-SHA256 (`info`
`oppi-relay-challenge-v1`) from a relay secret. The Cloudflare adapter uses its APNs key
(`APNS_KEY_P8`), so rotating that key voids only challenges under 300 s old; the Node adapter
draws a secret at start. Registration checks the tag in constant time, then the expiry, before
any attestation work or storage call.

A challenge is not single use. Within its 300 s it can carry more than one registration:

- Unattested (sandbox only): this adds nothing. Anyone can fetch a fresh challenge and
  register any APNs token without App Attest.
- Attested: `clientDataHash` binds the challenge, APNs token, and environment, so only the
  exact body can be sent again. Apple attests an App Attest key once, and the app makes a new
  key per registration. A registration whose APNs token already belongs to a registration with
  the same App Attest key is therefore a repeat, and the relay refuses it (`400
  challenge_invalid`) without changing anything. A repeat arriving after the phone registered
  again with a newer key in the same 300 s replaces that registration with one only the
  phone's App Attest key can use: it mints no send token, and the phone's next call gets `410`
  and registers again. Only the phone, the relay's TLS endpoint, or a TLS interceptor the phone
  trusts holds the body.
- Registration-authenticated calls (below) use no challenge. Their App Attest counter must
  rise on every call.

**`POST /v1/registrations`**

```json
{
  "challenge": "<from /v1/challenge>",
  "apnsToken": "<lowercase hex, 64-200 chars>",
  "environment": "sandbox",
  "attestation": { "keyId": "<base64>", "object": "<base64 CBOR attestation>" }
}
```

`attestation` is `null` on devices without App Attest (`DCAppAttestService.isSupported`
false), which the relay accepts only with `environment` `sandbox`: development builds,
Simulator, and health probes. Production registrations must attest. `clientDataHash` = `SHA-256(UTF-8 "oppi-relay-registration-v1\n" + challenge +
"\n" + apnsToken + "\n" + environment)`.

With an attestation the relay checks, per Apple's "Validating apps that connect to your
server": the `x5c` chain to the Apple App Attestation Root CA; the nonce extension
(OID `1.2.840.113635.100.8.2`) equals `SHA-256(authData || clientDataHash)`;
`SHA-256(credential public key)` equals `keyId`; `rpIdHash` equals `SHA-256(appId)`
(`<TeamID>.<bundle ID>`); the counter is 0; the AAGUID is `appattestdevelop` or
`appattest` + seven zero bytes; the credential ID equals `keyId`. A development AAGUID is
accepted only with `environment` `sandbox`.

`201`:

```json
{
  "registrationId": "r_<base64url 16 bytes>",
  "registrationSecret": "<base64url 32 bytes>",
  "attested": true,
  "limits": { "pushesPerDay": 100 }
}
```

One registration per APNs token: registering a token again deletes the earlier
registration, its permissions, and their send tokens, and the new registration keeps the
earlier one's quota counts. An unattested registration never replaces an attested one.

Errors: `400 bad_request`, `400 unknown_field`, `400 challenge_invalid` (not made by this
relay, altered, expired, or a repeated attested registration), `401 attestation_required`
(production without an attestation; the challenge stays usable), `401 attestation_invalid`,
`409 registration_conflict` (unattested, and the token belongs to an attested registration),
`429 rate_limited`.

**Registration-authenticated calls** carry `Authorization: Bearer <registrationSecret>`.
Attested registrations also carry `X-Oppi-Assertion: <base64 CBOR assertion>` whose
`clientDataHash` = `SHA-256(UTF-8 "oppi-relay-request-v1\n" + METHOD + "\n" + path + "\n" +
base64url(SHA-256(body)))`. The relay verifies the ECDSA signature over
`SHA-256(authenticatorData || clientDataHash)` with the stored App Attest public key,
checks `rpIdHash`, and requires the counter to exceed the stored counter, then stores it.
Failures: `401 unauthorized`, `401 assertion_invalid`, `410 gone` for an unknown
registration.

- **`POST /v1/registrations/{id}/permissions`**, body `{}` → `201 {"permissionId":
  "p_<base64url 16 bytes>", "sendToken": "osp1.<registrationId>.<permissionId>.<base64url 32
  bytes>"}`. At most 16 permissions per registration (`409 too_many_permissions`). The app
  hands the token to one paired server, which treats it as opaque. The app keeps the token
  and gives the same one to that server on later connections; it mints another only for a
  new registration or a new pairing. The relay stores only `SHA-256` of its secret part; the
  ids route the request to the registration's storage.
- **`DELETE /v1/registrations/{id}/permissions/{permissionId}`** → `204`, idempotent.
- **`DELETE /v1/registrations/{id}`** → `204`. Deletes its permissions.
- **`PUT /v1/registrations/{id}/live-activity`**: the phone's Live Activity state, which
  names the permission that may drive each server's card (section 3.6), `204`.

### 3.2 Server calls

Carry `Authorization: Bearer <sendToken>`. A missing or malformed bearer is `401
unauthorized`. A well-formed token the relay does not hold is `410 gone`: the permission
was revoked, or its registration was deleted.

**`POST /v1/push`**

```json
{ "envelope": "<855 or 2,306 base64url chars>", "collapseId": "<22 base64url chars>", "ttl": 3600 }
```

- `envelope`: required; a whole envelope (§2), at the length its `version` byte names: 641
  bytes (855 characters) for `0x01` and `0x02`, 1,729 (2,306) for `0x03`. The relay checks,
  in order, that the string is 855 or 2,306 characters (`413 envelope_size`), that it is
  base64url (`400 bad_envelope`), that `version` is one of those three (`400
  bad_envelope`), and that the envelope has that suite's length (`413 envelope_size`). The
  relay does not and cannot open it.
- `collapseId`: optional; keyed hash chosen by the server (§5).
- `ttl`: optional seconds, 0-3600, default 3600.

Results: `200 {"ok": true}`; `410 gone` (also when APNs answers `410`, `400
BadDeviceToken`, or `400 DeviceTokenNotForTopic`: the relay deletes the registration
first); `429 quota_exceeded` with `Retry-After`; `429 rate_limited` with `Retry-After: 60`
when the client address passed its per-minute limit; `502 apns_unavailable` for APNs `429`,
`5xx`, or network failure.

**`DELETE /v1/permission`** → `204`, idempotent. The server revokes its own permission.
Shares the per-address push limit (`429 rate_limited` with `Retry-After: 60`).

**`GET /v1/version`** → `200 {"api": 1}`.

### 3.3 Quotas

Per registration and UTC day: 100 pushes when attested, 20 when not (sandbox only), alerts
and Live Activity pushes (3.6) together; `limits.pushesPerDay` in the registration answer is
this number. Per registration: at most 10 alerts per minute. A phone holds one registration
per APNs token, so registering again never resets these counts. The counts are the phone's, shared by every
server it is paired with. They fit normal use within the Cloudflare Workers Free plan
(100,000 Worker requests, Durable Object requests, and rows written a day each). An alert or
Live Activity update costs one Worker request, one Durable Object request, and one row; a
delivered Live Activity `end`, or a `start` that replaces a card's token, two Durable Object
requests and two rows; each Live Activity upload from the phone two requests and one row;
a challenge no Durable Object work at all. A
phone at the cap uses about 130 Durable Object requests a day (100 pushes, a few card
starts and ends, its uploads), so about 750 such phones fill the plan. A refused push writes
nothing. Unattested
registrations: at most 5 per client address per hour (in memory). Pushes, Live Activity
pushes, and permission releases: at most 60 per client address per minute together (in
memory), checked before the send token is looked up. An IPv6 client address counts as its /64.

Alerts come first: a Live Activity `start` or `update` is refused once the day's count
reaches 70 when attested, 14 when not, keeping the last 30 (6) for alerts, which may use the
day to its last push. Live Activity pushes have their own per-minute limit, 3, and alerts
never spend it. The relay keeps an alert count and a Live Activity count per day and adds
them; registering again keeps both. A Live Activity push refused before APNs
(`409 no_activity`) is not counted. An `end` is counted but never refused for the day's
limit (so a full quota cannot leave a card showing finished work) and has an overdraft of 8
more: 108 a day when attested, 28 when not. The per-minute limit still applies. A delivered `end` clears the card's update
token, but one APNs failed (`502`) keeps it and may be sent again, which the overdraft bounds.

### 3.4 Relay storage

Per registration: id, `SHA-256(registrationSecret)`, APNs token, environment, attested
flag, App Attest public key and counter, creation time, permissions (id and
`SHA-256(secret)`), and quota counters. With Live Activities (3.6): the ActivityKit
push-to-start token; for each server whose card is on, the permission id that may drive it,
its slot, the live card's update token and the time the relay first saw it, and whether the
person dismissed it (and whether a server has ended it since); the last Live Activity
`aps.timestamp` it sent; and the Live Activity quota counters (counted with the alert ones
toward the day's limit). Per
APNs token, the id of its current registration (the Cloudflare adapter keys this by the
token and stores only the id). No challenges (3.1), no envelopes, no Live Activity counts, no
client addresses, no request logs.

What the hosting edge keeps is separate from what the relay stores. A relay on Cloudflare
puts ordinary connection metadata in Cloudflare's HTTP analytics for its hostname — client
address, method, path, status, and time — for as long as that product retains it. The relay's
Workers Logs, invocation logs, and observability are off, and no Logpush job ships request
logs, but an edge that answers HTTPS has to see who called it. A relay that keeps nothing
still leaves that window at its host; a self-hosted relay leaves it with whoever terminates
TLS. The path names the registration's id, which is opaque and not a credential: a caller
also needs the registration secret and, when attested, a fresh App Attest assertion.

A registration that carries no push, alert or Live Activity, for 30 days is deleted with its
permissions and its APNs-token entry. The relay counts from its creation or the last counted
push, whichever is later, using the quota counters above, so this keeps no extra data. The
Cloudflare adapter sets one alarm per registration, which moves itself to the last push + 30
days. A registration made before the adapter had this alarm gets it at its next counted push,
so its 30-day count starts then. An alarm set while the limit was 90 days keeps its date, and
when it fires it applies the 30-day limit: such a registration is deleted on that date or 30
days after its last push, whichever is later. The Node adapter applies the current limit at
its next sweep, on a call. A phone whose registration went this way learns it from a `410`:
the relay's, on the phone's next relay call, or its server's `send_token_gone` (§5) after a
push was refused. It then registers again; pushes refused before then are lost.

### 3.5 APNs request (fixed template)

The relay accepts no APNs headers or payload fields from callers.

- `:path` `/3/device/<apnsToken>` on `api.push.apple.com` or `api.sandbox.push.apple.com`
  by the registration's environment.
- `apns-push-type: alert`, `apns-priority: 10`, `apns-topic: <bundle ID>`,
  `apns-expiration: now + ttl`, `apns-collapse-id` when given.
- Payload:

```json
{"aps":{"alert":{"title":"Oppi","body":"You have a new notification."},"mutable-content":1},"e":"<envelope>"}
```

There is no outer sound, thread ID, category, or interruption level. The extension sets
those after decrypting, so urgency and session grouping stay inside the ciphertext. Session
events stack per session.

### 3.6 Live Activity

One card per paired server, for all its agents, on the phone's Lock Screen and Dynamic Island:
how many threads run, how many wait on the person, and how many finished while the card was up
(a thread is a top-level session with its subagents; section 5 gives the rules), a timer the
phone counts, and what has waited longest. Apple and the relay can read ActivityKit payloads,
so the counts, the timer's start, and a random slot travel in the clear, and the one line of
text travels only as a sealed envelope (section 2) that the phone opens: `top`.

**Slot.** The phone makes a random 16-byte value per server (22 base64url characters,
kept on the phone). It names the card (`attributes.slot`) and keys its update token, and
survives a new registration or permission for the same server. Servers never see it.

**Which servers may drive a card.** The phone alone decides, through the state below: each
entry names the permission (by id) whose send token may start, update, and end that server's
card. A send token whose permission no entry names gets `409 no_activity` for every event: a
server whose card the person turned off, or a server with push off. The phone keeps each
server's send token (keychain, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) to name
its permission, and gives the same token to the server on every registration (3.1), with
the current `liveActivity` value (section 5). Turning a server's card off or on changes
only this state and that value; it mints and deletes no permission.

**`PUT /v1/registrations/{id}/live-activity`** (registration-authenticated, App Attest
assertion when attested):

```json
{ "startToken": "<hex>", "activities": [{ "permissionId": "p_...", "slot": "<22 chars>", "token": "<hex>", "dismissed": false }] }
```

Both keys are required; `startToken` may be `null`. Each entry needs all four keys:
`permissionId` in the relay's `p_` format; `slot`; `token`, the live card's update token or
`null` while there is none; and `dismissed`, a boolean, true when the person dismissed the
card and it has had no card since (then `token` must be `null`). Tokens are lowercase hex,
64-200 characters; at most 16 entries, with distinct permission ids and distinct slots. The
relay does not check that a listed permission exists; one that does not exist drives
nothing. The body replaces what the relay held. The relay keeps, per slot, when it first saw
that token (`tokenAt`); sending the same token again keeps it. On an attested registration
the relay checks the assertion counter against the stored one and writes the state in the
same atomic step, so an upload whose counter is not above every earlier one is refused
(`401 assertion_invalid`) and never replaces a newer state, even when the two arrive out of
order. `204`; `400 bad_request`, `400 unknown_field`, `401`, `410 gone`. On `410` the
phone forgets that registration, so its next registration with a server starts a new one.

Each registration gets only the entries of servers whose send token it minted, and
`startToken: null` when it gets none. The phone sends its state whenever ActivityKit gives it
a push-to-start or update token, a card ends or is dismissed, a server's card or push setting
changes, or it registers with a server; again after 5 s, 15 s, 1 min, 5 min, and 5 min while a
relay fails to accept it; and at launch and on each return to the foreground while a relay
has not accepted the current state. The state and what each registration last accepted
survive the app being killed; a registration that already accepted the current state is not
sent it again.

**Dismissal.** An entry listed with `dismissed: true` gets no `start` (`409 no_activity`)
until a server sends `end` for it, which says that server's counts reached zero; the relay
records that even when there is no token to end. The record lasts while the phone keeps
listing the card as dismissed, so a phone that has not yet learned of the `end` cannot
dismiss the next card by listing it again; once the phone lists it as not dismissed (or not
at all), listing it as dismissed again is a new dismissal.

**`POST /v1/live-activity`** (Bearer send token):

```json
{ "event": "update", "running": 3, "needsYou": 1, "finished": 2, "since": 1760000000, "top": "<envelope>", "urgent": true, "staleAfter": 7200 }
```

| Field | Rule |
| --- | --- |
| `event` | `start`, `update`, or `end` |
| `running`, `needsYou` | integers 0-99; `start` needs a sum of at least 1; `end` needs both 0 |
| `finished` | optional integer 0-99: threads that finished since the card came up. An `update` needs `running + needsYou + finished` of at least 1, so it may show only what finished (the card's "All done") |
| `since` | optional Unix seconds, after 2020 and within 32 bits: when the card's timer started |
| `top` | optional, only with `needsYou` above 0: a whole envelope (section 2), checked as `/v1/push` checks one (`413 envelope_size`, `400 bad_envelope`): the Needs you alert of what has waited longest, sealed to the phone |
| `urgent` | optional boolean: an `update` with something new waiting on the person, sent at APNs priority 10 |
| `staleAfter` | optional integer seconds, 60-28,800: the card turns stale this long after the event |

No other field is accepted (`400 unknown_field`), `timestamp` included: the relay stamps
each event itself. A relay older than the optional fields refuses them (`400 unknown_field`),
so a relay is deployed before the servers that send them. Results: `200 {"ok": true}`; `409
no_activity` when the phone lists no card for the permission, `start` finds no start token or
a dismissed card, `update` or `end` finds no update token for the card, or `update` finds one at least
8 hours old (Apple has ended that card; `end` still goes, to take it off the Lock Screen);
`410 gone` as for `/v1/push`; `429 quota_exceeded` with `Retry-After`; `502
apns_unavailable`. Once APNs accepts a `start`, the relay forgets the slot's previous update
token, only if it is still the one held when the start was authorized (the phone may already
have reported the new card's); until then the card on the phone can still be updated and
ended. A delivered `end` forgets the token.
When APNs retires a Live Activity token (`410`, `400 BadDeviceToken`, `400
DeviceTokenNotForTopic`), the relay forgets that token only and answers `409 no_activity`;
the registration and its alerts stay.

APNs request, built by the relay alone: `:path` `/3/device/<token>` by the registration's
environment, `apns-push-type: liveactivity`, `apns-topic: <bundle ID>.push-type.liveactivity`,
`apns-priority: 5` for `update` (outside the phone's ActivityKit budget), and `10` for an
`urgent` update, `start`, and `end`; `apns-expiration: now + 3600`, no collapse ID. `T` is the relay's
current Unix second, or one more than the registration's last Live Activity `T` when that is
later, recorded in the same atomic step that charges the quota: each event is newer than the
one before, so a `start` right after an `end` is never ignored as stale. Payloads:

```json
{"aps":{"timestamp":T,"event":"start","content-state":{"running":R,"needsYou":N,"finished":F,"since":S,"top":"<envelope>"},"stale-date":T+A,"relevance-score":V,"attributes-type":"OppiActivityAttributes","attributes":{"slot":"<slot>"},"input-push-token":1,"alert":{"title":"Oppi","body":"Agents are working."}}}
{"aps":{"timestamp":T,"event":"update","content-state":{"running":R,"needsYou":N,"finished":F,"since":S,"top":"<envelope>"},"stale-date":T+A,"relevance-score":V}}
{"aps":{"timestamp":T,"event":"end","content-state":{"running":0,"needsYou":0,"finished":F},"dismissal-date":T+30}}
```

`content-state` holds `finished`, `since`, and `top` only when the server sent them, so an
older server's card stays two counts. `stale-date` is `T + staleAfter`, only with `staleAfter`.
`relevance-score` `V` is 100 while `needsYou` is above 0, else 50: among the phone's Oppi
cards, one that waits on the person leads. Apple requires an alert to start a card by push;
it is fixed text, and no update carries one: the server's Needs you push (section 5) is the
alert. `input-push-token` asks iOS for the new card's update token, which the app reports with
the PUT above.

**Phone.** `OppiActivityAttributes` (`slot`) with `ContentState { running, needsYou,
finished?, since?, top?, waiting? }`, the relay template's keys; an app that predates a key
ignores it, and one that predates none reads the counts of any card. `waiting` is the app's
own top line in the clear: it sets it on a card it drives, never on the wire. The widget
opens `top` with the push key that names it (section 2.5 steps 1-5: no freshness or replay
check, as the line shows for as long as the card says something waits) and shows the
session's name and what it waits on, or only the kind's fixed body (section 2.6) under App
Lock or a lock that covers the session; a line that does not open shows nothing. Tapping the
card opens that session (`oppi://session/<id>?server=<id>`), else the session list. The
card's timer counts on the phone from `since`: the longest wait while anything needs you,
else the longest run. A stale card dims and hides its timer.

The app drives each card itself while it runs, with the server's rules (section 5) and the same
stale date, requesting it with `pushType: .token` only for work running or waiting, and ends
it, 30 s on, when the card is over. Going to the background, it pushes each card's stale date
out once more. It adopts a card the relay
started (same slot); a newer card for a slot replaces the older one. A card the person
dismissed stays away until that server's card is over: the app starts none, and lists
the card as dismissed until it sees the card over or adopts a card a relay started
while every relay holds the dismissal (which means a server ended it). Every relay
holds it when no upload is in flight and the dismissed cards each registration last accepted
are the ones the phone lists now; a card a relay starts at any other time is ended at once.
Dismissals survive the app being killed and are restored before the app requests any card.
When the app comes back, a card ActivityKit still lists as dismissed counts as a dismissal if
it showed work running or waiting (a card that says "All done" is ending anyway), no live
card for the slot came after it, and the app has not counted that card before; the app keeps the ids of the
dismissed cards it counted while ActivityKit still lists them. On the same pass it forgets
update tokens of cards ActivityKit no longer lists.

**Server.** See section 5.

## 4. Fallback

When the extension cannot verify and decrypt a push, or runs out of time, the user sees the
outer alert: title `Oppi`, body `You have a new notification.` The extension never shows
any field from a push that failed a check. Without Apple's
`com.apple.developer.usernotifications.filtering` entitlement, it cannot drop the push.
Fallback alerts share one thread (`oppi.push.fallback`) so they stack together, and the app
removes them from Notification Center when it becomes active: they open nothing.

## 5. Server behavior

- `push.mode`: `relay` (default) or `off`. `push.relays`: `[primary, standby]` HTTPS origins
  (`http` only for loopback, for local testing); default `["https://push.oppi.chaosdonkey.dev"]`.
- The server advertises `capabilities.pushNotifications = {"version": 1, "relay":
  "<primary>"}` only in relay mode.
- **`PUT /me/push-registration`** (paired device credential only):

```json
{
  "keyId": "<22 chars>",
  "publicKey": "<base64url 32 bytes>",
  "sendToken": "osp1....",
  "relay": "<primary origin>",
  "issuedAt": 1760000000000,
  "signature": "<base64url 64-byte P-256 r||s>",
  "pqKeyId": "<22 chars>",
  "pqPublicKey": "<base64url 1,216 bytes>",
  "pqSignature": "<base64url 64-byte P-256 r||s>",
  "liveActivity": true,
  "events": ["blocked", "error", "notify", "live_stream_started", "pairing_approval", "device_enrolled", "plugin_disabled", "vault_changed"],
  "suites": ["chacha20-poly1305", "aes-256-gcm", "xwing-aes-256-gcm"]
}
```

  The device key signs the UTF-8 lines, joined by `\n`:
  `oppi-push-registration-v1`, `deviceId`, server fingerprint, `keyId`,
  `base64url(SHA-256(publicKey))`, `base64url(SHA-256(UTF-8 sendToken))`, `relay`,
  `issuedAt` (decimal). The server checks that `keyId` matches the key, `issuedAt` is
  within 10 minutes of its clock, the signature verifies with the calling device's
  enrolled key, and `relay` equals its primary (`409 relay_mismatch`). It replaces the
  device's previous registration and answers `{"serverPublicKey": "<base64url 32 bytes>",
  "keyId": "<kid>"}`. The app checks the public key against the pinned fingerprint before
  storing it for the extension. In `off` mode the route answers `409 push_disabled`.
  After the signature check, a send token the primary relay answered `410` for (the server
  pruned that registration) is refused with `410 {"error":"send_token_gone"}`: the relay
  retired that permission, so the app drops the token and registers a new one. The server
  remembers the last few hundred such tokens, as hashes, in memory only; after a restart the
  next send's `410` teaches it again.
  `pqKeyId`, `pqPublicKey`, and `pqSignature` (optional, all three or none, `400` otherwise)
  register the X-Wing push key (§1). The device key signs a second message for it, the UTF-8
  lines `oppi-push-registration-pq-v1`, `deviceId`, server fingerprint, `pqKeyId`,
  `base64url(SHA-256(pqPublicKey))`, `keyId`, `base64url(SHA-256(UTF-8 sendToken))`,
  `relay`, `issuedAt`, joined by `\n`. Without it a TLS-terminating proxy could swap in its
  own X-Wing key and read every `0x03` push. It is a message of its own rather than a line
  in the first because a server that predates it rebuilds the first message exactly: that
  server ignores the three fields and keeps sealing to `publicKey`. The server checks that
  `pqPublicKey` is 1,216 bytes and `pqKeyId` matches it (`400`), and the signature (`401
  bad_signature`), and stores the key beside the X25519 key; the response does not change.
  `liveActivity` (optional boolean, `400` otherwise) says the phone shows this server's
  Live Activity; it is outside the signature on purpose: a proxy that sets it only gets
  `409 no_activity` from the relay, which follows the phone's own list (3.6), and one that
  clears it only withholds the card, as dropping the request would. The phone sends the same
  request again, with the send token the server already holds, when the setting changes.
  `events` (required array of strings, `400` otherwise) lists the plaintext `event` values
  the app can open. The server seals and sends no other event to that device, so the relay
  never carries a push the phone could show only as the fallback. It ignores names it does
  not know, and a stored registration without `events` is dropped until the phone registers
  again. Like `liveActivity`, it is outside the signature: removing an event only withholds
  pushes, as dropping them would.
  `suites` (optional array of strings, `400` otherwise) lists the envelope suites the app can
  open (§2.1): `chacha20-poly1305` (`0x01`), `aes-256-gcm` (`0x02`), `xwing-aes-256-gcm`
  (`0x03`). For each push the server seals the first of these that holds:
  1. `0x03`, when the phone listed `xwing-aes-256-gcm` and registered an X-Wing key, the
     server's runtime has ML-KEM-768 (Node 24.7 or later, or Bun's WebCrypto; a server
     without it logs `push.xwing_unavailable` once), and no relay refused `0x03` in the last
     6 hours;
  2. `0x02`, when it listed `aes-256-gcm`.

  A relay older than `0x03` refuses its envelope (`413 envelope_size` or `400 bad_envelope`,
  3.2): the server logs `push.xwing_refused_by_relay`, sends the same push once more as
  `0x02`, and seals `0x02` for 6 hours before trying `0x03` again. The app lists every suite
  it opens, never `xwing-aes-256-gcm` alone, so each of these falls back. With neither suite
  listed the server sends no alert: the registration, its keys, and its send token stay, so
  the phone gets alerts again at its next registration, which it makes on every connection.
  An app older than this field names no suite and therefore gets no alerts until it updates;
  the server cannot seal the suite that app could read. Names the server does not know are
  dropped (a newer app may list one), and omitting `suites` means none. Like `events`, it is
  outside the signature: leaving a suite out only withholds alerts, or leaves them on X25519.
  The `server.push` metric's `suite` tag names the suite each push was sealed with. Live
  Activity pushes carry no envelope beyond their top line, which follows the same choice.
- **`DELETE /me/push-registration`** forgets the calling device's registration and asks
  the relay to delete its permission.
- Revoking a device or rotating the owner token removes its registration in the same
  write and asks the relay to delete the permission.
- Per-device budget, in memory: 100 pushes per UTC day, alerts and Live Activity together,
  and 10 alerts per minute for each device, the same numbers as the relay's quota. The relay's quota is per phone and shared by every
  server that phone is paired with, so a server within its own budget can still get a relay
  `429` once other servers have used the phone's quota; the relay's answer decides. Routine events
  (`error`, `notify`, `live_stream_started`, `device_enrolled`, `plugin_disabled`, `vault_changed`) stop at 90 a day and 8 a minute; the rest
  is kept for `blocked` and `pairing_approval`, which wait on the user. Live Activity
  starts and updates stop at 70 (below). A relay `429` with
  `Retry-After` pauses that device's pushes until it passes; so does a relay `503
  relay_capacity` with `Retry-After` (section 3), the same way (per device for alerts, per
  event kind for Live Activity). A `503` without `Retry-After` is a relay failure.
- Session events, at most once a minute per session and event, except `live_stream_started`
  (below). `blocked` (Needs you): any
  session enters `blocked`, skipping devices that hold a live stream; the body names what it
  waits on (2.4). `error` (Failed): a
  top-level session goes from `working` or `blocked` to `error`, with fixed text. A failed
  model call that an automatic retry recovers never leaves `working`, so it pushes nothing;
  a run that finishes or is stopped, and a session ending, push nothing. `notify` (Agent
  message): a top-level session's agent calls the `notify` tool, which the server offers only
  while some device holds a push registration. `live_stream_started` (Live Stream Started): a
  publish began into a live stream that a session started, through `oppi stream add` or
  `oppi stream show` in its tool call, or a plugin publishing from it; once per session and
  stream while the server runs, so a reconnect or the session's next publish sends none.
  Streams the owner started send nothing. `error`, `notify`, and `live_stream_started` go to
  every registered device, present or not; the app hides one while that session's chat is on
  screen.
  `pairing_approval` when a pairing waits
  for approval and `device_enrolled` after each enrollment (never to the new device). See
  [onboarding](../../docs/onboarding.md) for when pairing needs approval.
- Vault events (`vault_changed`) share the routine limit above (90 a day and 8 a minute per
  device). The server rate-limits `vault_changed` per provider on a 60 s window: within a poll it
  keeps the last change of each kind ordered by last occurrence so the newest alert reflects the
  final state, and any alert held back during a provider's 60 s window sends its newest held kind
  on the first poll after the window ends. A single poll sends at most 3 individual provider alerts
  and folds any excess into one fixed summary alert (`providerId: "summary"`), so a burst across
  many providers cannot consume the whole per-minute routine limit in one poll.
- Sends go to the primary; network errors, timeouts, and `5xx` move to the standby. A `410`
  from the primary removes the device's registration; a `410` from the standby does not,
  because a standby may not share the primary's permissions.
- `collapseId` = base64url of the first 16 bytes of
  `HMAC-SHA256(key = SHA-256(sendToken), "oppi-push-collapse-v1\n" + key)`, where `key` is the
  `sessionId` for `blocked` and `error`, `notify:<sessionId>` for `notify` (so a later
  question never replaces a message the user has not read), `live_stream:<sessionId>` for
  `live_stream_started`, `pairing:<approvalId>` for
  `pairing_approval`, `device:<deviceId>` for `device_enrolled`, `plugin_disabled:<plugin>` for
  `plugin_disabled`, and `vault_changed:<providerId>` for `vault_changed` (using `summary` for the
  capped-poll summary alert): stable per device and subject, unlinkable across
  devices.
- Fail closed: the relay client accepts only a sealed-envelope type that only the sealing
  function constructs. No code path builds an APNs payload or a relay body from plaintext.
- Live Activity (3.6), for devices whose registration has `liveActivity: true` and that
  hold no live stream (a present app drives its own card; the server never drives it at the
  same time). One card per server for all its agents. Counts are per thread (a top-level
  session with all its subagents): a thread waits on the person while any session in it has
  program status `blocked`, else runs while any is `working`, so a lead idling while its
  subagents work counts as running, once. A thread shows on the card once it has run a
  minute, or at once when it waits, so a run under a minute never shows; it stays until
  nothing in it has worked or waited for 2 minutes, then counts as `finished` (work that
  resumes before then never stopped). `needsYou` and `running` count the threads that show.
  The card lasts from the first thread that shows until 10 minutes after the last one
  finished with none shown since: meanwhile it says "All done" (`finished` only), then it
  ends and the finished count starts over. `since` is when the longest wait began while
  anything needs you, else when the longest-running thread began; `top` is the Needs you
  alert of the session that has waited longest, sealed to each device that can open it
  (it listed `blocked` and a suite the server seals, chosen as for an alert), the same text
  the alert carries (2.4).
- The server folds session changes into the card 5 s after the last one, and no later than
  10 s after the first, so a burst is one push. It pushes only when what a device's card
  shows would change. Two pushes to a device are at least 20 s apart (the relay takes 3 a
  minute). Something new waiting on the person (`needsYou` rises above what the card shows,
  or a session the card did not count as waiting now waits longest) goes as an `urgent`
  update as soon as that allows. Any other update, a wait that ends included, waits until 5
  minutes after the device's last push and carries the card as it is then: the person is most
  often in the app answering, and each push shares the phone's daily 100 with its alerts.
  No push alerts: the card's start alert is Apple's (below), and the Needs you push is the
  one alert. Each `start` and `update` sets `staleAfter` to 2 hours, and a card that shows
  work and had no push for 1 hour 45 minutes gets its card again, so it dims only when the
  server goes quiet.
- Per device the server tracks whether a card exists: none (a `start` when a thread that
  runs shows; waiting alone has its alert, and a start would be a second), unknown (the app
  drove it, or the server restarted with no saved card), live (started by this server), or
  gone (the relay has no card to reach). The card going ends it from any state but gone.
  Any `409 no_activity` makes the device gone, except an `end`'s (there was nothing to end,
  so none) and an `update` to a card the app drove. While something runs, the app may never
  have reported that card's token, so the server tries one `start`; with nothing running
  (only waits or "All done"), the device becomes none, and the next running work starts a card. A gone device gets
  nothing, not even an `end`, until it holds a live stream again: the app starts its own card
  there and lifts its dismissal. Every card is ended and started again
  by 8 hours from the earliest it can have started, while work goes on: when this server
  started it; for an unknown card, the latest of the time the card last came up,
  this server's last start, and 8 hours before the server lost track; an `end` answered `409`
  then makes the device gone, as a start could sit next to a card the person sees. The server
  saves each `live` or `unknown` card's start, and each gone device, in
  `<dataDir>/live-activity-state.json`; after a restart a
  saved card under 7.5 hours old keeps that start and gets an `update` at the reconcile, a
  gone device stays gone, and any other card is ended and, while work goes on, restarted. A
  stop the person asked for
  (`oppi server stop` or `uninstall`, which leave a `server-stop-requested` marker, or Ctrl-C
  of a foreground serve) sends each away device whose card may be up one best-effort `end`,
  about 3 seconds in all; an ordinary restart sends none. Revoking a device or rotating the
  owner token sends the same best-effort `end` (3 seconds at most) before releasing the
  permission. When a device leaves, the server assumes its card shows the current card, unless
  it changed in the 2 minutes before (a suspended app may have missed that), and then sends;
  the card's 2 hours before it dims count from then. A minute after
  startup it reconciles each device once. Network failures retry after 5 minutes; a `429`, or a
  `503 relay_capacity` with `Retry-After`, waits it out, apart for an `end` and for a `start` or `update`: a day's quota
  that stops updates does not hold back the `end`. Budget: the device's daily 100, shared with
  alerts; `start` and `update` stop at 70, so 30 stay for alerts, and a `start` needs two free
  slots under 70 (its own and its `end`'s). An `end` is never refused for the day's 100 but
  has an overdraft of 8 (so 108), and waits out only its own `429`. The server counts a send only when the relay counted it:
  delivered, `502 apns_unavailable` (APNs failed after the relay charged it), and `429`; a
  network failure, a timeout, another `5xx`, a `503 relay_capacity`, or a `409 no_activity`
  does not count. The relay charges before APNs, so a `409` for a token APNs retired still
  uses one of its slots, and it can run a little ahead of this count.

## 6. Threat model

| Party | Can | Cannot |
| --- | --- | --- |
| Relay operator, Cloudflare | See APNs tokens, environments, IP addresses (of the phone on its own relay calls, of each server when it pushes), request paths and times, push timing, collapse IDs, and whether a registration is attested. Drop, delay, or duplicate pushes. Send pushes that show the fixed fallback text. | Read content; forge content (Ed25519); replay accepted pushes (`enc` ledger and freshness; one exception after a phone clock correction, §2.5 step 7); learn content length (fixed size); learn urgency or session grouping (set inside the ciphertext). |
| Apple (APNs) | Same metadata as the relay, minus server addresses. | Same as the relay. |
| Network attacker between app and server, including a TLS-terminating proxy | See the push public keys and send token. Strip the X-Wing key or its suite name from the registration, so the server seals `0x02` (Post-quantum, below). | Substitute any of them: the device key signs all three. |
| Holder of a stolen send token | Push fallback-text alerts to one device until the token is revoked. | Read or forge content. |
| Another paired server | Push to the phone with its own token. | Decrypt or forge pushes for other servers: keys are per server. |
| The Oppi server | Everything; it is the source. | n/a (trusted) |

### 6.1 Practical threats, most severe first

End-to-end encryption protects what a push says. It does not decide which alerts reach the
Lock Screen. These are the threats that remain, ranked by how much harm they can do in
practice.

1. **Forged plaintext alerts (phishing).** Whoever holds the team's APNs key, or controls the
   relay deployment or its Cloudflare account, can send APNs any payload, including an alert
   without `mutable-content`. iOS shows that alert as sent; the extension never runs, so no
   signature check applies. The text can say anything, for example "Approve the deploy now".
   Encryption cannot prevent this. Mitigations:
   - key and account hygiene for the relay operator: a topic-specific APNs key kept only as a
     deployment secret, and a hosting account protected by a phishing-resistant second factor;
   - **app invariant: nothing in an alert the extension did not open can act.** Session
     notification categories register no actions, and a tap only opens Oppi to the session;
     it never approves, answers, or replies. A forged alert can mislead a person, but tapping
     it cannot act on anyone's behalf.
   - The new-device pairing alert has two actions, both needing the device unlocked.
     **Approve** only opens Oppi, whose approval sheet shows the requests the server lists and
     approves one only after device authentication. **Deny** acts without opening Oppi, so
     it acts only on an alert that carries the extension's tag: `userInfo` `actionKeyId` (the
     push key's `kid`, base64url) and `actionTag` = base64url `HMAC-SHA256(key, UTF-8
     serverId + "\n" + approvalId)`, where `key` = HKDF-SHA256 (no salt, info
     `oppi-push-action-v1`, 32 bytes) of the push private key that opened the push: the raw
     X25519 key, or the 32-byte X-Wing seed.
     The app checks it with the push key it holds for that `kid` and server; without a valid
     tag, Deny does nothing. The relay and APNs never hold a push key, so they cannot tag an
     alert. Any new notification action that acts needs the same check.
2. **Fallback spam.** A leaked send token or a hostile relay can push the fixed fallback alert
   ("Oppi: You have a new notification.") to one device. It carries no attacker text. Relay
   quotas bound a leaked token (§3.3: daily and per-minute limits per registration); revoking
   the device or turning push off ends it. A hostile relay is not bound by its own quotas, but
   it can already do worse (threat 1). Apple's `com.apple.developer.usernotifications.filtering` entitlement, if
   granted, would let the extension drop such pushes instead of showing the fallback (§4).
3. **Agent-written text.** A `notify` alert carries words the session's model chose, and so
   can a `blocked` alert's body (an `ask` question, or a dialog title an extension built from
   the model's input); the model may have read hostile content. The alert is genuinely from the server (signed) but
   its text is not vetted: it can ask the user to do anything. It always names its session
   (subtitle; the server shortens the body rather than drop the name), the tap invariant above still holds (it only opens that session), and the
   per-session throttle and device budget bound how many there can be.
4. **Lock Screen exposure.** Someone holding the phone can read a decrypted alert on the Lock
   Screen. App Lock and scoped locks remove the session name and an agent's words (§2.6); iOS **Settings →
   Notifications → Show Previews → When Unlocked** hides alert text until the phone is unlocked.
5. **Push key theft (out of scope).** Each private push key is a keychain item with
   `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`: it never moves to another device
   through a backup or iCloud Keychain, and only Oppi and its extension can read it. Taking it needs full device compromise, and
   an attacker with that can already open Oppi itself.

**Metadata that leaks by design:** device APNs token and environment; IP addresses, of the
phone on each of its own relay calls (registering, adding a server, syncing a card) and of the
sending server on each push; the request path, which names the phone's opaque registration
id; the time of each push and card sync; one fixed size per suite (which tells only the
suite, as byte 0 does); the collapse ID's per-device-and-session linkability; the attested
flag; registration and permission counts.

**Post-quantum.** The threat is "record now, decrypt later": someone who keeps envelopes
today and has a quantum computer one day. What a push says is safe from that only in `0x03`.

- **Post-quantum:** `0x03` envelopes, alerts and the Live Activity's top line alike. X-Wing
  combines ML-KEM-768 (FIPS 203) with X25519, so an envelope stays closed while either one
  holds: a break of ML-KEM alone costs nothing, and neither does a quantum computer alone.
  The server seals `0x03` whenever the phone registered an X-Wing key and the server can
  (§5).
- **Not post-quantum, and never will be:** every envelope sent as `0x01` or `0x02` (X25519
  alone). That covers pushes from before the update, to an app that registers no X-Wing key,
  from a server older than `0x03` or on a runtime without ML-KEM, and those sealed during the
  6 hours after a relay refused `0x03`. Whoever recorded one can read it once a quantum
  computer exists; no key rotation changes that.
- **Downgrade:** an active attacker on the paired channel (a TLS-terminating proxy) can strip
  the three `pq` fields or `xwing-aes-256-gcm` from the registration. The relay's operator,
  who sees every envelope, can refuse each `0x03` one (§5): the server falls back and tries
  `0x03` again only every 6 hours, logging `push.xwing_refused_by_relay` each time. Either
  way the server seals `0x02`, the classical protection, not less, and the phone cannot tell
  an attack from an ordinary fallback; noticing it would need a statement from the server that
  the phone checks. The proxy cannot swap the X-Wing key: `pqSignature` covers it.
- **Signatures stay classical:** the server's Ed25519 envelope signature and the device's
  P-256 registration signatures. Forging one needs a quantum computer at the time of the
  attack, so recording them gains nothing. A post-quantum signature does not fit: ML-DSA-65's
  3,309 bytes would put the APNs payload over Apple's 4,096-byte limit.
- **Outside the envelope:** the metadata above, and the Live Activity's counts and timer
  (below), are protected on the wire only by the TLS of each hop, whatever key exchange it
  negotiates. The relay and Apple read them in the clear.
- **Strength:** X-Wing fixes ML-KEM-768, NIST category 3; CryptoKit has no HPKE hybrid with a
  larger ML-KEM. A stronger KEM, or a final X-Wing RFC whose bytes differ from the draft,
  would be a new `version`, and the app would keep opening `0x03`.

**Live Activity metadata, by design:** the relay sees each Live Activity push's counts,
finished count, timer start, whether it is urgent, and timing (not stored), the phone's
push-to-start and update tokens, the per-server slots and which permission may drive each, and
when each update token arrived; Apple sees the same, the slot, and the fixed start alert. The
top line is an envelope like any alert's: neither can read it. A stolen send token can set a
phone's card to false counts and a false timer, within the Live Activity quota, for the server
it was minted for, while the phone lists its permission for that card; it cannot forge a top
line, which the phone opens only when the server's key signed it.

**Out of scope for v1:** notification rules, a delivery log, a standby on
another cloud, and the independent cryptographic review.

## 7. Test vectors

`protocol/push/vectors/` holds vectors written only by explicit commands
(`cd server && npm run push:vectors:update`, which runs
`protocol/push/scripts/generate-vectors.sh`, and `npm run push:canary -- --write-capture`):

- `cryptokit-hpke.json`: HPKE ciphertexts sealed by CryptoKit to a test X25519 key in
  `0x02`'s suite, and in its `xwing` section to a test X-Wing key (from a fixed seed) in
  `0x03`'s; the server suite opens both. Its `recipient` test keys of both kinds are the ones
  the canary run registers.
- `server-envelopes.json`: envelopes sealed and signed by the server code, `0x02` at the top
  level and `0x03` under `xwing`; the Apple tests verify and open them with both recipients'
  keys and check that each negative case of either section fails for its named reason. Also
  the bytes of both registration signatures that both sides must build.
- `canary-capture.json`: APNs payloads the Node relay produced in the canary run; the Apple
  tests decrypt them back to the canaries and check that tampered, replayed, wrong-key, and
  oversized copies show the fallback. The last payload was sealed after the server forgot the
  registration and the phone registered the same push key again; it must open too. These were
  captured before the server moved to AES-256-GCM, so they are `version` `0x01`, and they stay
  that way: they are the Apple tests' proof that the app still opens a suite the server no
  longer seals with.

Ordinary tests never rewrite them.

The server's HPKE code (`server/src/push/hpke.ts`, Node's built-in `crypto` only) is also
checked against the CFRG's published vector for this suite in base mode, mode 0, kem 32, kdf
1, aead 2 (`server/tests/fixtures/hpke-cfrg-x25519-aes256gcm.json`). RFC 9180 Appendix A
carries no X25519/AES-256-GCM vector (A.1 is X25519/AES-128-GCM, A.6 is P-521/AES-256-GCM);
the fixture's source is the file the RFC's own appendix values come from. Its X-Wing code is
checked against the HPKE working group's vector for KEM `0x647a` with HKDF-SHA256
(`server/tests/fixtures/hpke-wg-xwing-hkdf-sha256.json`): the public key from the seed, and
the shared secret from `enc`. No published vector has X-Wing with AES-256-GCM, so the
CryptoKit vectors close that gap, as they do for `0x02`. ML-KEM encapsulation takes no
randomness from the caller, so the server's sealing is proven by CryptoKit opening it, not
by a known answer. Regenerating needs macOS 26 or later (CryptoKit X-Wing) and Node 24.7 or
later.

## 8. Canary proof

`cd server && npm run push:canary` (needs `npm ci` in `relay/`) runs real server sealing
through the real relay, both the Node adapter in capture mode and the Cloudflare adapter in
the local Workers runtime, to a mock APNs. The phone registers as the app does, with both
push keys and every suite, so every alert and the Live Activity's top line must arrive as
`0x03` and open with the X-Wing key. Session name, session ID, and workspace ID are
canary strings. The run fails if any canary appears, raw or base64, base64url,
hex, UTF-16, or JSON-escaped, in the relay's input, logs, storage, or APNs output, or if any
captured envelope is not `0x03` or does not open back to them. It does not contact real APNs
or Cloudflare.
