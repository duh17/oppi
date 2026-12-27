# Running the server

> **With an Oppi server.** On Pi Roam: [Oppi for Pi Roam](pi-roam.md).

For the person who operates an Oppi server: configuration, restarts and updates, voice backends, push, the auth module, a reverse proxy, and uninstalling. To install, see [Get started](onboarding.md). 0.61.0 is the server's last planned version, and app 1.3.0 is the last that works with it: [what this means for you](pi-roam.md#i-have-an-oppi-server).

- Config file: `~/.config/oppi/config.json`
- Data directory: `~/.config/oppi/` (change it with `OPPI_DATA_DIR` or `--data-dir`)

## Config

```bash
oppi config show
oppi config get asr.sttEndpoint
oppi config set images.autoResize false
oppi config validate
```

Paths use dot notation. `oppi config set` with no arguments lists the supported keys and their values. Most keys take effect after `oppi server restart`; switches in the app's Server Settings apply at once.

| Key | Sets |
|---|---|
| `host`, `port` | The listen address. With `host` unset, the server listens on loopback and this machine's Tailscale addresses, not the local network. `0.0.0.0` serves the local network too. `oppi pair` needs a Tailscale HTTPS name (`tls.mode=tailscale`) or an explicit `host`; see [Reach the server from the phone](onboarding.md#reach-the-server-from-the-phone). |
| `tls.mode` | `disabled`, `self-signed`, `tailscale`, or `manual` |
| `publicUrl`, `proxy.trustedPeers` | The phone-facing origin behind a [reverse proxy](#reverse-proxy) |
| `runtimeEnv.<NAME>` | An environment variable for sessions and the server, such as a provider API key. Stored in plain text. |
| `asr.*`, `tts.*` | [Voice](#voice) backends; see also [Models for each job](#models-for-each-job) |
| `push.mode`, `push.relays` | [Push](#push) |
| `features`, `features.<name>` | The [feature switches](settings.md#feature-switches): `schedules`, `mcp`, `liveStreams`, `providerAuth` |
| `experimental.serverDurable` | `true` starts new sessions on the [durable engine](sessions.md#durable-sessions); unset or `false` (the default) starts every new session on Classic |
| `experimental.localPhoneMcp` | Experimental phone tools for local MCP clients, off by default (unset or `false`): `true` (then restart) lets a program of yours on this Mac, such as Pi Roam, call your iPhone's [phone tools](phone-tools.md#local-mcp-clients) through `oppi mcp phone`. Requests go over the owner's local socket only, never the network, and the iPhone asks about each call. While off, `oppi mcp phone` exits with an error |
| `profile` | `durable-only` runs [only durable sessions](sessions.md#durable-only-servers), for a cloud deploy: no Classic, Incognito, terminal Pi session import, or Oppi Mirror. Unset (the default) runs everything |
| `serverMetrics.enabled` | Sample CPU, memory, disk, and GPU for the app's **Server Metrics** page |
| `uploadStore.maxFileBytes`, `uploadStore.maxTurnBytes` | [Attachment](#attachment-uploads) caps |
| `images.autoResize` | Phones resize images over 2000 px before upload (default `true`) |
| `fileEditing.hostFiles` | Let paired devices edit [home files](viewers.md#home-files) (default `true`) |
| `terminal.hostShell` | Whether this host has a shell paired devices can reach (default `true`). `false` hides the folder Terminal entry points in the app; it is not an access control. |
| `liveStreams.rtmpPort` | The port [live streams](live-streams.md) are published to on `127.0.0.1` (default `1935`) |
| `auth.tailscalePairing` | Tailscale pairing (default `true`) |
| `auth.module` | An [auth module](#auth-module) |
| `providerQuotas.openaiUseCodexPlan` | [Provider quotas](provider-quotas.md#openai) |

The full list is in [config-schema.md](../server/docs/config-schema.md). Do not put pairing secrets or provider credentials in the file: use `oppi pair` and the app's **Providers** screen.

## Restart

`oppi server restart` interrupts running sessions. They resume when the server is back ([After a server restart](sessions.md#after-a-server-restart)).

To wait for running turns to finish first:

```bash
oppi server restart --drain                 # waits at most 10 minutes
oppi server restart --drain --max-wait 30m
oppi server restart --status                # show a pending restart
oppi server restart --cancel
```

While a restart is pending:

- Busy sessions finish their current turn.
- New prompts and follow-ups are held and delivered after the restart, in order. Steering a running turn still goes through.
- Incognito sessions refuse new messages, because they do not come back.

At the deadline the server restarts anyway.

## Update

- **Installer install:** run the [installer command](onboarding.md#install) again.
- **Global npm install:** `oppi update`, or **Update** in **Server Settings → About This Server**. The server installs the new version, restarts, and the app reconnects.
- **Source checkout:** `git pull && npm install && npm run build`. A checkout linked as the global `oppi` can **Rebuild & Restart** from About This Server.

For an install the app cannot update, such as an installer install, About This Server shows the command to run on the host instead.

About This Server reads **Update Available** when a newer `oppi-server` is on npm, **Rebuild Available** for a linked source checkout with changes the running build lacks, and **Server Outdated** when the app needs a newer server than is installed.

## Models for each job

Which model does each job is a value in a file on the server, and the server reads it as the last column says. In the app, the star in a chat's model picker sets the default model, and **Save as Default** in a Classic chat's thinking menu the default thinking; the rest changes here.

| Setting | File | Key | Example | Takes effect |
|---|---|---|---|---|
| Default model | `~/.pi/agent/settings.json` | `defaultProvider` and `defaultModel` | `"anthropic"` and `"claude-sonnet-5-5"` | Next new session |
| Default thinking | `~/.pi/agent/settings.json` | `defaultThinkingLevel` | `"high"` | Next new session |
| Models shown in the picker | `~/.pi/agent/settings.json` | `enabledModels` | `["anthropic/*", "openai/gpt-5*"]` | Next time the picker loads its list; an open session accepts a newly shown model after `/reload` |
| Titles model | `~/.pi/agent/auto-name.json` | `model` | `{ "model": "anthropic/claude-haiku-5-5" }` | Next new session |
| Suggestions model (durable sessions only) | `~/.pi/agent/composer-suggestions.json` | `model` | `{ "model": "anthropic/claude-haiku-5-5" }` | Next reply, in open sessions too |
| Speech to text | `~/.config/oppi/config.json` | `asr` | `{"provider":"xai"}` | Server restart |
| Read aloud | `~/.config/oppi/config.json` | `tts` | `{"provider":"xai","voice":"eve"}` | Server restart |
| Live Voice | `~/.config/oppi/config.json` | `asr.liveVoiceBackend` | `grok-voice` | Next call |

**Edit the `~/.pi/agent` files by hand**, and keep their other keys: `oppi config set` refuses them. **Set `asr`, `tts`, and any key under them with `oppi config set`**; [Voice](#voice) has the values for each service. It asks for a restart after each of them, but Live Voice needs none. Speech to text and read aloud can change before the restart, when the server saves a setting of its own.

- **Default model:** `defaultModel` is the id without its provider. When `enabledModels` hides the default, a new session starts on the first model it does list.
- **Default thinking:** `off`, `minimal`, `low`, `medium`, `high`, `xhigh`, or `max`. A level in the model's `enabledModels` pattern (`anthropic/*:high`) wins over the model's entry in `modelThinkingLevels`, and both win over the default.
- **Models shown in the picker:** a pattern limits only the providers it names; every other provider shows all its models. Remove the key, or set `[]`, to show everything. [Rules](../server/docs/model-selection.md#pi-enabledmodels-scopes-providers).
- **Titles and suggestions:** each works only while its extension is on (`oppi extensions enable auto-name` or `composer-suggestions`); a session already open gets suggestions when it is next opened or after `/reload`. Without a `model`, each uses a small model of the session's provider, or the session's own model when there is no small one. OpenAI Codex sessions get neither without a `model` of another provider. A model that is not available gives nothing but a line in the server log.
- **Changing the voice service:** set `asr` or `tts` as one JSON object. It replaces the whole object, so name every key to keep. `asr.provider` or `tts.provider` alone is refused when the change is to or from `xai` and an address is set, because that address belongs to the old service; the refusal prints the whole-object command to run. `asr.sttEndpoint` or `tts.endpoint` alone keeps the provider, so with `xai` the new address counts as your own proxy to xAI. An empty value (`""`) is refused, so it cannot clear a key.
- **Turning one off:** `oppi config set tts '{}'` turns off read aloud. `asr '{}'` turns off speech to text and, with it, Live Voice; to keep Live Voice, name it: `oppi config set asr '{"liveVoiceBackend":"grok-voice"}'`.
- **Speech to text off Yuwp, Live Voice still on it:** put `"liveVoiceBackend":"yuwp"` in the same object, or Live Voice turns off. With `modelProvider`, keep Yuwp's address in `sttEndpoint`. With `xai`, leave `sttEndpoint` out; Live Voice then uses only the Yuwp at `http://localhost:7936`. With a keyless `openai` server it cannot stay: `sttEndpoint` is that server, and Live Voice would call it too.

```bash
oppi config set asr '{"provider":"openai","modelProvider":"openrouter","sttModel":"openai/whisper-large-v3-turbo","sttEndpoint":"http://127.0.0.1:7936","liveVoiceBackend":"yuwp"}'
oppi config set asr '{"provider":"xai","liveVoiceBackend":"yuwp"}'
oppi server restart
```

## Voice

Three features use a voice backend. The app offers each only while its backend is ready. **Server Settings → About This Server → Voice** shows the state of each: **Ready**, **Checking**, **Not reachable**, **Needs sign-in**, or **Not set up**.

| Feature | Config | Backends |
|---|---|---|
| Server dictation | `asr.provider`, `asr.modelProvider`, `asr.sttEndpoint`, `asr.sttModel`, `asr.language` | A Yuwp-compatible streaming endpoint, `asr.provider: xai` with your xAI credential, or `asr.provider: openai` with any OpenAI-compatible host (OpenRouter, OpenAI, Groq, a local speaches/mlx-audio server) |
| Read aloud | `tts.provider`, `tts.modelProvider`, `tts.endpoint`, `tts.model`, `tts.voice`, `tts.language`, `tts.sampleRate`, `tts.responseFormat` | `yuwp`, `openai` (OpenAI-compatible `POST /audio/speech`, streamed PCM or a decoded WAV), or `xai` |
| Live Voice | `asr.liveVoiceBackend`, `asr.fishRealtimeEndpoint` | `yuwp` (uses `asr.sttEndpoint` when dictation is on Yuwp; set explicitly, else a Yuwp on its default port; speaks with `tts`), `grok-voice`, `fish-realtime` (Yuwp's local realtime socket), or `openrouter` (uses the `asr` and `tts` models while those jobs are on OpenRouter, else default ones) |

```bash
# Dictation: choose one backend. Each line replaces all of asr; to keep a key, such as
# liveVoiceBackend, add it ("Changing the voice service" above).
oppi config set asr '{"provider":"http","sttEndpoint":"http://127.0.0.1:7936"}'
oppi config set asr '{"provider":"xai"}'
oppi config set asr '{"provider":"openai","modelProvider":"openrouter","sttModel":"openai/whisper-large-v3-turbo"}'

# Read aloud: choose one backend. Each line replaces all of tts.
oppi config set tts '{"provider":"yuwp","endpoint":"http://127.0.0.1:7938","voice":"elena"}'
oppi config set tts '{"provider":"xai","voice":"eve"}'
oppi config set tts '{"provider":"openai","modelProvider":"openrouter","model":"microsoft/mai-voice-2.1-flash"}'

# A keyless local OpenAI-compatible server takes the base URL including /v1
# Add responseFormat wav for a host that only returns WAV; its header sets the rate.
oppi config set asr '{"provider":"openai","sttEndpoint":"http://127.0.0.1:8000/v1"}'
oppi config set tts '{"provider":"openai","endpoint":"http://127.0.0.1:8880/v1","responseFormat":"wav"}'

oppi server restart
```

- Dictation and read aloud need a restart. Live Voice reads its config at each call.
- An `openai` backend with `modelProvider` reads **Ready** when that Pi model provider has a credential; there is no network probe. Its target is the provider's origin, such as `https://openrouter.ai`, so About This Server and AI-sharing consent show where audio goes; a local server's target is its own origin, which the app shows as a speech service on your server's computer.
- A `modelProvider` whose base URL is not `http(s)` reads **Not set up**.
- A `modelProvider` the server does not know (a typo, or a provider an extension has not registered yet) reads **Not set up** with `Unknown model provider <id>`, so the app never offers a backend that would fail when it connects.
- An HTTP backend counts as reachable when its origin answers any HTTP response, so a wrong path still reads **Ready** and a wrong port reads **Not reachable**. A cloud backend reads **Ready** once it has a credential.
- With `xai`, `asr.sttEndpoint` and `tts.endpoint` are for your own proxy to xAI. When that address is Yuwp's, the server does not send your xAI credential there: the feature reads **Not set up** with the command that fixes it, and the log says so once. The server knows the address is Yuwp's when another voice job is set to use it as Yuwp, or when it answers `GET /v1/info` as Yuwp does. It asks without a credential. One gateway that serves both Yuwp and xAI is refused too when both use the very same address; give each its own path or port. Any other address counts as your proxy, so check it when you edit `config.json` by hand.
- Server dictation through `openai` has no live partials: text appears after each pause, about 800 ms plus one transcription request. Cancelling a take aborts uploads in flight.
- Read aloud through `openai` requests `pcm` and streams it as the host produces it. `tts.sampleRate` is the playback rate, 24000 mono by default; set it to what your host's `pcm` returns. A host without `pcm` keeps working with `tts.responseFormat: "wav"`: the complete WAV is decoded and its own rate is used. Configs migrated from `http` keep `wav`.
- A cloud `openai` host requires `tts.model` and usually `tts.voice`. Without a model, read aloud reads **Not set up** instead of offering a control whose every request would fail.
- The OpenAI adapter's endpoint is a base URL **including `/v1`**. An existing `tts.provider: http` config is migrated once to `openai`, with `/v1` added to its endpoint (no dual-read of `http`).
- Live Voice on `yuwp` checks Yuwp's Live Voice route (`/v1/realtime`) instead of the origin. A Yuwp from before that route still serves dictation, but Live Voice reads **Not reachable** with "Update Yuwp" until Yuwp is updated.
- When the server offers no dictation backend, the mic records on-device even with the engine set to **Server**.
- A voice extension reads its own endpoint from `runtimeEnv`, for example `oppi config set runtimeEnv.TTS_BASE_URL http://127.0.0.1:7937`.

Details: [Dictation / ASR](../server/docs/asr.md) and [Voice replies / TTS](../server/docs/tts.md).

### Dictation Dictionary

Short lists of names and terms that help dictation, for all workspaces or one. Edit them in **Server Settings → Dictation Dictionary**, in Workspace Settings, or from the host:

```bash
oppi dictionary list
oppi dictionary add --phrase 'Project name'
oppi dictionary add --workspace <id> --phrase 'Workspace term'
```

The lists are hints, not guaranteed corrections. On-device dictation uses them without sending them anywhere: Apple's transcriber takes them as hints. The phone keeps a copy of the last list it read for each workspace, so on-device dictation still has the phrases when the server is slow or out of reach. For server dictation, the phone sends phrases to the server and its speech provider only after **Send Selected Phrases to Server Dictation** in **App Settings → Voice & Dictation**. Live Voice on the `yuwp` backend always sends the call's phrases with its audio.

## Push

Push needs no server setup. The server offers it through Oppi's relay and sends nothing until a device [turns it on](notifications.md).

| Key | Value |
|---|---|
| `push.mode` | `relay` (default) or `off`. `off` hides the phone's push switch for this server. |
| `push.relays` | `[primary]` or `[primary, standby]` HTTPS origins. Default `["https://push.oppi.chaosdonkey.dev"]`. |

Only Oppi's relay reaches App Store and TestFlight builds, because a relay needs the Apple push key of the team that signs the app. Set `push.relays` only if you build and sign Oppi yourself, and then run the relay from [`relay/`](../relay/README.md). The design and threat model are in [protocol/push/spec.md](../protocol/push/spec.md).

## Attachment uploads

Attachments have no fixed size limit. An upload of up to 64 MB only has to leave 1 GB free on the upload volume; a larger one has to leave 2 GB or 5% of the volume free, whichever is larger. To set a cap, in bytes:

```bash
oppi config set uploadStore.maxFileBytes 10737418240   # 10 GB per file
oppi config set uploadStore.maxTurnBytes 21474836480   # 20 GB per message
```

Uploads are copied into the workspace's `.pi/attachments/` when the message is sent.

## State store

On a server whose disk does not last, such as a container that sleeps or is redeployed, keep its state in a state store. Set it in the server's environment, not in `config.json` (which is part of the state the store keeps):

```bash
OPPI_STATE_STORE_URL=https://state.example.com/oppi
OPPI_STATE_STORE_TOKEN=<token>   # if the store wants one; sent as a bearer token
```

Then restart the server.

- **Durable chats** write every change to the store as they go, so a lost disk loses nothing from them. Classic sessions stay on this disk.
- **The rest of the server's state** (settings and paired devices in `config.json`, the identity keys, the chat list, saved Agents and schedules, pins, workspaces, plugin data, icons, and chat attachments) is copied to the store every 2 seconds and when the server stops. A server that starts on a new disk copies it back before it serves; chat attachments come back when they are first opened. A hard kill loses at most the last 2 seconds of it.
- **Not in the store:** Pi's agent folder (provider keys, models); workspace folders and worktrees; and what the server rebuilds, such as the search index, which a new disk builds again.
- **Set it on a new server.** Chats already kept on this disk do not move to the store, and do not open while it is set.
- **One server per store.** A server that starts on the store takes it over: an older one still running (an overlapping deploy) stops writing to it, its chats stop with an error, and it cannot take them back, even after an in-place restart.
- **URL:** https, or http only to this machine. For a hop that never leaves your provider and has no TLS endpoint, such as a Cloudflare container's own Worker on `http://state.oppi.internal`, also set `OPPI_STATE_STORE_ALLOW_HTTP=1`: plain http sends your chats and keys unencrypted, so set it only for such a hop. A URL the server cannot use stops it from starting.
- **Failures:** a server that cannot read the store at start does not start, rather than serve an empty disk. While it runs, a durable chat whose write fails is reopened a few times over about 6 seconds; if the store is still away, the chat stops with the error. Resume it once the store answers: it continues from its last stored change, and a reply the failure cut off shows as stopped. Copies of the other state are retried every 2 seconds.

The store speaks a small SQL-over-HTTP protocol, described in [`server/src/state-store/remote-sqlite.ts`](../server/src/state-store/remote-sqlite.ts). To run the reference store on a machine with a lasting disk: `OPPI_STATE_STORE_TOKEN=<token> npm run state-store:reference -- --dir <folder> --port <port>` in `server/` (it listens on 127.0.0.1; `--host` changes that).

## Auth module

`auth.module` is the absolute path of an ES module that adds your own policy to network access. It exports one or both of these functions; each can be async:

```js
// Admit or refuse every network request, before the device token is checked.
export function gate(req) {
  // req: { transport: "http" | "ws", method, path, headers, clientIp? }
  return req.headers["cf-access-jwt-assertion"] ? { allow: true } : { allow: false, status: 403, reason: "Forbidden" };
}

// Approve a pairing that has no invite: POST /pair with { devicePublicKey, deviceName, credential }.
export async function approvePairing(req) {
  // req: { method: "custom", deviceName, devicePublicKey, keyThumbprint, credential, clientIp?, headers }
  return req.credential === process.env.MY_PAIRING_SECRET
    ? { allow: true, source: "my-sso" }
    : { allow: false, reason: "bad credential" };
}
```

- The module loads once at startup. If it cannot load, the server keeps running but refuses every network request; it never falls back to running without the module. The local `oppi` CLI keeps working, so you can fix the path.
- A gate that throws refuses the request.
- An approved custom pairing still alerts the other devices and waits for [approval](onboarding.md#more-devices) on one of them.
- Device keys, access tokens, revocation, and the local CLI's socket are not pluggable.

## Pairing codes

On a public server, `oppi pair --code` lets a device pair by typing the server address and a 12-character code. The phone reaches that address without a certificate pin, so the server needs an HTTPS origin the phone already trusts ([Pair by code](onboarding.md#pair-by-code)).

```bash
oppi pair --code                                   # 10 minutes, single use
oppi pair --code --ttl 14d --preapproved --name "App Review" --json
oppi pair --code --ttl 7d --preapproved --max-uses 3  # up to 3 devices
oppi pair --code --revoke                          # clear the code
```

- **Output.** The code prints only in a terminal. `--json` writes `{code, address, expiresAt, preapproved, maxUses}`. `--name <label>` lists the device under that label.
- **Guessing.** A code carries 60 random bits. `POST /pair/code` answers every wrong, expired or used code with the same `404 invalid_code`, allows 10 tries a minute per source, and five wrong codes block that source for 2 minutes. A code has no failure count of its own, so a stranger guessing cannot use up the code you gave someone.
- **Storage.** The server keeps only a hash of the code and never logs it.
- **Uses.** A code pairs one device unless `--max-uses <n>` (1 to 10) lets it pair more. Each device that `/pair` accepts or queues for approval spends one use; fetching the invite does not, so a retry still works. The count is kept under the same lock that accepts the device, so devices pairing at once never exceed it. Each device gets its own identity, listed and revoked on its own in `oppi devices list`. A device key the code already paired cannot pair with it again: the server refuses it as a used code and spends no use. A code expires after 10 minutes, or after its `--ttl` (up to 30 days), whatever uses are left, and `oppi status` shows the uses left.
- **Approval.** Without `--preapproved`, a code waits for approval on a paired device as [More devices](onboarding.md#more-devices) describes; a code for more than one device waits for every device once one is paired, whatever its lifetime. `--preapproved` skips approval. Use it only for a hand-off where no one can approve, and keep the lifetime short.
- **Limits.** Every device a code pairs has full access, and the cap of 10 is the most a code can add. Without `--preapproved`, a paired device sees and approves each one after the first. With `--preapproved`, no one does: anyone holding the code pairs until it runs out of uses or expires. Give a preapproved code only the uses and lifetime the hand-off needs.
- **Revoke.** A new code replaces the previous code, but not an invite link, and the reverse. `oppi pair --code --revoke` clears the code, so it pairs no more devices; devices it already paired stay paired. `oppi devices revoke` on a device the code paired also clears the code if it is still outstanding, so whoever holds the code or its saved invite cannot pair again; `oppi devices revoke` says when it did. `oppi token rotate` clears the code and every invite, and signs out every device.

## Access log

`oppi devices list` shows when each device was last used, to within a minute. The server log records who connected and from where, one JSON line per event:

| Event | When | Fields |
|---|---|---|
| `auth.ws_admitted` | a device or the owner opens a live connection | `deviceRef`, `deviceName`, `path`, `peer` |
| `auth.code_claimed` | a device fetches the invite for a pairing code | `label`, `source` |
| `auth.code_refused` | a wrong, expired or used code, or too many tries | `reason`, `source` |
| `auth.device_enrolled` | a device finishes pairing | `name`, `method`, `source` |
| `auth.unauthorized` | a request with a missing, expired or revoked token | `reason`, `path` |

`deviceRef` is the start of the device id that `oppi devices list` prints; logs never hold a full device id, a token or a pairing code. To read the log on macOS:

```bash
grep '"event":"auth\.' ~/.config/oppi/server.log
```

Older days are in the files beside it. On Linux, use `journalctl --user -u oppi | grep '"event":"auth\.'`.

## Reverse proxy

Run Oppi on a private listener and put your own HTTPS domain in front of it. `host`, `port`, and `tls` describe the listener; `publicUrl` is what the phone uses.

```bash
oppi config set host 127.0.0.1
oppi config set port 7750
oppi config set tls.mode disabled
oppi config set publicUrl https://oppi.example.com
oppi config set proxy.trustedPeers '["127.0.0.1/32","::1/128"]'
oppi config validate
oppi server restart
oppi pair
```

Rules:

- `publicUrl` is HTTPS only, with no path.
- `proxy.trustedPeers` lists the proxy's address as Oppi sees it (usually loopback or a private IP), not the phone's.
- The proxy must overwrite `X-Forwarded-For` and `X-Forwarded-Proto: https`, not append to them.
- Do not publish the backend port, and do not disable the proxy's certificate check of the backend.
- Tailscale pairing is unavailable while `publicUrl` is set.
- A browser login or JavaScript challenge in front of Oppi, such as Cloudflare Access, is not supported.

**Caddy:**

```caddyfile
oppi.example.com {
  reverse_proxy 127.0.0.1:7750
}
```

**nginx:**

```nginx
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}

server {
    listen 80;
    server_name oppi.example.com;
    return 301 https://$host$request_uri;
}

server {
    listen 443 ssl;
    server_name oppi.example.com;
    ssl_certificate     /etc/letsencrypt/live/oppi.example.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/oppi.example.com/privkey.pem;
    client_max_body_size 0;

    location / {
        proxy_pass http://127.0.0.1:7750;
        proxy_http_version 1.1;
        proxy_set_header Host $http_host;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;
        proxy_buffering off;
        proxy_read_timeout 3600s;
    }
}
```

**Cloudflare Tunnel:**

```yaml
ingress:
  - hostname: oppi.example.com
    service: http://127.0.0.1:7750
  - service: http_status:404
```

**An HTTPS backend.** To keep TLS between the proxy and Oppi, set `tls.mode` to `self-signed` or `manual`, keep `proxy.trustedPeers`, and make the proxy verify Oppi's certificate. Here `trustedPeers` only lets Oppi read the proxy's `X-Forwarded-For`; it does not skip certificate verification. With a Cloudflare Tunnel, `trustedPeers` is the address the `cloudflared` connector connects from, often loopback.

| Proxy | Settings |
|---|---|
| Caddy | `reverse_proxy https://127.0.0.1:7750` with `header_up Host {hostport}` and `transport http { tls_trust_pool file /path/to/oppi/tls/self-signed/ca.crt; tls_server_name localhost }` |
| nginx | `proxy_pass https://127.0.0.1:7750; proxy_ssl_verify on; proxy_ssl_trusted_certificate /path/to/oppi/tls/self-signed/ca.crt; proxy_ssl_server_name on; proxy_ssl_name localhost;` nginx does not verify the backend unless `proxy_ssl_verify` is `on`. |
| Cloudflare Tunnel | `service: https://localhost:7750` with `originRequest: { caPool: /path/to/oppi/tls/self-signed/ca.crt, originServerName: localhost }` |

## Uninstall

On the machine that runs the server, as the user that installed it:

```bash
oppi uninstall                 # asks whether to delete the data folder
oppi uninstall --delete-data
oppi uninstall --keep-data
```

Without a terminal and without a flag, it keeps the data folder. If `oppi` is not found, run `~/.oppi/bin/oppi uninstall`.

It removes:

- the background service, or the `oppi serve` process the installer started;
- Linux lingering, if Oppi turned it on;
- the `PATH` line the installer added to your shell profile, and the `~/.local/bin/oppi` link;
- `~/.oppi`: the Node.js it downloaded, the server releases, and logs;
- the `auto-name` entry in Pi's settings, if you turned it on;
- the data folder (`~/.config/oppi`), if you say yes: config, TLS certificates, paired devices, sessions, worktrees, and logs.

It leaves:

- **An npm install.** It prints the command to finish: `npm uninstall -g oppi-server`.
- **Pi.** `~/.pi/agent` (provider sign-ins, sessions, skills, extensions, settings) belongs to Pi.
- **The sandbox image cache** in `~/.cache/gondolin`.
- **Your repositories.** After the data folder is deleted, run `git worktree prune` in a repository to forget Oppi's worktrees.

`oppi server uninstall` removes only the background service. To remove one device from a server that keeps running, revoke it with `oppi devices revoke <id>`.
