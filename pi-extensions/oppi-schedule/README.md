# Schedules

Runs a prompt in a Pi Roam project at the times you choose, such as every weekday at 8:00. Each run is a new chat there. A list and a calendar show how each run went.

Pictures: [the calendar](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-schedule/pictures/calendar.png), [a schedule](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-schedule/pictures/schedule.png).

## What you need

- Pi Roam 1.10 or newer, running and signed in to a model provider.
- A project for the runs to work in.
- For your phone: the Oppi app and the [`oppi-roam`](https://www.npmjs.com/package/oppi-roam) plugin.

## Install

```sh
pi-roam plugin install npm:oppi-schedule
```

If it says "npm isn't available to this Pi", use the download instead: [commands](https://github.com/duh17/oppi/blob/main/docs/pi-roam.md#when-pi-roam-has-no-npm).

In Pi Roam, open **Schedules** in the sidebar, then **New schedule**: a name, a project, a prompt and a time. Press **Run now** to test it. It works when the history shows the run.

This Pi must be on and awake. A missed run still starts up to 12 hours late, unless you choose otherwise. A run is stopped after 2 hours unless you change it.

## Good to know

- Agents can propose a schedule or a change. Nothing happens until you say **Yes**.
- With [`oppi-agents`](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-agents/README.md), a run can be a session of a saved agent.
- A failed run asks you in the Inbox whether to run it again.
- You approve a schedule's words, not the files, instructions, skills or web pages a run reads. An agent with a shell on this computer can do what you can, including changing this plugin.

Everything else, including moving your schedules from an Oppi server, is in the [reference](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-schedule/docs/reference.md).

## Remove

```sh
pi-roam plugin remove npm:oppi-schedule
```

Nothing runs after that. Schedules and history stay in Pi Roam's data. If you reinstall, they're active again. Pause any you want to keep quiet first.
