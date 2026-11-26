# Server configuration

Operator guide for the Oppi server: config CLI, dictation, read aloud, push, MCP, project trust, and the auth module.

- Config file: `~/.config/oppi/config.json`
- Data directory: `~/.config/oppi/` (override with `OPPI_DATA_DIR` or `--data-dir`)

## Config CLI

```bash
oppi config show
oppi config get asr.sttEndpoint
oppi config set asr.sttEndpoint http://127.0.0.1:7936
oppi config validate
oppi config set --help
```

- Paths use dot notation (`tls.mode`, `runtimeEnv.TTS_BASE_URL`).
- `oppi config set` without enough arguments lists supported keys and current values. Run `oppi help config` or `oppi <command> --help` before an unfamiliar command.
- Unknown keys are ignored at startup and reported by `oppi config validate`.
- Keys marked *restart* below take effect only after `oppi server restart` (or stopping and starting a foreground `oppi serve`).

`oppi server restart` interrupts running sessions, which resume afterward ([Running sessions across a restart](#running-sessions-across-a-restart)). `oppi server restart --drain` waits for running turns to finish first ([Restart when turns finish](#restart-when-turns-finish)). An Oppi Control session (Edit with Oppi) runs with host-user authority: inspect the current state before changing configuration, and tell the owner when a restart is required instead of restarting unasked.

Do not put these in config: owner tokens and pairing secrets (use `oppi pair` and `oppi token`), provider credentials (use the app's **Model Providers** screen; a foreground `oppi serve` also reads provider API key environment variables, and a background service reads them only through `runtimeEnv`, which stores them in plain text; see [Onboarding](onboarding.md#connect-a-model-provider)), or per-workspace Agent and Skill content (use Agents, Skills, and workspace flows).

## Common operator keys

| Key | Notes |
| --- | --- |
| `port` / `host` | Listen address (restart). With `host` unset, the server listens on `127.0.0.1`, `::1`, and this machine's Tailscale addresses, and not on the local network. Set `host` to `0.0.0.0` to serve the local network too ([Reach the server](onboarding.md#reach-the-server)) |
| `tls.mode` | `disabled`, `self-signed`, `tailscale`, `manual` (restart). `cloudflare` is not supported: terminate TLS at the proxy ([Reverse proxy](reverse-proxy.md)) |
| `publicUrl` | Phone-facing HTTPS origin, independent of the listener (restart) |
| `proxy.trustedPeers` | Immediate proxy peer CIDRs as Oppi sees them; rate-limit identity, including TLS origins (restart) |
| `asr.provider` / `asr.sttEndpoint` / `asr.sttModel` | Dictation backend (restart; see [Dictation](#dictation-asr--stt)) |
| `asr.liveVoiceBackend` | Live Voice: `yuwp` (local ASR from `asr.sttEndpoint`, speech from `tts`), `grok-voice` (Grok uses the xAI `tts.voice`, else `eve`), or `openrouter` (OpenRouter transcription and speech with the server's OpenRouter credential; see [OpenRouter Live Voice](../server/docs/asr.md#live-voice-openrouter)). No restart: each call reads `asr` and `tts` from disk. The app offers Live Voice only while this backend is ready ([Voice backend health](#voice-backend-health)) |
| `tts.provider` / `endpoint` / `model` / `voice` / `language` | Read aloud (restart; see [Read aloud](#read-aloud)) |
| `runtimeEnv.<NAME>` | Host runtime env, including TTS URLs (restart) |
| `push.mode` / `push.relays` | Push (restart; see [Push notifications](#push-notifications)) |
| `images.autoResize` | Phones resize images over 2000 px before upload (default `true`; `false` keeps originals and leaves resizing to Pi on the server) |
| `uploadStore.maxFileBytes` / `uploadStore.maxTurnBytes` | Optional caps on one attachment and on one message's attachments, in bytes (default: no cap; see [Attachment uploads](#attachment-uploads)) |
| `fileEditing.hostFiles` | Edit home files outside every workspace from paired devices (default `true`; `false` keeps them read-only; restart; see [Home files](document-viewers.md#home-files)) |
| `providerQuotas.openaiUseCodexPlan` | Opt in to legacy Codex plan-wide usage on the OpenAI row (default `false`; restart; see [Provider quotas](provider-quotas.md)) |
| `auth.tailscalePairing` | Same-user Tailscale pairing; `false` turns it off (default `true`; restart; see [Onboarding](onboarding.md#turn-off-tailscale-pairing)) |
| `auth.module` | Absolute path to an owner auth module (restart; see [Auth module](#auth-module)) |
| `serverMetrics.enabled` | Server and host samples behind **Server Metrics** (default `false`; the Server Settings toggle applies at once; see [Server Metrics](#server-metrics)) |
| `experimental.serverDurable` | Offer durable sessions (default `false`; restart; the **Durable Sessions** switch in Server Settings applies at once; see [Durable Sessions](usage.md#durable-sessions)) |
| `features` / `features.<name>` | Which features this server offers (default all on; restart; Server Settings → **Features** applies at once; see [Features](#features)) |

## Attachment uploads

Attachments have no fixed size limit. The server refuses an upload only when it would leave less than 2 GB or 5% of the upload volume free, whichever is larger; the error names the free space. Uploads are stored under `uploadStore.path` (default `~/.config/oppi/uploads`), then copied into the workspace's `.pi/attachments/` when the message is sent, as a clone where the volume supports it (APFS).

To cap uploads anyway, set a size in bytes:

```bash
oppi config set uploadStore.maxFileBytes 10737418240   # 10 GB per file
oppi config set uploadStore.maxTurnBytes 21474836480   # 20 GB per message
```

Remove a key to go back to no cap. Configs that still carry the old default caps (50 MB per file, 100 MB per message) lose them when the server next loads the config.

The phone streams each file from disk and shows progress while it sends. The upload keeps going when you switch apps or lock the screen, except through the Tailscale connection built into Oppi, which pauses until you return to Oppi. If the connection drops, the phone starts that file over, up to four more times, before the send fails with the reason. An upload that sends no data for two minutes counts as dropped. Each finished upload logs `uploads.content_complete` with its size and duration.

## Dictation (ASR / STT)

Server dictation needs `asr.provider: xai` or a non-empty Yuwp-compatible `asr.sttEndpoint`. Unset both to disable it.

```bash
# Local Yuwp (or any compatible streaming session API)
oppi config set asr.sttEndpoint http://127.0.0.1:7936
oppi config validate
oppi server restart

# xAI/Grok, using existing provider auth (Model Providers sign-in in the app, or XAI_API_KEY)
oppi config set asr.provider xai
oppi server restart
```

- Yuwp and xAI stream real partials. OpenAI batch dictation is not supported; replace old `openai` or `openai-codex` ASR config with Yuwp/http or xAI. Invalid provider config disables dictation at startup. Leftover `asr.backend: pi-extension` and `asr.extension` values are ignored. See [Dictation / ASR](../server/docs/asr.md).
- The app uses server dictation only while the server advertises it: an `http` backend must answer, and `xai` needs an xAI credential. Otherwise the mic records on-device ([Voice backend health](#voice-backend-health)).

## Dictation Dictionary

The server stores short vocabulary hints in **All Workspaces** and **This Workspace** lists. Edit them in iPhone Server Settings, a workspace's settings, or the CLI:

```bash
oppi dictionary list
oppi dictionary add --phrase 'Project name'
oppi dictionary add --workspace <id> --phrase 'Workspace term'
oppi dictionary list --workspace <id>
```

The lists are hints, not guaranteed corrections, and conversations are not harvested automatically; agents can inspect past sessions and add chosen phrases. On-device dictation can use them without sending phrases to the server. For server dictation, the iPhone has a separate, default-off consent to send selected phrases to the server and its speech provider. Live Voice with `asr.liveVoiceBackend` set to `yuwp` always sends the call's selected phrases (its workspace's, then global) to `asr.sttEndpoint` with the call's audio; changes apply from the next call. `oppi dictionary --help` covers batch input, removal, and workspace cleanup.

## Read aloud

The speaker under an assistant reply reads it aloud through the server and becomes a stop button while it plays. It appears once `tts` is configured, the server restarts, and the backend is ready ([Voice backend health](#voice-backend-health)).

| Key | Value |
| --- | --- |
| `tts.provider` | `yuwp` (Yuwp's `POST /v1/audio/speech` with `stream: true`; audio starts about 0.1 s after the request), `http` (OpenAI-compatible `POST /v1/audio/speech` returning WAV), or `xai` (Grok voice). Omitted: `xai` for an `api.x.ai` endpoint, else `http`. |
| `tts.endpoint` | Base URL. Required for `http` and `yuwp`; `xai` defaults to `https://api.x.ai`. |
| `tts.model` | Model id for `http` and `yuwp`. Omitted lets the backend choose. |
| `tts.voice` | Voice id, such as a saved Yuwp voice or a Grok voice like `eve`. Omitted uses the backend default. |
| `tts.language` | `xai` only: BCP-47 code or `auto` (default). |

```bash
# Local Yuwp server
oppi config set tts '{"provider":"yuwp","endpoint":"http://127.0.0.1:7938","voice":"elena"}'
# Grok voice, using the xAI credentials already set up for models or dictation
oppi config set tts '{"provider":"xai","voice":"eve"}'
oppi server restart
```

Code blocks, images, and URLs are skipped; link labels and list items are read. The server synthesizes a short first passage, then paragraph-sized ones, so playback starts before the reply is complete. Live Voice on the local backend speaks with this same engine and voice. Without `tts`, a local call listens and shows replies on screen but stays silent.

## Voice backend health

The app shows a voice feature only while its backend can serve it. `GET /server/info` reports one state per feature in `voiceBackends` and advertises the capability only when the state is `ready`.

| Feature | Capability | Backend |
| --- | --- | --- |
| Dictation (server engine) | `dictationStream` | `asr`, loaded at start |
| Read aloud | `speech` | `tts`, loaded at start |
| Live Voice | `liveVoice` | `asr.liveVoiceBackend` and `tts`, read from disk for each call, so no restart |

| State | Meaning |
| --- | --- |
| `not_configured` | Config names no backend. |
| `needs_credentials` | An xAI backend has no sign-in, stored API key, or `XAI_API_KEY`; OpenRouter Live Voice has no stored OpenRouter API key or `OPENROUTER_API_KEY`. |
| `checking` | An HTTP backend has no reachability result yet. |
| `unreachable` | An HTTP backend did not answer: connection refused, DNS failure, no answer within 1.5 s, or the last real request could not connect. |
| `ready` | Configured, credentialed, and (for HTTP) answering. |

- **xAI** and **OpenRouter** backends are cloud services: a credential makes them `ready` and the server does not probe them, so a revoked key or empty credit balance still reads `ready` until a call fails.
- **HTTP** backends get one `GET` to the endpoint origin, and any HTTP response counts as reachable, so a wrong path (404) looks `ready` and a wrong port reads `unreachable`. Results are cached per origin for 15 seconds. `/server/info` never waits for a probe: it answers from the cache and starts one background probe when a result is missing or stale. The server also probes every configured origin once at start.
- A failed request reports back: one that cannot connect marks its origin `unreachable` at once, and a success marks it `ready`. An HTTP error from a backend that answered keeps it `ready` and sets `detail` to the status (for example `Last request failed: TTS backend returned 404`) until a request succeeds.
- Local Live Voice (`yuwp`, the default) needs `asr.sttEndpoint` reachable and, when `tts` is configured, a ready voice. Without `tts`, a call runs silent. `grok-voice` needs an xAI credential, and `openrouter` the OpenRouter credential models use (it ignores `asr.sttEndpoint` and `tts`).
- An endpoint that is not an `http` or `https` URL reads `unreachable` with no `target`, so a string with credentials in it is never shown.

The app reads `/server/info` when it connects, on each return to the foreground, and after a failed read aloud. If any entry says `checking` or `unreachable`, it reads once more 2 seconds later, after the probe settles. The speaker disappears after a failure, and the failed reply keeps the reason until the next read aloud or until it scrolls away. The mic always works: with Engine set to Server, a take uses server dictation only while `dictationStream` is advertised and otherwise records on-device. **Server Settings → About This Server → Voice** lists each entry with its state, target, and detail. A server that omits a capability (one older than 0.53.0, for example) shows no matching control.

## Voice extensions

Voice extensions synthesize speech for their own tools.

```bash
oppi config set runtimeEnv.TTS_BASE_URL http://127.0.0.1:7937
oppi config validate
oppi server restart
```

`runtimeEnv.TTS_BASE_URL` is passed into the host process, where a voice extension can read it. Inspect with `oppi config get runtimeEnv`. Extension-specific auth, voices, and models stay in the extension's own settings. See [Voice replies / TTS](../server/docs/tts.md) for the audio contract. A leftover top-level `extensions` object, which held the retired `extensions.voice.defaultVoiceId`, is ignored and removed from the file the next time the server loads it.

## Push notifications

The server sends end-to-end-encrypted lock-screen alerts to paired iPhones and iPads through a push relay and Apple Push Notification service (APNs), once a phone turns push on. The server holds no Apple key and never talks to APNs. It encrypts each alert to a key only the phone holds, so the relay and Apple see ciphertext, never titles, session names, or questions. Design and threat model: [protocol/push/spec.md](../protocol/push/spec.md).

Push needs no server setup. The server offers it through Oppi's relay by default and sends nothing until a phone opts in (**Server Settings → Notifications → Push Notifications**, off by default). The first time a session on the server finishes or needs an answer, All Sessions on the phone offers a one-time card that runs the same turn-on. With `push.mode` set to `off`, the switch and the card are both hidden.

| Key | Value |
| --- | --- |
| `push.mode` | `relay` (default) or `off`. `off` hides the phone's Push Notifications switch for this server. |
| `push.relays` | `[primary]` or `[primary, standby]` origins: `https`, or `http` on loopback for local testing; no path. Default `["https://push.oppi.chaosdonkey.dev"]`. |

Restart after changing `push`. `push.oppi.chaosdonkey.dev` is the only relay that reaches App Store and TestFlight builds, because a relay needs the APNs key of the team that signs the app. Set `push.relays` only if you build and sign Oppi yourself; then run the relay from `relay/` (Node or Cloudflare Workers) with your team's key ([relay/README.md](../relay/README.md)). Pushes go to the primary; network errors, timeouts, and `5xx` move to the standby, which must accept the primary's send tokens.

**Alerts.** Three kinds, each at most once a minute per session. A device with an open app or session stream is skipped for a Needs-you alert, because it already shows the question.

| Alert | When | Notes |
| --- | --- | --- |
| **Needs you** | A session, subagents included, starts waiting on an approval (**Needs Approval**), a question (**Question**), or a sign-in (**Sign-in Needed**) | The body is the question or the first line of the approval or dialog title, never the command or tool input. Plays a sound and is Time Sensitive, so it can break through a Focus. |
| **Failed** | A top-level session's run stops with an error after automatic retries | Plays a sound. |
| **Agent message** | The agent calls its `notify` tool with a finished result for you to read, or a plugin sends one | Title up to 80 characters, body up to 200. Top-level sessions get `notify` only while a device has push on for this server; a session picks up a change when it starts, resumes, or reloads. The tool tells the agent to use it only for a finished result, a decision outside a question, or something you asked to be notified about, never progress. `notify` comes from the built-in `oppi-notify` plugin; turn it off from its row in **Server Settings → Extensions**. A plugin can send its own agent message through `oppiHost().notify`, under the same limits ([Plugins](extensions.md#plugins)). |

Agent messages, Failed alerts, and new-device notices are ordinary notifications and wait behind a Focus. A new device's pairing approval is Time Sensitive. A run that simply finishes or is stopped, a failed model call that retry recovers, a subagent finishing (its lead hears about it), and a session ending do not push. The session name is capped at 40 characters. App Lock and scoped locks hide the session name, question, and agent words on the phone.

**Badge.** The number on Oppi's icon counts sessions waiting on you (approval, question, or sign-in, subagents included, on every paired server), each once. It drops when one stops waiting, at once while Oppi is open and otherwise at the next open. Failed runs and agent messages do not add to it. The [Live Activity](#live-activity) counts per thread instead, so a lead and its subagent both waiting are 2 on the badge and 1 on the card.

**Registration and limits.** A device that opts in registers its push public key and relay send token, signed by its pairing key, together with the alert types its app can open; the server sends it nothing else. The server stores it with that device in `config.json` (`pushRegistrations`; `oppi config show` redacts it). Revoking the device or rotating the owner token removes it and asks the relay to release the send token, and a `410` from the primary relay removes it too. A device with no push key gets nothing, with no unencrypted fallback. Each device gets at most 100 pushes a UTC day from this server (alerts and Live Activity updates together) and 10 alerts a minute; Live Activity updates stop at 70 so 30 stay for alerts, and Failed, agent, and new-device alerts stop at 90 a day and 8 a minute so approvals and questions always have room. These limits are preliminary and may change. A relay `429`, or `503 relay_capacity` with `Retry-After`, pauses that device until the time it names; pushes over a limit are dropped and logged as `push.device_budget_exhausted`, and the budget restarts with the server.

### Live Activity

Unless push is off, the server also keeps each opted-in phone's Live Activity current while Oppi is closed. The card shows counts only, per thread (a top-level session with its subagents): threads that need you and threads running. A lead that idles while its subagents work counts as running, once. Users turn it on per server in **Server Settings → Notifications → Live Activities** (off by default), a switch that shows only while the app's **Settings → Experiments → Live Activity** is on; with the experiment off the phone registers with `liveActivity: false` for every server, so none sends it card pushes; with push off for that server the card updates only while Oppi is open. The phone decides which servers may update its card, and the relay answers any other server `409 no_activity`. There is no server setting beyond `push`.

- **Sent:** the event (`start`, `update`, or `end`) and the two counts, in plain text to the relay, which fills a fixed ActivityKit template. No session names, IDs, or text. Apple and the relay can read the counts and their timing ([spec](../protocol/push/spec.md#36-live-activity)).
- **When:** only when the card's counts change, at most once a minute per device, and only while the device holds no app-event or session stream. Work starting with no card starts one (with Apple's required alert, "Oppi: Agents are working."), and nothing running or waiting ends it within about 30 seconds. Apple ends a card after 8 hours, so the server ends and restarts it before then while work continues. The relay refuses a start for a dismissed card or an unlisted server, and the server then sends no start until nothing runs.
- **Stop and restart:** stopping the server (`oppi server stop`, `oppi server uninstall`, or Ctrl-C in a foreground `oppi serve`) sends one best-effort `end` to each away device whose card is up, waiting at most 3 seconds in all. Revoking a device does the same for it. A restart (`oppi server restart`, the in-app update, launchd, or Docker restarting) keeps the cards, and a minute after start the server reconciles each device once.
- **Limits (preliminary):** Live Activity pushes share the device's 100 a day with alerts, which come first. Starts and updates stop at 70, and a start needs two free slots so its end fits. An end is never refused for the daily 100 and has an overdraft of 8.

## MCP servers, codemode, and tool search

Managed host sessions load Pi's built-in MCP, `codemode`, and `tool-search` extensions by default, like a Pi CLI session. Sandbox sessions load only the MCP servers you pick for them ([MCP servers in a sandbox](sandbox.md#mcp-servers-in-a-sandbox)). No Oppi config flag controls this, and sessions pick the built-ins up when they start.

- **Servers** come from Pi's global `~/.pi/agent/mcp.json` (and a project `.pi/mcp.json` once Pi trusts the project). Credentials live in Pi's `~/.pi/agent/mcp-auth.json`; Oppi keeps no second store.
- **Tools** are named `mcp__<server>__<tool>` and follow each server's `exposure` setting (`codemode` by default, so tools are reached through the `codemode` tool). Every call, including calls from codemode scripts, goes through the normal tool pipeline, so permission extensions apply.
- **Connections** to a server that only `codemode` reaches open when a call first needs them, not when a [durable session](usage.md#durable-sessions) starts. Oppi keeps the last tool list each server reported (`mcp-tool-cache.json` in the data directory, separately for each sandbox workspace), so the tools and codemode's type declarations are there before it connects. A server Oppi has not connected with its current config, and one with `direct` or `deferred` tools, connects at session start. If a server needs sign-in or is down when a call first reaches it, that call fails with the reason and the session goes on; sign in from **MCP Servers** and call it again. Each connect refreshes the list: a script runs with the tools it started with, so a tool the server added since its last connect is there from the next script on. **MCP Servers** refresh probes the configured servers itself and does not depend on a session's connection.
- **Turn one off** with `"extensions": ["-builtin:mcp"]` (or `-builtin:codemode`, `-builtin:tool-search`) in Pi settings. A saved Agent names MCP servers (and the tools of each) on its **Tools** page and does not have to state transport: the server turns `codemode` or `tool_search` on when a named server's exposure needs it, and an Agent may also name either one in its own Pi tools. To turn a built-in on for a session that would otherwise exclude it, turn it on under **Pi → Tools → Optional Pi Tools**.
- **Keep one on:** `codemode` and `tool_search` are registered off, and MCP servers turn them on when their exposure needs them. To keep one on in every session, switch it on under **Pi → Tools → Optional Pi Tools**, which writes Pi's `defaultTools` (`["+codemode"]` with Pi's standard tools). The list shows only tools the loaded extensions register off, so a built-in turned off with `-builtin:<name>` is not listed. [Durable sessions](usage.md#durable-sessions) read the same setting for Pi's tools, `codemode`, and `tool_search`.
- **Stdio servers** run as host processes with your authority; configure only servers you trust. A normal session stop closes them. If another extension's shutdown handler hangs past five seconds, Oppi force-disposes the session without closing MCP servers, so a stdio server can outlive it; stop it from a host shell.
- Sandbox workspaces load only the global servers ticked for them, and terminal-owned Mirror sessions are untouched.

**Sign in from the phone.** Open **MCP Servers** in the sidebar (global servers) or **Workspace Settings → MCP Servers** (that workspace's servers), select a server, and choose **Sign In**. Open the authorization page (it follows **Settings → Open Links**) and paste the full loopback callback into Oppi. You can also run `pi mcp login <server>` on the host; a running session picks up the new credentials on its next turn. In-session `/mcp login <server>` shows the authorization URL in a phone notification and takes a pasted redirect URL through an input dialog, holding that session's prompt while it waits; Pi's five-minute callback timeout ends the wait. This fallback has not been tested against a live OAuth provider.

### Questions from MCP servers

A server can ask you for input in the middle of one of its tool calls, such as whether to send a message or which of three folders to use (MCP elicitation, form mode). Oppi tells a server it may ask only when you turn **Ask Questions** on for it: select the server in **MCP Servers**, pick **On a Card** or **On a Card or Link**, run `oppi mcp set <server> --elicitation form` or `--elicitation form-and-links` (`off` turns it off; add `--workspace <id>` for a workspace's own server), or write `"oppi": { "elicitation": "form" }` in its `mcp.json` entry. It is off by default. New [durable sessions](usage.md#durable-sessions) pick a change up; classic sessions never pass questions on.

- The question shows as an Ask card in the chat, on every device, and names the server. Each field of the server's form is one question: a list of choices, Yes or No, or text you type. Lengths, numbers, dates, and email and web addresses are checked, and an answer that does not fit is asked again with the reason. A field's default is the option marked **Default**.
- **Send** gives the server your answers. **Ignore**, or skipping every question, declines. If the card expires, or you stop the session, the server is told the question was cancelled. What each outcome does is up to the server.
- A question waits as long as the server's tool timeout, counted from when the card shows: 60 seconds unless its entry sets `timeout` (seconds). Meanwhile Oppi keeps the tool call from timing out, so the time you take never fails the call. The server can stop waiting sooner on its own (servers built on the official TypeScript SDK wait 60 seconds unless they ask for longer); the card then goes away.
- A server asks one question at a time: another it sends while its card is up is cancelled. The card stays up while any tool call of that server runs, and a server restart loses it, as it loses any running MCP call. Calls from codemode scripts are asked the same way.
- Your answers go to the server as you gave them. Servers must not ask for passwords or keys this way, and Oppi cannot stop one that does, so allow only servers you trust.

**Pages a server asks you to open.** A server that needs a secret or a third-party sign-in must not route it through Oppi; instead it asks you to open a page in your browser (MCP elicitation, URL mode). Settle the switch to **On a Card or Link** (`--elicitation form-and-links`, `"oppi": { "elicitation": "form-and-links" }`) for that server; **On a Card** refuses these questions. The card names the server, shows the host on its own and the whole address, and warns when the host is written so it can pass for another site (Punycode, or characters outside ASCII). Nothing is fetched before you act, and the page opens only from **Open in Browser**, in a browser Oppi cannot read (`SFSafariViewController`; the Mac's default browser).

- **Open in Browser** opens the page and tells the server you consented. That is all it means: the server learns the outcome when you finish the page and it continues, or from its own completion notice, which takes a card still up down as opened. **Ignore** declines. If the card expires, or you stop the session, the server is told the question was cancelled.
- Oppi opens only `https` addresses (and `http` on a localhost address, for a server under development), and never one carrying a username or password in it; anything else is refused to the server and nothing is shown.

### Project trust in managed host sessions

Before loading protected project resources, Oppi checks user-level `project_trust` extension handlers, then Pi's saved decisions in `~/.pi/agent/trust.json` (the closest parent wins), then the `defaultProjectTrust` setting (`always` allows, `never` declines).

Trust protects `.pi/settings.json`, `.pi/mcp.json`, `.pi/extensions`, `.pi/skills`, `.pi/prompts`, `.pi/themes`, `.pi/SYSTEM.md`, `.pi/APPEND_SYSTEM.md`, and project `.agents/skills`. A bare `.pi` folder does not prompt, and context files such as `AGENTS.md` still load. Trust controls resource loading, not tool permissions or filesystem confinement. A project with no protected resources needs no decision; if one appears mid-session (for example `.pi/mcp.json`), the next `/reload` resolves trust first.

With `ask`, the phone shows **Trust (remember)**, **Trust this session**, or **Don't trust (remember)**. Remembered choices use Pi's store, shared with the CLI. Dismissing, or no answer within 15 seconds, allows this session without saving. Session-only decisions persist through `/reload`, and a new runtime asks again.

Only a start with a phone attached before the runtime starts can prompt: opening a new or stopped session. Every other start is headless and uses a remembered decision, or allows without prompting when none exists (and does not remember that). That covers Resume (including after a server restart), scheduled starts, and `oppi session` starts.

A saved Agent names plugins and MCP servers instead of Pi extension handlers, so a start has no per-Agent extension preflight: the session resolves project trust as any session does, before a project extension runs.

**Workspace Settings** shows the answer as **Project Trust**, from the saved decision and `defaultProjectTrust` (it cannot predict a `project_trust` handler): **Trusted**, **Asks at session start**, or **Not trusted**. Skills, Extensions, and MCP Servers follow it. With **Asks at session start**, project items show as loading, because an unanswered prompt allows them. With **Not trusted**, project skills and extensions are not listed and their toggles are off (the server refuses them with `409`). Change a remembered **Don't trust** in Pi on the host.

Pi's host MCP commands (`pi mcp list`, `login`, `logout`), which the MCP Servers view uses for live status and sign-in, read a project `.pi/mcp.json` only after a remembered **Trust**. They ignore `defaultProjectTrust` and session-only answers. Without a remembered Trust, project servers show **Needs remembered trust** and sign-in is off, even when sessions load them. Choose **Trust (remember)** when a session asks, or trust the project in Pi on the host.

## MCP Servers view

MCP servers are managed where they load:

- **MCP Servers** in the workspace sidebar lists Pi's global `~/.pi/agent/mcp.json`. Global servers load in every host workspace.
- **Workspace Settings → MCP Servers** lists that workspace's `.pi/mcp.json`, then, read-only under **From Global**, the global servers that also load there. A global server that a same-name project server replaces shows **Replaced by project**. Project servers follow the workspace's [project trust](#project-trust-in-managed-host-sessions). A host workspace created without a folder gets one under `<dataDir>/workspaces/<name>`. In a sandbox workspace the page lists the global servers with a toggle for each one the sandbox may load, and a reason for any that cannot run there.

Each list runs one live probe in its own folder, which starts every configured server and can take several seconds. A list opens at once with the status from the server's last probe (or **Checking…** before the first one after the server starts) and updates when the new probe finishes; pull to refresh waits for a fresh probe. A change made while a probe runs waits for it to finish. After you add, change, remove, sign in to, or sign out of a server, the list does not show status from a probe made before that change. Select a server to see its tools and errors, enable or disable it, change exposure, set [Ask Questions](#questions-from-mcp-servers) (never, on a card, or on a card or link), sign in or out, or remove it. **+** adds a URL or command server to the list you are viewing. Use `${NAME}` references for headers, environment variables, and client secrets, because literal values and URL query values are redacted when read back and command arguments are shown as stored. Adding an existing name in the same scope is rejected; remove it first. Changes apply to new sessions or `/reload`.

A server's status comes from a real request with its stored credentials: **Connected** means the server accepted them during the probe. When it rejects them and refuses a token refresh, Pi deletes the dead tokens and the server shows **Needs sign-in**. A server that needs sign-in offers **Sign In**. In any other state it offers **Sign In Again**, which removes the stored credentials on the host before it starts a new sign-in. If you cancel that sign-in, the server stays signed out.

For OAuth, choose **Open Sign-In Page**. If no sign-in page appears within 30 seconds, the sign-in fails with that reason instead of waiting until it expires. After approval the browser might fail to load the loopback callback; copy the full `http://127.0.0.1:<port>/callback?...` URL and paste it into Oppi, which sends it only to this flow's waiting host listener. Leaving the screen keeps the flow available through **Continue Sign-In** and **Cancel Sign-In** on any MCP Servers list. While a sign-in is active, the list shows the last probe, and add, remove, enable, exposure, and sign-out changes are refused until it ends. A browser on the host can also complete the callback. Credentials stay in Pi's host-side store.

## Features

Plain Pi is chat, sessions and files. Every larger feature is a switch the server owner can turn off for every device that uses the server:

| Switch | Off |
| --- | --- |
| `agents` | Hides **Agents** in the sidebar and the Agent picker in Quick Session. Hiding only: schedules can still start a saved Agent |
| `schedules` | Hides **Schedules** and pauses every schedule: nothing runs on its own, and `oppi schedule run` is refused. Turned back on, each schedule runs at its next slot; slots that came due while it was off are skipped |
| `skills` | Hides **Skills** in the sidebar and Workspace Settings. Hiding only: sessions still use installed skills |
| `extensions` | Hides **Extensions** in the sidebar and Workspace Settings. Hiding only: sessions still use installed extensions |
| `mcp` | Hides **MCP Servers** in the sidebar and Workspace Settings, and new sessions load no MCP servers |
| `terminal` | Hides **Terminal** in the sidebar, in new panes, and in the chat and workspace bars |
| `rex` | Hides **Rex** in the sidebar, Rex in new panes, and Rex links, in this server's windows. Independent of Terminal |
| `herdr` | A terminal opened from this server's windows on a Herdr host opens a plain shell. Also needs Terminal |
| `browserPane` | **Web Pages in Panes**: web links open in a sheet instead of a pane |

Turn them on and off in Server Settings → **Features**, which applies at once on every connected device. **Plain Pi** there turns them all off, and **Turn All On** brings them back. From the host, `oppi config set features plainPi` (or `all`) sets every switch, and `oppi config set features.terminal true` sets one; those apply at the next restart. A switch that is not set is on, so older apps and older config files see every feature. Terminal settings, saved SSH hosts, and terminals already open stay on each device.

## Server Metrics

**Server Metrics** in the host pill menu shows the server's CPU, GPU (on macOS), memory, and disk (the volume holding the data directory) and the Oppi process's CPU, memory, sessions, and connections over the last hour, 24 hours, 7 days, or 30 days. Press and drag a chart to read a past value.

Sampling is opt-in and off by default; off runs nothing (no timer, reads, or files) and the menu item is hidden. Turn it on with the **Server Metrics** switch in Server Settings (applies at once) or `oppi config set serverMetrics.enabled true` (applies at restart).

When on, the server takes one sample every 30 seconds (about 1 ms of work, or 30 ms on macOS, where the GPU reading runs `ioreg`) and keeps 30 days of samples, about 2 MB a day (`OPPI_SERVER_METRICS_RETENTION_DAYS` changes it, together with the retention of the server's other diagnostic events). Samples stay in the `diagnostics/telemetry/` directory and also feed the optional Grafana dashboards. The app reads samples only while the page is open: the 1-hour and 24-hour views refresh every 30 seconds, and the 7-day and 30-day views load once and refresh when pulled. Turning sampling off stops new samples; files already written stay until they pass retention, and expired files are removed when you turn it off and at each server start.

| Server runs on | Section | CPU | Memory | GPU |
| --- | --- | --- | --- | --- |
| macOS | Host | All cores, with load average | Activity Monitor's Memory Used (app, wired, compressed) | Utilization, memory in use, and core count |
| Linux | Host | All cores, with load average | Total minus available, like `free` | No card |
| Linux container | Container | The container's CPU limit, or every CPU without one | Usage minus file cache against the memory limit, like `docker stats` | No card |

In a container, disk is the volume mounted at the data directory. Docker Desktop bind mounts from a Mac can report the shared folder's size wrongly; a named volume reports the VM disk.

The GPU card has no per-core view: macOS reports no per-core GPU use, and one job spreads across all of a GPU's cores, so a single utilization line is the honest picture.

## Running sessions across a restart

Sessions that were running when the server stopped come back when it starts again. This covers a normal stop or restart, an in-app update, and a crash or kill.

- Every running Oppi session resumes, one at a time, after the server is listening.
- A session that was mid-turn also gets a short message saying the server restarted and asking the agent to continue. Tool calls and background jobs that were running were stopped, so the agent is told to re-check them.
- Opening a session, or the app reconnecting, does not cancel that message. Sending the session a message, or stopping it, does: your message or stop wins.
- The message is best effort. If the session already runs a turn or refuses it, it is queued as a follow-up.
- A session that was being stopped stays stopped. Incognito and Pi TUI mirror sessions are not resumed, and a session whose workspace was deleted is skipped.

`server.log` records `session_restart.recorded`, `session_restart.resumed`, `session_restart.resume_failed`, and a `session_restart.resume_complete` summary, logged even when nothing was queued.

### Restart when turns finish

```bash
oppi server restart --drain                 # restart once running turns finish (waits at most 10 minutes)
oppi server restart --drain --max-wait 30m  # wait longer
oppi server restart --cancel                # cancel a pending restart
```

`--drain` asks the server for this data directory to restart itself once no session is mid-turn. It works however the server runs (background service, Mac app, or a foreground `oppi serve`), and returns at once with the sessions it waits for. Running it again shows the pending restart. The same is `POST /server/restart` (`{ "maxWaitMs": … }`), `GET` to read it and `DELETE` to cancel, with the owner token.

While a restart is pending:

- A busy session finishes its current turn, including its tool calls, the subagents it starts, and the messages it sends to other sessions.
- Each running session shows the status line "Server restart pending".
- New prompts and follow-ups wait. The app sends them as usual and shows a note that the message is held; after the restart, they go to their session in the order they were sent, starting the session if it stopped. Cancelling the restart sends them right away. Stopping a session withdraws what was held for it.
- A steer into a running turn goes through. So does input from a running turn to another session.
- An incognito session refuses new messages, because it does not come back after a restart. **Compact** and a summarizing tree jump are refused too. The app shows the refusal and keeps your text.
- Scheduled runs that come due are recorded and start after the restart. **Run now** works and is held like any prompt.
- Background jobs do not hold the restart, and neither does a session waiting for your answer. They come back as described above.

When no turn is running, the server restarts. At the `--max-wait` deadline (default 10 minutes) it restarts anyway: durable sessions continue their run after the restart, and classic sessions are interrupted and get the continuation message. `server.log` records `server.drain_requested`, `server.drain_input_held`, `server.drain_complete` (with `reason` `idle` or `deadline`, the sessions it cut short, and the held count), `server.drain_cancelled`, and `session_restart.held_input_delivered` after the restart. Exit code 4 means the running server predates `--drain`.

## Auth module

`auth.module` names an ES module, by absolute path, that adds owner policy to network access. It exports at least one of these functions; each can be async:

```js
// Admit or refuse every network request (HTTP, including /health and pairing, and every
// WebSocket upgrade) before the device token is checked. The owner Unix socket skips it.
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

- A refused gate answers `status` (default `403`) with `{"error": reason}` (default `Forbidden`). A gate that throws answers `403`.
- The app keeps its live connections open across access-token refreshes. Each time it does, roughly every ten minutes per connection, the gate runs again with the request that opened the connection. A refusal then closes that connection when its current token expires, and the app reconnects through the gate.
- An `approvePairing` that throws or does not return `{ allow: true }` denies with `403`. An allowed custom pairing still alerts the other devices and, once another device is paired, waits for approval on one of them ([Onboarding](onboarding.md#approving-a-new-device)).
- The module loads once at startup; restart to change it. If it cannot load (missing file, import error, a relative path, no `gate` or `approvePairing`, or a non-function export), the server keeps running but every network request answers `503 {"error":"auth_module_unavailable"}` and the log shows `auth.module_load_failed`. It never falls back to running without the module. The owner Unix socket and the `oppi` CLI keep working, so you can fix the path.
- Device keys, access tokens, refresh, revocation, and owner Unix-socket auth are not pluggable.

## Updating the server

A global npm install updates from iPhone **Server Settings → About This Server** or with `oppi update` ([Using Oppi](usage.md#server-settings)). Git checkouts use `git pull && npm install && npm run build`; a checkout linked with `setup.sh --install` can also be rebuilt and restarted from About This Server.
