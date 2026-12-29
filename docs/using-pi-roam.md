# Using Oppi with Pi Roam

What Oppi adds on your phone and iPad once it's [paired](pi-roam.md#set-it-up). Everything happens on your own computer; the app shows it and tells it what to do.

![The projects in Pi Roam's page on a Mac, and a project's page on the iPhone](demo/projects-on-both.webp)

## Projects and chats

The sidebar shows Global and your projects. A project's page has its documents, boards, sessions and the projects inside it. **New Project** makes one in a folder you choose. **Session defaults** sets the model, thinking level and folder for new chats. **Settings** shows what agents there get and who has access (read-only).

In a chat, write to start. While the agent works, your message steers it or waits for the end of its turn, and **Stop** ends the turn. A question opens on the message field; **Decline** refuses it. Tap a tool row to see its command, output or diff; double-tap for full screen. **Settings → Chat → Style** picks **Full** (every step) or **Chat** (bubbles, steps folded).

**+** beside the message attaches **Photo Library**, **Camera**, **Scan Object** (a 3D model, on devices with LiDAR) or **Choose File**. `@` names a file; `/` offers prompts and skills. Before your words first go to a model provider, the app names it and asks.

**+** beside the chat's name opens Files, Changes, Outline, Session Info, plugin views and what the chat made as tabs (side by side [on iPad](panes.md)). **Edit Views…** reorders them. On an iPhone Duo's outer display, with the bar at the side, and in a split pane, look behind **…** instead.

In **Models**, **Edit** picks the models you want to see on that computer, for your iPhone and iPad alike. Search still finds the rest, and a provider you keep whole shows its new models.

Quick Session (⌘N, Control Center, the Action Button), Siri, Shortcuts and the share sheet start a chat without opening a project. Siri, Shortcuts and the share sheet send nothing to a provider you haven't allowed in the app yet.

![The same chat with a chart and a table in Pi Roam's page on a Mac and on the iPhone](demo/chat-on-both.webp)

## Inbox

**Inbox** holds what's waiting for you: questions, approvals, failed sessions. Tap an answer to send it; you can take it back for 5 seconds. When an agent asks to make something or to be Admin for an hour, the app shows everything a yes does and asks for Face ID or your passcode. To get notified while the app is closed, turn on [alerts](notifications.md).

![The same question with three pictures to choose from in Pi Roam's page on a Mac and on the iPhone](demo/question-on-both.webp)

## Files and Changes

**Files** shows the folder on your computer. You can edit text files; if a file also changed there, you choose between the versions. Tap a file an agent names in backticks to open it ([viewers](viewers.md)).

**Changes** shows changed files, commits and diffs. Select words in a line and choose **Comment**. Under **All changes** and in a commit, these are the comments in Pi Roam's Changes pane, and **Send** gives them to the agent. Committing stays with the agent or your computer. Comments on text you select in a chat, or in a widget, document or other page opened from it, go with your next message.

![The Inbox, a diff with a comment, and saved agents](demo/inbox-changes-agents.webp)

## Schedules and agents

With [Schedules](pi-roam.md#schedules), **Schedules** shows what runs when and what came of each run; **Run Now** starts one. With [Agents](pi-roam.md#saved-agents), **Agents** lists those you can start; an Admin makes them with **+**. If an agent gave work to others, the chat lists them in the **Subagents** pill.

![The same schedules in Pi Roam's page on a Mac and on the iPhone](demo/schedules-on-both.webp)

## Canvas

**Canvas** behind the message's **+** opens a board you and your agent share. Draw with Apple Pencil or a finger. **Send to Chat** in a board's or document's menu puts it in your next message. [How it works](pi-roam.md#canvas).

![The canvas on an iPad mini](demo/canvas.webp)

## Dictation

Tap the microphone beside the message. **Settings → Voice & Dictation** picks the engine:

- **On-device** (default), with **Apple** or, after a 916 MB download, **Cohere Nano** (more accurate, 14 languages, needs enough memory). Audio stays on the device.
- **Your own dictation server:** any server with OpenAI's transcription API, at an `https://` address. Enter **Address** and **Key** under **Dictation Server**, or scan `{"base_url": "https://…", "api_key": "…"}` as a QR code. The app asks before sending audio there; whoever runs it decides what it keeps. **Remove Dictation Server** deletes address and key from the device.

**Words** is a list of up to 100 names to expect. Your dictation server gets it with the audio. After the final pass, **Show** and **Undo** let you check or reverse what changed.

## Pins, locks, search

Hold a chat to pin it; it's pinned in Pi Roam too. Documents and boards can be pinned from their page, in the app only.

Hold a project or chat and choose **Lock** to require Face ID or your passcode. **Settings → Privacy & Security → App Lock** covers the whole app, and **Lock Private Projects** (in this Pi's settings) locks what's Private in Pi Roam. Locks apply to this device only and don't replace unpairing a lost phone.

Search finds chats by name, then by what was said, archived ones last. **Restore** in a project's **Archive** brings one back. **Delete** in the app archives a chat.

## Provider limits

If a plugin in your Pi Roam reports them, **Providers** and the model picker show what's left of each limit. The tick on a bar marks steady spend: fill past it means you're ahead of pace.

## When something doesn't work

[Support](support.md#common-problems) has the first steps, and the plugin's [reference](../pi-extensions/oppi-roam/docs/reference.md) lists the limits of each part.
