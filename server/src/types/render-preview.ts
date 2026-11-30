// ─── Render preview (v1, `protocol/render-preview.json`) ───
//
// The server asks one chosen, connected Oppi app to draw a Markdown document off screen and
// collects its PNG pages and report (`render-preview.ts`, `routes/render-preview.ts`). A paired
// device's app declares itself with `render_provider` on its app-event stream; `oppi render`
// creates a request and waits for its picture.

export type RenderIdiom = "phone" | "pad" | "mac";
export type RenderPhase = "active" | "inactive" | "background";
/** What the document is drawn as: a reply in the chat column, or a plugin page's Markdown row. */
export type RenderSurface = "chat" | "page";

/**
 * `render_provider`, a client frame on `/app/events/stream`: whether this app can draw now. Sent
 * after `app_events_connected` and again on every change; the last frame wins and a closed socket
 * withdraws it. Read only from a socket a paired device opened.
 */
export interface RenderProviderFrame {
  type: "render_provider";
  v: 1;
  /** The app's "Draw previews when an agent asks" switch. */
  available: boolean;
  phase: RenderPhase;
  /** App Lock is on. */
  locked: boolean;
  idiom: RenderIdiom;
  /** The app's window, `[width, height]` in points. */
  window: [number, number];
  /** `<version> (<build>)`. */
  build: string;
}

/** Why the server ended a request the device holds (`render_settled`): it drops its prompt or drawing. */
export type RenderSettledOutcome = "cancelled" | "expired" | "failed";

/**
 * Who asked. `session` when the CLI ran in a session's tool call (`OPPI_CALLER_SESSION_ID`): the
 * names are the server's own records, never the caller's say-so.
 */
export type RenderCaller =
  | { kind: "cli" }
  | {
      kind: "session";
      sessionId: string;
      sessionName?: string;
      agentId?: string;
      agentName?: string;
      workspaceId?: string;
      workspaceName?: string;
    };

export interface RenderDocumentSubject {
  kind: "document";
  markdown: string;
  /**
   * The document's file: relative to the workspace's folder when inside it, else the host path.
   * Absent for a document read from stdin.
   */
  sourceFilePath?: string;
  /** The workspace whose files the document's relative paths read. */
  workspaceId?: string;
  surface: RenderSurface;
}

/** The page the device draws: `window` is a window width in points; the device subtracts the surface's insets. */
export interface RenderPage {
  window: number;
  scale: number;
  /** In points. */
  pageHeight: number;
  maxPages: number;
}

/** What the chosen device reads: `GET /render/requests/{id}`. */
export interface RenderDeviceRequest {
  v: 1;
  id: string;
  /** When the approval prompt, if any, lapses. */
  expiresAt: number;
  caller: RenderCaller;
  subject: RenderDocumentSubject;
  page: RenderPage;
}

/** What a device that drew uploads with `done` (`deviceReport` in the fixture). */
export interface RenderDeviceReport {
  v: 1;
  renderer: {
    idiom: RenderIdiom;
    surface: RenderSurface;
    window: number;
    contentWidth: number;
    scale: number;
    theme: string;
    textSize: string;
    build: string;
  };
  pages: Array<{ n: number; width: number; height: number }>;
  /** In document order. */
  blocks: RenderDeviceBlock[];
}

export interface RenderDeviceBlock {
  kind: "chart" | "table" | "map" | "stats" | "diagram" | "math" | "image";
  outcome: "native" | "engine" | "card" | "drawn";
  /** The card's text for `card`; why a chart is not native for `engine`. */
  reason?: string;
  rows?: number;
  /** The page the block's top falls on; past the last page when the drawing stopped at the limit. */
  page: number;
  /** `[x, y, width, height]` in page points. */
  frame: number[];
}

/** What the chosen device posts: `POST /render/requests/{id}/state`. */
export type RenderStatePost =
  /** A prompt is up; it lists what the document reads on the device's own sheet. */
  | { state: "awaiting_approval" }
  /** Drawing: after a grant, or at once under a remembered one, whose `scope` it names. */
  | { state: "drawing"; scope?: string }
  | { state: "done"; report: RenderDeviceReport }
  | { state: "denied" }
  /**
   * A machine refusal, so the server asks the next device: `not_active`, `locked`,
   * `switched_off`, `busy` or `unsupported_subject`, or a newer one this server words as is.
   */
  | { state: "refused"; reason: string }
  | { state: "failed"; message: string };

export type RenderRequestState =
  | "queued"
  | "sent"
  | "awaiting_approval"
  | "drawing"
  | "done"
  | "failed"
  | "denied"
  | "expired"
  | "cancelled"
  | "no_renderer";

export interface RenderApproval {
  /** `granted` after a prompt, `remembered` with none, `waiting` while the prompt is up. */
  state: "granted" | "remembered" | "waiting" | "denied" | "expired";
  /** The device's name. */
  device: string;
  /** The remembered grant's scope, as the device names it. */
  scope?: string;
}

/** `POST /render/requests`: `oppi render` asks for a picture. */
export interface RenderCreateRequest {
  markdown: string;
  /**
   * The CLI's argument as given (`-` for stdin), the absolute folder its relative paths read
   * from (the file's, or the working folder for stdin), and `--root`: echoed in the view for
   * `--resume`, and the file places the document in a workspace.
   */
  file: string;
  folder: string;
  root?: string;
  /** Window width in points. */
  window: number;
  /** The idiom the width names first (`--width phone`); none for a width in points. */
  prefer?: RenderIdiom;
  surface: RenderSurface;
  /** `--device`: a device's name or id, or `phone`, `ipad` or `mac`. */
  device?: string;
  pages: number;
  /** The drawing limit, 5 to 30 s. */
  timeoutMs: number;
  /** `OPPI_CALLER_SESSION_ID`, when the CLI runs in a session's tool call. */
  callerSessionId?: string;
}

/** The owner's view of a request: the create's answer, and `GET /render/requests/{id}` for the owner. */
export interface RenderRequestView {
  v: 1;
  id: string;
  /** Bumped on every change; `?after=` long-polls past it. */
  revision: number;
  state: RenderRequestState;
  createdAt: number;
  /** While sent or awaiting approval: when the prompt lapses. */
  expiresAt?: number;
  device?: { id: string; name: string; idiom: RenderIdiom };
  caller: RenderCaller;
  approval: RenderApproval | null;
  /** Why it ended without a picture, in a sentence. */
  reason?: string;
  /** Every device that did not draw it, and why: filled when no device could. */
  skipped: Array<{ device: string; reason: string }>;
  report: RenderDeviceReport | null;
  pages: Array<{ n: number; bytes: number }>;
  /** After a final state: when its pages and report are deleted. */
  keptUntil?: number;
  /** What the CLI sent, so `oppi render --resume <id>` checks the same document. */
  document: { markdown: string; file: string; folder: string; root?: string };
}
