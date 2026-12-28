# Oppi for Pi Roam

Use [Pi Roam](https://pi.dev/roam) from your iPhone or iPad. The `oppi-roam` plugin connects your Pi Roam to the Oppi app. You don't need an Oppi server. Oppi is an independent project, not made by Earendil, the maker of Pi and Pi Roam.

- [Set it up](#set-it-up), then see [how to use it](using-pi-roam.md)
- [Schedules](#schedules), [saved agents](#saved-agents), [canvas](#canvas)
- [Update](#update) and [remove](#remove)
- [What it doesn't have yet](#what-oppi-on-pi-roam-doesnt-have-yet)
- [I have an Oppi server](#i-have-an-oppi-server)
- [For agents](#for-agents)

## What you need

- **Pi Roam 1.10 or newer** on a Mac or Linux computer that stays on, with a model provider set up.
- **A way for the phone to reach it:** [Tailscale](https://tailscale.com) on both, signed in to the same account, or an HTTPS address of your own. For Tailscale, turn on **HTTPS Certificates** in the [admin console under DNS](https://login.tailscale.com/admin/dns), and leave the app on while you use Oppi.
- **The Oppi app** 1.3.0 or newer, from the [App Store](https://apps.apple.com/app/id6759307154).

## Set it up

1. In a Pi Roam chat, write:

   ```text
   Install the plugin npm:oppi-roam and set up Oppi on my phone.
   ```

   That counts as your approval to install: Pi Roam won't ask again when an agent installs a plugin for you. Like every Pi Roam plugin, `oppi-roam` then runs on this computer with access to all your Pi's data.

2. If the agent says npm isn't available to this Pi, send it this link so it can install the download instead: `https://github.com/duh17/oppi/blob/main/docs/pi-roam.md#when-pi-roam-has-no-npm`.

3. The agent tells you what's missing, one step at a time, and opens a card in the chat. If the card asks, press **Use this address**. Then press **Show code** and scan it in the Oppi app or with your phone's camera. Only you see the code, not the agent or anyone else reading the chat.

**Only pair your own phones:** a paired phone acts as you.

Without an agent, open **Settings → Oppi** in Pi Roam, under **This Pi**. Only the person this Pi was set up for sees it. Open it on your computer; it doesn't work inside the Oppi app.

1. **Connection** says whether your phone can reach this Pi and, if not, the one thing to do. With Tailscale, that's usually one command to copy and run in a terminal on the computer.
2. **Pair a phone…** shows a code. Scan it in the app, or use **Can't scan?** for a link to open on the phone.

The code works for one device and ten minutes. Whoever scans it can use this Pi as you, so don't show it to anyone and send the link only to yourself.

The first device pairs right away. Each one after that waits up to two minutes for your approval: on this page, in Pi Roam's Inbox, or on an already paired device. Approve only if the new device shows the code the question names or says it's waiting for approval.

Before the first message to a model provider, the app names it and asks ([what is asked](privacy.md#ai-sharing-consent)).

### Come back to it later

**Settings → Oppi** in Pi Roam also has:

- **Phones and iPads:** rename or unpair a device, or approve a waiting one. Unpair a lost phone right away.
- **Alerts:** [alerts on your devices](notifications.md), off by default.
- **Write for the phone,** off by default: tells agents what the app can draw in chats you write to from the phone.
- **Extras,** all off by default: agents' questions with pictures and reasons (two more tools and a prompt line for every agent), project icons, and [views of MCP servers](../pi-extensions/oppi-roam/docs/reference.md#views-of-mcp-servers) in the chat.

Each new device also stays in Pi Roam's Inbox until you press **It's mine** or **Unpair**. Signing out of a browser doesn't unpair a device. A device unused for 30 days must pair again.

[How the plugin behaves](../pi-extensions/oppi-roam/README.md) explains what it changes, what leaves your computer, and what agents may do.

## Schedules

**[Schedules](../pi-extensions/oppi-schedule/README.md)** runs a prompt in a project at the times you choose, each run in a new chat. It works in Pi Roam on its own; with `oppi-roam`, it also shows up in the app. Install it in a terminal while Pi Roam runs:

```sh
pi-roam plugin install npm:oppi-schedule
```

You can also use **Plugins → Add plugin** in Pi Roam. Without npm, use [the download](#when-pi-roam-has-no-npm).

## Saved agents

**[Agents](../pi-extensions/oppi-agents/README.md)** saves agents you can start by name in a project, each with its role, model, thinking level, and tools. An agent can start others, but only those you name:

```sh
pi-roam plugin install npm:oppi-agents
```

Create them on the **Agents** page in Pi Roam or in the app. A role is a request, not a wall: an agent allowed to run commands can do what you can on this computer.

## Canvas

**Canvas**, under the **+** beside the message, is a board you and your agent share, the same one as in Pi Roam. It needs iOS or iPadOS 26.2 or newer. It opens as Pi Roam's own page, signed in as you, and can do what you can in Pi Roam. `"pages": false` in `oppi.mobile.json` turns off those pages and the canvas with them ([details and limits](../pi-extensions/oppi-roam/docs/reference.md#canvas)).

## Update

Pi Roam checks npm for newer plugin versions but never installs one by itself: press **Update** on its **Plugins** page, or run:

```sh
pi-roam plugin update
```

- Keep these plugins on the same version.
- A plugin installed from a download gets no update notices: [replace it](#update-or-remove-a-download).

The Pi Roam Mac app updates itself. With the command-line installer, run it again:

```sh
curl -fsSL https://pi.dev/roam/install.sh | sh
pi-roam restart
```

## Remove

1. Unpair your phones while the plugin is still installed: **Remove Server** in the app's server settings, or **Unpair** under **Settings → Oppi** for a phone you don't have handy. Unpairing your last phone also deletes the diagnostics kept on the computer. A phone left paired can reconnect if the plugin comes back.
2. Remove the plugin on Pi Roam's **Plugins** page, or by the name you installed it with (for a download, see [below](#update-or-remove-a-download)):

   ```sh
   pi-roam plugin remove npm:oppi-roam
   ```

Your projects, chats, files, boards, sign-ins, and diff comments belong to Pi Roam and stay. So do your schedules, saved agents, settings, `oppi.mobile*.json` files, and the plugin's key and device list (the `oppi.mobile` folder in Pi Roam's data folder). Active schedules resume after a reinstall, so pause them first if you don't want that. What was asked and answered in tools with a view stays for at most 90 days while the plugin runs. Turn off **Oppi Notices** and **Oppi Phone** first if you don't want them on after a reinstall.

If you set up an address for the phone, turn it off where you made it, such as in Tailscale.

## What Oppi on Pi Roam doesn't have yet

- Cost and usage over time.
- Provider limits, unless a plugin in your Pi Roam [reports them](../pi-extensions/oppi-roam/docs/plugins.md#say-what-is-left-of-the-model-limits).
- Live streams and Live Activities.
- Dictation through the computer, read aloud, and Live Voice. On-device dictation works, and so does [your own dictation server](using-pi-roam.md#dictation).
- Changing project settings other than name, icon, and new-chat defaults. **Delete** in the app archives a chat; delete it for good in Pi Roam.
- Incognito chats, sandbox workspaces, and custom themes.

The list of all chats holds the 50 most recently used; search finds the rest. Non-text files can be read, not edited.

## I have an Oppi server

It keeps working. 0.61.0 is its last planned version, and app 1.3.0 is the last that works with it; newer apps need Pi Roam. Update the server as usual: your phone stays paired.

**To stay with it,** keep app 1.3.0: turn off **App Updates** in **Settings → Apps → App Store**, which stops automatic updates for all your apps.

**To move,** [set up Pi Roam](#set-it-up). Both can run on the same computer, and in the app you switch between them at the top of the sidebar.

| In your Oppi server | In Pi Roam |
| --- | --- |
| Chats | Stay on the Oppi server; there's no tool to move them |
| Saved agents | Stay. Recreate them with [Agents](#saved-agents) |
| Model sign-ins, skills, prompts, `AGENTS.md`, MCP servers | Set up again or copy: Pi Roam reads `~/.config/pi`, not `~/.pi/agent` |
| Extensions and plugins | Don't load in Pi Roam |
| Schedules | [Bring them over one by one](../pi-extensions/oppi-schedule/docs/reference.md#moving-from-oppi). If one is on in both, it runs twice |

**Don't uninstall the Oppi server** while you want anything in it. Its chats, saved agents and schedules are only there.

## For agents

For an agent in somebody's Pi Roam that was asked to set up Oppi.

### What this is

Oppi is an iPhone and iPad app. The plugin `oppi-roam` lets it use the Pi Roam it is installed in. Both come from [github.com/duh17/oppi](https://github.com/duh17/oppi), not from Earendil.

| npm package | Plugin name in Pi Roam | Does |
|---|---|---|
| `oppi-roam` | `oppi.mobile` | Connects the app; this is the one to install |
| `oppi-schedule` | `oppi.schedule` | Runs prompts at set times; only when the person asks for it |
| `oppi-agents` | `oppi.agents` | Agents started by name, which the person makes; only when the person asks for it |

Setting up Oppi installs `oppi-roam` alone. Once a phone is paired you may name another one in a sentence, and install it only when the person asks for it by name or says yes to that one. Alerts, notices, Phone Tools, the extras, and Pi Roam's own pages on the phone (on by default; `"pages": false` in `oppi.mobile.json` turns them off) are the person's to change, not yours, also when you could.

Use these exact names. Don't search npm for Oppi: packages of other people may look alike, and a plugin gets access to all of this Pi's data. `oppi-server` and `oppi-mirror` are ours too, and are not for Pi Roam.

### Steps

1. Install the plugin source `npm:oppi-roam`. Your tool for it is `pi__control__plugins__install`; it needs Work on This device. If you lack that, tell the person. They can install it on the **Plugins** page, or run `pi-roam plugin install npm:oppi-roam` in a terminal.
2. If the answer is that npm isn't available to this Pi, go to [When Pi Roam has no npm](#when-pi-roam-has-no-npm).
3. Read the instructions the plugin brings with `pi__docs__tools__read`, document `oppi.mobile:set-up`. They belong to the installed version; where they differ from this page, follow them.
4. Go on as they say. `oppi__setup__status` tells you what is still missing and what you do next. `oppi__setup__open` opens a card in the chat, in which the person does the rest. This is your last step.
5. If you don't have these two tools right after the installation, look for them once more in your next message. They are only in chats of the person this Pi was set up for. Without them, that person opens **Settings → Oppi** in Pi Roam, which shows the same as the card.

It is done when the person sees their projects in the app.

### What only the person can do

- Install the Oppi app on the phone.
- Say yes before you run the command that is missing, if one is, and press **Use this address** if the card asks.
- Press **Show code** in the card and scan the code. It is for the person alone: you never see it, and you don't ask for it.
- Say yes to each further device.
- Sign in to Tailscale, on the computer and in the Tailscale app on the phone.

If one of these is still open, say which one, and stop there.

### When Pi Roam has no npm

A Pi Roam from its command-line installer brings no npm and refuses npm packages: "npm isn't available to this Pi". It does install a plugin from a folder. Each [release](https://github.com/duh17/oppi/releases/latest) has every plugin as a file with a fixed name and a SHA-256 checksum. Unpacked, it is the folder `~/.local/share/<package>`, such as `~/.local/share/oppi-roam`.

- Take the file only from that release page. If the checksum doesn't match, don't install it, and tell the person.
- Leave the folder where it is: Pi Roam runs the plugin from there. An update replaces the folder, so keep no changes of your own in it.
- Tell the person that this plugin gets no update notices.

Download the plugin, check it, unpack it and install the folder, while Pi Roam runs. `pi-roam plugin install` asks before it installs; an agent without a terminal can't answer that. It runs everything before the last line, without the `&&` at its end, and then gives the full path of the folder to `pi__control__plugins__install`.

**Oppi**

```sh
cd "$(mktemp -d)" &&
curl -fsSL -O https://github.com/duh17/oppi/releases/download/v0.61.0/oppi-roam-0.61.0.tgz -O https://github.com/duh17/oppi/releases/download/v0.61.0/oppi-roam-0.61.0.tgz.sha256 &&
(sha256sum -c oppi-roam-0.61.0.tgz.sha256 || shasum -a 256 -c oppi-roam-0.61.0.tgz.sha256) &&
mkdir -p ~/.local/share && rm -rf ~/.local/share/oppi-roam && tar -xzf oppi-roam-0.61.0.tgz -C ~/.local/share &&
pi-roam plugin install ~/.local/share/oppi-roam
```

**Schedules**

```sh
cd "$(mktemp -d)" &&
curl -fsSL -O https://github.com/duh17/oppi/releases/download/v0.61.0/oppi-schedule-0.61.0.tgz -O https://github.com/duh17/oppi/releases/download/v0.61.0/oppi-schedule-0.61.0.tgz.sha256 &&
(sha256sum -c oppi-schedule-0.61.0.tgz.sha256 || shasum -a 256 -c oppi-schedule-0.61.0.tgz.sha256) &&
mkdir -p ~/.local/share && rm -rf ~/.local/share/oppi-schedule && tar -xzf oppi-schedule-0.61.0.tgz -C ~/.local/share &&
pi-roam plugin install ~/.local/share/oppi-schedule
```

**Agents**

```sh
cd "$(mktemp -d)" &&
curl -fsSL -O https://github.com/duh17/oppi/releases/download/v0.61.0/oppi-agents-0.61.0.tgz -O https://github.com/duh17/oppi/releases/download/v0.61.0/oppi-agents-0.61.0.tgz.sha256 &&
(sha256sum -c oppi-agents-0.61.0.tgz.sha256 || shasum -a 256 -c oppi-agents-0.61.0.tgz.sha256) &&
mkdir -p ~/.local/share && rm -rf ~/.local/share/oppi-agents && tar -xzf oppi-agents-0.61.0.tgz -C ~/.local/share &&
pi-roam plugin install ~/.local/share/oppi-agents
```

Where `sha256sum` is missing, "command not found" appears first and then "OK". That is fine.

#### Update or remove a download

Pi Roam doesn't look for updates of a folder. To update, remove the plugin and install the new version, with its commands above. What the plugin keeps, such as your schedules and paired phones, stays. To remove, for example:

```sh
pi-roam plugin remove ~/.local/share/oppi-roam
rm -r ~/.local/share/oppi-roam
```
