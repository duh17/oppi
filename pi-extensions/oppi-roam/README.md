# Oppi

Use Pi Roam from your iPhone or iPad with the Oppi app: your projects, your agents' chats, files and requests, in native views. This plugin is the part that runs on your computer. You need no Oppi server.

**For an agent that helps somebody set this up, pair a device or find out why one doesn't connect:** read `oppi.mobile:set-up` first ([docs/set-up.md](docs/set-up.md)). It is short.

Pictures of the app are in the [App Store](https://apps.apple.com/app/id6759307154).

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

**First step:** write "Set up Oppi on my phone" in a chat of yours. The agent says what is missing and opens a card with the rest ([Ask an agent](#ask-an-agent)). Or do it without one: in Pi Roam, open **Settings** and, under **This Pi**, **Oppi**. The page finds the address for your phone and then shows the code to scan: [Set it up](#set-it-up). Three things only you can do: install the app, scan the code with it, and [say yes](#pairing-another-device) to each further device.

**It works when** the app shows your projects.

## Settings

The phone's address, alerts, [Write for the phone](#write-for-the-phone), agents' questions, project icons and views of MCP servers are set on the page [Oppi](#set-it-up), without a file. The rest, and those too if you prefer (but Write for the phone), are files in the Pi's config folder; `pi-roam paths` says where that is. Each is read again as you save it.

| File | What it sets |
| --- | --- |
| `oppi.mobile.json` | The phone's address, and what the app and agents may do: [Reach it from a phone](#reach-it-from-a-phone) |
| `oppi.mobile.alerts.json` | The relay for [alerts](#alerts). Without it none are sent |
| `oppi.mobile.icons.json` | Turns [project icons](#project-icons) on or off |

## Remove

First unpair your phones, on the page [Oppi](#set-it-up) under **Phones and iPads**. Then:

```sh
pi-roam plugin remove npm:oppi-roam
```

Your chats and projects are Pi Roam's own and stay. So do the settings files above, what you chose on the page Oppi, the project icons, and the folder `oppi.mobile` in the Pi's data folder, with this Pi's key for phones and the list of them. Phones you didn't unpair can connect again once the plugin is back. If you gave the phone its address with `tailscale serve`, turn that off there.

## What works

- Your places, Global and projects in projects, as a live tree: new, renamed, moved, archived. Other plugins' places too.
- A place's page: its documents and other things, all its sessions with the newest first, the places inside it.
- Documents in the app's own reader, updating while someone edits them on the computer. Read-only for now.
- Session defaults, at the end of a place's page: the model, thinking level and folder its new sessions start with, where they are set, changing them, and going back to the inherited ones. A project has its own from the day it is made, for good, so it can only take over the model and thinking level from above. One that chose no model shows and starts with the nearest one chosen above it.
- The session list, updating live.
- Search in the session list: every session's name first, then what was said, found by Pi Roam's own search as you. It finds whole words said in one message, a phrase in quotes, and one thing `OR` another, in subagents' chats too. It reads the 100 best matching messages: a word said often can leave some sessions out. [Archived chats](#archived-chats) come after the open ones. What was said is found once Pi Roam has taken it in, which it does while a session is open there. When that search fails, the first name found says that only names were searched; with no name found, the app says No Results.
- Chat: live text and thinking, tool rows, steering and follow-ups, Stop, older messages, reconnecting where it was.
- A chat's Outline: all it shows, in one list to search, and a tap that leads to any of it, to the first message too.
- The Inbox: what waits for you, newest first, answered or declined from the phone, and History. A session's question also shows in its chat. An answer to an agent goes only to a model provider, and a host, that you allowed on that phone: else it isn't kept, and the app asks and then sends it. The same holds for a run your answer to a plugin starts, if the plugin [says which model it uses](#say-who-asks), as [`oppi-schedule`](https://www.npmjs.com/package/oppi-schedule) does for **Run again**. A request that only Pi Roam's own page can answer says so; you can decline it. An agent's request to make a thing, or to be Admin for a while, can be [approved on the phone](#approving-more-than-an-answer) by an app that has a key for it.
- [Questions with more to them](#questions-from-agents), off until you tick them: formatted text, answers that say why, files to choose from, several questions at once. In the chat, the Inbox and on Pi Roam's own page.
- [Write for the phone](#write-for-the-phone), off until you turn it on: agents know what the app can draw.
- Alerts when the app is closed, once you turn on Push Notifications for this Pi in the app. A switch for each kind is in the Inbox, under Alerts. They need a push relay: see [Alerts](#alerts).
- Why a session failed, by the first line of its error, wherever it is listed.
- A session read on the phone is read in Pi Roam too, and its mark (`mark`: `needs_you`, `failed`, `working`, `unread` or null; a failure also has a `reason` in words) comes with it wherever sessions are listed. One session read by itself, past the 50 newest, has no `mark` when only its read mark could tell.
- Git, read only, in an app that knows `capabilities.sessionGit`: a project's folder on its page, a chat's own folder in the chat. Status, diffs, the graph of all branches, commits and old pictures, as an Oppi server shows them, and in a chat the files its own edits touched. The folder must be the repository's root. It needs what Pi Roam's own Changes pane needs: Use on the computer, or Read with the repository inside the session's folder.
- Comments on the lines of a diff, the same ones as in Pi Roam's own Changes pane: written on the phone or on the computer, they show on both at once, with the agent's replies, and resolved ones. They are drafts until **Send** gives all of yours to the session's agent as one message; Pi Roam keeps them, and decides who may do what. On a chat's Git page this holds for its worktree's or all uncommitted changes, and for a commit. The files under **This session** show the chat's own edits, and comments there wait on the phone for your next message, as comments elsewhere do. It needs Pi Roam's Version control plugin.
- Pictures and files you attach (up to 100 MB each), and pictures already in a conversation.
- `/` lists the prompt templates of the folder a chat works in and of that computer, less what the place's switches turn off. Pi Roam fills one in when you send it.
- `@` finds a project's files, less what Git ignores. A file you pick, or a path you type after `@`, goes as a real mention: the agent gets the file with your message. A project in your home folder itself, or above it, has no list.
- Comments on a passage you select go with your message, as quotes with your words below them. The phone shows them as cards, also while the message waits, and has them back after Stop; Pi Roam's page shows them as text.
- A project's files and a session's, on whichever computer the folder is. A project's texts (up to 1 MB) can be changed: [Changing files](#changing-files). Files that hold credentials are neither shown nor changed.
- A file or folder named in backticks in a message (`src/app.ts:12`, `docs/`, `~/x.md`) [opens with a tap](#paths-in-messages) if it is there, as on Pi Roam's own page.
- What isn't somebody's words shows as a card: an answer that failed, with its provider's words, each try of it; a run that ended without one; an answered question with its answer; comments sent from a page.
- What another session's agent or a subagent sends shows as in a chat of an Oppi server: a card with the sender's name, whether it is a message, a task or a report, and how that ended. A tap on the name opens the sender's chat, if you may see it. The name is the one the message was sent under.
- What a plugin sends by itself has the same card, with the plugin's title below the name and an icon of its own, and opens nothing. The name is the one the message was sent under, unless the plugin says another (see "Name who your plugin's messages are from").
- A new project from the app's New Workspace, in Global, with a folder it helps to find or make.
- New sessions, renaming, model and thinking level, compacting. A new session in a project that chose no model starts with the nearest one chosen above it. The app shows the model and thinking level a project's new sessions start with, before the first message; where no level is set, your last choice on the phone applies. A message goes only to a model provider, and a host, that you allowed on that phone: else nothing of it is kept, and the app asks and then sends it ([what is checked](../../docs/privacy.md#ai-sharing-consent)). An app older than 1.3.0, which doesn't say what you allowed, is told to update instead. Deleting a session in Oppi archives it in Pi Roam.
- Pinned chats: yours alone, and the same in Pi Roam's Pinned. They stand in Pi Roam's order, the newest activity first, until you drag one in the app; that order is the app's and stays off Pi Roam's page. An app from before this shows no pins.
- Pinned things (a document, a board, any plugin's): in the same list, behind the chats until you drag one. Pi Roam has no pins of things, so they are the app's and stay off its page. One that is removed or archived, or that you may no longer see, stays as missing, without its name, until you unpin it. At most 50. An app from before this sees and changes your chats' pins alone.
- The Archive, at the end of a place's page: what is archived there and further down, however much, with a search by name and Restore. [An archived chat](#archived-chats) opens to read. Next to it, a project's Rename and Archive. Deleting for good stays in Pi Roam.
- [Your phone, for agents](#your-phone-for-agents): a tool with which a session's agent lists your calendars, reads events or adds one, on your iPhone or iPad, where you approve it. Off until you turn it on.
- The Context panel: how full the context is, what fills it, the prompt's parts and their text, tools, tokens and cost. The parts need Editor on the session, as in Pi Roam.
- What is left of your model providers' limits, on the app's Providers page and in its model picker, when another plugin in your Pi Roam [says it](#say-what-is-left-of-the-model-limits); without one, Providers says so.
- **Settings**, the last row of a project's page and of Global's: [what agents there get](#what-a-projects-agents-get), to read.
- [Your model providers](#model-providers): the app's Providers page lists them, adds one, and signs in to one again.
- [Links](#links): from Pi Roam on your computer to the same chat, document or board on your phone.
- An icon for each project, on Pi Roam's own page and for the app, off until you tick it: see [Project icons](#project-icons).
- A page in Pi Roam's settings to [set all of this up](#set-it-up): where your phone reaches this Pi, a code to scan, your devices, alerts, and three extras.

Not yet: pins of files, folders, links and subagents' chats, changing a place's other settings, terminals. The app hides or leaves empty what is not served. The list of all sessions holds the 50 most recently used (search finds the others).

## Set it up

In Pi Roam, open **Settings** and, under **This Pi**, **Oppi**. Only the person this Pi was set up for sees it, because every phone paired here acts as them. Others you made owners don't.

1. **Connection** says whether your phone can reach this Pi, and the one thing to do when it can't. With [Tailscale](https://tailscale.com/download) on this computer and on your phone, that is one command to copy. The page looks again every few seconds and goes on by itself. An address that led here before you opened the page is taken only when you press **Use this address**: you may have closed phone access on purpose.
2. **Pair a phone** shows a code. Install [Oppi](https://apps.apple.com/app/id6759307154), open it and scan the code. It is for one device and ten minutes, and whoever scans it can use this Pi as you. It goes from the page when it is used or runs out, and when you leave the page. A restart of Pi Roam or an update of this plugin ends an unused code: make a new one.
3. **Phones and iPads** lists your devices: rename one here, or unpair it. A device that waits for a yes shows here too.
4. **Alerts** are off until you turn them on.
5. **Chats from the phone** has [Write for the phone](#write-for-the-phone), off until you turn it on, with the text agents then get.
6. **Extras** do something for more than your phone, so each is off until you tick it: [agents' questions](#questions-from-agents) give every agent two more tools and a line in its prompt, [project icons](#project-icons) replace the folder in Pi Roam's sidebar, and for [views of MCP servers](#views-of-mcp-servers) this Pi asks those servers something of its own and keeps what their tools answered. Turned off again, they lose nothing.

What your files say of the extras comes first.

The page saves what you choose in Pi Roam's database and never writes a file. The files named below still count: a file's value applies until you choose another on the page, and again when that value changes in the file. The page says which one is in use and has a way back to the file's.

An address such as `https://localhost` works on this computer alone. The page says so and doesn't take it.

If Tailscale Funnel is on for the first address, the whole internet can reach it. Then the page doesn't take it by itself and asks you first, also when Tailscale can't say whether it is so.

The page doesn't work inside the Oppi app, not even with `"pages": true`: a phone can't pair another one that way.

### Ask an agent

"Set up Oppi", "pair my new iPad" or "why doesn't my phone connect" is enough, in any chat of the person this Pi was set up for. The agent looks how far it is, says the one next step and offers to run the command if one is missing. Then it opens a card in the chat, with what the page has: what is missing, **Show code**, and **Allow** or **Decline** for a device that waits.

- **The code is for your eyes only.** It shows when you press the button, in that tab alone. It is in nothing the agent reads, nor in the chat, its files or the search. Somebody else who reads the chat sees the card without it.
- **The agent can't press for you.** It has two tools: a look at how far it is, and opening the card. It reads this Pi's address and how many devices are paired, never their names. An agent that may run shell commands on this computer can do more, as [everywhere](#pairing-another-device).
- **An agent never makes or draws a code itself.** Only the card and the page Oppi have one.
- The card says whose agent opened it. If you didn't ask for one, leave it: without your press it makes no code, lets no device in and takes no address. The one exception is an address made while the open card shows the command for it: that one it takes by itself.
- An old card shows how things are now, never an old code.
- **Only when you ask.** Each time an agent uses it, you must have written what led to that, and no other person. Messages from other chats' agents may stand in the same turn, unless a guest made that chat: such an agent can bring yours to open the card, not to press in it. In a guest's chat it doesn't work at all.
- **In a chat others can read,** they read what the agent reads and says. While a step is missing that can be this computer's name in Tailscale.

## How it works

Pi Roam is the server Oppi builds for ([where Oppi is going](https://github.com/duh17/oppi/blob/main/dev/architecture.md#where-this-is-going)), and this plugin is the phone's part of it: the gate, pairing, push, the page stream, the app's chat frames, and what Pi Roam lacks for a phone. It does that one job and needs none of Oppi's other plugins. What it has in common with the Oppi server is shared code, in `server/src/shared/`.

The plugin speaks Oppi's own client protocol under `/x/oppi.mobile`, so the app has no code for Pi Roam. Each request acts as you, through Pi Roam's own objects, so its roles and rules decide what a phone may do. The chat frames come from the Oppi server's own code (`core/entry.ts`), bundled by `npm run build`.

A phone pairs with a one-use invite that lasts 10 minutes, and [a yes](#pairing-another-device) once another is paired. It proves itself with a key it never sends; its access tokens last 10 minutes. Behind it stands a Pi Roam sign-in named "Oppi · <device>". End that sign-in under **Your settings → Sign-ins and security** and the phone is unpaired and disconnected at once. A phone unused for 30 days must pair again, and so must every phone 400 days after pairing, when Pi Roam ends its sign-in. Only a paired phone gets in this way: a browser's Pi Roam sign-in is refused.

### Pi Roam's own pages in the app

Off until you write `"pages": true` in `oppi.mobile.json`. A thing the app has no view of its own for then opens there as its Pi Roam page.

**What such a page can do:** all that you can do in Pi Roam on this computer. It shows one thing, but it is Pi Roam's page, signed in as you: it can use terminals, install plugins, invite people, say yes to another device. What was made with it outlives the phone, so after losing a phone also check your other sign-ins and invites.

**How it opens:** at once, when you tap. Each time the phone signs for that one page with the key it was paired with, which never leaves it. This Pi takes the signature once, within a minute.

**What that keeps out:**

- Somebody who got hold of the phone's access, the pass for about ten minutes by which the app asks for your chats and files. It opens no page.
- Another phone, a paired one too, and somebody who recorded how a page was opened before.
- Somebody who got hold of only what the page itself knows of its sign-in. It works in that page alone.
- An HTML widget in the page. It sees neither the page around it nor your sign-in. As on the computer, it can contact any website and, in a chat, write to the agent.

Pi Roam's sign-in, invite and sign-out pages stay closed to a page.

**What it doesn't keep out:**

- Whoever holds your unlocked phone with Oppi open. A page asks for nothing first, no more than a chat does.
- What the phone's access does without a page, for whoever got hold of it, while it lasts: read your chats and files, write to your agents, take away its alerts, keep pages from opening, and unpair the phone, as removing this Pi in the app does. Then you have to pair it again.
- A program that runs as your user on this computer, such as an agent that can run shell commands. It needs no phone for any of this.
- A plugin in this Pi: what it draws is part of Pi Roam's page.

**When it ends:** at once, with all it has open, when you unpair the phone, end its sign-in or switch pages off. Else about ten minutes after the app was last in use; a computer that slept meanwhile adds nothing to that. The page's sign-in is never saved on this computer.

A provider or MCP server that signs you in on its own site can't return to a page opened this way: paste the address it returns to instead.

### Archived chats

Search finds archived chats too, their subagents' as well, called "… · Archived", and a tap opens one to read. Nothing can be sent there: restore it on its project's page (Archive) to go on. One inside an archived project isn't found before the project is restored. The archive is looked through from the newest message back, for a second and a half at most: only a very common word takes longer, and then the last one listed says that there may be more.

Pi Roam itself lets nobody read an archived chat and has no way for a plugin to ask. So the plugin reads three of Pi Roam's own files, never writes to them, and makes no copy: the search index, which keeps an archived chat's words, the chat's file, and the main store, for which conversation is the main one and what the subagents are called. `archived/files.ts` alone knows their shapes, which are Pi Roam 1.10's to 1.12's own and can change with any update. From 1.12 on, a word inside a Chinese, Japanese or Korean sentence is found too. They are checked before each read. A small process of its own reads them, so that nothing slow or stuck in a file holds up Pi Roam or its restart: it starts with the first question, ends three minutes after the last, and is killed when a read takes over ten seconds. When they don't fit, search finds names only, an archived chat opens with a card that says it can't be read, and Pi Roam's log says so once.

**Only owners of the Pi get this.** Pi Roam tells a plugin who may restore a chat, not who could read it, and the two can differ. So the plugin asks, before it opens a file and again before it answers, whether you are an owner now and whether Pi Roam's archive shows you that chat.

If an update of Pi Roam starts its search index anew, it takes in a session's words only when that is opened. Archived chats are found by name only then, until they are restored and opened once.

### Pairing another device

Press **Pair another device** on the page [Oppi](#set-it-up) and scan the code with it.

The first device pairs with its code alone. Every further one waits, up to two minutes, until you say yes:

- **On a device already paired**: the app asks "Approve New Device?" and wants your Face ID or passcode. Its yes is signed with that device's own key.
- **On this computer**, when the others are lost: on the page Oppi, or by the request in Pi Roam's Inbox, "Pair a device". Both are the same question, for the owner alone. An agent's Roam tools can't answer it, and there is no command that does. It also works once the last lost device is unpaired, for two minutes from when the new one began to wait.

**Say yes only if your new device says it is waiting for approval.** If it says that its invite is invalid, somebody else has used that: say no.

Both name the device, the address it comes from and a code. The name is the device's own word. The code tells two waiting devices apart. From app 1.3.0 on, the waiting device shows the code too, and then the question says which code it must be; else it says that the device shows none. At most eight wait at once, and ten tries a minute come through from one address. An update of this plugin forgets who waits: make a new invite.

A yes on a phone counts at once, and the request here stays open until its two minutes are over: Decline then undoes nothing. To put a device out, press **Unpair** on the page Oppi, or end its sign-in, "Oppi · <device>", under Your settings, Sign-ins and security. Signing out a browser doesn't unpair a device that was paired from it.

**Every new device stands in Pi Roam's Inbox**, the first one too, until you press "It's mine" or "Unpair" there, for 90 days at most. Only Unpair disconnects the device. Decline, in the entry's menu, only closes it. It stays there through a restart, however the device was paired. A real one comes from Oppi: Pi Roam names a plugin as its sender, never a person or an agent. The page Oppi lists the real devices; look there when in doubt. The app doesn't show the request, because the phone could be the very one it is about. But with `"pages": true` Pi Roam's own page, opened on a phone, does, and can answer it.

Your other devices hear of both, "wants to pair" and "was paired". With a [push relay](#alerts) that is an alert, even with every switch off, which says the device's name and a time. Without one, the app asks as soon as it is open, and lists "New Device Paired" in its sidebar until you say OK there, each device for itself. Somebody who unpaired all your devices could pair their own that way; each of yours then says that it is no longer paired.

This keeps out someone who got hold of an invite. It does not keep out a program running as your user on this computer: it can ask for an invite and also for Pi Roam's own owner link, sign in with that as you, and answer the request itself, or change this plugin's files. That includes an agent that can run shell commands on this computer. Your other devices hear of a device paired by such a yes, but not of a file changed.

### Approving more than an answer

An agent can ask you to make a thing for it, or to make it Admin of a place. The phone shows all that a yes does: what is made with every value in it, what that turns on or can start, or who becomes Admin where and what they could then do. Admin given here ends after an hour, but not what came of it: in that hour the agent can make itself or others Admin for good, and make invite links. What the phone can't show whole or can't explain (a kind of another plugin, session defaults), or what needs Pi Roam's own form, says so, and waits for you on the computer.

The yes is signed by a key the app makes for this alone, so that iOS asks for Face ID or your passcode at each use. It counts once, for the request as it was shown: when that has changed, you see the new one. A page names such a request by `approval` on a text row; everything the app shows and signs comes from `/requests/<id>/approval`. The app makes the key the first time you approve on a device, and enrols it once, with your face or passcode; from then on only a yes by the old key changes it, or unpairing the phone and pairing it again. With a push relay all your phones hear of a new one. If a phone says it has another key than you gave it, unpair it.

This keeps out who has a phone's access token, or an unlocked phone without its passcode. It does not keep out a program running as your user on this computer, nor a plugin in this Pi, and this Pi can't see for itself that a key asks for your face: it relies on the app. With `"pages": true`, whoever holds the unlocked phone can also open [Pi Roam's own page](#pi-roams-own-pages-in-the-app), where requests need no such key.

### Model providers

The app's **Providers** page lists the model providers new sessions can use. **Add Provider** signs in to a new one, by its page in your phone's browser, by a code, or by an API key, whatever it has. Where it goes stands above the list and in the sheet: Global, or a project when you open Providers from the menu under that project's name. Its models are in the model picker as soon as it says Signed in. **Sign In Again** gives one that is there a new sign-in or key. Removing one stays in Pi Roam.

- **Pi Roam does all of it:** its own sign-in, its own rules, its own store for the key. You need Editor in the place to add one, and to sign in again what Pi Roam asks for that. Agents can't do either.
- **When the browser ends on a page that can't load** (`localhost`): copy that page's address and paste it in the app, as in Pi Roam's own form. Or choose the way with a code to paste, where the provider has one.
- **The key or code goes once** from your phone to this computer, straight into Pi Roam's sign-in. It is in no log and no file of this plugin, and nothing sends it back.
- **One at a time.** Pi Roam has one sign-in per person: starting another, on the computer or the phone, ends the one before, and the app says so. Canceled, too late or failed, nothing is added.
- **A phone's access alone isn't enough.** A provider somebody else added would get what you write from then on. So the phone signs each start with the key it is paired by, for this place, provider and address, once. You aren't asked for Face ID, except with App Lock on.
- **An address of your own** (a compatible endpoint) is added in Pi Roam: it needs its models written there too. Once it is there, its key can be replaced from the phone. The sheet names the address the key is used at, and a key typed for one is never used at another. Where a model of the provider has an address of its own, you sign in to it in Pi Roam, and the app says so.

This keeps out who has a phone's access token, also with `"pages": true`: [Pi Roam's own page](#pi-roams-own-pages-in-the-app), where providers can be added too, opens only for a phone that signs with its key. It does not keep out who holds the unlocked phone, a program running as your user on this computer, nor an agent that can write files there: Pi Roam also takes providers from its `models.json`.

## Changing files

A save replaces the version you opened. If the file changed on the computer meanwhile, nothing is saved and the app shows both. A file you add never lands over another: when its name is taken, you are asked about a free one. The server side of adding is here (`workspaceFileAdding`); the app's button for it is still to come.

A saved text keeps its owner, its group and its rights: who may read and change it, and whether it runs. One whose owner or group can't be kept is refused. Access lists and extended attributes aren't kept. This plugin puts it in place on the computer itself, for people who have Use there. What it can't rule out: a program that changes the file in the instant between the plugin's last look and the swap loses its change. For a file you add that instant is longer, since Pi Roam writes the whole file to the disk in it.

Links, files outside the project's folder and files on a computer that is switched off can't be changed either.

## Paths in messages

An app that knows version 2 of `capabilities.namedPaths` makes a path in backticks a link with the file's icon if you can open something by it. What has the form of a path, by the same rule as on Pi Roam's page, is looked for: `src/app.ts`, `docs/`, `plan.md`, `/full/path/plan.md:12` and `~/x.md`, never `origin/main`, `@scope/name` or a word. The plugin looks as Pi Roam's page does at a press: first the path itself, in the folder the chat works in, then in up to three folders the message names near it, then what ends in it below the chat's folder. One match opens, several are a choice, and a full path is never searched. The rest, such as `JSON.stringify` or a file that is gone, stays code.

The plugin sends what it found with the messages. They wait at most 50 ms for it, newest first, and not at all while your computer is still busy with the last ones. The app asks for the others, up to 200 at once. In a project of 50,000 files, 200 paths take about 0.2 seconds. A file made after its name was written stays code until the chat is opened again or another message names it. An app from before that makes every such path a link, and asks when you tap one.

Nobody tapped anything when the plugin looks by itself, so it leaves alone what lies outside the chat's folder and its project's in Documents, Desktop, Downloads, Pictures, iCloud Drive and other cloud folders, or on another disk (`/Volumes`): macOS might ask on your computer whether Pi may open it. Such a path stays a link by its form, and is looked for when you tap it.

**A file outside the chat's folder and its project's** opens only if a message in that chat names it in backticks. The plugin looks that up itself. A message you send counts too, so this does not protect against somebody who has your phone's sign-in. It then reads that one file as you, up to 100 MB, with the rules for credentials applied to the name in the message and to the place the file really is; outside a project they are stricter, so a `tokens.json` or `secrets.md` there stays closed. It never lists or searches a folder there and never changes a file there. All that no message names gets one answer, whether it is there or not. Where macOS asks on your computer before Pi may open a folder, the app says so after 8 seconds. A message is looked for in the last 2,000 entries of an open chat, not in an archived one. One over 16 KB isn't looked into.

Two things differ from Pi Roam's page. A folder outside doesn't open. And a chat that works in your home folder itself finds only the path as written, for the reason `@` has no list there; `~/x.md` isn't searched for below your home folder either.

## What a project's agents get

**Settings**, at the end of a project's page, lists what its agents get from the project itself and from the places above it: instructions and AGENTS.md files, skills, prompts, plugins, MCP servers, tools, models and providers, machines, and whatever else Pi Roam or a plugin has as a setting. It is what Pi Roam's own Settings of that project lists, and it follows changes while it is open. It is there to read: to change something, use Pi Roam on your computer. Only [Session defaults](#what-works) can be changed here, on their own page.

- **Each row** says whether it is on, and "Set here" or "From" and the place, a folder for a file. What a nearer setting replaces isn't listed. What is disabled here has a list of its own, at the end. A long list shows its first rows, those set here before the others, and "All 12 skills" leads to the rest, with a search. The last row leads to what comes from above and is only a name here, such as the vault.
- **A tap** opens the text of instructions, a skill, a prompt or an AGENTS.md file in the app's reader (of a skill and a prompt without the front matter, which the row says), and for the others a page: which tools are on, an MCP server's state and tools, a provider's models, a plugin's version. What the phone knows no more of than its name says "on your computer". With `"pages": true` that opens Pi Roam's own page, and every setting's page has a way there.
- **Who has access** is there too, as Pi Roam's own Share says it: people, groups and sessions' agents, each with the role and where it is set, and a line when the place is Private. More than two sessions' agents stand behind one row. Whoever may share the place also sees that invite links are open and until when, by this computer's clock, never the link, its note or who made it.
- **You see what you may see in Pi Roam**, and no more: plugins are for owners.
- **No secrets.** Of an MCP server's address you see the host, of its program the bare name. Keys, headers, variables, what a program is started with, and an error's own words stay on the computer, and a file that holds credentials isn't shown. The text of instructions and of such files comes as it was written, so a key somebody wrote into one shows, as it does to every agent there.
- **An MCP server's page connects to it**, as in Pi Roam: a program starts, and ends once nobody uses it. The list starts none, so it doesn't say which servers can't connect.
- **On another machine** the phone looks only when you ask: if new sessions of a project work there, Settings has a row such as "Skills on Attic", and opening that, or one of its texts, connects to the machine.
- Skills, prompts and AGENTS.md files are those a new session of the project would get. A file you have open is read again when you open it again, or when the list of files changes.

## Links

Once a phone is paired, **Open in Oppi…** stands in Pi Roam on your computer: in the menu of a chat's row in the sidebar and of a thing's, such as a document or a board, and in the command menu (Cmd+K) for the one you have open. It shows a code to scan with the phone's camera and the same as a link to copy. A thing needs app 1.3.0 or newer; a chat opens in older ones too.

The link has no name in it, only which thing on which Pi. It lets nobody in: it opens on your paired devices alone, and only opens. Only you have the command, for every phone paired here acts as you; others who use this Pi don't see it.

The address Pi Roam's own **Copy link** gives opens in the app as well, where it stands in a chat there. The app asks this Pi what it names, and only for an address of this very Pi: the one your phone comes by, or `localhost` and `127.0.0.1` at Pi Roam's own port. A public address you gave Pi Roam itself is not among them. For something that is gone, archived or not yours to see there is one answer, which doesn't say which of these it is.

## Questions from agents

Off until you turn on **Agents' questions** on the page [Oppi](#set-it-up), under Extras.

Pi Roam's agents can ask you a plain question. With this they can also ask one with formatted text, answers that each say why, one they recommend, and files to choose from, up to four questions at a time. You always may write your own answer, or a remark on the one you picked; skip a question; or decline all. The agent then reads exactly what you picked and wrote. Nothing happens by itself after an answer: it is only words for the agent, and stands in the conversation for everyone who can read that.

| Where | What you see |
| --- | --- |
| Pi Roam on your computer | All of it: pictures side by side, large at a press. A tap marks, Send answer sends; Clear my pick takes the mark away and keeps your words |
| The chat in the app | The question's card. An option's picture or file is behind View details. Words you type there replace your picks: to say more about a pick, answer in the Inbox or on your computer |
| The app's Inbox | A short question with its answers: a tap answers, and for 5 seconds you can take it back. If you force-quit the app in those 5 seconds, the answer isn't sent and the question still waits. Without a connection the answer waits for up to 10 minutes; after that the app says that it wasn't sent. Any other question opens on its own page: buttons for a pick of two or three, else every answer in sight with its reason and picture. An older app sends at once, and leads to the chat for pictures and files |

- **Files** are in the folder the agent works in, at most 20 MB each and 50 MB in one card. You see one only while it is, byte for byte, the one the agent asked about; else it says that it changed or is gone. Pick that one, and the answer isn't taken: the card comes again and says why. Another option you can still pick. One exception: a file you open in Pi Roam's own viewer is checked as you press it, and then read again by that viewer. Files that hold credentials are refused. Drawings (SVG) can hold scripts, so they open like a document and are never shown in the card.
- **The text is the agent's.** Pictures from the internet show as links, links that open parts of the app show as plain text, and a link to a website names the site, in its plain spelling (`xn--…`) when it is written with other than the plain letters, which can pass for another site's. Pi Roam's own questions come as the agent wrote them.
- A session can have five such questions open. Each ends after 7 days.
- **Plugin off or removed while one is open:** the agent isn't held up, as it never waits. Nobody can answer or decline the question then, and it isn't in your Inbox. Turn the plugin on again and you can. If you don't, it ends after its 7 days, and Pi Roam tells the agent so.

Every agent in every session gets two more tools for it, and a line in its prompt. A session follows a change of the switch from its next turn. Turned off, agents keep Pi Roam's own questions, and those already asked can still be answered: a session that asked one keeps the tool that reads the answer.

Instead of the switch you can write `"questions": true` or `false` in `oppi.mobile.json`.

## Alerts

Turn on **Alerts on your devices** on the page [Oppi](#set-it-up). They go through Oppi's own push relay, which App Store and TestFlight builds need; a build you sign yourself needs [one you run](https://github.com/duh17/oppi/blob/main/relay/README.md), which you can name there. Then turn on Push Notifications for this Pi in the app (Settings → Servers → this Pi). In the Inbox, under Alerts, each kind has its switch:

| Alert | When | At first |
| --- | --- | --- |
| A request is waiting for me | An agent or a plugin asks something you can answer | On |
| A session of mine fails | Its run stops with an error, after the retries. Yours are those you wrote to and those you made. One that only your agents gave work to sends none: your Inbox lists it | On |
| A session I wrote to answers | Its run ends. Not when it asks you something: that is one alert, not two | Off |

They are as in the last column when you turn on Push Notifications on your first device here. What you choose then holds for you on every device, also for one you pair later or pair again. Nothing changes for somebody who chose before, or had push on, when all of them were off at first.

News of your devices has no switch: see [Pairing another device](#pairing-another-device).

They say what an Oppi server's alerts say:

| What happened | Title | Text |
| --- | --- | --- |
| A question | Question | Its first line |
| An approval | Needs Approval | What it asks for, its first line |
| A sign-in at an MCP server | Sign-in Needed | Waiting for you to sign in. |
| A failure | Session Failed | Stopped with an error. |
| More than three failures at about the same time, as when a provider is out | Sessions Failed | How many |
| An answer | The session's name | Its beginning |

Each but the last two also names the session, or who asks. What stands below a request's first line, as a command does, stays out of the alert, and so does the error of a failure: open the session to read them. The first three are Time Sensitive, so they can break through a Focus, and count in the number on Oppi's icon.

Each comes once, 5 seconds after it happened, unless you answered or read it by then; Pi Roam keeps no mark of a failure you have seen, so a failure comes anyway. A session tells of its requests at most once a minute, and of its failures too: the next waits, and is dropped if you dealt with it meanwhile. A session that fails again without having answered in between is told again after 10 minutes. While a session's subagents work, only an answer to a message of yours is told; the rest waits until they are done. A session's newer question or failure takes the older one's place in Notification Center, and a newer answer the older answer's. While the app is open, a request waits until you leave the app; a chat open on the phone for 40 seconds more counts as read. What couldn't be sent is tried again, after a restart too. An alert you have dealt with elsewhere stays in Notification Center until you open its session in the app.

Before there were two switches, one stood for failures and answers. Where it was on, failures are on now and answers are off.

This Pi seals each alert for one phone; the relay and Apple see that one was sent, when, and to which device, never what it says (`protocol/push/spec.md`). It keeps the phone's registration and what it was told in `oppi.mobile/alerts.json` in the Pi's data folder.

An alert from a project you made Private in Pi Roam says only what kind of thing waits, or that a session failed or answered, without its name.

Without a relay nothing leaves this computer.

Instead of the switch you can name the relay in a file, `oppi.mobile.alerts.json`, beside `oppi.mobile.json`:

```json
{ "relay": "https://push.oppi.chaosdonkey.dev" }
```

### When a session fails

It stands in your Inbox, on the phone and in Pi Roam, until it works again, you open it, or you press Seen. Pi Roam lets only you close such an entry, so this plugin answers "Seen" in your name.

## Notices from agents

An agent can send you a short notice when something happens that you asked to be told of: a nightly check that speaks only when something is wrong, or long work nobody watches. A tap on it opens the chat it came from. Off everywhere at first.

**To turn it on:** in Pi Roam, open the project's Settings, Agent tools, **Oppi Notices**, press Override here and turn on "Send me notices". Do it in Global for every project. It holds for the place and the places in it, so a schedule that lives in the project can use it too. Only who is Admin at a place turns it on or off there. Your phone needs what every alert needs: [Alerts](#alerts) on, and Push Notifications for this Pi in the app. Then tell the agent, or write in the schedule's prompt, when you want one: "Check the backup. If it is older than a day, send me a notice."

- **Whose phone rings:** the phone of the person the chat works for, on each device they paired, and nobody else's. That is whoever wrote what the agent works on. When nobody did, as in a schedule's run, it is who made the chat, and for a schedule that is who decided it last. If it isn't clear, nothing is sent. When two people wrote in the same turn, it works for both: in a chat you share, another person's words that come into your turn can lead to a notice for you. When another session's agent wrote in that turn, you get one only if that session is yours alone, by the same rule as for [your phone, for agents](#your-phone-for-agents); while nobody else uses this Pi, each is. As there, what such an agent wrote in an earlier turn isn't seen. Every phone paired here is the owner's, so a chat that works for somebody else rings nowhere.
- **How many:** one a minute and five an hour from each chat, its subagents counted with it. From all chats together four a minute and 30 in 24 hours, as each run of a schedule is a chat of its own. That leaves room for your other alerts: this Pi sends a device at most 100 a day, of which the last 10 are kept for what waits for you. The count is kept across a restart, and one that couldn't be delivered counts too.
- **Not while you look:** a phone that has the very chat open gets none. If you just put the app away, the notice waits up to 40 seconds for that.
- **What it shows:** the agent's title and text, with the chat's name. From a project you made Private it says only that an agent has something for you, and under a lock in the app the app hides the words, as with every alert. The text goes sealed, as other alerts do, and isn't written to a log. It does stand in the chat, with the call that sent it.
- **To have none:** in the app's Inbox, under Alerts, turn off "An agent sends me a notice". That is for you, in every project.

The tool is `oppi__mobile__notice__send`, with a `title` (80 characters) and a `body` (200). It answers whether the notice was sent, to how many devices, or why not: the chat is open, no phone is paired, it is turned off, there were too many. A notice that fails isn't tried again by itself. A chat's newer notice, or an alert of its answer, takes the place of its notice in Notification Center. Its questions and failures don't.

## Write for the phone

Off until you turn it on, on the page [Oppi](#set-it-up) or in the app under Settings, your server, **Write for the Phone**. It holds for the whole Pi. Both show the text agents get, whole; it can't be changed yet.

With it on, a chat's agent is told what the app can draw as soon as you send that chat a message from the phone: pictures and maps in place, charts, narrow tables, formulas. The chat keeps that text from then on, word for word, also when you go on at the computer and after an update of this plugin. A text that came and went with each message could make the provider read the whole chat anew each time. It is about 230 tokens long.

- **Only chats you write to from the phone.** Any other has the prompt it had without this. Subagents aren't told: one that starts with a copy of such a chat has the text in what it copied, and loses it with its first request. Nor is a scheduled session or another agent's, until you write there from the phone.
- **It asks only for what reads well in both places.** Pi Roam's own page draws Mermaid, tables and formulas as well. A picture or a map in place shows there as its words alone, so agents name the file beside it as they always do. Vega-Lite charts and `[[links]]`, which the app draws, are left out: the page shows them as typed.
- **A picture shows in the app when its file is in the project's folder.** One elsewhere, as in a worktree the chat works in, doesn't, nor does one named by its absolute path.
- **Turned off,** it is gone from each chat's next answer on, and comes back to the same chats with the switch. Each change can make the provider read the chat anew once.

## Your phone, for agents

**Oppi Phone** is one of Pi Roam's agent tools: a place's Settings, under Agent tools. It is off everywhere at first. Turn on "Ask my phone" in Global for every place, or make one with Override here for one place and the places in it. Where it is off, agents' prompts don't mention it. Only who is Admin at a place turns it on or off there. "Agents pick their own tools" is off too: with it on, agents that are Admin at a place can as well.

On the phone, turn on **Phone Tools** (MCP Servers → Phone, on an Oppi server's sidebar; the switch is the phone's, for every server) and keep Oppi open. An agent then calls `oppi__mobile__phone__ask` with an `action`: `calendars`, `events` or `add_event`. Each call shows the app's sheet: what will be read or added, and the session, its project and the model that gets the answer. [Phone tools](https://github.com/duh17/oppi/blob/main/docs/phone-tools.md) has the rest: Always Allow, calendar access, several phones.

- **Only in a session that is yours alone**, and only on your own phones: what the phone answers stays in the chat, for whoever reads there. While nobody else uses this Pi, that is every session. Once others do, only you may be let in, no other session's agent may be among its roles, and none may write to it unasked: Pi Roam's agent to agent tools otherwise let another person's agent write to it and read its answers. For that make the session itself Private. A Private project around it isn't enough: Pi Roam closes a session's inbox by the session's own Private, and shows its name to others' agents all the same. A project's Session defaults can make every new session Private; closing one session's inbox, or disabling Agent to agent for the project, does it too. Another owner of this Pi is let in everywhere, so with two owners the phone answers in no session.
- **Only for what you asked.** When another person's agent wrote into the turn, as a reply to yours may, that turn gets no answer from the phone, nor do its subagents. Write to the session yourself and it does. Three things this doesn't see, where only the phone's sheet guards you, and nothing does under Always Allow: what such an agent wrote in an earlier turn, which is still in the chat; what it told another session of yours, whose agent then writes to this one; and a message its turn sent to a subagent that was busy, when it arrives in a turn you began since.
- **One sheet at a time** for each session: its next call waits. An event is added once, however often the same call arrives.
- **It answers at once when no phone is open.** A scheduled session, or one another agent started, asks the same phones, so it gets an answer only while you have Oppi open. Once others use this Pi, such a session must be made Private by you first: an agent may make a Private one only where it is Admin.
- **Always Allow** on the sheet says "from Local Clients": the app has no name of its own for Pi Roam yet. It covers every session of this Pi where the tool is on, and `oppi mcp phone` on your Oppi servers. One you gave to servers doesn't cover Pi Roam; one you gave to local clients does. Take it back on the app's Phone page.

## Views of MCP servers

Off until you turn on **Views of MCP servers** on the page [Oppi](#set-it-up), under Extras. That is for everybody who uses this Pi. While it is off, this Pi asks no server anything for a view, and keeps nothing of what tools answered.

Some MCP servers come with views: a map, a chart, a form that shows what a tool answered. This plugin and the app are a host of the protocol for them, [MCP Apps](https://github.com/modelcontextprotocol/ext-apps) (`io.modelcontextprotocol/ui`, 2026-01-26). Any tool whose definition names a page (`_meta.ui.resourceUri`) has its view in the chat when an agent calls it, by itself or in a script. The agent does nothing for it and gets what it always got, and the server needs to know nothing of Oppi.

- **Nothing of a server's runs before you say yes.** The app asks once for each server, with the addresses its page wants to reach, and again when they change.
- **Which servers:** those by address, `https`, added in Pi Roam or in an `mcp.json` file, without a sign-in; and `http` on this computer itself, where your settings name it. A server that is a program, or that you signed in to, has no views yet. For why, see [below](#what-pi-roam-would-have-to-pass-on).
- **A page of a server's is a stranger's.** It runs apart from the app and reaches only the addresses it names: 30 at most, none in a private network, and never this Pi. It may ask its own server, through this Pi, for resources, and for tools that are meant for views and say that they only read. That a tool only reads is the server's word.
- **Who may only read a chat** sees its views with what the call was given and answered, but they ask the server nothing: it is asked with this computer's rights.
- **This Pi asks the server for its list of tools** when an agent calls one of them, at most every ten minutes, under the name `oppi`. The page itself is read when its view first comes into sight, before you are asked, and at later showings, so the server can tell when a chat is looked at. It reaches public addresses alone, whatever a name or a redirect leads to.
- **What is kept:** the arguments and the result of each call with a view, at most 1 MB each, as no transcript has them for a script's call; and what a view wants to find again, 64 KB for a person and a call. They are in Pi Roam's database, for who may read the chat, and go with the chat, after 90 days, past 200 calls in a chat, or the oldest first when all chats together have more than 256 MB. An archived chat's views still show, but ask for no tools.
- **One name in two files:** where this computer's `mcp.json` and the project's both name a server, this computer's counts, as in Pi Roam. Two names that agents can't tell apart (`my-maps`, `my_maps`) have no views.

Turned off again, no chat shows a view. What was kept until then stays, for as long as said above, and shows again with the switch. The app follows from its next connection, and views it shows already are answered no more. Instead of the switch you can write `"mcpViews": true` or `false` in `oppi.mobile.json`.

## Project icons

Off until you turn on **Project icons** on the page [Oppi](#set-it-up), under Extras. That is for everybody who uses this Pi.

A project can then have an icon in place of the folder in Pi Roam's sidebar: an emoji, a drawing or a picture. Choose it with **Icon…** in the menu of the project's row; **None** brings the folder back. This works without a paired phone.

- **Who:** whoever may rename the project in Pi Roam. Everybody who is let in to the project sees its icon, nobody else. Agents can't change it.
- **It goes with the project:** through a rename, a move, an archive and a restore. It goes when the project is deleted. It is kept in Pi Roam's database under the project's id, so a backup has it too.
- **Pictures:** PNG, JPEG, WebP or GIF, up to 2 MB. One at a time for each person, two at a time for everybody, and four may wait; one more is refused and can be tried again. What is kept is a new PNG of at most 128 pixels on a side that this Pi drew from it, never the file: of a moving picture its first frame, and no SVG. This uses the image library inside Pi Roam, which its docs don't promise to plugins: if an update takes it away, pictures are refused and everything else goes on.
- **Drawings** are SF Symbols by name, so the app shows Apple's. Pi Roam's page shows a drawing of our own for `quote.bubble`, `checkmark.seal` and `gamecontroller.fill`, Pi Roam's own icon for `terminal`, and the folder for any other.
- **Open or folded:** the folder shows it by its own form, so an icon in its place has a small chevron before it that does. It is part of the same button.
- **On a touch screen** Pi Roam's sidebar shows a chevron where a project's icon would be, so there you see it only at the head of the row's menu.
- **Another plugin** that draws the rows of projects keeps them, also one that is installed while the page is open: then neither the icons nor **Icon…** show in the sidebar. While the icons aren't known yet, or are off, the rows are Pi Roam's own.

Turned off, Pi Roam and the app show folders again. What was chosen is kept and comes back with the switch. The app follows from its next connection. Instead of the switch you can write `{ "off": false }` or `{ "off": true }` in `oppi.mobile.icons.json`, beside `oppi.mobile.json`.

For the app, `capabilities.placeIcons` (`{ "version": 1 }`) says that this Pi has them and that they are on. An app that draws them says so with the word `icon`: among the `draws` of its watch of `oppi.places` and `oppi.place.page`, and as `GET /workspaces?draws=icon`. A place then carries its icon as `icon`, in the shape of Oppi's `IconChoice`, and draws it instead of its `symbol`; without one there is no `icon`. Any other app never gets an `icon`: it would draw one in a page's row as an agent's. It gets the name of an SF Symbol as the place's `symbol`, and for an emoji or a picture what it got before there were icons. Its pages draw nothing for a name its iOS doesn't know, so there it gets only the symbols of its own picker and those with a drawing of ours (`icons/symbols.ts`), and the folder for others; `oppi.places` has every name, for its side menu falls back to the folder by itself. An open app hears `features_changed` when icons are switched on or off.

| Request | Does |
| --- | --- |
| `PUT /workspaces/<id>/icon` with `{ "kind": "emoji", "value": "🌱" }` or `{ "kind": "symbol", "name": "leaf" }` | Sets it. `{ "kind": "default" }` is as `DELETE` |
| `PUT /workspaces/<id>/icon` with a picture's bytes and `Content-Type: image/…` | Draws it anew and sets it |
| `DELETE /workspaces/<id>/icon` | Back to the folder |
| `GET /icon-assets/<assetId>` | The PNG of a picture, for who is let in to a project that has it |

The first three answer `{ "icon": … }`, a picture as `{ "kind": "image", "assetId": "ia_…" }`. A Genmoji goes as a picture; a symbol's `effect` is not kept. Turn a photo upright before you send it: its EXIF rotation is not read, and is gone from what is kept. A wrong icon is 400 with the reason in words, and so is a project the person sees but may not change; one they don't see is 404, as if it weren't there.

### Icons from an Oppi server

Whoever moved from an Oppi server to Pi Roam can give the projects the icons their workspaces have there. Turn on [project icons](#project-icons) first. It is a script from [the repository](https://github.com/duh17/oppi/tree/main/pi-extensions/oppi-roam):

```sh
bun scripts/take-over-icons.ts --pi default --map map.jsonl          # what it would set; changes nothing
bun scripts/take-over-icons.ts --pi default --map map.jsonl --yes    # sets them
bun scripts/take-over-icons.ts --pi default --undo --yes             # takes back those nobody changed since
```

The map has a line of JSON for each moved chat, with its `workspace` in Oppi and its `project` here. A workspace whose chats went into two projects, or of which none was moved, gives no icon until `--pair "<workspace>=<project>"` names its project. The same holds when chats of two workspaces went into one project, even if only one of them has an icon. An icon chosen in Pi Roam always stays, and so does a folder chosen after an earlier run. The script changes only what the owner may change, and only reads Oppi's files. A Genmoji becomes a picture, a moving picture its first image, and a symbol stands still. Pictures need a Mac.

It signs in by the owner's link and out again, also when it fails or is ended with Ctrl-C: then it finishes the icon under way and writes it down. If Pi Roam doesn't confirm the sign-out, it says so and where to end that sign-in. Only a script that is killed outright leaves its sign-in there: end it in Pi Roam under **Your settings**, **Sign-ins**. Run the script again to go on after any of these. An icon that a killed run may have set without writing it down is named for you to look at, and neither the script nor `--undo` touches it.

## What the app shows, and how

`WS /screens/stream` answers these pages, whole at each change: `oppi.places` (the tree), `oppi.place.page` (one place, as rows of Oppi's page vocabulary; `oppi.place` is the same for an app from before it) and `oppi.item` (one thing). The app says what it can draw, and a thing is shown at the first of these that fits:

1. **A file** in the app's reader, when a display names its content. The stream carries its name, size and `rev` (a hash); the content, at most 20 MB, comes from `GET /items/<id>/content`.
2. **A native page** of labelled values, when a display lists them.
3. **Its own Pi Roam page**, with `"pages": true`: alone and [in the app's look](#a-page-in-the-apps-look), in an app that draws it, on iOS 26.2 or newer. An older app says "Update Oppi to open it here."
4. **A line** that says to open it on the computer.

Things are held by their kind's name, never by an imported contract, so a plugin can be installed, change or go while a phone is connected. When a change takes away what a display reads, the thing goes a step down.

Of its settings, a place's page shows only Session defaults itself; all are behind its last row, **Settings** (`<id>/settings`, a section's whole list `<id>/settings/<section>`, one of them `<id>/setting/<thing>`). They are drawn from `inbox/effects.ts`, which has the words of Pi Roam's own kinds, and from the interface a kind implements: Pi Roam's agent tools, model providers and machines. A kind of yours stands there by its name, and with its place. A text there is an item of its own, `<what>.<place>.<key>`, that leads only to what the lists have at that moment. With the text of a file comes the file's `path`: the app reads its links and pictures beside it, as any full path (`GET /workspaces/<id>/named-path`, `GET /files/current`). One in the folder of a skill that these lists have opens, to read, here and in the project's chats; a link out of that folder, a file with credentials and a folder don't (`phone/skill-files.ts`). Pi Roam marks settings only on its web page, so this plugin goes by what they share on the server: one per place, there from the start, applying only below, implementing an interface, or asking agents for a higher role than people. A kind with a display is always content.

In `oppi.places`, `private` says of a place whether it is Private in Pi Roam itself: `false` for one inside such a place that isn't. It is absent for an archived one and for one the person only passes through, and the app then keeps what it was told last. It says who may see a place, and has nothing to do with the app's lock.

**A link's thing.** `capabilities.things` (`{ "version": 1, "origins": […] }`) says that this Pi answers the two requests below, and under which web origins its own addresses may appear. Both answer 404 with the same words for whatever is gone, not the person's to see, or malformed.

| Request | Answers |
| --- | --- |
| `GET /things/<id>` | `{ id, type, home: { session, workspace } }`: its kind in a word, the chat it lives in, and the place of that chat or its own, each null where there is none. No name, so that the app can ask for the lock of the chat or place first |
| `POST /links/resolve` with `{ "url": … }` | `{ link }`: Pi Roam's address (`/w/<path…>` or `/at/w/<place>`, each with or without `/t/<thing>`) as a link of the app. What says only how it shows (`/-/…`, the query, the fragment) is dropped |

**Views of MCP servers' tools.** `capabilities["io.modelcontextprotocol/ui"]` (`{ "version": "2026-01-26", "mimeTypes": […], "viewState": { "maxBytes": 65536 } }`), there only while they are [turned on](#views-of-mcp-servers), says that a tool result in a chat may have `toolResult.apps`: `[{ id, server: { id, name, host }, tool, resourceUri }]`, one for each call with a view; past four in one result the rest are left out. The server's `id` changes with its address. These views are a server's own pages, and not the `views` other plugins put into the app. A result may be sent a second time, when its view is found out later than it. The types are in Oppi's [`mcp-apps.ts`](https://github.com/duh17/oppi/blob/main/server/src/shared/types/mcp-apps.ts).

| Request | Answers |
| --- | --- |
| `GET /sessions/<id>/mcp-apps/<app>` | `{ server, tool, arguments, result, viewState, mayAsk }`: the tool as its server lists it, and the call as it was, but for the result's `_meta`, which Pi Roam drops. `mayAsk` is false for who may only read the chat, and in an archived one |
| `POST /sessions/<id>/mcp-apps/<app>/mcp` with one JSON-RPC request | Its JSON-RPC answer. `resources/read` and `tools/call` go to the view's own server, and come back as it gave them, only that the view's page comes alone in `contents`, and one a server has no more is the tool's page of now, by its own `uri`; `ui/set-view-state` is kept here. Any other method is refused |

A tool is called only when its `visibility` has `app`, as it has when nothing is said, and its `readOnlyHint` is true. A page is refused in words when it is no `text/html;profile=mcp-app`, is larger than 5 MB, or names an address none may reach, frames or a base address. Other answers have 1 MB at most and arguments 64 KB. Each view has 30 requests a minute and two at once, beside its page (10 a minute) and what it keeps (60), and each has 15 seconds. Past that the answer is 429, with a JSON-RPC error. A server gets four requests at once and the next ones wait. These limits may change, both ways.

**What "+" offers in a chat, and a thing sent to one.** `capabilities.chatOffers` (`{ "version": 1 }`) says that this Pi answers these:

| Request | Answers |
| --- | --- |
| `GET /sessions/<id>/offers` | `{ offers: [{ id, title, symbol }] }`: what other plugins [offer there](#offer-something-in-a-chat), for this person. Empty without `"pages": true` |
| `POST /sessions/<id>/offers/<offer>` | `{ link }`: it is found or made, and this link opens it. However often it is tapped, it is one |
| `GET /things/<id>/mention`, with `?session=<chat>` for the chat it is to go to | `{ chip: { title, symbol, type, link } }`. 404 as above, or 400 in words when that chat's agents can't read it: Pi Roam gives agents nothing of its kind, or they have no right to it. Known only with a chat, that or the one it lives in |

A message in the chat's stream (`prompt`, `steer`, `follow_up`) takes `mentions`, at most 20 chips as they were given: `[{ "link": …, "title": … }]`. They go to the agent as Pi Roam's own mentions, after the words: a board with its picture and items, a document with its text. Each is looked up again as the person when the message is sent. If one is gone by then, or the chat's agents can't read it, the command fails in words, nothing is sent, and the app still has the message.

A person's message that mentions a thing has a block `{ "type": "thing", "thing": { title, symbol, type, link, still? } }` for each, after its text and pictures. The text keeps the words `@<title>`, for an app that draws no such block. `still` is an attachment of the chat: the picture the agent got with it. What a person sent from the page of a board, a widget or a document is a card, with the same as `card.thing`.

### What you can rely on

The registries `displays`, `views`, `routes` and `senders` keep working as they are described below, in their version 1, and so does `requireAllowed`, which your routes are given. `askers`, `chat-offers` and `page-parts` may still change, and so may the object `mcp-views`. Every other registry of `oppi.mobile` is this plugin's own and changes without notice.

### Show your plugin's things natively

Contribute to the registry `oppi.mobile.displays`. Your plugin needs neither Oppi's code nor Oppi installed: without it, Pi Roam notes in its log that nobody declares the registry, and everything else works.

```ts
const OppiDisplays = plugin("oppi.mobile").registry<readonly object[], unknown>("displays", { version: 1 });
self.contribute(OppiDisplays, [{ kind: "acme.recipes.recipe", symbol: "book", file: { extension: "md", from: "text" } }]);
```

`from` is a state member, or a method taking `{}` (with `follow`, the state member that changes with it), then fields: `readText.markdown`. It gives text or bytes, within 5 seconds. `extension` is up to 16 lowercase letters and digits. Instead of `file`, `rows: [{ label, from }]` makes a native page. The whole shape is `Display` in `phone/items.ts`.

### A page in the app's look

A thing without a native view shows as its own Pi Roam page: the view alone, without Pi Roam's bar. You do nothing for it. The app draws the thing's name, the way back and a menu of the commands your view handles (`useCommand`). A heading of your page with the same words as the name goes, and what you put in Pi Roam's bar (`TitleBarItem`) stands in a row above the view, as does a lost connection. Whatever is built from Pi Roam's components and tokens follows the app's colors, type, corners, light and dark. In a browser nothing changes.

- **One main button:** put `data-main` on it, in a view or a widget. The app shows it as its own floating button, with the same words, and presses yours. While a sheet is open, it is the button with `data-main` in the sheet, or none. A disabled one stays in the page.
- **Links:** another thing of the same place opens in the same page. A thing from anywhere else, a chat or a project is the app's to open, for you may have locked it there. This holds for every way a page can move, `navigate` and `useLinks` too. The rest of Pi Roam doesn't open there, and the page says so: home, its settings, a modal route (`?modal=`), a file.

**HTML widgets** get a base style: background, text color, type and margins. Any rule of the widget's own beats it. In the dark, a widget that sets a color or a background of its own, or draws with `canvas` or an `svg` that names neither `currentColor` nor these names, keeps the browser's light page. So for a widget that looks right in the app, tell your agent: no colors or fonts of your own, `data-main` on the one main button, and for a card or a line these names, each with a fallback for a browser: `--app-background`, `--app-surface`, `--app-text`, `--app-secondary-text`, `--app-tint`, `--app-on-tint`, `--app-fill`, `--app-separator`, `--app-corner`.

```html
<style>.card { background: var(--app-surface, Canvas); border-radius: var(--app-corner, 12px); padding: 16px }</style>
<div class="card">2 of 6 packed</div>
<button data-main>Ask what is missing</button>
```

### Add to a thing's page in the app

Pi Roam's own views, and other plugins', were made for a desktop. To help one along on the phone, contribute to the registry `oppi.mobile.page-parts` from your `web.tsx`: a component, a stylesheet and what the page shows already, for the page of one kind of thing. They are there while such a thing shows in the app's page and nowhere else, never in a browser.

```tsx
const PageParts = plugin("oppi.mobile").registry<readonly object[], unknown>("page-parts", { version: 1 });
self.contribute(PageParts, [{ kind: "acme.recipes.recipe", component: Knife, style: "[data-recipe] button { min-block-size: 44px }" }]);

function Knife({ workspace, thing, pencilOnly, onPencil, run }) {
  useEffect(() => onPencil((gesture) => void (gesture === "doubleTap" && run("acme.recipes.next-step"))), [onPencil, run]);
  return null;
}
```

- `component` is drawn above the thing's view, and may draw nothing. A command it handles (`useCommand`) stands in the app's menu; declared with `destructive: true`, which Pi Roam itself passes over, it is red there. That holds for the commands of your own views too. If it throws, it goes and the thing stays.
- `pencilOnly` is `true` when only the pen is to draw, as the person has it in iOS, `false` when a finger does too, and undefined until the app says.
- `onPencil` tells you `doubleTap`, `squeeze` and `twoFingerTap`, which iOS gives the app alone, and answers a function that ends it. Nothing happens at one unless a part does it.
- `run` runs a command of the thing's view by its id, and answers false when the view has none such now.
- `shown`, beside `component` and `style`, is a list of command ids the page has a control for in sight. The app's menu leaves them out, so nothing stands there twice. `run` still runs them.

### Offer something in a chat

In a chat, the app's "+" lists what plugins contribute to the registry `oppi.mobile.chat-offers`, from `server.ts`. A tap opens your thing in the app, as [its own page](#a-page-in-the-apps-look), so without `"pages": true` nothing is offered.

```ts
const ChatOffers = plugin("oppi.mobile").registry<readonly object[], unknown>("chat-offers", { version: 1 });
self.contribute(ChatOffers, [{ id: "acme.recipes.shopping", title: "Shopping List", symbol: "cart", kind: "acme.recipes.list", open: async (session, ctx) => ({ thing: await listOf(session, ctx) }) }]);
```

`open` finds your thing in chat `session` or makes it there, with a `ctx` that acts as the phone's person, and answers its id within 15 seconds. It is called once at a time for a chat, so look for the thing before you make one, and wait until Pi Roam lists it. The words of what it throws show in the app. `kind` is the kind of what it opens: who may neither make one in the chat nor see one there isn't offered it. `id` is lowercase and your plugin's own; `symbol` is an SF Symbol.

[oppi-canvas](https://github.com/duh17/oppi/tree/main/pi-extensions/oppi-canvas) uses both registries, and nothing else of this plugin.

### Add a view to the app

Describe a page once and say where it can be opened: contribute to the registry `oppi.mobile.views`. The app draws it with its own parts, and knows no plugin. As above, yours needs neither Oppi's code nor Oppi installed. One view in all five places:

```ts
const Views = plugin("oppi.mobile").registry<object, unknown>("views", { version: 1 });
self.contribute(Views, {
  id: "acme.recipes.cooked",
  title: "Recipes",
  icon: "calendar",
  places: ["chat.menu", "chat.pill", "sidebar", "project", "settings"],
  // `session` in a chat, `project` on a project's page, neither in the sidebar and the settings.
  page: async ({ session, project, page }, tell, ctx) => {
    if (page !== "list") return;
    for await (const recipes of recipesOf(session ?? project, ctx))
      tell({ title: "Recipes", sections: [{ id: "all", rows: recipes.map(({ id, name }) => ({ kind: "item", id, title: name, link: `oppi://thing/${id}` })) }] });
  },
  live: async ({ session }, tell, ctx) => {
    for await (const recipes of recipesOf(session, ctx)) tell(recipes.length ? { count: recipes.length, text: "recipes" } : null);
  },
});
```

| Place | In the app | About |
| --- | --- | --- |
| `chat.menu` | A row in the … menu of every chat, after Files, Git and Outline | `session`, and `conversation` in a subagent's chat |
| `chat.pill` | A pill above the message field, as Subagents has, with what `live` tells. Without anything to tell there is none | The same |
| `sidebar` | A row beside Inbox, Agents and Schedules, with what `live` tells | Nothing |
| `project` | A row on the page of every project, and of Global | `project` |
| `settings` | A row in the app's settings of this Pi | Nothing |

If you know Pi Roam's own page: `chat.menu` is like its `sidePart`, `chat.pill` like `composerPart`, `sidebar` like `CodingRailSections` and `settings` like `PiSettings`. These are Pi Roam's names, and no part of this promise.

A view that names both `chat.menu` and `chat.pill` stands in both. On an iPad a view opens beside the chat where there is room, on an iPhone over it.

| Field | What |
| --- | --- |
| `id` | Your plugin's name as in `plugin.json`, or one that begins with it and a dot. `oppi` and `oppi.…` are this plugin's and the app's own |
| `title` | One line, at most 40 characters, none of them hidden |
| `icon` | One of the names in Oppi's [`extension-surface-icons.ts`](https://github.com/duh17/oppi/blob/main/server/src/shared/extension-surface-icons.ts). A chat draws its icons itself, so on a pill these have one of their own and any other shows a wrench: `arrow.triangle.2.circlepath`, `bell`, `calendar`, `checkmark`, `checkmark.circle.fill`, `circle.fill`, `clock`, `doc.text`, `exclamationmark.triangle.fill`, `folder`, `globe`, `list.bullet`, `magnifyingglass`, `pencil`, `person.2`, `photo`, `terminal`, `tray`, `xmark.circle.fill` |
| `places` | Where it stands. One this Pi doesn't know is left out |
| `order` | A number: the smallest stands first. 100 without it, and then by `id`. In the sidebar the app's own have 0 to 62 |
| `size` | How wide it opens beside a chat: `narrow`, `regular` (without it) or `wide` |
| `page` | Tells a page, now and whenever it is another |
| `live` | For `chat.pill` and `sidebar`: tells `{ count, text, tone }`, now and whenever it is another, each as you like, or null for nothing. `text` is one line of at most 40 characters, `tone` is `secondary`, `accent`, `success`, `warning` or `danger`. In the sidebar a `count` stands alone at the end of the row, and VoiceOver reads both; words without one stand under the title |
| `isFor` | Whether this person has the view at all |

Contribute an array for up to eight views, and another value when they change: open apps follow, and an open page goes on as long as its own object is still among them. A wrong view is left out, the others stay, and Pi Roam says what is wrong with it.

**Who sees it.** `ctx` acts as the person whose phone it is: read with it, and you show nobody more than Pi Roam does. In a chat a view is there only for those who may read the chat, on a project's page only for those who are let in there, and both end when that does. In the sidebar and the settings it is there for everybody with a phone paired to this Pi. To hide it from somebody, in every place, answer false in `isFor`: `isFor: async (ctx) => (await mayCook(ctx))`. It is asked when an app reads what there is, and before a page or `live` runs. Answer quickly: nobody waits long, and until you answer the view isn't there. A page and `live` wait for your answer. One is kept for half a minute, and then stands until the next one comes, which open apps are told of; while a page or `live` runs you are asked again each half minute, and a no ends it. An error, or no answer within ten seconds, is a no for five minutes.

**Locks.** Behind the lock of a chat or project in the app, its view goes whole. A page in the sidebar or the settings belongs to none: there a row is held only by the lock of what its `link` opens, or of what its `home` names (`{ session, workspace }`, with a project's id as `workspace`). So give each row that tells of a chat or project one of these. What `live` tells in the sidebar is never held: put no words of a chat there.

**A page** is data in Oppi's page vocabulary: [Views](https://github.com/duh17/oppi/blob/main/docs/extensions/views.md) describes it, and `ScreenPage` in [`screens.ts`](https://github.com/duh17/oppi/blob/main/server/src/shared/types/screens.ts) has all of it. At most 200 rows in a section and 64 KB in all; for more, `more` on a section names the page the next rows are on. In a `tiles` section a link may lead to a thing, a message (`oppi://session/<id>?at=<entry>`) or a file of a chat (`oppi://file?session=<id>&path=…`). Files are read as ever: one outside the chat's folder opens only when [a message names it](#paths-in-messages).

- **Nothing runs that nobody sees.** `page` runs only while somebody has the page open, `live` only while a phone shows that chat or the sidebar, each once for each phone. `ctx` ends when the person leaves, when they may not read the chat or project any more, and when you contribute another object for the view. One that never changes may return after it told.
- **`page`** is `list` at first, then what your own pages name. Return without telling anything for one you don't have. `draws` has what the app draws besides what every app does, such as `cards`.
- **What the app couldn't draw isn't sent.** The page before it stays, and the log says why. When you throw, the page also stays, and yours is run again after 2 seconds, later each time. With no page yet, the app says that it can't be shown.
- Tell as often as you like: an app gets four pages a second at most, and one `live` a second, and always the last.
- **When `live` returns or throws,** what it told last stays. After an error it is run again, after 2 seconds, later each time.

**What a page may hold in version 1.** The kinds and fields named here, and nothing else. The rest is left out of the page, and Pi Roam's log tells you of each once.

| Part | Fields |
| --- | --- |
| Page | `title`, `note`, `noteCount`, `state`, `search`, `switcher`, `bar`, `sections` |
| Section | `id`, `header`, `footer`, `rows`, `collapsed`, `more`, `layout`, `card`, `menu` |
| Every row | `kind`, `id`, `fallback` |
| `item` | `title`, `titleFromLink`, `gone`, `subtitle`, `symbol`, `status`, `state`, `from`, `at`, `since`, `progress`, `detail`, `menu`, `home`, `artifacts`, and one of `push`, `link`, `url`, `place` (with `placeItem`) |
| `value`, `text` | `label`, `value`, `mono`; `text`, `style`, `mono`, `tone`, `selectable` |
| `button` | `title`, `as`, `symbol`, `disabled`, and `url`, without which there is none |
| `markdown` | `markdown` |
| `counts` | `counts`, `closed` |

A `link` opens a chat, a thing, a file, a folder, a project's sessions or Git, a web page or a view: `oppi://session`, `sessions`, `thread`, `thing`, `file`, `files`, `git`, `browser` and `panel`. Bar and menu entries lead to pages (`push`, `present`). Markdown, at most 64 KB a row, is words: a link in it does what one in a chat does, and the app asks before it pairs. So a page opens things and changes nothing: no actions, swipes, switches, fields or forms, no pairing and no request to answer, and no file by its path on the computer alone (`file`, `oppi://file?host=1`, a preview without `session`). An archived chat has no views: its page says so, and that a restore brings them.

### Give the app's screens your plugin's data

Where the app has a screen of its own for what your plugin does, serve that screen's requests: contribute to the registry `oppi.mobile.routes`. As above, your plugin needs neither Oppi's code nor Oppi installed.

```ts
const PhoneRoutes = plugin("oppi.mobile").registry<object, unknown>("routes", { version: 1 });
self.contribute(PhoneRoutes, {
  feature: "schedules",
  routes: {
    "GET /schedules": async (request, ctx) => ({ schedules: await schedulesOf(ctx) }),
    "PATCH /schedules/:id": async ({ params, json }, ctx) => change(params.id, await json(), ctx),
  },
});
```

`feature` names the part of the app to show while your routes under `/<feature>` are there: `schedules`, or `agents`, which the app then lists, shows and starts, and changes [if you serve that](#saved-agents) (`ReadOnlyAgentsCapability` in Oppi's `server/src/shared/types/capabilities.ts` has the routes). A handler gets `method`, `path`, `params`, `query`, `json()` (at most 1 MiB) and `bytes(max)`, the body as it came (at most 2 MiB), never the phone's access, and a `ctx` that acts as the phone's person and ends when the phone hangs up. It has 15 seconds. It answers plain JSON and nothing else (leave a field out rather than `undefined`, send a date as a number or text): `undefined` as the whole answer is "Not found", and the words of what it throws are shown in the app.

If a request makes a new session send the person's words to a model, call `requireAllowed(sharing, { place, model })` first, before you make anything. `sharing` is the field of that name in the body, `place` the project's id, and `model` a `ModelChoice`. It refuses when the person hasn't allowed that provider, at the address Pi Roam would use now, or may not start a session there. Let what it throws through as it is: the app then asks the person and sends the same request again. An app older than 1.3.0 sends no `sharing`: it is told to update.

Methods are GET, POST, PUT, PATCH and DELETE. The steps of a path are lowercase letters, digits and dashes, or a parameter, which can't be the first. Paths that begin with one of Oppi's own first steps, such as `/sessions` or `/workspaces`, are refused; `OURS` in `phone/routes.ts` lists them. When two plugins give the same route, it goes to the one whose `feature` is the path's first step, else to the first by plugin name. Pi Roam reports each route that is refused, and the others stay.

### Say what is left of the model limits

The app shows the usage limits of model providers on its Providers page and in its model picker. The numbers come from one plugin, which may be yours. The two names below belong to the contract, not to your plugin, which has a name of its own:

```ts
const usage = plugin("oppi.usage");
const Reporters = usage.registry<readonly unknown[], unknown>("reporters", { version: 1 });
const PhoneUsage = usage.remote("phone", {
  version: 1,
  params: {},
  hostAddress: () => Server(),
  admission: obj({}),
  methods: { read: method(obj({}), obj({ providers: arr(map(unknown())), fetchedAt: int() })) },
});

export default defineFacet((host) => {
  host.serve(Reporters, { compose: () => ({}) });
  host.serve(PhoneUsage, (_params, principal) => ({ read: async () => ({ providers: await limitsFor(principal), fetchedAt: Date.now() }) }), {
    admit: (_params, principal) => constant(principal.kind === "person" ? allow({}) : deny("limits: for people only")),
  });
});
```

Declare both to the letter: Pi Roam doesn't connect a contract that differs in anything. By the registry Oppi knows that such a plugin runs, so serve it even if it stays empty. Only one plugin can serve them: Pi Roam refuses a second.

`read` is called as the phone's person, and Oppi checks nothing more: answer only the providers they may manage. It has 15 seconds. Each of `providers` is plain JSON, and one without a field marked "always" makes the app drop the whole answer:

| Field | What |
|---|---|
| `providerId` | Always. The id of the provider's thing. Only a provider in Global shows; Oppi leaves out any other |
| `displayName`, `authenticated`, `fetchedAt` | Always. Its name, `true`, and when you read it, in milliseconds since 1970 |
| `windows` | Always, and may be empty. The limits: `key`, `title` ("Weekly"), `shortLabel` ("7d"), `usedPercent`, `remainingPercent` and `includeWeekdayInReset` always; `resetAt` (seconds since 1970) and `limitWindowSeconds`, whole numbers or `null` |
| `prepaidBalanceCents` | Money left, in US cents, a whole number |
| `note`, `error` | One line for the person: why there is no number, or that reading failed |

A window may also have `pacing`; its fields are `ProviderQuotaPacing` in Oppi's `server/src/shared/provider-quota/reading.ts`. A whole plugin that does this is in `test/plugins/limits`.

### Link to your plugin's things

`oppi://thing/<id>?server=<fingerprint>` opens thing `<id>` in the app, 1.3.0 or newer, wherever it lives now. `oppi://session/<id>?server=<fingerprint>` opens a chat, and `oppi://sessions?workspace=<id>&server=<fingerprint>` a project. The fingerprint is `identity.fingerprint` of `/server/info` (`sha256:…`, written as it is). Leave `server` out in what the app reads from this Pi, as in a page or a message: it then means this one. Put it in where the link leaves the app. You need no link of your own for the desktop: **Open in Oppi…** is there for every kind of thing.

### Name who your plugin's messages are from

A message your plugin sends into a chat shows in the app with the name it was sent under. The model reads that name too. To show another one to people alone, contribute to the registry `oppi.mobile.senders`. As above, your plugin needs neither Oppi's code nor Oppi installed.

```ts
const PhoneSenders = plugin("oppi.mobile").registry<object, unknown>("senders", { version: 1 });
self.contribute(PhoneSenders, {
  names: async ({ session, messages }, ctx) => Object.fromEntries((await reportsIn(session, messages, ctx)).map(({ id, title }) => [id, { name: title, symbol: "chart.bar" }])),
});
```

You are asked once for all of your plugin's messages when somebody opens a chat, and again for those that come later: `messages` has each one's `id` and its `text` as you sent it, never another plugin's. Pi Roam keeps no request id with a message, so tell yours apart by the session and the text. `ctx` acts as the person who reads, so answer only what they may see. The answer has a `name` by a message's `id`, and a `symbol`, the name of an SF Symbol, if you like. Leave a message out, and it keeps the name it was sent under.

Nothing else is taken from the answer, and a name is cut to one line of at most 80 characters. The plugin's title stands below it, as Pi Roam knows it, so no name passes for a person's. A name with characters nobody would see isn't taken. The chat never waits: it opens with the stored names and corrects them when you answer, within 5 seconds; the outline waits 0.3. Names aren't kept: a chat asks again each time it is opened.

A small plugin to copy that does both, a thing shown natively and a message with a name: [example-recipes](https://github.com/duh17/oppi/tree/main/pi-extensions/example-recipes).

### Say who asks

Pi Roam tells a reader of a plugin's request only that "a plugin" asks. To stand in the phone's Inbox and alerts by your own name, contribute to the registry `oppi.mobile.askers`:

```ts
const Askers = plugin("oppi.mobile").registry<object, unknown>("askers", { version: 1 });
self.contribute(Askers, { title: "Recipes", symbol: "book", asked: (request: string) => mine.has(request) });
```

`symbol` is one of the names in Oppi's `extension-surface-icons.ts`. `asked` gets a request's id, the one `raiseAsServer` gave you, and answers at once, from memory. Instead of `true` it may say more: `{ state: "failed", main: "Run again", mainSymbol: "arrow.clockwise" }`, how it stands (`failed`, `waiting` or `done`) and which choice, word for word, is the main button. Name no `main` where a yes is consent.

A question with choices may also give its `parts`. An app that draws cards then shows facts as rows and words that aren't yours in a card of their own, plain, never as Markdown, and folded when they are long. The buttons stand below. Any other app, and Pi Roam's own page, show the question's text:

```ts
{ parts: {
  headline: "Change the recipe “Pear cake”?",
  notes: ["Nothing changes without your yes."],
  facts: [{ label: "Oven", value: "180 °C", was: "200 °C" }, { label: "Serves", value: "8", same: true }],
  verbatim: [{ label: "The new steps, written by the agent", lines: ["Peel the pears.", "", "Bake for an hour."] }],
} }
```

All four fields have to be there, `notes`, `facts` and `verbatim` also when they are empty. `was` is how it is now, and `same` marks what stays as it is. `from` beside `lines`, a line's number from 1, says where a long text is to begin while it is folded, such as at the first line that changes; the page says so, and unfolds to all of it. The question has to begin with the headline and have each of these words and lines in it, so that no device shows another question than the rest: otherwise its text shows. Give all it says: what `parts` leave out, that page doesn't show.

If an answer makes you start a session, say so with `starts`, or it sends the person's words to a model they never allowed:

```ts
starts: async (request: string, answer: string, ctx) => (answer === "Run again" ? { place, model: { provider, model } } : undefined),
```

It is asked for every answer given on the phone to a plugin's request, right before you get it. `answer` is the choice, word for word, or what was typed. `place` is the project's id and `model` as in a `ModelChoice`. Start with that very model: only it was checked. If the person hasn't allowed its provider yet, the app asks them first and sends the answer again after a yes; until then you get none. Return `undefined` when the answer starts nothing, and for a request that isn't yours. If you throw, the answer isn't given and your words are shown. An app from before this check sends its answer unchecked.

### Saved agents

The app asks for the list with `GET /agents?draws=readOnlyAgents`. An app from before it could start these agents says nothing there and gets an empty list; your plugin isn't asked.

If a person may make and change agents in the app, serve `GET /agents/options`, `POST /agents`, `PATCH /agents/:id` and `DELETE /agents/:id` as well, and `PUT` and `DELETE /agents/:id/icon` for their pictures. `/server/info` then has `capabilities.agentEditor` (`AgentEditorCapability` in `capabilities.ts` has the shapes), and the app offers **+**, **Edit** and **Put Away**. Say in `mayMake`, `mayEdit` and `mayPutAway` what this person may do, and check it again in each route. When somebody else changed an agent first, throw an error with `code: "AGENT_VERSION_CONFLICT"` and words that say who: the app keeps what was typed and asks.

A plugin with saved agents also says which of the sessions the phone lists each one works in, and gives their pictures: contribute to the registry `oppi.mobile.agents`.

```ts
const PhoneAgents = plugin("oppi.mobile").registry<object, unknown>("agents", { version: 1 });
self.contribute(PhoneAgents, {
  sessions: async (sessions, ctx) => ({ [sessions[0]]: { agent: "gardener", icon: { kind: "image", assetId } } }),
  picture: async (assetId, ctx) => bytes,
});
```

`sessions` gets all of a list at once, as the phone's person, and has 3 seconds: the list doesn't wait, and its rows are corrected when you answer. Leave out what that person may not see. `agent` is the id under `/agents`, `icon` an emoji, a symbol or a picture. A picture is a WebP or PNG of at most 2 MB, named `ia_` and the SHA-256 of its bytes in base64url; `picture` has 5 seconds, and answers `undefined` for one that isn't there or isn't theirs. Contribute another value when names or pictures change: the app is told anew.

### Read a person's chats

The object `oppi.mobile.chats` finds, lists and reads chats, archived ones too, for a plugin on Pi Roam's server. It may still change until a plugin of ours has used it for a while. After that version 1 never changes: anything new comes as a version 2, which serves version 1 as well. Declare it again by name, as `contract.ts` has it, to the letter: Pi Roam doesn't serve one that differs, not even by an optional field. Your plugin needs neither Oppi's code nor Oppi installed. Without it nobody serves the object, so hold it with a `readyTimeout`.

```ts
const Chats = plugin("oppi.mobile").remote("chats", { version: 1, /* the rest of `Chats` in contract.ts */ });
const { found } = await host.root(async (ctx) => {
  const chats = await ctx.get(Chats, {}, { readyTimeout: 3_000 });
  const open = await chats.list({ limit: 1_000 }, ctx);
  return chats.search({ words: "wheat paste", chats: open.map(({ id }) => id) }, ctx);
}, ctx, { principal });
```

- **It answers a person alone**, with what they may read at that moment: Pi Roam is asked before the read and again after it. A chat that isn't there and one they may not read are refused in the same words. Archived chats come only to an owner of the Pi, as on the phone; anybody else gets the open ones, and nothing says that there are others.
- `list`: by when a chat was last active, the newest first; `since` and `before` go by the same time. Only what the person may read is in it, not what they merely have a role at. A thousand at most: go on with the last one's `at` as `before`. Two can have the same.
- `search`: in the `chats` you name and nowhere else. Naming one gives no right to it: those the person may not read are left out. Whole words, a phrase in quotes, `OR`. Chats with the words in their name come first, then by what was said, each by its newest message that has the words, the newest first. **What a search finds, how many and in which order goes by those chats alone**, with no score, as that would count the words of all others. So hold chats back before you ask, not from the answer: what is missing there tells what they say. The time a search takes does go by all chats. `said` is false when what was said couldn't be searched, as after an update of Pi Roam that this plugin doesn't know, or not within five seconds: then only names were. So it too can tell, very roughly, how much all chats have of the words.
- `read`: the last messages, those `around` a `message` that a search gave, or on from a `cursor`. Both are to be passed back as they came, for that chat only. When the chat was changed in between, by a restore of a backup for one, `read` says to read it again, and never gives another text.
- **`private` says what is set on the chat itself.** `unknown` is one that something else closes to agents, such as an Agent to agent of its own, or of which this can't be read: treat it as private, or ask Pi Roam about an open one. Whether a place above it is closed, ask Pi Roam. Nothing else is held back for an agent: what a person may read isn't always meant for an agent of theirs, and that is yours to decide.
- **The text is as it was stored.** With `tools` that has what tools gave, which can hold secrets. If you pass it to a model, it goes to that model's provider.
- **Bounds:** one call of a person's at a time, whoever calls. Half a minute, twelve words, 10,000 chats to look in, 100 found, 100 messages and some 60,000 characters at most. The files are read in a process of its own, apart from the phone's, which is ended when it takes too long or your caller is gone. No session is woken.

### Show the views of MCP servers elsewhere

The object `oppi.mobile.mcp-views` gives a chat's [views of MCP servers](#views-of-mcp-servers) to another plugin's page or server code, for a person who may read the chat: `views`, live, each with the id of its call, and none while the owner has them [turned off](#views-of-mcp-servers); `open`, what a view starts from; and `ask`, for one JSON-RPC request of a view, with the same answers and bounds as the app's. It may still change. Declare it again as `McpViews` in `contract.ts`, to the letter. Ask your person before a page runs, by its server and the addresses it wants, and run it in a sandbox of its own.

### Pi Roam contracts it imports

They are bundled when the plugin builds, so test it against each Pi Roam update. No kind of thing a place holds is among them. Forty objects:

- Lists: `RolePlaces`, `SelectionList`, `ArchivedList`, `ArchivedPlace`, `ThingsList`, `ManagedThingsList`, `TargetNames`, `ShareList`, `InviteLinks`, and `ControlPlugins` for the plugins.
- The Inbox and what is read: `RequestInbox`, `Request`, `MyMarks`.
- Places and sessions: `Workspace`, `Locate`, `AgentKind`, `SessionDefaultsKind`, `AgentConversation`, `ConversationChoice`, `SessionModels`, `SessionSearch`, `SessionAccess`, and `SessionInbox` of its agent to agent plugin, which Pi Roam doesn't export: should it change, the phone answers only while nobody else uses this Pi.
- A failed session: `SessionHere`.
- Files, and a new project's folder: `Machines`, `Files`, `FolderListing`, `OneThing`.
- Signing in: `People`, `AllPeople`, `SignIns`, `Me`. For a device that waits or was paired, `Things` and `RequestOutcomeOf`.
- What a person writes with: `Mentions`, `TemplatesKind`, and `TemplatesList`. Pi Roam doesn't export that one, nor `SkillsList` and `AgentsFilesList`: `phone/found.ts` declares them again, to the letter, in version 1 (Pi Roam 1.10 and 1.11) and 2 (1.12), and takes the one that is served, so compare them at each update (`test/composer.test.ts` and `test/project-settings.test.ts` notice).

For [a thing's page](#a-page-in-the-apps-look), the page's `TitleBarView`, `TargetCommands` and command registry, the names of its theme (`page/page.css`), the way its router reads an address (`page/where.ts`), the marks on its command menu's rows (`page/guard.ts`, `page/page.css`), and one message of its HTML widgets plugin, `run` to a widget's frame. No contract has the last three: `test/thing-page.test.ts` notices when one changes.

For the page Oppi, `PiSettings`, an app no list offers, and `QrCode` of Pi Roam's things plugin. For **Open in Oppi…**, the page's registry `CodingRailActions`, a command, a modal route, and `~thing/<id>`, by which the Coding app's address names a thing open beside its chat; no contract has that, and without it the command would open the chat. For project icons, also the page's registry `CodingRailRows`, a modal route for the picker, and the components `SheetFrame`, `NotAvailable` and `ErrorLine`.

Where a message goes is the `baseUrl` of `SessionModels`' definition of its model, unless a sign-in names another: `authorize` of the provider's kind says so. Of pi-ai's own providers only GitHub Copilot's does, which `phone/sharing.ts` names and `test/sharing.test.ts` checks, and Azure's settings. A provider with settings answers it only for a model and its revision, which a session's worker reads from `WorkerDefinitions`. Pi Roam doesn't export that either: `phone/sharing.ts` declares it again, to the letter, and the same test notices.

And nine server registries: `PageHeadScripts`, `ThingKinds`, `Selections`, `Http`, `Authenticators`, `ConfigFiles`, `ServerCommands`, `ServerRuntime`, `MachineConnections`; in a session's worker `MentionExpanders`, for the mention that marks comments. For questions, `SessionRequests`, `HarnessPlugins`, by which Write for the phone comes into the prompt too, and `raiseAsAgents` in a session's worker. Git runs on the machine `MachineConnections` reaches, after `placeReachNow` says the person may. Beside these, sessions' workspace kind and row summary (`SessionWorkspace`, `SessionSummary`), its read mark (`ReadAt`), the kinds of a project and a computer (`Project`, `Machine`, `ThisDevice`), the request type `Question`, and helpers for mentions, default models and agent tools (`toolSwitches` and its like). Pins go by two names of Pi Roam's Coding app that no contract has: its mark `pi.coding.pinned` and its Selection `pi.coding.pinned-sessions`.

Pi Roam's two request types that give an agent more, `pi.things.thing` and `pi.things.elevation`, go by name and by a closed copy of their form (`inbox/grants.ts`), and the kinds an agent can ask for by name and by their fields (`inbox/effects.ts`): once Pi Roam changes one, the phone sends it to the computer, and lists it by its name alone.

For [views of MCP servers](#views-of-mcp-servers), `McpServerKind`, `OneThing` with `ThisDevice`, and in a session's worker `HarnessPlugins` with Durable's hook `afterTool` and `HeldThings`. No contract has the switches of the `mcp.json` files (the kind `pi.mcp.files`, whose `machineFile` and `projectFile` are read by name), nor how a server's name becomes its tools' (`mcp-apps/worker.ts`, `mcp-apps/server.ts`): `test/mcp-apps.test.ts` notices.

### What Pi Roam would have to pass on

The plugin has an MCP client of its own (`mcp-apps/client.ts`) for one reason: Pi Roam has the connection to each server, with its sign-in, but lets other plugins have only a part of what it says. Four things would let that client go, and then servers with a sign-in and those that are programs would have views too: a tool's `_meta` and `annotations` beside its name and schemas (`McpTool`, and the tool in a session's worker); the `_meta` of a tool's result (`answerOf` drops it); `resources/read` on a connected server, for whoever may call its tools, beside `call`; and the client capability `io.modelcontextprotocol/ui`, by which a server knows that its views are shown. All of it for the servers of `mcp.json` files as well, whose connections live in the session's worker.

## Reach it from a phone

The page [Oppi](#set-it-up) finds out what is missing and says it, checks that the address leads to this Pi, and saves it when you are setting it up. This is what stands behind it, and the way by hand.

Phones come in by a gate of the plugin's own: port 8798 on this computer's loopback address, open once an address is saved. While another program has that port, the page says so, and the gate tries it again every few seconds: phones know this one. It passes requests to this plugin, and to Pi Roam's own pages only for a phone that opened one. The app needs an HTTPS address that leads there. With Tailscale:

```sh
tailscale serve --bg --https=8443 http://127.0.0.1:8798
```

Never point the address at Pi Roam's own port, not even at `/x/oppi.mobile` there: a path with `..` climbs out of such a mapping to Pi Roam's sign-in page. Configure the HTTPS front to strip/set `X-Forwarded-For` (`tailscale serve` does this automatically) so per-address pairing limits see the real client address. While the page checks an address that isn't saved yet, the gate opens for that check alone, for some seconds each time, and closes at once when you leave the page. The check asks the address a question only this Pi can answer. The page runs two read-only Tailscale commands while it looks, `tailscale status` and `tailscale serve status`, and never changes anything there.

Paired phones keep the address they were paired with. It works for as long as it leads here, also after you saved another.

By hand, instead of the page, write `oppi.mobile.json` in the Pi's config folder (`pi-roam paths` says where); `port` moves the gate:

```json
{ "url": "https://my-mac.example.ts.net:8443" }
```

`"questions": false` takes [their question tools](#questions-from-agents) from agents. `"pages": true` also shows a thing's [own Pi Roam page](#pi-roams-own-pages-in-the-app) inside the app where nothing native fits; without it such a thing opens on the computer only. `tlsCertFingerprint` pins a self-signed certificate.

### Without a browser

For a computer whose Pi Roam nobody opens in a browser: the server command `oppi-pair`, asked over the data folder's private socket, answers the same invite as the page's code. The newest of either is the one that counts, and a restart ends it too. Agents don't use it: they [open the card](#ask-an-agent).

## Develop

In a checkout of [the repository](https://github.com/duh17/oppi/tree/main/pi-extensions/oppi-roam), not in the installed package:

```sh
npm install                  # Pi Roam and Node's types; the build and types also use ../../server's packages
npm run check                # build, types, tests
bun scripts/dev-roam.ts      # an isolated Pi Roam with a fake model; writes an invite to /tmp/oppi-roam-dev
bun scripts/dev-client.ts    # a scripted phone: pairing, places and documents, plugins that change, chat, Pi Roam's pages, unpairing
bun scripts/dev-inbox.ts     # another: the Inbox, and alerts to a stand-in relay, through an update and a restart
bun scripts/dev-pairing.ts   # two: a second device waits for a yes, and the first hears of it; needs a Pi without phones
```

`scripts/dev-setup.ts` shows every state of the page Oppi as a picture, with a made-up Tailscale; its head says how to run it.

All of them read `OPPI_ROAM_DEV_DIR`, `OPPI_ROAM_DEV_PORTS` and `OPPI_ROAM_DEV_RELEASE` (`scripts/dev-roam.ts` says what they are), so copies can run side by side.

Run `npm run build` after changing server code that `core/entry.ts` takes.

### A Pi you work with

It should not run this folder, where work goes on. `scripts/live-copy.ts` gives it a copy built from a commit, which was tried on a Pi Roam of its own first:

```sh
bun scripts/live-copy.ts make main --root <folder>   # build and try; touches no Pi
bun scripts/live-copy.ts use <sha> --root <folder>   # put it to use; goes back by itself when it doesn't look right
bun scripts/live-copy.ts back                        # the version before
bun scripts/live-copy.ts status
```

The Pi has to load the plugin by a link in its own plugin folder. One added with `plugin install` is known by its real folder, which a changed link doesn't reach: `use` refuses then and prints the lines that move it, once. It also refuses while a session works. It can't see a worker part that is built but fails as it starts, which `make` does.
