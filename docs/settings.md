# Settings

> **With an Oppi server.** App Settings are the same on Pi Roam; the rest differs: [Using Oppi with Pi Roam](using-pi-roam.md).

Oppi has three settings screens:

| Screen | Applies to | Open from |
|---|---|---|
| [App Settings](#app-settings) | This device | **App Settings** at the bottom of the sidebar, or ⌘, |
| [Server Settings](#server-settings) | One server and all its paired devices (except rows marked *this device*) | Server switcher menu, or **Settings → Servers** |
| [Workspace Settings](#workspace-settings) | One workspace | Workspace settings button, or **Server Settings → Workspaces** |

## The sidebar

The sidebar (drawer on iPhone) lists **All Sessions**, **Pinned**, **Agents**, **Schedules**, **Skills**, **Extensions**, **MCP Servers**, **Terminal**, **Rex**, your workspaces, and **App Settings**. **Schedules** and **MCP Servers** appear only when enabled on the server. Tap the **Workspaces** heading to fold or unfold your workspaces, and **Edit Sidebar** (sliders icon) to hide or reorder items on this device.

The server switcher at the top changes servers and opens **Providers**, **Usage** (cost, tokens, and sessions by model/workspace), **Server Metrics** (when enabled), and **Server Settings**.

## App Settings

| Page | Sets |
|---|---|
| **General** | **Haptic Feedback**, **Keep Awake After Activity**, **Open Links** (in-app or default browser) |
| **Appearance** | Theme (Dark, OLED, Light, Night, or [custom theme](themes.md)), light/dark follow, **Pi Icon** (Color or Monochrome) |
| **Text** | **Message Text Size**, **Code Font**, **Code Text Size**, **Monospaced Messages** |
| **Editor** | [Code editor](viewers.md#edit-files): keybindings (Vim), indentation, wrapping, **Auto-Save**, **Customize Keys**, **Reader Bar** |
| **Chat** | **Style**, **Animations**, **Busy Animation**, **Top Bar**, **Quick Comments** ([below](#chat)) |
| **Session Rows** | Row details and icon size. With an Oppi server also **Agent Summary** (the thread strip) and **Row Detail** (what a lead's compact rows show); Pi Roam's lists have no threads |
| **Panes** | Default placement for new [panes](panes.md) (wide windows only) |
| **Voice & Dictation** | **Voice Replies**, **Dictation Engine** (**On-device**, **Server**, or your own **Dictation Server**), **Words**, **On-Device Model** (**Apple**, or **Cohere Nano** once downloaded; iPhone and iPad), **Show Final-Pass Changes**, animation, server **Dictation Dictionary**, and sending phrases to server dictation ([below](#voice--dictation)) |
| **Tailscale** | In-app Tailscale connection and **Set Up a Mac or Linux Computer** |
| **Terminal** | Saved hosts, **Rex on Your Tailnet**, **Tap in Terminal**, **Bottom Bar** ([Terminal](terminal.md)) |
| **Privacy & Security** | **App Lock**, **Confirm New Servers**, **AI Services**, **Views in Chats** ([MCP](mcp.md#views-in-the-chat)), **Load Remote Images**, **Draw Previews for Agents**, **Send Diagnostics** ([Privacy](privacy.md)) |
| **Experiments** | **Live Voice**, **Live Activity**, **Calendar in Schedules** where a paired server has schedules (all off by default). [Phone tools](phone-tools.md) are not an experiment: turn them on from **MCP Servers → Phone**. Not shown after **Continue Without a Computer** |
| **Storage & About** | **Clear Local Cache**, version, **Acknowledgements** (the third-party notices the app carries), **Support & Contact** |

### Chat

**Style** applies to every chat unless the chat's Agent overrides it (**Edit Agent → Chat Style**, saved on the server):

- **Full** (default): shows every tool call and thinking block.
- **Chat**: bubbles for your messages, plain text replies, and collapsed `"Worked"` summaries you tap to expand. A subagent's report, a compaction, a fresh start, and a background job's result are each one line you tap to open in place.

**Animations** is **On**, **Short**, or **Off** (Reduce Motion and Low Power Mode always hold animations still). **Busy Animation** picks what a running turn shows, with a live preview: **Orbiting**, **Searching**, **Solving**, **Pi** (braille dots), **GoL** (Game of Life), or **Elves** (the sidebar's π, two elves in the model's color moving its blocks around). **Top Bar** chooses and orders **Files**, **Changes**, **Outline**, **Session Info**, **Terminal**, and a plugin's views on the chat bar; all of them are behind the chat's **+**.

### Voice & Dictation

**Dictation Engine** decides where your speech goes when you tap the composer mic:

- **On-device** (default): the **On-Device Model** turns it into text on this device, and the audio never leaves it.
- **Server**: your paired server's speech service ([Voice](server-admin.md#voice)), offered only when the server has one. On a server without one, the on-device model dictates.
- *Your dictation server's name*: a transcription server you choose, straight from the app. Offered once you [set one up](#dictation-server).

**On-Device Model** picks that model:

- **Apple** (default): built in. It starts fastest and knows more languages, but is less accurate.
- **Cohere Nano · 8-bit**: more accurate, in 14 languages: Arabic, Chinese, Dutch, English, French, German, Greek, Italian, Japanese, Korean, Polish, Portuguese, Spanish, and Vietnamese. Text appears while you speak. It detects the language you speak, and when a take mixes Chinese, Japanese, or Korean with another language, the final pass reads each stretch in its own language. It needs an iPhone or iPad with enough memory; on another device its row is dimmed and says so.

**Download** on the Cohere Nano row fetches the model from Cohere Labs on Hugging Face, a 916 MB download that takes about 548 MB once the app prepares it for this device, and chooses it. It asks first on cellular data and keeps going while Oppi is in the background; if it fails, **Resume** continues it (or **Retry** tries again). Until the model is ready, Apple dictates. A take also uses Apple when the device is short on memory or too hot, or when your keyboard is in a language Cohere Nano does not know, and if Cohere Nano fails during a take, Apple transcribes the recorded audio, so the take is kept. **Delete Model**, in the ready row's menu, removes the model. [Privacy](privacy.md#dictation-and-voice) says what the download sends and what stays on this device.

#### Dictation Server

**Voice & Dictation → Dictation Server** takes any server that speaks OpenAI's documented transcription API (live text over a Realtime transcription session): one on your own computer, or a company's service, whose terms then apply to your audio.

- **Address** and **Key**: type them, or use **Scan QR Code** or **Paste Code or Address**. A code is `{"base_url": "https://…", "api_key": "…"}`. The address has to be `https://`; `/v1` is added when it names no version. On a Tailscale address, Oppi's own [Tailscale](onboarding.md#tailscale) works, and so does the Tailscale app. **Save** makes the server your **Dictation Engine**. The app uses one server at a time and asks before it replaces the one you have.
- **Status** says whether it works: the app opens a live session without sending audio. If it doesn't work, the page says why: the server can't be reached, it refused the key, it needs a model, or something else answers at that address. **Check Again** repeats it.
- **Model** and **Model for Whole Recordings** are optional: without one, the server chooses. They offer the server's own list when it has one; otherwise type the name. The second is used for recordings: when the connection is too weak for live text, each phrase goes as a small recording during the take, and when live text was lost, what is missing goes that way after you stop.
- **Remove Dictation Server** deletes the address and the key from this device, and gives back the engine you had before.

It works wherever you can dictate: every chat, Quick Session, the terminal, and the app without a server. The first time, the app names the server and asks before it sends audio. While the server is known not to work, the on-device model dictates from the start of the take. On a connection too weak for live text, each phrase's text comes a little after you finish it. If the connection is lost while you speak, recording goes on; when you stop, the app sends what the server doesn't have yet as recordings, and if the server doesn't take those either, Apple transcribes it on this device. When that fails too, or the take ran past 30 minutes without live text, the app keeps the text it has and says that the end may be missing. A notice says why when it is something you can fix, such as a missing model or a refused key, and opens this page.

The app sends your [Words](#words) with the audio, as the API's `keywords`, and no language. It never sends a paired server's [Dictation Dictionary](server-admin.md#dictation-dictionary) there. A server that refuses keywords gets the audio without them, and its page says so.

#### Words

**Voice & Dictation → Words** is one list of names and terms to expect when you dictate, kept on this device. It needs no server. **+** adds one or several, one per line; tap a word to change or delete it, or swipe it. The list holds up to 100 words of at most 256 bytes each, 8192 bytes in all.

- On-device dictation (Apple and Cohere Nano) uses it together with your paired server's Dictation Dictionary. The two share those same limits, and the server's phrases come first.
- Your [dictation server](#dictation-server) gets it with the audio. Words with `<` or `>` are left out there, because the API refuses them.
- **Server** dictation doesn't use it: that has its own Dictation Dictionary, which stays as it is.

While a paired server with dictionary phrases is connected, **Copy from** *its name* **Dictionary** shows them, all workspaces' lists included, and copies those you don't have yet. Nothing changes on the server.

**Show Final-Pass Changes** (on by default) applies when the final pass changes words you saw while speaking. The composer marks the changes in the text (new words in green, removed words struck through) and says how many words changed, with **Show** and **Undo**. **Show** opens the final text as a word diff: removed words struck through, new words in green, and unchanged stretches folded into "…" that open when you tap them; case and punctuation changes stay behind their own toggle. **Undo** goes back to the text you saw. The notice stays until you edit, send, or dictate again.

## Server Settings

| Row | Does |
|---|---|
| **Providers** | Connected providers with what each offers (Chat, Image, Classifier, Voice) and [remaining quota](provider-quotas.md); what runs on the server's own machine; **Add Provider** to search every provider, sign in, or set an API key. Each section folds, and stays folded on this device |
| **Workspaces** | Opens each workspace's settings |
| **Dictation Dictionary** | Server-wide names and terms for dictation (saves immediately) |
| **Prompt Texts** | Read, edit, or reset the three optional prompt texts ([What an agent sees](agents.md#what-an-agent-sees)) |
| **Paired Devices** | List and **Revoke** paired devices |
| **About This Server** | Connection, uptime, versions, address and fingerprint, [voice backend](server-admin.md#voice) status, and [updates](server-admin.md#update) |
| **Name** | What this device calls the server, wherever the app names it. Leave it empty for the server's own name. The server's address and fingerprint stay in **About This Server** *(this device)* |
| **Badge Icon** | Server badge in the switcher *(this device)* |
| **Mobile Output Guide**, **Oppi Docs Hint**, **Oppi CLI Hint** | Optional prompt additions (all off on a new server) |
| **Server Metrics** | Samples CPU, memory, disk, and GPU every 30 s (kept 30 days in `diagnostics/telemetry/`; override with `OPPI_SERVER_METRICS_RETENTION_DAYS`). Off by default. |
| **Durable Sessions** | Off by default (new sessions are Classic). On: new sessions start [durable](sessions.md#durable-sessions), with a per-device **Start Sessions as Durable** toggle underneath. |
| **Schedules**, **MCP Servers**, **Live Streams**, **Provider Sign-In** | Server-wide [feature switches](#feature-switches) |
| **Notifications** | **Push Notifications** and **Live Activities** for this server *(this device)* ([Notifications](notifications.md)) |
| **Lock Server** | Require Face ID / Touch ID / passcode before showing this server *(this device)* |
| **Remove Server** | Sign this device out of the server and delete what the device kept for it, after you confirm (deletes nothing else on the server). When the server doesn't answer, the app removes it anyway and says where to end the sign-in. To reconnect, the device needs a new pairing code or link. |

### Feature switches

Four switches in **Server Settings** toggle server features immediately for every paired device (from the host: `oppi config set features.<name> true|false` and restart):

| Switch | Behavior |
|---|---|
| **Schedules** | Off hides **Schedules** and pauses scheduled runs; back on resumes at the next slot |
| **MCP Servers** | Off hides **MCP Servers** and stops new sessions from loading MCP servers |
| **Live Streams** | Off on a new server; on allows local RTMP publishing ([Live streams](live-streams.md)) |
| **Provider Sign-In** | Off hides **Connect** in **Providers**, and the server takes no new sign-in, API key, or sign-out; for a server whose providers are set up outside Oppi |

Other sidebar places (Agents, Skills, Extensions, Terminal, Rex) are always available; hide them per device with **Edit Sidebar**. Terminal and Rex connect from this device to your own computers, so they work with any server. The **Sandbox** switch for a new workspace appears only when the server's host has QEMU ([Sandbox workspaces](sandbox.md)).

## Workspace Settings

Tap the header for **Details** (name, description, icon, **Workspace Folder**).

| Row | Does |
|---|---|
| **Instructions** | Prompt text added to every session in this workspace |
| **Skills**, **Extensions** | Per-workspace Skill and Pi extension toggles (writes Pi workspace settings) |
| **MCP Servers** | Workspace `.pi/mcp.json` and global MCP servers ([MCP servers](mcp.md)) |
| **Dictation Dictionary** | Workspace-specific dictation terms |
| **Network Access** | [Sandbox](sandbox.md) **Allowed Hosts** |
| **Show Changes in Chat** | Show branch, changed files, and line counts above chats |
| **Project Trust** | Read-only status (**Trusted**, **Asks at session start**, or **Not trusted**; [Project trust](mcp.md#project-trust)) |
| **Lock Workspace** | Require device authentication *(this device)* |
| **Delete Workspace** | Removes the workspace record from Oppi (leaves folder and files intact) |

## Extensions

**Extensions** in the sidebar lists Pi extensions and durable [plugins](extensions/plugins.md), tagged **Plugin**, **Pi extension**, or both, plus **Built-in**.

- Open a row for its source, tools, prompt sections, and **Enabled** toggle (toggling a Pi extension writes Pi's user settings). Load errors appear under **Needs Attention**.
- **Reload** reloads plugins without restarting the server. CLI: `oppi extensions list|enable|disable|reload`.

Switchable built-in plugins (in addition to always-on core file/context tools and built-in views for **Skills**, **MCP Servers**, **Dictation Dictionary**, **Usage**, and **Server Metrics**):

| Plugin | Adds | Default |
|---|---|---|
| `oppi-notify` | `notify` push tool ([Notifications](notifications.md)) | On while a device has push on |
| `live-streams` | Chat **Live** pill for active session streams ([Live streams](live-streams.md)) | On |
| `working-words` | Custom status phrases while working | On |
| `ask` | `ask` tool (interactive question cards) | Off |
| `background-jobs` | Background shell jobs and chat **Jobs** pill ([Sessions](sessions.md#composer-pills-subagents-jobs-and-live)) | Off |
| `subagents` | Subagent tools (`subagent__spawn`, `__send`, `__wait`, `__stop`, `__list` in durable sessions; `subagent` in classic) and chat **Subagents** pill | Off |
| `oppi-sql-explorer` | SQL explorer tools | Off |
| `cached-compaction` | Durable compaction reusing a warm prompt cache when cheaper | Off |
| `auto-name` | Names unnamed sessions from their first message (`~/.pi/agent/auto-name.json`: `{ "model": "provider/model-id" }`, e.g. `omlx/<id>` or any OpenAI-compatible provider in `~/.pi/agent/models.json`; thinking is off for the side call; required for OpenAI Codex subscriptions) | Off |
| `rex-panes` | `rex_start`, `rex_send`, `rex_read` tools running commands in [Rex](terminal.md#rex) panes (`rex_send` with `wait: true` runs one turn of an agent in a pane, like a subagent), and a chat **Rex Panes** pill with each pane's live status ([README](https://github.com/duh17/oppi/tree/main/server/plugins/rex-panes)); needs Rex on the server's Mac | Off |
| `composer-suggestions` | After each reply—or when a pending ask/input accepts a typed answer—a small-model side call (thinking off) suggests up to 3 short drafts, shown as chips above the empty composer; a tap fills the composer and never sends (`~/.pi/agent/composer-suggestions.json`: `{ "model": "provider/model-id" }`, e.g. `omlx/<id>` or any OpenAI-compatible provider in `~/.pi/agent/models.json`; cost and what is sent in its [README](https://github.com/duh17/oppi/tree/main/server/plugins/composer-suggestions)) | Off |
| `fresh-start` | `fresh_start` tool: the agent writes a hand-off and continues in a new model context of the same chat, carrying its hand-off and every message it has not answered yet; shows as a **Fresh start** row. Meant for a long-lived Agent: name it in the Agent's plugins | Off |
| `example-*` | Five [example plugins](extensions/plugins.md#examples) | Off |

A saved [Agent](agents.md) receives every plugin it names even if disabled here.

**Inspecting built-in pages from the CLI:** `oppi view show <id>` prints server-drawn pages (**Skills**, **MCP Servers**, **Dictation Dictionary**, **Usage**, **Server Metrics**) as text—for example `oppi view show oppi.mcp --page server/<name>` or `--scope workspace:<id>`.

## Skills

**Skills** lists Pi's discovered Skills (**Needs Attention**, **Enabled**, **Disabled**) with server default toggles and **Browse Files**. User-owned Skill files open in the [editor](viewers.md#edit-files); package Skills are read-only. Changes apply to new sessions.

## Edit with Oppi

Instead of filling out a form (the native forms stay in the same sheets), describe the change. Each request starts an ordinary session on the server's default engine, in a host workspace. Its first message is your request, after a prompt that tells it to use `oppi` CLI commands (for Agents, schedules, and workspaces) or to edit the target file:

| Target | Entry point |
|---|---|
| Agents, schedules | List composer to create; **Describe a change…** bar on an item to edit |
| Workspaces | **Create with Oppi** in the create sheet; bar in Workspace Settings |
| Custom themes | Composer in **Settings → Appearance → Custom Themes**; swipe for **Edit with Session** |
| Skills, extensions, `SYSTEM.md` | **Edit with Session** in the reader's **…** menu, or the bar on the page |

If the server has no host workspace yet, the first request creates one named **Home** in Oppi's data directory. The session runs with your normal workspace permissions and no extra confirmation step.
