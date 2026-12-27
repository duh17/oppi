# Support and contact

_Last updated: 2026-12-26_

Oppi is an app for a program that runs on your own computer: [Pi Roam](pi-roam.md) with Oppi's plugin, which needs version 1.3.0 or newer of the app, or an Oppi server, for which 1.3.0 is the last version of the app. There is no hosted Oppi account service. This page does not promise a response time.

## Contact

- **Product support and private reports:** [duh@chaosdonkey.dev](mailto:duh@chaosdonkey.dev)
- **Bug reports and feature requests:** [open an issue](https://github.com/duh17/oppi/issues/new) (GitHub sign-in required), or [browse existing issues](https://github.com/duh17/oppi/issues)
- **Security reports:** read [SECURITY.md](../SECURITY.md) first, and send sensitive details by email, not in a public issue
- **Source and releases:** [Oppi repository](https://github.com/duh17/oppi)

**Pi Roam itself** is made by Earendil, not by us. For its installation, its own pages on your computer, and sign-in to model providers there, see [pi.dev/roam](https://pi.dev/roam), which also links its Discord channel, or [its issues on GitHub](https://github.com/earendil-works/pi/issues). For the app, pairing, and Oppi's plugins, write to us. If you can't tell which it is, write to us.

## Before you open an issue

Include:

- what you did, what you expected, and what happened;
- the app version (**Settings → Storage & About**);
- the server version: for an Oppi server, **Server Settings → About This Server** or `oppi version`; for Pi Roam, what `pi-roam status` prints on your computer, and the version of Oppi's plugin on Pi Roam's Plugins page;
- whether the phone reaches the server over the local network, Tailscale, or a public URL;
- for dictation problems, whether **Settings → Voice & Dictation → Dictation Engine** is **On-device**, **Server**, or your own dictation server (with its **Status**, never its key), and which **On-Device Model** (**Apple** or **Cohere Nano**) is chosen.

Remove:

- pairing QR codes, invite links, tokens, API keys, and certificate fingerprints;
- prompts, replies, command output, transcripts, and workspace paths;
- IP addresses, hostnames, and session IDs.

## Common problems

- **Pairing or connection, Oppi server:** make a new invite with `oppi pair`, and run `oppi status` and `oppi doctor` on the host. See [Get started](onboarding.md#troubleshooting).
- **Pairing or connection, Pi Roam:** check that Pi Roam runs (`pi-roam status`) and that Oppi's plugin is on. Then open **Settings → Oppi** in Pi Roam: **Connection** says whether the phone can reach this Pi, and what to do if not. With Tailscale, the Tailscale app must be on at the phone too. A code works once and for ten minutes; make a new one there if it fails. If you have already paired a device, the next one waits for your yes, on that device, on the page **Oppi**, or in Pi Roam's Inbox.
- **"npm isn't available to this Pi":** your Pi Roam came without npm. Install the plugin from [the download](pi-roam.md#when-pi-roam-has-no-npm).
- **Dictation:** switch to **On-device** with the **Apple** model to tell a microphone problem from a server or speech-backend problem. See [Voice](server-admin.md#voice).
- **Data and deletion:** removing a server from the app signs this device out there and removes its pairing, not the server or its data. On an Oppi server, deleting a session removes it from the server. On Pi Roam, deleting a chat in the app moves it to Pi Roam's archive; delete it for good in Pi Roam. Neither undoes changes to files or removes a provider's copies. The person who runs the server controls its data. See [Privacy](privacy.md).

## Unpair a device

- **In the app:** open the server's settings and choose **Remove Server**. This signs the device out on the server and deletes what the device kept for it. If the server doesn't answer within two seconds, or refuses, the app removes it anyway and says that the sign-in may remain; end it then in one of the next two ways. Version 1.2.1 of the app never signs out on the server.
- **On an Oppi server:** **Server Settings → Paired Devices** on another paired device, or `oppi devices` and `oppi devices revoke <id>` on the host.
- **On Pi Roam:** open **Settings → Oppi** on your computer and press **Unpair** at the device. Signing out a browser doesn't unpair a device. Do this at once for a lost phone. The device is disconnected right away and can come back only with a new invite.
