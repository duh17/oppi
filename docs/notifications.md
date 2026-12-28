# Notifications

Most of this page is about an Oppi server. For the other way in, see [On Pi Roam](#on-pi-roam).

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

## On Pi Roam

Alerts from your Pi Roam go through the same push relay, encrypted on your computer for one phone. They are off until you turn them on in two places:

1. In Pi Roam, open **Settings → Oppi** and turn on **Alerts on your devices**.
2. On each device, open **Settings → Servers** in the app, choose this Pi, and turn on **Push Notifications**.

The app's **Inbox**, under **Alerts**, then has a switch for each kind. With your first device they are:

| Alert | When | At first |
|---|---|---|
| **A request is waiting for me** | An agent or a plugin asks something you can answer | On |
| **A session of mine fails** | Its run stops with an error, after the retries. One that only your agents gave work to is listed in the Inbox instead | On |
| **A session I wrote to answers** | Its run ends | Off |

What you choose holds on all your devices, also on one you pair later or pair again.

The first two read as an Oppi server's **Needs you** and **Failed** do, each at most once a minute for a session, and only what waits for you is Time Sensitive. A request that comes sooner waits for its turn. While Oppi is open on something else, a new request shows as a banner in the app instead, which needs no push and comes no more often. A request that no chat shows opens the Inbox. When more than three sessions fail at about the same time, one alert says how many. The third is an alert an Oppi server doesn't have; it holds the beginning of the answer.

News of your devices has no switch of its own and comes once push is on: a device wants to pair, was paired, or can now approve requests. An alert comes about 5 seconds after it happened, unless you answered or read it by then. One from a project you made Private in Pi Roam, a banner in the app too, says only what kind of thing waits, or that a session failed or answered.

An agent can also send you a notice by itself, once you turn on **Oppi Notices** in a project's Settings in Pi Roam, under **Agent tools**: [Notices from agents](../pi-extensions/oppi-roam/docs/reference.md#notices-from-agents). Live Activities need an Oppi server. The plugin's reference has [the details](../pi-extensions/oppi-roam/docs/reference.md#alerts).

## Badge

The number on Oppi's icon counts sessions waiting on you (approval, question, or sign-in) across every paired server. Failed runs, agent messages, and stream starts do not add to it.

## Live Activity

One Lock Screen and Dynamic Island card per server for all its agents: how many agent threads are working and how many need you ("◐ 3 working  ⚠ 1 needs you"), the session that has waited longest with what it asks, and a timer that counts on the phone. Tap it to open that session, or the session list when nothing waits. In the Dynamic Island it shows ◐3 ⚠1.

- A run under a minute never shows, so short tasks don't make the card flicker.
- When everything has finished, the card says **All done · 3 finished** for ten minutes, then goes away.
- A card the server has not reached for two hours dims, since the server may have gone quiet.
- With App Lock on, or a lock on the server, workspace, or session, the card shows what kind of wait it is but not the session's name or question.

1. Turn on **Settings → Experiments → Live Activity**.
2. Turn on **Server Settings → Notifications → Live Activities** for each server.

With push also on, the server keeps the card current while Oppi is closed. It pushes only when something changes: something new needs you (within seconds), or a run shows or finishes or a wait ends (at most every five minutes). The counts and timer go through the relay unencrypted; the waiting session's name and question are encrypted like an alert. The card itself never alerts: you get one Needs you notification as usual. If you dismiss the card, or turn Live Activities off in iOS Settings, the server stops sending until you next open Oppi. Without push, nothing about the card leaves the device.
