# Agents and schedules

> **With an Oppi server.** On Pi Roam: [Saved agents on Pi Roam](pi-roam.md#saved-agents-and-other-chats) and [schedules](pi-roam.md#schedules).

An Agent is a saved role: a name, an icon, a model, instructions, and the tools it may use. Start a session with one from Quick Session, a schedule, the CLI, or as a subagent.

A session without an Agent is plain Pi: Pi's tools and prompt, with your Pi settings and the workspace's.

## Create and edit an Agent

- **In the app:** open **Agents** in the sidebar. Describe a new Agent in the list's composer ([Edit with Oppi](settings.md#edit-with-oppi)), or open an Agent and choose **Edit Agent**.
- **From the host:** `oppi agent create`, `oppi agent update <agent>`, `oppi agent list`, and `oppi agent archive <agent>`. `oppi agent create --help` lists every flag. `--chat-style full|chat` sets how its chats look; `--chat-style default` follows **Settings → Chat → Style** again.

| Section | Sets |
|---|---|
| **Identity** | Name, description, and icon |
| **Model**, **Thinking Level** | The model its sessions start with, or the server default |
| **Fallback Models** | Models a durable session switches to, in order, when a run fails on a quota, rate limit or 429 ([Sessions](sessions.md#when-a-model-fails)). Empty by default |
| **System Prompt** | The Agent's instructions. **Prompt Mode** is **Append** (added to Pi's prompt) or **Replace** (used in its place). |
| **Tools** | What the Agent may do ([below](#tools)) |
| **Context** | **Read AGENTS.md** (on) and **Read past sessions** (off) |
| **Launch Constraints** | The engine, runtime, and workspaces it may start in ([below](#launch-constraints)) |
| **Chat Style** | How its chats look: **Full**, **Chat**, or the app setting. Saved on the Agent, so every device and `oppi agent create --chat-style chat` agree |

### Tools

A new Agent is plain Pi. It reaches only what you name:

- **Pi Tools:** **Pi defaults** (what **Agents → Pi → Tools** sets for the server) or an exact set, including the optional `codemode` and `tool_search`.
- **Ask me**, **Notify me**, **Subagents:** whether it can ask you a question, send a push when a result is ready, and start child sessions. All off until you turn them on.
- **Plugins** and **MCP Servers:** lists you choose, **None** until you pick. An Agent gets a plugin it names even while that plugin is off for other sessions. An MCP server can be narrowed to some of its tools.
- **Skills:** **All** (what Pi finds) or a list you choose.

When an Agent names a plugin or MCP server the server cannot load, its session starts without it and shows a warning.

In a durable session with `codemode`, every tool but `read`, `write`, `edit`, `bash`, and `codemode` is called from `codemode` scripts ([Tools and code mode](sessions.md#tools-and-code-mode)). An Agent with its own Pi tool set that turns on **Ask me**, **Notify me**, **Subagents**, a plugin, or an MCP server gets `codemode` for them, unless a subagent spawn excludes `codemode`: its tools are then offered directly.

### Launch constraints

**Engine** set to **Durable** makes every session of the Agent [durable](sessions.md#durable-sessions): from Quick Session, the CLI, schedules, and as a subagent. While Durable Sessions is off on the server, the Agent does not start; it never falls back to Classic. From the host: `oppi agent update <agent> --required-engine durable`.

### Icons

An icon is an emoji, an SF Symbol, a Genmoji, or an image: a PNG or an animated WebP. A symbol icon can animate (**Bounce**, **Pulse**, **Breathe**, **Wiggle**, or **Rotate**). Workspace icons take the same choices.

To set an image from the host:

```bash
oppi agent update <agent> --icon-image icon.webp
```

For an animated icon, use WebP (a GIF is refused; `gif2webp old.gif -o icon.webp` converts one). The limits are 1 MiB, 1,024 pixels a side, and 600 frames. Draw a full-bleed square with the subject in the middle 80%, because Oppi clips it to rounded corners or a circle, and make frame 0 the sharpest: it shows wherever the icon holds still.

## What an agent sees

A session's prompt is built from these parts. A chat's **Context** panel shows what one session loaded.

| Part | Comes from | You control it with |
|---|---|---|
| Pi's system prompt | `~/.pi/agent/SYSTEM.md` (or a trusted project's `.pi/SYSTEM.md`), else Pi's default, then `APPEND_SYSTEM.md` | Those files. The **Pi** entry under **Agents** opens `SYSTEM.md` in the editor. |
| Project context | `AGENTS.md` files | The files; an Agent's **Read AGENTS.md** |
| Skills | Pi's skill discovery | **Skills**; an Agent's **Skills** |
| Tool descriptions | Pi's tools, extensions, plugins, MCP servers | **Extensions**, **MCP Servers**, **Pi Tools**; an Agent's **Tools** |
| Workspace instructions | **Workspace Settings → Instructions** | That text. Always sent. |
| Agent instructions | The Agent's **System Prompt** | That text. Always sent. |
| **Oppi Docs Hint** | Names the folder of these docs, so an agent can answer questions about Oppi | Its switch in Server Settings. Host sessions only. |
| **Oppi CLI Hint** | Tells an agent how to list, start, message, and stop sessions with `oppi session` | Its switch. Host sessions only. |
| **Mobile Output Guide** | Tells an agent which links, embeds, and Markdown Oppi renders | Its switch. Not sent after an Agent's **Replace** prompt, or to terminal-owned sessions. |

Oppi adds the last three only when you turn them on. **Server Settings → Prompt Texts** shows each text as sessions get it. You can edit one or **Reset to Oppi's Default**. A new session, or a running one after `/reload`, uses the current settings.

A durable session sends these parts in one order: Pi's system prompt, project context, `APPEND_SYSTEM.md` and the Agent's instructions, Skills, the workspace instructions and Oppi's texts, plugin guidance, then the working directory. A classic session keeps Pi's order: `APPEND_SYSTEM.md`, the Agent's instructions, the workspace instructions, and Oppi's texts follow Pi's system prompt, ahead of project context.

A sandbox session starts from Oppi's sandbox prompt instead of `SYSTEM.md` and never gets the two hints ([Sandbox](sandbox.md)).

## Schedules

A schedule sends a prompt on a timer. Open **Schedules** in the sidebar and describe one in the composer, or run:

```bash
oppi schedule create --workspace <workspace> --agent <agent> --prompt "Summarize yesterday's commits" --cron "30 8 * * 1-5"
```

- **Trigger:** `--at <iso>` runs once, `--every <duration>` repeats (`15m`, `1h`, `1d`), and `--cron <expr>` follows a cron expression. A one-time schedule moves to Archived after its run succeeds.
- **Target:** a workspace, an Agent, or an existing session (`--session`). For an existing session, **Delivery** decides what happens when the session is mid-turn: **Automatic** and **Follow-up** queue the prompt after the turn, and **Steer** redirects the turn.
- **Engine:** each run's new session starts on the server's [default engine](sessions.md#durable-sessions) at that time; `--engine classic` or `--engine durable` fixes it.
- **Manage:** `oppi schedule list`, `run`, `runs`, `pause`, `resume`, and `archive`.

In the app, **Schedules** opens as a **List** or a calendar (**Day**, **Week**, and **Month** on iPad).

- Each schedule's card says when it runs, how its latest run went, and what that cost, subagents included.
- The calendar marks a day red when a run failed and orange when one waits on you.
- Tap a past or running run to open its session, or a future one to open its schedule. Touch and hold a run for **Run Now**, **Pause Schedule**, **Show Schedule**, and **Last Run's Session**.

A schedule runs on your server, so its prompt goes to its model provider each time without the app asking first. **Run Now** asks ([Privacy](privacy.md#ai-sharing-consent)).

### Calendar events

**Settings → Experiments → Calendar in Schedules** (off by default) shows this device's calendar events beside the runs. Touch and hold an event for **Schedule Agent…**, which creates a one-time schedule with the event's details in its prompt. Events stay on the device until you save one ([Privacy](privacy.md#calendar)).
