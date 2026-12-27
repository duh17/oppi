# Security

The Oppi app lets a phone use agents on your own computer, which can read files and run commands there. It is provided as-is with no warranty. Use at your own risk.

What stands on the computer is one of two: [Pi Roam with Oppi's plugins](#pi-roam), or [an Oppi server](#oppi-server).

## Pi Roam

- **The plugin runs with everything your Pi has.** Like every Pi Roam plugin, `oppi-roam` runs on your computer with access to all of your Pi's data. Install it only under its exact name, from npm or from [our releases](https://github.com/duh17/oppi/releases).
- **A paired phone acts as you.** Only the person a Pi Roam was set up for can pair one, and it can do there what that person can, within Pi Roam's own roles.
- **Pairing.** A code is for one device and ten minutes. Each further device waits for a yes, on the computer or on a paired phone, and shows a code to compare. The phone proves itself with a P-256 key that never leaves it; its access tokens last about ten minutes. Behind each phone stands a Pi Roam sign-in. Unpair the phone, or end that sign-in, and it is disconnected at once. A phone unused for 30 days must pair again.
- **The way in.** Phones reach a gate of the plugin's own, on the loopback address, through an HTTPS address you set up. The plugin never opens Pi Roam's own port.
- **Approvals.** A yes that gives an agent more is signed with a second key, which iOS uses only after Face ID, Touch ID or your passcode. By default, whoever holds the unlocked phone can also use Pi Roam's own page in the app, where such requests need no such key.
- **Pi Roam's own pages in the app** are on by default: such a page is signed in as you and can do in Pi Roam what you can. Turn them off with `"pages": false` in `oppi.mobile.json`. [What it keeps out, and what not](pi-extensions/oppi-roam/docs/reference.md#pi-roams-own-pages-in-the-app).
- **What it doesn't keep out:** whoever holds your unlocked phone with Oppi open, unless you lock Oppi; a program that runs as your user on the computer, such as an agent that may run shell commands; another plugin in the same Pi.

A lost phone: press **Unpair** under **Settings → Oppi** in Pi Roam, and look through your other sign-ins there. The [reference](pi-extensions/oppi-roam/docs/reference.md) has the limits of each part. For faults in Pi Roam itself, write to its maker, Earendil.

## Oppi server

### Permission prompts

Oppi supports Pi's standard extension UI API on mobile, including input and confirm flows. Extensions that ask before actions use the same mobile bridge as other Pi extension UI. Pi extensions make approval decisions; Oppi-specific server rules do not.

### Authentication

A paired phone, or any other authenticated device principal, is the owner. It can read host files, run tools, and drive sessions. Workspace `realpath` confinement keeps paths inside the selected workspace; it is not a secret-file ACL.

Pairing enrolls a per-device P-256 public key and returns a short-lived HTTPS/WSS access token (`at_`, about ten minutes, stored hashed). Ordinary network HTTP and WebSocket calls send that bearer. `/health` is unauthenticated and answers only `GET` and `HEAD`. Pair, challenge, and refresh are TLS bootstrap routes and do not use a live `at_`. Like WebSocket upgrades, they refuse a browser request whose `Origin` is not the server's own (`publicUrl`, or else the listener's scheme and `Host`) with 403; the app and CLI send no `Origin`.

The owner `sk_` credential is accepted only on the owner-local Unix socket. The network listener rejects it.

The server generates an Ed25519 identity key pair on first run. The fingerprint is embedded in the pairing invite so the app can verify it is connecting to the right server.

Authenticated devices can list and revoke devices. Emergency owner rotation (`oppi token rotate`) stays on the Unix socket and revokes every device.

Legacy `dt_` tokens are unsupported and rejected by ordinary HTTP/WS. There is no migration endpoint or compatibility mode. Update old clients and re-pair with a device key.

### Transport

Configure TLS for network HTTP/WebSocket transport as self-signed (with leaf-certificate pinning in the iOS app and Share extension), Tailscale (Let's Encrypt via `tailscale cert`), manual cert, or disabled. The `auto` mode is rejected. For a reverse proxy, terminate public TLS at the proxy and set `publicUrl` plus `proxy.trustedPeers`. Self-signed mode auto-generates certificate material and embeds the **leaf** certificate fingerprint in the pairing payload. A configured pin is authoritative. Tailscale hosts and public-domain hosts without a pin use the system CA. Raw IPs and `.local` names without a pin are rejected.

Remote Apple/server routing uses authenticated HTTPS/WSS, including HTTPS through Tailscale and a configured public reverse proxy.

A plain network HTTP listener can be used for health-only development, but pairing, device-auth, `at_` API authentication, and remote WebSockets require HTTPS/WSS or a trusted reverse-proxy HTTPS assertion. Binding HTTP to a non-loopback interface requires `publicUrl` plus `proxy.trustedPeers`, or the explicit `tls.allowInsecureNetworkHttp=true` escape hatch. Owner HTTP and the bearer-free Mirror bridge stay on the owner-only Unix socket.

## Privacy

Oppi has no hosted account service or external analytics. Session data stays on the paired server, or in your Pi Roam, and in its workspaces, except for content sent to model, speech, voice, or network services that you or the server's operator configure. Network metadata is visible to the network provider and any directly used infrastructure. Tokens, pairing invites, and private keys are redacted from telemetry and ordinary logs; treat captured server logs and first-run pair output as sensitive while an invite is valid.

Diagnostics upload only to the paired Oppi server. Public builds require **Settings → Privacy & Security → Send Diagnostics** before they upload MetricKit, resource, or client-log diagnostics. Internal/debug builds upload diagnostics to the configured server automatically.

See [`dev/telemetry.md`](dev/telemetry.md) for the full telemetry policy.

## Reporting issues

If you find a security issue, email [duh@chaosdonkey.dev](mailto:duh@chaosdonkey.dev). Do not include credentials, tokens, private prompts, workspace contents, or other secrets in a public GitHub issue.
