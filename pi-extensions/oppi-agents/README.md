# Agents

Saved agents for Pi Roam: each has a role, a model, a thinking level and tools, and is started by name. Starting one opens a session (its own chat) in a project. An agent can start the ones you allow, and hears how they ended.

Pictures: [the page](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-agents/pictures/agents.png), [a result in a chat](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-agents/pictures/report.png).

## What you need

- Pi Roam 1.10 or newer, running, with a model provider signed in.
- A project to start an agent in (a chat in a folder isn't one).

## Install

```sh
pi-roam plugin install npm:oppi-agents
```

If it says "npm isn't available to this Pi", use the download instead: [commands](https://github.com/duh17/oppi/blob/main/docs/pi-roam.md#when-pi-roam-has-no-npm).

In Pi Roam, choose **Coding**, **Agents** in the sidebar, then **New Agent**. Add a name and instructions, then **Create**. Or press **Add Three Examples**:

| Example | What it does |
|---|---|
| Picker | Makes one clear change and shows it works |
| Taster | Tries what others made and says what's wrong |
| Foreman | Takes one job to the end and can start the other two |

**It works when** you start Foreman with a project and a task, and a "Foreman: …" session replies.

## Good to know

- Admins of this Pi make agents; only whoever made one can change it. Agents can't change any.
- An agent can start others only if it has every tool, and only the ones you name.
- Role text is a request, not a wall. An agent with a shell can do what you can on this computer. Any plugin you install can start your agents in your name.
- A list of tools is kept by Pi Roam, even without this plugin.
- With `oppi-roam`, the Oppi app lists, starts and edits your agents too.

Everything else, such as fields, results and the interface for other plugins, is in the [reference](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-agents/docs/reference.md).

## Remove

```sh
pi-roam plugin remove npm:oppi-agents
```

Sessions stay in their projects with the role they began with. Your agents stay in Pi Roam's data and come back with a reinstall.
