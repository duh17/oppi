# Oppi for Pi Roam

Use your [Pi Roam](https://pi.dev/roam) from your iPhone or iPad: your projects and chats, their files, and the questions your agents ask. A plugin in your Pi Roam, `oppi-roam`, connects it to the Oppi app. You need no Oppi server.

Oppi is an independent project. Earendil, the maker of Pi and Pi Roam, does not make it.

- [Set it up](#set-it-up), then see [how to use it](using-pi-roam.md)
- [Schedules](#schedules)
- [Saved agents and other chats](#saved-agents-and-other-chats)
- [Canvas](#canvas)
- [Update](#update) and [remove](#remove)
- [What Oppi on Pi Roam doesn't have yet](#what-oppi-on-pi-roam-doesnt-have-yet)
- [I have an Oppi server](#i-have-an-oppi-server)
- [For agents](#for-agents)

## What you need

- **Pi Roam 1.10 or newer** on a Mac or Linux computer that stays on, with a model provider set up. [Pi Roam's page](https://pi.dev/roam) says how to install it.
- **A way for the phone to reach that computer:** [Tailscale](https://tailscale.com) on the computer and the Tailscale app on the phone, both signed in to the same account, or an HTTPS address of your own that leads to the computer. For Tailscale, turn on **HTTPS Certificates** in the [admin console under DNS](https://login.tailscale.com/admin/dns), and leave the app on while you use Oppi.
- **The Oppi app,** version 1.3.0 or newer, from the [App Store](https://apps.apple.com/app/id6759307154).

## Set it up

1. In a chat in your Pi Roam, write:

   ```text
   Install the plugin npm:oppi-roam and set up Oppi on my phone.
   ```

   The app's first screen shows this sentence too, with **Copy** and **Share** to get it to your computer.

   This sentence is your yes to the installation: Pi Roam does not ask again when an agent installs a plugin for you. Like every Pi Roam plugin, `oppi-roam` then runs on this computer with access to all of your Pi's data.

2. If the agent answers that npm isn't available to this Pi, your Pi Roam came without npm. Send the agent this link, and it can install the download instead: `https://github.com/duh17/oppi/blob/main/docs/pi-roam.md#when-pi-roam-has-no-npm`.

3. The agent looks what is missing, says the one next step and offers to run the command if one is missing. Then it opens a card in the chat. If the card asks, press **Use this address**. Then press **Show code** and scan the code in the Oppi app or with your phone's camera. Only you see the code: the agent doesn't, nor does anybody else who reads the chat.

**Pair only phones that are yours:** a paired phone acts as you.

You can do all of it without an agent too, on the page **Settings → Oppi**:

1. In Pi Roam, open **Settings** and, under **This Pi**, **Oppi**. Only the person this Pi was set up for sees this page, because every phone paired here acts as them; other owners don't. Open it on your computer; it doesn't work inside the Oppi app.

2. Look at **Connection**. It says whether your phone can reach this Pi and, if not, the one thing to do next.

   - **With Tailscale,** the last thing missing is usually one command. Press **Copy command** and run it once in a terminal on this computer. The page goes on by itself. If the address was there before you opened the page, press **Use this address**.
   - **With an address of your own,** choose **Use an address of my own**. It needs a certificate that phones trust, and it must lead to the port on this computer that the page names.

   Go on when it says **Your phone can reach this Pi**.

3. Press **Pair a phone…**. In the Oppi app, choose **Scan the Code from Pi Roam**, or scan it with your phone's camera. If you can't scan, **Can't scan?** gives you a link to open on the phone, or to paste in the app under **More Ways to Connect → Enter manually → Link**.

   The code is for one device and for ten minutes. Whoever scans it can use this Pi as you, so show it to nobody and send the link only to yourself.

The first device pairs at once. Each further one waits up to two minutes for your yes: on this page, in Pi Roam's Inbox, or on a device you already paired. The question says which code your new device must show. If the question says that the device shows no code, say yes only while your device says that it is waiting for approval.

Once the page says that your phone is paired, your projects and chats are in the app. Open one and write a message. Before the first message to a model provider, the app names the provider and asks whether your computer may send it there ([what is asked](privacy.md#ai-sharing-consent)).

### Come back to it later

**Settings → Oppi** in Pi Roam is the place for all of it:

- **Connection:** check the address again, or change it. Devices you paired before keep their old address and go on as long as it still leads here.
- **Phones and iPads:** see your devices, rename or unpair one, and let a waiting one in. Unpair a lost phone here at once.
- **Pair another device…:** a code for the next phone or tablet.
- **Alerts:** turn on [alerts on your devices](notifications.md#on-pi-roam). They are off at first.
- **Chats from the phone:** **Write for the phone**, off at first, tells agents what the app can draw, in the chats you write to from the phone. The page shows the text they get.
- **Extras:** three things that do something for more than your phone, all off at first. **Agents' questions** let agents ask with pictures, files and reasons, and give every agent two more tools and a line in its prompt. **Project icons** replace the folder in Pi Roam's sidebar and show in the app. **Views of MCP servers** lets a server's tool show its own view, such as a map, in the chat in the app ([what a view gets](mcp.md#views-in-the-chat)).

Each newly paired device also stands in Pi Roam's Inbox until you press **It's mine** or **Unpair**. Signing out a browser doesn't unpair a device. A device that was not used for 30 days must pair again.

[Using Oppi with Pi Roam](using-pi-roam.md) goes through the app. [How the plugin behaves](../pi-extensions/oppi-roam/README.md) says what it changes in Pi Roam, what leaves your computer and what agents may do.

## Schedules

The plugin **[Schedules](../pi-extensions/oppi-schedule/README.md)** works in Pi Roam by itself. With `oppi-roam` beside it, it also shows in the app. Install it in a terminal on the computer while Pi Roam runs; Pi Roam shows what it found and asks before it installs. It runs a prompt in a project at the times you choose, each run in a new chat:

```sh
pi-roam plugin install npm:oppi-schedule
```

You can also use **Plugins → Add plugin** in Pi Roam, with the part that begins with `npm:`. If npm isn't available to your Pi, use [the download](#when-pi-roam-has-no-npm).

## Saved agents and other chats

Two plugins are for the agents in Pi Roam. You install them the same way, and neither does anything until you set it up.

**[Agents](../pi-extensions/oppi-agents/README.md)** keeps agents you start by name in a project, each with its role, model, thinking level and tools. An agent can start others, but only those you name:

```sh
pi-roam plugin install npm:oppi-agents
```

You make them on the page **Agents** in Pi Roam, or in the app: a name, instructions and a model are enough. Three examples are [one press away](../pi-extensions/oppi-agents/README.md#install). A role is a request, not a wall: an agent that may run commands can do on this computer what you can.

In the app, **Agents** in the sidebar lists the agents you may start. Open one to read what it may do and to start a session with it, or use the Agent button in a new session. An Admin of your Pi makes agents there with **+**, and changes their own with **Edit**.

**[Other chats](../pi-extensions/oppi-chats/README.md)** lets agents find, list and read your other chats, archived ones too. It needs `oppi-roam` in the same Pi; no phone has to be paired:

```sh
pi-roam plugin install npm:oppi-chats
```

It is off until you turn it on in a place's **Settings**, under **Agent tools → Other chats**. Before you do, know this:

- Pi Roam itself lets only people search across chats. This plugin goes round that where you turn it on: agents there read with your rights.
- What an agent reads stands in its own chat from then on and goes to that chat's AI provider. That can be another provider than the chat it read had.
- Private chats and places stay closed from outside. So do places with an **Agent to agent** of their own.
- An agent that you made Admin of a place can turn it on there.

## Canvas

**[Canvas](../pi-extensions/oppi-canvas/README.md)** puts a canvas behind the **+** of each chat in the app. You and your agent share it, and it is the same one as in Pi Roam: you draw with Apple Pencil or a finger, and your agent sees it and draws on it too. It needs `oppi-roam` in the same Pi:

```sh
pi-roam plugin install npm:oppi-canvas
```

The board opens as Pi Roam's own page in the app, which is on by default. Such a page is signed in as you and can do in Pi Roam what you can; write `"pages": false` in `oppi.mobile.json` to turn Pi Roam's own pages off ([what they allow, and what they keep out](../pi-extensions/oppi-roam/docs/reference.md#pi-roams-own-pages-in-the-app)). [Its README](../pi-extensions/oppi-canvas/README.md#turn-it-on) says more. In Pi Roam itself, boards look and work as before.

## Update

Pi Roam looks for newer versions of plugins from npm when it starts and once a day. It never installs one by itself: press **Update** on its **Plugins** page, or run:

```sh
pi-roam plugin update
```

- Keep these plugins on the same version, above all `oppi-chats` and `oppi-canvas` with `oppi-roam`.
- A plugin installed from a download gets no update notices. [Remove it and install the new version](#update-or-remove-a-download).
- The app updates through the App Store.

Pi Roam itself updates in one of two ways:

- **The Mac app** updates itself.
- **Pi Roam from the command-line installer** does not. Run the installer again, then restart Pi Roam:

  ```sh
  curl -fsSL https://pi.dev/roam/install.sh | sh
  pi-roam restart
  ```

## Remove

1. Unpair your phones while the plugin is still there. In the app, open this Pi's server settings and choose **Remove Server**: this signs the phone out on the computer too, and with your last phone deletes the diagnostics kept there. If the computer doesn't answer, the app removes the server anyway and says that the sign-in may remain. End it then in Pi Roam, under **Settings → Oppi**, with **Unpair**; that also works for a phone you don't have at hand. A phone you leave paired can connect again if the plugin comes back.
2. Remove the plugin on Pi Roam's **Plugins** page, or name it as you installed it:

   ```sh
   pi-roam plugin remove npm:oppi-roam
   ```

   A plugin from a download has [its own two lines](#update-or-remove-a-download).

| Stays | Where |
|---|---|
| Your projects, chats, files, boards and sign-ins | In Pi Roam, which owns them |
| Schedules and the history of their runs | In Pi Roam's data. Nothing runs while the plugin is gone. Schedules that were active are active again when you install it again, so pause them first if you don't want that |
| This Pi's key for phones, the list of paired devices, and what alerts need | In the folder `oppi.mobile` in Pi Roam's data folder |
| Project icons, and what you chose on the page **Oppi** | In Pi Roam's data |
| Settings files you wrote yourself | `oppi.mobile*.json` in Pi Roam's config folder |
| Your saved agents, and who started which one's session | In Pi Roam's data |
| What the tools with a [view](mcp.md#views-in-the-chat) were asked and answered, while you had views on | In Pi Roam's data, 90 days at most while the plugin runs |
| Your comments on diffs | In Pi Roam, which owns them |
| The switches of Other chats, Oppi Notices and Oppi Phone, which do nothing without their plugin | In Pi Roam's data. Turn them off first if they shouldn't be on when you install it again |

If you made an address for the phone, turn it off where you made it, for example in Tailscale.

## What Oppi on Pi Roam doesn't have yet

An Oppi server has these. Pi Roam with the plugins does not:

- Cost and usage over time.
- What is left of your limits at model providers. The app shows it when a plugin in your Pi Roam [says it](../pi-extensions/oppi-roam/docs/plugins.md#say-what-is-left-of-the-model-limits).
- Live streams of the Simulator, a browser or the screen, and Live Activities.
- Dictation through the computer, read aloud, and Live Voice. Dictation on the device works, and so does [a dictation server of your own choice](settings.md#dictation-server).
- Changing a project's settings, except its name, its icon and what its new chats start with. The app shows the others to read, on the last row of the project's page. Change them in Pi Roam, where you also delete for good: **Delete** in the app archives a chat.
- Incognito chats, sandbox workspaces and custom themes from the computer.

The list of all chats holds the 50 used last; search finds the others. Files that aren't text can be read and not changed.

## I have an Oppi server

It keeps working. We are retiring it step by step, and its work goes on in the plugins for Pi Roam: 0.61.0 is its last planned version, and app 1.3.0 is the last that works with it. Newer apps need Pi Roam. [Update](server-admin.md#update) as usual: your phone stays paired, and your chats, saved agents and schedules stay where they are.

**To go on with newer apps,** [set up Pi Roam](#set-it-up). **To stay with the Oppi server,** keep app 1.3.0: the App Store updates apps by itself, so turn off **App Updates** on the device, in **Settings → Apps → App Store**. This stops automatic updates of all your apps, not only of Oppi. The app says the same once in the session list, and always under **Server Settings → About This Server**.

**You can run Pi Roam beside it,** on the same computer too. They use different ports and different data folders. In the app, your Pi Roam is a second server with its own pairing and address, and you switch between the two at the top of the sidebar.

These do not come along to Pi Roam:

| In your Oppi server | In Pi Roam |
|---|---|
| Chats | They stay in the Oppi server, and you open them there. There is no tool to move them |
| Saved agents | They stay. [The plugin Agents](#saved-agents-and-other-chats) has the same kind; you make them anew |
| Model sign-ins, skills, prompts, `AGENTS.md`, MCP servers | Set them up again, or copy the files: Pi Roam reads `~/.config/pi`, not `~/.pi/agent` |
| Extensions and plugins | They don't load in Pi Roam, which has plugins of its own |
| Schedules | They stay. You can [bring them over one by one](../pi-extensions/oppi-schedule/README.md#moving-from-oppi). One that is on in both runs twice |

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
| `oppi-chats` | `oppi.chats` | Agents read the person's other chats; only when the person asks for it |
| `oppi-canvas` | `oppi.canvas` | A shared canvas in each chat in the app; only when the person asks for it |

Setting up Oppi installs `oppi-roam` alone. Once a phone is paired you may name another one in a sentence, and install it only when the person asks for it by name or says yes to that one. Alerts, notices, Phone Tools, the extras, Pi Roam's own pages on the phone (on by default; `"pages": false` in `oppi.mobile.json` turns them off) and the switch of `oppi-chats` are the person's to change, not yours, also when you could.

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

**Other chats**

```sh
cd "$(mktemp -d)" &&
curl -fsSL -O https://github.com/duh17/oppi/releases/download/v0.61.0/oppi-chats-0.61.0.tgz -O https://github.com/duh17/oppi/releases/download/v0.61.0/oppi-chats-0.61.0.tgz.sha256 &&
(sha256sum -c oppi-chats-0.61.0.tgz.sha256 || shasum -a 256 -c oppi-chats-0.61.0.tgz.sha256) &&
mkdir -p ~/.local/share && rm -rf ~/.local/share/oppi-chats && tar -xzf oppi-chats-0.61.0.tgz -C ~/.local/share &&
pi-roam plugin install ~/.local/share/oppi-chats
```

**Canvas**

```sh
cd "$(mktemp -d)" &&
curl -fsSL -O https://github.com/duh17/oppi/releases/download/v0.61.0/oppi-canvas-0.61.0.tgz -O https://github.com/duh17/oppi/releases/download/v0.61.0/oppi-canvas-0.61.0.tgz.sha256 &&
(sha256sum -c oppi-canvas-0.61.0.tgz.sha256 || shasum -a 256 -c oppi-canvas-0.61.0.tgz.sha256) &&
mkdir -p ~/.local/share && rm -rf ~/.local/share/oppi-canvas && tar -xzf oppi-canvas-0.61.0.tgz -C ~/.local/share &&
pi-roam plugin install ~/.local/share/oppi-canvas
```

Where `sha256sum` is missing, "command not found" appears first and then "OK". That is fine.

#### Update or remove a download

Pi Roam doesn't look for updates of a folder. To update, remove the plugin and install the new version, with its commands above. What the plugin keeps, such as your schedules and paired phones, stays. To remove, for example:

```sh
pi-roam plugin remove ~/.local/share/oppi-roam
rm -r ~/.local/share/oppi-roam
```
