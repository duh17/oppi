# Changelog

## [0.61.0]

The first release on npm.

- Pair an iPhone or iPad with your Pi Roam and use it in the Oppi app: projects and chats, live, with search, files you can read and change, Git, the Inbox and the Archive. Sending needs app 1.3.0 or newer; an older one is told to update.
- Set it up on a page in Pi Roam's settings: it finds the address for your phone, shows the code to scan, and lists your devices.
- Or ask an agent: "Set up Oppi on my phone." It says what is missing and opens a card in the chat with the code to scan, which only you see.
- Each further device shows a code to compare and waits for your yes, on a paired phone or in Pi Roam. Once you answer, or cancel on the new device, the question goes everywhere.
- Alerts on your phone when a request waits for you, a session of yours fails, or one you wrote to answers. Each has its own switch. The first two are on once you turn on Push Notifications for this Pi in the app; answers are off until you turn them on. They read as an Oppi server's do: a failure's never says the error, and a request's shows its first line only.
- Agents can ask you questions with formatted answers, pictures and files to choose from. Off until you turn it on in Settings, Oppi.
- Approve an agent's request to make a thing, or to be Admin for an hour, on your phone, from the Inbox or from the chat that asks: you see all that a yes does, and Face ID or your passcode signs it. What the phone can't show whole waits for you on the computer.
- Agents can send you a short notice on your phone, such as when a nightly check finds something wrong. Off until you turn on Oppi Notices among a project's agent tools; at most five an hour from a chat and 30 a day, or more an hour in a project you name in `oppi.mobile.alerts.json`.
- Before your words go to an AI provider you have not allowed on that phone, the app asks.
- With your approval, agents can read your phone's calendars and add events. Off until you turn it on.
- Comments on the lines of a diff are the same in the app and in Pi Roam's Changes pane, with the agent's replies.
- A chat you pin in the app is pinned in Pi Roam too, and the other way round.
- Pin a document, a board or any other thing in the app, beside your pinned chats.
- "Write for the phone": in the chats you write to from the phone, agents know what the app can draw, such as pictures, charts and tables. Off until you turn it on in Settings, Oppi, where you read what they are told.
- Add a model provider from the app, or sign in to one again: in your phone's browser, by a code or with an API key. Your computer keeps the key.
- Views of MCP servers' tools (MCP Apps), such as a map, right in the chat in the app. For servers by address, without a sign-in. Off until you turn it on in Settings, Oppi; the app then asks before a server's views run.
- An icon for each project, in Pi Roam and in the app. Off until you turn it on in Settings, Oppi.
- "Open in Oppi…" in Pi Roam: a code to scan and a link that open a chat, a document or a board on your phone.
- A project's page ends with "Settings": all its agents get, each with whether it is on and which place sets it. Read instructions and skills, see the state of MCP servers, tools, models and plugins, and who has access.
- Tap a file or folder an agent names in backticks, such as `src/app.ts:12` or `docs/`: it opens as on Pi Roam's page. A file outside the project opens too: any, if you have Use on that computer, otherwise one that a message in the chat names.
- A thing without a native view can open as its own Pi Roam page in the app's look, with the app's menu and main button, in an app that draws it. On by default; off with `"pages": false` in `oppi.mobile.json`.
- "Canvas" behind the app's + in a chat: Pi Roam's own board, which your agent sees and draws on. Pen and finger are told apart and a resting hand draws nothing, the tools are large enough for a finger, and double-tap, squeeze or a tap with two fingers switch to the eraser and undo. It needs iOS or iPadOS 26.2 or newer, and is off with Pi Roam's own pages.
- A thing you send to a chat from the app goes to the agent as a mention in Pi Roam does: a board with its picture and items. In the chat it is a card that leads back to it.
- Other plugins can show their things in the app and give their messages a name, offer something behind the app's "+", add to a thing's page there, and say what is left of your model limits.
- A plugin can give the parts of its question: the Inbox then shows facts as rows, what stays the same quietly, and an agent's words folded in a card of their own.
- Other plugins can add pages of their own to the app: in the menu of each chat, as a pill there, in the sidebar, on a project's page and in the settings.
