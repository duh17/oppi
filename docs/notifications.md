# Notifications

Oppi can alert your iPhone or iPad when your Pi Roam needs you. Alerts are encrypted on your computer for one device; the push relay and Apple can't read them ([Privacy](privacy.md#push-notifications)).

## Turn it on

Alerts are off until you turn them on in two places:

1. In Pi Roam, open **Settings → Oppi** and turn on **Alerts on your devices**.
2. On each device, open **Settings → Servers**, choose this Pi, and turn on **Push Notifications**.

## On Pi Roam

Oppi has a switch for each kind in **Inbox** under **Alerts**. Your choices apply to all your devices.

| Alert | When | Default |
| --- | --- | --- |
| **A request is waiting for me** | An agent or plugin asks something you can answer | On |
| **A session of mine fails** | Its run stops with an error, after retries | On |
| **A session I wrote to answers** | Its run ends | Off |

A waiting request is Time Sensitive. Device alerts (when one wants to pair, or was paired) have no switch. Alerts from a Private project only say what kind of thing is waiting. While Oppi is open, a new request shows as a banner instead. An agent can also send a short notice once you turn on [Oppi Notices](../pi-extensions/oppi-roam/docs/reference.md#notices-from-agents) for a project. Timing and limits are in the [reference](../pi-extensions/oppi-roam/docs/reference.md#alerts).

## With an Oppi server

Turn push on in **Server Settings → Notifications**. It alerts when a device pairs, or a session waits on you, fails, sends a message with its `notify` tool, or starts a live stream. It also has **Live Activities** (**Settings → Experiments**), which Pi Roam doesn't.

## Badge and locks

The number on Oppi's icon counts what's waiting on you across all paired servers. With App Lock or a lock on the server, project or session, an alert shows its type without names or text.
