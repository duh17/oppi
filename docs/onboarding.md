# Get started

Install the Oppi server on a Mac or Linux machine, connect a model provider, and pair your iPhone or iPad.

You need:

- A Mac, or a Linux machine with glibc (x64 or arm64), that stays on while you use Oppi. On Alpine and other musl systems, install Node.js 22.19+ from the package manager first.
- `curl` or `wget`, and `tar`.
- Oppi on your iPhone or iPad.

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/duh17/oppi/main/install.sh | sh
```

The installer runs as your user and never asks for `sudo`. It:

1. Uses `node` 22.19 or newer from your login shell's `PATH`, or downloads Node.js 22 from nodejs.org into `~/.oppi/runtime/node`.
2. Installs the `oppi-server` npm package in `~/.oppi/install`, links `oppi` into `~/.local/bin`, and adds that directory to `PATH` in your shell profile if it is missing.
3. Installs a background service: a LaunchAgent on macOS, a systemd user service on Linux.
4. Prints a pairing QR code when it runs in a terminal and no device is paired.

Server data (config, TLS, paired devices, sessions) lives in `~/.config/oppi`. Run the same command again to upgrade or repair; it keeps the release it replaces in `~/.oppi/install/releases` for a manual rollback. [`oppi uninstall`](server-admin.md#uninstall) removes all of it.

Options go after `sh -s --`:

| Option | Effect |
|---|---|
| `--version <spec>` | Install that `oppi-server` version, tag, or range instead of the latest. |
| `--no-service` | Skip the background service and start `oppi serve` in the background. It does not start again after a reboot. |
| `--non-interactive` | Never prompt. Without it, the installer asks before it edits your shell profile. |
| `--no-profile` | Do not edit your shell profile. Run `oppi` as `~/.oppi/bin/oppi`, or add the directory to `PATH` yourself. |

If you already manage Node.js, `npm install -g oppi-server` followed by `oppi server install` gives the same service. To run from a source checkout, see [server/README.md](../server/README.md).

### Install from the app over SSH

The app can run the installer for you. In onboarding choose **Set Up a Computer** (later: **Settings → Tailscale**), sign in to Tailscale, choose **Set Up a Mac or Linux Computer**, pick the machine, and sign in over SSH (Remote Login on a Mac, `sshd` on Linux). **Install & Start Oppi** runs the same installer and then pairs this device. The app asks before the installer adds a line to your shell profile.

## Connect a model provider

Sessions need at least one Pi model provider on the server.

- **In the app:** open **Server Settings → Model Providers** and sign in with a provider account or enter an API key. The server stores it in Pi's `~/.pi/agent/auth.json`.
- **Already using Pi on this machine:** providers you signed in to with Pi's `/login` work as they are.
- **Environment variables:** the background service does not read your shell profile. Set the variable in the server config, where it is stored in plain text, and restart:

  ```bash
  oppi config set runtimeEnv.ANTHROPIC_API_KEY <key>
  oppi server restart
  ```

## Pair a device

1. On the server, run `oppi pair`. It prints a QR code and an `oppi://connect` invite link.
2. In Oppi, choose one:
   - **Scan QR Code** reads the code.
   - **Enter manually** takes the invite link, the QR code's contents, or the output of `oppi pair --json`.
   - **Set Up a Computer** signs in to Oppi's in-app Tailscale connection and pairs over SSH. It does not install the Tailscale VPN app.
3. Confirm that you trust the server. With **Settings → Privacy & Security → Confirm New Servers** on, iOS asks for Face ID, Touch ID, or the passcode first.

Oppi then opens **All Sessions**. A server with no workspaces opens **Create Workspace**. Next: [Sessions](sessions.md).

An invite works once and expires after 90 seconds. `oppi pair --ttl <duration>` (for example `--ttl 10m`, up to 30 days) makes a longer one. If pairing fails after it started, make a new invite; do not reuse the old one.

## Reach the server from the phone

| Network | Works when | Pair with |
|---|---|---|
| Same Wi-Fi | The server listens on the local network. It does not by default: run `oppi config set host 0.0.0.0` and restart. | `oppi pair` |
| Tailscale | The phone and the server are on the same tailnet, through Oppi's in-app connection or the Tailscale app. | **Set Up a Computer**, or `oppi pair --host <name>.ts.net` |
| Public HTTPS URL | A reverse proxy you run serves Oppi at a public hostname. | `oppi pair` after setting `publicUrl` ([Reverse proxy](server-admin.md#reverse-proxy)) |

- `--host` takes a hostname or IP only, with no scheme or port.
- A `*.ts.net` name needs Tailscale TLS, because iOS rejects a self-signed certificate on a Tailscale name. Enable HTTPS certificates for your tailnet, then:

  ```bash
  oppi config set tls.mode tailscale
  oppi server restart
  oppi pair --host <your-host>.ts.net
  ```

  On its first start the server chooses Tailscale TLS by itself when `tailscale cert` can issue a certificate, and a self-signed certificate otherwise.
- When the macOS firewall asks whether `node` may accept incoming connections, choose **Allow**.

## Keep it running

```bash
oppi server status     # installed, running, runtime, data dir
oppi server restart    # after config changes
oppi server stop
oppi server uninstall  # the service only
```

- **macOS:** the LaunchAgent `dev.chaosdonkey.oppi` starts Oppi at login and restarts it after a crash. Logs go to `~/.config/oppi/server.log`; finished days are kept beside it for 14 days.
- **Oppi on the Mac:** the Mac app carries its own server. **Settings → Server on This Mac → Turn On** adds it to **System Settings → General → Login Items**, where it starts at login and keeps running after you quit the app; it uses the same `~/.config/oppi` data and log. If macOS shows **Needs Approval**, choose **Open Login Items** and turn Oppi on there. One server runs per Mac: while `oppi server install` has set up the LaunchAgent above, the page shows **CLI Server Installed** and the app uses that server. To move to the app's server, run `oppi server uninstall`, then **Turn On**. Grant **Full Disk Access** to `Oppi.app/Contents/Helpers/bun` once if sessions need protected folders such as the Photos library; the grant lasts across app updates installed at the same place.
- **Linux:** the systemd user service restarts Oppi after a crash. Logs: `journalctl --user -u oppi`. The installer turns on lingering (`loginctl enable-linger`) so Oppi runs after you log out. If that needs an admin, the installer says so, and Oppi stops when your last session ends until someone runs `sudo loginctl enable-linger <user>`.
- **No systemd** (most containers): the installer starts `oppi serve` in the background and logs to `~/.oppi/serve.log`. Run `oppi serve` under your own supervisor to keep it running.

## More devices

Run `oppi pair` again for each device.

- **Approval.** Once a device is paired, some pairings wait for approval on a paired device: an invite with a lifetime over 90 seconds, a Tailscale pairing, and a pairing approved by a custom [auth module](server-admin.md#auth-module). Paired devices get **Approve New Device?** with the device's name and where it pairs from. The request lasts 2 minutes; a denial or no answer refuses the device. The host and the `oppi` CLI cannot approve, so an agent on the host cannot let a device in.
- **Alerts.** Every new device sends **New Device Paired** to the other devices that have notifications on.
- **List and revoke.** Use `oppi devices` and `oppi devices revoke <id>` on the host, or **Server Settings → Paired Devices** in the app. Revoking signs the device out at once. Any paired device can revoke any other. `oppi token rotate` revokes every device.
- **Turn off Tailscale pairing.** By default, any machine signed in to your Tailscale account can request a pairing. To stop that:

  ```bash
  oppi config set auth.tailscalePairing false
  oppi server restart
  ```

## Troubleshooting

- **The installer stopped.** The last `oppi-install: error` line names the failing step. If another program holds the server port, stop it or run `oppi config set port <n>`. Fix the cause and run the installer again.
- **The invite expired or was used.** Run `oppi pair` again.
- **The app cannot reach the server.** Run `oppi status` and `oppi doctor` on the host. Check that the phone is on the network you paired over: an invite for the local network does not work from outside it. On macOS, check that the firewall allows `node`.
