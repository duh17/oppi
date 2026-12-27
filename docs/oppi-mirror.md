# Oppi Mirror

> **With an Oppi server.** On Pi Roam: [Using Oppi with Pi Roam](using-pi-roam.md); Pi Roam has no terminal Pi to mirror.

Oppi Mirror shows an interactive terminal `pi` session in Oppi as a live session. The terminal keeps running the session; from Oppi you can watch it, send prompts, steer, queue follow-ups, answer prompts, and stop.

Mirror works only with interactive terminal Pi, not `pi -p`, JSON mode, or RPC mode.

## Set up

On the machine that runs the Oppi server:

```bash
pi install npm:oppi-mirror      # loads on every launch
pi -e npm:oppi-mirror           # or once, without changing settings
```

Then start `pi`. The extension connects the session to Oppi over the server's owner-only socket (`~/.config/oppi/run/oppi.sock`); it needs no token. If Pi is already running, run `/reload`. Update the extension (`pi update --extension npm:oppi-mirror`) before you upgrade the Oppi server.

| Command | Effect |
|---|---|
| `/oppi-mirror start` | Connects this Pi session to Oppi |
| `/oppi-mirror stop` | Disconnects it |
| `/oppi-mirror status` | Shows whether it is connected, and its Oppi workspace and session IDs |

## Configure

Set `OPPI_MIRROR_SOCKET=/path/to/oppi.sock` for another socket and `OPPI_MIRROR_AUTO_START=false` to not connect at start, or use `~/.pi/agent/settings.json`:

```json
{
  "oppiMirror": {
    "autoStart": false,
    "workspaceCreation": "ask"
  }
}
```

`workspaceCreation` decides what happens when the terminal's folder is in no Oppi workspace: `ask` (the default; the terminal prompts), `always`, or `never`. A new workspace uses the nearest parent Git repository, or the terminal's folder.

## What works from Oppi

A mirror session is in the normal session list, with a terminal icon: green while connected, grey when not. A stopped mirror session can be resumed as an Oppi-owned session. If the terminal disconnects or goes silent during a run, the session shows as idle within a minute, and shows the real state again when the terminal returns. If it will not return, stop the session in Oppi, then resume it.

| From Oppi | Terminal only |
|---|---|
| Prompts, steering, follow-ups, stop | Creating a new session |
| Model and thinking-level changes | Fork and switch-session |
| Rename, compaction, tree navigation | Custom TUI components, headers, footers, and editors |
| `ctx.ui.select`, `confirm`, `input`, `editor`, and Oppi's Ask card: the first answer from the phone or the terminal wins | Sharing the session |
| `ctx.ui.notify`, `setStatus`, `setWidget`, and the working row | |

Oppi's prompt additions (the Mobile Output Guide and the two hints) are not sent to a mirror session.

## Troubleshooting

- **It does not connect.** Run `/oppi-mirror status`. If the extension cannot find the socket, start the Oppi server once or set `OPPI_MIRROR_SOCKET`.
- **Logs.** The server's are in `~/.config/oppi/server.log`. The extension's are in `~/.config/oppi/oppi-mirror-YYYY-MM-DD.log`, kept 14 days; `OPPI_MIRROR_LOG_PATH` moves them.
