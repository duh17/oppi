<p align="center">
  <img src="docs/images/app-icon.png" width="128" height="128" alt="Oppi" />
</p>

<h1 align="center">Oppi</h1>

<p align="center">
  <a href="https://pi.dev/roam">Pi Roam</a> on your iPhone and iPad.<br />
  <a href="https://apps.apple.com/app/id6759307154">App Store</a> · <a href="https://testflight.apple.com/join/Sqvvyhwk">TestFlight beta</a> · <a href="docs/demo/">Pictures</a>
</p>

<p align="center">
  <a href="docs/demo/"><img src="docs/demo/oppi-on-pi-roam.webp" width="720" alt="Oppi on an iPhone and an iPad mini, with Pi Roam: a chat with a chart, an agent's question with three pictures to choose from, and a board shared with the agent." /></a>
</p>

Oppi is the iPhone and iPad app for [Pi Roam](https://pi.dev/roam). It is an independent open-source project, not made by Earendil, the maker of Pi and Pi Roam. There are many clankers, and this one is mine.

Your projects and chats are kept on your own computer, which sends what an agent needs to the model provider you use. From the phone you follow the work, answer your agents' questions, steer or stop them, and start something new.

## Start with Pi Roam

You need Pi Roam 1.10 or newer on a Mac or Linux computer, [Tailscale](https://tailscale.com) on that computer and on the phone, or an HTTPS address of your own, and the Oppi app. In a chat in your Pi Roam, write:

```text
Install the plugin npm:oppi-roam and set up Oppi on my phone.
```

The agent says what is still missing and opens a card with the code to scan. The page **Settings → Oppi** in Pi Roam does the same without an agent. [Oppi for Pi Roam](docs/pi-roam.md) has each step, the plugins for schedules, saved agents, other chats and the canvas you share with your agent, what is not there yet, and [a part for agents](docs/pi-roam.md#for-agents).

## Oppi server

**Using Pi Roam? You don't need this:** install `npm:oppi-roam` there, as above.

Oppi also has a server of its own, which came before the plugin. It is being retired step by step, and its work goes on in the plugins for Pi Roam. If you run one, it keeps working, and 0.61.0 is its last planned version ([update](docs/server-admin.md#update)). App 1.3.0 is the last that works with it. New things come to Pi Roam, so start there if you are new. [I have an Oppi server](docs/pi-roam.md#i-have-an-oppi-server) says what changes when you add Pi Roam (nothing in your server) and what doesn't come along.

`oppi-server` runs on your Mac or Linux machine and embeds the [Pi](https://github.com/earendil-works/pi) SDK, which executes tools, streams events, and serves standard Pi extension UI. Pi still owns extension behavior, tools, providers, and session files. The app connects over authenticated HTTPS/WSS (Tailscale supported), shows Pi's messages and tool calls, and draws extension prompts, confirmations, editor requests, status, widgets, and plugin views as native cards, sheets, and drawers. The [`oppi-mirror`](docs/oppi-mirror.md) extension mirrors a Pi session you run in a terminal into Oppi.

### Install the server

You need a Mac or Linux machine that stays on ([requirements](docs/onboarding.md)), with `openssl` on Linux for the self-signed certificate. [Sandbox workspaces](docs/sandbox.md) also need QEMU.

1. The quick path is [Tailscale](https://tailscale.com): with the server's machine on your tailnet, turn on **HTTPS Certificates** in the [admin console under DNS](https://login.tailscale.com/admin/dns). Oppi has its own in-app Tailscale connection, so the phone needs no Tailscale app. The same Wi-Fi, WireGuard, and a public HTTPS URL also work ([Reach the server from the phone](docs/onboarding.md#reach-the-server-from-the-phone)).
2. Install the server:

   ```bash
   curl -fsSL https://raw.githubusercontent.com/duh17/oppi/main/install.sh | sh
   ```

   The installer runs as your user and never asks for `sudo`. It uses Node.js 22.19+ from your `PATH` or downloads Node.js 22, starts Oppi as a background service, and prints a pairing QR code when the phone can reach the server. Run it again to upgrade. [Install](docs/onboarding.md#install) lists what it changes.
3. In the app, open **I Have an Oppi Server** and choose **Scan QR Code**. An invite works once and expires after 90 seconds: `oppi pair` prints a new one or, when the server has no address the phone can reach, the steps to give it one. [Pair a device](docs/onboarding.md#pair-a-device) lists the other ways to pair.
4. Connect a model provider in **Server Settings → Providers**. The background service does not read your shell's environment: set an API key variable such as `ANTHROPIC_API_KEY` with `oppi config set runtimeEnv.ANTHROPIC_API_KEY <key>`, then run `oppi server restart` ([Connect a model provider](docs/onboarding.md#connect-a-model-provider)).

Other ways to install:

- **From the app:** **I Have an Oppi Server → Set Up a Computer** runs the same installer over SSH on a machine on your tailnet, then pairs the phone ([Install from the app over SSH](docs/onboarding.md#install-from-the-app-over-ssh)).
- **With npm,** when you manage Node.js 22.19+ yourself: `npm install -g oppi-server`, then `oppi server install` for the background service. `oppi serve` runs the server in the foreground instead and prints the QR code when the phone can reach the server; keep it running while you pair.
- **From source or with Docker:** [server/README.md](server/README.md).

### Commands

Run `oppi` on the server's machine. It uses the owner credentials that setup created, so it works before you pair a phone.

```bash
oppi pair [--host <h>] [--ttl <d>]           # new pairing QR + invite link
oppi status | doctor                         # server status and environment checks
oppi server install|status|restart|uninstall # background service (launchd / systemd)
oppi serve [--host <h>]                      # run the server in the foreground
oppi config show|get|set|validate            # inspect and edit config
oppi update                                  # update a global npm install
oppi uninstall                               # remove Oppi and everything it added
```

`--host` takes a hostname or IP only; pass it to pair through the Tailscale VPN app or another address ([Reach the server from the phone](docs/onboarding.md#reach-the-server-from-the-phone)). `oppi --help`, `oppi <command> --help`, and `oppi <noun> help --json` print the full reference, and [server/README.md](server/README.md#commands) groups every command. [Running the server](docs/server-admin.md) covers config, voice backends, updates from the phone, and uninstalling.

## Docs

[docs/index.md](docs/index.md) lists every page. With Pi Roam: [set it up](docs/pi-roam.md), [use it](docs/using-pi-roam.md), [how the plugin behaves](pi-extensions/oppi-roam/README.md), and [your own plugin in the app](pi-extensions/oppi-roam/docs/plugins.md). With an Oppi server: [Get started](docs/onboarding.md); most other pages describe that. [Sessions](docs/sessions.md): start a session from the app, Control Center, the Action Button, Spotlight, Siri, Shortcuts, or the share sheet, steer it while it works, and review what it changed. [Settings](docs/settings.md) lists every screen, including [Edit with Oppi](docs/settings.md#edit-with-oppi): describe a change to an Agent, schedule, workspace, or theme, and a session makes it. [Extensions in Oppi](docs/extensions/index.md) is for authors of extensions for an Oppi server.

## Contributing

Read [CONTRIBUTING.md](CONTRIBUTING.md) before you open a pull request. [dev/README.md](dev/README.md) indexes the contributor docs (architecture, networking, telemetry, testing). [server/README.md](server/README.md) covers server development, [server/docs/](server/docs/) the config schema, dictation, voice replies, model selection, and session trees, and [protocol/README.md](protocol/README.md) the protocol snapshots. See also the [changelog](CHANGELOG.md) and the [security policy](SECURITY.md).

## License

[MIT](LICENSE)
