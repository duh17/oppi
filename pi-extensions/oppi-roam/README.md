# Oppi

Use Pi Roam from your iPhone or iPad with the Oppi app: your projects, your agents' chats, files and requests, in native views. This plugin is the part that runs on your computer. You need no Oppi server.

![Oppi on an iPhone and an iPad mini: a chat with a chart, an agent's question with pictures, and a board shared with the agent](https://raw.githubusercontent.com/duh17/oppi/main/docs/demo/oppi-on-pi-roam.webp)

**For an agent that helps somebody set this up, pair a device or find out why one doesn't connect:** read `oppi.mobile:set-up` first ([docs/set-up.md](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/set-up.md)). It is short.

| You want to | Read |
| --- | --- |
| Install it and know how it behaves | This page |
| Find your way around in the app | [Using Oppi with Pi Roam](https://github.com/duh17/oppi/blob/main/docs/using-pi-roam.md) |
| Look up one part exactly: its limits, what it keeps out | [Reference](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/reference.md) |
| Show your own plugin in the app | [Your plugin in the Oppi app](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/plugins.md) |
| Change this plugin | [DEVELOP.md](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/DEVELOP.md) |

## What you need

- Pi Roam 1.10 or newer, running on your computer.
- The [Oppi app](https://apps.apple.com/app/id6759307154), version 1.3.0 or newer, on an iPhone or iPad.
- An HTTPS address at which the phone reaches this computer. [Tailscale](https://tailscale.com) gives you one.

## Install

```sh
pi-roam plugin install npm:oppi-roam
```

If it answers "npm isn't available to this Pi", your Pi Roam was installed without npm. Take the download instead: [its commands](https://github.com/duh17/oppi/blob/main/docs/pi-roam.md#when-pi-roam-has-no-npm).

**It is installed when** `pi-roam plugin list` shows `oppi.mobile` as on.

## Set it up

Write "Set up Oppi on my phone" in a chat of yours. The agent says what is missing, offers to run the command for it, and opens a card with **Show code**. Scan the code with the app. Only you see the code, never the agent.

Or do it without an agent: in Pi Roam, open **Settings** and, under **This Pi**, **Oppi**.

1. **Connection** says whether your phone can reach this Pi, and the one thing to do when it can't.
2. **Pair a phone…** shows a code. It is for one device and ten minutes. Whoever scans it can use this Pi as you, so show it to nobody.
3. Each further device waits for your yes, on this page or on a phone you already paired, and shows a code to compare.

Only the person this Pi was set up for sees the page, because every paired phone acts as them. **It works when** the app shows your projects. Every detail: [Set it up](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/reference.md#set-it-up).

## What you see on the phone

- **Projects,** as a tree, each with its documents, boards, files and sessions. New ones show at once.
- **Chats,** live: write, steer, stop, attach pictures and files, read each command and file change.
- **The Inbox:** what waits for you. Answer with a tap; approve that an agent makes something, with Face ID or your passcode. What an agent asks also stands in its chat.
- **Files and Git:** read a project's files, change its text files, and comment on the lines of a diff. The comments are the ones of Pi Roam's Changes pane.
- **Search** over all sessions, and the **Archive** of each project.
- **Pins** for chats and things. A pinned chat is pinned in Pi Roam too.
- **Settings** of a project, to read: what its agents get, and who has access.
- **Providers:** add a model provider, or sign in to one again.
- **Open in Oppi…** in Pi Roam: a code and a link that open a chat or a thing on your phone.
- **Canvas,** behind **+** in a chat: a board you and your agent share, drawn on with Apple Pencil or a finger. [How it works](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/reference.md#canvas).
- With their own plugins: [schedules](https://www.npmjs.com/package/oppi-schedule) and [saved agents](https://www.npmjs.com/package/oppi-agents).

The app shows Pi Roam's own page where it has no view of its own, as for the canvas. That is on by default; such a page is signed in as you and can do in Pi Roam what you can, and `"pages": false` in `oppi.mobile.json` [turns it off](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/reference.md#pi-roams-own-pages-in-the-app). [The whole list](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/reference.md#what-the-app-does-here) also says what is not there yet.

## What it changes in Pi Roam

At once, when you install it:

- A page **Oppi** in Settings, for you alone.
- Two tools for agents in your own chats: one looks how far the set-up is, the other opens the card.
- **Oppi Phone** and **Oppi Notices** among the agent tools in a place's Settings. Both are off, and then no prompt mentions them.

Once a phone is paired:

- **Open in Oppi…** in the menus of chats and things, for you alone.
- A sign-in "Oppi · <device>" for each phone, and an entry in the Inbox for each new one, until you press **It's mine** or **Unpair**.
- A gate of its own on this computer, port 8798 of the loopback address. Your phone's address leads there. Pi Roam's own port stays as it is.
- What you do on the phone happens in Pi Roam: a chat you read is read there, and one you delete is archived there. When you press **Seen** at a failed session, the plugin closes its entry in your name.

Nothing else, until you turn it on:

| Off at first | Turned on, it changes | Where |
| --- | --- | --- |
| [Agents' questions](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/reference.md#questions-from-agents) | Two more tools and a line in the prompt of every agent | Settings → Oppi, Extras |
| [Project icons](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/reference.md#project-icons) | Icons replace the folders in the sidebar, for everybody who uses this Pi | Settings → Oppi, Extras |
| [Views of MCP servers](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/reference.md#views-of-mcp-servers) | This Pi asks such a server for its tools and a page, and keeps what its tools were asked and answered | Settings → Oppi, Extras |
| [Write for the phone](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/reference.md#write-for-the-phone) | A text of about 230 tokens in the prompt of chats you write to from the phone | Settings → Oppi |

[Pi Roam's own pages](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/reference.md#pi-roams-own-pages-in-the-app) in the app are on by default: a page is signed in as you and can do in Pi Roam what you can. To turn them off, write `"pages": false` in `oppi.mobile.json`.

## What leaves this computer, and to whom

| To | What | When |
| --- | --- | --- |
| Your phone | What you open there | Over the HTTPS address you set up |
| The model provider of a chat | Your message, the conversation, attachments, and what the agent read or ran, as from any chat in Pi Roam | When you send. The app first names a provider you haven't allowed on that phone, and asks |
| Oppi's push relay, and Apple | Alerts, sealed so that only your phone can read them; which phone, and when | Only with alerts on |
| MCP servers with views | A question for their list of tools, and for a view's page | Only with that extra on |

The plugin sends nothing else, and nothing to Oppi's makers but what the relay gets. The privacy page has [all of it](https://github.com/duh17/oppi/blob/main/docs/privacy.md#pi-roam), also what the app keeps.

## Alerts

Off until you turn on **Alerts on your devices** on the page Oppi, and then **Push Notifications** for this Pi in the app (Settings → Servers). In the app's Inbox, under **Alerts**, each kind has a switch:

| Alert | At first |
| --- | --- |
| A request is waiting for me | On |
| A session of mine fails | On |
| A session I wrote to answers | Off |

A device that wants to pair always tells your others. An alert from a project you made Private in Pi Roam says only what kind of thing waits. [What each says, and when](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/reference.md#alerts).

## Locks

Locks are the app's, not the plugin's: they keep out who holds your unlocked phone, and change nothing in Pi Roam. You can lock the whole app, this Pi, a project with everything in it, or one chat. **Lock Private Projects** in the app's settings of this Pi locks each project that is Private here. Behind a lock, the Inbox, lists and alerts show a name at most. [How locks work](https://github.com/duh17/oppi/blob/main/docs/privacy.md#what-stays-on-the-apple-device).

They don't replace unpairing. If you lose a phone, press **Unpair** on the page Oppi at once.

## What agents may do

| An agent can | Only if |
| --- | --- |
| Look how far the set-up is, and open the card | You asked for it in that chat. It never sees a code, and can't press for you |
| Ask with pictures, files and reasons | You turned on Agents' questions |
| Ask to make something, or to be Admin for an hour | You approve it, on the phone with Face ID or your passcode |
| Read your phone's calendars or add an event | You turned on [Oppi Phone](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/reference.md#your-phone-for-agents) in that place and Phone Tools in the app; the phone asks at each call |
| Send you a short notice | You turned on [Oppi Notices](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/reference.md#notices-from-agents) in that place |

An agent can't pair a phone, add a model provider or change your alerts through this plugin. **But one that may run shell commands on this computer can do what you can do there,** with or without Oppi.

## Remove

First unpair your phones, on the page Oppi under **Phones and iPads**, or with **Remove Server** in the app on each. With the last one go the [diagnostics](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/reference.md#diagnostics-from-the-app) the app sent. Then:

```sh
pi-roam plugin remove npm:oppi-roam
```

| Stays | Where |
| --- | --- |
| Your chats, projects, files and comments | In Pi Roam, which owns them |
| This Pi's key for phones, the list of phones, and what alerts need | The folder `oppi.mobile` in Pi Roam's data folder |
| What you chose on the page Oppi, project icons, pins of things | Pi Roam's database |
| What tools with a view were asked and answered, if you had views on | Pi Roam's database. The plugin deletes them after 90 days, but only while it runs |
| Settings files you wrote | `oppi.mobile*.json` in Pi Roam's config folder; `pi-roam paths` says where |

A phone you didn't unpair can connect again once the plugin is back. If you gave the phone its address with `tailscale serve`, turn that off there.
