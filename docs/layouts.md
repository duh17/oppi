# Pane layouts

A pane layout is a small JSON document that arranges Oppi's panes: for example a chat beside a file, with a chat view or widget above it. An agent writes one to offer you an arrangement for the next step.

**Status:** the server reads, checks, and lists layout files, and agents can write and check them. The app does not open layouts yet, so a layout changes nothing on screen for now.

A layout only opens screens. It never runs a command, edits a file, sends a message, or connects a terminal.

## For agents

Offer a layout when the owner will want to see several things at once for the next step, such as the chat, the diff, and the file under review. Offer each arrangement once; the owner decides.

The app does not show layout cards or open layouts yet. Write and check layouts as below, but do not tell the owner a card will appear or that one tap opens it; say what the layout arranges, and link the file.

There are two ways to offer one:

- **A one-off arrangement:** put the JSON in your reply as a fenced code block whose info string is exactly `oppi-layout`. Nothing is written to disk.
- **A layout to reuse or share:** write it to `.oppi/layouts/<name>.json` at the top of the checkout you work in, with your `write` or `edit` tool, and link the file when you mention it. The server records only a `write` or `edit` as a proposal; a file written by a shell command is listed but never proposed.

Check a layout before you offer it:

```bash
oppi layout check .oppi/layouts/review.json
oppi layout check - < draft.json        # the JSON of an oppi-layout block, on stdin
```

A complete layout:

```json
{
  "v": 1,
  "title": "Review auth fix",
  "root": {
    "split": "row",
    "weights": [0.42, 0.58],
    "children": [
      { "pane": "chat", "chat": "self" },
      {
        "split": "column",
        "children": [
          { "pane": "agents", "panel": "widget:subagents" },
          { "pane": "code", "file": "server/src/storage/device-auth.ts", "line": 208 }
        ]
      }
    ]
  },
  "focus": "chat"
}
```

Each leaf has a `pane` id and exactly one of these content fields:

| Field | Value | The pane shows |
| --- | --- | --- |
| `chat` | `"self"` or a session id | `"self"` is the chat the layout is opened from |
| `file` | A path relative to the checkout, or an absolute path; optional `line` | The file, scrolled to the line |
| `panel` | A [chat view](extensions/views.md#chat-views) or widget id, like `widget:subagents`; optional `session` (`"self"` when absent) | That view or widget |
| `git` | `"status"` or a commit sha | Git status, or one commit |
| `web` | An `http` or `https` URL | The page |
| `terminal` | `{ "rex": block }`, `{ "hc": terminal }` or `{ "ssh": saved host }` | A terminal |

Limits: at most 8 leaves, splits at most 3 deep, a title of at most 60 characters, a pane name of at most 24, and 16 KiB for the whole document. Use relative paths: an absolute path works only on the machine it names. A `web` URL must not name loopback (`localhost`, `127.0.0.1`, `::1`), because loopback is a different machine on the phone than on the Mac.

## The document

A document has four required fields: `v` (the version, `1`), `title`, `root` (a split or a leaf), and `focus` (the `pane` that takes focus). The JSON Schema is [`protocol/layout.schema.json`](../protocol/layout.schema.json).

- **A split** is `{ "split": "row" | "column", "children": [...], "weights": [...] }`. `row` places children left to right, `column` top to bottom. A split has 2 to 8 children. `weights` is optional: one positive number per child.
- **A leaf** is `{ "pane": id, "name": text, <one content field> }`. `pane` is 1 to 24 lowercase letters, digits, and `-`, unique in the document. `name` is optional.
- A relative `file` path, and a `git` leaf, read from the checkout of the chat that opens the layout. A relative path must not contain `..` or start with `~`.

- An unknown field is ignored, and `oppi layout check` warns about it. A leaf with only unknown fields is a leaf of a newer kind: it keeps its place and shows "Needs a newer Oppi".
- A layout with `v` above 1 needs a newer Oppi and is never opened. A missing or invalid `v`, and a leaf with two content fields or none, are problems.

## Layout files

Layout files live in `.oppi/layouts/` at the top of a workspace checkout: the workspace's folder and each of its worktrees.

- A file name is 1 to 48 characters from lowercase letters, digits, `_`, and `-`, starting with a letter or digit, plus `.json`. Other names are ignored.
- The first 64 files by name are read. A file over 16 KiB is refused.
- `.oppi` and `.oppi/layouts` must be real folders, not links.

## `oppi layout check`

`oppi layout check <file>` validates a layout file, and `oppi layout check -` reads one from stdin. It needs no server and changes nothing. A problem prints the JSON path, what is wrong, and what is allowed there, and the command exits 1. An unknown field, an absolute path, or a file that does not exist yet is a warning. `--json` writes the result as data.

`oppi layout guide` prints the [For agents](#for-agents) section of this page.
