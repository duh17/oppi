# Oppi for Pi Roam: reference

Everything the plugin `oppi-roam` does, for the owner of the Pi: how each part behaves, its limits, and what it keeps out and what not. Start with the [README](../README.md); for your own plugin, see [Your plugin in the Oppi app](plugins.md).

- **Set up:** [Set it up](#set-it-up) · [What it changes](#what-it-changes-in-pi-roam) · [What stays](#what-stays-after-removing-it) · [Settings files](#settings) · [Reach it from a phone](#reach-it-from-a-phone) · [Pairing another device](#pairing-another-device)
- **In the app:** [What the app does here](#what-the-app-does-here) · [Canvas](#canvas) · [Archived chats](#archived-chats) · [Changing files](#changing-files) · [Paths in messages](#paths-in-messages) · [What a project's agents get](#what-a-projects-agents-get) · [Links](#links) · [Model providers](#model-providers)
- **From agents to you:** [Questions](#questions-from-agents) · [Approvals](#approving-more-than-an-answer) · [Alerts](#alerts) · [Notices](#notices-from-agents) · [Your phone, for agents](#your-phone-for-agents)
- **Off at first:** [Write for the phone](#write-for-the-phone) · [Views of MCP servers](#views-of-mcp-servers) · [Project icons](#project-icons)

## What the app does here

- Your places, Global and projects in projects, as a live tree: new, renamed, moved, archived. Other plugins' places too.
- A place's page: its documents and other things, all its sessions with the newest first, the places inside it.
- Documents in the app's own reader, updating while someone edits them on the computer. A document of Pi Roam's is to read here; a project's files can be [changed](#changing-files).
- Session defaults, at the end of a place's page: the model, thinking level and folder its new sessions start with, where they are set, changing them, and going back to the inherited ones. A project has its own from the day it is made, for good, so it can only take over the model and thinking level from above. One that chose no model shows and starts with the nearest one chosen above it.
- The session list, updating live.
- Search in the session list: every session's name first, then what was said, found by Pi Roam's own search as you. It finds whole words said in one message, a phrase in quotes, and one thing `OR` another, in subagents' chats too. It reads the 100 best matching messages: a word said often can leave some sessions out. [Archived chats](#archived-chats) come after the open ones. What was said is found once Pi Roam has taken it in, which it does while a session is open there. When that search fails, the first name found says that only names were searched; with no name found, the app says No Results.
- Chat: live text and thinking, tool rows, steering and follow-ups, Stop, older messages, reconnecting where it was.
- A chat's Outline: all it shows, in one list to search, and a tap that leads to any of it, to the first message too.
- The Inbox: what waits for you, newest first, answered or declined from the phone, and History. The sidebar shows beside Inbox how many wait. A session's question also shows in its chat, and so does an approval (Admin for an hour, making a thing), as a card with **Review Request** that later says what became of it; one of a subagent's in the subagent's chat. An answer to an agent goes only to a model provider, and a host, that you allowed on that phone: else it isn't kept, and the app asks and then sends it. The same holds for a run your answer to a plugin starts, if the plugin [says which model it uses](plugins.md#say-who-asks), as [`oppi-schedule`](https://www.npmjs.com/package/oppi-schedule) does for **Run again**. A request that only Pi Roam's own page can answer says so; you can decline it. An agent's request to make a thing, or to be Admin for a while, can be [approved on the phone](#approving-more-than-an-answer).
- [Questions with more to them](#questions-from-agents) and [Write for the phone](#write-for-the-phone), both off until you turn them on.
- A banner in the app for a request that comes while you look at something else than its chat or the Inbox, for one chat or place at most once a minute. It needs no push. For a Private project it says only what kind of thing waits.
- Alerts when the app is closed, once you turn on Push Notifications for this Pi in the app. A switch for each kind is in the Inbox, under Alerts. They need a push relay: see [Alerts](#alerts).
- Why a session failed, by the first line of its error, wherever it is listed.
- A session read on the phone is read in Pi Roam too, and its mark (`mark`: `needs_you`, `failed`, `working`, `unread` or null; a failure also has a `reason` in words) comes with it wherever sessions are listed. One session read by itself, past the 50 newest, has no `mark` when only its read mark could tell.
- Git, read only: a project's folder on its page, a chat's own folder in the chat. Status, diffs, the graph of all branches, commits and old pictures, as an Oppi server shows them, and in a chat the files its own edits touched. The folder must be the repository's root. It needs what Pi Roam's own Changes pane needs: Use on the computer, or Read with the repository inside the session's folder.
- Comments on the lines of a diff, the same ones as in Pi Roam's own Changes pane: written on the phone or on the computer, they show on both at once, with the agent's replies, and resolved ones. They are drafts until **Send** gives all of yours to the session's agent as one message; Pi Roam keeps them, and decides who may do what. On a chat's Git page this holds for its worktree's or all uncommitted changes, and for a commit. The files under **This session** show the chat's own edits, and comments there wait on the phone for your next message, as comments elsewhere do. It needs Pi Roam's Version control plugin.
- Pictures and files you attach (up to 100 MB each), and pictures already in a conversation.
- `/` lists the prompt templates and the skills of the folder a chat works in and of that computer, less what the place's switches turn off. Pi Roam fills a template in when you send it, and sends `/skill:<name>` as its own mention of that skill; a skill that can't be looked up within two seconds goes as plain words.
- `@` finds a project's files, less what Git ignores. A file you pick, or a path you type after `@`, goes as a real mention: the agent gets the file with your message. A project in your home folder itself, or above it, has no list.
- Comments on a passage you select go with your message, as quotes with your words below them. The phone shows them as cards, also while the message waits, and has them back after Stop; Pi Roam's page shows them as text.
- A project's files and a session's, on whichever computer the folder is. A project's texts (up to 1 MB) can be changed: [Changing files](#changing-files). Files that hold credentials are neither shown nor changed.
- A file or folder named in backticks in a message (`src/app.ts:12`, `docs/`, `~/x.md`) [opens with a tap](#paths-in-messages) if it is there, as on Pi Roam's own page.
- What isn't somebody's words shows as a card: an answer that failed, with its provider's words, each try of it; a run that ended without one; an answered question with its answer; comments sent from a page.
- What another session's agent or a subagent sends shows as in a chat of an Oppi server: a card with the sender's name, whether it is a message, a task or a report, and how that ended. A tap on the name opens the sender's chat, if you may see it. The name is the one the message was sent under.
- What a plugin sends by itself has the same card, with the plugin's title below the name and an icon of its own, and opens nothing. The name is the one the message was sent under, unless the plugin says another ([how](plugins.md#name-who-your-plugins-messages-are-from)).
- A new project from the app's New Workspace, in Global, with a folder it helps to find or make.
- New sessions, renaming, model and thinking level, compacting. A new session in a project that chose no model starts with the nearest one chosen above it. The app shows the model and thinking level a project's new sessions start with, before the first message; where no level is set, your last choice on the phone applies. A message goes only to a model provider, and a host, that you allowed on that phone: else nothing of it is kept, and the app asks and then sends it ([what is checked](../../../docs/privacy.md#ai-sharing-consent)). An app older than 1.3.0, which doesn't say what you allowed, is told to update instead. Deleting a session in Oppi archives it in Pi Roam.
- Pinned chats: yours alone, and the same in Pi Roam's Pinned. They stand in Pi Roam's order, the newest activity first, until you drag one in the app; that order is the app's and stays off Pi Roam's page.
- Pinned things (a document, a board, any plugin's): in the same list, behind the chats until you drag one. Pi Roam has no pins of things, so they are the app's and stay off its page. One that is removed or archived, or that you may no longer see, stays as missing, without its name, until you unpin it. At most 50.
- The Archive, at the end of a place's page: what is archived there and further down, however much, with a search by name and Restore. [An archived chat](#archived-chats) opens to read. Next to it, a project's Rename and Archive. Deleting for good stays in Pi Roam.
- [Your phone, for agents](#your-phone-for-agents): calendar, off until you turn it on.
- **Session Info**: how full the context is, what fills it, the prompt's parts and their text, tools, tokens and cost. The parts need Editor on the session, as in Pi Roam.
- What is left of your model providers' limits, on the app's Providers page and in its model picker, when another plugin in your Pi Roam [says it](plugins.md#say-what-is-left-of-the-model-limits); without one, Providers says so.
- **Settings**, the last row of a project's page and of Global's: [what agents there get](#what-a-projects-agents-get), to read.
- [Model providers](#model-providers), [Links](#links), [Canvas](#canvas) and [Project icons](#project-icons).

Not yet: pins of files, folders, links and subagents' chats, changing a place's other settings, terminals. The app hides or leaves empty what is not served. The list of all sessions holds the 50 most recently used (search finds the others).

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
| [Agents' questions](#questions-from-agents) | Two more tools and a line in the prompt of every agent | Settings → Oppi, Extras |
| [Project icons](#project-icons) | Icons replace the folders in the sidebar, for everybody who uses this Pi | Settings → Oppi, Extras |
| [Views of MCP servers](#views-of-mcp-servers) | This Pi asks such a server for its tools and a page, and keeps what its tools were asked and answered | Settings → Oppi, Extras |
| [Write for the phone](#write-for-the-phone) | A text of about 230 tokens in the prompt of chats you write to from the phone | Settings → Oppi |

[Pi Roam's own pages](#pi-roams-own-pages-in-the-app) in the app are on by default: a page is signed in as you and can do in Pi Roam what you can. To turn them off, write `"pages": false` in `oppi.mobile.json`.

## What stays after removing it

| Stays | Where |
| --- | --- |
| Your chats, projects, files and comments | In Pi Roam, which owns them |
| This Pi's key for phones, the list of phones, and what alerts need | The folder `oppi.mobile` in Pi Roam's data folder |
| What you chose on the page Oppi, project icons, pins of things | Pi Roam's database |
| What tools with a view were asked and answered, if you had views on | Pi Roam's database. The plugin deletes them after 90 days, but only while it runs |
| Settings files you wrote | `oppi.mobile*.json` in Pi Roam's config folder; `pi-roam paths` says where |

A phone you didn't unpair can connect again once the plugin is back. If you gave the phone its address with `tailscale serve`, turn that off there.

## Set it up

In Pi Roam, open **Settings** and, under **This Pi**, **Oppi**. Only the person this Pi was set up for sees it, because every phone paired here acts as them. Others you made owners don't.

1. **Connection** says whether your phone can reach this Pi, and the one thing to do when it can't. With [Tailscale](https://tailscale.com/download) on this computer and on your phone, that is one command to copy. The page looks again every few seconds and goes on by itself. An address that led here before you opened the page is taken only when you press **Use this address**: you may have closed phone access on purpose.
2. **Pair a phone** shows a code. Install [Oppi](https://apps.apple.com/app/id6759307154), open it and scan the code. It is for one device and ten minutes, and whoever scans it can use this Pi as you. It goes from the page when it is used or runs out, and when you leave the page. A restart of Pi Roam or an update of this plugin ends an unused code: make a new one.
3. **Phones and iPads** lists your devices: rename one here, or unpair it. A device that waits for a yes shows here too.
4. **Alerts** are off until you turn them on.
5. **Chats from the phone** has [Write for the phone](#write-for-the-phone), off until you turn it on, with the text agents then get.
6. **Extras** do something for more than your phone, so each is off until you tick it: [agents' questions](#questions-from-agents) give every agent two more tools and a line in its prompt, [project icons](#project-icons) replace the folder in Pi Roam's sidebar, and for [views of MCP servers](#views-of-mcp-servers) this Pi asks those servers something of its own and keeps what their tools answered. Turned off again, they lose nothing.

[Pi Roam's own pages in the app](#pi-roams-own-pages-in-the-app) are on by default. Such a page is signed in as you and can do in Pi Roam what you can; `"pages": false` in `oppi.mobile.json` turns them off.

What your files say of the extras comes first.

The page saves what you choose in Pi Roam's database and never writes a file. The files named below still count: a file's value applies until you choose another on the page, and again when that value changes in the file. The page says which one is in use and has a way back to the file's.

An address such as `https://localhost` works on this computer alone. The page says so and doesn't take it.

If Tailscale Funnel is on for the first address, the whole internet can reach it. Then the page doesn't take it by itself and asks you first, also when Tailscale can't say whether it is so.

The page doesn't work inside the Oppi app: a phone can't pair another one that way.

### Ask an agent

"Set up Oppi", "pair my new iPad" or "why doesn't my phone connect" is enough, in any chat of the person this Pi was set up for. The agent looks how far it is, says the one next step and offers to run the command if one is missing. Then it opens a card in the chat, with what the page has: what is missing, **Show code**, and **Allow** or **Decline** for a device that waits.

- **The code is for your eyes only.** It shows when you press the button, in that tab alone. It is in nothing the agent reads, nor in the chat, its files or the search. Somebody else who reads the chat sees the card without it.
- **The agent can't press for you.** It has two tools: a look at how far it is, and opening the card. It reads this Pi's address and how many devices are paired, never their names. An agent that may run shell commands on this computer can do more, as [everywhere](#pairing-another-device).
- **An agent never makes or draws a code itself.** Only the card and the page Oppi have one.
- The card says whose agent opened it. If you didn't ask for one, leave it: without your press it makes no code, lets no device in and takes no address. The one exception is an address made while the open card shows the command for it: that one it takes by itself.
- An old card shows how things are now, never an old code.
- **Only when you ask.** Each time an agent uses it, you must have written what led to that, and no other person. Messages from other chats' agents may stand in the same turn, unless a guest made that chat: such an agent can bring yours to open the card, not to press in it. In a guest's chat it doesn't work at all.
- **In a chat others can read,** they read what the agent reads and says. While a step is missing that can be this computer's name in Tailscale.

## Settings

The phone's address, alerts, [Write for the phone](#write-for-the-phone), agents' questions, project icons and views of MCP servers are set on the page [Oppi](#set-it-up), without a file. Pi Roam's own pages in the app are on by default, and `oppi.mobile.json` turns them off with `"pages": false`. The rest, and those too if you prefer (but Write for the phone), are files in the Pi's config folder; `pi-roam paths` says where that is. Each is read again as you save it.

| File | What it sets |
| --- | --- |
| `oppi.mobile.json` | The phone's address, and what the app and agents may do: [Reach it from a phone](#reach-it-from-a-phone) |
| `oppi.mobile.alerts.json` | The relay for [alerts](#alerts), and how many [notices](#notices-from-agents) a chat in a named project may send. Without a relay none are sent |
| `oppi.mobile.icons.json` | Turns [project icons](#project-icons) on or off |

## How a phone gets in

Each request of the app acts as you, through Pi Roam's own objects, so its roles and rules decide what a phone may do.

A phone pairs with a one-use invite that lasts 10 minutes, and [a yes](#pairing-another-device) once another is paired. It proves itself with a key it never sends; its access tokens last 10 minutes. Behind it stands a Pi Roam sign-in named "Oppi · <device>". End that sign-in under **Your settings → Sign-ins and security** and the phone is unpaired and disconnected at once. A phone unused for 30 days must pair again, and so must every phone 400 days after pairing, when Pi Roam ends its sign-in. Only a paired phone gets in this way: a browser's Pi Roam sign-in is refused.

## Pairing another device

Press **Pair another device** on the page [Oppi](#set-it-up) and scan the code with it.

The first device pairs with its code alone. Every further one waits, up to two minutes, until you say yes:

- **On a device already paired**: the app asks "Approve New Device?" and wants your Face ID or passcode. Its yes is signed with that device's own key.
- **On this computer**, when the others are lost: on the page Oppi, or by the request in Pi Roam's Inbox, "Pair a device". Both are the same question, for the owner alone. An agent's Roam tools can't answer it, and there is no command that does. It also works once the last lost device is unpaired, for two minutes from when the new one began to wait.

**Say yes only if your new device says it is waiting for approval.** If it says that its invite is invalid, somebody else has used that: say no.

Both name the device, the address it comes from and a code. The name is the device's own word. The code tells two waiting devices apart. From app 1.3.0 on, the waiting device shows the code too, and then the question says which code it must be; else it says that the device shows none. At most eight wait at once, and ten tries a minute come through from one address. An update of this plugin forgets who waits: make a new invite.

A yes on a phone counts at once, and the request here stays open until its two minutes are over: Decline then undoes nothing. To put a device out, press **Unpair** on the page Oppi, or end its sign-in, "Oppi · <device>", under Your settings, Sign-ins and security. Signing out a browser doesn't unpair a device that was paired from it.

**Every new device stands in Pi Roam's Inbox**, the first one too, until you press "It's mine" or "Unpair" there, for 90 days at most. Only Unpair disconnects the device. Decline, in the entry's menu, only closes it. It stays there through a restart, however the device was paired. A real one comes from Oppi: Pi Roam names a plugin as its sender, never a person or an agent. The page Oppi lists the real devices; look there when in doubt. The app doesn't show the request, because the phone could be the very one it is about. But Pi Roam's own page, opened on a phone, does, and can answer it.

Your other devices hear of both, "wants to pair" and "was paired". With a [push relay](#alerts) that is an alert, even with every switch off, which says the device's name and a time. Without one, the app asks as soon as it is open, and lists "New Device Paired" in its sidebar until you say OK there, each device for itself. Somebody who unpaired all your devices could pair their own that way; each of yours then says that it is no longer paired.

This keeps out someone who got hold of an invite. It does not keep out a program running as your user on this computer: it can ask for an invite and also for Pi Roam's own owner link, sign in with that as you, and answer the request itself, or change this plugin's files. That includes an agent that can run shell commands on this computer. Your other devices hear of a device paired by such a yes, but not of a file changed.

## Approving more than an answer

An agent can ask you to make a thing for it, or to make it Admin of a place. The phone shows all that a yes does: what is made with every value in it, what that turns on or can start, or who becomes Admin where and what they could then do. Admin given here ends after an hour, but not what came of it: in that hour the agent can make itself or others Admin for good, and make invite links. What the phone can't show whole or can't explain (a kind of another plugin, session defaults), or what needs Pi Roam's own form, says so, and waits for you on the computer.

The yes is signed by a key the app makes for this alone, so that iOS asks for Face ID or your passcode at each use. It counts once, for the request as it was shown: when that has changed, you see the new one. A page names such a request by `approval` on a text row; everything the app shows and signs comes from `/requests/<id>/approval`. The app makes the key the first time you approve on a device, and enrols it once, with your face or passcode; from then on only a yes by the old key changes it, or unpairing the phone and pairing it again. With a push relay all your phones hear of a new one. If a phone says it has another key than you gave it, unpair it.

This keeps out who has a phone's access token, or an unlocked phone without its passcode. It does not keep out a program running as your user on this computer, nor a plugin in this Pi, and this Pi can't see for itself that a key asks for your face: it relies on the app. With Pi Roam's own pages on (the default), whoever holds the unlocked phone can also open [Pi Roam's own page](#pi-roams-own-pages-in-the-app), where requests need no such key.

## Pi Roam's own pages in the app

On by default. A thing the app has no view of its own for opens there as its Pi Roam page. To turn it off, write `"pages": false` in `oppi.mobile.json`. If that file can't be read cleanly, as with a syntax error, a wrong type or a typo elsewhere in it, pages are off.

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

**When it ends:** at once, with all it has open, when you unpair the phone, end its sign-in or turn pages off (`"pages": false` in `oppi.mobile.json`). Else about ten minutes after the app was last in use; a computer that slept meanwhile adds nothing to that. The page's sign-in is never saved on this computer.

A provider or MCP server that signs you in on its own site can't return to a page opened this way: paste the address it returns to instead.

## Canvas

A canvas in each of your chats: you draw on it with Apple Pencil or a finger, and your agent sees it and draws on it too. It is Pi Roam's own board, so everybody who has it open sees it live, on the desktop as well. Pictures: [the canvas](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/pictures/canvas.png), [where it is in a chat](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-roam/docs/pictures/menu.png).

It opens as one of [Pi Roam's own pages](#pi-roams-own-pages-in-the-app), so it is there by default and gone with `"pages": false` in `oppi.mobile.json`. It needs app 1.3.0 or newer on iOS or iPadOS 26.2 or newer.

**In a chat,** tap **+**, then **Canvas**. It opens the board that lives in this chat: the newest, if there are several. The first tap makes one, named after the chat. The chat's other boards are in the app's menu, and so is **Clear the board…**, if you may clear it. What the tools along the top do isn't there a second time. Who may not make a board there sees none offered, unless there is one to open.

To have the agent look at it, choose **Send to Chat** in the app's menu: with your next message there, the agent gets a picture of the board and what is on it. Both go to that chat's model provider. Pi Roam's own button for sending is left off the bar in the app.

| | Only the pen draws | A finger draws too |
| --- | --- | --- |
| One finger | Moves the board | Draws |
| Two fingers | Pinch | Pinch |
| A hand that rests while you draw | Counts for nothing | Counts for nothing |
| A finger's tap, with the text tool | Writes a text there | Writes a text there |

Which of the two it is, iOS decides: **Settings**, **Apple Pencil**, **Only Draw with Apple Pencil**. **Double-tap** and **squeeze** on Apple Pencil switch between pen and eraser. **A tap with two fingers** undoes.

**Nothing of this is on the desktop.** A board in a browser, or in an app of Pi Roam's own, is as Pi Roam made it, also on a phone.

Its limits:

- **No pressure.** The board keeps a line, one of 8 colors and one of 3 widths.
- **Small writing:** it keeps every point the pen gives, but for steps under two pixels, which it leaves out itself. Zoom in first.
- **No drawing without a connection** to your computer.
- **A board can be full:** Pi Roam allows 5,000 items on one, 200,000 points of the pen and 500,000 characters.
- **A new Pi Roam can change its board.** Then a part of this can stop helping until this plugin is updated, and the board works as Pi Roam made it.

The boards are Pi Roam's and stay when you remove this plugin, with all that is on them.

## Archived chats

Search finds archived chats too, their subagents' as well, called "… · Archived", and a tap opens one to read. Nothing can be sent there: restore it on its project's page (Archive) to go on. One inside an archived project isn't found before the project is restored. The archive is looked through from the newest message back, for a second and a half at most: only a very common word takes longer, and then the last one listed says that there may be more.

Pi Roam itself lets nobody read an archived chat and has no way for a plugin to ask. So the plugin reads three of Pi Roam's own files, never writes to them, and makes no copy: the search index, which keeps an archived chat's words, the chat's file, and the main store, for which conversation is the main one and what the subagents are called. `archived/files.ts` alone knows their shapes, which are Pi Roam 1.10's to 1.12's own and can change with any update. From 1.12 on, a word inside a Chinese, Japanese or Korean sentence is found too. They are checked before each read. A small process of its own reads them, so that nothing slow or stuck in a file holds up Pi Roam or its restart: it starts with the first question, ends three minutes after the last, and is killed when a read takes over ten seconds. When they don't fit, search finds names only, an archived chat opens with a card that says it can't be read, and Pi Roam's log says so once.

**Only owners of the Pi get this.** Pi Roam tells a plugin who may restore a chat, not who could read it, and the two can differ. So the plugin asks, before it opens a file and again before it answers, whether you are an owner now and whether Pi Roam's archive shows you that chat.

If an update of Pi Roam starts its search index anew, it takes in a session's words only when that is opened. Archived chats are found by name only then, until they are restored and opened once.

## Model providers

The app's **Providers** page lists the model providers new sessions can use. **Add Provider** signs in to a new one, by its page in your phone's browser, by a code, or by an API key, whatever it has. Where it goes stands above the list and in the sheet: Global, or a project when you open Providers from the menu under that project's name. Its models are in the model picker as soon as it says Signed in. **Sign In Again** gives one that is there a new sign-in or key. Removing one stays in Pi Roam.

- **Pi Roam does all of it:** its own sign-in, its own rules, its own store for the key. You need Editor in the place to add one, and to sign in again what Pi Roam asks for that. Agents can't do either.
- **When the browser ends on a page that can't load** (`localhost`): copy that page's address and paste it in the app, as in Pi Roam's own form. Or choose the way with a code to paste, where the provider has one.
- **The key or code goes once** from your phone to this computer, straight into Pi Roam's sign-in. It is in no log and no file of this plugin, and nothing sends it back.
- **One at a time.** Pi Roam has one sign-in per person: starting another, on the computer or the phone, ends the one before, and the app says so. Canceled, too late or failed, nothing is added.
- **A phone's access alone isn't enough.** A provider somebody else added would get what you write from then on. So the phone signs each start with the key it is paired by, for this place, provider and address, once. You aren't asked for Face ID, except with App Lock on.
- **An address of your own** (a compatible endpoint) is added in Pi Roam: it needs its models written there too. Once it is there, its key can be replaced from the phone. The sheet names the address the key is used at, and a key typed for one is never used at another. Where a model of the provider has an address of its own, you sign in to it in Pi Roam, and the app says so.

This keeps out who has a phone's access token, also with Pi Roam's own pages on: [Pi Roam's own page](#pi-roams-own-pages-in-the-app), where providers can be added too, opens only for a phone that signs with its key. It does not keep out who holds the unlocked phone, a program running as your user on this computer, nor an agent that can write files there: Pi Roam also takes providers from its `models.json`.

## Changing files

A save replaces the version you opened. If the file changed on the computer meanwhile, nothing is saved and the app shows both. A file you add never lands over another: when its name is taken, you are asked about a free one. The app has no button for adding yet.

A saved text keeps its owner, its group and its rights: who may read and change it, and whether it runs. One whose owner or group can't be kept is refused. Access lists and extended attributes aren't kept. This plugin puts it in place on the computer itself, for people who have Use there. What it can't rule out: a program that changes the file in the instant between the plugin's last look and the swap loses its change. For a file you add that instant is longer, since Pi Roam writes the whole file to the disk in it.

Links, files outside the project's folder and files on a computer that is switched off can't be changed either.

## Paths in messages

The app makes a path in backticks a link with the file's icon if you can open something by it. What has the form of a path, by the same rule as on Pi Roam's page, is looked for: `src/app.ts`, `docs/`, `plan.md`, `/full/path/plan.md:12` and `~/x.md`, never `origin/main`, `@scope/name` or a word. The plugin looks as Pi Roam's page does at a press: first the path itself, in the folder the chat works in, then in up to three folders the message names near it, then what ends in it below the chat's folder. One match opens, several are a choice, and a full path is never searched. The rest, such as `JSON.stringify` or a file that is gone, stays code.

The plugin sends what it found with the messages. They wait at most 50 ms for it, newest first, and not at all while your computer is still busy with the last ones. The app asks for the others, up to 200 at once. In a project of 50,000 files, 200 paths take about 0.2 seconds. A file made after its name was written stays code until the chat is opened again or another message names it.

Nobody tapped anything when the plugin looks by itself, so it leaves alone what lies outside the chat's folder and its project's in Documents, Desktop, Downloads, Pictures, iCloud Drive and other cloud folders, in other apps' data (`~/Library/Containers`, `~/Library/Group Containers`), or on another disk (`/Volumes`): macOS might ask on your computer whether Pi may open it. Such a path stays a link by its form, and is looked for when you tap it.

**A file outside the chat's folder and its project's** opens by its full path if you have Use on that computer, as on Pi Roam's own page: from a message, or from a plugin's view that links to it. The plugin asks Pi Roam for that right each time. In a folder macOS guards, or on another disk, it opens once you tap its path in the chat, or if a message names it; a view's link alone doesn't open it. If you don't have Use, the file opens only if a message in that chat names it in backticks and Pi Roam lets you read it. The plugin looks that up itself. A message you send counts too, so this does not protect against somebody who has your phone's sign-in.

Either way it reads that one file as you, up to 100 MB, with the rules for credentials applied to the path as written and to the place the file really is; outside a project they are stricter, so a `tokens.json` or `secrets.md` there stays closed. It never lists or searches a folder there and never changes a file there. Without Use, all that no message names gets one answer, whether it is there or not. Where macOS asks on your computer before Pi may open a folder, the app says so after 8 seconds. A message is looked for in the last 2,000 entries of an open chat, not in an archived one. One over 16 KB isn't looked into.

Three things differ from Pi Roam's page. A folder outside doesn't open. A path in a project's document that you opened without a chat doesn't open outside the project, except beside a skill its Settings list. And a chat that works in your home folder itself finds only the path as written, for the reason `@` has no list there; `~/x.md` isn't searched for below your home folder either.

## What a project's agents get

**Settings**, at the end of a project's page, lists what its agents get from the project itself and from the places above it: instructions and AGENTS.md files, skills, prompts, plugins, MCP servers, tools, models and providers, machines, and whatever else Pi Roam or a plugin has as a setting. It is what Pi Roam's own Settings of that project lists, and it follows changes while it is open. It is there to read: to change something, use Pi Roam on your computer. Only [Session defaults](#what-the-app-does-here) can be changed here, on their own page.

- **Each row** says whether it is on, and "Set here" or "From" and the place, a folder for a file. What a nearer setting replaces isn't listed. What is disabled here has a list of its own, at the end. A long list shows its first rows, those set here before the others, and "All 12 skills" leads to the rest, with a search. The last row leads to what comes from above and is only a name here, such as the vault.
- **A tap** opens the text of instructions, a skill, a prompt or an AGENTS.md file in the app's reader (of a skill and a prompt without the front matter, which the row says), and for the others a page: which tools are on, an MCP server's state and tools, a provider's models, a plugin's version. What the phone knows no more of than its name says "on your computer". That opens Pi Roam's own page by default; with `"pages": false` it opens on the computer only. Every setting's page has a way there.
- **Who has access** is there too, as Pi Roam's own Share says it: people, groups and sessions' agents, each with the role and where it is set, and a line when the place is Private. More than two sessions' agents stand behind one row. Whoever may share the place also sees that invite links are open and until when, by this computer's clock, never the link, its note or who made it.
- **You see what you may see in Pi Roam**, and no more: plugins are for owners.
- **No secrets.** Of an MCP server's address you see the host, of its program the bare name. Keys, headers, variables, what a program is started with, and an error's own words stay on the computer, and a file that holds credentials isn't shown. The text of instructions and of such files comes as it was written, so a key somebody wrote into one shows, as it does to every agent there.
- **An MCP server's page connects to it**, as in Pi Roam: a program starts, and ends once nobody uses it. The list starts none, so it doesn't say which servers can't connect.
- **On another machine** the phone looks only when you ask: if new sessions of a project work there, Settings has a row such as "Skills on Attic", and opening that, or one of its texts, connects to the machine.
- Skills, prompts and AGENTS.md files are those a new session of the project would get. A file you have open is read again when you open it again, or when the list of files changes.

## Links

Once a phone is paired, **Open in Oppi…** stands in Pi Roam on your computer: in the menu of a chat's row in the sidebar and of a thing's, such as a document or a board, and in the command menu (Cmd+K) for the one you have open. It shows a code to scan with the phone's camera and the same as a link to copy.

The link has no name in it, only which thing on which Pi. It lets nobody in: it opens on your paired devices alone, and only opens. Only you have the command, for every phone paired here acts as you; others who use this Pi don't see it.

The address Pi Roam's own **Copy link** gives opens in the app as well, where it stands in a chat there. The app asks this Pi what it names, and only for an address of this very Pi: the one your phone comes by, or `localhost` and `127.0.0.1` at Pi Roam's own port. A public address you gave Pi Roam itself is not among them. For something that is gone, archived or not yours to see there is one answer, which doesn't say which of these it is.

## Questions from agents

Off until you turn on **Agents' questions** on the page [Oppi](#set-it-up), under Extras.

Pi Roam's agents can ask you a plain question. With this they can also ask one with formatted text, answers that each say why, one they recommend, and files to choose from, up to four questions at a time. You always may write your own answer, or a remark on the one you picked; skip a question; or decline all. The agent then reads exactly what you picked and wrote. Nothing happens by itself after an answer: it is only words for the agent, and stands in the conversation for everyone who can read that.

| Where | What you see |
| --- | --- |
| Pi Roam on your computer | All of it: pictures side by side, large at a press. A tap marks, Send answer sends; Clear my pick takes the mark away and keeps your words |
| The chat in the app | The question's card. An option's picture or file is behind View details. Words you type there replace your picks: to say more about a pick, answer in the Inbox or on your computer |
| The app's Inbox | A short question with its answers: a tap answers, and for 5 seconds you can take it back. If you force-quit the app in those 5 seconds, the answer isn't sent and the question still waits. Without a connection the answer waits for up to 10 minutes; after that the app says that it wasn't sent. Any other question opens on its own page: buttons for a pick of two or three, else every answer in sight with its reason and picture. |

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

They are as in the last column when you turn on Push Notifications on your first device here. What you choose then holds for you on every device, also for one you pair later or pair again.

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

This Pi seals each alert for one phone; the relay and Apple see that one was sent, when, and to which device, never what it says (`protocol/push/spec.md`). It keeps the phone's registration and what it was told in `oppi.mobile/alerts.json` in the Pi's data folder.

An alert from a project you made Private in Pi Roam says only what kind of thing waits, or that a session failed or answered, without its name.

Without a relay this Pi sends no alerts at all.

Instead of the switch you can name the relay in a file, `oppi.mobile.alerts.json`, beside `oppi.mobile.json`:

```json
{ "relay": "https://push.oppi.chaosdonkey.dev" }
```

The same file may let the chats of one project send more [notices](#notices-from-agents) than others.

### When a session fails

It stands in your Inbox, on the phone and in Pi Roam, until it works again, you open it, or you press Seen. Pi Roam lets only you close such an entry, so this plugin answers "Seen" in your name.

## Notices from agents

An agent can send you a short notice when something happens that you asked to be told of: a nightly check that speaks only when something is wrong, or long work nobody watches. A tap on it opens the chat it came from. Off everywhere at first.

**To turn it on:** in Pi Roam, open the project's Settings, Agent tools, **Oppi Notices**, press Override here and turn on "Send me notices". Do it in Global for every project. It holds for the place and the places in it, so a schedule that lives in the project can use it too. Only who is Admin at a place turns it on or off there. Your phone needs what every alert needs: [Alerts](#alerts) on, and Push Notifications for this Pi in the app. Then tell the agent, or write in the schedule's prompt, when you want one: "Check the backup. If it is older than a day, send me a notice."

- **Whose phone rings:** the phone of the person the chat works for, on each device they paired, and nobody else's. That is whoever wrote what the agent works on. When nobody did, as in a schedule's run, it is who made the chat, and for a schedule that is who decided it last. If it isn't clear, nothing is sent. When two people wrote in the same turn, it works for both: in a chat you share, another person's words that come into your turn can lead to a notice for you. When another session's agent wrote in that turn, you get one only if that session is yours alone, by the same rule as for [your phone, for agents](#your-phone-for-agents); while nobody else uses this Pi, each is. As there, what such an agent wrote in an earlier turn isn't seen. Every phone paired here is the owner's, so a chat that works for somebody else rings nowhere.
- **How many:** one a minute and five an hour from each chat, its subagents counted with it. From all chats together four a minute and 30 in 24 hours, as each run of a schedule is a chat of its own. That leaves room for your other alerts: this Pi sends a device at most 100 a day, of which the last 10 are kept for what waits for you. The count is kept across a restart, and one that couldn't be delivered counts too. Where five an hour are too few, as for a door camera, name the project by its id in `oppi.mobile.alerts.json`: `"noticesPerHour": { "<project>": 30 }`, from 6 to 60. Each chat in it and in the places in it may then send as many, also several within a minute; what a person gets from all chats together stays as it is.
- **Not while you look:** a phone that has the very chat open gets none. If you just put the app away, the notice waits up to 40 seconds for that. Those of a project named in `noticesPerHour` ring at once, whatever the phone shows.
- **What it shows:** the agent's title and text, with the chat's name. From a project you made Private it says only that an agent has something for you, and under a lock in the app the app hides the words, as with every alert. The text goes sealed, as other alerts do, and isn't written to a log. It does stand in the chat, with the call that sent it.
- **To have none:** in the app's Inbox, under Alerts, turn off "An agent sends me a notice". That is for you, in every project.

The tool is `oppi__mobile__notice__send`, with a `title` (80 characters) and a `body` (200). It answers whether the notice was sent, to how many devices, or why not: the chat is open, no phone is paired, it is turned off, there were too many. A notice that fails isn't tried again by itself. A chat's newer notice, or an alert of its answer, takes the place of its notice in Notification Center. Its questions and failures don't.

## Diagnostics from the app

**Send Diagnostics** in the app (Settings, Privacy & Security) is off unless you turn it on. With it on, the app sends this Pi what it measured (such as how long a chat took to open), its crash reports and its own log. It sends no words of a chat. Its log can name folders, computers and IP addresses, and what an error said. All of it goes to this computer and nowhere else, and only from a phone that is signed in as the person this Pi was set up for.

- **Where:** `oppi.mobile/diagnostics/telemetry` in Pi's data folder (`pi-roam paths` names it), in files only you can read. The plugin gives them to nobody, the app included.
- **How long:** 14 days, and at most 50 MB in each of the four files of a day.
- **To delete them:** delete that folder, or unpair your last phone. Removing the plugin alone leaves them.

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

- **Nothing of a server's runs before you say yes.** The app asks once for each server, with the addresses its page wants to reach, and again when they change. What a view gets and can't do, and how to take your yes back (**Views in Chats** in the app): [Privacy](../../../docs/privacy.md#views-of-mcp-servers).
- **Which servers:** those by address, `https`, added in Pi Roam or in an `mcp.json` file, without a sign-in; and `http` on this computer itself, where your settings name it. A server that is a program, or that you signed in to, has no views yet. For why, see [below](../DEVELOP.md#what-pi-roam-would-have-to-pass-on).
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

### Icons from an Oppi server

Whoever moved from an Oppi server to Pi Roam can give the projects the icons their workspaces have there. Turn on [project icons](#project-icons) first. It is a script from [the repository](https://github.com/duh17/oppi/tree/main/pi-extensions/oppi-roam):

```sh
bun scripts/take-over-icons.ts --pi default --map map.jsonl          # what it would set; changes nothing
bun scripts/take-over-icons.ts --pi default --map map.jsonl --yes    # sets them
bun scripts/take-over-icons.ts --pi default --undo --yes             # takes back those nobody changed since
```

The map has a line of JSON for each moved chat, with its `workspace` in Oppi and its `project` here. A workspace whose chats went into two projects, or of which none was moved, gives no icon until `--pair "<workspace>=<project>"` names its project. The same holds when chats of two workspaces went into one project, even if only one of them has an icon. An icon chosen in Pi Roam always stays, and so does a folder chosen after an earlier run. The script changes only what the owner may change, and only reads Oppi's files. A Genmoji becomes a picture, a moving picture its first image, and a symbol stands still. Pictures need a Mac.

It signs in by the owner's link and out again, also when it fails or is ended with Ctrl-C: then it finishes the icon under way and writes it down. If Pi Roam doesn't confirm the sign-out, it says so and where to end that sign-in. Only a script that is killed outright leaves its sign-in there: end it in Pi Roam under **Your settings**, **Sign-ins**. Run the script again to go on after any of these. An icon that a killed run may have set without writing it down is named for you to look at, and neither the script nor `--undo` touches it.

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

`"questions": false` takes [their question tools](#questions-from-agents) from agents. `"pages": false` stops showing a thing's [own Pi Roam page](#pi-roams-own-pages-in-the-app) inside the app where nothing native fits; such a thing then opens on the computer only. It is on by default. `tlsCertFingerprint` pins a self-signed certificate.

### Without a browser

For a computer whose Pi Roam nobody opens in a browser: the server command `oppi-pair`, asked over the data folder's private socket, answers the same invite as the page's code. The newest of either is the one that counts, and a restart ends it too. Agents don't use it: they [open the card](#ask-an-agent).
