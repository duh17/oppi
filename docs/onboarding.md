# Set up an Oppi server

**Using Pi Roam, or new to Oppi?** You don't need an Oppi server: see [Oppi for Pi Roam](pi-roam.md). The [Oppi server](oppi-server.md) still works, but 0.61.0 is its last planned version and app 1.3.0 is the last that works with it.

You need a Mac or a glibc Linux machine (x64 or arm64) that stays on, and the Oppi app on an iPhone or iPad. The installer uses `curl` or `wget`, `tar`, and `openssl` on Linux. On Alpine and other musl systems, install Node.js 22.19+ first.

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/duh17/oppi/main/install.sh | sh
```

It runs as your user without `sudo`. It installs the `oppi-server` package and a background service (on Linux it also turns on lingering so it outlives your login), adds `oppi` to your `PATH`, and shows a pairing code when the phone can reach the computer. Run it again to upgrade or repair. Pass `--version <spec>` after `sh -s --` for another version (0.57.0 or newer). If you already have Node.js, `npm install -g oppi-server` and `oppi server install` do the same.

The app can also do this over SSH: **I Have an Oppi Server → Set Up a Computer** signs in to Tailscale, logs in to the machine by password (not key-only), installs, and pairs.

## Reach the server from the phone

| Network | What to do |
| --- | --- |
| Tailscale | [Turn on HTTPS certificates](#tailscale), then `oppi pair` |
| Same Wi-Fi | `oppi config set host 0.0.0.0 && oppi server restart`, then `oppi pair` |
| WireGuard | Add the configuration in **Settings → WireGuard**, then `oppi pair --host <ip>` |
| Your own HTTPS address | Set `publicUrl` for [your reverse proxy](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/server-admin.md#reverse-proxy), then `oppi pair` |

`--host` takes a hostname or IP, without scheme or port. On macOS, let the firewall accept connections for `node`.

### Tailscale

Turn on **HTTPS Certificates** in the [admin console under DNS](https://login.tailscale.com/admin/dns), then run `oppi pair`. Oppi has its own Tailscale connection, so your phone doesn't need the Tailscale app. A server set up before certificates were on may still use a self-signed certificate. Switch it:

```bash
oppi config set tls.mode tailscale && oppi server restart
oppi pair
```

After this switch, previously paired devices must pair again. To keep the old address, pair through the Tailscale app instead: `oppi pair --host <tailscale-ip>`.

If you run your own control server, like Headscale, set it in **Settings → Tailscale → Control Server** and turn on MagicDNS there. While Oppi's connection is on, it reaches every paired server under that domain only through it. The server needs a certificate the phone trusts for its name ([details](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/onboarding.md#headscale-or-another-control-server)).

### WireGuard

In-app WireGuard works with an IP address, only while Oppi is in the foreground, and not for Terminal, Rex or the share sheet. A server bound to a configuration never connects directly if the tunnel fails.

## Pair a device

1. On the server, run `oppi pair`. It prints a QR code and a link, or says what's missing.
2. In Oppi, open **I Have an Oppi Server → Scan QR Code**, or paste the link under **More Ways to Connect → Enter manually → Link**.
3. Confirm that you trust the server.

An invite works once and expires in 90 seconds; use `--ttl 10m` (up to 30 days) for a longer one. Treat it as a secret.

### Pair by code

With an HTTPS address the phone already trusts, run `oppi pair --code` and type the address and code under **Enter manually → Code**. A code pairs one device and expires after 10 minutes. [More options](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/server-admin.md#pairing-codes).

## Connect a model provider

In the app, open **Server Settings → Providers** and sign in or enter an API key. Providers you signed in to with Pi's `/login` work as they are. The background service doesn't read your shell profile: set a key variable with `oppi config set runtimeEnv.ANTHROPIC_API_KEY <key>` (stored in plain text) and restart.

## More devices

Run `oppi pair` again. Once a device is paired, some pairings (such as those with a lifetime over 90 seconds or through Tailscale) wait up to 2 minutes for approval on a paired device. `oppi pair --code --preapproved` skips that: anyone with the code can pair.

Every paired device can revoke any other in **Server Settings → Paired Devices** or with `oppi devices revoke <id>`. By default, any machine on your Tailscale account can ask to pair. Turn that off with `oppi config set auth.tailscalePairing false` and restart.

## Troubleshooting

- **The invite expired or was used:** run `oppi pair` again.
- **The app can't reach the server:** run `oppi status` and `oppi doctor`, and check that the phone is on the network you paired over.
- **The installer stopped:** its last `oppi-install: error` line names the step. Fix that and run it again.
- **iOS asks for Local Network access:** allow it, or turn it on under **Settings → Privacy & Security → Local Network**.
- **Status and logs:** `oppi server status`; `~/.config/oppi/server.log` on macOS, `journalctl --user -u oppi` on Linux.
