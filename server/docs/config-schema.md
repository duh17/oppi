# Config Schema

Oppi server uses a JSON config file with validated fields and defaults.

| Location                     | Scope            |
| ---------------------------- | ---------------- |
| `~/.config/oppi/config.json` | Default data dir |
| `$OPPI_DATA_DIR/config.json` | Custom data dir  |

Oppi creates the file on the first `oppi serve`. You can also create it with `oppi init`. On load, invalid fields fall back to defaults with warnings. Startup backfills required defaults.

## All settings

Settings appear in config-file order. Auth state is documented separately: it lives in the same file but CLI commands manage it, rather than hand edits. Pairing and opt-in keys (`auth`, `serverMetrics`, `providerQuotas`) are described in [server configuration](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/server-admin.md#config), and `push` in [Push notifications](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/server-admin.md#push).

### Server

| Setting         | Type   | Default            | Description                                                                                                     |
| --------------- | ------ | ------------------ | --------------------------------------------------------------------------------------------------------------- |
| `configVersion` | number | `2`                | Schema version. Managed automatically — do not edit.                                                            |
| `port`          | number | `7749`             | Remote HTTP(S) + WebSocket listen port. Range: 0-65535.                                                         |
| `host`          | string | unset              | Remote bind address. Unset: `127.0.0.1`, `::1`, and this machine's Tailscale addresses, never the local network. Set it to listen on exactly that address instead: `"0.0.0.0"` serves every interface, the local network included; `"127.0.0.1"` keeps network clients on this machine. |
| `dataDir`       | string | `"~/.config/oppi"` | Root state directory. Contains sessions, workspaces, config, TLS material, and the local CLI runtime directory. |

Remote clients use authenticated HTTPS/WSS, including HTTPS through Tailscale.

With `host` unset, every listener shares `port` and the TLS mode. A Tailscale address that does not exist yet at startup (Tailscale not connected) is looked up again every 30 seconds until it is bound, so phones can connect once Tailscale is up without a restart. Bonjour discovery needs a local-network listener, so it runs only with an explicit `host`. Configs written before this default keep the `host` they have on disk, usually `"0.0.0.0"`; delete the `host` line from `config.json` and restart to use the default.

### Model

Oppi does not own a default chat model. New chat sessions use the shared model-selection behavior in [`model-selection.md`](./model-selection.md): explicit model, inherited or source model, then Pi settings.

Configure the machine-wide fallback in Pi settings, for example in `~/.pi/agent/settings.json`:

```json
{
  "defaultProvider": "openai-codex",
  "defaultModel": "gpt-5.5",
  "defaultThinkingLevel": "xhigh"
}
```

### Session lifecycle

| Setting                   | Type   | Default   | Description                                                                                   |
| ------------------------- | ------ | --------- | --------------------------------------------------------------------------------------------- |
| `sessionIdleTimeoutMs`    | number | `600000`  | Stop sessions after this many ms of inactivity. 600000 = 10 min. Min: 1.                      |
| `maxSessionsPerWorkspace` | number | `100`     | Max concurrent sessions in a single workspace. Min: 1.                                        |
| `maxSessionsGlobal`       | number | `200`     | Max concurrent sessions across all workspaces. Min: 1.                                        |

Use `sessionIdleTimeoutMs` in config files. `workspaceIdleTimeoutMs` is retired: it never stopped anything. A file that still sets it validates, and the server removes the key the next time it loads the file.

### Prompt hints

| Setting                  | Type    | Default | Description                                                                                                                                                         |
| ------------------------ | ------- | ------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `oppiDocsPrompt.enabled` | boolean | `false` | When `true`, new and reloaded Oppi-owned host sessions get a hint that names the packaged Oppi docs. Sandbox and terminal-owned `pi-tui` sessions skip it. |
| `oppiCliPrompt.enabled`  | boolean | `false` | When `true`, the same sessions get a hint on driving other sessions with `oppi session`.                                                                              |

The defaults are a new server's. A `config.json` without a saved value comes from a version where both hints were on: the server reads it as `true` and saves that on its first start, so an update changes nothing. The app's **Server Settings** saves both through `PUT /server/oppi-docs-prompt` and `PUT /server/oppi-cli-prompt`, which apply to the next session without a restart.

```bash
oppi config set oppiDocsPrompt.enabled true
oppi config set oppiCliPrompt.enabled false
```

### Runtime environment

| Setting              | Type     | Default   | Description                                                                                                                                |
| -------------------- | -------- | --------- | ------------------------------------------------------------------------------------------------------------------------------------------ |
| `runtimePathEntries` | string[] | see below | Explicit PATH entries injected into pi's tool execution environment. No shell profile is sourced — these are the only directories on PATH. |
| `runtimeEnv`         | object   | `{}`      | Additional environment variables passed to pi's tool execution. String keys and string values only.                                        |

Default `runtimePathEntries`:

```json
[
  "~/.local/bin",
  "~/.cargo/bin",
  "/opt/homebrew/bin",
  "/opt/homebrew/sbin",
  "/usr/local/bin",
  "/usr/bin",
  "/bin",
  "/usr/sbin",
  "/sbin"
]
```

Add bin directories for tools on custom paths, such as `mise`, `pyenv`, or `nvm`.

### Local CLI transport

The local CLI always uses bearer-authenticated HTTP over an owner-only Unix socket. Its normal path is `$OPPI_DATA_DIR/run/oppi.sock`; the runtime directory is mode `0700` and the socket is mode `0600`. If a custom data-directory path would exceed portable Unix socket limits, Oppi derives a deterministic owner-only socket path under the system temporary directory.

`host`, `port`, and `tls` configure only the remote network listener. The CLI never falls back to TCP when its Unix socket is missing or unavailable.

### TLS

| Setting                        | Type    | Default         | Description                                                                                           |
| ------------------------------ | ------- | --------------- | ----------------------------------------------------------------------------------------------------- |
| `tls.mode`                     | string  | `"disabled"`    | Transport security mode. See modes below.                                                             |
| `tls.certPath`                 | string  | -               | PEM certificate path. Required for `manual` mode.                                                     |
| `tls.keyPath`                  | string  | -               | PEM private key path. Required for `manual` mode.                                                     |
| `tls.caPath`                   | string  | -               | CA chain path. Used in `self-signed` mode for client certificate pinning.                             |
| `tls.allowInsecureNetworkHttp` | boolean | `false`         | Explicit escape hatch required to bind plain HTTP/WS to non-loopback interfaces with `mode=disabled` when `publicUrl` + `proxy.trustedPeers` are not set. |
| `publicUrl`                    | string  | -               | Phone-facing HTTPS origin. Independent of listener `host`/`port`. Optional port defaults to 443. |
| `proxy.trustedPeers`           | string[] | -              | Immediate reverse-proxy peer CIDRs as Oppi sees them. Required for trusted private HTTP. Also set on verified-HTTPS origins so pairing rate limits use overwritten X-Forwarded-For (not skip-verify). |

New configs start as `"disabled"` (undecided). The first `oppi serve`, `oppi pair`, or `oppi init` on an unpaired config with `tls.mode="disabled"` sets `"tailscale"` when `tailscale cert` can issue a certificate for this machine (it is requested during that probe), otherwise `"self-signed"`, so iOS pairing uses HTTPS/WSS by default. It keeps `"disabled"` when `publicUrl` and `proxy.trustedPeers` configure a trusted private-HTTP reverse proxy, and skips Tailscale when `publicUrl` or a non-Tailnet `--host` is set. A paired config saved before `tls` existed loads as `"self-signed"`. The check finds `tailscale` through `runtimePathEntries`; set `OPPI_TAILSCALE_BIN` to use a binary that is not on PATH. It applies to every Tailscale call (certificate, status, and the same-user pairing identity check). Export it in your shell, or set it under `runtimeEnv`, which `applyHostEnv` applies to `serve`, `pair`, and `init`; the LaunchAgent plist carries only `PATH` and `OPPI_DATA_DIR`, so `runtimeEnv` is how the background service gets it. Like `PATH`, it is trusted: whoever can set it chooses the program Oppi runs. Any validation error in the `tls` block makes the whole block load as `"disabled"`, without an insecure-HTTP opt-in. The server refuses to start on a non-loopback bind until you fix the block with `oppi config set tls.mode ...`, even behind a trusted proxy. Other config writes keep the invalid block so the startup message stays until you fix it. `oppi init` leaves a paired host's TLS block unchanged, including `"disabled"` or an invalid block. TLS applies to the remote network listener, not the local Unix socket.

Modes:

| Mode          | Behavior                                                                                                                                                                                                                                                                                                                                                                                  |
| ------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `disabled`    | Plain network HTTP listener. Pairing and device auth require socket TLS or a trusted reverse-proxy HTTPS assertion (`publicUrl` + `proxy.trustedPeers` + `X-Forwarded-Proto: https`). Non-loopback binds require that trusted-proxy contract or `tls.allowInsecureNetworkHttp=true`.                                                                                                      |
| `tailscale`   | Uses a Tailnet DNS certificate and requests/renews it via `tailscale cert` when Tailscale is connected. Existing locally valid material can restart the remote listener while disconnected. Missing or invalid material leaves remote HTTPS/WSS unavailable without affecting the Unix-socket CLI. Tailscale is required to obtain or renew material and for remote Tailnet connectivity. |
| `self-signed` | Auto-generates cert material under `~/.config/oppi/tls/self-signed/`. Client must trust the CA.                                                                                                                                                                                                                                                                                           |
| `manual`      | Uses `certPath` and `keyPath` you provide. Both are required.                                                                                                                                                                                                                                                                                                                             |
| `auto`        | **Not implemented** (throws at startup in `tls.ts`). Leave `tls.mode` unset/`disabled` on first run to let Oppi pick `tailscale` or `self-signed` automatically. |

For Tailscale fallback, “locally valid” means the leaf parses, the current time
falls within its complete validity interval, it has an exact Tailnet DNS SAN,
and the private key matches. Oppi assumes material from the local `tailscale`
command or configured paths has the intended provenance. Startup and `oppi doctor` do not independently prove a public CA chain; clients use normal TLS trust verification, with no insecure-verification bypass enabled.

```bash
# Tailscale (recommended for LAN)
oppi config set tls '{"mode":"tailscale"}'

# Self-signed (containers, dev)
oppi config set tls '{"mode":"self-signed"}'

# Plain network HTTP is health-only; it cannot authenticate Apple clients
oppi config set tls '{"mode":"disabled","allowInsecureNetworkHttp":true}'
```

### ASR / dictation

Configures routing for server-side dictation to an external STT backend.

| Setting           | Type   | Default | Description                                                                                                                                                                                |
| ----------------- | ------ | ------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `asr.provider`    | string | `http`  | STT vendor: `http` (Yuwp session API), `openai` (OpenAI-compatible transcription), or `xai`. Omitted infers `xai` from `api.x.ai`, else HTTP/Yuwp. Invalid providers fail validation and disable dictation on startup. |
| `asr.modelProvider` | string | -     | Pi model provider id for an `openai` backend, such as `openrouter`, `openai`, `groq`, or a `models.json` provider. Its key resolves as model keys do (Pi `auth.json`, stored key, or its API-key environment variable); its base URL is the provider's, with a `models.json` override first. The config never holds the key. A provider the runtime does not know keeps dictation off (`not_configured` with `Unknown model provider …`) instead of failing when the app connects. |
| `asr.sttEndpoint` | string | -       | STT backend base URL, an `http(s)` URL. Required for Yuwp/`http`. Required for `openai` without `modelProvider`: an OpenAI-style base URL **including `/v1`** for a keyless local server. Optional override for xAI (`https://api.x.ai`), which also takes a `ws(s)` URL such as a WebSocket proxy; a Yuwp address there loads, but dictation stays off and gets no xAI credential. An endpoint that is not one of these leaves dictation off rather than falling back to a default host. A non-empty value with a valid provider, or `provider: xai`/`openai`, enables server dictation. Oppi does not persist dictation audio locally. Leftover `asr.backend: pi-extension` and `asr.extension` values are ignored on load. |
| `asr.sttModel`    | string | -       | HTTP/Yuwp or openai model id; defaults to the bundled Qwen3 ASR id for Yuwp, `openai/whisper-large-v3-turbo` for `openai` + `modelProvider: openrouter`, else `whisper-1`. xAI's official STT API does not take a model id. |
| `asr.language`    | string | -       | `openai` only: BCP-47 language sent with each upload. Omitted lets the host detect it. |
| `asr.fishRealtimeEndpoint` | string | `ws://127.0.0.1:7939/v1/realtime` | The `ws(s)` realtime socket `fish-realtime` Live Voice connects to. Any other value fails validation. |
| `asr.liveVoiceBackend` | string | `yuwp` | Live Voice media for a call on a session. The session's agent answers with its `speak` tool. `yuwp` uses local ASR (`asr.sttEndpoint` when it is Speech to Text's Yuwp server or keyless OpenAI-compatible server, else, only when this key is set to `yuwp` explicitly, a default Yuwp at `http://localhost:7936`), sends the session one message each time the user pauses, and speaks with the read-aloud `tts` engine and voice (silent without `tts`). `grok-voice` uses xAI realtime speech with the server's xAI sign-in or API key: Grok listens, passes what the user asks to the session, and says the agent's `speak` text. It speaks in `tts.voice` when `tts` uses xAI, else `eve`. `fish-realtime` works like `grok-voice` against Yuwp's local Fish Realtime socket (`asr.fishRealtimeEndpoint`, started with `yuwp-tts serve --realtime --port 7939`), with no credential; it speaks in `tts.voice` when `tts` uses `yuwp`, else the server's default voice, and the first call after the server starts may take up to two minutes to connect. `openrouter` uses OpenRouter's HTTP transcription and speech endpoints with the server's OpenRouter credential (stored API key or `OPENROUTER_API_KEY`), hears with `asr.sttModel` and speaks with `tts.model` and `tts.voice` while those jobs use `modelProvider: openrouter`, else `openai/whisper-large-v3-turbo` and `microsoft/mai-voice-2.1-flash` (voice `en-US-Harper:MAI-Voice-2.1-Flash`) for a job that is off or on another service, and sends the session one message each time the user pauses ([OpenRouter Live Voice](asr.md#live-voice-openrouter)). Each new call reads `asr` and `tts` from disk, so Live Voice changes need no restart; server dictation and read aloud still do. |

### Read aloud

Text-to-speech for the speaker under an assistant reply, and the voice of a local Live Voice call. Setting `tts.provider` to `xai`, `openai` with a `modelProvider` or `endpoint`, or a non-empty `tts.endpoint`, turns it on. Read-aloud changes need a server restart; Live Voice picks up `tts` on its next call. See [Read aloud](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/server-admin.md#voice).

| Setting        | Type   | Default | Description |
| -------------- | ------ | ------- | ----------- |
| `tts.provider` | string | -       | `yuwp` (Yuwp `POST /v1/audio/speech` with `stream: true`; audio streams while each passage is synthesized), `openai` (OpenAI-compatible `POST /audio/speech` requesting `pcm` by default, or `wav`, streamed as it arrives), or `xai` (Grok voice). Omitted infers `xai` from an `api.x.ai` endpoint, else `openai`. Any other value fails validation and leaves read aloud off. |
| `tts.modelProvider` | string | -    | Pi model provider id for an `openai` backend. Its key resolves as model keys do and its base URL is the provider's (`models.json` override first, else Pi's default). With no `tts.model`, health keeps read aloud off (`not_configured`), because cloud hosts reject every request without one. |
| `tts.endpoint` | string | -       | `openai`: an OpenAI-style base URL **including `/v1`**, used when `modelProvider` is unset (a keyless local server). `yuwp`: the Yuwp speech server. `xai`: defaults to `https://api.x.ai`; set it only for your own proxy, since read aloud stays off at a Yuwp address. |
| `tts.model`    | string | -       | Model id sent to an `openai` or `yuwp` backend. Cloud hosts require one; a keyless local server may choose its own. |
| `tts.voice`    | string | -       | Voice id, such as a saved Yuwp voice, a host's voice name, or a Grok voice like `eve`. Omitted uses the backend's default voice; cloud hosts usually require one. |
| `tts.language` | string | `auto`  | `xai` only: BCP-47 language code, or `auto`. |
| `tts.sampleRate` | number | `24000` | `openai` with `responseFormat: "pcm"` only: playback rate of the host's mono 16-bit `pcm`. |
| `tts.responseFormat` | string | `pcm` | `openai` only: `pcm` (raw 16-bit mono at `sampleRate`, streamed as it arrives) or `wav` (a complete body decoded from its own header, including its rate). Configs migrated from the old `http` provider keep `wav`. |

### Images

Controls client-side preprocessing for image attachments before upload.

| Setting             | Type    | Default | Description                                                                                                                                                                                              |
| ------------------- | ------- | ------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `images.autoResize` | boolean | `true` | When `true`, clients resize oversized image attachments before upload to fit a 2000 px max dimension and about a 4.5 MB base64 budget, the same limits Pi applies before a model sees the image. Uploads are smaller and the prompt starts sooner, but the session keeps the resized copy. When `false`, clients upload original image bytes where possible and Pi resizes the model's copy on the server. |

### Profile

| Setting   | Type   | Default | Description |
| --------- | ------ | ------- | ----------- |
| `profile` | string | unset   | What this server runs. Unset: everything. `"durable-only"`: Durable is the only engine, whatever `experimental.serverDurable` says. Creating, resuming, or importing a classic session, an Incognito session, a schedule that names `engine: "classic"`, and turning Durable Sessions off answer `409`; the Oppi Mirror bridge (`/mirror/v1/bridge`) answers `404`; terminal Pi session files under `~/.pi/agent/sessions` are never listed; and Pi extensions without a [plugin](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/plugins.md) never load, so the extension list and Agent choices leave them out. `/server/info` reports it as `capabilities.sessionEngines.engines: ["durable"]`, and the app hides those entry points. Nothing is deleted: remove the key and restart to get it all back. Any other value is a config error. Read at startup. |

### File editing

| Setting                 | Type    | Default | Description |
| ----------------------- | ------- | ------- | ----------- |
| `fileEditing.hostFiles` | boolean | `true`  | When `true`, paired devices edit text files in the server account's home that no workspace, Skill, or Pi owns (`/files/current?origin=host`), outside the refusal list in [Home files](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/viewers.md#home-files). When `false`, those files are read-only and their reads answer `X-Oppi-Edit-Refusal: disabled`; workspace, Skill, and Pi files still edit. Read at startup. |

### Folder terminals

`/server/info` sends `capabilities.host` once its host probe answers. The app offers the folder-terminal entry points only while `shell` is `true`, unless a saved SSH host already serves the server.

| Setting                | Type    | Default | Description |
| ---------------------- | ------- | ------- | ----------- |
| `terminal.hostShell`   | boolean | `true`  | Whether this server's host has a login shell paired devices can reach over SSH for "Open Terminal here" from a chat or workspace bar, and iPad New Pane → Terminal. `false` hides those entry points in the app (`capabilities.host.shell`) unless a saved SSH host already serves this server, which reaches its own shell. It is not an access control: a device that can reach the host's shell another way is not stopped. The sidebar Terminal and Rex are unchanged. Absent means the shell is reachable. Read at startup. |

### Live streams

| Setting                 | Type    | Default | Description |
| ----------------------- | ------- | ------- | ----------- |
| `liveStreams.rtmpPort`  | integer | `1935`  | The port the [live stream](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/live-streams.md) RTMP ingest binds on `127.0.0.1`; `0` picks a free one. The ingest listens only while `features.liveStreams` is on and a stream exists, and reads the port when it starts listening. Streams and their publish keys are in `live-streams.json` in the data directory, managed with `oppi stream`. |

### Extensions

Oppi has no extension settings. A leftover top-level `extensions` object, which held the retired `extensions.voice.defaultVoiceId`, is ignored and removed from the file the next time the server loads it.

There is no Oppi flag for MCP, codemode, or tool search. Managed host sessions always load Pi's `mcp`, `codemode`, and `tool-search` built-ins, and `-builtin:<name>` in Pi's `extensions` setting turns one off. Sandbox workspaces and terminal-owned mirror sessions never load them. See [server configuration](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/mcp.md).

## Extension UI compatibility

Oppi supports Pi's standard extension UI API on mobile, including input and confirm flows. Extensions that ask before actions use the same bridge as other Pi extension UI.

Extensions own approval behavior. When a session needs approval before an action, install or enable a Pi extension that asks through `ctx.ui`, such as the `server/plugins/ask` example. No Oppi-specific approval config is required.

## Full example

```json
{
  "configVersion": 2,
  "port": 7749,
  "dataDir": "/Users/you/.config/oppi",
  "sessionIdleTimeoutMs": 600000,
  "maxSessionsPerWorkspace": 100,
  "maxSessionsGlobal": 200,
  "runtimePathEntries": ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"],
  "runtimeEnv": {},
  "oppiDocsPrompt": { "enabled": false },
  "oppiCliPrompt": { "enabled": false },
  "tls": { "mode": "tailscale" },
  "images": { "autoResize": true }
}
```

## Agent-friendly config changes

Prefer the `oppi config` CLI to direct edits of `~/.config/oppi/config.json`. It preserves managed auth fields, validates the result, and supports nested paths.

Examples:

```bash
oppi config get asr.sttEndpoint
oppi config set asr '{"provider":"http","sttEndpoint":"http://127.0.0.1:7936"}'
oppi config set asr '{"provider":"openai","modelProvider":"openrouter","sttModel":"openai/whisper-large-v3-turbo"}'
oppi config set tts '{"provider":"openai","modelProvider":"openrouter","model":"microsoft/mai-voice-2.1-flash"}'
oppi config set asr.liveVoiceBackend yuwp
oppi config set images.autoResize false
oppi config set oppiDocsPrompt.enabled true
oppi config set runtimeEnv.TTS_BASE_URL http://127.0.0.1:7937
oppi config validate
```

Direct agent edits to `config.json` are protected and should require approval. Most server config changes require an Oppi server restart before they take effect.

## Validate

```bash
oppi config validate
```

Strict mode reports unknown keys as errors. Normal startup mode (non-strict) ignores unknown keys and preserves valid fields.
