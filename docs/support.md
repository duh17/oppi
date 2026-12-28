# Support and contact

_Last updated: 2026-12-28_

Oppi connects to software running on your own computer: [Pi Roam](pi-roam.md) with Oppi's plugin (app 1.3.0 or newer), or an [Oppi server](oppi-server.md) (app 1.3.0 is the last). There's no hosted Oppi account service. This page doesn't promise a response time.

## Contact

- **Support and private reports:** [duh@chaosdonkey.dev](mailto:duh@chaosdonkey.dev)
- **Bugs and requests:** [open an issue](https://github.com/duh17/oppi/issues/new) (GitHub sign-in) or [browse them](https://github.com/duh17/oppi/issues)
- **Security:** read [SECURITY.md](../SECURITY.md) first; send sensitive details by email, not in a public issue

**Pi Roam itself** is made by Earendil: see [pi.dev/roam](https://pi.dev/roam) or [its issues](https://github.com/earendil-works/pi/issues). For the app, pairing, Oppi's plugins, or if you aren't sure, write to us.

## Before you write

Include:

- What you did, expected, and saw
- App version (**Settings → Storage & About**)
- Server version (`pi-roam status` and the plugin version, or `oppi version`)
- How your phone reaches the server
- For dictation, the engine and model you chose

Remove pairing codes and links, tokens, keys and fingerprints; prompts, replies, output and paths; addresses, hostnames and session IDs.

## Common problems

- **Pairing or connection, Pi Roam:** check that Pi Roam is running (`pi-roam status`) and the plugin is on. **Settings → Oppi → Connection** says what to do. With Tailscale, enable it on your phone too. A code works once, for ten minutes. An extra device waits for your approval.
- **Pairing or connection, Oppi server:** make a new invite with `oppi pair`, and see [troubleshooting](onboarding.md#troubleshooting).
- **"npm isn't available to this Pi":** install from [the download](pi-roam.md#when-pi-roam-has-no-npm).
- **Dictation:** switch to **On-device** with **Apple** to tell a microphone problem from a server problem.
- **Data:** removing a server from the app removes the pairing, not the server or its data. Deleting a chat archives it on Pi Roam and removes it on an Oppi server. Neither undoes file changes or removes a provider's copies ([Privacy](privacy.md)).

## Unpair a device

- **In the app:** **Remove Server** signs the device out and deletes its saved data. If the server doesn't respond, the sign-in may remain: end it below. App 1.2.1 never signs out on the server.
- **Pi Roam:** **Settings → Oppi → Unpair** on your computer. Do this right away for a lost phone. Signing out of a browser doesn't unpair a device.
- **Oppi server:** **Server Settings → Paired Devices**, or `oppi devices revoke <id>`.
