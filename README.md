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

Oppi is a native iPhone and iPad client for [Pi Roam](https://pi.dev/roam). It's my take on how Pi Roam should feel on a phone.

- Chats with native rendering: Markdown, tables, math, charts, diagrams, maps, 3D models, diffs, audio and video
- A file browser with [viewers for code, CSV, PDF, EPUB, Org and more](docs/viewers.md)
- Git changes, with comments on lines that go back to your agent
- Dictation on the device, or through your own dictation server
- Alerts when an agent needs an answer, and Face ID for approvals
- Pi Roam's canvas, and pages from your plugins
- An [SSH terminal](docs/terminal.md) with tmux, Herdr and [Rex](https://www.superlogical.com/rex/docs/), which works without Pi

Oppi used to come with its own self-hosted server, built on Pi Durable and the Pi SDK. Now that Pi Roam is out, it can replace most of that server, almost half a million lines of code. I'm extremely happy about that.

Projects and chats stay on your computer, which sends what an agent needs to the model provider you chose. Alerts are sealed so only your device can read them. [What goes where](docs/privacy.md#pi-roam)

## Set it up

You need:

- [Pi Roam](https://pi.dev/roam) 1.10 or newer on a Mac or Linux computer
- [Oppi from the App Store](https://apps.apple.com/app/id6759307154) on an iPhone or iPad
- [Tailscale](https://tailscale.com) on both so your phone finds your computer, or an HTTPS address of your own

Then ask your agent in a Pi Roam chat:

```text
Install the plugin npm:oppi-roam and set up Oppi on my phone.
```

It checks what is missing, tells you what to do, and opens a card with a code. Scan it with Oppi, and your projects show up on your phone. If you'd rather do it by hand, open **Settings → Oppi** in Pi Roam. [Every step, and what can go wrong](docs/pi-roam.md)

A paired phone can do what you can do in Pi Roam, so only pair phones that are yours.

## Optional plugins

- [oppi-schedule](pi-extensions/oppi-schedule/README.md): work that starts by itself at the times you set
- [oppi-agents](pi-extensions/oppi-agents/README.md): agents you save with their own role, model, and tools

## Docs

- [Using Oppi with Pi Roam](docs/using-pi-roam.md): finding your way around the app
- [How the plugin behaves](pi-extensions/oppi-roam/README.md): what it changes, what leaves your computer, and how to remove it
- [What Oppi can open and draw](docs/viewers.md)
- [Your own plugin in the app](pi-extensions/oppi-roam/docs/plugins.md)
- [All pages](docs/index.md)

**Still on an Oppi server?** It keeps working. Server 0.61.0 is its last planned version, and app 1.3.0 is the last that works with it. [What this means for you](docs/pi-roam.md#i-have-an-oppi-server) · [Run the server](docs/onboarding.md) · [Its commands](server/README.md#commands)

## Contributing

Read [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request. [dev/README.md](dev/README.md) indexes the contributor docs (architecture, networking, telemetry, testing). For server development and protocol snapshots, see [server/README.md](server/README.md), [server/docs/](server/docs/) (config schema, dictation, voice replies, model selection, session trees), and [protocol/README.md](protocol/README.md). See also the [changelog](CHANGELOG.md) and the [security policy](SECURITY.md).

## License and thanks

[MIT](LICENSE). Oppi is an independent project. [Pi and Pi Roam](https://github.com/earendil-works/pi) are made by Earendil.
