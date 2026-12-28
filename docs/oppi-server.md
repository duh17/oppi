# Oppi server

The Oppi server is Oppi's own server for [Pi](https://github.com/earendil-works/pi) coding sessions on a Mac or Linux computer. It still works. 0.61.0 is its last planned version, and app 1.3.0 is the last that works with it. Newer apps need [Pi Roam](pi-roam.md).

## Move to Pi Roam

Pi Roam can run alongside the Oppi server, even on the same computer. Chats, saved agents and schedules don't move on their own: [what comes along and what doesn't](pi-roam.md#i-have-an-oppi-server). **Don't uninstall the Oppi server** while you still need anything in it.

## Run one

- [Set it up and pair your phone](onboarding.md).
- A paired device has full access. List devices with `oppi devices`, remove one with `oppi devices revoke <id>`, or sign them all out with `oppi token rotate`.
- `oppi update` updates a global npm install. If you used the installer, run it again.
- `oppi uninstall` removes the server. It asks whether to delete the data folder, which holds your chats and paired devices.

## The complete docs

These pages are no longer updated here. Read them [as they were for the last server versions](https://github.com/duh17/oppi/tree/dbda43550cad04b3afc6397404e08e5b93207efa/docs):

- [Sessions](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/sessions.md) and [settings](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/settings.md)
- [Running the server](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/server-admin.md): config, voice, reverse proxy, uninstall
- [Sandbox workspaces](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/sandbox.md), [MCP servers](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/mcp.md), [agents and schedules](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/agents.md)
- [Live streams](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/live-streams.md), [Oppi Mirror](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/oppi-mirror.md), [provider quotas](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/provider-quotas.md), [custom themes](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/themes.md)
- [Extensions and plugins](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/index.md)
