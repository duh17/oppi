// Pins: saved pane routes, one list per server (`<dataDir>/settings/pins.json`). A pin names
// anything a pane can show, in the route shape `oppi://` links decode to (`protocol/links.json`),
// and the app opens it the way it opens that link. A pin grants no access of its own.

import type { PinRoute } from "../shared/pin-route.js";

export type { PinRoute };

export interface Pin {
  /** `pin_` and 12 base64url characters. */
  id: string;
  target: PinRoute;
  /** The name shown instead of the target's own; absent shows the target's own name. */
  label?: string;
  createdAt: number;
}

/**
 * What a list read found at the target, checked once per read where the server can tell:
 * `missing` when a session, file, folder, live stream, or thing is gone (or a file became a folder,
 * or this person may not see the thing);
 * `unreadable` when the server may not read it; `workspaceMissing` when its workspace is gone;
 * `unknown` when the check took too long (a sleeping disk). A target the server does not check
 * (a web page, a worktree's file) reads `ok`.
 */
export type PinStatus = "ok" | "missing" | "unreadable" | "workspaceMissing" | "unknown";

export interface PinWithStatus extends Pin {
  status: PinStatus;
  /**
   * A thing's, where it is there: opaque, another once it is renamed or moved. What an app knows of
   * its name and its lock holds while this is the same.
   */
  rev?: string;
}

/** `GET /pins` and `PUT /pins`; also the `current` of a 409 `revision_conflict`. */
export interface PinsResponse {
  revision: number;
  pins: PinWithStatus[];
}

/** `POST /pins`: the list after the add, and the id of the added (or already saved) pin. */
export interface PinAddResponse extends PinsResponse {
  pinId: string;
}
