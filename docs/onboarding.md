# Get started

Install the Oppi server on a Mac or Linux machine, pair your iPhone or iPad, and connect a model provider.

You need:

- A Mac, or a Linux machine with glibc (x64 or arm64), that stays on while you use Oppi. On Alpine and other musl systems, install Node.js 22.19+ from the package manager first.
- `curl` or `wget`, and `tar`.
- On Linux, `openssl`. The server uses it to create its self-signed certificate when Tailscale HTTPS is not on; the installer checks it before choosing that certificate.
- Oppi on your iPhone or iPad.

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/duh17/oppi/main/install.sh | sh
```

The installer runs as your user and never asks for `sudo`. It:

1. Uses `node` 22.19 or newer from your login shell's `PATH`, or downloads Node.js 22 from nodejs.org into `~/.oppi/runtime/node`.
2. Installs the `oppi-server` npm package in `~/.oppi/install`, links `oppi` into `~/.local/bin`, and adds that directory to `PATH` in your shell profile if it is missing.
3. Installs a background service: a LaunchAgent on macOS, a systemd user service on Linux. On Linux it also turns on systemd lingering, so the service keeps running after you log out.
4. In a terminal, with no device paired and an address your phone can pair with, prints a pairing QR code. Otherwise it names the exact next step: [Reach the server from the phone](#reach-the-server-from-the-phone).

Server data (config, TLS, paired devices, sessions) lives in `~/.config/oppi`. Run the same command again to upgrade or repair; it keeps the release it replaces in `~/.oppi/install/releases` for a manual rollback. [`oppi uninstall`](server-admin.md#uninstall) removes all of it.

Options go after `sh -s --`:

| Option | Effect |
|---|---|
| `--version <spec>` | Install that `oppi-server` version, tag, or range instead of the latest. The oldest accepted is 0.57.0, the app's floor. |
| `--no-service` | Skip the background service and start `oppi serve` in the background. It does not start again after a reboot. |
| `--non-interactive` | Never prompt. Without it, the installer asks before it edits your shell profile. |
| `--no-profile` | Do not edit your shell profile. Run `oppi` as `~/.oppi/bin/oppi`, or add the directory to `PATH` yourself. |

If you already manage Node.js, `npm install -g oppi-server` followed by `oppi server install` gives the same service. To run from a source checkout, see [server/README.md](../server/README.md).

### Install from the app over SSH

The app can run the installer for you. In onboarding choose **Set Up a Computer** (later: **Settings → Tailscale**), sign in to Tailscale, choose **Set Up a Mac or Linux Computer**, pick the machine, and sign in over SSH (Remote Login on a Mac, `sshd` on Linux). **Install & Start Oppi** runs the same installer and then pairs this device. The app asks before the installer adds a line to your shell profile.

The SSH sign-in is password only; an account with only a key cannot use **Set Up a Computer**. On Linux, the app's setup stops with the exact command if systemd lingering cannot be turned on and no other local session would keep the server running; any other install warns with the same command.

## Reach the server from the phone

Your phone pairs with a name it can reach. Tailscale is the quick path: with HTTPS certificates on for your tailnet, a new server enables `tls.mode=tailscale` on its first start, and `oppi pair` hands the app a `*.ts.net` invite. Oppi connects to it through its own in-app Tailscale connection, so the Tailscale VPN app is not needed.

1. In the [Tailscale admin console under DNS](https://login.tailscale.com/admin/dns), turn on **HTTPS Certificates** for your tailnet.
2. Install the server, then run `oppi pair`:

   ```bash
   oppi pair
   ```

   A true first run (no owner credentials yet) picks Tailscale TLS when the tailnet reports HTTPS certificates, so the command prints a `*.ts.net` invite. A server set up by 0.59.1 or later on the default bind, with no device paired, switches to Tailscale TLS on its next start once certificates are on; installing or restarting the server is that start. For a server from 0.59.0 or earlier, one with an explicit `host`, or a TLS mode you set yourself, run the `oppi config set tls.mode tailscale && oppi server restart` steps `oppi pair` prints.

On a server that already has a paired device, a start leaves TLS as it is, because switching would break the address those devices paired with. When you move it over, every paired device must pair again:

```bash
oppi config set tls.mode tailscale && oppi server restart
oppi pair
```

To keep the current address, pair through the Tailscale VPN app instead: `oppi pair --host <tailscale-ip>`. That invite works over the VPN app, which routes the `100.x` address the app's in-app connection cannot use.

Without HTTPS certificates, `oppi pair` prints those exact steps instead of an invite the app cannot use.

| Network | Works when | Pair with |
|---|---|---|
| Tailscale | The phone and the server are on the same tailnet, through Oppi's in-app connection or the Tailscale app. With HTTPS certificates on, a true first run picks Tailscale TLS by itself, and a server set up by 0.59.1 or later on the default bind switches a self-signed first-run choice on its next start. | `oppi pair`; **Set Up a Computer** also works ([Headscale](#headscale-or-another-control-server)) |
| Same Wi-Fi | The server listens on the local network. It does not by default: run `oppi config set host 0.0.0.0 && oppi server restart`. | `oppi pair` |
| WireGuard | The server is reachable by IP address through a WireGuard peer you run or subscribe to. | Add a configuration in **Settings → WireGuard**, then `oppi pair --host <ip>` ([WireGuard](#wireguard)) |
| Public HTTPS URL | A reverse proxy you run serves Oppi at a public hostname. | `oppi pair` after setting `publicUrl` ([Reverse proxy](server-admin.md#reverse-proxy)) |

- `--host` takes a hostname or IP only, with no scheme or port.
- A default bind serves loopback and this machine's Tailscale address, not the local network. An automatic invite for that bind is a Tailscale name; `oppi pair` never advertises the `100.x` IP, because Oppi's in-app connection routes tailnet names and not IP literals. To pair through the Tailscale VPN app instead, pass the IP yourself: `oppi pair --host <tailscale-ip>`. That invite pins the certificate, as before.
- A `*.ts.net` name needs Tailscale TLS, because iOS rejects a self-signed certificate on a Tailscale name. Enable HTTPS certificates for your tailnet. A true first run (no owner credentials yet) chooses Tailscale TLS by itself when the tailnet reports HTTPS certificates and `tailscale cert` can issue one, and a self-signed certificate otherwise; a self-signed choice made by 0.59.1 or later on the default bind switches to Tailscale TLS on a later start once certificates are on, while no device is paired. To switch a mode you set yourself, a server from 0.59.0 or earlier, one with an explicit `host`, or a server with a paired device:

  ```bash
  oppi config set tls.mode tailscale
  oppi server restart
  oppi pair --host <your-host>.ts.net
  ```
- When the macOS firewall asks whether `node` may accept incoming connections, choose **Allow**.

### Headscale or another control server

On iPhone and iPad, Oppi's in-app Tailscale connection can sign in to a control server you run, such as Headscale, instead of Tailscale. On a Mac, use a Tailscale client that you point at your server.

1. In Oppi, set **Settings → Tailscale → Control Server** to the server's `https://` address. Leave it blank to use Tailscale. Changing it signs Oppi out of the current tailnet.
2. Choose **Connect to Tailscale** and sign in, then approve the device on your server: run the `headscale auth register …` command its sign-in page shows, or use its web UI.
3. Turn MagicDNS on in the server (`dns.magic_dns: true` on Headscale). Oppi learns your tailnet's MagicDNS domain only with MagicDNS on.

   The control server you pick decides that domain (`dns.base_domain` on Headscale). While Oppi's in-app connection runs, Oppi sends every paired server under that domain only through it, never over your normal network, even if the connection fails. `*.ts.net` names still fall back to the Tailscale VPN app when the in-app connection is gone. With the in-app connection off, every server uses your normal network.
4. Give the Oppi server a certificate the phone trusts for its MagicDNS name, then run `oppi pair --host <name>.<your-base-domain>`. Either:
   - a certificate from a public certificate authority (`tls.mode manual`; the base domain must be a public domain you control), or
   - Oppi's self-signed certificate, after you install its CA on the phone. The CA is `tls/self-signed/ca.crt` in the server's data directory. Open it on the phone, install the profile, then turn on full trust for it in **Settings → General → About → Certificate Trust Settings**.

   `tls.mode tailscale` needs Headscale 0.30 or later, which can issue certificates through `tailscale cert`. Pairing from the Online Machines list needs it too. On older versions the server uses a self-signed certificate.

The Share extension cannot use the in-app connection, with Tailscale or with your own control server. It reaches the server through the Tailscale app or another network.

### WireGuard

On iPhone and iPad, Oppi can connect to a paired server through an in-app WireGuard tunnel without installing a VPN profile.

1. Open **Settings → WireGuard → Add Configuration** and choose **Paste**, **Scan QR Code**, or **Choose File** (a wg-quick `.conf` file). Review the configuration, give it a name, and tap **Save**.
2. Reach a server through it in either way:
   - **Already paired:** open **Server Settings → WireGuard** and choose the configuration.
   - **New pairing:** pair an IP-literal invite whose address falls inside one configuration's `AllowedIPs`. A specific subnet binds automatically; a full-tunnel (`/0`) configuration asks first (**Use `<name>`**, **Pair Directly**, or **Cancel**).

Current limits:

- **What works:** authenticated HTTPS and WebSocket connections to an IP-literal server address.
- **Not carried in v1:** DNS names inside the tunnel, SSH Terminal, Rex direct connections, the Share extension (servers bound to WireGuard are hidden there), and the Mac app (use the system WireGuard client on macOS).
- **Foreground only:** iOS stops the in-app tunnel when Oppi is suspended, so live chats disconnect in the background and reconnect when you return to the app.
- **Fail-closed:** a bound server never connects directly if its tunnel cannot start or its configuration cannot be read. Deleting a configuration in **Settings → WireGuard** unbinds the servers that used it, and they connect directly after that.

## Pair a device

1. On the server, run `oppi pair`. When it can mint an invite it prints a QR code and an `oppi://connect` invite link; when it cannot, it prints the exact steps from [Reach the server from the phone](#reach-the-server-from-the-phone).
2. In Oppi, choose one:
   - **Scan QR Code** reads the code.
   - **Enter manually** has two methods. **Link** is what `oppi pair` gives: paste the QR code's contents, the `oppi://connect` link, or the output of `oppi pair --json`. **Code** is for a code minted with `oppi pair --code` ([Pair by code](#pair-by-code)).
   - **Set Up a Computer** signs in to Oppi's in-app Tailscale connection and pairs over SSH. It does not install the Tailscale VPN app.
3. Confirm that you trust the server. With **Settings → Privacy & Security → Confirm New Servers** on, iOS asks for Face ID, Touch ID, or the passcode first. On a device with no passcode, Oppi asks in the app instead.

Oppi then opens **All Sessions**. A server with no workspaces opens **Create Workspace**. Next: [Sessions](sessions.md).

An invite works once and expires after 90 seconds. `oppi pair --ttl <duration>` (for example `--ttl 10m`, up to 30 days) makes a longer one. If pairing fails after it started, make a new invite; do not reuse the old one.

### Pair by code

When you cannot scan or send a link, type a code instead. The server needs an HTTPS address the phone already trusts: a `publicUrl`, Tailscale TLS, or a manual certificate from a trusted authority. A server on a self-signed certificate with no `publicUrl` cannot mint codes; use `oppi pair` there, since its invite pins the certificate.

1. On the server, run `oppi pair --code`. It prints the server address and a code like `7K3M-Q9TD-2XHP`.
2. In Oppi, choose **Enter manually**, switch to **Code**, and type the address and the code. Case, spaces and dashes do not matter, and `O`, `I` and `L` read as `0`, `1` and `1`.

A code works once: it is used up when the server accepts the pairing or queues it for approval. `--max-uses <n>` (up to 10) lets one code pair that many devices, each with its own identity; once a device is paired, each one waits for approval unless the code is `--preapproved`. `oppi status` shows the uses left. It expires after 10 minutes, whatever uses are left; `--ttl` sets another lifetime, up to 30 days. `--name <label>` lists the device under that label. A new code replaces the previous code, but not an invite link, and the reverse. `oppi pair --code --revoke` clears the code, and so does revoking a device it paired or `oppi token rotate`; devices it already paired stay paired after `--revoke`. The code prints only in a terminal; `--json` writes `{code, address, expiresAt, preapproved, maxUses}`.

## Connect a model provider

Sessions need at least one Pi model provider on the server.

- **In the app:** open **Server Settings → Model Providers** and sign in with a provider account or enter an API key. The server stores it in Pi's `~/.pi/agent/auth.json`.
- **Already using Pi on this machine:** providers you signed in to with Pi's `/login` work as they are.
- **Environment variables:** the background service does not read your shell profile. Set the variable in the server config, where it is stored in plain text, and restart:

  ```bash
  oppi config set runtimeEnv.ANTHROPIC_API_KEY <key>
  oppi server restart
  ```

## Keep it running

```bash
oppi server status     # installed, running, runtime, data dir
oppi server restart    # after config changes
oppi server stop
oppi server uninstall  # the service only
```

- **macOS:** the LaunchAgent `dev.chaosdonkey.oppi` starts Oppi at login and restarts it after a crash. Logs go to `~/.config/oppi/server.log`; finished days are kept beside it for 14 days.
- **Oppi on the Mac *(Mac Catalyst build, in progress — not yet shipped publicly)*:** the Mac app bundles its own server. **Settings → Server on This Mac → Turn On** registers it under **System Settings → General → Login Items** using the same `~/.config/oppi` data and logs (if macOS shows **Needs Approval**, enable Oppi in Login Items). Only one server runs per Mac: if `oppi server install` is already installed, run `oppi server uninstall` first to switch. Grant **Full Disk Access** to `Oppi.app/Contents/Helpers/bun` once if sessions need protected folders such as Photos.
- **Linux:** the systemd user service restarts Oppi after a crash. Logs: `journalctl --user -u oppi`. The installer turns on lingering (`loginctl enable-linger`) so Oppi runs after you log out. If that needs an admin, an SSH install with no other local session stops with the exact command; any other install warns, and Oppi stops when your last session ends until someone runs `sudo loginctl enable-linger <user>`.
- **No systemd** (most containers): the installer starts `oppi serve` in the background and logs to `~/.oppi/serve.log`. Run `oppi serve` under your own supervisor to keep it running.

## More devices

Run `oppi pair` again for each device.

- **Approval.** Once a device is paired, some pairings wait for approval on a paired device: an invite or code with a lifetime over 90 seconds, a code for more than one device, a Tailscale pairing, and a pairing approved by a custom [auth module](server-admin.md#auth-module). Paired devices get **Approve New Device?** with the device's name and where it pairs from. The request lasts 2 minutes; a denial or no answer refuses the device. The host and the `oppi` CLI cannot approve a waiting device. The one exception is decided ahead of time: `oppi pair --code --preapproved` mints a code whose device pairs without approval, whatever its lifetime, for a hand-off when no one can tap Approve (an App Review account, say). Anyone with shell access to the host can run it, as they can mint a 90-second invite.
- **Alerts.** Every new device sends **New Device Paired** to the other devices that have notifications on.
- **List and revoke.** Use `oppi devices` and `oppi devices revoke <id>` on the host, or **Server Settings → Paired Devices** in the app. Revoking signs the device out at once. Any paired device can revoke any other. `oppi token rotate` revokes every device.
- **Turn off Tailscale pairing.** By default, any machine signed in to your Tailscale account can request a pairing. To stop that:

  ```bash
  oppi config set auth.tailscalePairing false
  oppi server restart
  ```

## Troubleshooting

- **The installer stopped.** The last `oppi-install: error` line names the failing step. If another program holds the server port, stop it or run `oppi config set port <n>`. On Linux, a missing `openssl` stops the service step with the message instead of waiting for a start timeout. Fix the cause and run the installer again.
- **The invite expired or was used.** Run `oppi pair` again.
- **`oppi pair` prints steps instead of a code.** The server has no address the app can pair with. Tailscale: turn on HTTPS Certificates in the admin console, then restart the server so it can switch (`oppi server restart`) and run `oppi pair`; a server from 0.59.0 or earlier, one with an explicit `host`, or a mode you set yourself needs the two commands `oppi pair` prints. Same Wi-Fi: run `oppi config set host 0.0.0.0 && oppi server restart`.
- **The app cannot reach the server.** Run `oppi status` and `oppi doctor` on the host. `oppi doctor` fails, with the same steps `oppi pair` gives, when no phone-reachable address exists and no device is paired; with paired devices it warns instead, because they keep the address they paired on. Check that the phone is on the network you paired over: an invite for the local network does not work from outside it. On macOS, check that the firewall allows `node`.
- **iOS asks for Local Network access.** Allow it; Oppi needs it to find and pair with a server on the same Wi-Fi. If it was denied, open **Settings → Privacy & Security → Local Network** on the phone and turn on **Oppi**.
