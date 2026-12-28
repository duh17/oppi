# Changelog

All notable changes to Oppi are in this file. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and public releases use [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## Versioning policy

- **Major** versions break the client and server protocol, or need a manual migration.
- **Minor** versions add features and backward-compatible protocol extensions.
- **Patch** versions fix bugs, harden, and update docs and dependencies.
- TestFlight build numbers, Apple build numbers, and internal tags are not SemVer releases.

A release heading uses the public version. The entry names any component version that differs, such as the iOS version or the `oppi-server` version.

To write an entry, see [Changelog fragments](changelog/README.md).

## [Unreleased]
<!-- Entries for the next release are fragments in changelog/; the release cut moves them here. Don't add entries to this section. -->

## [0.61.0] - 2026-12-24

Target: iOS `1.3.0` Build `69`, `oppi-server@0.61.0`, `oppi-mirror@0.61.0`, and the Pi Roam plugins `oppi-roam@0.61.0`, `oppi-schedule@0.61.0`, and `oppi-agents@0.61.0` (Pi and pi-durable 1.11.0).

Oppi is now the iPhone and iPad app for [Pi Roam](docs/pi-roam.md): install the Oppi plugin in your Pi Roam, pair your phone, and your projects and chats are there. If you run an Oppi server, it keeps working. This is its last planned version, and app 1.3.0 is the last that works with it; newer apps need Pi Roam. HTML pages an agent makes run right in the chat. The app also dictates through a server of your choice, scans objects, opens activity files as maps, and asks again when an AI provider moves to another address. The app's own blank canvas is gone; you and your agent share one in the chats of a Pi Roam.

### Added

- **Client:** Oppi works with [Pi Roam](docs/pi-roam.md) 1.10 or newer and its plugin `oppi-roam`, with no Oppi server. See your projects and chats live, search them, archived ones too, start new ones, steer or stop an agent, and share photos and files to one.
- **Client:** Write "Set up Oppi on my phone" in a Pi Roam chat. The agent says what is missing and opens a card with the code to scan, which only you see. The page **Settings → Oppi** in Pi Roam does the same without an agent.
- **Client:** The first screen and **Add Server** start with Pi Roam: a sentence to copy or share to your computer, then **Scan the Code from Pi Roam**. The ways for an Oppi server are under **I Have an Oppi Server**, all others under **More Ways to Connect**.
- **Client:** A further phone or tablet waits for your yes and shows a six-digit code. Compare it with the one in Pi Roam or on a device you already paired.
- **Client:** On Pi Roam, read a project's documents, files and Git changes, change its text files, and choose the model, thinking level and folder its new chats start with. Pin chats, documents and boards; a pinned chat is pinned in Pi Roam too.
- **Client:** A Pi Roam project's page ends with **Settings**: what its agents get and from which place, such as instructions, skills, MCP servers, tools and models, and who has access. It is there to read; to change something, use the computer.
- **Client:** Comments on the lines of a diff are the same in the app and in Pi Roam's Changes pane. Write, reply, resolve and send them on either side, and see the agent's answers on both. On a chat's Git page, open **All changes** or a commit.
- **Client:** On a Pi Roam, **Providers** adds a model provider or signs in to one again: in your phone's browser, by a code or with an API key. It goes to Global, or to a project when opened from that project's menu. Your computer keeps the key.
- **Client:** Pi Roam's Inbox shows what waits for you as cards. Answer with a tap, and take an answer back within 5 seconds. [Alerts](docs/notifications.md#on-pi-roam) tell you when Oppi is closed, once you turn them on.
- **Client:** In Pi Roam's Inbox, approve an agent's request to make something, or to be Admin for an hour. The app shows all that a yes does, and Face ID, Touch ID or your passcode signs it. The first time on each device, Oppi asks to make a key for this.
- **Pi Roam:** An agent can send you a [short notice](docs/notifications.md#on-pi-roam) on your phone, such as when a nightly check finds something wrong. A tap opens the chat. Off until you turn on **Oppi Notices** for a project, and limited to 30 a day.
- **Pi Roam:** With **Write for the phone**, agents know what the app can draw, such as pictures, charts and tables, in the chats you write to from the phone. Off until you turn it on in **Settings → Oppi** or in the app's settings of that server.
- **Client:** Before your words go to an AI provider you have not allowed, Oppi asks, on Pi Roam too: in a chat, in the Inbox, and at **Run Now** and **Run again** ([what is asked](docs/privacy.md#ai-sharing-consent)).
- **Pi Roam:** The plugin `oppi-schedule` runs a prompt [at the times you choose](docs/pi-roam.md#schedules), also as one of your saved agents, and shows the runs in Pi Roam and in the app. When a run fails, the Inbox asks whether to **Run again**.
- **Pi Roam:** The plugin `oppi-agents` keeps [saved agents](docs/pi-roam.md#saved-agents) in your Pi Roam, each with its role, model, thinking level and tools. Make and change them there or in the app, start one by name in a project, and let it give work to others you name.
- **Pi Roam:** [**Canvas**](docs/pi-roam.md#canvas) behind a chat's **+** in the app opens a board you and your agent share, the same one as in Pi Roam. It comes with `oppi-roam`, needs iOS 26.2 and opens as Pi Roam's own page, which is on by default; `"pages": false` in `oppi.mobile.json` turns such pages off.
- **Client:** Send a board or a document of your Pi Roam to a chat with your next message. The agent gets it, and the chat shows a card that opens it.
- **Client:** [MCP Apps](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/mcp.md#views-in-the-chat): on a Pi Roam, an MCP server's tool can show a live view in the chat, such as a map. Turn on **Views of MCP servers** there, in **Settings → Oppi** under **Extras**. The app asks before a server's views run and names every website they may send to.
- **Client:** Two more extras for Pi Roam are off until you turn them on there, in **Settings → Oppi**: agents' questions with pictures and files to pick from, and an icon for each project.
- **Client:** **Open in Oppi…** in Pi Roam on your computer shows a code and a link that open a chat, a document or a board on your phone. Links to one place in a chat work too, and a web address of your own Pi Roam opens in Oppi ([Deep links](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/deeplinks.md#links-to-items)).
- **Client:** Plugins of a Pi Roam can put pages of their own into the app: in a chat's **…** menu, as a pill above the message field, in the sidebar, on a project's page and in the server's settings.
- **Client:** Lock a Pi Roam project from its page's title menu or its row in the sidebar. The lock covers every project inside it, with their chats and items. **Lock Private Projects** in Server Settings, off at first, does it for each project that is Private in Pi Roam.
- **Client:** HTML pages an agent embeds with `![[page.html]]` run right in the chat, on every server, and open in full screen. They stay offline but for pinned code libraries. See [HTML pages](docs/viewers.md#html-pages).
- **Client:** Tap a file or folder an agent names in backticks, such as `src/app.ts:12` or `docs/`, and it opens at its line or in Files. Links to files start with the file's icon. On Pi Roam, only what is there becomes a link.
- **Client:** Name your servers: in a server's settings, tap **Name** and type what this device should call it. **About This Server** now shows its address and fingerprint.
- **Client:** Dictate straight to a [transcription server you choose](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/settings.md#dictation-server): your own computer or a company's service that speaks OpenAI's transcription API. Set it up in **Settings → Voice & Dictation → Dictation Server**. When it can't transcribe, this device does.
- **Client:** **Settings → Voice & Dictation → [Words](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/settings.md#words)** keeps your own names and terms for dictation on the device, with no server needed. On-device dictation and your dictation server both use them, and you can copy the phrases of a paired server's Dictation Dictionary.
- **Client:** HTML pages open in a sandbox, wherever you open them. They load files from their own folder and version-pinned libraries from four public hosts; three.js works offline. Other internet access is off until you choose **Allow Internet** for a page. Drag, pinch and tap reach the page. See [HTML pages](docs/viewers.md#html-pages).
- **Client:** [Phone tools](docs/phone-tools.md) (iPhone and iPad) let an agent list your calendars, read events, and add an event, in an Oppi server's durable sessions outside a sandbox. Turn them on from the **Phone** row atop **MCP Servers**. Each call asks you on the device first, until you choose **Always Allow**.
- **Client:** **+ → Scan Object** makes a 3D model of an object with the camera and attaches it to your message, on an iPhone or iPad with LiDAR. The photos stay on the device. See [Sessions](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/sessions.md).
- **Client:** GPX, KML, TCX and FIT files open as [maps](docs/viewers.md). A recorded activity also shows its distance, pace, climb and splits, with charts for pace, heart rate, elevation, cadence and power.
- **Client:** **Find** now works in PDFs, HTML pages, tables, code, plain text, diffs, JSON and the in-app browser, not only in Markdown, Org and terminal output.
- **Client:** Large CSV and TSV files open full screen with all their rows, a filter that counts the matches, and a first column that stays in place.
- **Client:** Send your comments on a file or diff straight from the list of comments, without going back to the chat.
- **Client:** **More Ways to Connect → Continue Without a Computer** opens Oppi for dictation on the device alone, with **Copy** and **Share** for the text.
- **Server:** Producers can follow how many devices and local readers watch a live stream: plugins through `onWatchers(name, listener)`, scripts through `oppi stream watch <name>`. See [Live streams](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/live-streams.md).
- **Server:** The `live-browser` and `live-blender` plugins stop capturing and encoding while nobody watches their stream, and show the picture again within about a second of someone opening it.
- **Server:** With the experimental `experimental.localPhoneMcp` setting, `oppi mcp phone` lets an MCP client on the server's Mac use your iPhone's [phone tools](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/phone-tools.md#local-mcp-clients). The phone names it as a local client, and **Always Allow** for local clients is separate from the one for servers.
- **Server:** **Providers** and `oppi quota` show what your OpenRouter key has spent and what is left of its limit, and the credit balance when the key may read it ([OpenRouter](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/provider-quotas.md#openrouter)).
- **Server:** An extension can report usage limits for a provider it did not register itself ([Provider quota](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/index.md#provider-quota)).
- **Client/Server:** Plugin pages can show cards with buttons and small previews of files, such as a PDF's first page or a still of a 3D model. Tap one to open it large. See [Views](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/views.md).
- **Client/Server:** Plugin pages can show grouped counts that expand inline, chat view pills display non-zero tallies above the composer, and session lists show tallies for chat views that opt in. See [Views](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/views.md#counts).
- **Client/Server:** Plugin pages can show the first rows of a list and load the rest in parts, list sessions as the app's own lists do, and word past times. See [Views](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/views.md#long-lists).
- **Server:** A [mobile renderer sidecar](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/index.md#collapsed-rows) can name its tool's icon with `icon`, an SF Symbol name such as `globe`, which the tool's rows and code mode calls lead with.
- **Client:** A scheduled run the server skipped on purpose shows as Skipped, in grey with the reason, and no longer counts as failed. In the list, a run that still works or waits for you stays the schedule's last run.
- **Server:** The optional `composer-suggestions` plugin can also draft an answer to an agent's question. A tap puts it in the composer and never sends. Plugins can do the same with `onUIRequest` ([Plugins](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/plugins.md)).

### Changed

- **Client:** Oppi asks again when a model provider's address moves to another host, and its question names the host. Update the server too.
- **Client:** Switching a chat to a model of a provider you have not allowed asks right away, and **Not Now** keeps the old model. Until now the question came with your next message. Update the server too.
- **Client:** Read aloud asks before a message's text first goes to the server's text-to-speech service, and names the service.
- **Client:** A model you set for titles and suggestions is asked about once; **Not Now** leaves them to the chat's own provider.
- **Server:** Dictation through an xAI-compatible `asr.sttEndpoint` is named by that address instead of xAI, so the app asks about the service that hears you.
- **Client:** An agent's question opens on the composer as one surface and shows all its text. Leave the chat without losing a half-written answer. **Ignore** is now **Decline**, or **Skip** for one of several questions.
- **Client:** Archive, Delete, Stop, Resume, and Dismiss on a locked session (or one it started) now ask for Face ID or your passcode before running, from swipes, the row menu, and VoiceOver. Cancelling leaves the session untouched.
- **Client:** Locking a session now also locks its subagents and the sessions it launched. Those of an Incognito session are locked while App Lock is on. When you delete a locked session, the ones it launched stay locked. Alerts hide their words for all of them; update the server too.
- **Client:** In an open thread, sessions that started others show as a card. Open it to list the ones they started as compact rows; done and stopped ones fold behind one row that counts them. **Settings → Session Rows → Row Detail** picks one more detail.
- **Client:** Model Providers is now **Providers**: connected providers show what each offers (chat, image, classifier, voice), what runs on the server's Mac has its own section, and a new **Add Provider** sheet lists every provider still to connect, with search and suggestions.
- **Client:** Chats draw tool and status icons by hand: tool rows and badges, script calls, timeline status, thinking, the pills, notices and Jobs drawer above the composer, and the terminal status glyph; other tool icons show a wrench. Running work spins unless Reduce Motion is on. Approval sheets show the tool's icon.
- **Server:** Runs on Pi 1.11.0, adding Claude Opus 5.6 and Sonnet 5.6 on Anthropic and Gemini Helium (`gemini-helium`) on Google. File tools keep a leading `@` and Unicode spaces in paths, so `@types/global.d.ts` opens the file you named.
- **Server:** Exports, HTML page folders, home-file editing and sandbox mounts also leave out Pi Roam's credential files, and private SSH keys by their usual names in any folder ([Viewers](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/viewers.md#who-can-read-what)).
- **Client:** On-device dictation keeps using your server's Dictation Dictionary while the server is out of reach, and Cohere Nano's final pass now uses its phrases too.
- **Client:** Servers that run only durable sessions no longer show the ∞ mark on session rows or "Durable" labels in Extensions and Quick Session. Servers that offer both engines keep the mark, including in mixed multi-server lists.
- **Server:** A durable session with `codemode` offers the model `read`, `write`, `edit`, `bash` and `codemode` directly, and few others. Scripts call the plugin, extension and MCP tools. Classic sessions are unchanged. [Tools and code mode](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/sessions.md#tools-and-code-mode)
- **Server:** Subagent and background job tools are one tool per action, such as `subagent__spawn`. Tool lists that name `subagent` or `background_job` still cover them.
- **Server:** Up to 32 code mode scripts can run at once in durable sessions, up from 8. One that waits for your answer or a subagent takes no place, and when all are busy, the next waits for its turn instead of failing.
- **Client:** **Settings → Experiments → Calendar Events** is now **Calendar in Schedules**. It works as before and keeps your choice.
- **Server:** The `live-blender` plugin can show each session its own Blender: a Blender MCP server that opens one per session names its `port` in its results.
- **Server:** In durable sessions, a code mode script calling an MCP tool that declares an output schema now gets the tool's structured result as an object instead of its text. A result that does not match the schema fails the call ([MCP servers](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/mcp.md)).
- **Client:** **Enter manually** says where to find the code and the link, and pairing errors say "code" and "link" instead of "invite".
- **Server:** When Git is unavailable in a sandbox workspace, the Git panel and `oppi worktree status` say why.
- **Client:** A schedule's page leads with how its last run went, and Run Now and Edit stay in reach at the bottom.
- **Client:** Calls made from a code mode script show what they do, how they stand and how long they took. A subagent that a script starts shows its work under the script's row.
- **Client:** The title of a plugin's page that is a list, such as the Inbox, stands large over it and shrinks into the bar as you scroll.

### Deprecated

- **Server:** The Oppi server is being retired step by step, and its work goes on in the plugins for [Pi Roam](docs/pi-roam.md). It keeps working, and your chats stay in it. 0.61.0 is its last planned version, and app 1.3.0 is the last that works with it; the app says so too ([what this means for you](docs/pi-roam.md#i-have-an-oppi-server)).

### Fixed

- **Server:** Fixes security problems in earlier versions of the Oppi server.
- **Client:** Edits to a file whose save was refused stay in the editor when you go back and open the file again. The editor could open empty there, and **Replace Disk Version** then emptied the file. Saving an empty text over a file that has text now asks first.
- **Client:** After **Done** in the file editor, the file shows your text at once. It showed the old text until the server had answered.
- **Client:** When a file can't be saved, its page says so, with the reason, and marks text that is only on your device. A refused save looked like a saved one. Tap the note to edit or review your changes.
- **Client:** **Use Disk Version** in the editor of a prompt or one of Pi's own files shows the server's text. The old text stayed there, marked as saved, and the next edit overwrote the server's version.
- **Client:** **Use Disk Version** in **Review Changes** asks before it discards your edits, as it does in the editor. At large text sizes its buttons and the editor's stack, so **Replace Disk Version** can be read.
- **Client:** After an edit to `SYSTEM.md`, the Pi page shows the new prompt.
- **Client:** A server that is away says **Offline** a few seconds after the first attempt fails, and within about half a minute when it goes while the app is open. The app keeps trying and reconnects by itself, also when the server closed the connection before it was secure.
- **Client:** A chat says when its server can't be reached, and a message that can't go keeps its text and says why. It asked to choose a model.
- **Server:** A provider set up in Pi's `models.json` or by an environment variable counts as connected and says where its key comes from. One with an address of its own shows whether it answers. The app asked for an API key although the provider worked.
- **Client:** **Remove Server** now signs the device out on the server too. If the server doesn't answer within two seconds, it is removed from the device anyway, and the app says where to end the sign-in.
- **Client:** A new pairing is saved as soon as the server grants it, and stays. A lost connection or a restart just after pairing no longer leaves the app unpaired while the server lists this device.
- **Client:** Pairing again with a server you know says so when this device cannot save the new pairing. It said "Connected" and kept the old one.
- **Server:** A durable `ask` call that leaves out a question's `id` or an option's `value` no longer fails: questions are keyed `q1`, `q2`, … in order, and an option's value is its label.
- **Client:** Relaunching with a chat open shows that it is connecting until an attempt really fails, instead of flashing "Is Offline".
- **Client:** Buttons above the composer, such as Subagents, stay in reach while an agent's question is open.
- **Client:** Provider names are no longer cut off when there is room, and empty lists show their title and description on separate lines.
- **Client:** A deleted chat, or a chat of a workspace deleted on this device, no longer shows without its lock: not in **All Sessions**, not in an open search, and not when the app starts while its server is away.
- **Client:** A session deleted while the app was in the background or offline no longer lingers in the session lists as Working.
- **Client:** Text you change in the bar that describes a change stays there while its request is being sent. It was cleared when the request went out.
- **Client:** An open drawer above the composer comes back after you answer an agent's question.
- **Server:** In the Git panel, a changed file with a space or an accented letter in its name, or a renamed one, opens its diff instead of "File not found for review". A renamed file shows the lines that changed, not the whole file.
- **Server:** A commit's diff of a file over 256 KB keeps removed lines that start with `-- ` and added lines that start with `++ `, such as SQL comments.
- **Client:** Ending a Live Voice call turns the microphone off at once, also while the connection is being restored.
- **Client:** A `topojson` map opens full screen as a map instead of an empty page, and exporting a page with a map no longer hangs when the map's tiles don't load.
- **Server:** A session mirrored from a terminal no longer shows "Working" forever after its connection drops or goes silent during a run. It goes idle within a minute, and shows the real state again when the terminal returns.
- **Client:** When the server refuses to create a workspace, the app says why. The sheet stayed open without a word.
- **Client:** **New Workspace** says when it can't look for folders on the server, with the reason.
- **Client:** The sheet that asks to approve a new device shows its source, code and time left without scrolling, also at the largest text sizes, and ignores taps in its first half second.
- **Client:** Opening an unusable pairing link while another pairing waits for approval no longer blocks every later link and notification until you restart Oppi.
- **Client:** When you open a pairing link while **Add Server**, **Pair Again** or **Enter manually** is open, the wait for approval with **Cancel** is now in front instead of behind the sheet. Once the pairing succeeds, those pages close.
- **Client:** Wrapped Markdown text on plugin pages is no longer cut off in the middle of a line.
- **Client:** A long press on a row of a plugin's page opens the row's menu, as it does on tiles. It opened the row instead.
- **Client:** A file link in an expanded question opens above the question instead of behind it.
- **Client:** Return no longer declines an agent's question when you have not answered it, for example when the question arrives just as you send a message.
- **Server:** In a sandbox workspace, a command run right after the agent edits a file no longer reads, copies or saves that file cut off at its old length. Such a command now starts up to about a second later.
- **Server:** `oppi workspace create` for a sandbox without `--host-mount` creates the workspace's folder. Its first session failed with "Unknown worktree".
- **Client:** A schedule's page keeps up with its runs while it is open: a run started with **Run Now** gets its session link and its result without a refresh.
- **Client:** When the server refuses a schedule's edit, the form scrolls to the reason.
- **Client:** The Schedules list and calendar keep up while they are open: a run that starts, ends or gets its answer on another device shows without a refresh.
- **Client:** In the Schedules week, a calendar event and a run at the same hour no longer print over each other.
- **Client:** The server switcher and the title of **All Sessions** stay in the bar when the server's name is long or the text is very large.
- **Client:** On iPhone, All Sessions keeps its sidebar button when a link or a pairing takes you there from Settings or another page.
- **Client:** Model provider sign-in names the device it runs on: on iPad it now says "Open sign-in page on iPad" and "On this iPad" instead of iPhone.
- **Client:** Queued messages that return to the composer on Stop no longer replace a draft behind an open question or a review comment, and dictation goes on behind them, also when a call or Siri ends it.
- **Client:** "Stopping…" stays under the reply it stops in durable sessions. It moved above the reply when that landed.
- **Server:** In durable sessions, a subagent's answer still reaches the session that started it when the server restarted meanwhile.
- **Client:** A failed subagent no longer keeps a red dot on its thread's strip for days. The dot sits after the working ones and goes once you open the subagent, it runs again, three others end after it, or a day passes.
- **Client:** The thinking button is gone for a model that cannot think. It offered levels that changed nothing.
- **Client:** In an open thread, the row of stopped sessions counts sessions that stopped on an error as errors ("3 Stopped · 1 Error"), as the thread's card does, so the two counts agree.
- **Server:** Opening a tool row that holds a picture shows it once. It appeared twice, under "Images (2)".
- **Client:** Sharing text to Oppi keeps the text when the server creates the chat without sending it, and says how to send it. Before, the sheet closed as sent and the text was gone.
- **Client:** When **Ask Pi** in Shortcuts can't send your message, it says nothing was sent and keeps the message as the new chat's draft.
- **Server:** Dictation and read aloud on xAI check the address you set. A Yuwp address there reads **Not set up** in **About This Server**, with the command that fixes it.
- **Server:** `oppi config set asr.provider` or `tts.provider` to or from `xai` keeps the old settings while another service's address is set, and prints the command that changes both.
- **Client:** A stroke from left to right inside a web page no longer closes it. Back is the button, or a swipe from the screen's edge.
- **Client:** An HTML page in the viewer can no longer get around the block on internet access. Only **Allow Internet** lifts it, for that page until you close it.
- **Client:** Tapping an `oppi://connect` link asks before it pairs, also with **Confirm New Servers** off: anyone may have written it.
- **Client:** Links and pictures in an opened document open from beside that document, also with a line (`x.md:12`), with spaces, or out of the workspace. A link that opens nothing says so in a few words.
- **Client:** What you opened from something locked, such as its Git page, a menu or a full-screen picture, is closed or covered too when the lock is back. A comment, document or drawing you were writing is kept.
- **Client:** With more than one server paired, **Message** and its microphone in All Sessions, and ⌘N, start the chat on the server you are looking at. It could start on another one, where you last worked.
- **Client:** With more than one server paired, the count of working subagents and the Subagents pill no longer stay away after you return to the app.
- **Client:** On an iPad with two panes, ⌘N starts in the pane you are in, and clearing the search in a side pane keeps it clear.
- **Client:** After an unconfirmed send, writing the same words again as a new message sends them. The server could take them for the first try, and the agent never got them.
- **Client:** When you open a pairing link for a server this device is already paired with, the sheet to approve that request opens over the waiting page, so your only paired device can approve itself again.

### Removed

- **Client:** The app's own blank canvas is gone, from the chat's **+** and from the terminal's **Attach** menu. **Annotate** on pictures, pages and attached images stays. On a Pi Roam, a chat has a canvas you share with your agent; an Oppi server has none.
- **Client:** The Mac Catalyst version of Oppi announced earlier is no longer planned; it was never released. On a Mac with Apple silicon, the iPad app runs as it is. Run the server there with `oppi server install`.
- **Server:** Pane layout files are gone: `oppi layout`, `GET /workspaces/{id}/layouts` and `.oppi/layouts/`. The app never opened them; panes, pins and `oppi://` links are unchanged.
- **Server:** `PUT /server/features` refuses the names of switches that no longer exist, such as `agents` and `skills`.

### Migration notes

- **Compatibility:** Pi Roam needs iOS app 1.3.0 and the plugin `oppi-roam`. An older app can't send messages there and is told to update. App 1.3.0 works with `oppi-server` 0.57.0 and newer, and is the last app that works with an Oppi server; asking again when a provider moves, or at a model switch, needs `oppi-server` 0.61.0 as well.
- **Server:** Going back to 0.60.0 is not clean for code mode scripts that were waiting: their time limit no longer ends them, and some wait until you press Stop.
- **Server:** A classic sandbox loads an extension that only its workspace brings when `sandboxConfig.hostExtensions` lists its ID ([Host extensions](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/sandbox.md#host-extensions)). Install packages that the workspace lists on the server yourself; a warning in the session names them.
- **Server:** In a project you marked not trusted, global MCP command servers start in a folder of Oppi's own. For a server that needs the project's folder, trust the project or set an absolute `cwd` ([Project trust](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/mcp.md#project-trust)).
- **Server:** Lists of prompts, skills and extensions show what is installed. A missing package of a trusted project is installed when a session starts there. A project's `mcp.json` can have at most 1 MB.
- **Server:** A relative path in Pi's `npmCommand` now counts from your home folder.

## [0.60.0] - 2026-12-15

Target: iOS `1.2.1` Build `65`, `oppi-server@0.60.0`, and `oppi-mirror@0.60.0` (Pi and pi-durable 1.10.0).

Cohere Nano dictation re-reads each phrase when you pause, keeps its live words grey until the final pass, stops transcribing in pauses and makes up fewer words over background noise, and the ready haptic comes as soon as the microphone delivers audio. Session rows are denser, photos line up with your Chat-style bubble, and jump to bottom reaches the end of long chats. Plugins can add their own slash commands, Rex panes wait for Oppi's own Tailscale instead of falling back to SSH, a fresh server on a tailnet with HTTPS certificates pairs over Tailscale by itself, and the server runs on Pi 1.10.0.

### Added

- **Server:** Plugins can declare slash commands (`defineCommand` in `oppi/v1`). A durable session lists its plugins' commands in the composer and expands `/name args` into the prompt the plugin returns. The built-in plugins declare none, so a command such as `/handoff` comes from your own plugin.

### Changed

- **Client:** In the Chat style, photos on your messages line up with your bubble's right edge. One photo shows larger; several share a row that scrolls sideways from the right when they do not fit.
- **Client:** While Cohere Nano dictates, the words it adds show in soft grey with no blue box; the final pass turns them solid and marks the words it changed. Apple's on-device engine keeps its blue box.
- **Client:** Cohere dictation re-reads each phrase when you pause: it replaces that phrase's live words with a fuller pass and turns it solid, while later words stay draft. Stop still runs the final pass over the whole take.
- **Client:** Cohere Nano stops transcribing during pauses in speech and keeps the first words after one, makes up fewer words over background noise, and writes no Japanese or Korean letters into live text unless the take's languages include Japanese or Korean.
- **Client:** The dictation ready haptic comes as soon as the microphone delivers its first audio, instead of after at least 100 ms.
- **Compatibility:** The installer now refuses `oppi-server` older than 0.57.0, the app's floor, instead of 0.54.0.
- **Docs:** Get started now leads with the Tailscale quick path, puts same Wi-Fi and its restart second, explains the app's **Enter manually → Link** field, and lists `openssl`, Linux lingering, and the iOS Local Network setting.
- **Server:** `oppi extensions disable` on one of your plugins now unloads its code until re-enabled. A plugin that crashes the server is turned off on restart with a push alert and `/server/info` warning, Agents naming held-back plugins refuse to start, and `OPPI_SAFE_MODE=1 oppi serve` skips your plugins.
- **Server:** Runs on Pi 1.10.0, adding GPT-6.3 Astra (`gpt-6.3-astra`) on OpenAI and OpenAI Codex. Code mode no longer waits for MCP servers that are still connecting: a call waits for the server it names. Extensions no longer see the previous model after a switch; `AGENTS.md` files and extensions no longer load twice.
- **Client:** Session rows show the time and status at the cost line's size and have less padding, so the list shows more sessions.
- **Client:** Terminal **Dictate** now collects speech in a growing bubble above the bar with final-pass highlights, **Show**, and **Undo**, instead of typing into the shell while you speak. After stopping, tap **Insert** (no Return), **Send**, **Copy**, or dismiss with **Undo** ([Terminal](docs/terminal.md#type-and-touch)).
- **Client:** What's New shows once per page: a later TestFlight build that keeps the same page does not show it again.
- **Server:** Oppi-managed worktrees now inherit the saved project trust decision of their workspace's main checkout instead of asking again. When a session starts untrusted and skips protected project resources, it shows a session warning listing what was not loaded. See [Project trust](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/mcp.md#project-trust).

### Fixed

- **Server:** A code-mode script in a durable session can call `ask`. The one-ask-per-turn rule applies only to the model's own calls, so each script call shows its own card.
- **Client:** Pulling down a plugin page in a chat drawer no longer fires pull-to-refresh and its haptic over and over. Drawer pages update live and have no pull-to-refresh; full-screen and pane plugin pages keep it.
- **Server:** `oppi config set` prints the restart hint for settings that need one in human output too, and every message that points at `oppi config set host 0.0.0.0` now includes `oppi server restart`.
- **Server:** `oppi doctor` fails when no address a phone can use exists (no `host`, no `publicUrl`, and no Tailscale HTTPS name on a bind that serves the tailnet), with the same exact steps `oppi pair` gives. A loopback bind no longer claims a `*.ts.net` address, and a server with paired devices warns instead of failing because they keep the address they paired on.
- **Server:** The installer shows the pairing QR only when `oppi pair` can mint one, otherwise the exact steps. On Linux, only an SSH-only install with no local session fails for lingering; every other install warns with the same `loginctl enable-linger` command. `oppi server install` warns instead of aborting when Tailscale is down and its saved certificate is unusable.
- **Client:** Jump to bottom in a long chat lands on the last row, also while a turn is running, instead of stopping short of it.
- **Server:** Pi `enabledModels` patterns now scope only the providers they name. Models from a provider without a matching pattern, such as one connected after the patterns were set, appear in the model picker and can be selected without editing Pi settings. A new session starts on Pi's starred default when its provider is one of them.
- **Client:** Opening a Rex pane on a saved host whose Rex serves on Tailscale waits a few seconds for Oppi's own Tailscale to connect, instead of falling back to SSH and Face ID, as it did after returning to the app.
- **Server:** Server dictation keeps more of a long take. xAI no longer repeats words or drops the start of a take, a lost xAI or Yuwp connection keeps what was already heard, OpenAI-compatible uploads retry brief errors, and Chinese and Japanese pieces join without stray spaces.
- **Client:** Session rows draw a saved Agent's Genmoji or imported picture on the first frame again, including after a relaunch, a reconnect, or returning to the app, instead of showing the person symbol until it loads.
- **Server:** A fresh server on a tailnet with HTTPS Certificates on enables `tls.mode=tailscale` by itself and `oppi pair` gives a `*.ts.net` invite. A server still on the self-signed mode its first run chose switches on a later start once certificates are on, on the default bind with no device paired or invite pending. A mode you set, or a paired device, stays.
- **Client:** The in-app Tailscale connection is now built with Go 1.27.5 and an updated `golang.org/x/net`, fixing published security advisories in Go's `net/http`, `encoding/json` and `mime/multipart` and in IDNA handling.

## [0.59.0] - 2026-12-10

Target: iOS `1.2` Build `63` (the first App Store release), `oppi-server@0.59.0`, and `oppi-mirror@0.59.0` (Pi and pi-durable 1.9.1).

Oppi adds on-device Cohere Nano dictation on iPhone and iPad (an optional download) with live text, automatic language detection, and mixed-language takes, and shows final-pass changes as a word diff with Show and Undo. It offers more ways to reach your server: a control server you host, such as Headscale, for the built-in Tailscale, and WireGuard through Oppi's own tunnel while Oppi is open. A device pairs by code without a link, and a server that revokes a device shows "Not Paired" with Pair Again. A run that fails on its model offers Switch model…, an Agent can list fallback models, and a session that stopped on an error waits in Your Turn until you dismiss it. Reconnecting and opening chats transfer less data through compressed JSON responses, cursor-resumed app events, and preview-first durable tool outputs, while sleeping servers wake on their own and restarted servers accept connections right away. The server runs on Pi 1.9.1 with native Google AI Ultra sign-in, and Model Providers and the Model Picker clarify quota status and pace. Rex panes share one agent registry, track unseen results, and run `agy`, `claude`, and `pi` from a brief that reports back. Plugin views can message their agent, a plugin can load only for the Agent that names it, plugins can keep a chat awake for their own tasks, dictation starts more reliably, tables sort by value kind, and hosted servers gain durable-only mode, state-store sync, and OpenAI-compatible voice hosts.

### Added

- **Client:** **Cohere Nano · 8-bit** dictates on an iPhone or iPad with enough memory after a 916 MB download (548 MB on the device) in [Settings → Voice & Dictation → On-Device Model](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/settings.md#voice--dictation), with live text, automatic language detection, and takes that mix Chinese, Japanese, or Korean with another language. Otherwise Apple dictates.
- **Client:** When dictation's final pass changes the words you saw while speaking, the composer marks them (new words in green, removed words struck through) and offers **Show**, the final text as a word diff, and **Undo** to go back to the live text. **Settings → Voice & Dictation → Show Final-Pass Changes** turns this off.
- **Client/Server:** **Settings → Tailscale → Control Server** connects Oppi's in-app Tailscale node to a self-hosted control server (such as Headscale), learns its MagicDNS suffix, and routes matching servers fail-closed; the server accepts that suffix for invites, TLS, and pairing. See [Headscale](docs/onboarding.md#headscale-or-another-control-server).
- **Client:** **Settings → WireGuard** adds WireGuard configurations on iPhone and iPad by paste, QR code, or `.conf` file. A server uses one picked in **Server Settings**, or one whose `AllowedIPs` holds the address you pair at (a full-tunnel `/0` one asks first), fail-closed. The tunnel stops while Oppi is suspended and reconnects when you return.
- **Client/Server:** A device can pair from a code instead of a link: `oppi pair --code` prints a 12-character code (one device, or up to 10 with `--max-uses`), and **Set Up a Computer → Enter Manually** takes the HTTPS address and that code. Minting one needs an origin the phone trusts (`publicUrl`, Tailscale TLS, or a manual certificate). `oppi devices list` shows a real last-seen time.
- **Client/Server:** A durable run that fails on its model offers **Switch model…**: the session switches to the model you pick, says so in a **Switched to** row, and answers the failed message. An Agent's **Fallback Models**, set in **Edit Agent**, switch on their own after a quota, rate limit, or 429, each once per request. See [Sessions](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/sessions.md#when-a-model-fails).
- **Client/Server:** A top-level session that stopped on an error waits in **Your Turn** with the error's first line until you dismiss it: **Dismiss** on a swipe, `oppi session dismiss`, or `POST /sessions/{id}/dismiss`. A subagent's stopped error counts as an error on its thread strip, and the Subagents view's **Dismiss** clears it. Errors from before this update are dismissed once.
- **Client:** Rex panes that finish or error in the background now keep an unseen dot until you open them, and `oppi://terminal/rex` links accept `?server=<id>` to open a pane on a specific paired server.
- **Server:** `rex-panes` knows `agy`, `claude`, and `pi`: `rex_start` launches one with a `brief`, a `model`, or the opt-in `unattended` flag, and a report (the brief's, or `rex_send` with `report: true`) posts the turn's answer, read from the agent's own transcript, to the chat. A finished pane closes itself, leaving a resume command, only when its answer is confirmed and nobody is attached. See [Rex Panes](server/plugins/rex-panes/README.md#harness-adapters-and-launch-briefs).
- **Server:** A **Rex Panes** row shows its program's status message and, opened, its **Result**, model and context use, and a **Details** page with the brief, the conversation's turns, the launched command, and a **Resume** command once it ended.
- **Client:** The new workspace **Sandbox** switch shows only when the server's host has QEMU, so a hosted server no longer offers sandbox VMs it cannot boot. The empty Terminal and Rex pages say they connect from this device to your own computer.
- **Server:** A **Provider Sign-In** switch in Server Settings (`features.providerAuth`) turns off sign-in, API keys, and sign-out for a server whose providers are set up outside Oppi, and ends sign-ins still running; **Model Providers** then says so instead of offering **Connect**.
- **Server:** `oppi config set profile durable-only` runs a server with only durable sessions, for a cloud deploy: Classic, Incognito, and Oppi Mirror are turned off and refused, terminal Pi sessions import as durable copies, Pi extensions without a plugin leave the extension list, and nothing is deleted. See [Durable-only servers](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/sessions.md#durable-only-servers).
- **Client:** Against a durable-only server, the app hides the Classic and Incognito pills, the Engine constraint, the Durable Sessions switches, and Resume and fork on classic sessions.
- **Server:** A terminal Pi session can be imported as a durable session: its messages, tool calls, diffs, images, and compactions come in as finished history, and your next message continues it. Pass `--engine durable`; durable-only servers always import this way, other imports stay Classic. See [Sessions](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/sessions.md#import-a-terminal-pi-session).
- **Client:** Lists written as HTML (`<ul>`, `<ol start>`, `<li>`) draw as bulleted or numbered lines, in chat text and inside table cells, instead of the raw tags. Items may leave off `</li>`, and nesting indents up to three levels.
- **Server:** Server dictation can use any OpenAI-compatible transcription host with `asr.provider: openai`. Its key and base URL come from a Pi model provider (`asr.modelProvider`, such as `openrouter`), or from a keyless local `asr.sttEndpoint`; text appears after each pause. See [Dictation / ASR](server/docs/asr.md).
- **Client/Server:** A plugin view can set a page `note`: one plain sentence the app shows as a caption under the bar, on the full page, an iPad pane, and a chat drawer. See [Views](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/views.md).
- **Server:** The built-in `fresh-start` plugin gives an Agent that names it a `fresh_start` tool: it continues in a new model context of the same chat, carrying its hand-off and every message it has not answered yet. The chat shows a **Fresh start** row with the hand-off instead of a message from you. See [Settings](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/settings.md#extensions).
- **Client/Server:** A chat view's action can send its agent a message with `conversation.submit({ text, requestId }, context)`: it wakes a stopped session, queues behind a busy one, and sends once per `requestId`. The model sees it marked as from the view, and the app draws it as a message from the view, not as yours. See [Chat views](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/views.md#rules-for-chat-views).
- **Server:** A plugin declared with `defineExtension({ selection: "named" })` loads its tools and chat views only in sessions whose saved Agent names it, never in plain sessions or in children that copy their parent's plugins; turning it off still removes it everywhere. See [Plugins](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/plugins.md#loading-rules).
- **Client:** **Settings → Storage & About → Acknowledgements** lists the third-party notices the app carries, for its dictation engine, terminal, Tailscale, charts, fonts, orbs, and logos, and opens each one.
- **Server:** Plugins can call `declareWakingTask` from `oppi/v1` so a live task of that kind keeps its chat awake until it ends; Stop aborts it. See [Plugins](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/plugins.md#keep-the-session-awake).
- **Server:** Plugins can add a pin with `oppiHost().pins().add(target, { label? })`, checked as `oppi pin add` checks it, including a plugin's own chat view. See [Plugins](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/plugins.md#pin-something).
- **Server:** `oppi session import <path-or-id>` turns a Pi session you started in a terminal into an Oppi session, the same import a workspace's list offers. It takes `--workspace`, `--worktree`, `--name`, `--model`, and `--engine`, prints the session id, and returns the existing session when the file is already imported. See [Sessions](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/sessions.md#import-a-terminal-pi-session).
- **Server:** `OPPI_STATE_STORE_URL` keeps a server's state in a state store, for a disk that does not last: durable chats write there as they go, and the chat list, Agents, schedules, pins, workspaces, settings and paired devices, plugin data and attachments are copied there and back on a new disk. See [State store](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/server-admin.md#state-store).

### Changed

- **Client/Server:** Runs on Pi 1.9.1, adding native **Google AI Ultra** OAuth sign-in (`google-ai-ultra`, including Gemini 4 Neon) with the Google icon, blue accent, and **Google AI Ultra** label. Short Gemini model names now keep their `gemini-` prefix in session controls and audio playback.
- **Server:** JSON HTTP API responses of 1 KiB or larger are now compressed with Brotli or gzip when supported by the client, reducing wire size across session lists, diffs, files, and metrics.
- **Client/Server:** Returning to the app after a short drop or time in the background now resumes the event stream from a cursor (`appEventStream` v2) and replays missed updates instead of reloading the session list and pending pairing approvals each time. Older clients and servers fall back to a full reload.
- **Client/Server:** Opening, reconnecting, or paging back in a durable chat now downloads short previews of finished tool outputs (`conversationStream` v3) and loads the full text when you expand or copy a row. A row showing only a preview says so, and a tap retries a failed load. Older apps and servers stay compatible.
- **Client/Server:** **Model Providers** shows a usage state for every connected provider, grey guidance notes, **Reset — refreshing** past reset, and **Usage as of** from the oldest reading; signed-out readings are no longer cached. Pace reads Ahead of, On, or Behind pace in the app and `oppi quota`. See [Provider quotas](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/provider-quotas.md).
- **Client:** **Model Picker** provider section headers now use larger primary-color Dynamic Type titles, 16 pt provider icons, clearer spacing between providers, a 44 pt minimum tap target, and Dynamic Type quota pills that re-measure cleanly when usage loads.
- **Client/Server:** Rex coding-agent detection now shares one registry across Rex lists, agent keybars, Send/Stop controls, comment delivery, and `rex-panes`: adds **Kilo** and unifies `agy` (Antigravity) and **Vibe**, while **Herdr** keeps plain shell keys.
- **Client:** A message an agent sends with the notify tool now shows as a banner, with your usual notification sound, even while its chat is on screen. Other session alerts stay quiet while you are in that chat.
- **Client:** The chat title no longer shows **Durable** beside a durable session's name, so the name has more room. The **∞** in the session list still marks durable sessions.
- **Client:** In the Chat style, a subagent's report is one line of its sender, whether it finished or failed, and its first line, and a finished compaction is one line. Tap either to open it in place; an opened card shows its whole text.
- **Server:** A **Run failed** card shows the first line of its error, such as a provider's 429 message, as its status instead of a reason code like `model_error`.
- **Server:** The **Subagents** pill stays after every child finishes, as a quiet grey `N done`, so finished children stay one tap away. It also lists sessions launched with the chat as their parent (`oppi agent launch`, `oppi session create` from inside a chat), not only children of the `subagent` tool.
- **Server:** The ask tool now tells agents to ask about approvals and real trade-offs and decide the rest, and a backgrounded job's notice asks the agent to hold an answer that depends on the job's result.
- **Server:** After a restart the server accepts connections right away and brings sessions that were open back in the background, several at a time. Opening or messaging one of them brings it back first instead of waiting for the rest; until then it shows as starting.
- **Client:** Table headers sort by what a column holds: sizes, money, durations, month-name and locale dates, relatives like "yesterday", percentages, versions in a version column, ticks and yes/no. A cell that leads with a value ("83 (Dec 1)") sorts by it; unrelated short values offer no sort; the header rule is thinner.
- **Server:** Read aloud's OpenAI-compatible backend is now `tts.provider: openai` and streams `pcm` as the host returns it, using a Pi model provider's key and base URL (`tts.modelProvider`) or a keyless local `tts.endpoint`. `tts.responseFormat: "wav"` supports hosts without `pcm`; cloud hosts need `tts.model` and usually `tts.voice`. See [Voice](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/server-admin.md#voice).
- **Client:** **Server Settings → Remove Server** now says, before you confirm, that this device will need a new pairing code or link to reconnect.
- **Server:** `terminal.hostShell` (default `true`) says whether this host has a shell paired devices can reach. `false` hides the folder Terminal entry points in the app but is not an access control.
- **Client:** **Settings → Voice & Dictation** offers **Server** only on a server that can take dictation; a server without it shows **On-device**, and the chosen on-device model dictates; a saved **Server** choice returns when a server offers it again.
- **Client:** While you dictate into an empty message, the composer's placeholder reads **Listening**.
- **Client:** Dictated text no longer gets an orange underline while you speak; the final-pass marks are its only highlight.

### Fixed

- **Client:** Dictation starts faster and more reliably: early readiness replies no longer race to a timeout, Dictation Dictionary lookups are bounded (and skipped when send consent is off), iOS Bluetooth headset setup ignores early category changes, and switching chats while dictating to the server no longer ends the take.
- **Server:** Streaming STT caches engine model info off the startup path, OpenAI-compatible dictation keeps short words (at least 80 ms) on stop with concurrent in-order uploads and a 10 s stop-drain limit, and xAI dictation reports committed/active splits and incomplete takes cleanly.
- **Server:** Streaming STT gives a long take more time to finish when you stop (3 s plus a fifth of its length, up to a minute) instead of cutting it off at 3 s and marking it incomplete.
- **Client:** When a headset or another app takes the microphone during dictation, or the microphone is muted, a **Dictation stopped** notice says so and that what you said so far was kept. Before, the take ended with no notice. With banner call alerts, an incoming call ends the take only once you answer it.
- **Client:** Tapping the text field or leaving the chat while you dictate ends the take as **Stop** does and keeps its final text, instead of cancelling it. A lost microphone route or a failed speech engine also ends the take as **Stop** does.
- **Client:** Dictation takes its language from the keyboard on screen when the take starts, in the terminal too, instead of from a keyboard used earlier.
- **Client:** Dictation with AirPods starts at once instead of waiting up to about 2 seconds for the headset, and uses the headset once it connects instead of sometimes falling back to the built-in microphone.
- **Client:** A chat reply whose pictures load smaller than their placeholders shrinks to fit them, instead of leaving blank space at the bottom of the chat. A picture whose label is a number under 16, such as `![1](shot.png)`, shows at its usual size with that number as its label, instead of a few points wide.
- **Client:** A terminal in a pane (a Rex pane, a folder terminal, the chat's Terminal) resizes its program after a divider drag that pauses before you let go, such as dragging the pane to fill the window. Before, the program kept its old rows and the rest of the pane stayed empty, even after the keyboard hid.
- **Client:** Dictating a terminal comment on iPad no longer lifts the terminal's bottom bar, leaves the terminal keyboard behind it, or leaves a stray Dictate bar in the corner; staged **Send** and **Paste** now show icon-only buttons so **Paste** no longer wraps.
- **Client:** **Settings → Experiments** hides **Live Voice** (and stops counting it in the Experiments summary) when no connected server supports a voice backend, restoring it when a server does.
- **Client:** A paired server waking from sleep now connects on its own: while the app is open it retries every few seconds for about 90 seconds, and the session list, sidebar and other pages say "Connecting to Studio… (waking up)" (with your server's name) instead of showing saved data until you pull to retry.
- **Client:** Plugin pages such as **Server Metrics** reconnect after the network changes (Wi-Fi to cellular or Tailscale) or the server restarts while the app is away, instead of spinning until the app is relaunched.
- **Client/Server:** A server that no longer accepts this device (store reset or revoked) now shows "Not Paired with …" with Pair Again on the session list, sidebar, Pinned, plugin pages, iPad panes, the server row and above a chat, instead of loading forever or "Pull to retry". A rate limit or server restart never shows it.
- **Client:** With **Confirm New Servers** on (the default), pairing on an iPhone or iPad with no passcode now asks you to confirm trust in Oppi instead of failing on a passcode prompt iOS cannot show. Declining says nothing was sent and offers **Retry**; for a server whose identity changed, **Trust** is not the default button.
- **Client:** A Markdown table cell that ends in `<br>`, or holds an `<ol start>` with a huge number, no longer crashes the app.
- **Client/Server:** A package with only a plugin (`server.ts`) is now selectable in a durable Agent's plugin list, and the editor marks those rows as needing Engine: Durable. The Classic engine cannot load a plugin, so leaving Durable drops them from the selection.
- **Server:** A failed `bash` row shows its exit code (`exit 2`) instead of `exit ?`, in live chats, history and imported Pi sessions.
- **Client:** Taps register in the guided composer's field while its sheet sets up; before, the first taps did nothing.
- **Client:** Lists, including a chat's Jobs drawer, settle a row whose height wavers by a screen pixel instead of laying it out again and again, which is meant to stop the crash some iOS 27.3 devices hit when tapping a running job. A list given the same section or row twice shows it once instead of crashing.
- **Client:** Picture in Picture starts for a live stream with no sound, such as an ffmpeg test pattern. Before, tapping its button in the stream viewer or a live view's menu did nothing.
- **Client:** A PDF opens at the top of its first page instead of part-way down it.
- **Client:** A **Pinned** tile for a file with no preview no longer downloads the file again every time it is drawn.
- **Server:** Turning a plugin on or off with `oppi extensions enable|disable` or **Extensions** now applies to an open durable session at its next `/reload` (**Reload** in a chat's Context panel), not only once the session reopens. A plugin turned off no longer keeps running, or showing its UI, in a reloaded chat.
- **Client/Server:** **Share Session** appears in a chat's title menu only when the server can publish a share (GitHub CLI installed and signed in), and a failed share shows the server's reason instead of "Something went wrong".
- **Client:** Sorting a Markdown table by tapping a column header no longer snaps it back to its first column, so a sort keeps the column you scrolled to.
- **Client:** In the Chat style, a **Worked** row's icon lines up with its text, as on the other one-line rows, instead of sitting below it.
- **Client:** In the Chat style, an answered question's "1 answer · show question" line stays on one line after you open and close the question, instead of wrapping a character or two per line.

### Removed

- **Protocol:** `baselineText` in review and session diffs is always `""`, and `recentCommits` in Git status is always `[]`. Both are kept so older apps still decode; diffs come from `hunks`, and commit history from `/git/graph`.
- **Server:** The unsupported `tls.mode` value `cloudflare` is gone; a config that still sets it now fails validation as an unknown mode. Terminate TLS at your reverse proxy and set `publicUrl` plus `proxy.trustedPeers`.

### Migration notes

- **Compatibility:** Build 63 works with `oppi-server@0.57.0` and later, and with newer server protocols. Code pairing, Headscale suffixes, Google AI Ultra sign-in, event cursor resume, lean tool previews, quota and page notes, capability switches, "Not Paired", **Switch model…**, Fallback Models, and **Dismiss** need `oppi-server@0.59.0`.
- **Server:** An existing `tts.provider: http` migrates once to `openai`, and its endpoint becomes the OpenAI-style base URL (`/v1` is added when missing). It keeps `responseFormat: "wav"`, so it requests the same WAV audio as before; `http` is no longer read, so a hand-written config with `provider: http` fails validation with the new allowed values.

## [0.58.0] - 2026-12-03

Target: iOS `1.1.2` Build `61`, `oppi-server@0.58.0`, and `oppi-mirror@0.58.0` (Pi and pi-durable 1.8.0).

Pinned becomes a server page: pins sort into groups and segments, Markdown and Org pins preview their page, and `oppi pin` lets an agent pin for you. The terminal takes comments the way chat text does, gains key swipes and holds for Ctrl-C, Esc Esc and Shift-Tab, and reads more easily. Rex Panes becomes a built-in plugin, plugin views gain sections, tiles, row images and swipe actions, and the Jobs drawer no longer crashes the app. The server runs on Pi 1.8.0, which migrates durable session stores so that 0.57 cannot read them: update forward only.

### Added

- **Client/Server:** **Pinned** sorts pins into groups, each drawn as tiles or rows and folded on each device, and segments of groups with a switcher. Move pins with **Move to Group** or by dragging in **Edit**; `oppi view run oppi.pinned` changes groups and segments from the command line. See [Pins](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/sessions.md#pins).
- **Client:** **Pinned** tiles for Markdown and Org files show the top of the page and the file's own summary line (Org `#+SUMMARY:`, Markdown front matter `summary:`), else when it last changed. A tile never loads a page's live data. Org files get their own icon. See [Pins](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/sessions.md#pins).
- **Server:** `oppi pin` lists, adds, renames, moves, and removes the pins in the app's **Pinned** list from the command line, so an agent can pin a file, folder, web page, session, or `oppi://` link for you. See [Pins](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/sessions.md#pins).
- **Client:** Comment on terminal output as on chat text: select text, choose **Comment**, and the bar's **Send** sends the staged comments to the coding agent in front, or pastes them elsewhere. Where a program takes the mouse, a drag it copies (Claude Code) offers **Comment**; else use **Select Text**. See [Comment on output](docs/terminal.md#comment-on-output).
- **Client:** On the terminal keyboard, swipe up on Esc, Ctrl, or Tab for Esc Esc, Ctrl-C, or Shift-Tab, or touch and hold Esc, Ctrl, Alt, or Tab to pick from Ctrl-D and the program's own keys. Double-tap Ctrl or Alt to lock it on. See [Terminal](docs/terminal.md#type-and-touch).
- **Server:** New built-in plugin `rex-panes`, off by default because it needs Rex: a durable chat runs agents, shells or any command in Rex panes, types into them, reads them, and waits out an agent's turn. Its **Rex Panes** pill follows Rex live; rows show each agent's mark and open its pane, and ended ones fold away. See [Settings](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/settings.md#extensions).
- **Server:** In durable sessions, `subagent` spawn takes a `workspace` (id or unique name), so an agent can start children in another host workspace. The child runs in that workspace's folder, or in a worktree with `worktree`, and still reports to its parent's Subagents pill and answers `send`, `wait`, `stop` and `list`. See [Sessions](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/sessions.md#composer-pills-subagents-jobs-and-live).
- **Client:** A durable chat can show up to 3 suggested next messages as chips above the empty composer while it is idle. A tap puts the text in the composer to edit; it never sends. Typing or sending hides them.
- **Server:** New built-in plugin `composer-suggestions`, off by default: after each reply it asks a small model of your own provider for short next messages and shows them above the composer. See [Settings](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/settings.md#extensions).
- **Server:** Plugins can fill a chat's composer suggestions with `oppiHost().composerSuggestions(api, context).set(items, { after })`; the next message takes them down. See [Plugins](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/plugins.md#suggest-next-messages).
- **Server:** Plugins can ship PNG or WebP images with `defineImage` and show them as icons on their view rows. The server keeps them while the plugin is loaded. See [Views](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/views.md#images).
- **Server:** An extension that streams a provider itself can report the prompt it sends (`oppi:provider-prompt:v1`), with each section filed under the group that adds it, so the Context panel lists every part of the prompt once, with its source and size, instead of the prompt Pi built before the rewrite. See [Provider prompt](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/index.md#provider-prompt).
- **Client:** A session whose provider rewrote its prompt now says who did it, "Rewritten by …, not reported", instead of "Not recorded: … overlay", and shows the reported sections in their own groups when the extension sends them; the window's System prompt figure counts them.
- **Client/Server:** Plugin views can group items into folding sections drawn as tiles or rows, with menus on a section's heading and on each item, Edit to drag items between sections, and a switcher between pages; the app keeps folds and the chosen page per device. See [Collections](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/views.md#collections).
- **Server:** An action a plugin view's menus or items offer says `entry: true`, and then runs only for the row or section that offers it, with the values that entry carries, on every page of the view; a page whose button, switch, choice, bar item or submit names one fails with the reason.
- **Server:** `oppi view run <view> <action>` runs a view's action as a tap does, and `oppi view show --json` prints the page with its ids. Plugins keep state for the whole server with `defineServerDoc`. See [State for the whole server](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/plugins.md#state-for-the-whole-server).
- **Client/Server:** A plugin page's item can say what it names is gone (`gone`): it draws dimmed, and a tap runs its own action, such as Remove Pin, after asking. An item can also let a web page's own title replace its `title` on a tile (`titleFromLink`). See [Views](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/views.md).
- **Client:** A plugin page's item that opens a file, folder, web page or chat leads its menu with **Open**, or on a wide iPad or Mac window **Open in New Pane** and **Open in Pane**, and drags into a pane, as a pin does. Drawn as a row, an item that opens a file shows the file's summary under its title, as its tile does.
- **Client:** Swipe a row in a chat's **Subagents** drawer to stop a child or dismiss its failure, or a **Rex Panes** row to close its pane, then remove the ended row. On a Mac, right-click the row.
- **Server:** Plugin views can give item rows swipe actions (`actions`), which run the view's own actions with the row's values. The app shows them on a swipe and in the row's context menu. See [Views](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/views.md#rows-for-running-work).

### Changed

- **Client:** In the terminal, a hold-and-drag selection no longer copies when you lift your finger. It stays marked and opens a menu with **Comment** and **Copy**.
- **Client:** The terminal reads more easily: characters sit at the font's own spacing (about four more columns on a phone), the grid keeps 8 pt clear of each side, and without a host palette the 16 terminal colors follow the Oppi theme with readable greys. A reconnected terminal opens at its screen's size.
- **Client:** A thinking row that is still streaming costs less main-thread time per update, so chat stays smoother while the agent thinks.
- **Client:** Rex lists and Rex terminals now work with Rex API revision 24. Panes detached from every window show under **Detached**, a pane's running program updates as it changes, and Rex errors name the Rex version and API revision. Rex prompts Oppi cannot show no longer leave scripts waiting.
- **Client:** An `oppi://terminal/rex` link, such as a row in the **Rex Panes** drawer, opens that pane's terminal directly. The host's Rex screen no longer opens first, and Back from the terminal returns to where you tapped the link.
- **Client:** The **Rex** screen leads each pane with the mark of the coding agent running in it (Claude Code, pi, Codex, and others Rex reports), its title, folder, and status. A heading names the machine with its account and route, and a session with no panes is one line instead of a card.
- **Server:** Runs on Pi 1.8.0. Sessions now retry Amazon Bedrock "Too many tokens" throttling, Google `MALFORMED_RESPONSE` stops and `upstream SSE stream failed` gateway errors on their own, and Pi's MCP client also talks to servers that only speak the stateless 2026-07-28 revision.
- **Server:** A working subagent's row in the Subagents drawer no longer shows a Stop button; swipe the row or open its menu to stop it. A failed child's Dismiss is offered the same way, not as a button.
- **Server:** Durable sessions send their system prompt in one order: Pi's prompt, AGENTS files, the Agent's instructions, Skills, Oppi's texts and plugin guidance, then the working directory. Older durable chats switch once, when next opened. The Context panel shows `APPEND_SYSTEM.md` and the Agent's instructions as separate rows.
- **Server:** Loading a chat's history serializes and compresses each trace page once instead of twice, so long chats open with less server work.
- **Server:** A plugin page draws tiles from a section with `layout: "tiles"` of item rows instead of the `tiles` row kind, which is gone; a tile can have a context menu, and a chat's link draws its session card. `example-shelf` uses it.
- **Client:** Pills above the composer (Jobs, Subagents, now playing, plugin pills) and suggested replies are a little larger on iPad and Mac, and every pill takes taps across at least 44 × 44 points.

### Fixed

- **Client:** The app no longer closes a few seconds after you open a chat's **Jobs** drawer while a job runs.
- **Client:** **Close Pane** on the last open pane beside one collapsed to a strip now opens that pane, instead of leaving an empty window with the strip still showing.
- **Client:** Touching and holding in the terminal opens the full menu, with **Open** and **Copy Link** on a link or path, **Comment**, **Copy** and **Paste**, instead of only **Paste**. In a program that takes the mouse, **Select Text** leads the menu.
- **Client:** Tapping an option on an Ask card now chooses it in one tap, even when the option has a detail page or the question's context is cut off. Only **View details** opens the option's page, and only the expand icon opens the full sheet.
- **Server:** Security: a crafted turn id, upload id, or theme name can no longer make the server read or write files outside the chat's attachment folder, the upload store, or the theme folders. A theme name that does not decode now answers 404 instead of a server error.
- **Server:** Pairing and sign-in routes (`/pair`, `/pair/approval-status`, `/pair/tailscale`, `/auth/challenge`, `/auth/refresh`) refuse browser requests from another website, so a web page can no longer replace a pending `oppi pair` invite or raise approval prompts. `/health` answers only `GET` and `HEAD`.
- **Server:** A subagent started as a saved Agent whose tools name `codemode` now gets codemode even when its parent session runs without it, as `oppi session create --agent` does.
- **Server:** The [`live-browser`](pi-extensions/live-browser/README.md) plugin's Browser view no longer appears in chats that never used a browser. It shows only in the session doing browser work, not under another session's bash or search call, and no longer sends that session's **Live Stream Started** alert.
- **Client:** The chat's expanded now-playing drawer (tap the "Voice reply" pill) is only as tall as its title, lyric line, and playback controls, instead of sometimes filling most of the iPhone screen.
- **Server:** A folder is pinned once: pinning it again by its home path, from a workspace, or through a link keeps the pin you have, and two saved pins of one folder merge into the first.
- **Server:** Plugin screen connections now close cleanly when the server stops or restarts, and count in the server's WebSocket total, like every other app stream.
- **Server:** A device token refresh with a bad signature now uses up its challenge, so each challenge from `/auth/challenge` allows only one signature check.
- **Client:** A Rex pane draws with the colors Rex reports to its programs instead of the Oppi theme, so a program such as pi that chose dark colors no longer paints dark blocks with unreadable text on a light terminal.
- **Server:** Search no longer re-reads a few unchanged session transcripts on every server start. Their modification time was rounded differently when checked and when stored.
- **Client:** A chat no longer reconnects every 45 seconds while a long tool runs without output. The app reconnects only when the server stops answering the connection's keepalive pings.
- **Client:** A photo or file uploading from the composer shows one progress ring on the attachment itself, instead of a ring above the composer plus a bar under the photo. The ring fills smoothly, and a photo's dimming fades away once it has uploaded.
- **Server:** A subagent now reports to its parent once, after its own background work ends, with every answer it gave since its last report in full. A final answer held behind a later one is no longer lost.
- **Server:** A subagent whose worktree was removed (its branch landed, or cleanup took it) no longer repeats the same error in its chat on every reconnect. **Resume** now puts the worktree back at the same path and tells the agent what it was restored from. See [Sessions](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/sessions.md#composer-pills-subagents-jobs-and-live).
- **Client:** A session status from a newer server that the app does not know no longer breaks the session list or that session's chat. The app shows such a session as idle.
- **Client:** Security: with no certificate pin saved, the app no longer falls back to system trust for a server name other than the Tailscale host a LAN shortcut names; it refuses the connection.

### Removed

- **Client:** The app's own Usage screen, kept for servers that do not serve Usage. Usage in the server menu comes from the server from `oppi-server@0.57.0` on; an older server's menu has no Usage.
- **Client:** The pane menu no longer has **Move** or **Reset Panes**, and Undo for panes is gone: the toast after closing or opening a pane, Undo in the Mac menu bar, and the ⌥⇧⌘ arrow shortcuts. Drag a pane's **…** button to move it.
- **Server:** The session stream no longer accepts `client_capabilities`, which no app sent. Layout cards (`layout_proposal`) now go to every session stream; a client that does not draw them ignores them.

### Migration notes

- **Compatibility:** pi-durable 1.8.0 migrates each durable session store to schema version 3 the first time it opens it. An `oppi-server` on Pi 1.7.0 (0.57.0 and earlier) cannot open a migrated store, so a downgrade leaves those durable sessions unreadable. Back up `$OPPI_DATA_DIR/durable/sessions/` before updating. Classic sessions are unaffected.
- **Compatibility:** Build 61 works with `oppi-server@0.57.0` and later. **Pinned**, the Context panel's reported prompt, suggested messages and plugin row images, swipe actions and sections need `oppi-server@0.58.0`. Build 60 on a 0.58 server shows each row of a reported prompt as a "Not recorded" line.
- **Compatibility:** The app's **Pinned** screen now comes from the server. On a server from before this release, the sidebar shows no **Pinned** and `oppi://pins` says to update Oppi there; pinned sessions in the session lists and pinned folders in the File Browser still show.
- **Compatibility:** Staged comments need `oppi-server@0.56.0` or later. With an older server the app no longer folds them into the message text; it keeps them staged and asks you to update the server.

## [0.57.0] - 2026-12-01

Target: iOS `1.1.2` Build `60`, `oppi-server@0.57.0`, and `oppi-mirror@0.57.0` (pi-durable 1.7.0).

Durable chats show their jobs and subagents as chat views in a drawer above the composer, and plugins can add their own. Charts arrive in force: native Vega-Lite with a Vega engine fallback, maps, tables, linked selections, more 3D formats, and live documents that read a plugin's data sources, as Usage and Server Metrics now do. New durable sessions and Agents start as plain Pi, push alerts are encrypted post-quantum, and the app can draw previews an agent asks for. Update the app and the server together: a 0.57 server sends push alerts only to Build 60.

### Added

- **Client/Server:** The 3D viewer opens USD (`.usd`, `.usda`, `.usdc`), `.reality`, STL, OBJ, PLY and Alembic models as well as USDZ, inline, full screen and in the file browser, centred and lit, with the model's size and triangle count. A model's own animation plays and loops, with a pause button. See [3D models](docs/viewers.md#3d-models).
- **Client/Server:** An Ask question can say what it is about, and each option can open a detail page in the reader (screenshots, mockups, file links, diffs) for comparing the options; the `ask` tool takes an optional Markdown `context` per question and `detail` per option. Asks without them look as before.
- **Client/Server:** An audio embed (`![[song.mp3]]`) shows the file's cover art, a waveform you can scrub, and the title, artist and album from its tags, as do the full-screen player, the lock screen and Control Center; a file without a cover gets one drawn from its title. See [Attachments](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/attachments.md#markdown-embeds).
- **Client/Server:** Chat views: a durable chat shows a pill by the composer for each plugin view that has something to show, with its title, status, running count and progress, and the pill opens the view's page. A plugin adds one with the `chat()` placement in `oppi/v1`, drawn from its saved state, so it is back after a restart. See [Chat views](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/views.md#chat-views).
- **Client/Server:** The Context panel lists the session's system prompt by section, each under what adds it (Pi, you, your Agent, an Oppi hint, a tool, a Skill or MCP server list, a plugin), sized in tokens, and opens any section or the whole prompt in the reader. In a classic session the prompt's size now also counts what extensions add to each request.
- **Server:** Data sources: `defineDataSource` in `oppi/v1` lets a plugin offer live, read-only data, a table or an audio track, that a chart, table, map or audio card reads by a `datasource:` path. `oppi datasource list` prints each enabled source with its parameters and columns, and the `example-datasource` plugin ships off. See [Data sources](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/data-sources.md).
- **Client:** Charts, tables and maps in one message or note link through the columns they share: scrubbing a chart moves every linked chart's cursor and marks the nearest table row and map point, and tapping a bar, row or map feature highlights that category everywhere.
- **Client:** Live documents: a chart, table or map in a note, file or reply reads a data source on your server once you tap **Load live data**, and a note's `controls` front matter draws a bar of range, period and pickers that asks every source again. See [Data sources](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/data-sources.md#in-a-document).
- **Client/Server:** Live streams show an agent's work: a tool row can show a stream live under it while the turn runs (`oppi stream show`, or a plugin's `oppiHost().liveStreams()`), the server pill wears a red dot with **Live Now** while a stream is live, and a **Live Stream Started** alert tells you once when a session starts one. The [`live-browser`](pi-extensions/live-browser/README.md) example plugin shows an agent's browser this way. See [Stream a tool's work live](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/plugins.md#stream-a-tools-work-live).
- **Client/Server:** **Live Streams** (a switch in **Server Settings**, off by default) relays RTMP publishes from programs on the server's Mac, such as the iOS Simulator, a headless browser or OBS, to your devices with their sound: full screen, in a pane, in place with `![Simulator](stream:sim)`, or in Picture in Picture, with **Stop Stream**, **Resume** and **Pin Stream**. `oppi stream add|list|remove|pause|resume` manages streams, and `oppi stream read` writes one to stdout as FLV for programs on that Mac. See [Live streams](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/live-streams.md).
- **Client:** Touch and hold the π at the top of the sidebar to open the living mark as a small animated 3D scene drawn from the app icon.
- **Server:** In durable sessions, an MCP server you allow can ask you questions in the middle of a tool call on an Ask card, or ask you to open a page, which the card shows by its full address and opens only from **Open in Browser** (MCP elicitation). It stays off until you turn on **Ask Questions** for that server in **MCP Servers** or with `oppi mcp set <server> --elicitation`. See [MCP servers](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/mcp.md#questions-from-mcp-servers).
- **Server:** `oppi render <file>` checks how the app draws a Markdown document, from the installed package: a verdict per chart, table and map in the app's own words, with Vega-Lite blocks checked against the app's subset and linked columns, layouts and `datasource:` paths listed. It asks a connected app to draw the document as PNG pages and waits for them; with no picture, it names each device it passed over and why.
- **Client:** Pinned sessions lead **All Sessions** and their workspace's list in a **Pinned** section above **Your Turn**, in your pin order; pin and unpin from a row's swipe or hold menu, and reorder with **Edit**. See [Sessions](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/sessions.md#the-session-list).
- **Client:** **Pin** sits in a link's own long-press menu on iPhone and iPad, for a web page, a file or folder link, and an `oppi://session/…` link, so pinning needs no pane.
- **Server:** `defineView` in `oppi/v1` gives a plugin pages with actions, in the sidebar, Settings, the server menu or by a chat's composer, with rows for running work (a ticking count, progress, a button, folding detail, place tiles); a page follows its extension's switch. Skills, MCP Servers, the Dictation Dictionary, Usage and Server Metrics are views now, `oppi view show <id>` prints any of them as text, and `defineView` replaces `defineScreen` and `Sidebar`. See [Plugins](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/views.md).
- **Server:** Your own plugins in `~/.pi/agent/plugins/` or a Pi package can add pages to the sidebar, Settings, a chat's composer or a link, loaded by `oppi extensions reload` with no restart, and `definePlugin({ extension, dataSources })` replaces the facet code for a plugin that only contributes. Every built-in plugin but the core can be turned off, removed with `oppi extensions remove`, or replaced by one of yours with its name. See [Your own page](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/views.md#a-sidebar-page).
- **Client/Server:** **Server Settings → Prompt Texts** shows the Mobile Output Guide and the Oppi docs and CLI hints as sessions get them, to edit or reset to Oppi's default. All the text Oppi adds is shorter and no longer repeats what the tools' own descriptions say; a text you edited is kept as you wrote it.
- **Client:** Push alerts and the Live Activity's top line are encrypted post-quantum: the app registers an X-Wing key (ML-KEM-768 with X25519) beside its X25519 key, and a server with this release encrypts to it, so an alert recorded today cannot be read later with a quantum computer. With an older server, or one that cannot encrypt X-Wing, alerts keep the X25519 encryption. See [Privacy](docs/privacy.md#push-notifications).
- **Client:** The app draws a picture when an agent runs `oppi render`. The server asks one connected iPhone, iPad or Mac app, which draws the document off screen without asking, in its own theme and text size at the asked width with its live data loaded, and sends back the pages and what each block drew. An iPhone or iPad draws only while Oppi is in front, and no device draws while App Lock is locked; the Mac app draws without coming forward. **Settings → Privacy & Security → Draw Previews for Agents** (on by default) turns it off for the device, and the agent is told `Turned off on "<device>"`.
- **Client:** Siri starts a session with a saved Agent by name, no Shortcut needed: "Talk to Coder in Oppi" starts a Live Voice call with it, and "New Coder session in Oppi" opens Quick Session with it. See [Siri, Shortcuts, and the share sheet](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/sessions.md#siri-shortcuts-and-the-share-sheet).
- **Client:** `![[laps.csv]]` or `![](route.geojson)` shows a CSV or TSV file as a table and a GeoJSON or TopoJSON file as a map, in place in a reply or note; maps draw each feature's [simplestyle](https://github.com/mapbox/simplestyle-spec) colours, widths and markers, and a `::: {layout-ncol=2}` block puts blocks side by side, stacked on a phone. Tap a table's column header to sort by it, in chat, notes, full screen and the CSV viewer, without rewriting the file. See [Viewers](docs/viewers.md#diagrams-maps-and-charts).
- **Server:** The chat shows Pi's transcript notices for the cost of a cache-warming request, what a compaction or branch summary billed, and reasoning a provider dropped, each following its own Pi setting (`notices.*`, which replaces `showCacheMissNotices`).
- **Client/Server:** **Usage** and **Server Metrics** in the server menu are live documents: Usage charts sessions, cost and tokens by day, model and workspace with the costliest sessions, and Server Metrics leads each chart with its value now and its range's peak, lays this week's CPU over last week's, and adds a GPU chart on macOS servers. Against a server before 0.57, Usage stays the app's own screen.
- **Client:** A ` ```vega-lite ` block in chat or a Markdown or Org file draws as a native chart in the timeline, the reader and full screen, with image, PDF and spec export: bars, lines, areas, points, histograms, small multiples, trend lines and error bands, from CSV, TSV or JSON files or inline values, and Mermaid `pie`, `xychart` and `quadrantChart` blocks now draw the same way. Touch and hold to scrub with a readout, tap legend chips to hide a series, and a spec outside the native subset draws offline through the bundled Vega engine; one too large or slow shows a card with the reason and **Send to agent**. See [Viewers](docs/viewers.md#diagrams-maps-and-charts).
- **Client:** A note of 30 to 40 charts and tables opens at once and scrolls smoothly: charts keep their own height and draw off the main thread, files are read ahead with a "Drawing charts · 12 of 34" line, a long ` ```csv ` table offers **All N rows** full screen, and a category keeps one colour across the note.
- **Server:** The [`live-blender`](pi-extensions/live-blender/README.md) example plugin streams Blender's 3D viewport live under the agent's tool rows while it drives Blender through the Blender MCP, from its first Blender call until the turn ends or Blender goes quiet. Blender draws the frames itself, so it needs no Screen Recording permission. See [Plugins](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/plugins.md#examples).
- **Client/Server:** A durable chat shows a **Live** pill above the composer while a stream its session started or showed is live (`● blender live`). Its drawer plays the stream, with full screen on iPhone and the side pane on iPad, and stops playing when closed. See [Live streams](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/live-streams.md#watch).
- **Docs:** [Live streams](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/live-streams.md#stream-an-apps-own-frames) shows how an app that draws its own frames (Blender, a game engine, a canvas, headless browser screenshots) publishes them through ffmpeg without Screen Recording permission, and how to capture Blender's viewport from the frame it already rendered, as the `live-blender` plugin does.

### Changed

- **Client/Server:** An Agent's **Chat Style** is saved on the Agent instead of this device (`chatStyle`, `oppi agent create|update --chat-style`), so its chats look the same on every device.
- **Client:** The Agents list draws each Agent's icon as the circle **Settings → Session Rows → Icon Size** sets; the setting, renamed **Icon Size**, now covers both lists.
- **Server:** A durable session without a saved Agent is plain Pi: Pi's tools and prompt (with your `SYSTEM.md` and `APPEND_SYSTEM.md`), AGENTS.md, Skills, and the plugins you turned on. On a new install `ask`, background jobs, `subagent` and the SQL explorer start off; turn each on in **Extensions** or with `oppi extensions enable`.
- **Client/Server:** A saved Agent gets only what it names: Ask me, Notify me, **Subagents** (the Delegate switch, renamed) and Read past sessions start off on a new Agent, and **Edit Agent** lists each plugin and MCP server to choose, with no "All" switch. `oppi agent --plugins all` and `--mcp all` are gone.
- **Client:** The app icon matches the sidebar's living π: the faded cells are gone, the right leg is half built, and a builder elf, a fairy and a little whale are at work around it.
- **Client:** The **Chat** style is quieter: a turn's work, a background job's result and other extension events are one dim line each ("Worked 9s · 2 steps ›"), your answers to the agent's questions fold to question and answer, and a reply that only thought gets no "Thought 0s" pill. The chat title is one line without the model under it, and on iPad the composer shows its "+", model and thinking row only while you type.
- **Client:** A chat view opens in a drawer above the composer, as tall as its page up to the room the composer leaves. The pill opens and collapses it, and one button at the end of the page's first header opens the page full screen, or beside the chat on iPad; a view that can be pinned offers **Pin** in the full-screen page's **…** menu.
- **Client/Server:** In durable chats, background jobs are a chat view. The **Jobs** pill counts running jobs and unseen failures, and its page shows each job and foreground `bash` call as one row for the whole command, with its folder, CPU, memory, listening ports (**Open host:PORT**), output and **Stop**; finished jobs stay folded until **Clear Finished**, and Classic chats keep their jobs widget. See [Background jobs](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/sessions.md#composer-pills-subagents-jobs-and-live).
- **Client/Server:** In durable chats, subagents are a chat view. The **Subagents** pill shows the most urgent count, and its page lists the children that need you, those working, with what each is doing and **Stop**, and recent ones; a child started as a saved Agent shows that Agent's icon. See [Subagents](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/sessions.md#composer-pills-subagents-jobs-and-live).
- **Client/Server:** An image or PDF export of a note leaves credential files out: a chart, table or map that reads a key, token or env file shows **Credential file not included**, even through a symlink. You can still open and read these files in the app, and the editor still refuses to edit them. See [Who can read what](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/viewers.md#who-can-read-what).
- **Client/Server:** Opted-in diagnostics also report how live streams, charts, tables, maps and 3D models load, and why a dictation ended, with timings, counts and reasons only, never names, paths or text. See [Privacy](docs/privacy.md#optional-diagnostics).
- **Docs:** The public docs are one page per task at about a third of their length, starting at [docs/index.md](docs/index.md); extension authoring is under `docs/extensions/`.
- **Server:** Durable sessions fit images from MCP tools, code mode and the phone to 1568 px on the long edge before the model gets them, as `read` already did, and the timeline shows the fitted copy of your photo.
- **Client/Server:** Durable sessions stay opt-in under **Server Settings → Durable Sessions**. While it is on, every new session that names no engine starts durable, not only Quick Session, whose **∞ Durable** pill switches one session to **Classic**; `oppi session create` and `oppi schedule create` take `--engine classic|durable`. See [Durable sessions](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/sessions.md#durable-sessions).
- **Server:** A durable session that names no model or thinking level starts on the ones a Classic session would, following `enabledModels` and Pi's settings, and its prompt no longer repeats what codemode already lists. A subagent wait no longer holds a process while the child works, so a server restart in that time no longer runs it again.
- **Client/Server:** **Edit with Oppi** and **Create with Oppi** start an ordinary session in a host workspace, creating a **Home** workspace on a server that has none, and the session uses the `oppi` CLI or edits the named file with the workspace's normal permissions; Oppi Control and its confirm cards are gone. See [Edit with Oppi](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/settings.md#edit-with-oppi).
- **Client/Server:** The Live Activity (an experiment, off by default) is one card per server for all its agents: how many work and need you, the session that has waited longest with its question (encrypted, hidden under App Lock), and a timer. The server pushes only real changes. See [Live Activity](docs/notifications.md#live-activity).
- **Client:** Live Voice calls (an experiment) run inside Oppi instead of as system calls, so the Lock Screen, Dynamic Island and AirPods press no longer control them; use the call's own mute. A call keeps going with the screen locked or in another app, and a phone call or Siri puts it on hold.
- **Client:** Mermaid diagrams in chat show at full height instead of shrinking under a 400 pt cap: a left-to-right chart too wide to read turns top-down when that is narrower, one still too wide shrinks to the message's width, and full screen shows the same layout fitted to the screen.
- **Server:** Runs on Pi 1.7.0: GitHub Copilot's Claude 5.x and GPT-6 models keep their prompt cache when the thinking level changes, and Amazon Bedrock Kimi K3.1 and GLM 5.3 follow it. Pi removed `enableInstallTelemetry`, so classic sessions now send Pi's provider attribution headers (OpenRouter, NVIDIA NIM, OpenCode) as durable sessions already did.
- **Client:** Server and plugin pages (Skills, MCP Servers, the Dictation Dictionary, Usage, Server Metrics, running work) look like Settings: each section is a card under its header, with counts, percentages and buttons in aligned columns. The Dictation Dictionary is one of these pages: searchable, each change saves at once, and **Send Selected Phrases to Server Dictation** moved to **App Settings → Voice & Dictation**.
- **Client:** Scrolling past an expanded `read` row that shows an image no longer stutters.
- **Client:** The reader's bar and **…** menu offer only the actions its content can use, and one **Edit** item opens the bar editor on the reader, the chat's top bar and the terminal's bottom bar.
- **Client:** The Rex panel controls panes and sessions: each pane names its program and folder, swipe and hold menus interrupt, split, rename or close panes and sessions, and closing asks first when a program would stop. A terminal whose shell exits closes its screen, and a Rex pane kept open after its program ended shows **Finished · exit N** with **Close Pane**.
- **Server:** `tls.mode=self-signed` now generates ECDSA P-256 keys instead of RSA-2048. An existing certificate stays in use, so devices need no new pairing; to move to the new keys, delete `tls/self-signed` in the data folder, restart, and pair each device again.
- **Server:** A message one durable session sends another (`oppi session send`, `oppi session create --prompt`) shows as a card naming the sender, as a subagent's report does, instead of a bubble of your own.
- **Client:** A Skill's file opens in the same file viewer from **Workspace Settings → Skills**, a chat's **Context** panel and the sidebar's **Skills**, with its bar, and a project's or sandbox workspace's Skill files can be edited there too.
- **Server:** The workspace list no longer waits for `git status` in every workspace: it answers with the last known counts and updates them a moment later, so a large repository or a busy server no longer holds the list, or the session list after it.
- **Server:** `oppi stream add` says how to show the new stream under the calling tool row (`--json` adds `watch` with its link, embed and `show` command), and `oppi datasource list` ends with how to embed a data source, chart it, and check the page with `oppi render`. See [Live streams](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/live-streams.md#from-an-agent) and [Data sources](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/data-sources.md#discover-what-a-server-offers).

### Fixed

- **Client:** A chat or note scrolls again after a 3D model's **Interact**: opening the model full screen or leaving its screen ends Interact. A note's 3D model no longer sticks on "Loading 3D scene" after you scroll away and back.
- **Client:** A chat you scrolled up in keeps the reply you were reading when its timeline reloads while you are away, instead of coming back scrolled to the bottom.
- **Server:** A classic session shows a message with review comments as your words and a card per comment, as a durable session does, instead of the pasted `<pane-context>` block.
- **Client/Server:** Dictation keeps every word heard so far when a call, Siri, another app, a lost microphone or a dropped speech connection interrupts it, ends within about 3 s when the speech engine stalls, and no longer loses a new take started right after cancelling one.
- **Server:** In durable sessions, a background job that finishes after you stop the session starts it again so the agent gets the result, deleting a session stops its jobs, and a plugin's `afterRun` hook no longer leaves the session busy forever. Expanding an old tool row in a long session no longer waits on a scan of its history.
- **Client/Server:** On a server with no model provider signed in, a session opens its chat and a message shows **Connect a model provider to start chatting** with a **Model Providers** button, in durable and Classic sessions, instead of failing to open or showing Pi's `/login` text.
- **Server:** A durable session keeps to the tools and plugins it was given, as a classic session does: an Agent's tool patterns (`mcp__*`, `+name`, `-name`) and narrowed MCP tools hold through codemode, `tool_search`, a reattach or a voice call, and `oppi session create --agent` gives the Agent only the plugins it names.
- **Client/Server:** A file that changes is never shown from a stale copy: pictures, video stills, charts and their data, pin thumbnails, file previews and the `@file` list check the file's version (`ETag`) each time they show it, so an unchanged file costs one short request and an edited one is drawn again.
- **Client:** A Git or commit pane of a locked workspace asks for device authentication before it opens, as Files does.
- **Client:** A HEIC photo picked from Files is sent as JPEG, as from the Photo Library, so the model accepts it.
- **Client:** On iPad, going **Back** from a screen with a panel of its own (a pushed chat, a commit, a File Browser folder) brings each screen's panel back in the state that screen left it.
- **Client:** Looking for your server on the local network no longer freezes Oppi at launch or while Siri and Shortcuts read your Agents and workspaces.
- **Client/Server:** **End** on a Live Voice call always ends it on the server, so the next call starts fresh. With a Yuwp too old for Live Voice, **About This Server → Voice** says "Update Yuwp" instead of offering a call that fails. See [Voice](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/server-admin.md#voice).
- **Server:** In **MCP Servers**, **Sign In Again** opens a new sign-in page, and a sign-in with no page within 30 seconds says why. Removing a workspace's last MCP server deletes its emptied `.pi/mcp.json`, so new sessions there stop asking to trust it.
- **Client:** Mermaid flowcharts and sequence diagrams lay out more like Mermaid's own: edge labels no longer cover boxes, a decision's branches leave the side facing the flow, a fan-out stays symmetric, a phone no longer squeezes a box's text into a narrow column, and each sequence message, note and loop title gets the room its label needs.
- **Client:** **Edit**'s reorder control moves a pin in the File Browser and on the Pinned screen instead of putting it back.
- **Client:** MCP Servers, Skills and other server pages no longer load forever after the network silently drops their connection; the app reconnects, and a page still not loaded after 15 seconds shows **Retry**.
- **Client:** A portrait photo keeps its shape when attached, in the thumbnail, the Canvas and the image the agent receives.
- **Client:** A Rex terminal comes back after a silent network drop or a server close instead of sitting on a dead connection, and offers **Reconnect** after repeated failures. A new pane can be added to a Rex session with no windows, and an "Open pane" link opens its Rex pane over Tailscale or a plain SSH host too.
- **Client:** On iPhone, and iPad mini in portrait, a right swipe that closes a session row's actions no longer also opens the workspace drawer.
- **Server:** A sandbox workspace hides every credential the file editor refuses to edit, wherever its folder is, Oppi's own config and keys included, while committed `.env.example`, `.env.sample` and `.env.template` files are now visible in it. See [What the VM can reach](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/sandbox.md#what-the-vm-can-reach).
- **Server:** A sandbox agent can no longer reach hidden folders or host folders through symlinks or a rename racing them: not with its file tools, not by swapping a nested sandbox's folder, and not through a `.pi/skills` entry; a package in the workspace's `.pi/extensions` loads only when `sandboxConfig.hostExtensions` lists it. See [Sandbox](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/sandbox.md#troubleshooting).
- **Client:** A session row's Agent picture that failed to load is fetched again on its own instead of staying the generic person symbol until a relaunch.
- **Client:** Session lists keep a working row where its launch put it and a Your Turn row where its wait put it, instead of swapping rows while sessions stream; rows still move when their state changes.
- **Client:** A session row waiting for an approval says "approval pending", and one waiting for a sign-in says "sign-in pending", instead of "question pending".
- **Server:** **Share Session** no longer redacts timestamps, decimals and ids as phone numbers; it redacts numbers written as phone numbers and `tel:` links.
- **Server:** An attachment of up to 64 MB uploads while the server's volume is nearly full, as long as 1 GB stays free.
- **Client:** Tapping a voice message shows it loading at once, and tapping again cancels it.
- **Client:** A wiki link to a heading (`[[release.md#Open items]]`, or `[[#Open items]]` in the same note) opens the note at that heading instead of showing as raw text, and a wiki link to a folder named without an extension opens the folder.
- **Client:** A workspace deleted on another device or from the CLI closes on this one too, instead of staying on screen.
- **Client/Server:** **Edit Agent → Plugins** no longer closes the app when a Pi package of yours has the name of one of Oppi's built-in plugins (such as `background-jobs` linked into `~/.pi/agent/extensions`): the name is one row, the built-in's. **Edit Agent → MCP Servers** shows the server's own MCP servers as soon as they are listed, instead of a spinner until every workspace has been checked; each workspace's project servers join the list as they come in.
- **Client:** The app no longer asks the server for the Git status of a removed worktree each time it returns to the foreground, so the server stops logging a "Worktree not found" error for each one.
- **Server:** Stopping a durable session now finishes within seconds even when a plugin's tool ignores the stop: the call ends as stopped, the commands it ran through its session are killed, and whatever it returns later is dropped instead of reaching the chat. Before, the session could stay in "Stopping…" until the tool gave up on its own or the server restarted.

### Removed

- **Client:** The **Compact** chat style and its **Work Strip** choice; **Full** and **Chat** remain.
- **Client/Server:** Extension panels: `surface()`, `oppiHost().surfaces()` and the panel builders are gone from `oppi/v1`, and the app no longer draws panels. A plugin's page by the composer is a [chat view](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/views.md#chat-views); Pi widgets work as before.
- **Client/Server:** The Godot pane, its game engine, its experiment and server switch, and the `godot_*` tools; saved Godot pins are dropped.
- **Server:** The local Grafana telemetry stack and its `telemetry:import*` and `telemetry:grafana:*` scripts; `npm run telemetry:review` still reads the telemetry files.
- **Server:** Oppi Control: its routes, the `oppi-control` plugin, the `controlSessions` capability and `oppiHost().control()`. **Edit with Oppi** starts ordinary sessions instead.
- **Client:** **Settings → Session Rows** no longer offers Standard or Compact rows; every list uses one row layout.
- **Server:** `oppi worktree preview --mode`, which never changed the answer; the CLI now refuses it, so drop it from scripts.
- **Client/Server:** The **Features** page in Server Settings, its **Plain Pi** and **Turn All On** presets, and `oppi config set features plainPi|all`. **Schedules**, **MCP Servers** and **Live Streams** are now switches in Server Settings itself. Agents, Skills, Extensions, Terminal, Rex, Herdr and web page panes have no server switch: a surface you had switched off reappears after upgrading. Hide a sidebar place on one device with **Edit Sidebar**, and a chat's Terminal button with **Top Bar**. An older app's presets still save.

### Migration notes

- **Compatibility:** This app requires `oppi-server@0.57.0`. With an older server it shows "This server is older than this app" and keeps working, but reads files again every time it shows them, shows no chat views or Server Metrics, and keeps its own Usage screen.
- **Client:** Chats and Agents set to **Compact** now use **Chat**. On first launch, each per-Agent chat style saved on this device moves onto its Agent where the server has none.
- **Compatibility:** With this server, apps older than Build 60 show no panels and no jobs or subagents pill on a durable chat; the agent's jobs, subagents, results, `proc://` and `agent://` reads work as before. An app left open across the server update may show its last panels, frozen, until relaunched.
- **Server:** While Durable Sessions is on, a session that names no engine (schedules, `oppi session create`, API creates) is durable where it was Classic, and a durable session runs plugins, not Pi extensions. Name `classic` for a session that needs a Pi extension.
- **Compatibility:** `/server/info` reports `capabilities.sessionEngines` in place of `durableSessions`: apps older than Build 60 show no Classic / Durable pill against this server, and this app still reads `durableSessions` from an older server.
- **Compatibility:** An older app's **Edit with Oppi** and **Create with Oppi** get `404` from this server; update the app and server together. Old Oppi Control sessions stay in the database, unlisted, with their files left under the data folder to delete by hand.
- **Server:** On first start, an existing server keeps the built-in plugins it had on (`ask`, background jobs, `subagent`, the SQL explorer) in `experimental.durableExtensions.enabled`, and drops their `disabled` entries: `enabled` is now the only switch for them. It also writes into each saved Agent what it had by omission, after backing up the database; a tool that pushes Agent definitions should send only the keys it manages, because a `null` for a key the server wrote turns that capability off.
- **Plugins:** A plugin that publishes a panel with `surface()` or imports a panel builder no longer loads, or throws when it calls them. Move it to `defineView` with the `chat()` placement, as `example-board` and `example-shelf` do. See [Chat views](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/views.md#chat-views).
- **Plugins:** A plugin whose `server.ts` imports an `@earendil-works` package, a file outside its folder, or a package its `package.json` does not list no longer loads, and `oppi extensions list` names the import. Import those APIs from `oppi/v1`. See [Loading rules](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/extensions/plugins.md#loading-rules).
- **Plugins:** `oppiHost().sessions(env).waitForIdle` is replaced by `checkChild(sessionId)`, which does not wait; a plugin that waited for a child submits with `notify`, sleeps on `SubmissionSettled`, and reads the result when it runs again. A plugin that still calls `waitForIdle` fails at the call.
- **Compatibility:** Push alerts are sealed with AES-256-GCM, and this server sends them only to apps that register that suite: an app older than Build 60 gets no push alerts from it until it updates. Update the app and the server together; this app still opens alerts from an older server.
- **Compatibility:** A server with this release seals push alerts, and the Live Activity's top line, post-quantum (X-Wing: ML-KEM-768 with X25519) for an app that registers an X-Wing key, and AES-256-GCM over X25519 as before for every other app. Those envelopes are 2,306 characters instead of 855, which a push relay older than this release refuses. Oppi's relay already accepts them. If you run your own relay, deploy this release's relay; until you do, the server sends a refused push again as AES-256-GCM and keeps to AES-256-GCM for 6 hours before trying again. On Node older than 24.7, which has no ML-KEM, the server keeps sealing AES-256-GCM and logs `push.xwing_unavailable` once.
- **Compatibility:** The Live Activity card's new fields need this release's push relay. Oppi's relay is already updated; if you run your own relay, deploy this release's relay before updating the server.
- **Server:** `oppi session create --tools` now refuses a list Pi would refuse, such as one mixing names with `+name` / `-name` entries or a `+`/`-` entry carrying a `*` pattern; fix scripts that pass one.

## [0.56.0] - 2026-11-22

Target: iOS `1.1.2` Build `59`, `oppi-server@0.56.0`, and `oppi-mirror@0.56.0` (pi-durable 1.6.0).

Agent and workspace icons can be a photo, a moving symbol, or an animated WebP, session icons are circles in three sizes, and the sidebar, pins, panes, comments, Rex, and background uploads got their round of work. The server answers a session list in milliseconds while the disk is busy, and several crashes and smaller fixes are in.

### Added

- **Client:** Agent and workspace icons can be a photo, a moving symbol, or an animated WebP.
- **Client:** Pin sessions, files, folders, web pages and panels to the sidebar.
- **Client:** Comment on selected text in a PDF.
- **Client:** The chat title menu has **Copy Session ID**, **Rename**, **Share Session** and **Edit Agent**.

### Changed

- **Client:** Session icons are circles in three sizes, under **Settings → Session Rows**; **Settings → Chat → Animations** (On, Short, Off) sets how much moves.
- **Client:** Panes on iPad got many improvements, including a chat from another server beside yours; split panes are always on.
- **Client:** Rex has its own sidebar page and connects over Tailscale; Rex and Herdr are no longer experiments.
- **Client:** A terminal opens in the main pane like a chat, and an App Lock unlock approves its sign-in.
- **Client/Server:** **Server Settings → Features** turns features off, and **Plain Pi** keeps only chat, sessions and files.
- **Client/Server:** A saved Agent's tools are an exact set of Pi tools, set in Edit Agent.
- **Client/Server:** Attachments of any size upload in the background, with progress, cancel and retry.
- **Client:** The sidebar starts with **All Sessions**, and **Edit Sidebar** sets its order.

### Fixed

- **Client:** Fixed a crash when a chat row changed kind, and Godot game crashes on restart and reload.
- **Client/Server:** Smaller fixes: downloads resume and pass 2 GB, folder listings pass 1,000 entries, dictation keeps its last words, Rex terminals reconnect on their own, and launch warnings no longer stick above the composer.

### Migration notes

- **Compatibility:** This app needs `oppi-server@0.55.0` or later; pins, comments, image icons, uploads over 50 MB, Agent tools and feature switches need `0.56.0`.
- **Compatibility:** Downgrade to `0.55.0` only while every durable session is idle; it can't run a pi-durable 1.6.0 store.
- **Agents:** `capabilities.core` is now `capabilities.tools`; the server rewrites stored Agents once at startup, and `oppi agent --core` is gone.
- **Protocol:** Pins need a `0.56.0` server, and an older app can't read them.
- **Plugins:** `requestUI` returns `{ park }` and answers when the caller runs again.

## [0.55.0] - 2026-11-14

Target: iOS `1.1.2` Build `58`, `oppi-server@0.55.0`, and `oppi-mirror@0.55.0` (pi-durable 1.5.2).

On iPad, a window splits into panes, so chats, files, terminals, and web pages sit side by side and come back after a relaunch. Math is typeset like TeX, tables fit the screen, and the file reader gets Org folding, Outline and Find, task controls, and EPUB books. Schedules open on a calendar of past and coming runs. The server now listens only on this machine and on Tailscale unless you set `host`; see the migration notes.

### Added

- **Client:** On iPad, panes split the window. **Split Panes** in **Settings → Experiments** is on by default; turned off, a window is one chat and its side panel, and a saved split comes back when you turn it on again. **Split Right** and **Split Down** (⌘D and ⇧⌘D, the chat's **…** menu, or a pane's grip) open a new pane that offers **Sessions**, **Files**, **Terminal**, and **Web Page**. Each pane has a **…** grip under its bar: tap it for the pane menu, or drag it onto another pane's edge to move the pane there, or onto its middle to swap the two. **Zoom** in the pane menu fills the window with one pane; its grip then shows the restore symbol, and **Restore** at the top of its menu, **Restore Panes** in the chat's **…** menu, or Escape brings the other panes back. Navigating in the main pane while another pane fills the window brings the main pane back. Drag a divider past a pane to fold it into a strip, and tap the strip to bring it back. Panes that do not fit move to **Hidden Panes** in the pane menu. On iPhone, or in a window too narrow for two panes, one pane shows at a time, with a chip under its bar ("Files · 2 of 3") that you tap for the list or swipe for the next pane. See [The iPad side column](docs/usage.md#the-ipad-side-column).
- **Client:** On iPad, a chat's readers, **Share Session**, commits and file reviews opened from **Git**, file and commit pills tapped in the timeline, and **Terminal** from the chat's bar open in a pane beside the chat instead of over it, as **Files**, **Git**, **Outline**, and **Context** do. Drag the divider to resize the pane; a longer drag fills the window or closes it. Where there is no room beside the chat (the iPad mini in portrait), the pane covers the chat, and dragging its edge a third of the way across, or a flick, closes it. If the window becomes too narrow, a reader moves to full screen and a pill's file or commit moves to a sheet. See [The iPad side column](docs/usage.md#the-ipad-side-column).
- **Client:** **View → Panes** has pane keys: ⌥⌘ arrows and ⌃⌘1 to ⌃⌘8 focus a pane, ⌥⇧⌘ arrows move it, ⌃⌘ arrows move its divider, ⌃⌘= gives every pane an equal share, and ⇧⌘↩ zooms the focused pane or restores the others. After you close, move, or reset panes, **Undo** shows for a few seconds; the pane menu and **View → Panes** keep the last five changes. See [Keyboard and pointer](docs/usage.md#keyboard-and-pointer).
- **Client:** On a wide iPad window, touch and hold a file link, a file pill, a Files or Git row, or a tool row that changed a file for **Open in New Pane** and **Open in Pane**; a reader's **…** menu offers both for its file. Drag a file from a Files pane onto the chat to add it to your message as a file reference, or onto a pane's edge to open it there. Files and photos dropped from other apps attach to the message.
- **Client:** On a wide iPad window, a web link you tap opens in a web page pane beside the chat instead of Safari's sheet; iPhone, and iPad with **Split Panes** off, keep the sheet. The pane's bar works like Safari's: Back and Forward, an address field with Reload, **Share**, and **Open in Safari**. An address typed without `https://` tries `http://` once when the secure connection fails, and the page is marked not secure. `oppi://browser?url=` links open a page the same way. Oppi never opens a paired server's own address there. See [The iPad side column](docs/usage.md#the-ipad-side-column).
- **Client:** A window's panes come back after a relaunch, at the width, focus, and reading position you left. A session, file, or server that is gone or offline shows that in its pane, with **Choose…**, **Close Pane**, or **Retry**, and a web page waits for a tap before it loads. See [Pane links](docs/deeplinks.md#pane-links).
- **Client:** On iPad, the File Browser's folder list and the open file are two panes. ⇧⌘L folds the list to a slim edge so the file fills the window, and brings it back. On the iPad mini in portrait, the file covers the list until you close it.
- **Server:** Agents can describe an arrangement of panes as a layout file in `.oppi/layouts/` of a workspace checkout, or as an `oppi-layout` block in a reply. `oppi layout check` validates one and `oppi layout guide` explains the format. The app does not open layouts yet. See [Pane layouts](docs/layouts.md).
- **Client/Server:** On iPad, a **Godot** pane plays a Godot 4.7 game beside the chat, as an experiment that is off by default (**Settings → Experiments → Godot Pane**) and appears only in app builds that include the Godot engine. The server finds Godot projects in your workspaces and plays the newest pack exported to a project's `build/` folder; a new export reloads the running game, keeping its state when only scripts changed. Agents in a workspace with a Godot project get `godot_status`, `godot_logs`, `godot_capture`, `godot_input`, and `godot_reload`. A game cannot read Oppi's files, reach the network, or use the microphone. See [Godot](docs/godot.md).
- **Client:** Org headings look like Emacs with org-superstar: each heading starts with a bullet whose shape and color follow its level, in the reader and in chat. In the file reader, tap a heading or its bullet to hide everything under it, and tap it again to show it; the heading stays where it is on the screen. A folded heading has a solid bullet and ends in "…". Folds stay while the file is open, also after a task change saves. See [Org files](docs/document-viewers.md#org-files).
- **Client:** The Org reader shows a heading's state, priority, progress cookie, and tags as badges, and Scheduled, Deadline, and Closed lines as dated badges. An open deadline turns to the warning color when its warning period (`-2d`) starts, and red when it has passed. `[[file:…]]` and relative links open the linked file.
- **Client:** Links to a heading jump to it in the file reader. In Org, `[[*Heading]]`, `[[#custom-id]]`, and `[[id:…]]` scroll to that heading of the same file, and `[[file:notes.org::*Heading]]` and `[[file:notes.org::#custom-id]]` open the other file at its heading. In Markdown, `[label](#heading)` scrolls the file, and `notes.md#heading` opens that file at the heading. A folded section that holds the heading opens on the way. Share images, PDFs, and Org files shown in chat still link to the file. See [Org files](docs/document-viewers.md#org-files) and [Markdown links](docs/document-viewers.md#file-links-in-agent-output).
- **Client:** Markdown and Org files in the reader have an **Outline** button that lists their headings, with Org TODO states, and scrolls to the one you choose. It opens as a popover on iPad and a sheet on iPhone, and is hidden for a file without headings. See [Outline and Find](docs/document-viewers.md#outline-and-find).
- **Client:** **Find** in the Markdown and Org reader opens the system find bar, also with ⌘F on iPad. It searches folded sections too and opens the one that holds the current match, which is highlighted. Tables, images, and diagrams are not searched. See [Outline and Find](docs/document-viewers.md#outline-and-find).
- **Client:** Tasks in Markdown and Org files work in the reader: tap a checkbox to toggle it and recount its progress cookie, tap an Org state to change it, or tap a Scheduled or Deadline date to move it. Each tap saves at once and never overwrites a file that changed on the server. See [Tasks in Markdown and Org](docs/document-viewers.md#tasks-in-markdown-and-org).
- **Client:** EPUB books open in the file viewer as pages, with a table of contents and an **Aa** sheet for size, reading theme, typeface, spacing, margins, and a scrolling layout. Oppi keeps your place in each book. See [Books (EPUB)](docs/document-viewers.md#books-epub).
- **Client/Server:** A file you reach by a chat link, a link in another document, a tool row, or a session path gets the same pencil as the file in its workspace. Text files in the server account's home folder outside every workspace are editable too, except files that hold credentials or run code; `fileEditing.hostFiles: false` keeps all home files read-only. See [Editing a file you reached by a link](docs/document-viewers.md#editing-a-file-you-reached-by-a-link).
- **Client:** Markdown tables fit the screen when every column stays readable, wrapping a long header over short values, and otherwise scroll with a **Show all N columns** bar under the rows. Numeric columns line up on the right, unless the table's `:---`, `:---:`, or `---:` says otherwise. In chat, a table longer than 20 rows folds behind **Show all N rows**. Any table opens full screen from that bar or **View Full Screen** in its touch-and-hold menu, as the same table with every row, a header row that stays in view, and copy as Markdown or TSV. Cells use the message font, with code spans in the code font. See [Tables](docs/document-viewers.md#tables).
- **Client:** The file reader's buttons are in its bar, including **Previous File** and **Next File**, which no longer float over the text. **Settings → Editor → Reader Bar**, or **Customize Bar…** in the reader's **…** menu, chooses which buttons show and their order; the rest move into **…**. The chat's top bar and the terminal's bottom bar open the same Customize sheet from their **…** menus. See [The reader's bar](docs/document-viewers.md#the-readers-bar).
- **Client:** Markdown in chat, the reader, and tool output draws GitHub's common inline HTML: `<b>`, `<i>`, `<code>`, `<s>`/`<del>`, `<u>`/`<ins>`, `<sub>`, `<sup>`, `<kbd>`, `<mark>`, `<a href>`, `<br>` (also as a line break in a table cell), and `<hr>`. HTML comments are hidden. Other tags, and a tag without its closing tag, still show as text. See [HTML in Markdown](docs/document-viewers.md#html-in-markdown).
- **Client:** Every file viewer, including video, audio, 3D models, and books, has **Share**, which sends the file itself under its own name and type, so **Save to Files**, AirDrop, Photos, and Books can take it. Touch and hold a File Browser row for **Share…**, **Open**, and **Copy Path**. See [Files panel](docs/usage.md#files-panel).
- **Client/Server:** A binary file in a commit or a review shows the file itself in its viewer instead of "Diff Unavailable": the new version of an added file, the old version of a deleted one, and a **Before**/**After** switch for a changed one. A file the viewer cannot draw, such as a zip, a disk image, or an Office document, opens as a card with its type, size, and date instead of "File too large", with **Share**, **Save to Files**, and **Quick Look** where iOS can preview it. Text too large to show opens the same way. Downloads continue after a dropped connection and are checked against the server's copy. See [What opens](docs/document-viewers.md#file-links-in-agent-output).
- **Client:** Hardware-keyboard commands in the iPad menu bar and the ⌘-hold list: ⌘N New Session, ⌘, Settings, ⌘W Close, ⌃⌘S sidebar, ⌥⌘1 to ⌥⌘4 for Files, Git, Outline, and Context, ⌘. Stop Response, ⌘L Focus Composer, ⇧⌘] and ⇧⌘[ for the next and previous session, and ⌘F (**Edit → Find**) for Find in a file reader or the search on screen. See [Keyboard and pointer](docs/usage.md#keyboard-and-pointer).
- **Client:** With a trackpad or mouse, rows with swipe actions (workspaces, schedules, and lists in Settings such as Paired Devices) show the same actions on a secondary click. Session and sidebar rows highlight under the pointer, and the chat bar's icon buttons show their names.
- **Client:** On iPad, Quick Session puts the workspace, worktree, engine, and Incognito controls in a bar above the composer, and the Agent, model, and thinking level in pop-up buttons at its bottom right. Esc closes an open picker, then Quick Session. The worktree mark is now a folder with a branch, everywhere. See [Quick Session](docs/usage.md#siri-quick-session-and-the-share-sheet).
- **Client:** On iPad, a chat's composer matches Quick Session: **+** at its bottom left, and the model and thinking level as pop-up buttons at its bottom right, shown before you tap into the composer. The thinking menu keeps **Save as Default**. In a narrow pane, the model name shortens to make room.
- **Client/Server:** **Schedules** opens on a calendar. The day view shows a week strip that marks failed and waiting days, the day's runs and cost, an **Overnight** band that folds clean runs, failed runs with their reason, runs waiting on you with **Answer**, the running run, and countdowns to the next runs; swipe for the next day. On iPad, **Week** lays runs out by hour and **Month** marks each day's health and cost. A run's cost includes the subagents it launched. The list describes each cron in words ("Weekdays · 8:30 AM") and groups schedules by when they run next. See [Agents and schedules](docs/usage.md#agents-and-schedules).
- **Client:** **Settings → Experiments → Calendar Events** shows this device's calendar events between runs in the Schedules calendar. Touch and hold an event for **Schedule Agent…**, a one-time schedule before it with the event's details in its prompt. Events stay on the device until you save such a schedule. See [Privacy](docs/privacy.md#calendar).
- **Client:** The terminal's bottom bar has **Dictate**, which types what you say at the cursor while you speak, without Return: each word is typed once the recognizer stops changing it, and the words still changing show above the bar. **Attach** saves a photo, camera shot, file, or canvas on the host and types its path. They replace the chat input bar; a bar that had it gets both. See [Typing, dictation, and keyboard](docs/ssh-terminal.md#typing-dictation-and-keyboard).
- **Client:** An `oppi://terminal/rex?session=<id>&block=<id>` link opens that Rex pane in the terminal, on the SSH host saved for the link's server. It only opens the pane; it never types or runs anything. See [Opening a Rex pane](docs/ssh-terminal.md#opening-a-rex-pane).
- **Client:** The terminal sends `LC_TERMINAL=Oppi` and `LC_TERMINAL_VERSION` to the host, so a shell can tell programs such as pi to draw Kitty images. See [Images](docs/ssh-terminal.md#images).
- **Client:** Type `@` in the composer to mention a model: the server's models show above the files, and choosing one writes its `provider/model-id`.
- **Client:** A pending Ask card folds to a one-line bar above the composer, so you can read the chat behind it.
- **Client:** The **Context** panel's reload button reloads the session as `/reload` does, after it asks, and shows the result in the panel.
- **Client:** **Settings → Appearance → Pi Icon** shows the Pi logo in color (the default) or in your theme's text color. With no Agent selected, the composer's agent pill shows only the Pi logo.
- **Client:** **Settings → Privacy & Security → Load Remote Images** loads public HTTPS images in Markdown without a tap. It is off by default, and the same safety checks apply either way. See [Markdown image resolution](docs/attachment-rendering.md#markdown-image-resolution).
- **Client/Server:** In durable sessions, the background jobs panel shows one row per job with **Stop** and the job's live output, and the pill shows the job count and the latest output line. Live output stays in server memory and never reaches the model.
- **Server:** Session search finds text from before a compaction.
- **Server:** `oppi server restart --drain` restarts the server when running turns finish, and holds new prompts until after the restart. See [Restart when turns finish](docs/server-configuration.md#restart-when-turns-finish).
- **Client/Server:** Durable sessions show prompt-cache miss notices when Pi's `showCacheMissNotices` setting is on. In all sessions, notices now also show after a server restart and when a chat reloads its history.
- **Server:** The command list of a durable session includes `/compact` and `/share`.
- **Server:** A durable session's `read` tool also reads internal URLs: a child session's answer (`agent://`), a transcript from the same workspace (`history://`), a background job's output (`proc://`), an MCP resource (`mcp://`), and a file or folder over the server account's `ssh` (`ssh://`). See [Durable Sessions](docs/usage.md#durable-sessions).
- **Client/Server:** Extension authors can publish composable surfaces: panels and strip pills built from blocks (rows, text, badges, tables, charts, code, buttons, toggles, menus, and live elapsed timers) that the app draws natively and whose taps reach the plugin. Activity rows draw as native list rows, can say since when their state holds (`since`), and can show Oppi's working mark (an `icon` node named `working`). Clients that cannot draw them get a v1 widget. See [Composable surfaces](docs/extension-native-ui.md#composable-surfaces-version-2).
- **Client/Server:** On iPad, any extension surface opens in its own pane beside its chat, from the drawer's full-screen button, **Open in Pane** in the pill's menu, or an `oppi://panel` link. The pane follows updates and returns after a relaunch. Extensions can give it an icon and a width, or open it straight from the pill with no drawer. See [Panel panes](docs/extension-native-ui.md#panel-panes).

### Changed

- **Client/Server:** The file reader opens text files up to 100 MB, up from 10 MB. Markdown, Org, and other formatted files over 1 MB, and code over 5 MB, open as plain text, which stays fast at any size, with **Format Anyway** to format them. Large code files also highlight much faster. See [Limits](docs/document-viewers.md#file-links-in-agent-output).
- **Client:** In the **Chat** style, replies are plain text across the full width instead of a filled card, so your messages are the only filled bubbles. Replies no longer show an icon in any style; the top bar already shows the session's. More space above each of your messages and each card from another session groups the chat into exchanges.
- **Client:** A running turn shows one row instead of a **Working** pill above a separate busy row: the busy animation, what the agent is doing, and the turn's time, plus its steps in the **Compact** and **Chat** styles, where a tap shows them.
- **Server:** The built-in Working Words message in durable sessions names what the agent is doing without a running clock, and is sent only when that changes instead of every second; the app shows the turn's time. It starts at the same edge as the rest of the chat, its text is easier to read, and only the animation moves (and not at all with Reduce Motion). When the turn ends it becomes the **Worked** pill, or the work strip in the **Compact** style.
- **Client:** The row of pills above the composer scrolls all the way to the chat's edges, so a pill cut off at the edge reads as more to scroll. The Message Queue pill names only what is queued, such as "1 follow-up" instead of "0 steering • 1 follow-up".
- **Client/Server:** The **Subagents** pill shows only while a child needs you or works, and counts them ("1 failed · 1 needs you · 2 working"). Open it for **Needs You**, **Working**, and **Recent** sections. Each row says what the child is asking, doing, or waiting on, its error, or the first line of its answer, with its model, cost, and its worktree's commits. Context use is no longer shown.
- **Client:** Only the chat on screen animates its working row. Session rows say **Working** in blue, and the small working icons elsewhere (the sidebar, the Subagents pill, background jobs, the terminal, Schedules) are one still blue mark. A thread strip shows a pulsing dot for each working child.
- **Client:** An answered Ask card marks the option you chose with a filled circle or a checked box and bold text, instead of as a checked task item.
- **Client:** On a wide screen, such as an iPad in landscape, the chat keeps its messages, the composer, and the pills above it in one centered column about 760 points wide instead of running lines across the whole window. Opening a pill's panel grows it up over the messages at that width; the composer never narrows. Wide tables still scroll sideways or open full screen.
- **Client:** The "Dictation stopped" notice and the message queue error have a **Dismiss** button and close on their own after 6 to 12 seconds, longer for longer messages. Touching a notice holds it. With VoiceOver or Switch Control on, both stay until you dismiss them. Extension notify chips use the same timing.
- **Client/Server:** **Server Settings → Model Providers** shows the providers as soon as the server answers, and their usage fills in after. The server keeps each provider's usage for 60 seconds and waits at most 4 seconds for a slow provider, whose row then says its usage is still loading. `oppi quota` and `oppi models` use the same cache. See [Provider quotas](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/provider-quotas.md#where-to-look).
- **Client:** On a wide window, Markdown and Org files read in a centered column about 75 characters wide. Tables and code blocks can be wider.
- **Client:** Math is typeset in STIX Two Math with TeX's layout rules, at the weight of the text around it: italic variables, `\mathbb` and the other alphabets, brackets and matrix delimiters that grow, and fractions and big operators on the math axis. It handles `align`, `gather`, `cases`, matrices, `\tag`, `\dfrac`, `\binom`, `\overset`, `\substack`, `\limits`, `\boldsymbol`, `\big` to `\Bigg`, and the everyday symbols and long arrows; `\color` and `\textcolor` draw in the theme's nearest accent colour, so they stay readable in light and dark. Formulas show in headings, table cells, quotes, and lists. Inline math matches the text around it, display math sits on the page instead of a card, and a formula wider than the page scrolls sideways. See [Math](docs/document-viewers.md#math).
- **Client:** Long Markdown replies parse about 30% faster. A reply with many formulas or a long table costs the same to stream from its first token to its last, because each update redoes only the blocks and table rows that changed. A long bash command streaming into a tool row no longer repaints its whole highlight on every update.
- **Client:** With the terminal keyboard up, its keyboard bar carries the bottom bar's buttons (Back, Dictate, Attach, Files, Herdr or Rex, your custom keys, and **…**) instead of hiding them. Scrolling a Rex terminal stays smooth while panes that are not on screen stream output.
- **Client:** Returning to the app opens its connection and reloads workspaces and Skills once instead of twice.
- **Client:** Each cell of the app icon is its own engraved keycap.
- **Client:** On iPad, the Model Picker and the reader's appearance and Viewing Options menus open as popovers at their control.
- **Client:** The screen stays awake while any session runs a turn, not only the chat on screen. Updates from idle sessions no longer keep the screen awake.
- **Client/Server:** A session that one of its background jobs or child sessions will wake shows **Working**, not **Done** or **Idle**, in its row and in the Subagents pill.
- **Client:** A commit's age shows as on session rows, and as a short date for commits older than a week.
- **Client/Server:** App connections no longer drop and reconnect every ten minutes when the access token renews.
- **Server:** SQL explorer results show as a Markdown table in the tool row, with the first 100 rows and a count of the rows left out. The Data widget, its actions, and the chart option are gone.
- **Server:** Classic sandbox sessions load only extensions that declare the sandbox runtime, plus extensions that the workspace lists in `sandboxConfig.hostExtensions` or that a saved Agent selects. Before, they loaded every global Pi extension, whose tools ran outside the VM. See [Host extensions](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/sandbox.md#host-extensions).
- **Server:** The push relay deletes a registration after 30 days without a push, down from 90.
- **Server:** With `host` unset, the server listens on `127.0.0.1`, `::1`, and this machine's Tailscale addresses, and no longer on the local network. It keeps trying the Tailscale addresses every 30 seconds until Tailscale is up. See the migration notes and [Reach the server](docs/onboarding.md#reach-the-server).
- **Server:** `server.log` says why a turn failed. Frequent session lifecycle lines moved to the debug level. On macOS, each finished day of the log moves to `server-YYYY-MM-DD.log`, kept 14 days (`OPPI_SERVER_LOG_RETENTION_DAYS`), instead of one file that grew without limit.
- **Server:** A server with many durable sessions starts faster and uses much less memory, and an MCP server that only codemode uses connects at its first call. `oppi --version` and other commands that do not run the server start faster. The npm package is under 2 MB, and the Docker image no longer includes build-only dependencies.

### Fixed

- **Client/Server:** A background jobs panel, or any other extension panel, that ended while the app was away no longer stays on screen after it reconnects, and in durable sessions the background jobs panel closes when the last job's result is delivered, also after `/reload`. Tapping a button on a panel that already ended closes the panel instead of showing "Stopping…" and doing nothing.
- **Client:** An expanded tool call whose input is code, such as a codemode script, no longer opens with a tall, mostly empty header on iPad. Its long-press menu now offers Open Full Screen while it runs, before it prints anything.
- **Client:** A tool call whose arguments are still streaming, shown as a code cell or as YAML arguments, opens full screen on a double-tap, which used to do nothing until the call finished. The reader grows with the arguments and follows the end while you stay at the bottom, as it does for a file being written, and shows the finished call when it ends.
- **Client:** Sending a message to a busy session no longer leaves the bottom of the chat, such as the busy row, hidden behind the pills above the composer when the queue pill appears as the chat scrolls down.
- **Server:** A schedule that sends into an existing session with Delivery on Automatic no longer fails with "Prompt requires an idle session" when that session is mid-turn: it queues a follow-up after the turn, and sends a prompt when the session is idle.
- **Server:** In durable sessions, `read` scales images down to 1568 px on the long edge and re-encodes them, so a session that reads many photos sends far smaller requests. Images over 2000 px are no longer refused.
- **Client:** With App Lock on and no device passcode, Oppi opened unlocked. It now stays locked and says to set a passcode.
- **Client:** List pages opened during a server restart no longer stay on "Server is offline"; they load again when the connection returns.
- **Client:** Photos and other media of a closed chat, and settings pages, editors, and forms you have closed, no longer stay in memory until the app restarts.
- **Client:** A plain text file that is one very long line opens faster and no longer holds hundreds of megabytes of memory while it is open.
- **Client:** The slash command list no longer shows only `/compact` after you return to a chat from a reader.
- **Client:** A Quick Session sent without a model chosen is no longer refused on a server with no default model when all its models come from one provider.
- **Client:** A GeoJSON map with an empty feature draws its other features instead of a black panel.
- **Client:** Double-tapping a formula, image, diagram, or map in an expanded tool row no longer flashes that block's own viewer before the file or reader opens.
- **Client:** Settings > Tailscale no longer shows **Error** until Retry after Oppi reconnects Tailscale in the background while the device is locked; it reconnects once you unlock. A start that does fail now says why instead of "TailscaleError error 3".
- **Client:** `~~text~~` draws its strikethrough line, and a single `~` no longer strikes text. A checked task item shows a checked box and keeps its text plain.
- **Client:** A dollar amount in a table cell, such as `$7.76`, no longer starts a formula that swallows the next cells. Dollar amounts and shell variables such as `$5` and `$PATH:$HOME` stay text everywhere.
- **Client:** VoiceOver reads each Markdown table cell with its column header.
- **Client:** The Org reader no longer loses the rest of a file after an unclosed drawer, flattens nested lists, shows blocks inside list items as text, or shows math and bracketed text with extra backslashes. Table cells show inline markup, `#+` keyword lines are quiet, a `COMMENT` subtree is hidden, and image and PDF exports keep relative file links.
- **Client:** A Markdown or Org file with many small tables no longer freezes the file reader when it opens.
- **Client:** Wiki links read as in Obsidian: `[[*draft*]]` links to `*draft*` instead of showing italics, and a `[name]: url` line elsewhere no longer takes over `[[name]]`. Embeds take Obsidian's size, as in `![[chart.png|300]]`; images show inside lists and quotes; and an embed in a table cell or heading is a file link that opens it instead of `[alt]`. Org prose such as `$5*2 or (2*$3)` no longer turns italic. See [Markdown embeds](docs/attachment-rendering.md#markdown-embeds).
- **Client:** The session list shows after you close What's New.
- **Client:** A tool row's image that failed to load during a reconnect loads once the connection is back, instead of staying "Image unavailable".
- **Client:** The chat's Outline shows the text of a message sent with attachments instead of its markup.
- **Client:** In a very long chat, choosing an early entry in the Outline jumps to it. The jump used to stop after loading about 10,000 older entries and do nothing; it now loads as far back as the entry is, and says so when earlier messages could not be loaded.
- **Client:** The in-app Tailscale connection is built with Go 1.27.3 and updated Go modules that fix published security advisories.
- **Client:** Message, Dictate, Now Playing, and Files in the session list's bottom bar no longer react to a tap meant for a chat pushed over the list.
- **Client:** Now Playing and an extension drawer no longer open at the same time, and an open extension drawer takes touches and scrolls at once.
- **Client:** iPad: Settings forms center beside the sidebar, session list headers stay level with the rows when the sidebar toggles, a video in the file viewer fits its own proportions, Outline and Files search keep **Cancel** in a narrow window, the Git pane keeps the branch name readable, and **Files** closes with an X like the other panes. On iPhone Duo, the Outline header stays clear of the system's side rail.
- **Client:** iOS no longer closes Oppi in the background when Keep Awake After Activity runs out there. The screen setting now changes when you return to the app.
- **Client:** iOS no longer closes Oppi when it suspends the app in the middle of saving a refreshed server sign-in. Oppi now finishes the save before it is suspended.
- **Server:** A long tool or MCP call is no longer stopped by the ten-minute idle timeout. A turn that sends no event for two hours stops.
- **Server:** Stop on a session that is still starting stops it, and no longer leaves it running or hanging on a startup dialog. A session whose start failed is not started again after a crash.
- **Server:** The server starts when a session queued to resume has a missing worktree or a durable store that cannot open, and waits for the store lock of a server that just crashed.
- **Server:** An unhandled promise rejection, such as from a failing plugin timer, is logged instead of shutting the server down.
- **Server:** After one failed MCP tool-list update, later prompts in the session no longer all fail.
- **Server:** Stopping a sandbox workspace while its VM boots stops the VM.
- **Server:** An Agent launch whose first prompt may have been delivered is not sent again.
- **Server:** Logs, CLI output, and shared transcripts redact more API key formats (Anthropic, OpenAI project, service account, and admin keys, also when attached to a word), and a shared transcript removes a whole private key block.
- **Server:** A model served from `http://[::1]` counts as local.
- **Server:** A cron schedule whose minute passed while the server was busy runs late instead of being skipped. Only the latest missed minute in the last five runs; older gaps are not replayed.
- **Server:** Sandbox commands report their real exit codes with newer guest images, which made every command look successful.
- **Server:** Session auto-naming keeps working when Pi's settings file is read-only, instead of failing at every start.
- **Server:** The Docker image includes the Oppi docs that sessions read.

### Removed

- **Client:** The experimental macOS app. It gets no further updates; on a Mac, run the server with the CLI (`oppi server install`) and pair your iPhone or iPad with it. The iPhone and iPad app is coming to the Mac as a Mac Catalyst build that runs the server itself.
- **Server:** `oppi control` and `POST /control-conversation`. Per-request Oppi Control sessions are unchanged.
- **Server:** Classic Pi Control sessions. The first start copies each one to the data directory's `backups/` folder, then removes it. See [Oppi Control sessions](docs/extensions.md#oppi-control-sessions).
- **Server:** Routes and commands that no client used: the worktree change and diff routes, `GET /local-sessions`, `GET /workspaces/{id}/git/commits`, and the WebSocket commands `cycle_model`, `cycle_thinking_level`, `set_auto_compaction`, `set_steering_mode`, `set_follow_up_mode`, `set_auto_retry`, `abort_retry`, `abort_bash`, and `voice_call_detach`.
- **Server:** The `workspaceIdleTimeoutMs` and `extensions.voice.defaultVoiceId` config keys, which had no effect. A config file that still has them loads with a warning and loses them when the server next rewrites it.

### Migration notes

- **Server:** A server with no `host` set stops listening on the local network. A phone that reaches it by its Wi-Fi address, without Tailscale or a public URL, cannot connect after the update. To serve the local network again, run `oppi config set host 0.0.0.0` and `oppi server restart`. A config that already sets `host` keeps its meaning. See [Reach the server](docs/onboarding.md#reach-the-server).
- **Compatibility:** Build 58 still requires `oppi-server@0.54.0` or later. Editing linked and home files, keeping connections open when the access token renews, the Schedules calendar, binary files in commit diffs, and the Godot pane need `oppi-server@0.55.0`.
- **Compatibility:** Classic sandbox sessions lose global Pi extensions that do not declare the sandbox runtime. To keep one, list its ID in the workspace's `sandboxConfig.hostExtensions`. See [Host extensions](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/sandbox.md#host-extensions).
- **Compatibility:** The first start re-indexes session search once, to add text from before compactions.
- **Compatibility:** The Mobile Output Guide setting moves into `config.json` on the first start. The old `settings/mobile-output-guide.json` is renamed with a `.migrated` suffix. If `config.json` has invalid values, the move waits and the server logs a warning.
- **Compatibility:** Server paths no longer expand `~user`, and a bare `~` in TLS and identity paths now means the home folder.
- **Compatibility:** Plugins get Chord 1.5.2. `@earendil-works/chord/next` is gone: import its API from `@earendil-works/chord`, `Context` from `@earendil-works/chord/context`, and `JsonValue` from the new shared module `@earendil-works/chord/json`.

## [0.54.0] - 2026-11-03

Target: iOS `1.1.2` Build `57`, `oppi-server@0.54.0`, and `oppi-mirror@0.54.0` (pi-durable 1.5.0).

The iPhone and iPad app is now fully native UIKit, so screens look and behave more like the rest of iOS. Durable sessions load plugins, and the Extensions page shows them.

### Added

- **Client/Server:** Plugins for durable sessions. Oppi loads its built-ins and your plugins (`~/.pi/agent/plugins/` and enabled Pi packages with a `server.ts`), and `/reload` in a durable session reloads them without a restart; a plugin that fails to reload keeps its previous code. **Extensions** lists plugins and Pi extensions together, with Oppi's own plugins under **Built into Durable Sessions**, turned-off rows outlined, load failures under **Needs Attention**, and **Reload**. See [Plugins](docs/extensions.md#plugins).
- **Client/Server:** An extension's page shows what it gives the model: an **About** card (type, where it comes from, where it runs), one **Tools** list, and a page per tool with its description, parameters, and JSON Schema. A prompt section opens its text in the reader, or says it is written for each conversation. `GET /server/resources/extensions/<id>` adds `toolDefinitions` and `promptSections`; older clients ignore them. See [Skills and Extensions pages](docs/extensions.md#skills-and-extensions-pages).
- **Client:** **Settings → Appearance → Theme** opens a gallery with one card per theme, built-in and imported, drawn in that theme's colors. Tap a card to switch.
- **Client:** Before your prompts, attachments, or voice first go through a server to an AI service, Oppi names the service and asks. **Not Now** sends nothing and keeps your draft; **Settings → Privacy & Security → AI Services** lists what you allowed and withdraws it. See [AI sharing consent](docs/privacy.md#ai-sharing-consent).
- **Client/Server:** **Set Up a Computer** installs and starts Oppi on a Mac or Linux computer over SSH and pairs the device when it finishes. A one-line installer sets up Oppi without `sudo`, and `oppi server install` runs it as a systemd user service on Linux. Manual pairing takes the pasted `oppi pair` link, and a pairing code without a signed server identity is refused. See [Install](docs/onboarding.md#install).
- **Client:** Terminal: Herdr and Rex are experiments under **Settings → Experiments**. With Rex on, the **Terminal** tab lists each host's Rex sessions and their panes, a pane opens as a live terminal you swipe between, and Rex on your tailnet opens without SSH. See [Rex](docs/ssh-terminal.md#rex).
- **Client/Server:** Live Voice (experiment) calls are system calls: the status bar, Dynamic Island, and Lock Screen show them, AirPods mute works, and a phone call holds the call. A call strip on every other screen returns to it, and the agent's reply is spoken while it is written. `asr.liveVoiceBackend: openrouter` runs Live Voice with only an OpenRouter key. See [Live Voice (OpenRouter)](server/docs/asr.md#live-voice-openrouter).
- **Server:** A durable session's subagents can work in their own git worktree (`spawn` with `worktree`), and `spawn` can narrow a child's tools. See [Durable Sessions](docs/usage.md#durable-sessions).

### Changed

- **Client:** The rest of the app is UIKit: Settings and its pages, Server Settings, Edit Agent and Edit Schedule, Workspace Settings, Skills, MCP Servers, Extensions, the first-run screen, Usage, and the full-screen readers. Every list now loads the same way, with pull to refresh, one loading row, and a failure row that says what failed and offers **Retry** instead of an alert. Only 3 of the app's source files still import SwiftUI, down from 149.
- **Client:** When a session starts helper sessions, they appear grouped under it in every session list, and the group opens in place; `oppi://thread/<session-id>` opens one. A helper's report arrives as a card that names the sender, and the app icon badge counts only sessions waiting on you. See [Session Threads](docs/usage.md#session-threads).
- **Client:** The editor opens an Agent's or a schedule's prompt and Pi's `SYSTEM.md` and prompt templates. **Auto-Save** is off by default: a file saves when you tap **Done**, after a prompt, or with ⌘S or `:w`. See [Editing workspace files](docs/document-viewers.md#editing-workspace-files).
- **Client:** A chat's **Files** panel is the file browser, and what a session changed is in the **Git** panel. The code reader, diffs, and the file viewer share one comment stash button. See [Files panel](docs/usage.md#files-panel).
- **Client:** **SSH Terminal** is now **Terminal**. Hosts and the bottom bar are set up in **Terminal Settings**, the bottom bar takes custom keys and program shortcuts, scrollback grows to 32 MiB, output parses faster, and the chat bar opens only when you ask for it.
- **Client/Server:** Durable sessions: **Durable Sessions** is a switch in **Server Settings**, durable sessions follow **Pi → Tools** with codemode and MCP, and they get the [Mobile Output Guide](docs/extensions.md#mobile-output-guide) (off until you turn it on), which now tells agents to link the files they touch and embed the images they make. They run on pi-durable 1.5.0, so a run a server crash cut off continues once and then shows a failure card. See [Durable Sessions](docs/usage.md#durable-sessions).
- **Client/Server:** Detail pages (Workspace Settings, an extension, an Agent, a schedule, Pi) end in an Oppi bar that starts an Oppi Control session for the change you describe, and its confirm cards say in plain words what changes.
- **Server:** Session titles come from the `auto-name` extension, off until you turn it on in **Extensions**. See [Auto-Name](docs/extensions.md#auto-name).
- **Server:** Push needs no server setup: the server offers push through Oppi's relay and sends nothing until you turn it on for that server on the phone. `oppi config set push.mode off` turns it off.
- **Server:** Runs on Pi 1.5, and no longer depends on `typebox`, `music-metadata`, or `strtok3`. Audio lengths come from a built-in reader that is faster and uses far less memory.

### Fixed

- **Client:** Audio follows system pauses: a call, Siri, or unplugged headphones pause the player, and the controls and Lock Screen say so.
- **Client:** A server reached through the in-app Tailscale connection no longer stays on "Connecting…" after its first connection attempt failed while Tailscale was starting.
- **Client:** Closing audio or video while its media request waited for authorization no longer crashes the app.
- **Client:** A long Markdown table streaming into a reply no longer freezes the chat.
- **Client:** A message acknowledged after you left its chat no longer comes back as the draft.

### Removed

- **Client/Server:** The thread screen, with its Outline and Waterfall views; `GET /sessions/:id/thread` answers 404.
- **Client/Server:** **Settings → Sessions → Auto-Name** and the server's built-in session titles (`/server/auto-title`, `autoTitle` in `config.json`).
- **Server:** The `oppi.durable` manifest in `package.json` and the `/durable/extensions` routes.
- **Server:** `oppi pair --show-token`.

### Compatibility

- **Compatibility:** Build 57 requires `oppi-server@0.54.0`; update the app and the server together. Against 0.53.0 the Extensions page and the Agent extension picker fail (0.53.0 refuses `?plugins=true`), the Durable Sessions switch cannot load, Pi's `SYSTEM.md` has no pencil, user images in chat history arrive inline, and Oppi Control sessions for extensions and themes show as agents.
- **Compatibility:** `oppi-server@0.54.0` no longer supports Build 56 and older. On Build 56 the thread screen fails ("Thread Unavailable"), the Auto-Name page cannot load or save, and diagnostics uploads are refused. Builds 55 and older also lose user images in history and fail to load some session lists.
- **Compatibility:** Durable extensions load only as plugins: a `server.ts` that default-exports a facet and imports `oppi/v1`. `package.json` `oppi.durable` is no longer read; a package that still declares it is reported until it gets a `server.ts`. See [Plugins](docs/extensions.md#plugins).
- **Compatibility:** The plugin host no longer provides `typebox`. Build tool schemas with `oppi/v1/schema` (pi-schema); an `obj()` rejects arguments it does not declare unless you pass `{ open: true }`.
- **Compatibility:** pi-durable 1.5.0 migrates each durable store on first start, and an `oppi-server` on pi-durable 1.4.0 (0.53.0) cannot open it afterwards. Durable sessions do not survive a downgrade; classic sessions are unaffected.
- **Compatibility:** `GET /server/resources/extensions` lists plugin-only rows only with `?plugins=true`, and `/durable/extensions` is gone; `oppi extensions list|enable|disable|reload` uses the new list.
- **Compatibility:** Inline audio cards show a length before playback only for WAV, RF64, MP3, M4A/MP4, and FLAC. Ogg/Opus, ADTS AAC, CAF, AIFF, and `.weba` still play and show their length once playing.
- **Compatibility:** Every `oppi` command refuses flags it does not know and names them, and `POST`/`PUT /workspaces` refuse unknown or wrongly typed fields with a 400. Scripts that passed extra flags or fields fail until you remove them.
- **Compatibility:** Live Voice with `asr.liveVoiceBackend: yuwp` needs a Yuwp that serves `/v1/realtime` (Yuwp master e465d24 or later). Dictation needs no change.
- **Compatibility:** A server with `autoTitle.enabled: true` and a model keeps naming sessions: the first start backs up `config.json`, moves the model to `~/.pi/agent/auto-name.json`, and turns the `auto-name` extension on.
- **Compatibility:** The one-line installer installs `oppi-server` 0.54.0 or newer and refuses an older version.
- **Compatibility:** **Edit with Oppi** in an installed Mac app fails against this server until the Mac app is rebuilt.

## [0.53.0] - 2026-10-22

Target: iOS `1.1.2` Build `56`, `oppi-server@0.53.0`, and `oppi-mirror@0.53.0` (Pi 1.4.0).

### Added

- **Client:** The workspace file editor is a code editor: syntax color, line numbers, a current-line highlight, a status line, auto-indent, bracket closing, and Markdown styled in source. A customizable key bar sits above the keyboard, hardware keyboards get Mac-style editor shortcuts, and **Settings → Editor** turns on Vim keybindings with Normal, Insert, and Visual modes, text objects, `.` repeat, search, and `:w`/`:q`. See [Editing workspace files](docs/document-viewers.md#editing-workspace-files).
- **Client/Server:** Skill files can be edited in place. On an editable Skill's file, **Edit** opens a menu of **Edit File**, which opens the code editor and autosaves to the server, and **Edit with Oppi**, which starts a session that revises the Skill. Package Skills stay read-only. See [Editing Skill files](docs/document-viewers.md#editing-skill-files).
- **Client:** Quick Session has an **Incognito** pill beside the workspace. Leaving an incognito chat ends the session and deletes it, so it no longer lingers in Your Turn. The workspace list's long-press Incognito Session menu is gone.
- **Client/Server:** The chat **Context** panel breaks the context window down in request order: system prompt, AGENTS files, Skills, messages, tool declarations, MCP tools, and the compaction reserve, plus the tools loaded on demand that cost nothing yet. Collapsible sections list each AGENTS file, Skill, tool source, MCP server, and extension with its size. An extension's page shows its tools and offers **View Source** and **Edit with Oppi**, which starts a session that changes the extension.
- **Client/Server:** **Server Metrics** in the host pill menu shows the server's CPU, memory, and disk and the Oppi server process's CPU, memory, and sessions over the last 30 days. The menu item appears only while sampling is on. On macOS and Linux it reads the machine; in Docker or another container it reads the container's own usage against its limits. The Server section moved there from Usage, and **Server Settings → Server Metrics** turns sampling on and adds the menu item. It is off until you turn it on, and off costs nothing. See [Server configuration](docs/server-configuration.md#server-metrics).
- **Client/Server:** Read aloud: a speaker under a finished assistant reply reads it with the server's text-to-speech provider, an OpenAI-compatible server such as Yuwp or Grok voice, set with `oppi config set tts` and a server restart. Grok voice also needs an xAI sign-in or API key before the speaker appears. With `tts.provider` set to `yuwp`, speech streams as Yuwp synthesizes it; other providers start after the first sentence while the rest is synthesized. See [Read aloud](docs/server-configuration.md#read-aloud).
- **Client:** Usage adds 1y and All ranges for token and cost history.
- **Client:** **Edit Agent → Chat Style** gives an Agent its own chat style (Full, Compact, or Chat) on this device, so its sessions can look different from the **Settings → Chat → Style** default. See [Agents and schedules](docs/usage.md#agents-and-schedules).
- **Server:** `oppi extensions list|enable|disable <name>` turns any durable extension, Oppi's built-ins such as `sql-explorer` included, off or on for durable sessions without a restart. See [Plugins](docs/extensions.md#plugins).
- **Client:** SSH Terminal: touch and hold the terminal, then lift, for **Open**, **Copy**, and **Paste**. **Open** opens a web link like other links in the app, and a path on a host that is also a paired Oppi server in Oppi's file viewer, or Files for a folder. A pasted image is saved on the host and its path pasted, so Claude Code and pi in direct typing get the image. Hold and drag still selects. The terminal keyboard's bar has two rows of keys that scroll together, with the chat button and ⌄ (hide keyboard) pinned at the right on a tinted dock. The input bar's key strip scrolls too, instead of paging. See [SSH Terminal](docs/ssh-terminal.md#input-bar-touch-and-keyboard).
- **Client:** SSH Terminal keyboard: the keyboard's mic dictates into the shell as you speak, each revision replacing the last, the space-bar trackpad moves the shell's cursor, held Delete speeds up to whole words after a second, and a hardware keyboard adds ⌘C, ⌘K, and ⌘. (Esc), Option as Meta, and Shift-Return and Option-Return for apps that read them. See [SSH Terminal](docs/ssh-terminal.md#hardware-keyboard).
- **Client:** SSH Terminal shows OSC 9;4 progress reports as a ring around the status symbol in the bottom bar: filled to the percentage, spinning when the program gives none (still under Reduce Motion), red on an error, dashed on a pause. A report that is not renewed clears after 15 seconds. See [SSH Terminal](docs/ssh-terminal.md#progress-osc-94).
- **Client:** SSH Terminal: with more than one terminal open, a **Switch terminal** button beside **…** lists every open host and folder terminal, so you can jump between them without reconnecting; Reconnect, Edit Host, and your chat-bar draft follow the terminal you chose. See [SSH Terminal](docs/ssh-terminal.md#switching-terminals).
- **Client:** SSH Terminal: at a password prompt (`sudo`, `su`, `ssh`) the keyboard bar and the chat bar's key strip offer **Fill Password** for a host with a saved password: its saved sign-in password, or a new optional **Sudo Password** on hosts that sign in with this device's key. Every tap asks for Face ID, Touch ID, or the passcode, naming the host, then types the password without pressing Return. See [SSH Terminal](docs/ssh-terminal.md#filling-a-password).
- **Client:** SSH Terminal draws images sent with the Kitty graphics protocol, so `kitten icat`, chafa, and an agent's image output appear in the grid instead of escape-code garbage. Pictures scroll with their rows, layer under or over the text by their z-index, and each screen stores at most 64 MB of decoded images; a PNG that declares more is refused from its header, before it is decoded, and one frame draws at most 256 images. Image data marked as PNG must really be PNG, so no other image decoder sees bytes from the host. Receiving a hostile image can still briefly use about 1.2 GB inside libghostty. Only images sent inside the escape code are accepted; a program can never make the app read a file on this device. See [SSH Terminal](docs/ssh-terminal.md#images).
- **Client/Server:** Live Voice is an experiment, off by default: turn it on under **Settings → Experiments → Live Voice**, then long-press the composer mic in a chat and choose Live Voice to talk to that session hands-free, with its model, tools, and history. What you say arrives as your message, and the agent answers out loud with a `speak` tool it has only during a call and is asked to acknowledge each request before it starts working; if it never speaks, the start of its reply is read. Long-press the mic in Quick Session, press the **Live Voice** control (Control Center, Lock Screen, Action Button), or say "Talk to Oppi" to start a new session straight into a call; the Shortcuts **New Session** action also picks the mode (Message, Dictation, Live Voice), the Agent, and the workspace. See [Usage](docs/usage.md#siri-quick-session-and-the-share-sheet). With the experiment off, the control and the "Talk to Oppi" and "Call Oppi" Shortcuts open Quick Session, which says to turn the experiment on and keeps your draft. The Live Voice choice appears only while the server's voice backend is ready. `asr.liveVoiceBackend` picks it: `yuwp` listens with local ASR at `asr.sttEndpoint`, sends one message each time you pause, and speaks with the read-aloud `tts` voice; `grok-voice` listens and speaks with Grok Voice and the server's xAI sign-in, so the call's audio goes to xAI. During a call the chat input bar is the call: the dictation indicator moves with your voice and the agent's (tap it to mute), what you say shows in the field until it is sent, End takes the place of Send, and you can still type and send; a draft from before the call comes back when it ends. A call asks for microphone access before it starts, keeps going past the app's 10-minute sign-in refresh, rejoins after a server restart, and ends and releases the microphone when the server drops it for good. Approvals during a call are answered on screen. Deleting a session deletes its call records, and the server removes ended calls after 24 hours. See [Server configuration](docs/server-configuration.md) and the [Privacy Policy](docs/privacy.md#live-voice).
- **Client:** SSH Terminal stays connected when you leave its screen and keeps reading the shell's output for about 25 seconds after Oppi goes to the background, then closes the connection, so short trips no longer drop the shell. A reconnect within 5 minutes of your last Face ID, Touch ID, or passcode approval for that host signs in without asking again. See [SSH Terminal](docs/ssh-terminal.md#keeping-a-terminal-open).
- **Client:** SSH Terminal: **Open Terminal here** opens the folder inside the host's own multiplexer when its **Run on Connect** command starts one, so the folder is still there after a disconnect. With `herdr` it focuses the Herdr workspace that already has a pane in that folder, or creates one, and a chat's git worktree opens as a Herdr worktree; with `tmux` it attaches that folder's tmux session, creating it the first time. A host whose command is anything else keeps the login shell in the folder, and a saved host that runs a multiplexer is preferred over one that does not. A failed Herdr open says why and offers **Retry**, and a chat whose worktree cannot be found says so instead of opening the workspace root. See [SSH Terminal](docs/ssh-terminal.md#open-terminal-here).
- **Client:** SSH Terminal takes its colors from the host's Ghostty theme, so a shell looks the same here as in Ghostty on that machine: palette, background, foreground, cursor, and selection. Oppi reads the host's config each time a terminal connects, keeps the last read for each saved host so the next connect paints right away, and leaves a host without Ghostty on Oppi's own colors. **Terminal Colors** in the host form chooses per host between the host's theme, the Oppi theme, or a named theme from the host's theme folders. See [SSH Terminal](docs/ssh-terminal.md#colors).
- **Client/Server:** SQLite explorer (Durable Sessions experiment): durable sessions can open a `.sqlite` file in the workspace, list its tables, and run read-only queries, shown in a Data widget. A database another program closed in WAL mode opens as a snapshot. It needs the `sqlite3` command on the server; the Docker image includes it.
- **Client/Server/Relay:** Experimental, best-effort, end-to-end-encrypted push through Oppi's free relay at `push.oppi.chaosdonkey.dev` ([spec](protocol/push/spec.md)): turn on **Server Settings → Notifications** (Push Notifications) after the server sets `push.mode relay`. You get Needs you (approvals, questions, sign-ins) showing the question or approval it waits on, as a Time Sensitive notification that can break through a Focus, Session Failed when a top-level run stops with an error, and messages the agent sends on purpose with the new `notify` tool when it has finished something for you to read or you asked to be told ("notify me when the tests finish"); there is no alert for every finished run. Top-level sessions get `notify` only while push is on, and failed-run and agent alerts show even with Oppi open unless you are in that chat. The app icon badge counts sessions that need you or have an unseen result, each once, and counts down as soon as you open one, which also clears its notifications. The server sends a phone only the alert types its app can open, and opening Oppi clears any "You have a new notification" alerts it could not read. Each device gets at most 100 pushes a day, alerts and Live Activity updates together with 30 always kept for alerts, and 10 alerts a minute (preliminary limits that may change), with room kept for approvals on each server. App Store and TestFlight builds need App Attest to turn push on, and each phone holds one relay registration. Before push turns on, the app says the relay and Cloudflare see the push token and alert timing, and that App Attest tells Apple this install uses push, with a Privacy Policy button. See [Push notifications](docs/server-configuration.md#push-notifications) and the updated [Privacy Policy](docs/privacy.md#push-notifications).
- **Client/Server/Relay:** Live Activities (experimental): turn on **Live Activities** in Server Settings' Notifications section (off by default) for one Lock Screen and Dynamic Island card per server that shows counts only, such as "3 running · 1 needs you"; each thread counts once, so a lead whose subagents are still working counts as running. With push on for that server, the server starts, updates, and ends the card through the relay while Oppi is closed, at most once a minute and from the phone's 100 pushes a day, using what alerts leave up to 70 (preliminary limits that may change); a card's end goes out even after the day's pushes are used up. A dismissed card stays away until nothing is running or waiting. Without push, the card updates only while Oppi is open. Turning Live Activities on with push on, or push on with Live Activities on, first says the card's two counts go to the relay, Cloudflare, and Apple unencrypted. See [Live Activity](docs/server-configuration.md#live-activity) and the [Privacy Policy](docs/privacy.md#push-notifications).

### Changed

- **Client:** SSH Terminal is no longer an experiment. **Settings → SSH Hosts** and **Terminal** below **MCP Servers** are always there, and a workspace's and a chat's Terminal work wherever the folder can open. See [SSH Terminal](docs/ssh-terminal.md).
- **Client:** Dictation uses on-device speech unless you chose **Server** under **Settings → Voice & Dictation → Dictation Engine**. If you never picked an engine, this update switches you from Server to On-device; a choice you made is kept. See [Usage](docs/usage.md#voice).
- **Client/Server:** A chat's user photos are stored on the server once and fetched by the app, so reopening a chat with screenshots no longer downloads megabytes of image data on every history load. See [Attachment rendering](docs/attachment-rendering.md#stored-images-in-chat-history).
- **Client/Server:** The read-aloud speaker, server dictation, and Live Voice (once its experiment is on) appear only while their backend is reachable, and **Server Settings → About This Server → Voice** shows each backend's state. With Engine set to Server, the mic records on-device while server dictation is unavailable. See [Voice backend health](docs/server-configuration.md#voice-backend-health).
- **Client:** The chat screen, composer, Ask card, Session Outline, session lists, Files, Quick Session, Schedules, Agents, the model picker, and most sheets and settings pages are rebuilt in UIKit, so opening chats, scrolling, and moving between screens is faster.
- **Client:** Long-press and double-tap on your messages and assistant replies select text instead of opening a Copy menu or copying the whole message. Finished replies no longer have a Copy button under them.
- **Client:** The Ask card keeps Send and Ignore in reach: long options wrap, and a long list scrolls inside the card.
- **Client:** Annotating an image in the composer: **Add to Chat** is a checkmark, with Undo and Redo beside it.
- **Client:** Mermaid diagrams lay out for the width they are shown at, in chat and full screen, instead of one phone-sized canvas that was then shrunk. A diagram that would overflow tightens its spacing, rewraps labels, or turns top to bottom (or, for mindmaps and timelines, switches to an outline or top-down layout), whichever keeps its text largest.
- **Client:** Scrolling up in a chat loads earlier messages before you reach the top, without moving what you are reading. The **Show earlier messages** button is gone.
- **Client:** The chat composer is clear Liquid Glass, like its pills and the app's floating controls, instead of a near-opaque panel.
- **Client:** Durable Sessions experiment: new sessions start Classic; the composer's pill switches one launch to Durable, and **Start Sessions as Durable** makes Durable the default. Durable sessions show ∞ in All Sessions, and the sidebar's Durable list is gone. A durable session's Session Outline is its timeline alone, with no Timeline/Tree switch: a durable session has no tree, so you fork from a message to branch.
- **Client/Server:** Durable sessions run saved Agents (`engine: "durable"` in `oppi session create --agent` and schedules, and the app's Quick Session follows its Durable default and engine pill for a saved Agent too). They manage children with one `subagent` tool instead of four `session_*` tools, and list them in a Subagents pill above the composer, as the subagents example extension does. A working child's row shows what it is doing (the tool it is running, or the latest lines it is writing), and tapping a row opens that child; a child the session is waiting on shows that right under its subagent tool row instead. A child still waiting on a background job of its own stays Working, "Waiting on background work", until it answers again, and the `subagent` tool's `wait` (and `spawn` with `wait: true`) returns that final answer. A job that may never end, such as a dev server, does not hold `wait`: once the child is idle with only its own jobs running, `wait` returns its latest answer with a note naming them. Children nothing is waiting on stream to the phone only while the pill is open.
- **Server:** Every subagent stops once it answers with nothing of its own pending, instead of staying loaded until the idle timeout: `oppi session create` from a session (and so the `subagent` tool) auto-stops the child unless it passes `--no-auto-stop` (`auto_stop: false`). A durable child starts again on a message or `wait` from its parent, or when you open it from the Subagents pill, and the parent is told why when it cannot; `oppi session resume` brings back a classic child. Sessions you start yourself, in the app or through the control conversation, keep the idle timeout.
- **Server:** `background-jobs` no longer keeps a final turn open while another extension reports a pending wake, so a lead's subagent reports reach it while its own job runs.
- **Server:** A durable extension is declared in its Pi package's `package.json` (`"oppi": { "durable": { "entry": "./durable.ts" } }`) and default-exports a plain pi-durable extension. See [Plugins](docs/extensions.md#plugins).
- **Server:** Durable sessions log failures that pi-durable does not hand back to the caller, such as a throwing extension hook or listener, as `durable_store.report` warnings in the server log, with the task, conversation, and extension involved.
- **Client:** The SSH terminal has no navigation bar. Back and a button holding program status, Herdr, the terminal switcher, and **…** sit in a bar at the bottom, which gives its rows back to the terminal while the keyboard is up. The chat bar grows over the terminal as you type instead of resizing it, keeping the program's cursor row in view. See [SSH Terminal](docs/ssh-terminal.md#input-bar-touch-and-keyboard).
- **Client:** Sheets follow your light, dark, or system theme, and a sheet opened from a navigation page shows its own title and buttons.
- **Client:** On iPad, Outline, Files, Git, and Context open in a column beside the chat instead of full screen, and the top bar button of the open panel shows as selected.
- **Client:** A chat's Git status moves from the strip over the timeline to **Git**, a top bar action in the menu by default (pin it as a button, with a changed-file count, in **Settings → Chat → Top Bar**), which opens a Git panel with the branch, changed files, and a commit graph of every local branch that marks the branches other worktrees have checked out. A session in its own worktree lists every change there, including ones its shell commands made; a session in the main checkout lists the files it edited, with **All changes** one tap away. See [Git panel](docs/usage.md#git-panel).
- **Client:** A chat's top bar shows only the context ring by default; Files, Git, Outline, and Terminal are in its **…** menu, which shows each one's summary beside its name (Git's lines added and removed and commits ahead of and behind upstream). **Settings → Chat → Top Bar** pins and orders them. A top bar you customized keeps exactly its buttons, with Git added to its **…** menu, and a chat on the default bar says once where the tools went.
- **Client:** A server Skill's files open faster, in the same reader as other host files, so images, PDFs, and images inside Skill Markdown show too. Its file list opens without reloading the Skill.
- **Client:** Back on a pushed screen is a chevron only, so titles and bar buttons keep their room, and search in All Sessions, a workspace, Files, Skills, and Extensions uses the system search bar.
- **Server:** Embedded Pi runtime 1.2.0 → 1.4.0. Durable sessions keep their system prompt and tools after compaction, Claude Opus 5 and Haiku 5.5 can run with thinking off, more provider outages retry, and a tool call with malformed JSON fails instead of running with partial arguments. In durable sessions, a retry backoff survives a server restart. Classic sessions recover from an answer cut off at the output limit instead of failing every later request, and the `grep` tool ignores your ripgrep config file.
- **Client:** Inline Markdown videos show a still frame with a play button and build their player only when you tap play, in chat and the full-screen reader. Scrolling through a chat with many videos no longer starts a player for each one. See [Markdown inline video](docs/attachment-rendering.md#markdown-inline-video).
- **Client:** Every search field matches the same way: the session timeline and tree, Files, `@` file and `/` command suggestions, models, sessions, Skills, Extensions, icons, and time zones. Words can come in any order, case and accents are ignored, and abbreviations such as `wf` for `web_fetch` or `fbv` for `FileBrowserView` work, without matching letters scattered across a paragraph.
- **Server:** In a Git repository, `@` file suggestions and Files search list tracked files and new files no ignore rule matches, and leave out Git-ignored ones like terminal Pi's `@`. They load much faster in large repositories, and source files no longer drop off a list filled with ignored files. Sandbox workspaces and folders outside Git still include ignored files. See [Document viewers](docs/document-viewers.md).
- **Client/Server:** Extension status, widgets, titles, and working text reach only the open chat of their session, not every connected app. With several busy sessions, the iPhone app uses less CPU on every screen, since a per-second working timer in one session no longer redraws the chat you are reading. In the chat itself, that timer now updates only the working row instead of rebuilding the timeline every second.
- **Server:** The Release Preflight Grafana dashboard adds voice playback latency and errors and a device CPU and memory table by screen and app state. It drops panels for metrics the app no longer sends (app launch, timeline hitch, remote ASR chunks, internal dispatch latency, inbound queue depth) and the WebSocket lane tables that duplicate Server Health.
- **Client/Server:** Sending a screenshot or photo is faster. New servers default `images.autoResize` to `true`, so the app shrinks images larger than 2000 px before upload, the size Pi would shrink them to anyway, without stalling the composer. See [config schema](server/docs/config-schema.md#images).
- **Client:** Code in the file editor and in rendered documents follows **Settings → Text → Code Text Size** only, like tool output, diffs, and the terminal, instead of also following Dynamic Type. Every step of the Code Text Size slider now changes the size.
- **Client:** Commit file diffs and the Changes review have the same Viewing Options as full-screen diffs: text size and Wrap Text, shared with them.
- **Client:** Files a session touched outside Git, in a chat's **Files → Changed**, open in the same viewer as other files, which plays video and audio and shows PDFs.
- **Client:** Edit tool rows, the quiet strip, and Session Outline no longer label line counts as Requested.
- **Client:** The workspace sidebar's checkmark counts only sessions that are still loaded and finished, like Working and Your Turn; stopped sessions no longer count.
- **Build:** `server/setup.sh` installs with `npm ci` from `package-lock.json` and needs Node.js 22.19 or later; it no longer uses Bun, and `server/bun.lock` is gone.
- **Server:** The sandbox runs on Gondolin 0.14.0, which no longer depends on `node-forge` (GHSA-86w9-cpqp-85rv) and processes a sandbox's file requests strictly in order, so a workspace mount can't be raced to reach files outside it. `npm audit` for the server's runtime dependencies is clean.

### Fixed

- **Server:** If the speech service stops between the health check and the start of dictation, the phone says that speech recognition is unavailable and to check the service, instead of "STT failed to start: STT session create failed: (network)".
- **Client:** Opening a chat that holds large screenshots no longer freezes the app for several seconds or briefly uses over a gigabyte of memory, and the chat no longer stalls when a new message arrives in it.
- **Client:** Scrolling past a long subagent report with a table no longer freezes the chat for several seconds.
- **Client:** When iOS starts Oppi in the background while the phone is locked, for example to start a Live Activity, opening Oppi later no longer shows onboarding to a paired user or clears the cached session lists and chats. Siri, Shortcuts, and the share sheet ask you to unlock the phone instead of saying no server is paired. If Oppi still can't read its saved servers, it says so and offers Retry instead of showing onboarding.
- **Client:** Markdown headings and inline code scale with **Message Text Size**, so headings stay larger than body text at every size, and numbered list items are the same size as other text. Changing Dynamic Type updates open chats without relaunching the app.
- **Client:** In full-screen readers, raising **Text Size** at accessibility text sizes no longer makes text smaller, and **Standard** spacing looks the same at every text size. See [Text size](docs/document-viewers.md#text-size).
- **Client:** A notification tap opens the session on the server that sent it, even when another server is active or Oppi was not running.
- **Client:** A session tap that arrives while pairing is still finishing opens after pairing completes instead of being dropped, and a tap that arrives while the device is locked opens after unlock.
- **Client:** A link to an unreachable server says so once, keeps the request, and opens it when Oppi returns to the foreground and the server connects; links are dropped 10 minutes after they arrive or when their server is removed.
- **Client:** Every link in the app follows **Settings → Open Links**; a web link in a chat, an extension surface, Settings, or onboarding no longer jumps to Safari when the in-app browser is selected, and non-web links such as `mailto:` still open the system app.
- **Client:** A Quick Session asked for while Oppi is still launching or showing onboarding opens as soon as the shell is ready instead of being ignored, and a link in an extension surface to another session behaves like a chat link (Back returns to where you were).
- **Client:** A single tap inside an expanded tool row, such as beside a call in a code cell or on an audio message, no longer collapses the row; only the header does. A double-tap anywhere in a code cell now opens the full-screen reader.
- **Client:** Every tool row now expands and collapses at once, without a resize bounce. Code cells, Markdown file reads, and extension results no longer bounce while their content settles, matching `bash` and `edit`.
- **Server:** `oppi session send --follow-up` and `--steer` no longer fail with "requires an active streaming turn" when the session is idle or finishes its turn just before the send. An idle session is prompted right away; a busy one queues or steers as before.
- **Server:** Steers and follow-ups now count as session messages and update the session's last-message preview when the agent takes them; a withdrawn one never counts.
- **Client:** A steer or follow-up sent just as the agent finishes its turn is sent as a new message instead of failing with "Steer failed" or "Follow-up failed: … requires an active streaming turn" and coming back as the draft.
- **Client:** Very large Mermaid diagrams, such as a long flowchart chain, a big sequence diagram, or a deep mindmap, render as diagrams in chat and the Markdown reader instead of showing their source.
- **Client:** A running `write` of a Markdown file keeps updating as it streams, in the expanded row and in the full-screen reader opened from it. Before, both stopped after the first few lines.
- **Server:** A scheduled run that fails because its Agent's selected Extensions or Skills are unavailable now says which ones (for example `agent_extensions_unavailable: extension_…`) in the run error and the server log, instead of only the error code.
- **Client:** Pairing by QR code or **Connect Manually** with a server you already paired, whose identity has since changed, now asks you to confirm a trust reset ("Server identity changed"), as invite links, Tailscale, and SSH pairing already did, instead of an ordinary trust prompt.
- **Server:** With `asr.provider` set to `xai` but no xAI sign-in or API key, the app no longer offers server dictation that fails on every take.
- **Client:** A message sent from Quick Session no longer comes back as the draft the next time you open Quick Session.
- **Client:** A sent message's images and files leave the input bar along with its text, and come back if the send fails.
- **Client:** Leaving a chat right after sending no longer marks the message as failed and puts it back in that chat's composer.
- **Server:** An idle session no longer stops at the idle timeout, or when an `--auto-stop` session's turn ends, while it still waits on a background job or a supervised subagent, so the lead now wakes when that work finishes; an `--auto-stop` session stops after the turn that work starts, and now also stops at the idle timeout when nothing wakes it. Extensions can hold the idle timeout the same way; see [Pending wake](docs/extensions.md#pending-wake-extension-api).
- **Server:** A background job killed by a server restart, reload, or Stop is now reported to the agent with its next turn instead of being silently lost. After a server restart or crash, an idle session that was waiting on a job gets the same continuation prompt as a session stopped mid-turn, so it wakes and learns which job died instead of sitting idle until the idle timeout stops it.
- **Server:** In a durable session, every answer a background subagent gives reaches its parent, not only the first.
- **Server:** In a durable session, messages queued behind a run that fails start the next run after its error, as in classic sessions, instead of waiting in the inbox until you send another message.
- **Server:** Deleting durable sessions (Durable Sessions experiment) now deletes their conversations from the server's `durable/` store. One store holds a session, the subagents it spawned, and its forks, and it is deleted with the last of them. Before, the conversations stayed on the server after every session was deleted. See the [Privacy Policy](docs/privacy.md#session-and-workspace-deletion).
- **Server:** `oppi session search` without `--workspace` or `--all` no longer fails with "Worktrees are not available for sandbox workspaces" when any sandbox workspace exists. It infers the workspace from the current directory again.
- **Client:** An open chat whose session changed many files in a dirty checkout no longer keeps the phone's CPU busy. Its changed-files list matched files far too slowly, and every session update redrew it.
- **Client:** In a long session that is still working, scrolling up loads earlier history all the way to the start, and Session Outline jumps to rows that are not loaded yet land on them. Before, older history stopped loading once new output arrived, a jump to an unloaded row did nothing and left later rows missing, and the chat could stop following new output.
- **Server:** In a mirrored terminal session, a question, confirmation, or other prompt the agent opens while the mirror is reconnecting, such as during a server restart, now appears on the phone once the mirror reconnects. Before, it showed only in the terminal and the phone sat on "Waiting on you" with no way to answer.
- **Client:** Tapping a row in Session Outline, including a search hit, closes the outline so the chat is visible, lands on exactly that row just below the top bar, and keeps it there while rows above it finish loading. After the outline closes, the row lifts slightly with a soft tint and a light tap (the tap follows Settings > Haptic Feedback; Reduce Motion keeps only the tint).
- **Client:** Session timeline search highlights the letters that match what you typed. Before, rows could keep highlights from an earlier keystroke or show none, and equally good matches came back out of order; they now stay in timeline order.
- **Server:** Session Outline rows for assistant replies jump to the reply again. Replies that followed hidden reasoning, a tool call, or split text pointed at a row the chat did not have, so tapping them did nothing.
- **Server:** Commit, Changes, and session file diffs show a minimal set of changed lines; a very large diff that reaches the matcher's limit can show a few extra. Before, about a third of file diffs could show a blank line that was not in the file and shift the line numbers after it.
- **Client/Server:** Word highlights in diffs, including edit tool calls and conflict review, mark only lines that were actually edited, not unrelated lines that happen to sit side by side in a rewrite, and long edited lines highlight the changed words instead of the whole line. An edited phrase paints as one highlight instead of a box per word. Diffs of rewritten prose, such as a trimmed changelog, open and scroll faster, and commit file diffs no longer download both full copies of the file. Expanded tool rows and full-screen diffs show syntax colors together with word highlights; before, each lost one of them.
- **Client:** Commit file diffs and the Changes review scroll smoothly on long diffs and long lines.
- **Server:** Sandbox sessions, classic and durable, discover Skills and read `AGENTS.md`, `CLAUDE.md`, and Skill files through the VM, so a symlink can no longer put a file the VM hides, such as `.env`, into the prompt. Classic sandboxes no longer hang at start on `.agents/skills` loop links, and `/skill:name` there reads through the VM instead of failing on the guest path on the host.
- **Client:** The iOS app on a Mac no longer crashes opening New Workspace, Add Server, or Connect through Tailscale.
- **Client:** Several audio cards in one message no longer collapse onto each other.
- **Client:** Choosing an Ask option and sliding your finger off the row no longer sends it, and the expanded Ask follows a theme change.
- **Client:** Blank thinking blocks, such as the ones some local models emit before each tool call, no longer leave empty rows in the chat.
- **Client:** File links in chat no longer draw a broken underline under names with `_`, such as `Alex_Doe_Resume.pdf`. Web and session links keep their underline.
- **Server:** A retried prompt or steer with an attachment is no longer rejected as a conflict after its turn has landed.
- **Client:** SSH Terminal: holding Delete on the on-screen keyboard repeats while typing in the terminal. A dictated phrase with a newline asks first, like a multi-line paste.
- **Client:** SSH Terminal switches the keyboard to secure entry at `Password:`, `sudo`, passphrase, and PIN prompts and shows **Secure Input** on the keyboard bar, so third-party keyboards, dictation, and keyboard learning no longer see the password. While the chat bar holds the input, typing moves to the terminal for the prompt and back afterwards, so a password never lands in a draft.
- **Client:** SSH Terminal uploads attachments to a folder of the signed-in user's own (`$TMPDIR/oppi-ssh`, or `/tmp/oppi-ssh-<uid>` when the host sets no `TMPDIR`) and refuses one that is a symlink or belongs to someone else, so another user on the host can no longer swap a file before the agent reads it.
- **Client:** Editing a staged review comment shows one Save and one Cancel.
- **Server:** Stop on a durable session that is waiting for a busy child session now ends the wait at once, instead of holding the session until the child's turn ends.
- **Server:** The server records ask round-trip time again for the local Grafana Server Health dashboard; answered asks were dropping the sample. The Release Preflight MetricKit CPU and GPU panel loads instead of failing on summarized payloads.
- **Server:** The server's HTTP client (undici) is updated past the October 2026 security advisories.

### Removed

- **Client:** The SSH Terminal's migration of the single saved host from before Build 53.
- **Server:** Classic sandbox sessions no longer load your global Skills; they discover Skills inside the workspace, through the VM.
- **Client/Server:** The Live Remote Screen experiment and the Mac app's Capture window.
- **Client:** Recovering pairings from the Keychain when Oppi's list of paired servers is missing, in the app and the share sheet, including the move of pairings saved before the shared Keychain group.
- **Client:** The Git bar's "touched in another session" marker. It saw another session's files only if you had opened that chat since launching Oppi, and it never saw changes made through `bash`.
- **Protocol:** Estimated session line counts: `changeStats.addedLines` and `changeStats.removedLines` are always `0`, kept only so Build 55 can still load sessions, and the `chat.session_added_lines` and `chat.session_removed_lines` metrics are gone. They were estimated from `edit` and `write` arguments and missed every other change; line counts come from Git.

### Migration notes

- **Compatibility:** Build 56 requires `oppi-server@0.53.0`. Against 0.52.0, read aloud and Server Metrics are hidden, push alerts can show only "You have a new notification", and **Edit with Oppi** on an extension fails. Update `oppi-mirror` to 0.53.0 for the fix to prompts opened while the mirror reconnects; 0.52.0 still works.
- **Client:** Oppi no longer rebuilds paired servers from the Keychain. Pair your servers again after you delete and reinstall Oppi, and pair again any server whose pairing was saved before the shared Keychain group and never moved.
- **Server:** Read aloud and Live Voice speech stream from Yuwp only with `tts.provider` set to `yuwp`. A `tts` config with `provider: "http"` pointed at Yuwp keeps working but waits for each passage's whole WAV; run `oppi config set tts.provider yuwp` to stream.
- **Server:** Subagents launched with `oppi session create` from a session, or with the `subagent` tool, now stop once they answer. Pass `--no-auto-stop` (`auto_stop: false`) to keep one open, or run `oppi session resume <id>` before messaging a stopped classic child. Retrying a keyed child launch made before this update reports an autoStop conflict unless it passes `--no-auto-stop`.
- **Server:** Conversations of durable sessions deleted before this update stay in `$OPPI_DATA_DIR/durable/sessions/<store-id>/`. The directory name is the store id, not a session id: forks and subagents keep using a deleted session's store, so do not compare it with `oppi session list`. To reclaim space, stop the server, list the stores still in use with `sqlite3 "$OPPI_DATA_DIR/session-state.db" "SELECT DISTINCT durable_store_id FROM session_state_sessions WHERE durable_store_id IS NOT NULL"`, and remove only the directories not in that list.
- **Server:** Existing servers keep the `images.autoResize: false` saved in `config.json`. Run `oppi config set images.autoResize true` for faster image sends, or keep `false` to store full-size originals in sessions.
- **Server:** The first start opens each durable store (`$OPPI_DATA_DIR/durable/`) with pi-durable 1.4.0, which migrates its SQLite file for good: an `oppi-server` built on Pi 1.3.0 or earlier cannot open it afterwards, so durable sessions do not survive a downgrade past this release. Classic sessions are unaffected.
- **Server:** Durable extensions found only by the file name `durable.ts`, or exported with `defineDurableExtension`, no longer load. Declare the entry in `package.json` and default-export the extension.
- **Relay:** If you run your own push relay, deploy this release's relay before you use it with Build 56: the app's Live Activity state upload and the server's Live Activity sends use endpoints an older relay does not have.
- **Server:** `experimental.desktopLiveView` is gone. The server ignores it in an existing `config.json`, but `oppi config validate` reports it as an unknown key until you delete it.
- **Server:** Server resource sampling (`server-metrics-*.jsonl`) is now opt-in with `serverMetrics.enabled`, default off. The Grafana Server Health resource panels and the release gate's event-loop stall check have no new data until you turn it on in Server Settings or with `oppi config set serverMetrics.enabled true`.

## [0.52.0] - 2026-10-14

Target: iOS `1.1.2` Build `55`, `oppi-server@0.52.0`, and `oppi-mirror@0.52.0` (Pi 1.2.0).

### Added

- **Client:** App Lock (Settings → Privacy & Security) locks Oppi after a chosen time in the background and unlocks with Face ID, Touch ID, or the passcode. While it is on, the app-switcher snapshot and ask notifications hide session text, and destructive or credential actions ask for authentication first. Audio and video keep playing.
- **Client:** Lock a server, workspace, or session on this device from Server Settings, Workspace Settings, or the session's long-press menu. Opening a locked item from anywhere asks for authentication, and lists, search, and notifications show only its name, time, and status. Incognito sessions are always locked while App Lock is on.
- **Client/Server:** A new device that pairs through Tailscale, an invite longer than 90 seconds, or `auth.module` must be approved within 2 minutes on a device you already paired, with Oppi open. The host's `oppi` CLI cannot approve. A default 90-second invite and the first device pair as before. See [Onboarding](docs/onboarding.md#approving-a-new-device).
- **Server:** `auth.tailscalePairing: false` turns off Tailscale pairing, and `auth.module` loads your own module that can refuse requests or approve pairings. Paired Devices shows how each device paired. See [Server configuration](docs/server-configuration.md#auth-module).
- **Client:** The full-screen audio player has speed (0.75×–2×), chapters from M4B/MP4 files, resume for recordings of five minutes or more, and a sleep timer. `.m4b` files open in the player.
- **Client:** Speaker-tagged WebVTT or ASS sidecars show as a script with a cast, speaker colors, and the current line highlighted; tap a line to jump there. Stage directions such as `[laughs]` show as tags.
- **Client/Server:** Inline audio cards show the clip's length before you press play.
- **Client:** Every session row has one long-press menu: Open, Stop or Resume, Lock, Copy Session ID, and Delete.
- **Client:** The text-selection menu has a microphone that opens a comment draft and starts dictating.
- **Client:** Nerd Font icons show in tool output and the SSH terminal with any code font.
- **Client:** SSH Terminal: text a host program copies (OSC 52) goes on the iPhone clipboard, the terminal reconnects when you return to Oppi, and programs that report status (OSC 7501, such as Pi 1.1.0+) show a status symbol and a card when they need you. Program notifications (OSC 9/777) use the same card. See [SSH Terminal](docs/ssh-terminal.md).
- **Server:** `oppi session wait` reports each session's program status, and `--program-status` shows it in the terminal while waiting.
- **Client/Server:** Experiment: Live Remote Screen plays the Mac window granted to this phone.
- **Client/Server:** For a server running from an `npm link`ed checkout, About This Server offers **Rebuild & Restart** when the checkout changed, instead of an npm update.
- **Server:** Durable control conversation (`oppi control open`, `oppi control send`): manage Agents, Schedules, and sessions by chat. Every write waits for a confirm card in the app. See [Extensions](docs/extensions.md).
- **Server:** `--idempotency-key` on `oppi agent create` and `oppi schedule create`, and `--turn-id` on `oppi session send`, make retries safe.
- **Server:** Durable sessions load extensions from Pi packages, and `oppi extensions reload` swaps in new code without a restart. A package that fails to load keeps its previous code.
- **Client/Server:** Messages between durable sessions (a child's task, its report, a sent message) show as a card naming the sending session instead of as your own message.

### Changed

- **Client:** **Settings → Chat → Style** picks Full, Compact, or Chat. Chat is a messaging layout: your prompts are bubbles and each turn's work folds into one pill. It replaces the Compact Turns toggle.
- **Client:** Your prompts are an elevated card that stands apart from replies, and built-in themes set their contrast automatically so prompts, reply cards, and inline code stay readable. See [Custom themes](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/themes.md).
- **Client:** Custom Themes: describe a theme to have an Oppi session write it, or choose **Edit with Oppi** on an existing one.
- **Client:** Session rows, threads, and the inbox show one status from the server: Working, Needs approval, Question, or Sign-in, then Done or Error until you open the session, then Idle or Stopped. Idle is no longer green.
- **Client:** Extension notifications are a chip above the composer that names the extension, instead of a sheet you must dismiss.
- **Client:** Settings, Server Settings, and Workspace Settings are short indexes with one page per topic. Workspace toggles apply right away, so there is no global Save. Settings → Network is gone, and Customize Rows moved to **Settings → Sessions → Session Rows**. Destructive actions ask first.
- **Client:** "Require Face ID" is now **Confirm New Servers**, and MCP transports are named HTTP and stdio.
- **Client:** Durable Sessions experiment: new sessions start durable, and the composer's **∞ Durable** pill switches one session to Classic. Durable sessions show ∞ in All Sessions, and the sidebar's Durable list is gone.
- **Server:** Durable sessions support share, HTML export, auto-retry, auto-compaction, and sandbox MCP servers.
- **Client/Server:** A host workspace with an empty folder now gets its own folder under `<dataDir>/workspaces/` instead of using your home folder, and a workspace whose folder is the home folder or above it is refused. Existing workspaces without a folder get one when the server starts.
- **Client:** The SSH terminal no longer runs `ps` on the host every two seconds. The chat bar appears when an agent reports itself (OSC 7501) or Run on Connect starts `herdr`; otherwise use **Use Chat Bar**.
- **Client:** Layout follows the window instead of the device. Any regular-width window, including the iPhone Duo inner display, gets the workspace sidebar, readable widths, and side-by-side file lists, and folding or rotating keeps your place and draft. On iOS 27.1, iPhones with a side rail put toolbar controls on it.
- **Server:** Embedded Pi runtime 1.0.4 → 1.2.0.
- **Server:** `npm i -g oppi-server` installs the exact dependency tree Oppi was tested with, so a later Pi release cannot break a fresh install as it did for 0.51.0.
- **Server:** Sandbox runtime Gondolin 0.13.0: long-running sandbox VMs no longer leak file descriptors, and sandboxes no longer need Node.js 23.6.

### Fixed

- **Server:** Sandbox workspaces can no longer run programs on the host through their git config or hooks. As a result, sandbox workspaces no longer support worktrees.
- **Server:** Someone who knew a paired device's id could block its token refresh.
- **Client:** The Linux `/health` check no longer follows redirects, so another host cannot pose as an Oppi server.
- **Client:** Server responses and access tokens are no longer stored in the iOS HTTP cache, and removing a server deletes its cached data on the phone.
- **Client:** Rotating an iPad no longer leaves the open chat without live output, and folding or rotating keeps your place in the chat.
- **Client:** Tapping a notification while another chat is open shows the tapped session instead of an empty timeline.
- **Client:** Opening a thread while Oppi is still connecting no longer leaves a permanent "Server connection is unavailable" error.
- **Client:** Tapping the composer right after a back swipe no longer opens Quick Session.
- **Client:** Long-pressing a wiki link to an image, video, or other file no longer crashes the app.
- **Client:** The first syntax-highlighted tool row no longer freezes the chat for about 0.4 s.
- **Client:** Audio served with a generic type plays, and a clip that cannot play says why.
- **Client/Server:** Messages an extension adds to the transcript appear while the chat is open.
- **Client:** SSH Terminal **Paste** no longer asks "Allow Paste?" every time.
- **Client:** About This Server explains when the server is outdated but no newer version exists yet.
- **Client:** The code mode reader has **Viewing Options** for text size and wrapping.
- **Server:** Session search no longer indexes pasted screenshots, so text later in those sessions is searchable again and the index shrinks by about two thirds. Reindexing after each turn is about 15× faster.
- **Server:** Session lists show a workspace's current name after a rename.
- **Server:** Editor dialogs count as waiting for you in the ask badge, workspace attention, and `oppi session wait`.
- **Server:** A failed durable run shows one error with the real reason, and it stays after reconnect or restart. After a storage error, Oppi reopens the durable store and resumes its sessions instead of failing every action.
- **Server:** Messages between durable sessions are delivered once and only to the intended session.
- **Client/Server:** When a durable provider rewrites streamed text, the live bubble shows the new text instead of appending it.
- **Server:** Durable sessions no longer grow storage with every working-message update or keep a second copy of background job output.

### Removed

- **Server:** Direct APNs push and Live Activity updates from the server.
- **Server:** `GET /sessions/:id/read`; use `/trace`.
- **Server:** The legacy file routes (`/files/raw` and the workspace and session `raw` routes). File reads use `/files/current`.
- **Server:** The goal extension in durable sessions.

### Migration notes

- **Compatibility:** Build 55 requires `oppi-server@0.52.0` and `oppi-mirror@0.52.0` (Pi 1.2.0); update the app and the server together. Against a 0.52.0 server, Builds 53 and 54 cannot finish a pairing that needs approval, and cannot load the session list while a theme session has had activity in the last 3 days.
- **Compatibility:** File reads need iOS Build 53 or later and oppi-server 0.51.0 or later.
- **Server:** On first start, the server backs up `session-state.db` to `<dataDir>/backups` and rebuilds its tables. An older server cannot read the result; to roll back, restore the backup.
- **Server:** If startup cannot create a folder for an existing workspace, the server does not start and names the cause.
- **Server:** Long `oppi pair --ttl` hand-offs, such as App Review, now need someone to approve within 2 minutes of the scan.
- **Server:** Durable extension tools must return `output` instead of `content`; otherwise the model gets an empty result.
- **Server:** Durable sessions now store data per session tree under `durable/sessions/`. The old `durable/harness.sqlite` is no longer read and stays on disk.
- **Build:** Building the Apple apps needs Xcode 27.1; building TailscaleKit needs Go 1.27.1.

## [0.51.0] - 2026-10-05

Target: iOS `1.1.2` builds `53` and `54`, `oppi-server@0.51.0`, and `oppi-mirror@0.51.0`.

Entries labeled **Mac** describe work on `main`; the Mac app is not part of the iOS TestFlight build or its server release.

### Added

- **Client/Server/Protocol:** Durable and classic sessions now live side by side. `experimental.serverDurable` only makes durable sessions available; a session is durable only when its create request asks for `engine: "durable"` (`oppi session create --engine durable`), and asking while the flag is off fails with HTTP 409. Session summaries carry `engine: "durable"` and `/server/info` advertises `capabilities.durableSessions`. On iOS, Settings → Experiments → **Durable Sessions** is a temporary playground that may change or be removed in a later build. It adds a **Durable** item under Terminal: All Sessions narrowed to the server's durable sessions (including older stopped ones), whose quick session bar starts durable sessions through Quick Session; durable chats show a small Durable label. All Sessions and workspace lists still show every session. Saved Agents cannot start durable sessions yet: the Agent launch route answers HTTP 400 before saving a session, and a durable Quick Session hides the Agent picker.
- **Client:** A tool call whose input has a code-role field expands as a notebook cell: the source sits in an inset code cell, and nested calls and the result attach underneath, instead of a markdown note with fenced blocks. The collapsed row shows the first line of that code when the server did not send a title, skipping directive comments such as `// @options:`. Other generic tools (not terminal, file, media, or interactive) use the same cell: the card shows their arguments as YAML-style `name: value` lines, and printed output stays plain monospaced text, as a terminal shows it; only a result that is one JSON object, array, or string, or producer `expandedText`, is formatted. Like other tool rows, a tap expands the cell and a double-tap or pinch opens the full-screen reader; inline text no longer selects on double-tap. Inline, long code and output are trimmed with a "+N more lines" note and at most six calls show, so calls and output stay visible; the reader shows everything with text selection and review comments. Calls read as values (`git log -5`, `path: A.md`) with status icons and durations, and the cell no longer repeats the row's language, status, or call count.
- **Server/Protocol:** `outputPresentation.statusHeader` declares a pattern for a status preamble at the start of a tool's output. The registry declares Pi's codemode `Script completed / Wall time / Output:` header, and iOS hides it from the notebook output because the row already shows status and duration; copy keeps the raw text. A result cannot declare its own header. Older servers send no pattern and the header stays visible.
- **Client/Protocol:** Extension activity rows can carry `blocks`, making them disclosure rows: tap shows or hides the content, which is built only while open and stays open across widget updates. A row with both `blocks` and a `link` keeps the link on a trailing button. `terminal` blocks can carry raw `text` (colors, carriage returns, cursor motion) that iOS resolves with the bash-output VT engine; other clients show a plain projection. The background-jobs extension uses both: tap a job in the jobs drawer to see its live output tail. Requires an updated app; older apps show the rows without output.
- **Client/Server:** Full-screen extension surfaces stay live: the reader follows updates to the same surface and keeps the last one after the widget clears. The server now throttles repeated `setWidget()` replacements with the same 250 ms per-widget limit as redraw requests (newest content wins, clears are immediate), so in managed sessions no extension can push widget snapshots faster than that.
- **Client:** Pairing choices on first run and in Add Server include **Connect through Tailscale**, beside Scan QR and Enter manually. It opens the in-app Tailscale screen without a QR code; signing in is still yours to start.
- **Client:** Tailscale → Check a Mac for Oppi can pair this phone. When Oppi answers HTTPS on the machine's own loopback address, **Pair** mints a one-time invite over the SSH session and enrolls with it. A `*.ts.net` name is never dialed on the system network while the in-app Tailscale node is off.
- **Client:** Experiment, off by default: SSH Terminal (Settings → Experiments). Settings → Network → SSH Terminal, and Terminal below MCP Servers, open a host list saved on this device. Add and Edit open the setup form for host, port, username, and password or per-device Secure Enclave key sign-in. Tap a row to connect and open the shell; opening the list never dials or reads the Keychain. An existing host moves into the list without a Face ID prompt, and its password stays in this phone’s Keychain until the next connect. Swipe delete removes that host and its saved password only. Two rows can use the same machine with different Run on Connect commands. Tap the terminal to show or hide the keyboard. Add the public key to `~/.ssh/authorized_keys` yourself. Saved passwords stay in this device’s private Keychain and require user presence; Secure Enclave signing also requires approval. Trusted host keys use the same this-device-only Keychain store as Check a Mac: first connect asks you to verify the fingerprint, and changed keys block credentials. The accessory bar has Esc, Tab, Ctrl, arrows, and Paste; multi-line paste asks first; remote output cannot read or write the clipboard. SSH liveness probes, bounded waits, and a network-change hint make disconnects explicit. Staying in the background past a 25-second grace closes the shell; Reconnect opens a fresh shell without replaying input. Run `tmux attach` or `herdr session attach <name>` to continue remote work. When a coding agent (pi, Claude Code, Codex, and others) runs in the foreground, the terminal shows Oppi's chat input bar with dictation: Send pastes the text as one prompt and presses Enter. The key strip offers Esc, Tab, one-shot Ctrl and Alt, and a hold-and-drag arrow control, plus buttons for the program in front that send the key it binds; Ctrl-C is Ctrl then C, or that program's Stop button. When the host has `herdr`, a toolbar overview lists its workspaces and agents. No private-key import or keyboard-interactive. See [SSH Terminal](docs/ssh-terminal.md).
- **Client:** Experiment, off by default: Thread rows draw a small horizontal lane graph spaced by event order, not clock time. Children branch from the session that launched them and merge back at their last recorded activity once stopped (a start-to-latest-activity summary, not exact execution time), and working sessions pulse at the right edge. The saved Agents in the thread appear below as icons with counts (for example 🛠️×15 🔬×12). Swipe or long-press a thread row to stop any session that isn't stopped (idle included) or resume a stopped one. Thread detail has a **New session in thread** bar that opens Quick Session in the root's workspace and checkout; the new session (plain Pi or a saved Agent) joins the thread as a child of the root, and a thread pill in Quick Session shows the link — tapping it starts a standalone session instead.
- **Client/Server:** Pi → Tools has an Optional Pi Tools section with a switch for each tool Pi's extensions register off, such as `codemode` and `tool_search`. The server discovers them from the loaded built-in and user extensions, so `-builtin:codemode` hides codemode and a new opt-in extension tool appears on its own. The screen reads `defaultTools` the way Pi does: `["+codemode"]` shows Pi defaults with codemode on, and other `+name`/`-name` lists show their resolved tools. Turning a tool on with Pi defaults writes `+name`; with chosen tools it adds the name to the list.
- **Client:** Siri and Shortcuts can start a session with a prompt and open that live chat: say "Start session in Oppi", "Open session in Oppi", or "New session in Oppi", optionally "in <workspace>"; Siri asks "What should Pi do?" when no prompt is given. Before anything is sent, Siri, Shortcuts, and text chained from another Shortcut all show the exact prompt and the workspace (plus the server when several are paired) for confirmation, and the dialog shows the same text that is sent, with invisible formatting characters removed. A prompt over 280 characters or 12 lines is not previewed or sent; Siri says to open Oppi instead. Canceling creates no session and sends nothing.
- **Client:** The composer attaches photos and videos from Photo Library in one mixed pick. Photos stay annotatable image chips; videos are file-backed uploads rather than model image inputs, and they survive draft reopen, session switch, and a failed-send retry.
- **Client/Server:** Model Providers can show your ChatGPT plan's quota on official OpenAI models. It is opt-in: Oppi first confirms that the retained OpenAI Codex sign-in and the OpenAI sign-in share an account and workspace. The quota is labeled plan-wide, its app cap is unknown, and inference stays on official OpenAI.
- **Server:** Globally loaded Pi provider extensions can supply on-demand quota data to the native quota screens. Stream-only wrappers keep the built-in provider's quota; extensions that replace a provider's auth, endpoint, or catalog do not inherit it, and an extension's own quota source always wins.
- **Server:** Experiment, off by default: a durable backend for managed host and sandbox sessions, made available by the server flag `oppi config set experimental.serverDurable true` and a restart; a session uses it only when started as durable (see the side-by-side bullet above). It persists each turn in a conversation store and resumes interrupted work without sending a second user prompt. Durable sessions show extension UI from conversation state, page and outline history, keep goals (with decision cards in the transcript) and background jobs as durable conversation state, and show working words as activity plus elapsed time. They load AGENTS files, Skills, and host MCP servers (with the same project-trust prompt as SDK sessions), fork before a user message, spawn child sessions that the parent owns, and are found by search through their user text, assistant text, and tool names. A session already bound to a durable conversation keeps working, and keeps resuming after a restart, when the flag is turned off. Sandboxes reuse their workspace VM, provide guest coding/search tools and image reads, and kill the guest process group on Stop. The default remains the SDK. Durable sessions do not support classic extensions, selected sandbox MCP servers (these are rejected), Pi resource discovery, tree navigation, export, or reload, and compaction and retry detail parity is not complete.
- **Client:** Generic tool calls carry an Input / Calls / Output document with highlighted code inputs, recorded nested calls, and readable JSON forms and tables; iOS paints the notebook cell above from the same facts, inline and in the full-screen reader. Copy output still copies raw tool text. The Calls section opens with a summary such as "3 calls · 1 failed", lists each call with its status, name and duration, and puts arguments and a failure's error under that call; the collapsed row shows the same summary, and lists over 256 calls say how many were omitted. Nested live calls update their parent's Calls instead of appearing as extra timeline rows, completed grandchildren survive a late-starting intermediate parent, and an incomplete notice stays when live calls were dropped. Tool calls can show producer-resolved names such as `coros · Get activity detail`, with the raw identity kept in Input/Raw; MCP-provided titles are not shown yet because Pi drops them before its public session boundary, so display uses definition labels, result metadata, or MCP name conventions, and no icons are carried or fetched. Interactive inspection stays independent of the answer receipt, media keeps Input/Calls beside native attachments, empty generic output renders structured details without running Pi TUI hooks, and Raw identifies previews and loads full output from an available sidecar.
- **Client/Server:** Bash, file, diff, and interactive tool rows are drawn from facts the server sends with each tool call, not from the tool's name. Any tool with command-input and terminal-output facts gets the bash command panel, streamed tail previews, server summary title, and full-output paging. Read/write/edit and equivalent extension tools get the file and diff viewers: requested write content and args-derived edit diffs are labeled Requested, result diffs drive both the viewer and change counts, and collapsed file titles use server summaries. Interactive tools declare `outputPresentation.kind: "interactive"`, which drives question counts, automatic-expansion policy, and one answer receipt per call, live and after reload. Compact turns, Session Outline, Live Activity (`Running <title>`, no tool-name verbs), and copy output use the same facts; quiet edit counts use result diffs when available, otherwise labeled requested edits, and arbitrary interactive tools stay visible. Voice-mode changes require a registry-declared setting effect, so unrelated tools cannot change preferences by returning a voice-mode-shaped result. With an older server that sends neither input nor output facts, exact built-in bash/read/write/edit/ask keep native inspection through one OppiCore fallback, producer facts always win, and aliases and custom tools without facts stay generic.
- **Server/Protocol:** Additive input field roles (command, file path, content, edit pair, read range) and output-kind facts (terminal, file content, diff, with requested/result provenance) on tool start/update and trace calls, plus Pi's bounded `nestedCalls` and output availability on tool end and trace results. Mobile-renderer sidecars can declare command fields and terminal output for any exact tool name. Managed sessions, mirrors, and history resolve facts through one registry; Managed and Mirror events forward `parentToolCallId`, and canonical results and reload show the same recorded Calls. Generic output no longer strips invocation-like text based on tool names.
- **Client:** Customize Rows (Settings → Session List) chooses Standard or Compact session rows and turns model, time, context usage, cost, files touched, compactions, and (with Session Threads on) the Thread strip's Agent summary and lane graph on or off, with a preview drawn by the real row. Done saves for this device and applies to Oppi session rows in every session list; Cancel discards; Restore Defaults resets the preview. Status, questions, Incognito, workspace context, and Thread access always show, and hidden cost stays out of the Thread strip total.
- **Client/Server:** iOS manages Pi MCP servers where they load: sidebar **MCP Servers** for global `~/.pi/agent/mcp.json`, and **Edit Workspace → MCP Servers** for a host workspace's `.pi/mcp.json`. Each list probes only its own scope and covers live status, tools and errors, enable/disable, exposure, URL/command add/remove, and OAuth sign-in/out. Phone sign-in accepts the pasted loopback callback; secrets and OAuth credentials stay on the host. A workspace list also shows the global servers that load there, read-only, and marks ones a project server replaces. A host workspace without a folder manages the project file in its sessions' home folder.
- **Client/Server:** Sandbox workspaces can use MCP. Edit Workspace → MCP Servers ticks which global servers a sandbox may load; the agent cannot add any, and the sandbox's own `.pi/mcp.json` is ignored. HTTP servers connect from the host only to Allowed Hosts (a private or local host must be listed exactly), with sign-in and secrets kept on the host. Stdio servers run inside the VM and are blocked if their environment references host secrets. Sandbox MCP never runs agent-written code or MCP-config commands on the host: sandboxes have no codemode (default-exposure servers are reached through `tool_search`), servers with `!command` headers or client secrets, or with `auth.provider` model logins, are refused, and each sandbox logs MCP output to its own file. Saving sandbox settings from the phone also keeps the workspace's sandbox `env`, which it used to drop.
- **Client/Server:** Edit Workspace shows one **Project Trust** state (Trusted, Asks at session start, Not trusted) from Pi's saved decision and `defaultProjectTrust`. Pi Skills, Pi Extensions, and MCP Servers follow it: a distrusted folder no longer lists its project skills and extensions as loaded, and their toggles are off.
- **Client:** Server detail lists paired devices with a "This device" marker and last-used time, and revokes other devices after a confirmation. New pairings send the device name (a generic "iPhone" gets a short per-device suffix such as `iPhone (A3F9)`; names are capped at 64 characters).
- **Docs:** `GET /auth/devices`, `DELETE /auth/devices/:id`, and the `POST /pair` `deviceName` field in Onboarding and pairing.
- **Client:** Experiment, off by default: Session Threads (Settings → Experiments → Session Threads, saved on this device) groups sessions that other sessions launched under the session that launched them, in All Sessions and workspace lists. Off, every session is its own row and Settings has no Layout picker; the All Sessions top bar keeps only the workspaces and server controls. Both lists use the same sections, rows, swipe actions, and Thread strips, and workspace lists keep their worktree picker, importable host sessions, and month-grouped history. Stopped rows offer Resume and Delete on a trailing swipe; a full swipe no longer acts on a stopped row. On, a thread lists one row per launch tree with who is working, a member strip, and total cost, and sits in Working when any member works, even while its root is idle or stopped. A thread is listed in its root's workspace; its strip shows "N workspaces" when members span workspaces, and a member in another workspace or worktree gets an "In thread" link to it. Tapping the root row opens that session's chat; tapping the labelled Thread strip under it opens the thread view (swiping either never navigates), which remembers its Outline, Waterfall, or Timeline mode on this device. Outline folds finished children under their parent behind an "N finished" row that names the Agents inside it, shows each session's Agent icon with a status dot, the model with its provider icon, cache hit rate, and an estimated prompt-cache state (in use, kept warm, warm with minutes left, or cold), and names the workspace of members outside the root's; the header shows the thread's cache rate and the root's cache state. Waterfall lists one row per session on clock time, from launch to its last recorded activity (a summary, not exact execution time), with message arrows between rows, pinch to zoom, and tap to open. Timeline is a lane graph of launches, stops, messages, control commands, and cross-thread messages with filters for each; cross-thread message rows open the other session. A thread strip with no cost data no longer shows `$0.00`.
- **Server:** Records (used by the Session Threads experiment) cross-session primitives in `session_interactions` (`session-state.db`): `prompt`, `steer`, `follow_up`, `abort`, `stop`, and `resume` sent by `oppi session` from inside another session. The CLI attributes calls with an `X-Oppi-Caller-Session` header; the value is display metadata, not authorization. Deleting a session deletes its rows.
- **Server/Protocol:** `GET /sessions/:id/thread` adds `promptCache` per session (`retention`, `ttlMs` from the model's cache tier, `lastRequestAt`, and Pi's live `warmer` state) and `workspaceId`/`model` on counterparts.
- **Protocol:** Additive `parentSessionId` on session summaries and owner `GET /sessions/:id/thread` (`rootSessionId`, `sessions`, `interactions`, `counterparts`).
- **Server:** Managed host sessions load Pi's MCP, codemode, and tool-search built-ins by default, with no config flag. `-builtin:<name>` in Pi's `extensions` setting turns one off. Terminal-owned mirror sessions never load them. Managed host sessions also resolve Pi project trust before loading project resources, with a phone prompt and CLI-shared remembered decisions. Unanswered prompts allow the session after 15 seconds. Sandbox and terminal mirror trust behavior is unchanged.
- **Mac:** Help → Client Script runs `focus`, `command`, and `catalog` steps by name. The accessibility value `mac.clientScript.snapshot` reports focus, section, session, tool row, and document so computer use can check a shortcut against the same action. Sidebar sections are `mac.sidebar.*`. Timeline rows are `mac.timeline`, `mac.timeline.userMessage`, and `mac.timeline.assistantMessage`.
- **Mac:** Keyboard-first commands. ⌘N opens a new session, ⌘K opens a command palette over every command and session (⌘↩ opens a session in a split), ⌘P jumps to a session, ⌘{ / ⌘} step through sessions, ⌘L / ⌘J focus the composer or timeline, ⌘⇧M toggles dictation, ⌘1–6 switch sidebar sections, and ⌘/ shows the shortcut sheet. Every command appears in the menu bar with its current shortcut.
- **Mac:** Settings → Keyboard rebinds any command (a taken chord moves, system shortcuts are refused) and picks a timeline preset: Mac Standard, Vim (j/k, h/l, g/G, i or Tab to the composer, Esc back), or Emacs (⌃N/⌃P, ⌃F/⌃B, ⌥< / ⌥>, ⌃G, ⌃O).
- **Mac:** ⌘+, ⌘-, and ⌘0 resize timeline, tool, and document text in place without losing scroll position.
- **Mac:** Clicking a tool row header expands or collapses it; double-clicking opens it in the document column.
- **Client:** Server settings can ask a globally installed `oppi-server` to update itself, then reconnect. A single All Sessions notice points at Server when the paired host is older than this app build (0.51.0). End-to-end behavior on a real npm-global update has not been verified; do not rely on it yet.
- **Server:** `GET /server/info` reports install kind and a cached latest npm version. `POST /server/update` installs that exact version for global npm installs, then restarts the process (in-place `execve`, or a non-zero LaunchAgent exit so KeepAlive brings it back).
- **Protocol:** Additive `update` object on `GET /server/info` and owner `POST /server/update`.
- **Docs:** In-app server update on the Server settings usage page and README upgrade section.
- **Client/Server:** Host videos show adjacent `clip.srt` and `clip.<lang>.srt` captions in chat and the file browser, with the same language picker as workspace video.
- **Protocol:** Servers report `capabilities.currentFiles` and serve every workspace, session, and host file read through `GET/HEAD /files/current?origin=…`, plus bounded same-stem caption discovery at `/files/current/sidecars`. iOS switches only when the server reports the capability; the legacy workspace `raw`, session-raw, and `/files/raw` routes stay for older iOS builds.
- **Client:** Edit existing workspace text files (Markdown, code, JSON, plain text up to 1 MiB, selected worktree included) on iPhone and iPad. Edit is explicit from the reader; typing stays local in one UIKit text view, saves after 1 second idle, and keeps a protected on-device draft. Preview shows the current draft. If the file changed on the server, autosave stops and offers Review Changes, Use Disk Version, or Replace Disk Version; a deleted file is never recreated. Bytes are saved exactly as typed, with no line-ending, BOM, Unicode, or JSON normalization.
- **Client:** Edit is reachable wherever a workspace file opens: the iPad file tree (Edit in the toolbar), chat file pills, Chat Files (All and Changed), and the git context bar's file review. Readers opened from a chat use that session's worktree, and the editor names a worktree checkout (or warns "Main checkout" when the chat runs on a worktree). In file review, Changes stays the default; the File tab and new files show current bytes with Edit, deleted files stay diff-only, and Changes reloads after the save. Uploaded-file pills open the session's copy read-only.
- **Client:** In the Markdown editor, Return continues bullet, numbered, and task lists (CRLF kept, one undo), and Return on an empty item ends the list.
- **Server/Protocol:** `capabilities.workspaceFileEditing` (`version`, `maxBytes`). Eligible workspace-origin `GET/HEAD /files/current` responses carry a strong `ETag`. `PUT /files/current?origin=workspace` requires one concrete `If-Match` and returns `200 {etag,size,mtimeMs}`, `412`, `404`, `413`, `415`, or `428`; it never creates files. Host and session origins and the legacy raw routes stay read-only. Rename is not compare-and-swap against other same-host writers.
- **Client:** iOS Settings → Network → Tailscale joins your tailnet from inside Oppi with the official userspace TailscaleKit, without the Tailscale VPN app or a VPN profile. Sign in through the Tailscale login page; the screen lists online machines from LocalAPI, and paired `*.ts.net` servers connect through the embedded node while it runs. Building the iOS app now requires `clients/apple/scripts/build-tailscalekit.sh` once per checkout (Go and Xcode).
- **Client/Server:** From Tailscale → Online Machines, Pair with Oppi asks the Mac for a 90-second invite when `tailscale whois` `UserProfile.LoginName` matches the server's Tailscale login, then enrolls through the existing pairing flow and trust sheet. The server must use `tls.mode=tailscale` MagicDNS names (SOCKS only matches `*.ts.net`). The endpoint returns 404 when `publicUrl` is set, and 403 for forwarding headers, the server's own node, tagged nodes, and other tailnet members. Pairing waits for the embedded node's SOCKS proxy, not only `.running`.
- **Client:** Tailscale → Check a Mac for Oppi signs in to a Mac's Remote Login (SSH) through the embedded node with a password and reports macOS, Node.js, npm, git, and whether Oppi is installed. Oppi shows the Mac's SSH key fingerprint and asks you to trust it before the password is sent, and warns if the key changes. Only the trusted key is saved. Nothing is installed.
- **Client:** Tailscale → Online Machines shows what each machine can do instead of offering Pair with Oppi everywhere. Machines already paired show Paired and open their server; machines that answer Oppi's health check offer Pair with Oppi; machines that refuse or time out show Oppi not reachable, and ones that present a certificate this iPhone rejects show Oppi needs Tailscale HTTPS, both with Check this Mac, which opens the SSH check with that machine selected. iPhones, iPads, and Android devices are not listed. Check a Mac for Oppi now also reports the `tailscale` CLI and whether Oppi's server uses Tailscale HTTPS (from `oppi status --json`), and offers Pair in the same screen when Oppi serves HTTPS on that machine; otherwise it ends with "Ready — go back and tap Pair" when everything else passes.
- **Server:** `oppi pair --ttl <duration>` issues a single-use invite that lasts from 1 second to 30 days, for hand-offs like App Review notes where a 90-second invite would expire. Pair output now shows when the invite expires, and `--json` includes `expiresAt`.
- **Protocol:** Additive `expiresAt` (ISO time) on the `POST /pair/tailscale` invite response.

### Changed

- **Compatibility:** Build 53 requires `oppi-server@0.51.0` and `oppi-mirror@0.51.0`, and the app's server-update notice now fires for older hosts. Message queue commands changed (`remove_queued_message` and `take_queue` replace `set_queue`), so mixed versions lose queue controls. A Build 53 app on a 0.50.0 server stops a turn only while nothing is queued: Stop, Remove, and Edit in composer with queued messages fail with "Unsupported command type". A Build 52 app on a 0.51.0 server cannot remove, reorder, or save queued messages; sending, steering, follow-ups, and Stop still work. A 0.50.0 `oppi-mirror` cannot remove or withdraw queued messages from the phone on a 0.51.0 server.
- **Client/Server/Protocol:** The message queue is remove-and-restore. Each queued message has a trash button, and **Edit in composer** moves every queued steering and follow-up message, with its attachments, back into the composer. Stop first moves queued messages into the composer, then stops the turn, so nothing queued is lost; with nothing queued, Stop runs at once. Servers add the `remove_queued_message` and `take_queue` commands.
- **Client:** Tailscale setup checks are no longer Mac-only. Online Machines still says Check this Mac on a Mac, and says Check this Linux machine on Linux. Check a machine for Oppi signs in over SSH to either, reports the Linux distro from `/etc/os-release`, and does not require the Xcode Command Line Tools there. Pairing over SSH still needs HTTPS, and reads loopback `/health` with curl, Node, or wget when curl is missing. Other systems are reported as unsupported. Nothing is installed.
- **Client:** Extension widget drawers and full-screen surfaces now draw their content with the chat's own UIKit renderers. Code blocks are syntax highlighted by their `language` with copy and wrap controls, Markdown matches chat Markdown (including wiki links), terminal and widget lines keep alignment and scroll sideways (keeping their position when the extension sends an update). Plain widget text in the drawer now scrolls inside the same capped viewport as native surfaces.
- **Client:** iOS prefers verified LAN connections on Wi-Fi or Ethernet, with a bounded LAN attempt before remote fallback. An enabled in-app Tailscale node gets a bounded startup wait before the system VPN/resolver. LAN promotion happens on Bonjour arrival or the next foreground and never while a turn, send, or dictation is active, and the host badge stays connected during routine route preparation and refresh when connection evidence remains.
- **Client:** The host switcher's connection row is the Retry button while the server is not connected. Connection status names Tailscale, in-app Tailscale (only when its SOCKS proxy is published), and local network instead of HTTPS/WSS.
- **Client:** Missing Markdown media reports HTTP 404 instead of a generic playback failure, and shared messages, including unresolved file links, use a neutral Notice title.
- **Client:** Session status uses one palette everywhere: working is blue, done or idle is green, needs you (a question) is orange, stopped is grey, and errors are red. Question pills were blue, the same as Working. Thread graphs color each lane by its session's status, and cross-thread links are purple.
- **Mac:** The Oppi server runs on a signed Node worker bundled in the app (`dev.chenda.OppiMac.server`, universal, SHA-256-pinned Node 24.11.1) instead of Homebrew Node. An existing LaunchAgent that still runs Homebrew Node is reinstalled on the bundled Node at app launch. Full Disk Access must be granted to the worker when launchd runs the server. `oppi server install` from a terminal keeps using system Node, and `oppi doctor` warns when an installed Oppi.app will migrate the LaunchAgent. Debug builds have no bundled Node and only attach to a server you start.
- **Server:** The server now runs on Pi `1.0.4` (Build 52 shipped Pi 0.87.1). Codemode scripts can generate images with `models.generateImages()`, and `image()` also saves each image to a temp file and names its path in the result. `tools.read()` on an image file returns an image block. MCP OAuth registration sends `application_type`, so OpenID Connect servers accept the loopback redirect. A script that patches JavaScript built-ins no longer crashes the host. The Azure provider is renamed from `azure-openai-responses` to `azure` and also serves Foundry Chat Completions deployments such as `azure/deepseek-v4-pro`; rename the key in `auth.json`, `models.json`, and `settings.json` (or sign in again), because sessions on the old provider fall back to another model when resumed. MCP OAuth sign-ins are stored per server name and URL. The OpenAI provider adds Sign in with ChatGPT, which uses a ChatGPT subscription; the older ChatGPT provider is now listed as "OpenAI Codex (legacy)". MCP servers without `direct` tools no longer delay the first prompt, and MCP tool names replace `-` with `_` (`mcp__my-server__x` becomes `mcp__my_server__x`).
- **Client:** MCP server Exposure offers Pi 0.99.2's four modes: `codemode`, `deferred`, `direct`, and `hidden`. The `codemode` description now says scripts find the tools and the model doesn't see them.
- **Mac:** New Session uses the same mic, plus, model, and thinking pills as the session composer. Code fences use the iPhone card: an 11 pt language header, wrap, and copy, over a shorter code body.
- **Mac:** The session timeline reads like the iPhone one on a desktop column: user, assistant, thinking, and tool rows are tinted cards in one centered reading column that widens with text zoom, and the composer sits in the same column. At 100% zoom message text is 15 pt (was 13 pt) and code is 13 pt (was 12 pt); inline code follows the message size with a highlight wash. Assistant messages and the composer model pill show the model's provider mark. Command bars and diff lines (timeline and document column) are syntax-highlighted. The tool row's document button is gone: click the header to expand, double-click to open the document column, or use the row's "Open in Document View" accessibility action.
- **Server:** The Node.js requirement is 22.19.0 or newer, matching Pi. Sandbox workspaces still need Node.js 23.6+.
- **Client:** Everything the iOS app and Share extension store on disk now uses iOS Data Protection class _Complete unless open_: timeline cache, message drafts, file-browser cache, HTTP cache, and shared-file inbox. Closed files cannot be opened or read while locked; files already open remain accessible until closed. New files can be created after lock until they are closed. Before, files were readable from the first unlock after a reboot. Start Session prompts stay out of preferences: an unsent prompt is stored in a protected file, and an existing one moves there on first launch. Review comment drafts are still stored in preferences. The first launch after updating upgrades files that are already stored.
- **Client:** Ask Pi now requires the device to be unlocked and authenticated before it runs.
- **Server:** On a new host, the first `oppi serve`, `oppi pair`, or `oppi init` uses Tailscale TLS and a `*.ts.net` invite when `tailscale cert` can issue a certificate for the machine (the command runs during that first check, and `OPPI_TAILSCALE_BIN` selects a Tailscale binary that is not on PATH, for certificates, status, and the same-user pairing check; set it in the environment or under `runtimeEnv`, which is the way to give it to the LaunchAgent, whose plist carries only `PATH` and `OPPI_DATA_DIR`; it is trusted like `PATH`). Otherwise it uses self-signed TLS, as before. All three look for `tailscale` through the configured `runtimePathEntries`, and only the first of several concurrent first-run commands sets the mode. New configs store `tls.mode=disabled` until that first choice, so `oppi config get tls.mode` prints `disabled` and `oppi doctor` says TLS is not chosen yet on a host that has never served. An existing `self-signed`, `tailscale`, or `manual` mode is never replaced, including by `oppi init`, and `disabled` stays behind a trusted private-HTTP reverse proxy or when `tls.allowInsecureNetworkHttp=true` explicitly opts into plaintext on first run. `oppi init` leaves a paired host's TLS block unchanged, including `disabled` or an invalid block. A paired config saved before `tls` existed still loads as `self-signed`. **Behavior change:** any validation error in a paired host's `tls` block (retired `cloudflare`, unknown mode, not an object, or an invalid field) now makes the whole block load as `disabled`, without an insecure-HTTP opt-in. The server refuses to start on a non-loopback bind, even behind a trusted proxy, with a message pointing at `oppi config set tls.mode ...`; before, it could silently serve self-signed TLS or plaintext HTTP. Other config writes keep the invalid block so the startup message stays until you fix it. **Breaking for scripts:** `oppi init` now prints `TLS mode set to <mode>` (no `(cert generated on first serve)` suffix), and `oppi pair` before the first serve prints `First run — TLS mode set to <mode>` (to stderr with `--json`). The `serve` line is unchanged for self-signed.

### Fixed

- **Client:** In the SSH terminal, a tap while the direct keyboard is up is a click when the remote app asked for mouse input, so Herdr controls such as switch work without dismissing the keyboard. Hide that keyboard with ⌄ on the keyboard bar. A tap with the keyboard down still opens it.
- **Client:** When the only available route keeps returning temporary server errors (such as 503), the app keeps retrying the session connection instead of leaving the session with no retry.
- **Client:** Sending no longer intermittently bounces the message back into the composer: leaving and reopening a chat can't drop its live connection, a chat that missed its first connection frame reopens its stream, and Send shows Connecting… and reconnects first when the connection is down. The composer clears as soon as the message appears in the timeline, and the draft returns if the send fails. Re-pairing a server from an invite returns to the session inbox.
- **Server:** The phone's context meter no longer collapses after a codemode helper call. Pi records the usage of `models.classify()` and `models.generateImages()` on the tool result, and the server copied that small request into the session's context size (a 152k meter fell to about 900 after one generated image). Only the session's own assistant turns set the context size now; cost and token totals still count every billed call.
- **Client:** Returning to an open file, after native full-screen video or a Back from a linked file, re-reads it and rebuilds the viewer only if the text changed. Before, every return rebuilt the viewer, so every inline video in a Markdown file was recreated: the watched clip lost its position and each player started loading again. If the re-read fails because the file was deleted or moved (404), or access was lost (401/403), the load error replaces stale text. Offline, timeout, and temporary server failures keep the existing reader and its inline players.
- **Client:** Links in thinking blocks and other timeline text follow Settings → Open Links (in-app browser or Safari) instead of always opening outside the app.
- **Client:** `@` file mentions in Quick Session search the selected checkout like chat does.
- **Client:** Dictation keeps the screen awake while it captures voice, so auto-lock can't fire mid-sentence.
- **Client:** Inline GIFs and APNGs keep their aspect ratio and no longer leave a blank embed after full screen. Inline Markdown SVG stays painted after scrolling away and back.
- **Client:** Provider sign-in survives an expired flow, dismissing the sheet, and a host switch, rejects unsafe sign-in URLs, and lets you retry a failed server browser launch. Before, an expired flow broke every later provider-auth call and dismissing the sheet cancelled a live login.
- **Client:** An unreachable paired server stays selectable, so Settings, Retry, and removing it remain available while it is offline.
- **Server:** Agents link files in other repos with `~/` or absolute paths. The mobile output guide now says relative wiki links resolve from the session's workspace checkout root, not the shell's cwd. Before, a session in one workspace could link a file in another repo with a path relative to that repo, and tapping it showed "Could not resolve".
- **Client:** Mermaid diagrams in chat are readable on a phone. Diagrams are laid out for a 360pt screen instead of 800pt: flowchart labels wrap, gaps are tighter, disconnected parts and unlinked subgraphs stack, and charts (XY, sankey, quadrant, journey, kanban) fit the bubble. A diagram that is still taller than the bubble is scaled to fit, so the whole chart stays visible; tap opens it full screen. Flowcharts keep the author's node order, so a retry loop no longer puts the fix step above the flow, chains stay straight, and loops back to an earlier step run along the side instead of over the main line. Two subgraphs whose titles start with the same word (`subgraph Server metadata` / `subgraph Server readers`) no longer crash the app.
- **Server:** A session pinned to a model (for example, one launched with `--model`) resumes as long as that model's provider is still signed in, even after Pi's `enabledModels` drops it. Before, narrowing `enabledModels` (such as moving `openai-codex/*` to `openai/*`) left those sessions failing every open with "Required model … refusing model fallback".
- **Client/Server:** You can switch the model of a session that cannot start. When the session's runtime never comes up, iOS sends the switch over HTTP and the server updates the stored model so the next open starts on it. Saving the choice as the default still needs a running session. `POST …/sessions/:id/command` with a `requestId` now returns the live runtime's `command_result` (for example, a rejected model switch) instead of an empty list.
- **Server:** Removing a large worktree no longer freezes the server. `git worktree remove` used to block every request and session stream for the whole delete (about a minute for a 23 GB tree) and was killed after 60 seconds, which could leave a half-deleted checkout. Removal now runs in the background with a 30-minute bound. A worktree being removed is hidden from worktree lists so no session can start in it, and it reappears if removal fails.
- **Server:** Sessions that were running when the server stopped, restarted, updated, or crashed now resume on the next start, instead of all showing Stopped. A session that was mid-turn also gets a message asking the agent to continue; that is a normal billed turn and can repeat unfinished work. See [Running sessions across a restart](docs/server-configuration.md#running-sessions-across-a-restart).
- **Server:** A second `oppi serve` for the same data directory that fails to start no longer marks the running server's sessions stopped. Startup now touches session state only after it owns the data directory.
- **Server:** `oppi session get|send|wait|…` and `oppi schedule --session` no longer download every stored session to resolve one id. The CLI asks `GET /sessions?idPrefix=<target>` for matching ids only. With about 10,000 stored sessions, each lookup had cost the server roughly 0.4 s of CPU, and a handful of parallel subagent calls could push its memory up by 500 MB.
- **Client:** In a control session, a Markdown file opened full screen from a tool now loads its host images and its links open, instead of doing nothing.
- **Client:** A finished thinking block no longer looks stuck while the model is still writing the next tool call or reply. The row closes when the next block starts instead of waiting for the whole message. GPT models could leave it as a tall, unformatted, still-streaming bubble for tens of seconds.
- **Mac:** Timeline scrolling and streaming no longer stall under an imported custom theme. Theme-aware paint decoded the stored custom-theme JSON on every render (about a quarter of main-thread time while scrolling); the resolved palette is now memoized until the stored theme changes. Timeline rows also skip re-rendering when a token lands in another row, and syntax highlighting is cached.
- **Mac:** The top of the timeline no longer shows a toolbar-height blurred band over the first rows, and the composer no longer grows to a tall empty capsule when the pane has room.
- **Server:** Sandbox workspace file reads and listings no longer follow symlinks out of the mount. Every byte read comes from a handle verified against the checked path, so a symlink swapped in after the check returns 404.
- **Server:** An aborted media Range request (common when a player seeks) closes its file handle instead of crashing `oppi serve` on Node's DEP0137 garbage-collection close.
- **Client:** Video sidecar captions keep following playback in native fullscreen for chat embeds and the file browser instead of freezing on the last inline caption.
- **Server:** First `oppi serve` keeps `tls.mode=disabled` when `publicUrl` and `proxy.trustedPeers` configure a trusted private-HTTP reverse proxy, instead of switching to self-signed TLS and breaking the proxy's HTTP upstream. Direct installs choose Tailscale or self-signed TLS on the first run.

### Removed

- **Client/Server/Protocol:** Message queue editing is gone on every server. You can no longer edit a queued message in place, reorder queued messages, move a message between steering and follow-up, or save a queue edit, and the refresh and conflict banners are gone. The `set_queue` command is removed from the server, the mirror contract, and the app. The Mac queue editor is removed the same way.
- **Client:** The MCP Exposure mode `codemode-deferred` is gone. Pi treats it as `codemode`, and servers whose `mcp.json` still says `codemode-deferred` show as `codemode`.
- **Client/Server:** The iOS app and Share extension drop the App Transport Security exception for `ts.net`, which allowed plain HTTP and a self-signed certificate on Tailscale names. A `*.ts.net` pairing host now requires `tls.mode=tailscale`: `oppi pair` refuses one in `self-signed` or `manual` mode, auto-detection uses the Tailscale IP there, and the app rejects a pinned Tailscale-name invite with the fix. **Breaking:** an existing self-signed pairing on a `*.ts.net` name stops connecting after the app update. Run `oppi config set tls.mode tailscale`, restart, and pair again.

## [0.50.0] - 2026-09-24

Target: iOS `1.1.2` build `52`, `oppi-server@0.50.0`, and `oppi-mirror@0.50.0`.

### Added

- **Client/Server:** A Dictation Dictionary can be edited on iPhone or through `oppi dictionary`. All-workspace and per-workspace lists share short vocabulary hints; agents can curate them from past sessions through the CLI.
- **Client:** Pick HTML elements and Mermaid objects for review comments, with readable target descriptions and contextual Comment controls in full-screen viewers.

### Changed

- **Client:** New orbs animate for dictation and the agent's thinking/working indicator, adapted from Thinking Orbs designs by Jakub Antalik and a Swift port by Haplo LLC. The dictation orb responds to voice. On-device dictation prefers Apple's DictationTranscriber, which accepts Dictionary phrase hints and gave better results than SpeechTranscriber in our normal-path use; SpeechTranscriber remains the fallback.
- **Server:** Bundled Pi runtime moves to `0.87.1`.
- **Mirror:** Mirrored Pi `turn_end` frames omit duplicate message bodies and tool results.

## [0.49.1] - 2026-09-18

Target: iOS `1.1.2` build `51`, `oppi-server@0.49.1`, and `oppi-mirror@0.49.1`.

### Added

- **Client:** USDZ wiki links, files, and Markdown embeds render with RealityView.
- **Client:** GeoJSON and TopoJSON wiki links, files, and fenced blocks open as MapKit maps with a JSON source toggle. Fenced maps are tap-to-open.
- **Server:** Same `Session.id` resumes on the workspace Main checkout when an Oppi-managed worktree is gone, with a live notice. Requires `oppi-server@0.49.1`.
- **Server:** Saved Agent create/update accepts first-class CLI flags. JSON remains for bulk/round-trip. Requires `oppi-server@0.49.1`.

### Changed

- **Compatibility:** Build 51 requires `oppi-server@0.49.1` and `oppi-mirror@0.49.1`.
- **Client:** Pi sessions and the pinned Pi agent always use the official Pi mark, labeled Pi.
- **Client:** Rendered maps and diagrams hide Viewing Options until Source; Source keeps the code reader.
- **Client:** Expanding a tool call to full screen slides in from the right instead of a sheet.
- **Mirror:** Smaller connected indicator in the terminal footer. Requires `oppi-mirror@0.49.1`.

### Fixed

- **Client:** Completed megabyte terminal logs index off-main and mount visible chunks only, instead of hanging or jetsamming one giant text view.
- **Client:** Large full-screen code files index off-main and mount visible highlighted chunks only.
- **Client:** Large unified diffs index off-main and mount visible chunks with horizontal overflow.
- **Client:** Streaming thinking traces virtualize chunk growth instead of replacing the whole text view on every delta.
- **Client:** Wrapped markdown reader code blocks grow with the wrapped height so remaining command text is not clipped.
- **Client:** Large bash output opens from a ranged sidecar window instead of waiting on the entire JSON; tap-expand uses that first window as preview, copy still fetches the complete sidecar.
- **Client:** Wrapped terminal chunks split at 64 visual rows so a long wrapped log does not stall the main thread.
- **Client:** Wrapped full-screen edit diffs paint on first open instead of empty chrome until wrap is toggled.
- **Client:** File reader Viewing Options no longer overlap previous/next. Documents use one leading prev/next pill; audio and video keep split corners.
- **Client/Server:** Host-workspace wiki links outside the session workspace open through an explicit real path, including in-tree symlink targets.
- **Client:** All Sessions and workspace session search keep Results after opening a hit.
- **Client:** Long unfocused Ask cards scroll inside the expanded-surface cap instead of filling the chat.
- **Client:** Staged review comments show on git-context and commit file views.
- **Server:** File browser follows in-tree symlink directories even when the target is outside the workspace or home.

### Removed

- **Client:** Removed Grid π and the assistant avatar setting. Saved Agent and workspace icons are unchanged.

## [0.49.0] - 2026-09-11

Target: iOS `1.1.2` build `49`, `oppi-server@0.49.0`, and `oppi-mirror@0.49.0`.

### Added

- **Client/Server:** Completed text writes, including empty files, open through the current session file reader instead of a tool-output sheet. Relative control-file reads require the matching 0.49.0 server.
- **Client:** Session lists put Message (with a leading mic, matching the composer) on the left and Files on the right. On iPhone and compact width, Message is long enough to cover session titles. Regular iPad stays compact.
- **Client:** Review comments stay available from the chat timeline and full-screen document views, with a tighter pill and drawer.
- **Client:** CSV and TSV files render as fitted read-only tables, with source mode still available.
- **Client:** HEIC and HEIF workspace files open as images.
- **Client:** Tree-sitter syntax highlighting now covers JavaScript, TypeScript, Python, Go, Rust, Java, C-family languages, YAML, TOML, and more.
- **Client:** Wrapped JSON code blocks can be pretty-printed.
- **Client:** Dictation supports AirPods and keeps YouTube and in-app playback going. Brief analyzer backpressure no longer fails the take; sustained overflow fails closed and can be retried. On-device transcription streams SpeechTranscriber volatile partials without fastResults (iOS 26) and uses the iOS 27 speech audio converter, with speech models kept ready between takes. A disconnected-microphone take is discarded and can be retried.
- **Client/Server:** Server dictation can stream through xAI using existing xAI provider credentials.
- **Server:** `oppi session wait` defaults to four minutes and returns the last busy snapshot when it times out. Session list and search accept relative ages.

### Changed

- **Compatibility:** Build 49 requires `oppi-server@0.49.0` and `oppi-mirror@0.49.0`.
- **Client:** Dictation selects an AirPods or speaker-facing microphone, waits less for first live PCM before reporting ready, shows listening chrome on tap, and gives haptic confirmation when capture begins.
- **Client:** Official Pi is the default Pi-agent mark. Stored Classic π migrates on load. Grid π stays selectable.
- **Client:** Server Status reports the embedded Pi SDK and the installed Pi TUI version independently.
- **Mirror:** Terminal diagnostics rotate into UTC daily files, retain 14 days, and delete only exact valid daily filenames.

### Fixed

- **Client:** Ask answers submit once and remain retryable after a delivery failure.
- **Client:** Outline jumps keep the selected row, keep the first row below the navigation bar, and resume live-tail following after returning to the bottom.
- **Client:** Oppi-backed inline images load without an extra tap. Inline video keeps playback controls and authenticated range playback.
- **Client:** Workspace delete is reachable again from Server Settings and Edit Workspace, with confirmation.
- **Client:** Shared and exported files keep their original names.
- **Client:** Timeline file pills no longer crash when no audio player is mounted.

### Removed

- **Client/Server:** Removed unused authentication compatibility code. If pairing fails after an upgrade, update the server and re-pair.
- **Server:** Removed OpenAI batch dictation. Yuwp-compatible HTTP streaming and xAI remain; OpenAI Codex model access, login, and quota reporting are unchanged.
- **Client:** Removed the unused session-list prompt swipe.
- **Client:** Removed Classic π as a Pi-agent avatar.

## [0.48.0] - 2026-09-04

Target: iOS `1.1.2` build `48`, `oppi-server@0.48.0` with bundled Pi runtime `0.85.0`, and `oppi-mirror@0.48.0`.

### Added

- **Client:** One audio player for Oppi-backed Files and chat embeds, with lyrics when a timed-text sidecar exists. Session lists show a Now Playing pill while it plays.
- **Client:** Swipe left on a live workspace session to pick a prompt template and send it without opening chat.
- **Client:** The host pill opens Usage, Model Providers, and Server Settings for the selected server.
- **Client:** README-style Markdown file links such as `[Contributing](CONTRIBUTING.md)` open in the document viewer.
- **Client:** Oppi-backed `![]()` and `![[]]` both embed image, audio, and video after origin checks. Remote HTTPS images stay tap-to-load.
- **Server:** `oppi session`, `wait`, and `schedule` accept an exact `Session.id` or a unique prefix. JSON, HTTP, and `oppi://session` links stay full UUIDs.
- **Server:** `oppi session create --auto-stop` stops the session when the turn settles. Pending Ask/select/confirm keep it alive.
- **Server:** Live Pi `registerEntryRenderer` custom entries can show as the existing system timeline card on HTTP trace. File-only sessions stay hidden; raw entry data is never serialized. Refs #28.

### Changed

- **Compatibility:** Build 48 requires npm latest `oppi-server@0.48.0` and `oppi-mirror@0.48.0`. Bundled and installed Pi is `0.85.0`.
- **Client:** Commit-detail New Session attaches a commit pointer, not every changed file.
- **Client:** The in-chat extension strip is pills only. The full-width glass bar is gone.
- **Server:** Bundled Pi runtime moves to `0.85.0`. In-turn compact remains. Anthropic thinking effort persists for the turn. Built-in tools honor `ctx.cwd`. Skills still load when Bash is the only tool. Session forks keep their compaction boundary. Grok Build 0.1 is removed from the xAI catalog.

### Fixed

- **Server:** `npm pack` clean-builds from current source and fails if packed JS has no matching `server/src` file or if `/server/mobile-output-guide` is missing. npm `0.47.3` shipped stale `dist` (deleted Oppi agent files, and no Mobile Output Guide route), including Cursor Cloud packs.
- **Client:** Leaving Pi Tools writes the Back-time selection and checkbox/mode changes. Nested `NavigationLink.onDisappear` never PUT in Build 47.
- **Client:** Streaming GFM tables no longer leave raw header pipes above the table.
- **Client:** Replayed cache-miss notices stay beside the paying assistant.
- **Client:** iPad composer hides Write with Siri.
- **Client:** Composer turn-ack caption hides after send.
- **Client:** Photo picker presenter stays mounted so a second pick can complete.
- **Client:** Expanded Markdown in tool cards stays inside the card, and expanded row height republishes so the card does not clip.
- **Client:** Annotate Add to Chat attaches the PNG only. PaperKit OCR text is not dumped into the composer.
- **Client/Server:** Expired short-lived `at_` closes live streams with `4001` and refreshes without logout or a new `dt_`. Dictation delivers `dictation_final` before that close; leftover `dt_` is migrate-only.
- **Server:** `oppi server install` uses `gui/<uid>` when available and falls back to `user/<uid>` for headless macOS. Fixes #31.
- **Docs/Mirror:** Session-tree navigation in Oppi Mirror works. Fixes #30.

### Removed

- **Client:** Removed last-reply dictation vocabulary extraction, on-device Foundation Model hinting, and the related Voice settings. `dictation_start.contextualStrings` remains for a future source.

### Notes

- `oppi-mirror@0.48.0` on npm latest includes the session-tree navigation fix.

## [0.47.3] - 2026-08-27

Target: iOS `1.1.2` build `47`, `oppi-server@0.47.3` with bundled Pi runtime `0.84.3`, and `oppi-mirror@0.47.3`.

### Added

- **Client:** Oppi-backed wiki video embeds play inline at 16:9.
- **Client:** Compact mode keeps live work condensed into compact strips for a quieter timeline.
- **Client:** Composer Canvas and Annotate use PaperKit and attach a PNG to the originating chat.
- **Client:** Mermaid diagrams are more polished: they use the app theme, render clearer nodes, and cover more graph types, including top-down timelines, horizontal XY charts, gitGraph, quadrant, sankey, kanban, and journey.
- **Client/Server:** Tokyo Night and Rosé Pine ship as importable server themes.
- **Client/Server:** Model Providers show remaining percent and pace.
- **Server:** `oppi session list` can filter by activity time. `oppi session wait` polls until idle or attention and can print a compact still-waiting summary.
- **Client:** The composer keeps queued photos and files.
- **Server:** Sandbox sessions can mount a guest `.pi` overlay and keep selected host extension tools on first boot or a recycled VM.

### Changed

- **Compatibility:** Build 47 requires `oppi-server@0.47.3` and `oppi-mirror@0.47.3`. Bundled and installed Pi is `0.84.3`.
- **Client:** Markdown rendering and streaming are refactored for better performance and stability. Live documents settle on one streaming clock and keep your place when a document finishes.
- **Client:** Model and thinking defaults use Pi 0.84.3. The picker star saves the Pi global default. A row tap stays on the current session. Thinking menus list the current model's supported levels and can Save as Default. The default composer and Quick Session pill show the catalog model id and provider icon.
- **Client:** Full-screen diffs were consolidated onto one word-level highlighter so completed views show changed words consistently.
- **Client:** Appearance retints more surfaces when Light/Dark changes.
- **Server:** Bundled Pi runtime packages move from `0.84.2` to `0.84.3` in lockfile, package manifests, and installed `node_modules`.

### Fixed

- **Client:** Compact inbox still scrolls while the sidebar is revealing.
- **Client:** Wiki table links open, and the chat back stack returns to the prior offset.
- **Client:** Wiki-linked files keep Comment and Annotate, and Annotate attaches a PNG to the source chat.
- **Client:** Large Org files virtualize instead of freezing the reader.
- **Client:** Inline LaTeX keeps escaped underscores and common TeX delimiter / iff aliases.
- **Client:** Access-token renewal keeps the same connection. The focused chat recovers its session stream and shows recovering when that stream is down.
- **Client:** Assistant history uses Pi entry ids to reduce duplicate rows.

### Removed

- **Client:** Nearby-Mac pairing is gone from onboarding.
- **Client/Server:** The default Oppi agent and Oppi wrapper extension are gone. Control uses ordinary Pi and the `oppi` CLI.
- **Client:** Quick Session last-model memory and workspace default-model settings. New sessions use the Pi default.

## [0.46.0] - 2026-08-10

Target: iOS `1.1.0` build `45`, `oppi-server@0.46.0` with bundled Pi runtime `0.84.1`, and `oppi-mirror@0.46.0`.

### Added

- **Client/Server:** Agents, schedules, Skills, and workspaces can be created or revised through an Oppi session from their management screens.
- **Client/Server:** Custom provider extensions can contribute models. Server details show Codex and xAI quotas, and Qwen has dedicated presentation.
- **Client:** Full-screen Markdown supports review comments, improved wide-table layout, and guided revisions from selected text.

### Changed

- **Server:** Custom provider extensions appear in the model picker and provider-auth list after install, a detected source edit, or enable/disable without an Oppi server restart. Active sessions still need `/reload`.
- **Protocol/Client/Server:** Agent, schedule, Skill, workspace, model, and session APIs changed incompatibly; Build 45 requires `oppi-server@0.46.0`.
- **Server:** Explicit model selection fails visibly when the requested model is unavailable instead of substituting another provider or model.
- **Client/Server:** Session, tool, Markdown, and cached-content presentation survives navigation, replay, and reconnection more consistently.
- **Server:** Oppi Mirror bootstrap input now expands slash commands, skills, and prompt templates through Pi instead of sending them as literal text.

### Fixed

- **Client/Server:** Kept workspace Skill toggles scoped, patched nested schedule actions correctly, completed cache persistence before follow-up reads, preserved owner themes, and gated navigation swipes on the touched scroll edge.

## [0.44.1] - 2026-07-16

### Notes

- Coordinated release for iOS `1.1.0` (build `42`) and `oppi-server@0.44.1`.
- `oppi-mirror` remains at `0.44.0`; this release does not publish a new mirror package.

### Added

- **Client/Server:** When Pi's `showCacheMissNotices` setting is enabled, live prompt-cache misses render as warning timeline rows with re-billed token and cost details. Notices are intentionally live-only and are not reconstructed after reload.
- **Client/Server:** Workspace rows show tracked, staged, and untracked Git summaries, updated from workspace API responses and app events.
- **Client:** Chat drafts are stored per session and survive navigation, app relaunch, and server switching until sent or cleared.
- **Server:** Local `oppi` commands use a bearer-authenticated Unix socket, so CLI traffic stays local and remains available when the remote TLS listener is offline.

### Changed

- **Server:** Updated the embedded Pi runtime packages to `0.80.8`, bringing cache-friendly dynamic extension tool loading and current provider/session-affinity fixes into Oppi sessions.
- **Client/Server:** The Mac app, terminal users, and managed host sessions use the same `oppi` executable installed by `npm install -g oppi-server`. The Mac app requires the npm package and does not bundle a second server runtime.
- **Server:** The package now requires Node.js 24 and compiles with the TypeScript 7 native compiler.
- **Client:** Internal builds honor the **Send Diagnostics to Server** setting, so device-local diagnostic uploads can be turned off when needed.

### Fixed

- **Client:** Isolated session and timeline caches by server, refreshed mounted views after theme changes, and reduced stream and dense-session navigation work that could stall the UI.
- **Client:** Cold-launch session links now wait for cached or refreshed sessions before routing, so Live Activity and notification links open the intended chat instead of the workspace root.
- **Client:** Kept long ask cards above the keyboard, preserved cross-block Markdown text selection and the dictation caret, and kept the Quick Session composer fitted while dismissing it only after a successful launch.
- **Client:** Preserved workspace scope after editing, kept the configured thinking-level order, showed queued attachment names, and returned edited review comments to the staged list.
- **Server:** Kept local and config commands working without Tailscale or a session database, and prevented managed agent sessions from targeting themselves through `oppi session`.
- **Client/Server:** Branched Pi sessions now open and page the active tree leaf without showing messages from another branch.

### Removed

- **Server:** Removed the unreachable `oppi-admin` extension from the npm server package.

## [0.44.0] - 2026-07-11

### Notes

- Coordinated release for iOS `1.1.0` (build `41`), `oppi-server@0.44.0`, and `oppi-mirror@0.44.0`.

### Added

- **Client:** iPhone and iPad now open to a sessions-first inbox. Sessions needing attention and sessions still working stay prominent, recent stopped sessions remain available, and a workspace sidebar or drawer opens workspace-specific sessions, files, and settings without replacing the inbox.
- **Server:** Expanded the `oppi` CLI for workspace, worktree, and session orchestration. It can create and manage workspaces and worktrees, launch sessions, send or queue messages, answer pending dialogs, watch or wait on session state, and inspect history progressively without loading a full trace.
- **Mirror extension:** Added durable lifecycle evidence for agent, turn, and tool activity in terminal-owned Pi session files.

### Changed

- **Protocol/Client/Server:** Stored attachments and tool-reported external files now load through session-scoped authenticated routes, including exact external paths reported during that session. Apple clients and servers must be updated together for these routes.

### Fixed

- **Client:** Collapsed file tool rows now prioritize showing the full filename before shortening directory paths, including when badges, edit stats, or first-pass layout reduce the available width.
- **Client:** Tool rows now use consistent backgrounds, borders, text colors, and status colors across light and dark themes.
- **Client:** Following the system appearance now loads the correct light or dark theme and recolors existing code, diffs, tool output, and session rows when appearance changes.
- **Client:** Relative images and links in session file previews resolve from the file being viewed, including in full screen.
- **Server:** Skill and extension toggles now write Pi project settings for that workspace, so changing a resource in one workspace no longer mutates global settings for other workspaces.
- **Mirror extension:** Pending blocking dialogs now replay after the bridge reconnects, so an unanswered terminal prompt remains available in Oppi.

### Migration notes

- **Mirror extension:** Install or refresh `oppi-mirror@0.44.0` after publish, then use `/reload` in any already-running interactive Pi session.

## [0.43.1] - 2026-06-30

### Notes

- Server-only npm patch; no Apple client version or protocol changes.

### Changed

- **Server:** Updated bundled Pi support to `0.80.3`.

### Fixed

- **Server:** Fixed session file previews for touched files that resolve through workspace symlinks while keeping outside-workspace paths blocked.

## [0.43.0] - 2026-06-30

### Notes

- Release prep for iOS TestFlight build 40 and npm `oppi-server@0.43.0`.
- This release focuses on a first pass at worktree-aware sessions, lower-resource long-session trace loading, extension widget and working-message rendering, Markdown/Mermaid reliability, and a Pi runtime refresh to `0.80.2`.
- Saved-agent and schedule foundations are included for server/CLI work, including approved automatic schedule runs.
- This release also prepares `oppi-mirror@0.43.0` so mirrored working-message forwarding can ship through the Pi extension package.

### Added

- **Client/Server:** Added a first pass at worktree-aware workspace/session context, including worktree metadata, selected-worktree quick actions, session launch context, and session-row indicators.
- **Client/Server:** Added trace paging and outline data so very long session histories can load in chunks instead of loading the full trace at once.
- **Client:** Added separate Session Outline and Session Files panels, inline file-browser back controls, optional haptic feedback controls, the Icon Composer app icon, and an Oppi docs prompt toggle.
- **Client:** Expanded Mermaid rendering coverage for flowcharts, sequence diagrams, state diagrams, mindmaps, and Gantt charts.
- **Mirror extension:** Added forwarding for extension working messages, working indicators, hidden-thinking labels, and tool-expanded state from terminal Pi sessions.
- **Server:** Added saved-agent, schedule, background schedule-runner, and commit-review launch foundations for CLI/API use.

### Changed

- **Server:** Updated embedded Pi runtime packages to `@earendil-works/pi-coding-agent@0.80.2`, `@earendil-works/pi-ai@0.80.2`, and `@earendil-works/pi-tui@0.80.2`.
- **Server:** Saved-agent updates can clear optional description, instruction, resource, and session-default fields with `null`.
- **Client/Server:** Extension widget/status UI now projects working status, extension-provided working messages, and working indicators natively; renders styled terminal widgets; groups widgets into strips; and throttles widget snapshots.
- **Client:** Stopped workspace previews stay hidden so the workspace home screen focuses on active or actionable sessions.

### Fixed

- **Client:** Fixed read-image attachments, deferred SVG markdown images, ordered markdown lists around code blocks, wrapped detached code blocks, review-comment markdown surfaces, review file chrome, and What's New tracking for TestFlight builds that share a marketing version.
- **Client/Server:** Fixed persistent mirror UI replay after reconnect and reduced noisy turn-lifecycle info logs.
- **Server:** Fixed active trace indexing for session search and tightened session cleanup boundaries.
- **Client:** Fixed nearby-pairing invite delivery acknowledgement before the pairing flow advances.
- **Mac:** Fixed Mac app startup when another owner already manages the server process.

### Migration notes

- **Server:** Update npm installs with `npm install -g oppi-server@0.43.0` after publish. App-managed runtimes update through the Oppi app bundle, not `oppi update`.
- **Mirror extension:** Install or refresh `oppi-mirror@0.43.0` after publish, then use `/reload` in any already-running interactive Pi session.

## [0.42.0] - 2026-06-22

### Notes

- Coordinated release prep for iOS TestFlight build 39 plus npm `oppi-server@0.42.0` and `oppi-mirror@0.42.0` after the `0.41.0` compatibility release.
- This release focuses on grouped session files, extension UI stability, large-output/timeline reliability, and a Pi runtime refresh to `0.79.10`.

### Added

- **Client:** Added directory grouping in Session Files so touched files are easier to scan in large sessions.
- **Client/Server:** Added a redacted app event stream and UX telemetry coverage for live client/session events.
- **Client/Server:** Added extension-surface viewport entry points and replay coverage for scoped widget/status UI.
- **Server/Extensions:** Added first-party Pi extension packages for the existing `ask` flow and browser automation video tool.

### Changed

- **Server:** Updated embedded Pi runtime packages to `@earendil-works/pi-coding-agent@0.79.10`, `@earendil-works/pi-ai@0.79.10`, and `@earendil-works/pi-tui@0.79.10`; this brings Pi extension compaction event metadata (`reason`, `willRetry`) and exact-version `pi update` fixes into future Oppi-seeded runtimes.
- **Packaging:** Bumped coordinated server and first-party Pi extension package metadata to `0.42.0` so the update can publish after npm `0.41.0`.
- **Client:** Session rows and titles now follow generated Pi session names, real completion/unread timing, and server health instead of heartbeat noise.
- **Client:** Large markdown/code/diff tool output and cached timeline rows now use bounded caches, viewport policies, and deferred fullscreen rendering instead of letting release-candidate rows keep growing memory or layout cost.
- **Client/Server:** Extension UI state is grouped by semantic scope, keeps background widgets out of blocking prompt badges, and reconnects permission-gate sessions before sending responses.
- **Client/Server:** Pi settings/resources now live in the workspace resource UI, with loaded resource counts visible in session stats.
- **Server:** Host-backed Oppi SDK sessions now load Pi skills and extensions through Pi's settings/resource resolver instead of separate workspace skill and extension allow-lists, so project `.pi/skills` and `.pi/extensions` follow the same enabled/disabled rules as terminal Pi.

### Fixed

- **Client:** Fixed busy timeline anchoring, top-scroll edge cases, streaming markdown rendering, markdown code-block sizing, escaped inline LaTeX delimiters, and full-screen code font metrics.
- **Client:** Fixed workspace directory listings for dot/generated folders and safe reads for session-created workspace files.
- **Client:** Fixed disabled biometric gates, nearby-pairing callback safety, and redacted push/session event payloads.
- **Client/Server:** Fixed mirrored session heartbeat timestamp churn, compact session-tree payloads, Pi TUI task-record log spam, bridge reuse resilience, and session-catch-up reconnect behavior.
- **Server:** Fixed release diagnostics so WebSocket telemetry avoids raw URL metadata and the mechanical review gate checks the current protocol type file.
- **Dependencies:** Updated direct `ws` usage to `8.21.0` for the Oppi server and `oppi-mirror` package.
- **Dependencies:** Updated Vite/esbuild/tsx lockfile entries, the duplication-scan CLI flag, and the server lockfile's `undici` resolution to `6.27.0`, clearing `npm audit --omit=dev` for production dependencies.

### Migration notes

- **Server:** Update npm installs with `npm install -g oppi-server@0.42.0` after publish. App-managed runtimes update through the Oppi app bundle, not `oppi update`.
- **Mirror extension:** Install or refresh the Pi extension with `pi install npm:oppi-mirror` after publish, then use `/reload` in an already-running interactive Pi session.
- **Compatibility:** `oppi-mirror@0.42.0` requires Oppi server `0.41.0` or newer and an interactive terminal `pi` process.

## [0.41.0] - 2026-06-16

### Notes

- Public server and Pi extension compatibility release for npm `oppi-server@0.41.0` and `oppi-mirror@0.41.0`.
- This release focuses on Pi extension compatibility, mirrored terminal sessions, media playback, long tool output, review tools, and safer server packaging.
- iOS TestFlight build 38 covers the main compatibility release. The build 39 candidate adds grouped Session Files and targeted stability fixes on top of build 38.

### Added

- **Server/Packaging:** Added npm package metadata and validation coverage for `oppi-server@0.41.0`, including packed-install smoke paths for local macOS, Mac Mini, and Linux Docker validation.
- **Packaging:** Added the public `oppi-mirror@0.41.0` Pi extension package, installable with `pi install npm:oppi-mirror` after publish.
- **Protocol/Client/Server:** Added native rendering for Pi extension prompts, replayable widgets, custom trace messages, queued approvals, status/notification requests, tool snapshots, and fallback text.
- **Client/Server:** Added video playback from workspace files, session attachments, and expanded tool rows with authenticated byte-range streaming and system controls.
- **Client:** Added reader controls for text size, line spacing, wrapping, Mermaid state diagrams, markdown code-block wrapping, and full-output viewers for large tool results.
- **Client:** Added review-comment drafts for selected code and tool output, with composer draft restoration before sending.
- **Client:** Added directory-grouped Session Files in the build 39 candidate.

### Changed

- **Client/Server:** Pi extension prompts cover more Pi UI requests in SDK and mirrored sessions, including select, confirm, input, editor, queued approval, status, notification, and widget rendering.
- **Server:** Removed Oppi's custom subagent server implementation from this release path; subagent-style work now goes through Pi extensions or custom agents.
- **Client/Server:** Mirrored terminal sessions can reconnect, replay supported extension UI, queue follow-up messages, and hand control between terminal Pi and Oppi without losing pending prompts.
- **Client:** Expanded tool rows use native or virtualized viewers for long markdown, code, images, video, and media output instead of oversized timeline cells.
- **Client:** Session rows keep completion/unread timing stable when heartbeats, background status, or busy timeline appends arrive.
- **Client:** Workspace file browsing shows real directory entries, including dot directories and generated folders, while protected raw reads remain guarded.

### Fixed

- **Server:** Fixed SDK `/reload` so live Pi extension code reloads in the active session instead of only refreshing resource metadata.
- **Server:** Fixed release diagnostics so WebSocket telemetry avoids raw URL metadata and the mechanical review gate checks the current protocol type file.
- **Server:** Reduced noisy mirror task-record rejection logs for non-openable Pi task records.
- **Client/Server:** Fixed mirrored terminal widget replay, takeover prompts, stale contexts after compaction, concurrent forwarded dialogs, dead `pi-tui` session cleanup, and heartbeat-driven session-row timestamp churn.
- **Client:** Fixed long tool output truncation and timeline instability by loading full output on demand and evicting older cached output under memory pressure.
- **Client:** Fixed review-comment controls hiding behind the keyboard on iPad and duplicate selection actions.
- **Client:** Fixed split file navigation after compact-width rotation, escaped inline LaTeX delimiter rendering, and full-screen code font metrics.
- **Dependencies:** Updated Vite/esbuild/tsx lockfile entries and duplication-scan CLI compatibility.

### Migration notes

- **Server:** Update npm installs with `npm install -g oppi-server@0.41.0` after publish. App-managed runtimes update through the Oppi app bundle, not `oppi update`.
- **Mirror extension:** Install or refresh the Pi extension with `pi install npm:oppi-mirror` after publish, then use `/reload` in an already-running interactive Pi session.
- **Compatibility:** `oppi-mirror@0.41.0` requires Oppi server `0.41.0` or newer and an interactive terminal `pi` process.

## [0.4.0] - 2026-06-01

### Notes

- Release candidate for macOS app `0.2.0`, npm `oppi-server@0.4.0`, and the separate public Pi extension package `oppi-mirror`. The release focuses on Pi terminal mirroring, a mobile bridge for Pi extension UI, broader extension API compatibility, and the adaptive iPad workspace shell.

### Added

- **Server:** Added mirror mode for continuing Pi terminal sessions from mobile.
- **Protocol/Client/Server:** Added an extension UI relay so standard Pi extension input and confirm flows can be shown and answered on Apple clients.
- **Client/Server:** Added persisted MetricKit crash diagnostic upload gated by the Send Diagnostics to Server setting.
- **Client:** Added nearby Apple pairing discovery and an adaptive iPad workspace shell.
- **Client:** Added review-comment selection flows for file and tool output.
- **Packaging:** Added the separate public Pi extension package `oppi-mirror`, installable with `pi install npm:oppi-mirror` after publish.
- **Docs:** Added public deep-link documentation and refreshed setup, security, telemetry, sandbox, mirror, and extension docs.

### Changed

- **Server:** Replaced the custom Oppi approval flow with standard Pi extension permission handling for broader extension compatibility.
- **Client:** App-owned deep links now use only the `oppi://` scheme; retired `pi://` handling was removed.
- **Client:** Model switches now apply immediately without the prompt-cache warning dialog.
- **Client:** Renamed the public diagnostics toggle to “Send Diagnostics to Server” and clarified that it covers performance metrics, client breadcrumbs, and crash diagnostics.

### Fixed

- **Server:** Fixed server-side model switching so requested models are resolved against a refreshed runtime model registry.
- **Client:** Fixed the workspace session-list header wrapping/layout issue in the workspace overview.

### Removed

- **Server:** Removed the retired server approval stack and related routes.
- **Client:** Removed retired Apple permission screens.

### Migration notes

- **Server:** Existing Pi extensions with their own input, confirm, or approval flows can use the mobile extension UI bridge and should mostly behave as they do in terminal Pi. Existing configs with retired approval keys still start, but approval behavior now belongs to Pi extensions.

## [0.1.2] - 2026-03-31

### Notes

- Last public GitHub release before adopting this changelog. See the GitHub release and commit history for details.

[Unreleased]: https://github.com/duh17/oppi/compare/v0.48.0...HEAD
[0.48.0]: https://github.com/duh17/oppi/compare/v0.47.3...v0.48.0
[0.47.3]: https://github.com/duh17/oppi/compare/v0.46.0...v0.47.3
[0.46.0]: https://github.com/duh17/oppi/compare/v0.44.1...v0.46.0
[0.44.1]: https://github.com/duh17/oppi/compare/v0.44.0...v0.44.1
[0.44.0]: https://github.com/duh17/oppi/compare/v0.43.1...v0.44.0
[0.43.1]: https://github.com/duh17/oppi/compare/v0.43.0...v0.43.1
[0.43.0]: https://github.com/duh17/oppi/compare/v0.42.0...v0.43.0
[0.42.0]: https://github.com/duh17/oppi/compare/v0.41.0...v0.42.0
[0.41.0]: https://github.com/duh17/oppi/compare/v0.4.0...v0.41.0
[0.4.0]: https://github.com/duh17/oppi/compare/5c3ba2f4cf23...v0.4.0
[0.1.2]: https://github.com/duh17/oppi/releases/tag/v0.1.2
