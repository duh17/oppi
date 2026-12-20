# Phone tools

Phone tools let an agent use your iPhone's or iPad's calendar: list your calendars, read events, and add an event. You approve every call on the device, unless you chose **Always Allow** for that tool.

They come from the device's built-in MCP server `phone`, which two kinds of session reach the same way, from [code mode](mcp.md#exposure) scripts as `tools.mcp__phone__calendar_list` and so on:

- **This iPhone** sessions (Pi running in the app) reach it inside the app.
- **Durable sessions in a host workspace** on a paired server reach it through the server, which reaches the device where Oppi is open. Sandbox workspaces and classic sessions do not get them, and a saved [Agent](agents.md) gets them only when it lists `phone` among its MCP servers.

The tools are never offered to the model directly: a script finds them with `api()` and calls them.

## Turn them on

Open **MCP Servers** in the sidebar, tap **Phone** at the top, and turn on **Phone Tools** (off by default, iPhone and iPad only). The **Phone** row leads MCP Servers on every host, This iPhone and each paired server, and shows **On** or **Off**. If a server's sidebar has no **MCP Servers**, open **MCP Servers** on This iPhone or another server: its **Phone** row is the same switch. While it is off, no session gets the tools and no server is told the device offers them. A This iPhone session opened before you flip the switch picks the change up the next time it opens.

The **Phone** page also lists the three tools, your calendar access, and the tools you chose **Always Allow** for.

## The tools

| Tool | What it does |
|---|---|
| `calendar_list` | Lists your calendars: id, title, account, color, whether events can be added, and which one is the default. |
| `calendar_events` | Reads events that overlap a date range of up to 366 days: id, title, start and end, all-day, location, notes, and calendar. Returns up to 100 events at a time (`limit`, at most 500), fewer when their notes are long, and a `nextCursor` for the next page. |
| `calendar_create_event` | Adds one event: title, start, end, all-day, location, notes, and calendar (the default one unless named). An optional `idempotencyKey` makes a retry, or a second call with the same key while the first runs, return the first event instead of adding a second. |

Dates are ISO 8601. Each result has a one-line text summary and a typed value (`structuredContent`) with the data. In a script, `await tools.mcp__phone__calendar_events({...})` returns that value as an object. A failed call does not throw: it returns `{ error: { code, message } }`, so a script checks `result.error?.code`. One script works on both kinds of session:

| Code | Meaning |
|---|---|
| `not_approved` | You tapped **Deny**, nobody answered within 2 minutes, or Oppi went to the background. |
| `permission_denied` | iOS calendar access is off, or allows only adding events and the call reads. |
| `invalid_args` | The call's arguments are wrong: a bad date, a range over 366 days, an unknown calendar. |
| `phone_offline` | Oppi is not open on the device, or left the screen before it answered. |
| `timeout` | From a server: the device did not answer within 150 seconds. |

Each call shows its own sheet, a script's too, unless you chose **Always Allow**. A script that adds events should pass an `idempotencyKey`, so running it again returns the event it added instead of adding another. A call that adds an event is never repeated after a crash.

## Approving a call

Each call shows a sheet on the device with what is asked ("Add an event to your calendar?"), who asks (the machine, the session, its Agent, and its model), and exactly what will be read or added. The machine is **This iPhone** or the name you gave the server in Oppi.

- **Allow Once** runs this call.
- **Always Allow from Servers** (or **Always Allow on This iPhone**, or **Always Allow from Local Clients**) runs it and stops asking for that tool from that kind of caller: every session on every paired server, every This iPhone chat, or every [local MCP client](#local-mcp-clients) on every paired server. An Always Allow for reads covers neither adding events nor another kind of caller.
- **Deny** refuses it.

Sheets come one at a time. A sheet not answered within 2 minutes is refused, and so is every sheet waiting when Oppi goes to the background: the sheet says so. iOS's own alerts, such as the calendar access prompt, do not end a call. A call that arrives while Oppi is not open fails at once with "Open Oppi on the iPhone and try again."

To take back an Always Allow, open **MCP Servers → Phone** and swipe the tool away under **Always Allowed**.

## Local MCP clients

With the experimental server setting `experimental.localPhoneMcp` on, any MCP client running as you on the server's Mac (such as Pi Roam) can use the same tools through `oppi mcp phone`, an MCP server over stdio that passes each request to the running Oppi server over its owner-only local socket. It never listens on the network. Turn it on and restart the server:

```sh
oppi config set experimental.localPhoneMcp true
```

Then add it to the client's MCP servers, with the name the iPhone should show for it:

```json
{"mcpServers": {"oppi-phone": {"command": "oppi", "args": ["mcp", "phone", "--client", "Pi Roam"]}}}
```

The label can also come from the `OPPI_MCP_CLIENT` environment variable. The client calls the tools by their own names (`calendar_events` and so on).

The approval sheet names such a call as a **Local MCP Client** on that server's machine, with the label the client gave; the label is the client's own claim, not something Oppi checks. Its **Always Allow from Local Clients** covers only local MCP clients: a server session's Always Allow never covers them, and theirs never covers a session. The grant follows how a call arrives, not who made it: any program running as you on that Mac, an agent in an Oppi host session included, can call as a local MCP client under any label. A version of Oppi on the iPhone that cannot tell such a call apart is not sent one: the call fails and asks you to update Oppi. While the setting is off, `oppi mcp phone` exits with an error that says how to turn it on.

## Calendar access

Oppi asks iOS for calendar access the first time you allow a calendar tool, not when you turn phone tools on. If access is off, the call fails and says where to turn it on: **iOS Settings → Apps → Oppi → Calendars**. Reading events needs **Full Access**; adding events works with **Add Events Only** too. The **Phone** page shows the current access and opens Oppi's page in iOS Settings.

## Several phones

When more than one device has Phone Tools on, a server uses the one where Oppi is open and most recently came to the foreground. The Mac app does not offer phone tools.

## Privacy

What a call reads goes to the session that asked, and from there to its model provider. Nothing is read or sent without a call you allowed. Your Always Allow choices and the keys of events added with an `idempotencyKey` (kept 30 days, separately for This iPhone and each server) stay on the device. See [Privacy](privacy.md#calendar).
