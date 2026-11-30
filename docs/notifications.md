# Notifications

Oppi can alert your iPhone or iPad when a session needs you. Alerts are encrypted on your server to a key only your device holds; the push relay and Apple carry them without being able to read them ([Privacy](privacy.md#push-notifications)).

## Turn it on

Push is off until you turn it on, per server and per device:

- **Server Settings → Notifications → Push Notifications**, or
- the card All Sessions shows the first time a session finishes or needs an answer: **Turn On Notifications**.

Either way the app first shows what the relay can see. To turn push off for everyone on a server, see [Push](server-admin.md#push).

## What you get

| Alert | When | Notes |
|---|---|---|
| **Needs you** | A session or subagent starts waiting on an approval, a question, or a sign-in | Shows the question or the approval's title, never the command. Time Sensitive, so it can break through a Focus. |
| **Failed** | A top-level session's run stops with an error after automatic retries | |
| **Agent message** | The agent calls its `notify` tool with a finished result | Only top-level sessions get the tool, and only while a device has push on. |
| **Live Stream Started** | A session, or a plugin in a session, starts publishing to a [live stream](live-streams.md#who-started-a-stream) | Once per session and stream. Streams you start never alert. |
| **New device** | A device pairs, or asks for your approval to pair | The approval request is Time Sensitive. |

- **Needs you**, **Failed**, and **Agent message** are each sent at most once a minute per session; **Live Stream Started** once per session and stream. A device that has Oppi open is skipped for **Needs you**, because it already shows the question.
- A run that finishes or is stopped sends nothing.
- With [App Lock](privacy.md) or a lock on the server, workspace, or session, an alert shows its type without the session name, the question, or the agent's words.

## Let agents message you

The `notify` tool comes from the built-in `oppi-notify` plugin. Sessions without an Agent get it while a device has push on. Turn it off on its page under **Extensions**, or with `oppi extensions disable oppi-notify`. An [Agent](agents.md#tools) gets it only when its **Notify me** switch is on.

## Badge

The number on Oppi's icon counts sessions waiting on you (approval, question, or sign-in) across every paired server. Failed runs, agent messages, and stream starts do not add to it.

## Live Activity

A Lock Screen and Dynamic Island card that shows two counts: agent threads running and threads that need you. It never shows session names or text.

1. Turn on **Settings → Experiments → Live Activity**.
2. Turn on **Server Settings → Notifications → Live Activities** for each server.

With push also on, the server keeps the card current while Oppi is closed by sending the two counts through the relay, unencrypted. Without push, nothing about the card leaves the device.
