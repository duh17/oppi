# Using Oppi with Pi Roam

What you can do in the app once your phone is paired with your Pi Roam, in the order you meet it. Not paired yet? [Set it up](pi-roam.md#set-it-up) first. Everything here happens on your own computer: the app shows it and tells it what to do.

![The sidebar with projects inside projects, and a project's page](demo/projects.webp)

## Projects

The sidebar shows Global and your projects as Pi Roam has them, with projects inside projects. Tap one for its page: its documents and boards, its sessions with the newest first, and the projects inside it. **New Project** makes one in a folder you choose.

Further down, **Session defaults** says which model, thinking level and folder new chats start with, and you can change them. **Settings**, the last row, shows what else the agents there get, and who has access. It is there to read: change it in Pi Roam.

## Chats

Open a chat to follow it live: the answer as it is written, each command, each changed file. Write a message to begin. While the agent works, your message steers it or waits for the end of its turn, and **Stop** ends the turn. **+** beside the message attaches photos and files, `@` names a file, `/` offers your prompts and the skills the agent can use.

Before your words first go to a model provider, the app names it and asks. **Outline** behind the **+** beside the chat's name lists all that happened in a chat and leads to any of it. On an iPhone Duo's outer display, wherever its bar stands at the side, and in a split pane there is no **+** beside the name: look behind **…** instead. Pictures, charts, tables and [pages an agent makes](viewers.md#html-pages) show in the chat.

![A chat with a chart, the Inbox, and a question with pictures](demo/chat-inbox.webp)

## Inbox

**Inbox** in the sidebar holds what waits for you: questions, approvals, failed sessions. Tap an answer to give it, and take it back within 5 seconds. A longer question opens on a page of its own. When an agent asks to make something, or to be Admin for an hour, the app shows all that a yes does and asks for Face ID or your passcode.

The number beside **Inbox** says how many of these wait, failed sessions too. What an agent asks also stands in its chat: a question as its card, an approval as a card with **Review Request**, which afterwards says what became of it. What a plugin asks for no chat stands in the Inbox alone. While you are in another chat, a banner tells you of a new request, for one chat or project at most once a minute.

To hear of it while the app is closed, turn on [alerts](notifications.md#on-pi-roam). They are off at first.

## Files and Changes

**Files**, behind the **+** beside a chat's name or as the folder button of a project's page, shows the folder on your computer. Text files can be changed. If a file changed there meanwhile, you see both versions and choose. A file an agent names in backticks opens with a tap.

**Changes** in the same menu shows the changed files, the commits and each diff. Select words in a line and choose **Comment**. Under **All changes** and in a commit, these comments are the ones of Pi Roam's Changes pane, and **Send** gives them to the agent. Committing stays with the agent or your computer.

![A diff with a comment, the schedules, and saved agents](demo/git-schedules.webp)

## Schedules

With the plugin [Schedules](pi-roam.md#schedules), **Schedules** in the sidebar shows what runs when, as a list or a calendar, and what came of each run. **Run Now** starts one at once. When a run fails, the Inbox asks whether to run it again. An agent can propose a schedule; nothing changes before your yes.

## Agents

With the plugin [Agents](pi-roam.md#saved-agents), **Agents** lists the ones you may start, each with its own role, model and tools. Start one from its page or from the Agent button of a new chat. An Admin makes one with **+** and changes their own with **Edit**.

A chat whose agent gave work to others says how many are at work. The pill **Subagents** above the message field lists them and opens each one's chat.

## Canvas

**Canvas** behind the message's **+** in a chat opens a board that you and your agent share. Draw with Apple Pencil or a finger; what the agent draws shows at once. It is the same board as in Pi Roam. [How it works](pi-roam.md#canvas).

![The canvas on an iPad mini](demo/canvas.webp)

**Send to Chat**, in the menu of a board or a document, puts it into your next message.

## Pins

Hold a chat to pin it, or choose **Pin** on the page of a document or a board. Pinned chats are pinned in Pi Roam too. Pinned things are the app's own and don't show there.

## Locks

Hold a project in the sidebar and choose **Lock**, or do it in the menu under its page's title: it then opens only with Face ID or your passcode, with everything inside it. A single chat locks the same way, and **Settings → Privacy & Security → App Lock** covers the whole app. **Lock Private Projects**, in the app's settings of this Pi, locks each project that is Private in Pi Roam. Locks hold on this device alone.

## Search and archive

Search in the session list finds a chat by its name, then by what was said, archived chats last. An archived chat opens to read. **Restore**, in the **Archive** at the end of its project's page, brings it back. **Delete** in the app archives a chat; delete for good in Pi Roam.

## When something doesn't work

[Support](support.md#common-problems) has the first steps. What the app can't do on Pi Roam yet is [listed](pi-roam.md#what-oppi-on-pi-roam-doesnt-have-yet), and the plugin's [reference](../pi-extensions/oppi-roam/docs/reference.md) has the limits of each part.
