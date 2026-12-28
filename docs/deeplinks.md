# Deep links

`oppi://` links open a place in the app. An agent can put one in a reply, and other apps can open one.

| Link | Opens |
| --- | --- |
| `oppi://session/<id>[?at=<entry>]` | A chat. On Pi Roam, `at` is an entry number |
| `oppi://thing/<id>` | A note, board or other Pi Roam item |
| `oppi://sessions[?workspace=<id>]` | All sessions, or a project's page |
| `oppi://pins` | The **Pinned** screen |
| `oppi://file?session=<id>&path=<path>` | A file in a chat |
| `oppi://file?workspace=<id>&path=<path>[#L<line>]` | A project file, at a line |
| `oppi://files?workspace=<id>[&path=<folder>]` | The file browser |
| `oppi://git?workspace=<id>` | The Changes panel |
| `oppi://git/commit/<sha>?workspace=<id>` | One commit |
| `oppi://browser?url=<encoded URL>` | A web pane: `http` or `https`, at most 2 KiB, not a loopback host |
| `oppi://terminal/rex?session=<id>&block=<id>` | A [Rex](terminal.md#rex) pane |
| `oppi://connect?v=3&invite=<payload>` | Pairs an Oppi server |

Use lowercase parameter names and percent-encode values. In a wide window, most open beside the main pane.

## Rules

- Session, `sessions`, `file`, `files`, `browser` and `thing` links take an optional `server=<fingerprint>`. Without it, a link in a chat opens on that chat's server.
- An unknown or repeated parameter, another fragment, a username or a port makes the link invalid, so Oppi opens nothing.
- A link to an item from another app or web page asks before opening. A locked item's name isn't shown.
- A terminal link never types or runs anything.
- In replies, `http` and `https` links follow **Settings → General → Open Links**, but a link to your own Pi Roam opens its item in Oppi.

An Oppi server has more links for its views, streams and workspaces: [the full list](https://github.com/duh17/oppi/blob/dbda43550cad04b3afc6397404e08e5b93207efa/docs/deeplinks.md).
