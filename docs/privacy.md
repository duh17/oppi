# Privacy Policy

_Last updated: 2026-12-26_

This policy covers the Oppi app for iPhone and iPad, version 1.3.0, and the program you pair it with on your own computer. That program is one of two:

- **An Oppi server**, which runs the Pi coding agent.
- **Pi Roam** with Oppi's plugins, which needs version 1.3.0 or newer of the app. See [Pi Roam](#pi-roam).

In this policy, "your server" and "the paired server" mean either one, and "Oppi server" means only the first. Where version 1.2.1 asks you less or works in another way that matters for your data, the text says so.

Oppi provides no hosted account service, central session store, or Oppi-operated external analytics service. Its only hosted service is the optional push relay described under [Push notifications](#push-notifications). Pi and Pi Roam are made by Earendil, not by Oppi's developer. What they send for themselves, such as a check for updates, is in [Earendil's privacy policy](https://pi.dev/privacy).

You choose the server, workspace, model providers, speech-to-text service, and text-to-speech service. Those choices decide where your content goes and how long it stays there. Check the Pi version and configuration your server uses.

## The short version

- Pairing credentials and connection preferences stay on your Apple device. Server credentials are in the iOS Keychain.
- Prompts, session history, workspace metadata, tool results, and attachments can be stored by the paired server and by Pi in the server's data and workspace locations.
- With Pi Roam, your projects, chats, files, and provider sign-ins are kept on your own computer too. See [Pi Roam](#pi-roam).
- A selected photo or file is read by the app and uploaded to the paired server with the session turn. The app does not collect photos or files in the background.
- Dictation uses Apple's on-device speech by default. On iPhone and iPad you can instead download Cohere's speech model from Hugging Face and dictate with it on the device; with either, the audio and transcript stay on the device until you send the prompt. If you choose **Server** in Settings, dictation audio goes through the paired server to its configured speech-to-text backend. You can also set up a dictation server of your own choice. The app then sends dictation audio straight to it, not through the paired server. It can be your own computer or a company's service, whose terms then apply. See [Dictation and voice](#dictation-and-voice).
- Calendar in Schedules (an experiment, off by default) reads this device's calendar to show events in Schedules. Events stay on the device; an event's details go to your server only when you schedule an agent for it. Phone tools (off by default) let an agent read or add events after you approve it on the device. See [Calendar](#calendar).
- Web pages you open in a pane load in a web view of their own, with one persistent website data store shared by those panes and kept apart from Safari's and from Oppi's other web views. Their cookies and site data are kept on this device, the sites you visit apply their own privacy policies, and the page gets none of Oppi's pairing credentials: Oppi adds no script and no bridge to the app.
- On a Pi Roam, views of MCP servers' tools can show in a chat. They are off until you turn them on there, and none runs before you allow its server, with the websites it named. See [Views of MCP servers](#views-of-mcp-servers).
- HTML pages from a workspace or a session run in a separate sandboxed web view with no app privileges and no persistent storage. One that an agent embeds in a chat runs there as soon as you see it. A page can load files from its own folder and public code libraries, and you can allow a page the internet when you open it by itself. See [HTML pages](#html-pages).
- Live Voice (an experiment, off by default) streams your voice during a call through the paired server to the voice backend the server sets: speech services the server operator chooses, or xAI's Grok Voice, which also receives the text of what the agent says aloud. See [Live Voice](#live-voice).
- Model, speech, and voice providers can receive the content needed for the operation you choose. Their privacy policies and retention rules apply.
- Before you first send a message or speak to one of those services from the app, the app names it, says what is sent, and asks; nothing is sent until you tap **Allow**. [AI sharing consent](#ai-sharing-consent) also says what is not asked about.
- Public builds upload diagnostics only after you enable **Settings → Privacy & Security → Send Diagnostics**, and they go to your paired server, not a hosted Oppi service.
- Push notifications and Live Activities are off until you turn them on for a server, and a server operator can turn push off for that server. When on, alert content is encrypted on your server to a key only your device holds; a push relay and Apple carry it without being able to read it. See [Push notifications](#push-notifications).
- Signing in to Tailscale in the app (optional) makes the app its own device on your tailnet, registered with the control server you choose: Tailscale, unless you set your own, such as Headscale. See [Tailscale](#tailscale).
- Adding a WireGuard configuration (optional, iPhone and iPad) keeps its private key in this device's Keychain only and sends traffic for bound servers only through your configured peer. See [WireGuard](#wireguard).
- Remote connections use authenticated HTTPS/WSS, including LAN and Tailscale HTTPS. The network path can see ordinary connection metadata such as IP addresses, hostnames, timing, and traffic volume.
- Unsaved workspace file edits are kept as protected draft files in the app's sandbox until the paired server confirms the save, or until you choose Use Disk Version.
- Removing a server from the app signs this device out there, when the server answers, and removes its local pairing credential and what is cached for it on this device, such as session history, lists, and file indexes. It does not delete the server, workspace files, session history on the server, provider data, or backups.

## Data locations and control boundaries

1. **The Apple device.** The app stores pairing state, preferences, caches, and bounded diagnostic context in its sandbox and Keychain.
2. **The paired server and the services it contacts.** The server stores session and workspace state and can send prompts, attachments, and generated content to the providers you configure.
3. **A dictation server, if you set one up.** The app sends your dictation audio and your **Words** list straight to it. Whoever runs it decides what it keeps.

The person who operates the paired server controls its filesystem, backups, configuration, Pi session files, workspace directories, provider credentials, and diagnostics. Oppi cannot delete data held by a model provider, speech or voice backend, network provider, operating-system backup, or another server operator.

## What Oppi's developer receives

Oppi's developer receives data only through the optional push relay: this device's push token, App Attest key, and Live Activity tokens, as [Push notifications](#push-notifications) describes. The relay uses them only to deliver your notifications and enforce their limits. It does not link them to your identity or use them for tracking or advertising. Prompts, files, session history, and diagnostics go to your paired server and the services it uses, which Oppi's developer cannot access. The same is true of dictation audio sent to a [dictation server you set up](#your-own-dictation-server). The app includes no analytics, advertising, or crash-reporting service. Crash reports you choose to share with app developers in iOS come through Apple, under Apple's privacy policy.

## Information you choose to use with Oppi

Oppi can process the following when you use the matching feature:

- Prompts, replies, tool calls, tool output, approval responses, and session metadata.
- Files selected through the Files picker and files referenced from a workspace on the paired server.
- Photos and videos from the photo library, camera captures, object scans (**Scan Object**), and images or files shared through the Share extension.
- Things you send to a chat, such as a board with its picture, and their names in a message you have not sent yet.
- Microphone audio while dictation or a Live Voice call is active.
- Model-provider credentials you enter or authorize in the app's Providers screen, for an Oppi server or a Pi Roam.
- Optional voice-reply text and audio produced by a server-side voice extension.

Oppi needs no photo, camera, or microphone access to pair or to show existing sessions. iOS permission prompts control those features.

## What stays on the Apple device

**Pairing and Keychain state.** Each paired server is a Keychain item in the shared App Group: HTTPS host and port, server identity fingerprint, TLS certificate pin when present, and the current device credential (a server-issued device ID, short-lived access token, expiry, and refresh challenge). A separate Keychain item holds the device's P-256 signing key, in the Secure Enclave on supported hardware and Keychain-sealed otherwise; it is not written into the paired-server record. The first time you approve a request for more on a server that takes such approvals, as an agent's to become Admin on Pi Roam, Oppi makes a second key for approvals alone. It stays in the Secure Enclave, which signs with it only after Face ID, Touch ID, or your passcode, each time; the server gets its public half and, if alerts are set up for it, tells your paired devices. Keychain items use `WhenUnlockedThisDeviceOnly` protection. A small server-ID index in shared and standard `UserDefaults` lets the app and its extensions find paired servers.

**Preferences and caches.** Settings such as appearance, text size, voice mode, haptics, diagnostics consent, quick-session choices, and the last keyboard language are device-local. A bounded diagnostic context can keep coarse values such as a session, workspace, or server identifier, screen, lifecycle state, and resource measurements for a later diagnostic payload. The app caches server responses under `Library/Caches/`: JSON copies of session traces, session lists, workspaces, Skills, and Skill details. That cache is sandbox-private, excluded from backup, and disposable, with a 256 MB disk budget and 30-day trace age by default (iOS can evict it sooner). The file-browser index is a separate cache. On-device dictation keeps a copy of each server's Dictation Dictionary selection in app preferences, not `Library/Caches/`, so device backups include it; removing the server removes it. App preferences also hold **Words**, your own list of names and terms for dictation, and the address of a dictation server you set up; that server's key is in the Keychain. See [Your own dictation server](#your-own-dictation-server). Traffic to your server is not written to the system HTTP cache (`Cache.db`): the API, WebSocket, event-stream, and dictation connections use no URL cache, so response bodies and bearer headers never land there, and on launch the app deletes any `Cache.db` an older build left behind.

**Encryption at rest.** Files the app and Share extension store (caches, message and file-edit drafts, the shared-file inbox) use iOS Data Protection class *Complete unless open*. Closed files cannot be read while the device is locked; files already open stay accessible until closed. The first launch after updating from an older build upgrades files it left at the iOS default. `UserDefaults` holds settings, identifiers, and review comment drafts; unsent Start Session prompts are protected draft files, not preferences. An answer you sent from a server's page, such as Pi Roam's Inbox, is kept in such a file only while the app asks whether its AI service may get it. Passwords are left out, and so is the file from device backups. If iOS ends Oppi during that question, the file waits for you to open that page again, and Oppi deletes it when it next opens after a day.

**App Lock.** **Settings → Privacy & Security → App Lock** (Off, Immediately, or after 1, 5, or 15 minutes in the background) asks for Face ID, Touch ID, or the device passcode before Oppi shows content. On a device with no passcode, Oppi stays locked, and so does the Share sheet, until you set one. Oppi never locks while open, and the timeout uses the system's monotonic clock. While on, the app-switcher snapshot is covered, Oppi's own local notifications show no session text (nor does the Live Activity card), the Share sheet asks before listing workspaces, and removing a server, revoking a device, deleting a workspace, changing provider credentials or signing in, and turning off Confirm New Servers ask first. Audio and video keep playing while locked. `oppi://` links and notification taps wait for unlock, Siri and Shortcuts open Oppi to unlock before starting a session and list no servers, workspaces, or Agents, and push notifications show no session name. Siri's phrases need the names of your saved Agents and workspaces: iOS keeps the names Oppi last gave it while unlocked, and Spotlight and the Shortcuts app can show them while Oppi is locked. App Lock protects against someone holding your unlocked device. It encrypts nothing further and does not protect data on your servers or other paired devices. It is stored in the shared App Group preferences so the Share extension honors it.

**Server, workspace, and session locks.** Server Settings and Workspace Settings have a **Lock** toggle, and a session locks from its long-press menu. A [Pi Roam](pi-roam.md) project, Global included, locks from its page's title menu or its long-press menu in the sidebar. Opening a locked item, or starting a session in one from Quick Session, Siri, or Shortcuts, asks for device authentication first; if Siri cannot bring Oppi forward to ask, nothing is sent. A locked server covers its workspaces and sessions, and a locked workspace covers its sessions. A locked project also covers every project inside it, at any depth, with their sessions and items; the menu of a project inside says whose lock holds it. Global's lock covers only what is right in Global, not your other projects: to lock a whole Pi Roam, lock its server in Server Settings. Which project lies in which comes from your server and is kept on this device, so these locks hold offline; while any project is locked, one your server has not placed yet counts as locked too, and unlocking it opens the locked projects of that server for now. When a locked project is deleted, a project that comes out of it gets a lock of its own. **Lock Private Projects** in Server Settings, off at first, also locks each project that is Private in a Pi Roam that says so, with everything inside it. Which are Private is kept on this device too, also while the switch is off, and the switch changes nothing in Pi Roam. An unlock lasts until Oppi locks again or, with App Lock off, leaves the foreground. Locks never stop audio or video. Locked items show only their name in lists, search, and Thread view, and Oppi's ask notifications hide their text and show no session name. An alert that names no project hides its text while a project on that server is locked. Incognito sessions are always locked while App Lock is on. Turning a lock off asks for device authentication. These locks work with App Lock off, are stored on this device only (keyed by server identity and workspace or session ID), are never sent to a server, and are removed with their server, workspace, or session. Like App Lock, they protect against someone holding your unlocked device.

**Settings → Storage & About → Clear Local Cache** clears the timeline cache, file-browser index, and any leftover HTTP cache. It does not delete the paired server, server workspaces, Pi session files, provider data, or backups. Removing the app does not delete server-side data.

## Paired-server storage

This section is about an Oppi server. For the other kind, see [Pi Roam](#pi-roam).

The server's data directory defaults to `~/.config/oppi/` (change it with `OPPI_DATA_DIR` or `--data-dir`). It can contain:

- `config.json`, authentication state, server identity material, and transport configuration.
- SQLite session state, workspace records, saved Agents, schedules, resource settings, and search indexes.
- Pi session JSONL files referenced by Oppi sessions and local-session imports.
- Workspace files and files created or changed by server-side tools.
- Session attachment copies under the workspace's `.pi/attachments/`, and generated media and stored copies of photos you send under `session-attachments/`.
- Durable-session conversations under `durable/`.
- Live Voice call records in `voice-calls.json`.
- Upload records and blobs under the configured upload-store directory.
- Optional diagnostics under `diagnostics/telemetry/`.

Server-side tools run on the paired server and can read or change workspace files according to the server and Pi permission policy. The Apple app renders the result and does not execute those tools on iOS.

### Session and workspace deletion

Deleting a session asks the server to stop it and remove its Oppi session metadata, search-index entry, referenced local Pi session JSONL files, generated media attachments, stored copies of photos you sent, session-scoped copies in the workspace attachment directory, and its Live Voice call records. It does not undo changes an agent made to ordinary workspace files, delete data already sent to a model, speech, or voice provider, or touch backups.

A durable session keeps its conversation in a store under `durable/` shared with the subagents it spawned and with its forks. The server deletes that store, and every conversation in it, when you delete the last of those sessions. Until then, a deleted session's conversation stays in the store because the remaining sessions still read it.

Deleting a workspace removes the Oppi workspace record, not the host directory or its files.

Uploaded chat attachments use a separate local upload store. Unused and retained uploads expire after 24 hours by default (the operator can change this). The server marks a consumed upload as used and leaves its staged record and blob to the upload-store garbage collector, so session deletion does not remove that staged blob. The operator controls this directory and any manual cleanup.

These are implementation boundaries, not promises that every copy disappears at once. Snapshots, backups, Pi session paths, and provider-side copies follow their own controls.

### Incognito sessions

An Incognito session is left out of server search, and the app asks the server to delete it when you leave its chat, removing what deleting any session removes (Live Voice call records included). Its prompts still go to the model provider like any other session's. If the app closes before you leave the chat, or the delete fails (for example the server is unreachable), the session stays on the server and shows in your list again at the next sync.

## Pi Roam

Oppi can use Pi Roam on your own computer in place of an Oppi server. You install Oppi's plugin in your Pi Roam and pair the app with it. On the device, the app keeps what [What stays on the Apple device](#what-stays-on-the-apple-device) says, as for an Oppi server.

**What stays on your computer.** Your projects, chats, files, and sign-ins to model providers are where Pi Roam keeps them, also when you use them from the app. Files you attach go to Pi Roam's uploads there. The app reads files of a chat's folder and its project's. It reads a file elsewhere on that computer only when you open one from the chat or see its preview in a plugin's view: any file, if you have **Use** on that computer in Pi Roam, and otherwise only one that a message in the chat names in backticks. It also reads one that a project's **Settings** page lists or that lies beside a skill listed there, when you open it. A document you opened from the chat also loads the pictures, media and chart data it names, by the same rules. It leaves out what Oppi knows as a credential file by its name, its place, or its start. To show which paths in a message are files, Oppi's plugin looks on that computer whether they are there. A message you send counts too, so this does not protect against someone who has your phone's sign-in. Oppi's plugin adds a folder of its own inside Pi Roam's data, which only your user account on that computer can open. It holds the plugin's key, the names and public keys of your paired devices, and, for alerts, each device's push registration, which alerts you want, and which were sent. Icons you give to projects are in Pi Roam's own data, and so is what you choose on the plugin's settings page: the address, the names you give devices, the relay for alerts, and whether agents' questions and project icons are on. So are the schedules of Oppi's plugin for schedules, with their prompts and the history of their runs, which holds each run's last words. Oppi's plugin for saved agents keeps the agents in Pi Roam's data too, with their instructions and pictures, also those you make in the app, and which session was started with which agent, and by whom. An Admin of that Pi Roam can read an agent's instructions; people who may only start it see its name and what it is for. Comments you write on the lines of a diff, under **All changes** or on a commit, are kept by Pi Roam as you add them. They are drafts until you send them; then whoever may read the chat can read them. Removing a plugin leaves all of this in place ([what stays](pi-roam.md#remove)).

**What goes to an AI provider.** Your computer sends it, not the app: your message, the conversation so far, what you attach, comments you send on a diff, things you send to a chat (such as a board with its picture, or a document), and what the agent read or ran. It goes to the provider whose model the chat uses, with the sign-in on your computer. The app asks before the first time; see [AI sharing consent](#ai-sharing-consent).

One more plugin, if you install it, changes what an agent sends: with the one for saved agents, an agent's role goes along to the provider of its model; when one agent starts another, so do the task it writes and, back to the first one's provider, the result. The app's question before the first message names the provider of the chat you write in; it does not ask again when an agent there starts another one.

**Alerts.** Off until you turn on a push relay on your computer and Push Notifications for this Pi in the app. With your first device that turns on alerts for requests that wait for you and for sessions of yours that fail; the start of an answer is sent only if you turn that on too. Each has a switch in the Inbox, under **Alerts**. They use a push relay with the same encryption as an Oppi server's; see [Push notifications](#push-notifications). Until a relay is set on your computer, none are sent. An alert can hold the name of the session or of who asks, the first line of the question or request that waits for you, the start of an answer if you turned those alerts on, the name of a device, or a notice an agent wrote for you. For a failure it holds the session's name and fixed words, never the error. Notices are off until you turn on **Oppi Notices** for a project, and go only to the devices of the person the chat works for. Live Activities are not available with Pi Roam.

**Pi Roam's own pages in the app.** On by default. The app opens an item it has no view of its own for, such as a board, as Pi Roam's page. That page is signed in as you and can do there what you can in Pi Roam. By default, whoever holds the unlocked phone can open such a page, where a request that needs the second key and Face ID, Touch ID or your passcode in the app needs no such key. To turn it off, write `"pages": false` in the plugin's settings file, `oppi.mobile.json`; if that file can't be read cleanly, as with a syntax error, a wrong type or a typo elsewhere in it, pages are off too. A page runs in a web view of its own, which keeps nothing on the device when it closes and never gets the app's pairing credentials. What another plugin or an HTML widget draws in such a page is not Oppi's, and a widget can contact any website, as on your computer.

**The way between the app and your computer.** Encrypted HTTPS to an address you set up: with Tailscale on the computer and the Tailscale app on the device, where Tailscale's privacy policy applies, or an HTTPS address of your own. Oppi does not use Radius, Earendil's paid service for remote access.

**Who gets in.** Only the person a Pi Roam was set up for can pair a device, and a paired device can do there what that person can. If you share a project with other people in Pi Roam, they see in it what Pi Roam shows them, also what you wrote from the app.

**Deleting and unpairing.**

- **Delete** on a chat in the app moves it to Pi Roam's archive. Delete it for good in Pi Roam on your computer.
- **Remove Server** in the app ends the device's sign-in on your computer and deletes what the device kept for that Pi Roam. If the computer doesn't answer within two seconds, or refuses, the app deletes its part anyway and says that the sign-in may remain there. The same holds for an Oppi server. Version 1.2.1 never ends the sign-in.
- To end a sign-in that remained, or that of a device you lost, open **Settings → Oppi** in Pi Roam on your computer and press **Unpair**. A device that was not used for 30 days must pair again.
- Unpairing your last device also deletes the diagnostics kept in that Pi Roam.

**Not available with Pi Roam:** dictation through the paired server, read aloud, Live Voice, Incognito sessions, live streams, and render previews. What this policy says about them is for an Oppi server. [Your own dictation server](#your-own-dictation-server) does work, because the app reaches it directly.

**Diagnostics.** Only with **Send Diagnostics** on, and only from a device signed in as the person the Pi Roam was set up for, the plugin keeps [what the app sends](#optional-diagnostics): for that person, in files on that computer, for 14 days and at most 50 MB in each of a day's four files. It gives them to nobody. To delete them, delete `oppi.mobile/diagnostics` in Pi's data folder, or unpair your last device.

**What Oppi's developer gets:** nothing from your Pi Roam. If you turn alerts on, the relay gets what [Push notifications](#push-notifications) lists.

## Prompts, files, and photos

A prompt goes over the authenticated connection to the server you paired, which can store it in session history and pass it to Pi and the selected model provider.

When you select a photo, video, or file, the app holds it while preparing the turn, creates an upload on the paired server before sending, and the server validates it, stores it in the upload store, and copies it into the session's workspace attachment directory when Pi materializes the turn. Images can also go to the selected model as image input; videos stay local files and are attached as workspace files. A photo, video, or file you cancel before sending is not uploaded. The Share extension stages shared files in the app's shared container until the quick-session handoff succeeds or is cancelled, then removes them; the source app controls any copy it keeps. Saving an image to the photo library is a separate, explicit action, and Oppi does not read the photo library or camera continuously.

**Scan Object** takes its photos with the camera into a temporary folder on the device and builds the 3D model there, on the device. The photos never leave the device: only the finished USDZ model is attached, and it is sent like any other file you attach, with the same [AI sharing consent](#ai-sharing-consent). The photos and the working files are deleted once the model is attached, and when you cancel or the scan fails; a scan interrupted by quitting the app is deleted when the next scan starts.

## HTML pages

An HTML page an agent made, or one from your files, runs in a sandboxed web view that cannot use the app's data or sign-ins and keeps nothing when it ends. A page an agent embeds in a chat runs there without a tap, once the message is complete and the page is in sight. It has the same limits, and no **Allow Internet** in the chat.

- **Files and libraries.** A page can load files from its own folder on the paired server. It can also use code libraries that are built into the app or that the app downloads from four public library hosts: `unpkg.com`, `cdn.jsdelivr.net`, `esm.sh`, and `cdnjs.cloudflare.com`. A library host receives the address of the library and, as with any web request, this device's IP address; the app sends it no cookies, sign-ins, or page content. Downloaded libraries are kept on the device.
- **Allow Internet** is off for every page. If you open a page by itself, choose it in the page's menu, and confirm, that page can reach any website until you close it, and can send there what it can read, including the files in its folder. Oppi asks each time and does not remember the choice.

## Views of MCP servers

A tool of an MCP server can come with a view, such as a map: a page that the server's maker wrote. On a Pi Roam, the app can show it under the call in a chat. This is off until the owner of that Pi Roam turns on **Views of MCP servers** in its settings, under **Oppi › Extras**. An Oppi server does not offer it.

- **What your computer does.** While it is on and an agent calls a tool of such a server, your computer asks that server for its list of tools. When a call's view comes into sight in the app, it asks for the view's page, also before you allowed it and each time the view starts again. So the server can tell when you look at that chat. With each call that has a view, your computer keeps the call's arguments and result, and what the view wants to find again, for whoever may read the chat. They go with the chat, or after 90 days, or earlier when they are too many. Turning the switch off stops this and shows no views; it does not delete what was kept.
- **What you are asked.** Before a view runs, the app names the server, its address, and every website its views may send to. **Allow** covers that server and those websites on this device. Another website asks again.
- **What a view gets:** what the agent asked that tool and what the server answered, your language, your time zone, and the app's colors and size. It can send these, and what you type or tap in it, to the websites you allowed. The device connects to those directly, so they see its IP address. Their operators' terms apply.
- **What it asks its server.** Without another question, a view can ask its own server for more, with the tools that the server says only read. Your computer passes this on. In a chat you may only read, and in an archived one, it can ask nothing.
- **What it does not get:** the chat, other views, the app's data and sign-ins, camera, microphone, location, or your own network. It runs in a sandboxed web view that keeps nothing on the device. Words it offers for a message only land in the message field, and a link opens only after you read its whole address and agree.
- **Taking it back.** **Settings → Privacy & Security → Views in Chats** lists what you allowed; withdraw a server and the app asks again at its next view. This does not delete what a server or website already received. Removing the paired server removes its answers.

## Model providers and server extensions

Oppi operates no hosted model service. The paired server uses the providers and credentials set up on it. On an Oppi server, the Providers screen sends API-key entry to the server over the existing Oppi connection and the server saves the credential through its provider runtime; OAuth flows can open a provider authorization page in a browser. For a configured provider with its own OpenAI-compatible base URL, an Oppi server lists that endpoint's models (`GET <baseUrl>/models`) with the provider's key when you open Providers (at most every 15 seconds while it is open), sending the key only to that base URL. With Pi Roam, a key or code you enter there goes the same way, once, into Pi Roam's own sign-in, and Pi Roam keeps it. Oppi's plugin neither stores nor logs it. Depending on your settings and session, Pi or a provider can receive prompt text, conversation context, tool results, selected files, images, and other content needed to respond, and can process or retain it under its own terms. Check the provider's privacy policy before sending sensitive content.

### AI sharing consent

Your paired server, not Oppi, sends your content to the model provider, speech service, or voice service it is configured with. There is one exception: the app itself sends to a dictation server you set up. Because the app is where you type, attach, and speak, it asks before you first send any of that content to such a service:

- **Model providers.** Before the first prompt to a session whose model belongs to a provider this device has not allowed on that server, the app shows a sheet naming the provider (for example Anthropic or OpenRouter), the host your server sends to when it reports one, and what is sent: your prompts, the conversation so far, files and photos you attach, things you send to a chat (such as a board with its picture), and tool results, which your server forwards with its own account under that provider's terms. This covers the chat composer, comments you send on a diff, Quick Session, the Oppi bar on settings pages, answers to an extension's questions, branch summaries, switching a chat to another model, **Switch model** on a failed answer, your answer to an agent's question in Pi Roam's Inbox, **Run Now**, and **Run again** in the Inbox. Version 1.2.1 does not name the host, and does not ask when you switch the model. The provider is the selected model's, or the server's default model's when none is chosen; if Oppi cannot tell which provider that is, it sends nothing and asks you to choose a model.
- **Server dictation and Live Voice.** Before the first server dictation, and before the first Live Voice call, the app names the server's speech or voice backend from what the server reports: a third-party service such as xAI, a speech service at a named host, or a speech service on the server's own computer. A Live Voice call also needs the session's model provider allowed, since what you say becomes messages to the agent.
- **Read aloud.** Before the first message you have read aloud, the app names the server's text-to-speech service in the same way and says that it gets the message's text. A yes for dictation does not cover it. Read aloud starts only when you tap the speaker on a message, and with **Not Now** nothing is read and the next tap asks again. Version 1.2.1 reads aloud without asking.
- **Your own dictation server.** Before the first dictation through it, the app names its host and says that your audio and your **Words** go there. Nothing is recorded until you tap **Allow**. The answer is kept on this device for that server, and a new address asks again. The app checks the server when you save it, before this question; [that check](#your-own-dictation-server) sends your key, but no audio and no Words.
- **Allow** keeps the answer on this device; **Not Now** or swiping the sheet away sends nothing and leaves your draft as it was. Siri and Shortcuts (Ask Pi, Start Session) and the Share sheet cannot show the sheet, so for a provider you have not allowed they create and send nothing and say to open Oppi.

**What Allow covers.** This provider, at this address, on this server, until you withdraw it. That includes what the server does with the provider by itself in the chat: summarizing a long conversation, naming the session, and suggesting replies.

**The address counts.** Your server checks each message you send against the address it would use at that moment, whoever set it. If the provider moved to a host you have not allowed, the server keeps and forwards nothing, and the app asks about the new host. A new path or port on the same host does not ask, except for a voice service. An answer from before the app kept hosts takes up the provider's current hosts at your next send. With a server that does not report hosts (an older one), the app cannot see such a change. A terminal session does not report its own address either: the server checks the address in its own settings. Version 1.2.1 goes by the provider's name alone, and does not ask again when the address changes.

**On a Pi Roam** with the Oppi plugin, your Pi checks in the same way what you write in a chat, the first message of a new one, your answer to an agent's question in a chat or in the Inbox, compacting, **Run Now**, **Run again** in the question about a failed schedule, and switching a chat to another model. An older plugin does not do this: with one, only the provider's name counts. An app older than 1.3.0 can send nothing there: it is told to update. Some things differ:

- **Azure and GitHub Copilot.** A sign-in to either can lead to another address than the provider's settings name. Once such a provider has settings, Pi Roam tells that address only for a chat that exists. So the list of models, the first message of a new chat, **Run Now**, and **Run again** go by the address in the settings; for GitHub Copilot's usual address, only the provider's name counts. Later messages in the chat are checked at the real address, unless you allowed the provider by its name alone: that covers every address it uses. For Azure, the address in the sign-in or in your Pi's environment is the one that can differ.
- **Another plugin's provider** that does not give its sign-in is checked at the address its models are listed with.
- The list of models names hosts only to people who may start a session in that place. For anybody else the app asks by the provider's name, and an **Allow** then covers any address of that provider.
- A provider you added by address goes by the name you gave it. Several with one name, or with that of a provider Pi Roam has built in, are numbered, the nearest first. When one is added or removed, two of them on the same host can swap numbers, and with them what you allowed.
- What you write or answer on one of Pi Roam's own web pages, which the app can show for an item, goes without this check. So does a run that your answer in the Inbox starts for another plugin than Oppi's own, if that plugin does not say which model the run would use.
- An answer in the Inbox to a question from a person or a plugin goes to them and, apart from such a run, is not checked. When Pi Roam does not tell you which session asks, your Pi takes no answer from the app and says so.
- Your Pi reads the permissions with each message and keeps them nowhere.

**Titles and suggestions.** Session titles come from the optional `auto-name` extension, which sends the first message to a model. Suggested replies come from an optional plugin that sends your last message and the reply. Both use the chat's own provider. If you set another model for them on the server, the app asks about it once, and **Allow** then covers chats with that provider too. With **Not Now**, the chat's own provider makes them; a ChatGPT (Codex) chat gets none, because that provider cannot. In a terminal session, the terminal's own `auto-name` sends the first message to the model you set, also after **Not Now**. Version 1.2.1 does not ask about these.

**What is not asked about:**

- **Messages you did not send from the app.** A schedule, an agent, or the command line sends to its model provider without the app asking, and so does a chat they started, also while you read it in the app. **Run Now** and **Run again** ask, because you send them. A schedule's runs at their own times ask nobody.
- **Other models an agent or a setting on your server picks.** Subagents, an Agent's fallback models, and extensions that call a model themselves can send parts of a chat to another provider without a question.
- **Speech your server makes by itself.** The replies you hear in a Live Voice call, and voice messages an agent or extension records, go to the server's text-to-speech service without a question of their own. When a call listens through one service and speaks through another, the question before the call names only the one that listens.
- **A message held during a restart.** When an Oppi server restarts, it does not check again a message it held meanwhile. If the session's model is gone afterwards, an older kind of session (Classic) can start on another model and send the message to that model's provider; a durable session does not do this.
- **A change after you send.** The check happens when you send. If the address changes on your server while an answer is running or a message waits in the queue, the rest of that work goes to the new address.
- **A model switch that does not ask.** The app asks when you switch a chat to a provider this device has not allowed, and with **Not Now** the chat keeps its model. An agent, an extension, a terminal, the command line, or, on an Oppi server, an older app switches without a question, and another device goes by its own permissions. The new model then also gets the rest of a running answer and the messages that wait. An older Oppi server does not check the switch either: with one, the app asks at your next message. A model an extension adds that picks another one for each request is asked about by its own name only.

Answers are kept per device and per paired server: a provider name belongs to that server's Pi configuration and is sent with that server's credentials, so allowing Anthropic on one server does not allow it on another, and a changed voice backend asks again. They are stored in the app's shared preferences, so the Share extension and Siri read them, and each message carries the ones for its server so that server can check them. An Oppi server keeps them with that message, with a Live Voice call, and with a message it holds during a restart, and leaves them out of shared sessions. If you set up a [state store](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/server-admin.md#state-store) (`OPPI_STATE_STORE_URL`), the ones kept with messages are stored there too. Pi Roam does not keep them. They go nowhere else. **Settings → Privacy & Security → AI Services** lists each allowed service with its server; withdraw one and the app asks again before it next sends there. A **Not Now** for titles and suggestions is listed there too; tap it to allow. Withdrawing does not delete what the service already received. Removing a server removes its answers.

Server-side Skills, Extensions, tools, and voice features run on the paired server, and the iOS app does not download or execute server extension code. A voice extension can send text to the server's configured text-to-speech service and store the audio as a session attachment.

## Dictation and voice

**Settings → Voice & Dictation → Dictation Engine** is **On-device** (the default) or **Server**. It can also be [your own dictation server](#your-own-dictation-server), once you set one up. Audio goes to the paired server only after you choose **Server**, and while the server offers no speech-to-text backend, the mic uses your chosen **On-Device Model** (**Apple**, or on iPhone and iPad **Cohere Nano** once downloaded) instead.

**On-device dictation with Apple** captures microphone audio for Apple's on-device Speech or Dictation transcriber, and the transcript stays local until you submit the prompt, which follows the normal server and provider flow. Apple can manage installation of the speech assets, and Apple's terms apply to those system services.

**On-device dictation with Cohere Nano** (iPhone and iPad) needs a model that you choose to download: **Download** on its row under **Settings → Voice & Dictation → On-Device Model** fetches Cohere Transcribe 2 Nano, a 916 MB download, from Cohere Labs' repository on Hugging Face (`huggingface.co/CohereLabs/cohere-transcribe-2.0-nano`) at one fixed revision. The download holds model weights under the Apache License 2.0 and their JSON configuration and tokenizer files, and no code: the app runs the model with code built into the app. The app checks each file against its expected hash before using it, converts the weights once for this device into an 8-bit model of about 548 MB, and keeps that model in its own storage, excluded from device backups, until you tap **Delete Model**. Hugging Face, and any download host it redirects to, receives the requests as it would any web request, with this device's IP address and the standard request headers iOS adds, and receives no account, token, audio, or text.

While you dictate with Cohere Nano, the audio and transcript stay on this device until you submit the prompt, as with Apple's on-device dictation. A take Cohere Nano cannot run goes to Apple's on-device transcriber, also on this device. With **Send Diagnostics** on, the app reports to your paired server the model's download, preparation, load, unload, and delete steps, why a take went to Apple's transcriber, and each take's timing, memory use, and device heat, never audio or transcript text.

**Server dictation** streams 16 kHz, 16-bit mono PCM audio from the iPhone to the paired server, which sends it to the configured speech-to-text backend and returns incremental and final transcripts. `asr.provider: xai` sends audio to `asr.sttEndpoint` if set, otherwise `https://api.x.ai`. `asr.provider: http` sends it to the Yuwp-compatible `asr.sttEndpoint`. `asr.provider: openai` sends each paused segment to the Pi model provider named by `asr.modelProvider` (for example OpenRouter) using that provider's key and base URL, or, without one, to the OpenAI-compatible `asr.sttEndpoint`. With no provider, an `api.x.ai` endpoint uses xAI and any other endpoint uses the HTTP/Yuwp path. With neither a provider nor an endpoint, or with an unknown provider, server dictation stays off and no audio is sent. The endpoint and model provider host can be local to the server or remote ([Server configuration](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/server-admin.md#voice)). The Oppi server does not persist dictation audio locally. The backend can receive the audio and transcript and controls its own retention. For a remote endpoint, the operator is responsible for transport security, credentials, processing, and retention.

**Voice replies** are generated by the paired server and its configured extensions or providers, and the audio can stream to the app or be stored as a session attachment. **Read aloud** sends the text of the reply you choose, without code blocks or URLs, from the server to the text-to-speech service in its `tts` config: a Yuwp server, xAI, or an OpenAI-compatible host named by `tts.modelProvider` (using that Pi model provider's key and base URL) or `tts.endpoint`; the audio streams to the app and is not stored.

### Your own dictation server

You can enter, scan, or paste the address and key of a transcription server under **Settings → Voice & Dictation → Dictation Server**. It can run on your own computer or be a company's service, such as OpenAI's. It needs no paired server. Saving it makes it your dictation engine.

**What it gets.** While you dictate with it, the app streams the microphone audio (16-bit mono PCM at 16 or 24 kHz) straight to that address and gets the text back. The names and terms in your **Words** list go along, so that the server can spell them. The app does not send the Dictation Dictionary of a paired server. On a weak connection, or when live text was lost, the app sends the missing phrases or the whole take to the same address as a compressed recording. If the server cannot do it, this device transcribes the audio with the on-device model or Apple's transcriber.

**Who runs it.** Whoever runs that server receives the audio, your Words, and the text, and decides how long to keep them. For a company's service, that company's terms and privacy policy apply. The connection is encrypted with HTTPS, and the app follows no redirect to another address.

**Checking the server.** The app asks the address whether it works when you save it, open its page, or change its settings. While it is your dictation engine, the app also asks when Oppi opens, when the network changes, and when a take could not use it. A check sends your key, reads the list of models, and opens a session without audio. Your Words are part of it only after you allowed this server.

**What stays on this device.** The key is in this device's Keychain. It is not synced or backed up, and goes only to that server. The address, the model names you enter, and your Words are app preferences, which device backups include. With **Send Diagnostics** on, the app can report the model's name and the timing of a take to your paired server, never the address, the key, the audio, or the text.

**Remove Dictation Server** deletes the address, the key, and your permission from this device. It does not delete what the server already received.

### Live Voice

Live Voice is an experiment, off until you turn on **Settings → Experiments → Live Voice**. During a call, the app streams 16 kHz microphone audio to the paired server until the call ends. The server's `asr.liveVoiceBackend` decides where it goes:

- `yuwp` (the default): the server sends the audio to `asr.sttEndpoint` for transcription (or, when Speech to Text uses another service and `asr.liveVoiceBackend` is set to `yuwp`, to a Yuwp on the server's own machine at `http://localhost:7936`), with the Dictation Dictionary phrases for the call's workspace and the global list as vocabulary hints. With a `tts` config, the text-to-speech service read aloud uses speaks the opening of each agent reply while it is written, the agent's spoken heads-ups, and a failed run's error.
- `grok-voice`: the server sends the audio to xAI (`wss://api.x.ai/v1/realtime`) with the server's xAI sign-in or API key. xAI transcribes it, decides which of your words to pass to the agent, and receives the text of everything the agent says aloud. xAI's privacy policy and retention apply.
- `fish-realtime`: the server sends the audio to Yuwp's Fish Realtime socket at `asr.fishRealtimeEndpoint` (by default `ws://127.0.0.1:7939/v1/realtime`, on the server's own machine) without a credential. That server transcribes it, decides which of your words to pass to the agent, and receives the text of everything the agent says aloud. For the call's live captions, it also passes your turns to Yuwp's dictation server on the same machine.
- `openrouter`: the server cuts the audio into utterances at each pause and sends each one to OpenRouter (`https://openrouter.ai/api/v1/audio/transcriptions`, the Speech to Text model when Speech to Text uses OpenRouter, else `openai/whisper-large-v3-turbo`) with the server's OpenRouter API key, and sends the text it speaks to OpenRouter's speech endpoint (the Read Aloud model and voice when Read Aloud uses OpenRouter, else `microsoft/mai-voice-2.1-flash`). OpenRouter routes them to an upstream provider (for example Groq, DeepInfra, or Azure). The privacy policies and retention of OpenRouter and that provider apply. Dictation Dictionary phrases are not sent.

The call runs inside Oppi, not as a system phone call: nothing about the session goes to the system's call screen, the Lock Screen, the Phone app's Recents, a paired Apple Watch, or CarPlay. While the call uses the microphone, iOS shows its usual microphone indicator.

What you ask during a call becomes a message in the session, like a typed prompt, and follows the same model-provider flow. The server does not store call audio. It keeps a record of each call in `voice-calls.json` (your requests and the agent's progress and replies) so a call can continue after a server restart. A call's record is deleted 24 to 25 hours after the call ends (checked hourly), or as soon as you delete its session. A dropped call that is not rejoined ends 10 minutes later. If the server finds `voice-calls.json` corrupt, it keeps it as `voice-calls.json.corrupt-<time>` and does not delete it; remove it by hand.

## Push notifications

Push is off by default. It works only when you turn on **Push Notifications** for a paired server in Server Settings (Notifications section). The first time a session on a server finishes or needs your answer, All Sessions also shows a card, "Get notified when an agent needs you", with **Turn On Notifications** and **Not Now**. Turn On shows the same disclosure as Server Settings before anything is sent; Not Now hides the card for that server for good. The card shows only while the server offers push, this build can use it, and push is off. Its state (due, or closed) is kept on this device, per server, and nothing about it is sent anywhere. The server offers push through Oppi's relay unless its operator sets `push.mode` to `off`, which hides that setting, and builds without push support do not show it. Before turning on, the app shows what the relay can see.

**How content is protected.** Turning push on creates two encryption keys for that server: a post-quantum X-Wing key (ML-KEM-768 combined with X25519) and a classical X25519 key. The private keys stay in this device's Keychain (readable after first unlock so alerts open while locked) and never sync or move. The device sends only the public keys to your server, signed with its pairing key. Your server encrypts each alert (title, session name, and a short message: the question or approval a session waits on, the agent's words from the `notify` tool, the stream a session started, or fixed text) to the X-Wing key, which is designed so that someone who records the alert cannot read it later with a quantum computer, and signs it with its identity key. A server older than this release, a server on Node older than 24.7, or a push relay that cannot yet carry the larger post-quantum alerts gets the classical X25519 encryption instead; alerts sent that way could be read by someone who recorded them and later has a quantum computer. A Notification Service Extension on your device checks the signature, decrypts the alert, and rejects old or repeated ones. While App Lock is on, or a server, workspace, or session lock covers the session, it shows the alert type without the session name, question, or agent's words. Anything it cannot verify shows only "Oppi: You have a new notification." When registering, the device tells your server which alert types it can open, and the server sends no others.

What this does not cover: someone who holds the relay's Apple key or controls its hosting account can send a notification with any text that never reaches the extension, so it shows as sent. Tapping an Oppi notification only opens the session it names, and session notifications have no actions, so a forged one can mislead you but cannot act for you. A new-device pairing request has Approve and Deny buttons, both needing the device unlocked. Approve only opens Oppi, where you approve the request your server lists. Deny acts only on an alert the extension verified, so Deny on a forged alert does nothing.

**The push relay.** Apple delivers pushes only from the developer team that signs the app, so a relay holds that team's Apple key and forwards your server's encrypted alerts to Apple. Your server names the relay. Oppi's relay is `push.oppi.chaosdonkey.dev`, operated by Oppi's developer (see [Contact and reporting](#contact-and-reporting)), and it is the relay for App Store and TestFlight builds because it holds the signing team's Apple key. It runs on Cloudflare Workers with Cloudflare's request logging off. Cloudflare runs the relay's HTTPS endpoint, so it handles everything below in transit along with the relay's stored data, and Cloudflare's privacy policy applies. The in-app disclosure describes this relay. The relay code is in the Oppi repository (`relay/`), and its protocol and threat model are in `protocol/push/spec.md`.

The relay receives and can see:

- your device's Apple push token and whether it is a development or production build;
- whether your device passed Apple's App Attest check, and its App Attest public key;
- your server's IP address when it sends an alert, the time of each alert, and its fixed size;
- your device's IP address when it talks to the relay: registering, turning push on for a server, and syncing a card;
- an opaque per-device collapse ID, so a newer alert for the same session can replace an older one;
- with Live Activities on (below), the card's counts, when its timer started, and the time of each card update; the waiting session's name and question reach it only encrypted.

The relay stores the push token, environment, App Attest public key and counter, hashes of its access secrets, the send permissions you created (one per server), the current day's and minute's alert counts for its per-device limits, and which registration is current for your push token. With Live Activities on, it also stores the Live Activity tokens Apple issues for this device, a random name for each server's card and which send permission may update it, when each card's token arrived, which cards you dismissed, and daily and per-minute Live Activity counts. App Store and TestFlight builds turn push on only on devices that pass App Attest. The relay does not store alerts, card counts, IP addresses, or request logs, keeps no analytics, and cannot decrypt alerts: it has no key and no decryption code. Cloudflare, which runs the relay's HTTPS endpoint, does keep its own HTTP analytics for the hostname — client address, method, path, and time — for as long as that product retains them, so your device's address reaches Cloudflare even though the relay stores none.

It deletes a registration when Apple reports the token invalid, after 30 days with no push, or when your device asks. Two kinds of older registration can stay longer: one made before the relay deleted idle registrations has no deletion date until its next push, and then goes 30 days after its last push; one that already had a deletion date when the limit dropped from 90 to 30 days is deleted on that date or 30 days after its last push, whichever is later. Turning push off for a server, or removing the server, deletes that server's send permission, and when no other server on your device still has push on through that relay, your device asks the relay to delete the whole registration. A registration the relay could not be reached to delete stays until 30 days pass without a push, Apple reports the token invalid, or the device registers again.

**Apple.** Apple Push Notification service sees the same push token, environment, timing, size, and collapse ID, the alert's expiry, and the relay's IP address (not your server's), and delivers the encrypted alert to your device. Your device gets its push token from Apple. On devices that support App Attest, turning push on also asks Apple's App Attest service to attest a key, so Apple learns that this Oppi install uses push. Apple's privacy policy applies.

**Live Activities.** Off by default, and an experiment: the **Live Activities** switch for each server (Server Settings, Notifications section) shows only while **Settings → Experiments → Live Activity** is on. With the experiment off, no card shows, the app tells each server and the relay that this device shows none, and each server's switch keeps its setting for when the experiment is turned on again. With **Live Activities** on for a server, the Lock Screen and Dynamic Island show one card for that server: how many agent threads (an agent together with the subagents it started) are working, how many need you, and how many finished, a timer, and the name and question of the session that has waited longest. App Lock and scoped locks hide that name and question on the card as they do in notifications. While Oppi runs, the app updates the card on the device. If push is also on for that server, your server keeps the card current while Oppi is closed by sending the counts and the time the timer started to the relay, which passes them to Apple in a fixed format. These are not encrypted, so the relay, Cloudflare, and Apple can see them and when they change. The waiting session's name and question travel encrypted to a key only your device holds, like an alert; the relay and Apple cannot read them. Starting a card this way shows Apple's required alert, "Oppi: Agents are working." Without push, nothing about the card leaves your device. Turning Live Activities on while push is on, or push on while Live Activities is on, first shows a disclosure of what the counts reveal. The app tells the relay which servers may update a card, and the relay refuses every other server. Dismissing a card keeps it away until that server's work is over, even if Oppi is closed or restarted, and the server sends nothing more for it until you next open Oppi. Turning Live Activities off for a server ends its card and takes that server off the relay's list; if the relay cannot be reached, the app keeps trying, including each time it opens.

**Turning it off.** Turning push off for a server, or revoking this device on the server, deletes this device's push registration on that server and asks the relay to delete the send permission. Removing the server from the app also asks the relay to delete the send permission. The server deletes the registration when it ends this device's sign-in or, if it could not be reached, the next time it tries to push and the relay refuses it. When that server was the last one with push on through the relay, your device asks the relay to delete this device's relay registration instead, which takes the send permission with it. Your device deletes the server's push keys when you turn push off or remove the server.

## Calendar

Calendar in Schedules (called **Calendar Events** in version 1.2.1) is an experiment, off until you turn it on in **Settings → Experiments**. Oppi asks for calendar access when you turn it on. With access, the Schedules calendar reads the events of the calendars you choose under **Calendars** (all of them by default) each time it draws a day, week, or month, and shows them beside your runs. Oppi does not copy, store, or sync events, and it never sends them to your server or anyone else just to show them. It reads only; it never adds, changes, or deletes an event.

An event's details leave the device in one case: you touch and hold the event, choose **Schedule Agent…**, and save the schedule. The new schedule's prompt holds the event's title, time, location, calendar name, and notes (cut to 4,000 characters), which you can edit before you save. Saving sends the prompt to your server, which stores it with the schedule. When the schedule runs, the server sends the prompt to its model provider, after the same [AI sharing consent](#ai-sharing-consent) as any other prompt. Deleting the schedule deletes its prompt from the server, not what a run already sent.

Turn the experiment off to stop reading, or remove Oppi's calendar access in iOS Settings → Apps → Oppi → Calendars.

[Phone tools](phone-tools.md) are a separate switch that is off by default: **MCP Servers → Phone**. They let an agent list your calendars, read events, and add an event. Every call asks you on the device first, naming who asks and what will be read or added, unless you chose **Always Allow** for that tool. iOS asks for calendar access the first time you allow one. What an allowed call reads goes to the server whose session asked, and to that session's model provider. On Pi Roam, agents can ask only after you also turn this on there. Your **Always Allow** choices, and a record for 30 days that keeps an event from being added twice, stay on the device. Take a choice back on the same page.

## Tailscale

Oppi's Tailscale connection is off until you choose **Connect to Tailscale** (in **Settings → Tailscale** or **Set Up a Computer**) and sign in. Oppi then runs its own Tailscale node in the app, named `oppi-ios`, which joins your tailnet as a separate device. Like any Tailscale device, it registers with the tailnet's control server: its node keys, its name, its operating system, and the network addresses at which peers can reach it. That server is Tailscale's coordination server unless you set **Settings → Tailscale → Control Server** to one you choose, such as Headscale.

- With Tailscale, Tailscale's privacy policy and your Tailscale account settings apply.
- With your own control server, its operator receives what Tailscale would, and Tailscale's privacy policy does not cover it. If this device cannot look up that server's name, or cannot connect to the addresses it got, the node can ask Tailscale's public relay servers to look the name up, so Tailscale sees the name and this device's IP address. A control server address that is an IP address is never looked up.

Traffic to your other devices is encrypted end to end, and the relays your control server lists can carry it when there is no direct path. The node does not upload logs to Tailscale. Its keys and sign-in state stay in the app's container and are excluded from device backups; changing the control server deletes them, which signs the node out. **Disconnect** in **Settings → Tailscale** stops the node; to delete its registration, remove the device from your tailnet in your control server's admin console or CLI.

## WireGuard

In-app WireGuard on iPhone and iPad is off until you add a configuration in **Settings → WireGuard** and bind a server to it (or choose to pair a server through it).

- **What stays on this device:** each configuration—including its private key and any preshared key—is stored in this device's Keychain (`WhenUnlockedThisDeviceOnly`). It is never backed up, never synced to iCloud Keychain or other devices, and never sent to Oppi's developer. Deleting a configuration removes it from the Keychain and unbinds servers that used it, which then connect directly.
- **What is sent:** traffic for servers bound to a configuration travels encrypted to the WireGuard peer you configured, and your peer's operator can see the metadata any WireGuard endpoint sees (your device's IP address, handshake timing, and encrypted packet sizes). If the peer `Endpoint` is a hostname rather than an IP address, Oppi resolves that hostname once using this device's normal DNS when the tunnel starts; IP-literal endpoints trigger no DNS lookup.

## Terminal

Terminal connects from this device directly to an SSH host you add, not through the Oppi server. A host on your tailnet (a `*.ts.net` name, or a name under your own control server's MagicDNS domain) connects through Oppi's Tailscale node while it runs, and your tailnet's relays may carry the encrypted traffic; other hosts use your current network. Nothing connects until you add a host and tap Connect. Oppi shows the host's key fingerprint first and sends no credentials until you trust it. Everything you type, paste, or dictate into a terminal goes to that host, and its programs decide what to do with it.

A pasted image or file attached from the terminal is saved on the host in a private owner-only folder (`oppi-ssh-<uid>`) under its `$TMPDIR` (or `/tmp` without one), and its path is typed into the shell. Oppi does not delete it; it stays until the host's temporary-folder cleanup removes it. A program on the host can copy text to this device's clipboard while you view its terminal. That copy stays on this device (it does not reach Universal Clipboard), and a host can never read your clipboard or a file on this device. Terminal notifications appear only as cards inside Oppi. If the SSH host is also a server you paired, opening a path from the terminal reads that file through the paired server, not over SSH.

Saved hosts (address, port, user name, sign-in method, Run on Connect command) are stored in this device's preferences. Saved passwords, sudo passwords, and trusted host keys are stored in this device's private Keychain, never synced, and never placed in preferences or logs. Reading a saved password needs Face ID, Touch ID, or your passcode, and Oppi remembers a sign-in approval for 5 minutes; unlocking Oppi with App Lock counts as one. **Fill Password**, which types a saved password at a terminal password prompt, asks every time, names the host, types only into the prompt you confirmed, and never presses Return. Deleting a host deletes its saved passwords. See [Terminal](terminal.md#credentials-and-host-trust).

## Live streams

Live Streams, on an Oppi server, is off until the server's owner turns it on. With it on, programs on the server's Mac can publish video and audio to the server on that Mac only (`127.0.0.1`), and a paired device shows a stream only while it is on screen or in Picture in Picture, over the server's encrypted connection. The server keeps a stream's frames since its last keyframe in memory (at most 8 MB) so a new viewer can start at once; neither the server nor the device writes the video or audio to disk, and Oppi sends none of it to a model provider or to diagnostics. Diagnostics count only how playback and publishing went (timings, frame and byte counts, the codec, and why a stream ended or was refused), never a stream's name, key, or pictures. A stream shows whatever the program publishing it captures, such as the Simulator or the screen. See [Live streams](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/live-streams.md).

## Render previews

When an agent or a shell on a paired server runs `oppi render`, the server can ask one connected Oppi app to draw that Markdown document. The app draws it off screen without asking and nothing shows on the device. It loads the document's data sources and files as it would on screen, and sends the PNG pages and a per-block report back to that server only. The command saves the pages where it was told (a private temporary folder by default); the server deletes its own copy a minute after the request ends. An app with App Lock locked never draws, nor does an iPhone or iPad app that is not in front. Turn this off on a device with **Settings → Privacy & Security → Draw Previews for Agents**; the server then tells the agent it is turned off there.

## Network metadata

After pairing, Oppi uses authenticated HTTPS/WSS. Automatic routing evaluates verified LAN HTTPS and paired HTTPS, and Tailscale HTTPS is supported. The local CLI stays on an owner-only Unix socket. The network path, DNS resolver, and any TLS terminator you configure can observe ordinary connection metadata: IP addresses, hostnames, SNI, timing, duration, and approximate traffic volume. See [SECURITY.md](../SECURITY.md) and [Onboarding](onboarding.md).

## Optional diagnostics

Public release builds upload no Oppi diagnostics until you enable **Settings → Privacy & Security → Send Diagnostics**. They go to the server selected in the app, which is your own: an Oppi server, or a [Pi Roam](#pi-roam) whose Oppi plugin takes them. No external crash-reporting service is linked in public iOS builds.

Diagnostics can include bounded MetricKit summaries, crash, hang, CPU, disk, and app-launch information, app and OS/build details, the device's hardware model identifier (for example `iPhone17,1`), resource samples, connection and lifecycle outcomes, how long charts, embedded files, and live streams took to load and why one failed, which of a fixed list of features (such as the session outline, Vim mode, or the markup canvas) you opened and when, low-cardinality session, workspace, and app-instance identifiers, and redacted client logs. They exclude prompt text, assistant output, tool arguments, command output, dictation transcript text, tokens, tickets, secrets, and credentials.

**The app's log** can name folders of your projects, computers, and IP addresses, for example when a folder doesn't open, and what an error said.

On an Oppi server:

| Diagnostic data | Default retention | Operator override |
| --- | ---: | --- |
| MetricKit payloads | 14 days | `OPPI_METRICKIT_RETENTION_DAYS` |
| App events (timings, counts, and resource samples from the app) | 14 days | `OPPI_CHAT_METRICS_RETENTION_DAYS` |
| Client logs | 14 days | `OPPI_CHAT_METRICS_RETENTION_DAYS` |
| Server events (operations and resource samples) | 30 days | `OPPI_SERVER_METRICS_RETENTION_DAYS` |

The server operator can change these values, stop accepting uploads through telemetry mode, delete diagnostic files, or retain backups. Development and internal builds can have different defaults; the public-build opt-in is the App Store behavior.

## Choices and consent

You control whether to:

- Pair a server and keep or remove its device credential.
- Choose on-device (Apple or Cohere) or server dictation, and download or delete the Cohere model.
- Set up a dictation server of your own and remove it.
- Allow, or withdraw, sending your content to each model provider and speech or voice service, per server.
- Select, send, or cancel a prompt attachment.
- Connect or disconnect a model-provider credential on the paired server.
- Allow a single HTML page the internet.
- Allow, or withdraw, the views of an MCP server and the websites they may reach.
- Let agents ask for your calendar, and approve each request.
- Enable or disable public-build diagnostics upload.
- Let this device draw render previews for agents, or not.
- Turn push notifications on or off for each paired server.
- Delete sessions and clear the local timeline cache.
- Configure or disable speech-to-text, text-to-speech, and model providers on the server.

Turning off diagnostics stops new uploads and clears the client-side upload queues, but cannot recall diagnostics the paired server already received. Changing dictation or provider settings does not delete content already sent to an earlier backend.

## Contact and reporting

Oppi is developed by Da Chen, who also operates the push relay and is responsible for the data it holds. Oppi has no hosted account or central data-request system. For data held by a paired server, contact the person who operates that server or use its local filesystem and provider controls.

For product support, privacy questions, and deletion help, email [duh@chaosdonkey.dev](mailto:duh@chaosdonkey.dev) or use the [Oppi Support page](support.md). For security reports, read [SECURITY.md](../SECURITY.md) and send sensitive details by email, not through a public issue.

## Changes to this policy

This page is versioned with the repository. Current code, server configuration, provider, network, and platform behavior control the facts described here. When those boundaries change, this page must be reviewed with the release.
