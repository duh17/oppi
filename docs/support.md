# Support and contact

_Last updated: 2026-11-25_

Oppi is an app for a server that you run and pair yourself. There is no hosted Oppi account service. This page does not promise a response time.

## Contact

- **Product support and private reports:** [duh@chaosdonkey.dev](mailto:duh@chaosdonkey.dev)
- **Bug reports and feature requests:** [open an issue](https://github.com/duh17/oppi/issues/new) (GitHub sign-in required), or [browse existing issues](https://github.com/duh17/oppi/issues)
- **Security reports:** read [SECURITY.md](../SECURITY.md) first, and send sensitive details by email, not in a public issue
- **Source and releases:** [Oppi repository](https://github.com/duh17/oppi)

## Before you open an issue

Include:

- what you did, what you expected, and what happened;
- the app version (**Settings → Storage & About**) and the server version (**Server Settings → About This Server**, or `oppi version`);
- whether the phone reaches the server over the local network, Tailscale, or a public URL;
- for dictation problems, whether **Settings → Voice & Dictation → Dictation Engine** is **On-device**, **Server**, or your own dictation server (with its **Status**, never its key), and which **On-Device Model** (**Apple** or **Cohere Nano**) is chosen.

Remove:

- pairing QR codes, invite links, tokens, API keys, and certificate fingerprints;
- prompts, replies, command output, transcripts, and workspace paths;
- IP addresses, hostnames, and session IDs.

## Common problems

- **Pairing or connection:** make a new invite with `oppi pair`, and run `oppi status` and `oppi doctor` on the host. See [Get started](onboarding.md#troubleshooting).
- **Dictation:** switch to **On-device** with the **Apple** model to tell a microphone problem from a server or speech-backend problem. See [Voice](server-admin.md#voice).
- **Data and deletion:** removing a server from the app removes this device's pairing, not the server or its data. Deleting a session removes it from the server; it does not undo changes to workspace files or remove a provider's copies. The person who runs the server controls its data. See [Privacy](privacy.md).
