# Settings

Oppi has three settings screens:

| Screen | Applies to | Open it from |
|---|---|---|
| [App Settings](#app-settings) | This device | **App Settings** at the bottom of the sidebar, or ⌘, |
| [Server Settings](#server-settings) | One server and every device paired with it, except the rows marked "this device" | The server switcher's menu, or **Settings → Servers** |
| [Workspace Settings](#workspace-settings) | One workspace | The workspace's settings button, or **Server Settings → Workspaces** |

## The sidebar

The sidebar (the iPhone's drawer) lists **All Sessions**, then **Pinned**, **Agents**, **Schedules**, **Skills**, **Extensions**, **MCP Servers**, **Terminal**, and **Rex**, then your workspaces and **App Settings**. A place shows only while its [feature](#features) is on for the server.

**Edit Sidebar** (the sliders button at the top) shows or hides each place and sets their order, on this device only.

The server switcher at the top changes servers and opens **Model Providers**, **Usage**, **Server Metrics** (when it is on), and **Server Settings**. **Usage** shows cost, tokens, and sessions by model and by workspace, over the range you choose.

**Skills**, **MCP Servers**, **Dictation Dictionary**, **Server Metrics**, and **Usage** are pages the server draws for the app. `oppi view show <id>` prints one as text on the server's Mac: `oppi view show oppi.mcp`, with `--page server/<name>` for one server, or `--scope workspace:<id>` for a workspace's page. A name it does not know lists the ones it does. When a newer server sends a row your app cannot draw, the app shows that row's text instead, and **Update Oppi for the full page** at the bottom.

## App Settings

| Page | What it sets |
|---|---|
| **Server on This Mac** | Mac only, under the paired servers: runs the app's own server as a login item, or says the `oppi server install` server is in use ([Keep it running](onboarding.md#keep-it-running)) |
| **General** | **Haptic Feedback**, **Keep Awake After Activity**, and **Open Links** (Oppi's in-app browser or your default browser) |
| **Appearance** | The theme: Dark, OLED, Light, Night, or a [custom theme](themes.md), chosen by hand or following iOS light and dark. **Pi Icon** is **Color** or **Monochrome**. |
| **Text** | **Message Text Size**, **Code Font**, **Code Text Size**, and **Monospaced Messages** |
| **Editor** | The [code editor](viewers.md#edit-files): keybindings, indentation, wrapping, **Auto-Save**, **Customize Keys**, and the **Reader Bar** |
| **Chat** | **Style**, **Animations**, **Busy Animation**, **Top Bar**, and **Quick Comments** ([below](#chat)) |
| **Session Rows** | The details and icon size of session rows |
| **Panes** | Where new [panes](panes.md) open. Shown only on a wide window. |
| **Voice & Dictation** | **Dictation Engine** (**On-device** or **Server**), **Dictation Animation**, **Voice Replies**, the window's server's **Dictation Dictionary**, and, while that server dictates through a speech service, **Send Selected Phrases to Server Dictation** |
| **Tailscale** | Oppi's in-app Tailscale connection, and **Set Up a Mac or Linux Computer** |
| **Terminal** | Saved hosts, **Rex on Your Tailnet**, **Tap in Terminal**, and the **Bottom Bar** ([Terminal](terminal.md)) |
| **Privacy & Security** | **App Lock**, **Confirm New Servers**, **AI Services** (the providers you allowed), **Load Remote Images**, **Draw Previews for Agents**, and **Send Diagnostics** ([Privacy](privacy.md)) |
| **Experiments** | **Live Voice**, **Live Activity**, and **Calendar Events**, all off by default |
| **Storage & About** | **Clear Local Cache**, the app version, and **Support & Contact** |

### Chat

**Style** sets how every chat looks, unless the chat's Agent sets its own (Agents → **Edit Agent** → **Chat Style**, saved on the Agent):

- **Full** (default): every tool call and thinking block.
- **Chat**: your messages as bubbles, replies as plain text, and each stretch of work folded into a "Worked" line you tap to open.

**Animations** is **On**, **Short** (spinners hold still; an icon plays briefly when something happens), or **Off**. Reduce Motion and Low Power Mode hold everything still whatever it says.

**Top Bar** chooses which buttons a chat's bar shows, and their order: **Files**, **Git**, **Outline**, **Context**, and **Terminal**. The rest stay in the **…** menu.

## Server Settings

| Row | What it does |
|---|---|
| **Model Providers** | Sign in to providers, enter API keys, and see [remaining quota](provider-quotas.md) |
| **Workspaces** | Every workspace, each opening its Workspace Settings |
| **Features** | Turn whole features off for this server ([below](#features)) |
| **Dictation Dictionary** | Names and terms that help dictation, for all workspaces. Tap a phrase to rename, move, or delete it; each change saves at once. |
| **Prompt Texts** | Read, edit, or reset the three texts below ([What an agent sees](agents.md#what-an-agent-sees)) |
| **Paired Devices** | List devices and **Revoke** one |
| **About This Server** | Connection, uptime, versions, [voice backend](server-admin.md#voice) states, and [updates](server-admin.md#update) |
| **Badge Icon** | This server's badge in the switcher (this device) |
| **Mobile Output Guide**, **Oppi Docs Hint**, **Oppi CLI Hint** | Optional additions to a session's prompt, all off on a new server |
| **Server Metrics** | Sample the server's CPU, memory, disk, and GPU every 30 seconds for the **Server Metrics** page, which shows the last hour to the last 30 days. Off by default. Samples are kept 30 days under `diagnostics/telemetry/` in the data directory; `OPPI_SERVER_METRICS_RETENTION_DAYS` changes that. |
| **Durable Sessions** | Off by default: every new session is Classic. On, new sessions start on the [durable engine](sessions.md#durable-sessions), and Quick Session can start one Classic. Turning it off keeps sessions that are already durable working. **Start Sessions as Durable** (this device, on unless you turn it off) shows under it while it is on. |
| **Notifications** | **Push Notifications** and **Live Activities** for this device on this server ([Notifications](notifications.md)) |
| **Lock Server** | Ask for Face ID, Touch ID, or the passcode before showing this server (this device) |
| **Remove Server** | Unpair this device. Nothing on the server is deleted. |

### Features

Plain Pi is chat, sessions, and files. Every larger feature is a switch in **Server Settings → Features**, for every device that uses the server. Changes apply at once.

| Switch | When off |
|---|---|
| **Agents** | Hides **Agents** and the Agent picker in Quick Session. Schedules can still start an Agent. |
| **Schedules** | Hides **Schedules** and pauses every schedule. Back on, each runs at its next slot. |
| **Skills** | Hides **Skills**. Sessions still use installed skills. |
| **Extensions** | Hides **Extensions**. Sessions still use installed extensions. |
| **MCP Servers** | Hides **MCP Servers**, and new sessions load no MCP servers. |
| **Terminal** | Hides **Terminal** in the sidebar, new panes, and the chat and workspace bars. |
| **Rex** | Hides **Rex** and Rex links. Independent of Terminal. |
| **Herdr** | A terminal on a Herdr host opens a plain shell. |
| **Web Pages in Panes** | Web links open in a sheet instead of a pane. |
| **Live Streams** | Off on a new server. On, programs on the server's Mac can publish video for its devices to watch ([Live streams](live-streams.md)). |

**Plain Pi** turns them all off and **Turn All On** turns them all on. From the host: `oppi config set features plainPi` (or `all`), or `oppi config set features.terminal false` for one, then restart.

## Workspace Settings

The header opens **Details**: name, description, icon, and **Workspace Folder**.

| Row | What it does |
|---|---|
| **Instructions** | Text added to the prompt of every session in this workspace |
| **Skills**, **Extensions** | Turn a Skill or a Pi extension on or off for this workspace. The switches write Pi's resource settings for the workspace's folder. |
| **MCP Servers** | The workspace's own `.pi/mcp.json` servers, and the global ones that load here ([MCP servers](mcp.md)) |
| **Dictation Dictionary** | Terms for this workspace, beside the list for all workspaces |
| **Network Access** | A [sandbox](sandbox.md) workspace's **Allowed Hosts** |
| **Show Changes in Chat** | Show the branch, changed files, and line counts above this workspace's chats |
| **Project Trust** | Read-only: **Trusted**, **Asks at session start**, or **Not trusted** ([Project trust](mcp.md#project-trust)) |
| **Lock Workspace** | Ask for device authentication before showing this workspace (this device) |
| **Delete Workspace** | Removes the workspace from Oppi, not its folder or files |

## Extensions

**Extensions** in the sidebar lists everything that can add tools, hooks, or prompt text to sessions on this server: Pi extensions, and [plugins](extensions/plugins.md) for durable sessions. Each row is marked **Plugin**, **Pi extension**, or both, and **Built-in** for the ones Oppi ships.

- Open a row for its source, its tools, its prompt sections, and the **Enabled** switch. Turning on a Pi extension here writes Pi's user settings, so terminal Pi loads it too.
- Rows that failed to load are under **Needs Attention**, with the error first.
- **Reload** loads plugins again without a restart and shows the result under **Last Reload**.
- From the host: `oppi extensions list`, `enable <name>`, `disable <name>`, and `reload`.

Oppi installs no Pi extension by itself, and a session without an Agent is plain Pi with your Pi settings and the workspace's. The built-in plugins:

| Plugin | Adds | Default |
|---|---|---|
| File tools, project context | What a durable session needs to match Pi | **Always on** |
| `oppi-notify` | The `notify` tool ([Notifications](notifications.md)) | On while a device has push on |
| `ask` | The `ask` tool: questions as cards | Off |
| `background-jobs` | Long shell commands run as jobs shown above the composer | Off |
| `subagents` | The `subagent` tool ([Subagents](sessions.md#subagents)) | Off |
| `oppi-sql-explorer` | SQL explorer tools | Off |
| `cached-compaction` | Durable compactions that reuse the provider's prompt cache. It applies while the cache is still warm and reading it is cheaper; otherwise the session compacts as usual. The summary request counts in the session's usage. | Off |
| `auto-name` | Names an unnamed session from its first message with a small model. The model is set in `~/.pi/agent/auto-name.json` as `{ "model": "provider/model-id" }`. A session on an OpenAI Codex subscription names nothing until that file sets a model of another provider. | Off |
| `example-*` | Four [example plugins](extensions/plugins.md#examples) | Off |

An [Agent](agents.md) gets the plugins it names whether or not they are on here.

## Skills

**Skills** in the sidebar lists the Skills Pi finds for your user: **Needs Attention**, **Enabled**, and **Disabled**. A Skill's page has its server default switch, where it comes from, and **Browse Files**. Files of a Skill you own open in the [editor](viewers.md#edit-files); package Skills are read-only. New sessions use a changed setting.

## Edit with Oppi

Instead of editing a setting by hand, describe the change. Each request starts an ordinary session on the server's default engine, and opens its chat. Its first message is your request after a prompt that names what to change and how: the `oppi` CLI for Agents, schedules, and workspaces, the file's path for the rest.

| To change | Where |
|---|---|
| Agents, schedules | The composer in the **Agents** or **Schedules** list creates one. The **Describe a change…** bar on an Agent's or schedule's page changes it. |
| Workspaces | **Create with Oppi** in the create sheet; the bar in Workspace Settings |
| Custom themes | The composer in **Settings → Appearance → Custom Themes**; swipe a theme for **Edit with Session** |
| Skill files, extensions, Pi's `SYSTEM.md` | **Edit with Session** in the file reader's **…** menu, or the bar on the page |

The session runs in a host workspace, because what it changes is on the host: the workspace the composer names when it is a host workspace, else the one it belongs to or the one you are in, else the last one you used. With no host workspace on the server, the first request creates one named **Home** and runs there; later requests use it too. Like **Let Oppi Create a Folder**, it gets a new folder in the server's data folder, because a workspace may not sit at your home folder itself. Home is an ordinary workspace: rename or delete it like any other. The session is like any other in its workspace, with your prompt, tools, extensions, and permissions; no extra confirmation step guards its changes.
