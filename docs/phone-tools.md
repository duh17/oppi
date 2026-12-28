# Phone tools

Agents can list your calendars, read events and add an event on your iPhone or iPad. You approve every call on the device, unless you chose **Always Allow** for that tool.

## Turn them on

- **On the device:** **MCP Servers → Phone → Phone Tools**, off by default. Today this screen is only in an Oppi server's sidebar, but the switch is a device setting for every server.
- **On Pi Roam:** turn on **Oppi Phone** in a place's Settings under Agent tools, and keep Oppi open. It only answers in sessions that are yours alone ([rules](../pi-extensions/oppi-roam/docs/reference.md#your-phone-for-agents)).
- **On an Oppi server:** durable sessions in a host workspace get the tools; a saved agent must list `phone`. Local MCP clients on the server's Mac can use them through `oppi mcp phone` ([setup](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/phone-tools.md#local-mcp-clients)).

## Approving a call

A sheet shows what will be read or added and who's asking. **Allow Once** runs this call. **Always Allow** stops asking for that tool from that kind of caller on every paired server: servers and local clients count separately, and Pi Roam counts as a local client. **Deny** refuses. An unanswered sheet is refused after 2 minutes or when Oppi goes to the background. A call while Oppi isn't open fails right away.

A local MCP client picks its own label: any program running as you on that Mac can call under any label.

To take back an Always Allow, swipe the tool away under **Always Allowed** on the **Phone** page.

## Calendar access

iOS asks for calendar access on the first allowed call. Change it in **iOS Settings → Apps → Oppi → Calendars**: reading needs **Full Access**, adding works with **Add Events Only**.

## Limits

One read covers up to 366 days and 100 events by default (500 at most, then a next page). With several devices, the one where Oppi last came to the foreground answers.

What a call reads goes to the session that asked, and from there to its model provider ([Privacy](privacy.md#calendar)).
