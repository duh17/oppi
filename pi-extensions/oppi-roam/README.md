# Oppi

Use Pi Roam from your iPhone or iPad with the Oppi app: your projects, chats, files and requests in native views. This plugin is the part that runs on your computer. You don't need an Oppi server.

![Oppi on an iPhone and an iPad mini: a chat with a chart, an agent's question with pictures, and a board shared with the agent](https://raw.githubusercontent.com/duh17/oppi/main/docs/demo/oppi-on-pi-roam.webp)

**For an agent helping someone set this up, pair a device or find out why one won't connect:** read `oppi.mobile:set-up` first ([docs/set-up.md](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/set-up.md)).

[Using the app](https://github.com/duh17/oppi/blob/main/docs/using-pi-roam.md) · [Reference](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/reference.md) · [Your own plugin](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/plugins.md) · [Develop](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/DEVELOP.md)

## You need

- Pi Roam 1.10 or newer, running on your computer.
- The [Oppi app](https://apps.apple.com/app/id6759307154) 1.3.0 or newer.
- An HTTPS address where your phone can reach this computer. [Tailscale](https://tailscale.com) gives you one.

## Install and set up

```sh
pi-roam plugin install npm:oppi-roam
```

If it says "npm isn't available to this Pi", use [the download](https://github.com/duh17/oppi/blob/main/docs/pi-roam.md#when-pi-roam-has-no-npm). **It's installed when** `pi-roam plugin list` shows `oppi.mobile` as on.

Then type "Set up Oppi on my phone" in a chat, or open **Settings → Oppi** under **This Pi**. **Pair a phone…** shows a one-device code valid for ten minutes. **Whoever scans it can use this Pi as you,** so don't share it. Each extra device waits for your approval. **It works when** the app shows your projects.

## What you should know

- **A paired phone acts as you.** Pi Roam's own pages in the app are on by default and signed in as you; `"pages": false` in `oppi.mobile.json` turns them off.
- **What leaves this computer:** what you open goes to your phone; what you send goes to the chat's model provider (the app names it and asks first); with alerts on, sealed alerts go through Oppi's push relay and Apple; with MCP server views on, those servers are contacted. Nothing else. [All of it](https://github.com/duh17/oppi/blob/main/docs/privacy.md#pi-roam).
- **Extras, alerts, Oppi Phone and Oppi Notices are off** until you turn them on. [What it changes](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/reference.md#what-it-changes-in-pi-roam).
- **Agents** can't pair a phone, add a provider or change your alerts through this plugin. But one that can run shell commands on this computer can do what you can on it.
- **Locks** in the app block anyone holding your unlocked phone and change nothing in Pi Roam. They don't replace unpairing: if you lose a phone, press **Unpair** right away.

## Remove

First unpair your phones (**Settings → Oppi**, or **Remove Server** in the app). Unpairing the last one removes the diagnostics the app sent. Then:

```sh
pi-roam plugin remove npm:oppi-roam
```

Your chats, projects, phone list and settings stay ([what stays](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/reference.md#what-stays-after-removing-it)). A phone you didn't unpair can connect again after a reinstall. Turn off any `tailscale serve` address yourself.
