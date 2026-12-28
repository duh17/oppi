# Privacy Policy

_Last updated: 2026-12-28_

This policy covers the Oppi app 1.3.0 for iPhone and iPad and its part on your own computer: Oppi's plugins in [Pi Roam](#pi-roam), or an [Oppi server](#oppi-server). "Your computer" means either. If someone else runs that computer, they can read what it keeps and decide how long.

## In short

- **No accounts, ads, analytics or tracking.** Your chats and files go between your device, your computer and services you choose.
- **The developer** receives nothing from your chats. If you turn on push notifications, Oppi's relay gets your device's push token and passes on alerts it can't read.
- **AI providers** get what you send in a chat and what the agent reads or runs on your computer. Before you first send to one from the app, it names the provider and asks; without **Allow**, that isn't sent. Schedules, agents and some other cases don't ask: [what isn't asked about](#ai-sharing-consent)
- **Your voice** stays on the device when you dictate, unless you choose a server. Live Voice, off by default, sends it to your server and its voice service.
- **Your calendar** is not read until you turn that on, and leaves the device only if you schedule an agent for an event or allow an agent's request.
- **Websites** you open or allow see your IP address. HTML pages from agents otherwise reach only public code libraries.
- **Diagnostics** are off in the App Store version. If on, they go only to your own computer.
- **Removing** a computer deletes what the app kept for it, not what is there or at a provider.

Version 1.2.1 doesn't work with Pi Roam, asks by the provider's name without the host, doesn't ask for a switched model, read aloud, or a separate model for titles and suggestions, and doesn't ask again when the address changes. Its **Remove Server** doesn't end the sign-in on the server.

## What Oppi's developer receives

Only what the optional [push relay](#push-notifications) needs: your device's push token, App Attest key and Live Activity tokens. They serve to deliver and limit alerts, and aren't linked to your identity or used for tracking or ads.

The developer can't see your messages, files, voice or diagnostics. The app contains no analytics, advertising or crash-reporting service. Crash reports come through Apple, under its privacy policy, if you share them with app developers in iOS or use TestFlight.

What Pi and Pi Roam send themselves is in [Earendil's privacy policy](https://pi.dev/privacy).

## AI sharing consent

Your computer sends to the AI provider set up there, with the account there. The provider can get your messages, the conversation so far, files and photos you attach, things you send to a chat (such as boards), comments on diffs, and what the agent read or ran. Its terms decide what it does with them and for how long.

**The app asks first,** naming who gets your content and what is sent. **Not Now** sends nothing and keeps your draft. The app asks about:

- **The model provider**, with its host (the web address it is reached at) if your computer reports one: before messages, answers to an agent or extension, comments on a diff, branch summaries, switching a chat's model, **Run Now** and **Run again**. If the app can't tell the provider, it sends nothing.
- **Dictation through an Oppi server, read aloud, and Live Voice**, each on its own, with the speech service your server names. Live Voice also needs the chat's model provider allowed.
- **[Your own dictation server](#your-own-dictation-server)**, by its host.
- **Another model for chat titles and suggested replies**, if your Oppi server uses one. After **Not Now**, the chat's own provider makes them if it can.

Siri, Shortcuts and the share sheet can't ask, so they send nothing to a provider you haven't allowed.

**Allow covers** one provider, at the hosts you allowed, on one computer, until you withdraw it, also for summaries, titles and suggested replies. Your computer checks each message against the address it would use at that moment. If the host is new, it keeps and forwards nothing, and the app asks again. A new path or port asks only for voice services.

**A change of address can go unseen:**

- With an older Oppi server or plugin, or in a Pi Roam project where you may not start sessions, only the provider's name counts, until a host is reported; your **Allow** then takes it over.
- On a Pi Roam, an Azure or GitHub Copilot sign-in can lead to another address than its settings. A chat's first message, **Run Now** and **Run again** go by the settings (for Copilot's usual address, by the name alone), later messages by the real address, unless you allowed the provider by name alone.
- Another Pi Roam plugin's provider that doesn't give its sign-in, and a terminal session on an Oppi server, go by the settings.
- If providers you added to Pi Roam by address share a name and a host, they can swap what you allowed when one is added or removed.

**What is not asked about:**

- **What you didn't send from the app:** scheduled runs, agents, the command line, and chats they started.
- **Other models your computer uses:** subagents, agents that start others, fallback models, extensions that call a model, and a model that picks another for each request. In a terminal session, naming the chat sends your first message to the model set for that, also after **Not Now**.
- **Pi Roam's own pages** in the app, answers to a person or plugin, and a run such an answer starts for another maker's plugin, if that doesn't name its model.
- **Speech an Oppi server makes by itself:** voice messages from agents, and replies in a Live Voice call. If a call listens and speaks through different services, the question names only the first.
- **Changes after you send:** a new address while an answer runs or a message waits, and a model switched by an agent, extension, terminal, the command line, an older app or another device. The new model also gets the rest of that answer and waiting messages. An Oppi server doesn't check again a message it held during a restart; a Classic session whose model is gone can go on with another provider.

**Your answers** are kept on this device, for each computer, and go along with each message for the check. An Oppi server keeps them with it, not in sessions you share; Pi Roam doesn't keep them.

**To withdraw one,** open **Settings → Privacy & Security → AI Services**. The app then asks again; the service keeps what it has. Removing a computer removes its answers.

## Pi Roam

**On your computer,** Pi Roam keeps your projects, chats, attached files, comments on diffs and provider sign-ins, also a key you enter in the app, which Oppi's plugins neither store nor log. The plugins keep:

- your devices' names and public keys, their alert registrations and settings, and which alerts were sent, in a folder only your user account opens
- settings and project icons
- schedules with their prompts, runs and each run's last words
- saved agents with their instructions and pictures, and who started them. Admins can read the instructions; others see name and purpose.

This stays when you [remove a plugin](pi-roam.md#remove).

**Files.** The app reads files in a chat's folder and its project's, those a project's **Settings** list, and those beside a listed skill. Elsewhere it reads a file only when you open it, or a document or view shows it: any file if you have **Use** on that computer in Pi Roam, otherwise one that a message names in backticks. The plugin checks whether paths in messages exist, and refuses files it recognizes as credentials. This doesn't stop someone who has your phone's sign-in.

**Who gets in.** Only the person this Pi Roam was set up for can pair a device, and it can do what they can. People you share a project with see it as Pi Roam shows it, with what you wrote in the app, but comments on a diff only once sent.

**Pi Roam's own pages** open in the app for items it can't show itself, such as a board. They are on by default and signed in as you: whoever holds your unlocked phone can approve there what the app asks Face ID for. `"pages": false` in `oppi.mobile.json` turns them off. A page never gets the app's credentials and leaves nothing on the device. HTML widgets in it can contact any website.

**Deleting and unpairing.** **Delete** in the app only archives a chat; delete it for good in Pi Roam. **Remove Server** deletes what the device kept and ends its sign-in. If your computer doesn't confirm that, the app says so: press **Unpair** in Pi Roam's **Settings → Oppi**, also for a lost phone. After 30 days unused, a device must pair again.

## Oppi server

The server keeps settings, sign-ins, sessions, saved agents, schedules, a search index, uploads, media and diagnostics in `~/.config/oppi/` or a folder you choose. Pi's session files and your workspace, with attachments, are elsewhere. With a state store (`OPPI_STATE_STORE_URL`), durable chats and a copy of the server's state go there.

The server asks npm for updates. When the app shows your providers, it asks them for what is left of your limits, and addresses you added for their models. Sharing a session publishes a copy as a secret gist with your GitHub account: anyone with the link can read it.

**Live streams**, off by default, show video and audio from programs on the server's Mac, only on your paired devices. Nothing is written to disk.

**Draw Previews for Agents** (on by default, **Settings → Privacy & Security**) lets the open, unlocked app draw a Markdown page for an agent, unasked and unseen. The pictures go only to that server.

### Session and workspace deletion

Deleting a session removes its record, search entry, Pi session files, media, attachment copies and Live Voice records from the server. These stay:

- changes to your files, backups, and what providers have
- a durable session's conversation, until its subagents and forks are deleted too
- an attachment's uploaded original, for 24 hours by default

Deleting a workspace removes its record, not the folder.

An **Incognito** session is left out of search and deleted when you leave its chat; its messages still go to the model provider. If the app closes first or can't reach the server, it stays in your list.

**Remove Server** works as on Pi Roam; `oppi devices revoke` ends a sign-in that remains.

## On your device

- **Keychain:** sign-ins, pairing, approval and push keys, terminal passwords, WireGuard configurations and your dictation server's key. They stay on this device and are never synced. The approval key needs Face ID, Touch ID or your passcode each time; your computer gets only its public half and, with alerts on, tells your other devices.
- **Caches,** not in device backups: copies of chats (by default for 30 days), lists, skills and file indexes.
- **Drafts:** unsent messages, and file edits until your computer confirms the save. An answer waiting for your **Allow** stays, without passwords, until Oppi opens a day later.
- **Preferences,** in device backups: settings, terminal hosts, your **Words** for dictation, a copy of an Oppi server's dictation phrases, and comment drafts.

Cached chats, drafts and shared files can't be read while the device is locked, unless already open.

**Photos and camera.** The app reads only what you pick, take or share, and sends it with your message; what you cancel is not sent. **Scan Object** sends only the 3D model; its photos stay on the device and are deleted.

**Locks** on the app, a server, project or session protect against someone holding your unlocked device. They exist only on this device and encrypt nothing further. Alerts then hide names and text, but Siri, Spotlight and Shortcuts can show names of agents and projects.

**Settings → Storage & About → Clear Local Cache** empties the caches. Neither that nor deleting the app changes your computer.

## Dictation and voice

**On-device**, the default, uses Apple's speech recognition or a model by Cohere: audio and text stay on the device until you send the message. The Cohere model is an optional download from Hugging Face, which sees your IP address, but no account, audio or text. **Delete Model** removes it.

**Server** sends the audio to your Oppi server, which doesn't store it, and on to the speech service set there: on your own computer, xAI, or another provider, whose terms apply. If you turn on **Send Selected Phrases to Server Dictation**, the server's dictation phrases can go along.

**Read aloud**, only with an Oppi server, sends a message's text, without code and links, to the server's text-to-speech service when you tap the speaker. Its sound isn't stored; voice messages from agents are.

### Your own dictation server

If you enter the address and key of a transcription server, the app sends your audio and **Words** straight to it over HTTPS. Whoever runs it, you or a company, decides what is kept; a company's terms apply.

The app checks the server when you set it up or open its page and, while you use it, when Oppi opens, the network changes or a dictation fails. That sends your key but no audio, and your Words only after you allowed the server. **Remove Dictation Server** deletes address, key and permission here, not what the server has.

### Live Voice

An experiment for Oppi servers, off by default. During a call, your voice goes to your server and on to the voice service its owner set:

- **Yuwp**, speech software that usually runs on the server's own computer, gets your audio and dictation phrases. It or the read-aloud service speaks the replies.
- **xAI's Grok Voice** or **OpenRouter** gets your audio and the text the agent says aloud, under its own terms. OpenRouter passes them on to other providers, whose terms apply too.

What you ask becomes messages in the session. The server stores no call audio. It keeps a record of requests and replies for up to 25 hours after the call, or until you delete the session. A damaged record stays until you delete it.

## Push notifications

Off until you turn them on for a computer, and on Pi Roam also there. The app first shows what the relay sees.

**What an alert holds.** The name of a session, a device or who asks, and a short text: the first line of a question or request, or an agent's words. On Pi Roam, notices from agents and the start of answers come only if you turn them on, and from a Private project an alert says only what kind of thing it is. On an Oppi server, it can name a live stream. A failure never includes the error.

**Who can read it.** Your computer encrypts each alert for one device, which alone has the key, and signs it. The relay, Cloudflare and Apple can't read it. If your computer or the relay lacks post-quantum encryption, recorded alerts could be read with a future quantum computer. An alert the device can't verify shows only "You have a new notification."

Whoever controls the relay could send you made-up notifications. A tap only opens Oppi and approves nothing.

**The push relay.** App Store and TestFlight builds use Oppi's relay, `push.oppi.chaosdonkey.dev`, run by Oppi's developer on Cloudflare ([code](https://github.com/duh17/oppi/tree/main/relay), [protocol](https://github.com/duh17/oppi/blob/main/protocol/push/spec.md)).

- **It stores** your device's push token and whether it is a test build, its App Attest key and counter, hashes of access secrets, a send permission for each computer, and alert counts for the day and minute.
- **It sees but doesn't store** the IP addresses of your device and computer, the size of each alert, and an ID that lets a newer alert replace an older one. It does keep when your device registered, about when the last alert or card update went out, and when a card started. It keeps no request logs or analytics.
- **Cloudflare** handles all this for the relay and keeps its own statistics (IP address, request path, time) for as long as it chooses, under its privacy policy.
- **Apple** sees the push token, the time, size and ID of each alert, and the relay's IP address. It confirms that this is Oppi, so it learns that you use push. Its privacy policy applies.

**How long.** The relay deletes your registration when your device asks, when Apple calls the token invalid, or after 30 days without a push. Some from earlier relay versions can stay 90 days; the oldest stay until a push comes, and 30 days more.

**Turning it off,** or removing the computer, deletes the device's keys and that computer's send permission; with the last one, the registration too. If the relay can't be reached, the 30 days apply.

**Live Activities** are an experiment for Oppi servers, off by default. A card shows how many agents work, need you or finished, a timer, and the session that waited longest. With push on, counts and timer pass the relay, Cloudflare and Apple **unencrypted**; the session's name and question are encrypted. The relay stores the card's tokens, a random name, whether you dismissed it, and how many updates came, not the counts shown. Without push, the card stays on the device. Turning it off ends the card and its permission at the relay.

## Calendar

**Calendar in Schedules** is an experiment, off by default. It shows events of the calendars you choose beside your schedules, and stores, changes and sends nothing. Only **Schedule Agent…** on an event sends its title, time, place, calendar name and notes to your computer, as a prompt you can edit first, and at each run to the model provider. Deleting the schedule deletes the prompt, not what a run already sent.

**[Phone tools](phone-tools.md)**, also off by default, let agents list calendars, read events and add one. The app asks each time, naming who wants what, unless you chose **Always Allow** for that tool: for all your Oppi servers, or for Pi Roam and local programs together. The answer goes to the session and its model provider, or to the local program that asked. On Pi Roam, turn them on there too. Your choices, and for 30 days a record of added events, are kept on the device, also in its backups.

To stop, turn these off or remove Oppi's access in iOS Settings.

## Web content

- **Web pages** you open in Oppi keep their cookies on this device, apart from Safari's. Each site's own policy applies; it gets nothing from Oppi. Provider sign-ins use Safari's cookies.
- **Pictures from websites** in a message load when you tap them, or by themselves with **Load Remote Images** on. A web page you pin loads its title and picture. The website sees your IP address and the link, where a tricked agent could hide data.
- **Maps** come from Apple, which learns the area shown. Oppi doesn't use your location.

### HTML pages

HTML pages from an agent or your files run in a sandbox without the app's data or sign-ins, and keep nothing. In a chat, they run as soon as you see them. A page can load files from its own folder, and code libraries from `unpkg.com`, `cdn.jsdelivr.net`, `esm.sh` and `cdnjs.cloudflare.com`. Those see your IP address and the library's address, in which a malicious page could hide a little data; the app sends nothing else. The libraries stay on the device.

**Allow Internet**, only for a page you open by itself, lets it reach any website until you close it, and send all it can read, such as the files in its folder. The app asks each time.

### Views of MCP servers

Tools of an MCP server can show a view, such as a map, in a Pi Roam chat once its owner turns that on.

- **Before you allow anything,** your computer asks the server for its tools when an agent calls one, and for the page when the view comes into sight: the server can tell when you look at the chat.
- **The app asks** before a view runs, naming the server, its address and every website the view may send to. A new website asks again.
- **The view gets** what the agent asked the tool, the answer, your language, time zone and the app's look. It can send these, and what you type in it, to the websites you allowed, which see your IP address. Without a question, it can also use its server's tools through your computer, if the server calls them read-only, but not in an archived chat or one you may only read.
- **It doesn't get** the chat, other views, the app's data and sign-ins, camera, microphone, location or your own network. Its text waits in the message field; links open only if you agree.
- **Your computer keeps** each call's arguments and result, for whoever may read the chat, and what the view saves, for you: until the chat is deleted, for 90 days at most. Turning views off doesn't delete them.

To withdraw, open **Settings → Privacy & Security → Views in Chats**. Servers and websites keep what they have.

## Connections

The app connects to your computer over encrypted HTTPS, at an address you set up. Your network, name server and any proxy still see addresses, times and amounts of data. The app looks for Oppi servers on your local network.

### Tailscale

If you sign in to Tailscale in the app, it joins your network as a device, `oppi-ios`. Tailscale gets its public keys, name, system and network addresses, under its privacy policy. Your own control server, such as Headscale, gets them instead if you set one. If it can't be reached, the app can ask Tailscale's public servers for its address; they then see its name and your IP address. Relays can carry your traffic but not read it. Tailscale gets no logs. Private keys stay on the device, outside backups. The app's Tailscale page asks your tailnet's computers whether they run Oppi. **Disconnect** stops it; to delete the device, use your control server's console.

### WireGuard

If you add a configuration, traffic for the servers you bind to it goes encrypted to your peer, whose operator sees your IP address, times and sizes. A peer's name is looked up with your normal DNS. Deleting the configuration unbinds its servers, which then connect directly.

### Terminal

[Terminal](terminal.md) connects straight from your device to a host you add, over SSH or with Rex over Tailscale. With **Find Rex on Your Tailnet**, the app asks your tailnet's computers whether they run Rex. It sends no SSH credentials before you trust the host's key. The host gets what you type, paste or dictate, and files you attach, in a private temporary folder that Oppi doesn't empty. It can write to your clipboard but not read it. Deleting a host deletes its [saved passwords](terminal.md#credentials-and-host-trust).

## Optional diagnostics

Off until you turn on **Settings → Privacy & Security → Send Diagnostics**. They go only to your own computer: timings, counts, features used, crash and performance reports, device model, app and system versions, IDs of sessions, projects and this app, and the app's log. They leave out messages, answers, tool arguments and output, dictated text and credentials. The log can name folders, computers, IP addresses and what an error said.

- **Pi Roam** keeps them for 14 days, at most 200 MB a day. Unpairing your last device deletes them, or delete `oppi.mobile/diagnostics` in Pi's data folder.
- **An Oppi server** keeps the app's for 14 days and, whatever the switch says, its own log for 14 and events for 30, unless its owner changes that.

Turning them off stops uploads and clears what waits, not what your computer has. Development and internal test builds start with them on.

## Children

Oppi isn't made for children, and its developer doesn't knowingly collect data about them.

## Contact and reporting

Oppi is developed by Da Chen, who also operates the push relay and is responsible for the data it holds. Oppi has no hosted account or central data-request system. For data held by a computer you paired, contact the person who operates it or use its local filesystem and provider controls.

For privacy questions, support or help with deletion, write to [duh@chaosdonkey.dev](mailto:duh@chaosdonkey.dev) or see [Support](support.md). Report security problems [by email](../SECURITY.md), never in a public issue.

## Changes to this policy

Earlier versions are in Oppi's repository.
