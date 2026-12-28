// What a host can do, as `capabilities` in `GET /server/info` says it.

/**
 * Structural surfaces a host serves (`capabilities.surfaces` in `GET /server/info`).
 * Real Oppi servers report `true` for every surface; a host that is not a full Oppi server reports
 * `false` for server-only surfaces so clients hide them from capability metadata alone.
 * A client reads an absent `surfaces` (older servers) as all `true`, and an absent optional
 * field as `true`; Oppi servers leave the optional fields out.
 */
export interface ServerSurfacesCapability {
  version: 1;
  agents: boolean;
  extensions: boolean;
  pairingApprovals: boolean;
  git: boolean;
  serverSettings: boolean;
  /**
   * The host loads Pi extensions from disk (`~/.pi/agent/extensions`, Pi settings, a folder's
   * `.pi`) and lists a workspace's at `GET /extensions?workspaceId=`. `false` on a host whose
   * Extensions hold only its built-ins: the app hides where Pi extensions come from and a
   * workspace's Extensions page.
   */
  piExtensions?: boolean;
  /**
   * Extension changes wait for a reload: the host reloads plugins on
   * `POST /server/resources/extensions/reload`, and a running session takes a switch on its
   * reload. `false` on a host whose switches apply at once: the app offers no Reload and no
   * reload hint.
   */
  reload?: boolean;
  /**
   * `GET /sessions/search` answers full-text queries over session content. `false` on a host
   * without the search index: the app's session lists match by name only.
   */
  sessionSearch?: boolean;
  /**
   * Serves plugin screens (`WS /screens/stream`). `false` on a host that is not a full Oppi
   * server: the app opens no plugin page.
   */
  pluginScreens?: boolean;
  /**
   * Serves an HTML page's folder reads. `false`: the app opens an HTML page alone, without its
   * sibling files.
   */
  serverPageFolders?: boolean;
  /**
   * Serves files: the server's own folders (`GET /files/current`) and a workspace's.
   * `false`: the app offers no Files.
   */
  files?: boolean;
  /**
   * Serves computer-wide host files (`GET /host/contents`, `origin=host`). `false`: the app hides
   * host-home file entry points while keeping workspace/session Files when `files` is on.
   */
  hostFiles?: boolean;
  /**
   * `GET /workspaces/{id}/sessions/{id}/trace-outline` lists a session's whole outline. `false`: the app
   * offers no Outline.
   */
  sessionOutline?: boolean;
  /**
   * Keeps the app's diagnostics, which it sends only with Send Diagnostics on: `POST /telemetry/events`,
   * `/telemetry/metrickit` and `/telemetry/client-logs`. Absent on a host with `places`: it doesn't.
   */
  diagnostics?: boolean;
}

/**
 * The host's sessions live in a tree of places with items of their own (`capabilities.places`):
 * `WS /screens/stream` answers `oppi.places`, `oppi.place.page` (since version 2) and `oppi.item`
 * (`types/screens.ts`), and
 * `GET /items/{id}/content` an item's file. `DELETE` on a session archives it: the host keeps it, and
 * restoring it there sends `session_created` again. So the app offers Archive, without asking, in
 * place of Stop, Resume and Delete. Oppi servers have none.
 * @public
 */
export interface PlacesCapability {
  version: 2;
}

/**
 * Places keep what their new sessions start with (`capabilities.sessionDefaults`): `GET /models?place=<id>` answers
 * the models offered there and `defaults`, what a session made there without a choice gets. `defaults.thinking` is
 * there only when the place, or one above it, sets it; else the app's own last choice applies. Version 1 always named
 * one, and could name another model than new sessions got, so the app reads it from 2 on. Oppi servers have none.
 * @public
 */
export interface SessionDefaultsCapability {
  version: 2;
}

/**
 * Each person keeps a short list of the models they want to see (`capabilities.modelList`), on the host beside
 * `GET /models`:
 * - `GET /models` marks a model outside that list `shown: false` on its `ModelInfo` (absent: shown). A provider added
 *   after the choice has nothing chosen for it and stays shown; the app keeps the model in use shown.
 * - `PUT /models/shown` takes `{ providers: Record<string, "all" | string[]> | null }` and answers `{ ok: true }`: by
 *   the id of each provider the app listed, `"all"` (also models it gets later) or the ids of the models to show, none
 *   for an empty list. A provider not named keeps what it had, an id that is gone is passed over, and `null` shows all
 *   models of all. Oppi servers keep Pi's `enabledModels` and have none.
 * @public
 */
export interface ModelListCapability {
  version: 1;
}

/**
 * Git by the folder a chat works in (`capabilities.sessionGit`), on a host whose chats may each work in a folder
 * of their own. The app names the chat (`selectedSessionId`) in every Git request a chat makes. The host pushes no
 * `git_status`: a chat on screen asks again after its session's edits (`changeStats`) and runs. Such a host says
 * `surfaces.git: false` too, so an app that doesn't know this offers no Git instead of another folder's.
 * Oppi servers have none.
 * @public
 */
export interface SessionGitCapability {
  version: 1;
}

/**
 * The host keeps the comments on a chat's diffs, which its own page shows too (`capabilities.reviewComments`), so the app
 * keeps none of them on the device. It counts beside `sessionGit`, for uncommitted changes and for one commit.
 * - A session's stream sends `{ type: "review_comments", comments }` as it opens and at each change, always all of them,
 *   oldest first: `{ id, thread?, path, side: "old" | "new", line, endLine, quote: string[], body, author: "person" |
 *   "agent", name, mine, at, state: "draft" | "open" | "resolved", elsewhere? }`. `thread` is the comment a reply answers.
 *   `quote` is the lines' text, by which a client finds them once they moved. `elsewhere`: not the chat's repository.
 * - `POST /sessions/{id}/review` makes one change and answers `{ comments }`. `action` is `comment` (`path`, `side`,
 *   `line`, `quote`, `body`, and `commit` when it isn't on uncommitted changes), `reply` or `edit` (`comment`, `body`),
 *   `remove` (`comment`), `resolve` (`comment`, `resolved`), or `send` (`requestId`, `sharing`): this person's drafts go to
 *   the agent as one message, and until then no agent gets them.
 * Absent while the host can't serve them. Oppi servers have none.
 * @public
 */
export interface ReviewCommentsCapability {
  version: 1;
}

/**
 * The host says what a path written in a chat names (`capabilities.namedPaths`), when a person taps one:
 * `GET /workspaces/{id}/named-path?path=<as written, without its line>&sessionId=<chat>` answers
 * `{ matches: [{ origin: "session" | "workspace", path, kind: "file" | "directory" }], outside?, partial? }`: one is what
 * it names, several are a choice, none a miss. `path` is below the origin's folder; a file outside both folders that a
 * message of the chat names has its full path, and `GET /files/current?origin=session` reads it, that file alone.
 * So does one the host opens beside a document it shows (`PlaceItemPage.path`); without a chat it is `origin=workspace`.
 * `outside`: it is on the computer, and isn't opened here. `partial`: the search was cut short. Without `sessionId` the
 * path is read in the project's folder. `near=<folder>`, up to three times, nearest first: a folder the message names
 * near the path, where a relative one is looked for too.
 *
 * Version 2 also says it of many, so that an app marks only paths that name something:
 * `POST /workspaces/{id}/named-paths` with `{ sessionId?, paths: [{ path, near? }] }`, at most 200, answers `{ kinds }` in
 * their order: `file`, `directory`, `none` (nothing this person may open here, whatever the reason), `unseen` (not looked
 * for, as macOS might ask on the computer: a link by its form, which a tap checks) or `unknown` (the time was over: ask
 * again). Oppi servers have none.
 * @public
 */
export interface NamedPathsCapability {
  version: 1 | 2;
}

/**
 * `GET|POST|PUT /pins` and the `pins_changed` app event. An Oppi server says v3 and leaves `targets` out: it pins
 * every pane route `types/pins.ts` names. A host that pins only some kinds says `version: 0` and names them, so an
 * app that doesn't read `targets` offers no Pin instead of one that is refused. A `session` there is one without
 * `parentSessionId`.
 * @public
 */
export interface PinsCapability {
  version: 0 | 3;
  /** Route kinds of `protocol/links.json`. */
  targets?: string[];
}

/**
 * People choose an icon for a place (`capabilities.placeIcons`, beside `places`). A watch of
 * `oppi.places` or `oppi.place.page` whose `draws` has `icon` gets them (`types/screens.ts`), and
 * - `PUT /workspaces/{id}/icon` sets one: an `IconChoice` of kind `emoji` or `symbol` as JSON, or a still
 *   picture's bytes, upright, with `Content-Type: image/…`. It answers `{ icon }`, a picture as kind `image`.
 * - `DELETE /workspaces/{id}/icon` takes it away, and the app draws its folder again.
 * - `GET /icon-assets/{assetId}` is a picture's PNG, as on an Oppi server.
 * 404: no such place for this person; 400: the reason in words, also when they see the place but may not change it.
 * Absent while the host has icons turned off: no place has one then. Oppi servers have none.
 * @public
 */
export interface PlaceIconsCapability {
  version: 1;
}

/**
 * The app may list, show and start saved Agents, and change none (`capabilities.readOnlyAgents`). It counts whatever
 * `surfaces.agents` says, which such a host leaves `false`: an app from before this then offers no Agents, instead of an
 * editor that can't save.
 * - `GET /agents` needs `?draws=readOnlyAgents`: any other app is told of none. An Oppi server ignores it.
 *   Beside `agents` it may say a `problem` with them, in whole sentences for whoever may put it right.
 * - `GET /agents` and `GET /agents/{id}` answer as an Oppi server does, with `cant` for one that can't be started: why, in
 *   whole sentences. `launchConstraints.allowedWorkspaceIds` are the places this person may start it in. `version` and the
 *   times mean nothing. The one Agent also has `facts`, the rows of its page in order (`{ title, text?, note?, agents? }`,
 *   `agents` being `{ id, name, icon? }` with pages of their own).
 * - `POST /agents/{id}/sessions` takes `{ target: { workspaceId }, overrides: { model?, thinkingLevel? }, about,
 *   idempotencyKey, sharing }` and makes the session without a message: the chat sends the first one. `about` is what the
 *   person wrote, only to name the session. `sharing` is checked for the model it will run on before anything is made. The
 *   same key gives the same session.
 * - A session's `agentId` and `agentIcon` may come with a later `session_summary` of the same row.
 * Oppi servers have none.
 * @public
 */
export interface ReadOnlyAgentsCapability {
  version: 1;
}

/**
 * Beside `readOnlyAgents`: the app may also make, change and put away saved Agents (`capabilities.agentEditor`), with the
 * routes and shapes of an Oppi server as far as they fit. An app from before it goes on showing and starting them.
 * - `GET /agents` has `mayMake`, and each Agent `mayEdit` and `mayPutAway`, for this person.
 * - `GET /agents/options`: `{ tools: { id, name }[] }`, what `capabilities.tools` may name.
 * - `POST /agents` makes one, once for each `idempotencyKey`: sent again, what is sent last counts; `PATCH /agents/{id}?expectedVersion=` changes only what it
 *   names; both answer as `GET /agents/{id}`. A 409 `AGENT_VERSION_CONFLICT` says who changed it first: without
 *   `expectedVersion`, or with `?anyway=true` on the POST, the same is written over that.
 * - They take `name`, `description`, `instructions.text`, `sessionDefaults.model` and `.thinkingLevel`,
 *   `capabilities.tools` (null: every tool), `launchConstraints.allowedWorkspaceIds` (null: everywhere), `chatStyle`,
 *   `mayStart` (ids; only with every tool) and `startedAs` (`session` or `subagent`: what another Agent gets by starting
 *   it). A 400 has words for the person.
 * - `DELETE /agents/{id}` puts one away. `PUT /agents/{id}/icon` takes a still picture's PNG bytes and `DELETE` takes the
 *   picture away; both answer `{ icon }`.
 * Oppi servers have none.
 * @public
 */
export interface AgentEditorCapability {
  version: 1;
}

/**
 * The host takes a yes to a request signed by a key the app made for this alone, which the device releases only for a face,
 * a fingerprint or the passcode (`capabilities.requestApprovals` in `GET /server/info`). A page names such a request by a
 * text row's `approval` (`ScreenTextRow`). The host then serves:
 * - `GET /requests/{id}/approval`: `{ card, print, approvalKey }`. `card` is all a person decides by: `{ request, version,
 *   type, headline, source: { who, place, session?, at }, facts: { label, value }[], context?, verbatim?: { title, text },
 *   approve, blocked?, expiresAt }`; `context` and `verbatim` are the asker's own words. `blocked` says why it can't be
 *   approved here. `approvalKey`: the thumbprint of the key this device enrolled, or null.
 * - `POST /requests/{id}/approval/challenge` `{ print }`: `{ nonce, person, expiresAt }`.
 * - `POST /requests/{id}/approval` `{ nonce, signature }`: the yes. `signature` is over these lines, joined by `\n`:
 *   `oppi-request-approval-v1`, `yes`, request, version, print, person, device, the server's fingerprint, nonce.
 * - `POST /auth/approval-key/challenge`: `{ nonce, person, expiresAt, current }`, and `PUT /auth/approval-key`
 *   `{ publicKey, nonce, signature, proof }`: enrols the device's key. Both are over `oppi-approval-key-v1`, device, person,
 *   the server's fingerprint, the new key's thumbprint, the current one's or `none`, nonce: `signature` by the key the
 *   device paired with, `proof` by the new one.
 * A 409 to either of the first two POSTs brings the request as it is now (`card`, `print`). Every other refusal is
 * `{ error }`, in words for the person. Oppi servers have none.
 * @public
 */
export interface RequestApprovalsCapability {
  version: 1;
}

/**
 * A chat may offer things of its own behind the app's "+", and a message may carry things (`capabilities.chatOffers`).
 * - `GET /sessions/{id}/offers` answers `{ offers: [{ id, title, symbol }] }`: what the "+" shows in that chat beside the
 *   app's own, by its title and SF Symbol. The app knows none of them.
 * - `POST /sessions/{id}/offers/{offer}` finds or makes the thing and answers `{ link }`, an `oppi://thing/…` link the app
 *   opens. It may take 15 seconds; a 400 has words for the person. The same tap twice gives one thing.
 * - `GET /things/{id}/mention` answers `{ chip }` (`ThingChip`) for a message to `?session=`, else to the chat the thing
 *   lives in; a 400 has words when that chat's agents can't read it.
 * - `mentions` of a `prompt`, `steer` or `follow_up` are such chips. A message comes back with a `ThingBlock` for each
 *   thing it mentions, and a card for something sent from a thing's page has its `thing`.
 * Oppi servers have none.
 * @public
 */
export interface ChatOffersCapability {
  version: 1;
}

/**
 * Adding a model provider, and signing in again to one, by a client that signs for it (`capabilities.providerSignIn`):
 * its access token alone starts none. It counts whatever `features.providerAuth` says, which such a host leaves `false`:
 * an app from before this then offers no sign-in, instead of one that is refused. Signing out isn't offered.
 * - `GET /provider-auth/status?signIn=1` answers each provider's `signIn` target and, with `endpoints=1`, what can be
 *   added (`adding`). `place=<id>` asks for another place than Global.
 * - `POST /provider-auth/challenge` takes `{ signIn, method }`, `method` being `oauth` or `api_key`, and answers
 *   `{ nonce, person, expiresAt }`.
 * - `POST /provider-auth/flows` takes `{ signIn, method, nonce, signature }` and answers `{ flow }`. The signature is by the
 *   key the device is paired by (P-256, SHA-256, raw, base64url) over these lines, joined by a line feed:
 *   `oppi-provider-sign-in-v1`, `add` or `again`, person, device, the host's identity fingerprint, place id, kind, thing or
 *   `none`, method, address or `none`, nonce.
 * - The other `/provider-auth/flows` routes are an Oppi server's, for the device that started the flow: its id is told to
 *   nobody else. An API key is the answer to a question marked `secret`. An answer names its question (`prompt`).
 * Oppi servers have none.
 * @public
 */
export interface ProviderSignInCapability {
  version: 1;
}

/**
 * Server behaviour the owner turns off for every device. The list with its order is
 * `SERVER_FEATURES`.
 */
export type ServerFeature = "schedules" | "mcp" | "liveStreams" | "providerAuth";
