# Shared Canvas

A canvas in each of your Pi Roam chats, for the Oppi app on iPhone and iPad. You draw on it with Apple Pencil or a finger, and your agent sees it and draws on it too. It is Pi Roam's own board, so everybody who has it open sees it live, on the desktop as well.

Pictures: [the canvas](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-canvas/pictures/canvas.png), [where it is in a chat](https://github.com/duh17/oppi/blob/main/pi-extensions/oppi-canvas/pictures/menu.png).

## What you need

- Pi Roam 1.10 or newer, running.
- The plugin [Oppi](https://www.npmjs.com/package/oppi-roam) (`oppi-roam`), in the same version, in the same Pi, and a phone or tablet paired with it.
- The Oppi app 1.3 or newer, on iOS or iPadOS 26.2 or newer.
- Pi Roam's own pages in the app, which are off at first: [turn them on](#turn-it-on). Without them the app offers no canvas.

## Install

```sh
pi-roam plugin install npm:oppi-roam
pi-roam plugin install npm:oppi-canvas
```

If it answers "npm isn't available to this Pi", your Pi Roam was installed without npm. Take the download instead: [its commands](https://github.com/duh17/oppi/blob/main/docs/pi-roam.md#when-pi-roam-has-no-npm).

**First step:** [turn it on](#turn-it-on). Read there first what you allow with it.

**It works when** you open a chat in the app, tap **+**, then **Shared Canvas**, and what you draw there shows on the same board in Pi Roam on your computer.

## Turn it on

The canvas is a page of Pi Roam's own, and `oppi-roam` shows those in the app only when you say so. Write it in the file `oppi.mobile.json` in Pi Roam's config folder; `pi-roam paths` says where that is. If you have no such file, make it:

```json
{ "pages": true }
```

If you have one, add `"pages": true` to what stands there. The address of your paired phone stays as it is. Pi Roam reads the file as you save it. If **Shared Canvas** isn't behind **+** then, leave the chat and open it again.

**What you allow with it:** more than a canvas. Such a page is signed in as you and can do in Pi Roam what you can do on this computer. It opens only for a phone you paired. [What it keeps out, and what not](https://github.com/duh17/oppi/tree/main/pi-extensions/oppi-roam#pi-roams-own-pages-in-the-app).

## In a chat

**Shared Canvas** opens the board that lives in this chat: the newest, if there are several. The first tap makes one, named after the chat. The chat's other boards are in the app's menu, and so is **Clear the board…**, if you may clear it. What the tools along the top do isn't there a second time. Who may not make a board there sees none offered, unless there is one to open.

To have the agent look at it, choose **Send to Chat** in the app's menu: with your next message there, the agent gets a picture of the board and what is on it. Both go to that chat's model provider. Pi Roam's own button for sending is left off the bar in the app.

## Pen and finger

| | Only the pen draws | A finger draws too |
|---|---|---|
| One finger | Moves the board | Draws |
| Two fingers | Pinch | Pinch |
| A hand that rests while you draw | Counts for nothing | Counts for nothing |
| A finger's tap, with the text tool | Writes a text there | Writes a text there |

Which of the two it is, iOS decides: **Settings**, **Apple Pencil**, **Only Draw with Apple Pencil**.

- **Double-tap** and **squeeze** on Apple Pencil switch between pen and eraser. **A tap with two fingers** undoes.

**Nothing of this is on the desktop.** A board in a browser, or in an app of Pi Roam's own, is as Pi Roam made it, also on a phone.

## Limits

- **No pressure.** The board keeps a line, one of 8 colors and one of 3 widths.
- **Small writing:** it keeps every point the pen gives, but for steps under two pixels, which it leaves out itself. Zoom in first.
- **No drawing without a connection** to your computer. The app's own **Canvas** works then.
- **A board can be full:** Pi Roam allows 5,000 items on one, 200,000 points of the pen and 500,000 characters.
- **A new Pi Roam can change its board.** Then a part of this can stop helping until this plugin is updated, and the board works as Pi Roam made it.

## Settings

This plugin has none. The one it needs is [oppi-roam's](#turn-it-on).

## Remove

```sh
pi-roam plugin remove npm:oppi-canvas
```

The boards are Pi Roam's and stay, with all that is on them. In the app they open as Pi Roam made them. `"pages": true` stays too: take it out of `oppi.mobile.json` if you want none of Pi Roam's pages in the app.

## For developers

It is an ordinary plugin: it uses two public registries of `oppi-roam`, [`chat-offers`](https://github.com/duh17/oppi/tree/main/pi-extensions/oppi-roam#offer-something-in-a-chat) and [`page-parts`](https://github.com/duh17/oppi/tree/main/pi-extensions/oppi-roam#add-to-a-things-page-in-the-app), and Pi Roam's public API to find and make boards.

**Pi Roam promises plugins nothing about how its board takes a pen.** All that this plugin knows of that is in one file, `board.ts`:

- the marks on the board's page: `data-canvas-surface`, `data-canvas-bar`, `data-canvas-who`, `data-canvas-present`, `data-canvas-send`, `data-canvas-clear`, `data-tool`, `data-color`;
- the ids of its commands `pi.canvas.pen`, `pi.canvas.text`, `pi.canvas.eraser`, `pi.canvas.undo` and `pi.canvas.redo`;
- that it draws by pointer events, moves by the middle button, pinches at two pointers, and drops what a cancelled one began.

When an update of Pi Roam changes one of them, that part stops helping, and the board works as Pi Roam made it. `test/page.test.ts` notices: run `npm run check` against each new Pi Roam, with `PI_ROAM_BROWSER_TESTS=1` and `CHROMIUM_BIN` set to a Chrome.
