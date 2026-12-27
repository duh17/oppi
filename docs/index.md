# Oppi

Oppi is the iPhone and iPad app for [Pi Roam](https://pi.dev/roam), an independent project not made by Earendil. It shows the agents that work on a computer you own, and that computer keeps your projects, chats, and keys. It also works with an Oppi server, Oppi's own server for [Pi](https://github.com/earendil-works/pi) coding sessions.

For an Oppi server, Pi owns the coding-agent manual: slash commands, skills, compaction, and the TUI are in [Pi's usage guide](https://github.com/earendil-works/pi/blob/main/packages/coding-agent/docs/usage.md).

## Start here

| You | Read |
|---|---|
| Have Pi Roam, or neither yet | [Oppi for Pi Roam](pi-roam.md): one sentence in a chat, then scan a code |
| Have paired your phone and want to know your way around | [Using Oppi with Pi Roam](using-pi-roam.md) |
| Own the Pi and ask what the plugin does there | [How it behaves](../pi-extensions/oppi-roam/README.md): what it changes, what leaves the computer, what agents may do. Then the [reference](../pi-extensions/oppi-roam/docs/reference.md) and [Privacy](privacy.md#pi-roam) |
| Write Pi Roam plugins | [Your plugin in the Oppi app](../pi-extensions/oppi-roam/docs/plugins.md) |
| Are an agent that sets this up | [For agents](pi-roam.md#for-agents) |

With an Oppi server:

- **You have an Oppi server:** [what this means for you](pi-roam.md#i-have-an-oppi-server). It keeps working; 0.61.0 is its last planned version, and app 1.3.0 is the last that works with it.
- **You want to set up an Oppi server anyway:** [Get started](onboarding.md): install the server, connect a model provider, pair your phone.

Then:

- [Sessions](sessions.md): start one, steer it while it works, stop it, review what it changed.
- [Notifications](notifications.md): hear when a session needs you, also [on Pi Roam](notifications.md#on-pi-roam).

Except for the pages in the table above, everything here describes the app with an Oppi server unless it says otherwise. On Pi Roam, the app leaves out what isn't there.

## Find a setting

[Settings](settings.md) lists every settings screen and what is on it.

## Go further

- [Agents and schedules](agents.md): saved roles with their own tools, model, and instructions, and runs on a timer
- [MCP servers](mcp.md): connect outside tools
- [Phone tools](phone-tools.md): let agents read and add calendar events on your iPhone, with your approval
- [Sandbox workspaces](sandbox.md): run a session's tools in a VM
- [Panes and keyboard](panes.md): files, Git, web pages, and terminals beside a chat on iPad
- [Viewers and the editor](viewers.md): files, tables, math, diagrams, maps, books, and editing
- [Live streams](live-streams.md): watch the Simulator, a browser, the screen, or an app's own frames (Blender's viewport) from the server's Mac
- [Terminal](terminal.md): a shell on a saved host, with Herdr and Rex
- [Oppi Mirror](oppi-mirror.md): show a terminal Pi session in Oppi
- [Running the server](server-admin.md): config, models for each job, voice backends, reverse proxy, updates, uninstall

## Build an extension for an Oppi server

These don't load in Pi Roam: for that, see [Your plugin in the Oppi app](../pi-extensions/oppi-roam/docs/plugins.md). Pi owns the extension API ([Pi extensions](https://github.com/earendil-works/pi/blob/main/packages/coding-agent/docs/extensions.md)). These pages cover what Oppi adds:

- [Extensions in Oppi](extensions/index.md): what loads, tool output, and making an extension work on a phone
- [Native UI](extensions/native-ui.md): prompts and Pi widgets
- [Attachments](extensions/attachments.md): images, audio, video, and Markdown embeds
- [Plugins](extensions/plugins.md): extensions, tools, state, and live streams for durable sessions
- [Views](extensions/views.md): native sidebar, Settings, and chat drawer pages from a plugin
- [Data sources](extensions/data-sources.md): live data a plugin offers to charts, tables, maps, and audio cards

## Reference

[Deep links](deeplinks.md) · [Custom themes](themes.md) · [Provider quotas](provider-quotas.md) · [Demo](https://github.com/duh17/oppi/tree/main/docs/demo)

[Support](support.md) · [Privacy](privacy.md)
