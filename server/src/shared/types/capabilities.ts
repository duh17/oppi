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
