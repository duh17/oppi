<p align="center">
  <img src="docs/images/app-icon.png" width="128" height="128" alt="Oppi" />
</p>

<h1 align="center">Oppi</h1>

<p align="center">
  <a href="https://pi.dev/roam">Pi Roam</a> on your iPhone and iPad.<br />
  <a href="https://apps.apple.com/app/id6759307154">App Store</a> · <a href="https://testflight.apple.com/join/Sqvvyhwk">TestFlight beta</a> · <a href="docs/demo/">Demo</a>
</p>

<p align="center">
  <a href="docs/demo/"><img src="docs/demo/mac-and-iphone-loop.webp" width="720" alt="A widget asked for on a Mac is used on an iPhone, and its sliders move on both. Then rows drawn with a finger on the iPhone appear on the Mac, and the agent adds the water and the gate on both." /></a><br />
  <b><a href="docs/demo/">More pictures and films</a></b>
</p>

Oppi is a native iPhone and iPad client for [Pi Roam](https://pi.dev/roam), my take on how I want it to work on a phone.

- Native chat rendering: Markdown, tables, math, charts, diagrams, maps, 3D models, diffs, audio and video
- File browser with [viewers for code, CSV, PDF, EPUB, Org and more](docs/viewers.md)
- Git changes, with line comments back to your agent
- On-device dictation, or your own dictation server
- Alerts when an agent needs an answer, and Face ID for approvals
- Pi Roam's canvas and plugin pages
- [SSH terminal](docs/terminal.md) with tmux, Herdr and [Rex](https://www.superlogical.com/rex/docs/) (works without Pi)

Oppi used to come with its own server. Pi Roam can replace most of that server, almost half a million lines of code. I'm very happy about that.

## What it looks like

| A chat, on both | A question, answered with a tap |
| --- | --- |
| [![The same chat with a chart on a Mac and an iPhone](docs/demo/chat-on-both.webp)](docs/demo/) | [![A question with three pictures to choose from, on a Mac and an iPhone](docs/demo/question-on-both.webp)](docs/demo/) |
| **Changes, with your comments** | **Charts, maps, 3D and pages, drawn in the app** |
| [![A diff with a comment on a line, on a Mac and an iPhone](docs/demo/changes-on-both.webp)](docs/demo/) | [![A map, a 3D rocket, a flow chart and a page with a slider on iPhones](docs/demo/draws.webp)](docs/demo/) |

[See the demo page](docs/demo/) for the films, the iPhone tour and the rest.

## Set it up

You need:

- [Pi Roam](https://pi.dev/roam) 1.10 or newer on a Mac or Linux computer
- [Oppi](https://apps.apple.com/app/id6759307154)
- [Tailscale](https://tailscale.com) on both, or an HTTPS address of your own

Ask your agent in a Pi Roam chat:

```text
Install the plugin npm:oppi-roam and set up Oppi on my phone.
```

It checks what's missing and opens a code to scan. Or set it up by hand in Pi Roam under **Settings → Oppi**. [Setup guide](docs/pi-roam.md)

A paired phone can do what you can do in Pi Roam, so only pair your own.

## Optional plugins

- [oppi-schedule](pi-extensions/oppi-schedule/README.md): work that starts by itself at the times you set
- [oppi-agents](pi-extensions/oppi-agents/README.md): saved agents with their own role, model, and tools

## Docs

- [Using Oppi with Pi Roam](docs/using-pi-roam.md)
- [The oppi-roam plugin](pi-extensions/oppi-roam/README.md)
- [Viewers](docs/viewers.md)
- [Your own plugin](pi-extensions/oppi-roam/docs/plugins.md)
- [Privacy](docs/privacy.md)
- [All docs](docs/index.md)

If you still run an [Oppi server](docs/pi-roam.md#i-have-an-oppi-server), 0.61.0 is its last planned version and app 1.3.0 is the last that works with it.

## Contributing

Read [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request, and check [dev/README.md](dev/README.md) for contributor docs. See also the [changelog](CHANGELOG.md) and [security policy](SECURITY.md).

## License

[MIT](LICENSE). Oppi is an independent project. [Pi and Pi Roam](https://github.com/earendil-works/pi) are made by Earendil.
