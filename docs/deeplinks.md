# Deep links

`oppi://` links pair a server or open a place in the app. An agent can print one in a reply, and other apps can open one.

| Link | Opens |
|---|---|
| `oppi://connect?v=3&invite=<payload>` | Pairs a server ([Pairing invites](#pairing-invites)) |
| `oppi://workspace?path=<path>&name=<name>&server=<fingerprint>` | **Create Workspace** with the path and name filled in; you confirm. `name` and `server` are optional. |
| `oppi://session/<session-id>[?at=<entry>]` | A session's chat. In Pi Roam, `at` is the number of an entry to open it at; the chat opens at its end when there is no such entry. |
| `oppi://thread/<session-id>` | All Sessions with that session's thread open |
| `oppi://sessions[?workspace=<id>]` | All Sessions, or one workspace's sessions. In Pi Roam, a project's page. |
| `oppi://pins` | The **Pinned** screen |
| `oppi://file?workspace=<id>&path=<path>[&worktree=<id>][#L<line>]` | A workspace file, at a line. `oppi://file?host=1&path=<absolute path>` opens a file on the server's host, and `oppi://file?session=<id>&path=<path>` a session's copy. |
| `oppi://files?workspace=<id>[&path=<folder>]` | The file browser. `oppi://files?host=1[&path=~/<folder>]` opens the server's home folder. |
| `oppi://git?workspace=<id>[&worktree=<id>]` | The workspace's Changes panel |
| `oppi://git/commit/<sha>?workspace=<id>` | One commit |
| `oppi://panel?id=<view or widget id>[&session=<id>][&workspace=<id>][&page=<path>]` | A [view](extensions/views.md) or [widget](extensions/native-ui.md#widget-panes): pass `session` for a chat view/widget beside its chat, `workspace` for a workspace view, or omit both for a server view |
| `oppi://read?session=<id>&url=<internal URL>` | A session's chat with one of its internal URLs, such as a background job's `proc://bash-3`, beside it |
| `oppi://browser?url=<percent-encoded URL>` | A web page pane. `http` or `https` only, at most 2 KiB, not a loopback host. |
| `oppi://stream/<name>` | A [live stream](live-streams.md) of the server, in its viewer |
| `oppi://thing/<id>` | A note, board or other item of a [Pi Roam](pi-roam.md) ([Links to items](#links-to-items)) |
| `oppi://terminal/rex?session=<id>&block=<id>` | A Rex pane ([Terminal links](#terminal-links)) |

Use lowercase parameter names and percent-encode query values. On a wide window, most of these open in a pane beside the main one; on iPhone they open full screen.

## Pane links

Session, thread, `sessions`, `file`, `files`, `panel`, `browser`, `stream`, and `thing` links each name one place a pane can show. They accept an optional `server=<fingerprint>` (`sha256:<hash>` or `<hash>`).

- Without `server`, a link tapped in a chat opens on that chat's server. A link from outside Oppi opens on the server that has the session, or the active server.
- An unknown or repeated parameter, a fragment other than a file's `#L<line>`, a username, or a port makes the link invalid. Oppi says so and opens nothing.
- A link to a server this device has not paired, or to a workspace that no longer exists, opens a pane that says so. A `thing` link to such a server shows a short notice instead.
- If the server is not reachable yet, Oppi keeps the link for up to 10 minutes and opens it when the server connects.

## Links to items

- Without `server`, a link tapped in a chat asks that chat's server alone. Any other asks every paired server and opens on the one that has the item.
- Oppi first asks the server where the item lives. While that chat, project or server is [locked](privacy.md), the item's name does not show.
- A link from another app or a web page asks before it opens, such as "Open Board on Orchard?".

## Pairing invites

```bash
oppi pair --host <hostname-or-ip>
oppi pair --json    # the invite URL plus the server fingerprint
```

The QR code and the printed link carry the same signed invite: the server's address, a one-time pairing token, and the server's identity fingerprint. The app verifies the signature before it pairs.

- Treat an invite as a secret until it is used or expires ([Pair a device](onboarding.md#pair-a-device) gives its lifetime).
- Running `oppi pair` again replaces the pending invite.

## Workspace links

A workspace link only opens the create form. `server` must match a paired server's fingerprint. Without it, Oppi uses the only paired server, or shows a notice when there are several.

## Terminal links

`oppi://terminal/rex?session=<id>&block=<id>` takes Rex's `session_id` and `block_id` as `rex split --json` prints them. It opens that pane on the saved SSH host for the server the link came from, or over Tailscale for a Rex added by name ([Rex](terminal.md#rex)). It never types or runs anything.

## Links in replies

- `oppi://session/<id>` opens the session on top of the chat; Back returns.
- `history://<id>` and `agent://<id>` open that session. `proc://<id>` opens that background job's output beside the chat. `mcp://` and `ssh://` cannot be opened.
- `http://` and `https://` links follow **Settings → General → Open Links**. An address of your own Pi Roam opens its item, chat or project in Oppi instead; one that names nothing Oppi can open goes to the browser.
