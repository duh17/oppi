# Working on oppi-roam

For people who change this plugin. It is not in the npm package. What it does stands in the [reference](docs/reference.md).

## Develop

In a checkout of [the repository](https://github.com/duh17/oppi/tree/main/pi-extensions/oppi-roam), not in the installed package:

```sh
npm install                  # Pi Roam and Node's types; the build and types also use ../../server's packages
npm run check                # build, types, tests
bun scripts/dev-roam.ts      # an isolated Pi Roam with a fake model; writes an invite to /tmp/oppi-roam-dev
bun scripts/dev-client.ts    # a scripted phone: pairing, places and documents, plugins that change, chat, Pi Roam's pages, unpairing
bun scripts/dev-inbox.ts     # another: the Inbox, and alerts to a stand-in relay, through an update and a restart
bun scripts/dev-pairing.ts   # two: a second device waits for a yes, and the first hears of it; needs a Pi without phones
```

`scripts/dev-setup.ts` shows every state of the page Oppi as a picture, with a made-up Tailscale; its head says how to run it.

All of them read `OPPI_ROAM_DEV_DIR`, `OPPI_ROAM_DEV_PORTS` and `OPPI_ROAM_DEV_RELEASE` (`scripts/dev-roam.ts` says what they are), so copies can run side by side.

Run `npm run build` after changing server code that `core/entry.ts` takes.

### A Pi you work with

It should not run this folder, where work goes on. `scripts/live-copy.ts` gives it a copy built from a commit, which was tried on a Pi Roam of its own first:

```sh
bun scripts/live-copy.ts make main --root <folder>   # build and try; touches no Pi
bun scripts/live-copy.ts use <sha> --root <folder>   # put it to use; goes back by itself when it doesn't look right
bun scripts/live-copy.ts back                        # the version before
bun scripts/live-copy.ts status
```

The Pi has to load the plugin by a link in its own plugin folder. One added with `plugin install` is known by its real folder, which a changed link doesn't reach: `use` refuses then and prints the lines that move it, once. It also refuses while a session works. It can't see a worker part that is built but fails as it starts, which `make` does.

## How it works

Pi Roam is the server Oppi builds for ([where Oppi is going](https://github.com/duh17/oppi/blob/main/dev/architecture.md#where-this-is-going)), and this plugin is the phone's part of it: the gate, pairing, push, the page stream, the app's chat frames, and what Pi Roam lacks for a phone. It does that one job and needs none of Oppi's other plugins. What it has in common with the Oppi server is shared code, in `server/src/shared/`.

The plugin speaks Oppi's own client protocol under `/x/oppi.mobile`, so the app has no code for Pi Roam. Each request acts as you, through Pi Roam's own objects, so its roles and rules decide what a phone may do. The chat frames come from the Oppi server's own code (`core/entry.ts`), bundled by `npm run build`.

## What the app asks for

`WS /screens/stream` answers these pages, whole at each change: `oppi.places` (the tree), `oppi.place.page` (one place, as rows of Oppi's page vocabulary; `oppi.place` is the same for an app from before it) and `oppi.item` (one thing). The app says what it can draw. A file comes with its name, size and `rev` (a hash) in the stream, and its content from `GET /items/<id>/content`.

Of its settings, a place's page shows only Session defaults itself; all are behind its last row, **Settings** (`<id>/settings`, a section's whole list `<id>/settings/<section>`, one of them `<id>/setting/<thing>`). They are drawn from `inbox/effects.ts`, which has the words of Pi Roam's own kinds, and from the interface a kind implements: Pi Roam's agent tools, model providers and machines. A kind of yours stands there by its name, and with its place. A text there is an item of its own, `<what>.<place>.<key>`, that leads only to what the lists have at that moment. With the text of a file comes the file's `path`: the app reads its links and pictures beside it, as any full path (`GET /workspaces/<id>/named-path`, `GET /files/current`). One in the folder of a skill that these lists have opens, to read; a link out of that folder, a file with credentials and a folder don't (`phone/skill-files.ts`). Pi Roam marks settings only on its web page, so this plugin goes by what they share on the server: one per place, there from the start, applying only below, implementing an interface, or asking agents for a higher role than people. A kind with a display is always content.

In `oppi.places`, `private` says of a place whether it is Private in Pi Roam itself: `false` for one inside such a place that isn't. It is absent for an archived one and for one the person only passes through, and the app then keeps what it was told last. It says who may see a place, and has nothing to do with the app's lock.

**A link's thing.** `capabilities.things` (`{ "version": 1, "origins": […] }`) says that this Pi answers the two requests below, and under which web origins its own addresses may appear. Both answer 404 with the same words for whatever is gone, not the person's to see, or malformed.

| Request | Answers |
| --- | --- |
| `GET /things/<id>` | `{ id, type, home: { session, workspace } }`: its kind in a word, the chat it lives in, and the place of that chat or its own, each null where there is none. No name, so that the app can ask for the lock of the chat or place first |
| `POST /links/resolve` with `{ "url": … }` | `{ link }`: Pi Roam's address (`/w/<path…>` or `/at/w/<place>`, each with or without `/t/<thing>`) as a link of the app. What says only how it shows (`/-/…`, the query, the fragment) is dropped |

**Views of MCP servers' tools.** `capabilities["io.modelcontextprotocol/ui"]` (`{ "version": "2026-01-26", "mimeTypes": […], "viewState": { "maxBytes": 65536 } }`), there only while they are [turned on](docs/reference.md#views-of-mcp-servers), says that a tool result in a chat may have `toolResult.apps`: `[{ id, server: { id, name, host }, tool, resourceUri }]`, one for each call with a view; past four in one result the rest are left out. The server's `id` changes with its address. These views are a server's own pages, and not the `views` other plugins put into the app. A result may be sent a second time, when its view is found out later than it. The types are in Oppi's [`mcp-apps.ts`](https://github.com/duh17/oppi/blob/main/server/src/shared/types/mcp-apps.ts).

| Request | Answers |
| --- | --- |
| `GET /sessions/<id>/mcp-apps/<app>` | `{ server, tool, arguments, result, viewState, mayAsk }`: the tool as its server lists it, and the call as it was, but for the result's `_meta`, which Pi Roam drops. `mayAsk` is false for who may only read the chat, and in an archived one |
| `POST /sessions/<id>/mcp-apps/<app>/mcp` with one JSON-RPC request | Its JSON-RPC answer. `resources/read` and `tools/call` go to the view's own server, and come back as it gave them, only that the view's page comes alone in `contents`, and one a server has no more is the tool's page of now, by its own `uri`; `ui/set-view-state` is kept here. Any other method is refused |

A tool is called only when its `visibility` has `app`, as it has when nothing is said, and its `readOnlyHint` is true. A page is refused in words when it is no `text/html;profile=mcp-app`, is larger than 5 MB, or names an address none may reach, frames or a base address. Other answers have 1 MB at most and arguments 64 KB. Each view has 30 requests a minute and two at once, beside its page (10 a minute) and what it keeps (60), and each has 15 seconds. Past that the answer is 429, with a JSON-RPC error. A server gets four requests at once and the next ones wait. These limits may change, both ways.

**What "+" offers in a chat, and a thing sent to one.** `capabilities.chatOffers` (`{ "version": 1 }`) says that this Pi answers these:

| Request | Answers |
| --- | --- |
| `GET /sessions/<id>/offers` | `{ offers: [{ id, title, symbol }] }`: what other plugins [offer there](docs/plugins.md#offer-something-in-a-chat), for this person. Empty with `"pages": false` in `oppi.mobile.json` |
| `POST /sessions/<id>/offers/<offer>` | `{ link }`: it is found or made, and this link opens it. However often it is tapped, it is one |
| `GET /things/<id>/mention`, with `?session=<chat>` for the chat it is to go to | `{ chip: { title, symbol, type, link } }`. 404 as above, or 400 in words when that chat's agents can't read it: Pi Roam gives agents nothing of its kind, or they have no right to it. Known only with a chat, that or the one it lives in |
| `GET /sessions/<id>/things` | `{ things: [{ title, symbol, type, link }] }`: every thing living in that chat itself, of every kind this Pi knows, that this person may see and that isn't hidden, by kind in the kinds' order, then as listed. One named like the chat itself has the `title` its kind has behind "+" ("Canvas"). At most 50. Empty with `"pages": false` in `oppi.mobile.json` |

A message in the chat's stream (`prompt`, `steer`, `follow_up`) takes `mentions`, at most 20 chips as they were given: `[{ "link": …, "title": … }]`. They go to the agent as Pi Roam's own mentions, after the words: a board with its picture and items, a document with its text. Each is looked up again as the person when the message is sent. If one is gone by then, or the chat's agents can't read it, the command fails in words, nothing is sent, and the app still has the message.

A person's message that mentions a thing has a block `{ "type": "thing", "thing": { title, symbol, type, link, still? } }` for each, after its text and pictures. The text keeps the words `@<title>`, for an app that draws no such block. `still` is an attachment of the chat: the picture the agent got with it. What a person sent from the page of a board, a widget or a document is a card, with the same as `card.thing`.

**Project icons.** `capabilities.placeIcons` (`{ "version": 1 }`) says that this Pi has them and that they are on. An app that draws them says so with the word `icon`: among the `draws` of its watch of `oppi.places` and `oppi.place.page`, and as `GET /workspaces?draws=icon`. A place then carries its icon as `icon`, in the shape of Oppi's `IconChoice`, and draws it instead of its `symbol`; without one there is no `icon`. Any other app never gets an `icon`: it would draw one in a page's row as an agent's. It gets the name of an SF Symbol as the place's `symbol`, and for an emoji or a picture what it got before there were icons. Its pages draw nothing for a name its iOS doesn't know, so there it gets only the symbols of its own picker and those with a drawing of ours (`icons/symbols.ts`), and the folder for others; `oppi.places` has every name, for its side menu falls back to the folder by itself. An open app hears `features_changed` when icons are switched on or off.

| Request | Does |
| --- | --- |
| `PUT /workspaces/<id>/icon` with `{ "kind": "emoji", "value": "🌱" }` or `{ "kind": "symbol", "name": "leaf" }` | Sets it. `{ "kind": "default" }` is as `DELETE` |
| `PUT /workspaces/<id>/icon` with a picture's bytes and `Content-Type: image/…` | Draws it anew and sets it |
| `DELETE /workspaces/<id>/icon` | Back to the folder |
| `GET /icon-assets/<assetId>` | The PNG of a picture, for who is let in to a project that has it |

The first three answer `{ "icon": … }`, a picture as `{ "kind": "image", "assetId": "ia_…" }`. A Genmoji goes as a picture; a symbol's `effect` is not kept. Turn a photo upright before you send it: its EXIF rotation is not read, and is gone from what is kept. A wrong icon is 400 with the reason in words, and so is a project the person sees but may not change; one they don't see is 404, as if it weren't there.

## Pi Roam contracts it imports

They are bundled when the plugin builds, so test it against each Pi Roam update. Of the kinds of things a place holds, only the board's (`BoardKind`) is among them, for the [canvas](docs/reference.md#canvas). Forty objects:

- Lists: `RolePlaces`, `SelectionList`, `ArchivedList`, `ArchivedPlace`, `ThingsList`, `ManagedThingsList`, `TargetNames`, `ShareList`, `InviteLinks`, and `ControlPlugins` for the plugins.
- The Inbox and what is read: `RequestInbox`, `Request`, `MyMarks`.
- Places and sessions: `Workspace`, `Locate`, `AgentKind`, `SessionDefaultsKind`, `AgentConversation`, `ConversationChoice`, `SessionModels`, `SessionSearch`, `SessionAccess`, and `SessionInbox` of its agent to agent plugin, which Pi Roam doesn't export: should it change, the phone answers only while nobody else uses this Pi.
- A failed session: `SessionHere`.
- Files, and a new project's folder: `Machines`, `Files`, `FolderListing`, `OneThing`.
- Signing in: `People`, `AllPeople`, `SignIns`, `Me`. For a device that waits or was paired, `Things` and `RequestOutcomeOf`.
- What a person writes with: `Mentions`, `TemplatesKind`, and `TemplatesList`. Pi Roam doesn't export that one, nor `SkillsList` and `AgentsFilesList`: `phone/found.ts` declares them again, to the letter, in version 1 (Pi Roam 1.10 and 1.11) and 2 (1.12), and takes the one that is served, so compare them at each update (`test/composer.test.ts` and `test/project-settings.test.ts` notice).

For [a thing's page](docs/plugins.md#a-page-in-the-apps-look), the page's `TitleBarView`, `TargetCommands` and command registry, the names of its theme (`page/page.css`), the way its router reads an address (`page/where.ts`), the marks on its command menu's rows (`page/guard.ts`, `page/page.css`), and one message of its HTML widgets plugin, `run` to a widget's frame. No contract has the last three: `test/thing-page.test.ts` notices when one changes.

For the canvas, how Pi Roam's board takes a pen, which it promises no plugin. All that we know of that is in `canvas/board.ts`: the marks on the board's page (`data-canvas-surface`, `data-canvas-bar`, `data-canvas-who`, `data-canvas-present`, `data-canvas-send`, `data-canvas-clear`, `data-tool`, `data-color`), the ids of its commands (`pi.canvas.pen`, `pi.canvas.text`, `pi.canvas.eraser`, `pi.canvas.undo`, `pi.canvas.redo`), and that it draws by pointer events, moves by the middle button, pinches at two pointers and drops what a cancelled one began. When one changes, that part stops helping and the board works as Pi Roam made it; `test/canvas-page.test.ts` notices.

For the page Oppi, `PiSettings`, an app no list offers, and `QrCode` of Pi Roam's things plugin. For **Open in Oppi…**, the page's registry `CodingRailActions`, a command, a modal route, and `~thing/<id>`, by which the Coding app's address names a thing open beside its chat; no contract has that, and without it the command would open the chat. For project icons, also the page's registry `CodingRailRows`, a modal route for the picker, and the components `SheetFrame`, `NotAvailable` and `ErrorLine`.

Where a message goes is the `baseUrl` of `SessionModels`' definition of its model, unless a sign-in names another: `authorize` of the provider's kind says so. Of pi-ai's own providers only GitHub Copilot's does, which `phone/sharing.ts` names and `test/sharing.test.ts` checks, and Azure's settings. A provider with settings answers it only for a model and its revision, which a session's worker reads from `WorkerDefinitions`. Pi Roam doesn't export that either: `phone/sharing.ts` declares it again, to the letter, and the same test notices.

And nine server registries: `PageHeadScripts`, `ThingKinds`, `Selections`, `Http`, `Authenticators`, `ConfigFiles`, `ServerCommands`, `ServerRuntime`, `MachineConnections`; in a session's worker `MentionExpanders`, for the mention that marks comments. For questions, `SessionRequests`, `HarnessPlugins`, by which Write for the phone comes into the prompt too, and `raiseAsAgents` in a session's worker. Git runs on the machine `MachineConnections` reaches, after `placeReachNow` says the person may. Beside these, sessions' workspace kind and row summary (`SessionWorkspace`, `SessionSummary`), its read mark (`ReadAt`), the kinds of a project and a computer (`Project`, `Machine`, `ThisDevice`), the request type `Question`, and helpers for mentions, default models and agent tools (`toolSwitches` and its like). Pins go by two names of Pi Roam's Coding app that no contract has: its mark `pi.coding.pinned` and its Selection `pi.coding.pinned-sessions`.

Pi Roam's two request types that give an agent more, `pi.things.thing` and `pi.things.elevation`, go by name and by a closed copy of their form (`inbox/grants.ts`), and the kinds an agent can ask for by name and by their fields (`inbox/effects.ts`): once Pi Roam changes one, the phone sends it to the computer, and lists it by its name alone.

For [views of MCP servers](docs/reference.md#views-of-mcp-servers), `McpServerKind`, `OneThing` with `ThisDevice`, and in a session's worker `HarnessPlugins` with Durable's hook `afterTool` and `HeldThings`. No contract has the switches of the `mcp.json` files (the kind `pi.mcp.files`, whose `machineFile` and `projectFile` are read by name), nor how a server's name becomes its tools' (`mcp-apps/worker.ts`, `mcp-apps/server.ts`): `test/mcp-apps.test.ts` notices.

## What Pi Roam would have to pass on

The plugin has an MCP client of its own (`mcp-apps/client.ts`) for one reason: Pi Roam has the connection to each server, with its sign-in, but lets other plugins have only a part of what it says. Four things would let that client go, and then servers with a sign-in and those that are programs would have views too: a tool's `_meta` and `annotations` beside its name and schemas (`McpTool`, and the tool in a session's worker); the `_meta` of a tool's result (`answerOf` drops it); `resources/read` on a connected server, for whoever may call its tools, beside `call`; and the client capability `io.modelcontextprotocol/ui`, by which a server knows that its views are shown. All of it for the servers of `mcp.json` files as well, whose connections live in the session's worker.
