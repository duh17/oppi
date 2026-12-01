# Panes and keyboard

On iPad, and in any window wide enough, Oppi shows several things side by side: a chat with its files, a diff, a web page, a terminal. On iPhone, and in a narrow window, the same things open as sheets or full screen, one at a time.

## The column beside a chat

**Files**, **Git**, **Outline**, **Context**, **Share Session**, and any file or commit you tap in the chat open in one column beside it.

- Drag the divider to resize the column. Oppi keeps the width for each kind of content.
- Double-tap the divider for the default width.
- Drag the divider to the window's leading edge to fill the window, or to the trailing edge to close the column.

A chat's views open there too. A plugin can add a view to a chat ([chat views](extensions/plugins.md#chat-views)): a pill by the composer, beside the other pills. Tap the pill to open the view in a drawer above the composer, and tap it again to close the drawer. The button at the end of the page's first header moves the view to the column (on iPhone it opens it full screen); there, a view that can be pinned has **Pin** in the page's **…** menu, which adds it to **Pinned**. A view made to open in a pane opens in the column when you tap its pill.

A workspace's **Files** screen works the same way: the folder list and the open file are two panes.

## Split panes

⌘D splits the focused pane to the right and ⇧⌘D splits it down. A new pane offers **Sessions**, **Files**, **Terminal**, **Rex**, and **Web Page**, for the features the server has on.

With more than one pane, each has a **…** button under its bar:

- Tap it for the pane menu: **Pin**, **Zoom**, **Split Right**, **Split Down**, **Collapse**, **Move**, **Hidden Panes**, **Reset Panes**, and **Close Pane**.
- Drag it onto another pane's edge to move the pane there, or onto its middle to swap the two.
- **Zoom** fills the window with that pane. **Restore** (or Escape) brings the others back.
- Drag a divider past a pane to collapse it to a strip. Tap the strip to bring the pane back.

Panes that cannot all fit move to **Hidden Panes**. After you close, move, or reset panes, **Undo** shows for a few seconds. Oppi restores your panes when it relaunches.

In a window too narrow for two panes, one pane shows at a time. A chip under its bar says which ("Files · 2 of 3"): tap it for the list, or swipe it for the next pane.

## Where links open

On a wide window, a link you tap in a chat opens beside it: a file in the column, a folder in **Files**, and a web page in a web page pane. A pane that already shows that kind of thing takes it. Chats and terminals are never replaced.

**Settings → Panes** sets where each kind of new pane opens (**Terminal**, **Files**, **Web**, **Sessions**): **Automatic** (right in landscape, below in portrait), **Right**, or **Below**. Terminal starts at **Below**.

Touch and hold a file or folder link, a file row, or a file pill for **Open Here**, **Open in New Pane to the Right**, **Open in New Pane Below**, and **Open in Pane**. A web link offers the two new panes, **Copy Link**, and **Share…**.

## Web page panes

**Web Page** opens a pane with an address field, Back, Forward, and Reload, plus **Share** and **Open in Safari**.

- An address without a scheme opens with `https://`. If that fails, Oppi tries `http://` once and marks the page as not secure.
- Oppi never opens a paired server's own address there and never skips certificate checks.
- Pages use their own website data store, apart from Safari's ([Privacy](privacy.md)).

A server can turn web page panes off ([Features](settings.md#features)); web links then open in a sheet.

## Keyboard

With a hardware keyboard, these commands are in the iPad menu bar and in the list you see when you hold ⌘.

| Keys | Command |
|---|---|
| ⌘N | New Session (opens Quick Session) |
| ⌘, | Settings |
| ⌘W | Close: ends a search, then closes the top sheet, then the chat's side column |
| ⌃⌘S | Show or hide the sidebar |
| ⇧⌘P | Show **Pinned** |
| ⇧⌘L | Show or hide the file tree in a workspace's **Files** |
| ⌥⌘1 to ⌥⌘4 | Show or hide **Files**, **Git**, **Outline**, **Context** |
| ⌘. | Stop Response |
| ⌘L | Focus Composer |
| ⇧⌘] and ⇧⌘[ | Next and previous session |
| ⌘F | Find in a Markdown or Org file; elsewhere, search the screen in front |
| ⌘D and ⇧⌘D | Split Right and Split Down |
| ⌥⌘ arrows | Focus the pane in that direction |
| ⌃⌘1 to ⌃⌘8 | Focus the first to eighth pane |
| ⌥⇧⌘ arrows | Move the focused pane |
| ⌃⌘ arrows | Move the divider beside the focused pane |
| ⌃⌘= | Give every pane an equal share |
| ⇧⌘↩ | Zoom the focused pane, or restore the others |

The [code editor](viewers.md#edit-files) and the [terminal](terminal.md#hardware-keyboard) have their own keys.

To let an agent propose an arrangement of panes, see [Pane layouts](layouts.md).
