import type {
  NestedToolCallRecord as PiNestedToolCallRecord,
  NestedToolCalls as PiNestedToolCalls,
} from "@earendil-works/pi-ai";
import type { PairingMethod } from "./config.js";
import type { GitStatus } from "./git.js";
import type { LayoutProposal } from "./layout.js";
import type { RenderSettledOutcome } from "./render-preview.js";
import type { Session, SessionSummary } from "./session.js";
import type { StyledSegment } from "./shared.js";
import type { StreamAuthRenewResultMessage } from "./stream-auth-renewal.js";
import type { ThinkingLevel } from "../thinking-levels.js";
import type { MessageOrigin } from "../../plugins/subagents/agent-message.js";

export type { MessageOrigin };

/** Producer-resolved identity; raw tool names remain separate. */
export interface ToolDisplay {
  title: string;
  group?: string;
  /** Preserve an actual provider title verbatim rather than humanizing a name. */
  verbatim?: boolean;
}

export interface NestedToolCallRecord extends Omit<PiNestedToolCallRecord, "status"> {
  /** Future Pi statuses remain inspectable rather than dropping the call. */
  status: string;
  display?: ToolDisplay;
}
export interface NestedToolCalls extends Omit<PiNestedToolCalls, "calls"> {
  calls: NestedToolCallRecord[];
}

/** How clients present a tool call's arguments. */
export interface ToolInputPresentation {
  /** Argument field name → semantic role and source language. */
  fields: Record<
    string,
    {
      role: "code" | "command" | "filePath" | "fileContent" | "edits" | "lineOffset" | "lineLimit";
      language?: string;
    }
  >;
}

/** Result semantics, not a requested viewer or layout. */
export interface ToolOutputPresentation {
  kind: "terminal" | "structured" | "fileContent" | "diffOfEdits" | "interactive";
  /** Requested bytes are input, never evidence of the resulting file. */
  provenance?: "requested" | "result";
  /** Registry-declared session-setting effect, never inferred from result details. */
  settingEffect?: "voiceReplyMode";
  /** Registry-declared regular expression for a status preamble at the start
   * of the output. Clients anchor it at the start and may hide the match. */
  statusHeader?: string;
}

/** Pi result text completeness; source uses toolCallId, never a private path.
 * The sidecar may become unavailable when the session stops. */
export interface ToolOutputAvailability {
  complete: boolean;
  totalBytes?: number;
  source?: "sidecar";
}

// ─── WebSocket Messages ───

export type AttachmentKind = "image" | "text" | "pdf" | "audio" | "video" | "archive" | "unknown";

export type AttachmentSource = "upload" | "workspace";

export interface ChatAttachmentRef {
  type: "attachment";
  id: string;
  source: AttachmentSource;
  name: string;
  mimeType: string;
  sizeBytes: number;
  sha256?: string;
  kind?: AttachmentKind;
  workspacePath?: string;
}

/** What a context item points at: the kind of place the person selected in. */
export type PromptContextSource =
  "git_diff" | "file" | "timeline_text" | "tool_output" | "terminal_output" | "image";

/**
 * One place the person attached to a message from a pane: a commented selection, for now.
 * The server renders the items into a model-only block before the typed text
 * (`renderPromptContext`); the transcript keeps them without `anchor`, as cards.
 * Limits are in `prompt-context.ts`; a message over them is rejected, never cut.
 */
export interface PromptContextItem {
  /** The client's id for the item (a staged comment's id). Never rendered. */
  id?: string;
  source: PromptContextSource;
  /** A name for a place without a path (a thinking block, a tool's output). */
  label?: string;
  path?: string;
  /** A diff side: "old" or "new". */
  side?: string;
  /** 1-based lines of `path`. */
  startLine?: number;
  endLine?: number;
  /** 1-based PDF pages of `path`. */
  startPage?: number;
  endPage?: number;
  url?: string;
  /** Fence language of `quote`; else read from the path's extension. */
  language?: string;
  /** The selected text. */
  quote?: string;
  /** What else locates the selection (a rendered element, a diagram object), as Markdown lines. */
  anchor?: string;
  /** What the person wrote about it. */
  note?: string;
}

export type MessageQueueKind = "steer" | "follow_up";

export interface MessageQueuePayload {
  message: string;
  attachments?: ChatAttachmentRef[];
  /** Places from panes the queued input carries, as sent (quotes included). */
  context?: PromptContextItem[];
}

export interface MessageQueueItem extends MessageQueuePayload {
  id: string;
  createdAt: number;
}

export interface MessageQueueState {
  version: number;
  steering: MessageQueueItem[];
  followUp: MessageQueueItem[];
}

export interface ShareSessionRedactionPolicy {
  secrets?: boolean;
  emails?: boolean;
  phones?: boolean;
  userPaths?: boolean;
  ipAddresses?: boolean;
  jwtAndBearer?: boolean;
  namesHeuristic?: boolean;
  skills?: boolean;
}

export type TurnCommand = "prompt" | "steer" | "follow_up";
export type TurnAckStage = "accepted" | "dispatched" | "started";

export type VoiceCallLifecycleState = "active" | "ended";
export type VoiceCallFrontendState = "attached" | "detached";
export type VoiceCallDelegationState =
  "delegated" | "acknowledged" | "working" | "blocked" | "completed";
export type VoiceCallDelegationUpdateKind = "delegated" | "progress" | "blocked" | "final";

export interface VoiceCallDelegationSnapshot {
  delegationId: string;
  utteranceId: string;
  request: string;
  state: VoiceCallDelegationState;
  createdAt: number;
  latestText?: string;
}

export interface VoiceCallApprovalPresentation {
  challengeId: string;
  requestId: string;
  summary: string;
  targetRefs: string[];
  expiresAt: number;
}

export interface VoiceCallStateSnapshot {
  callId: string;
  controlSessionId: string;
  lifecycle: VoiceCallLifecycleState;
  frontend: VoiceCallFrontendState;
  controllerLeaseEpoch: number;
  controllerLeaseExpiresAt: number;
  eventSeq: number;
  startedAt: number;
  updatedAt: number;
  delegations: VoiceCallDelegationSnapshot[];
  /** Always empty: installed phones still decode it. Spoken approval is gone. */
  pendingApprovals: VoiceCallApprovalPresentation[];
  partialTranscript?: string;
}

export interface VoiceDelegationUpdateMessage {
  type: "voice_delegation_update";
  callId: string;
  controlSessionId: string;
  eventSeq: number;
  delegationId: string;
  utteranceId: string;
  kind: VoiceCallDelegationUpdateKind;
  text: string;
  createdAt: number;
}

/**
 * Client → Server messages.
 *
 * All messages may include an optional `requestId` for response correlation.
 * Commands return a `command_result` with the same requestId.
 */
export type ClientMessage =
  // ── Prompting ──
  (
    | {
        type: "prompt";
        message: string;
        attachments?: ChatAttachmentRef[];
        /** Places from panes, rendered before `message` for the model only. */
        context?: PromptContextItem[];
        streamingBehavior?: "steer" | "followUp";
        requestId?: string;
        clientTurnId?: string;
      }
    | {
        type: "steer";
        message: string;
        attachments?: ChatAttachmentRef[];
        context?: PromptContextItem[];
        requestId?: string;
        clientTurnId?: string;
      }
    | {
        type: "follow_up";
        message: string;
        attachments?: ChatAttachmentRef[];
        context?: PromptContextItem[];
        requestId?: string;
        clientTurnId?: string;
      }
    | { type: "abort"; requestId?: string }
    | { type: "stop"; requestId?: string } // Abort current turn (alias for mobile UX)
    | { type: "stop_session"; requestId?: string } // Kill session process entirely
    // ── State ──
    | { type: "get_state"; requestId?: string }
    | { type: "get_messages"; requestId?: string }
    | { type: "get_session_stats"; requestId?: string }
    // One row of the stats' `promptSections` with its text.
    | { type: "get_prompt_section"; key: string; requestId?: string }
    // ── Message queue ──
    | { type: "get_queue"; requestId?: string }
    | { type: "remove_queued_message"; itemId: string; requestId?: string }
    | { type: "take_queue"; requestId?: string }
    // ── Model ──
    | {
        type: "set_model";
        provider: string;
        modelId: string;
        persist?: boolean;
        requestId?: string;
      }
    // ── Thinking ──
    | {
        type: "set_thinking_level";
        level: ThinkingLevel;
        persist?: boolean;
        requestId?: string;
      }
    // ── Session ──
    | { type: "reload"; requestId?: string }
    | { type: "set_session_name"; name: string; requestId?: string }
    | { type: "compact"; customInstructions?: string; requestId?: string }
    | { type: "get_fork_messages"; requestId?: string }
    | {
        type: "get_session_tree";
        filterMode?: "default" | "no-tools" | "user-only" | "labeled-only" | "all";
        requestId?: string;
      }
    | {
        type: "navigate_tree";
        targetId: string;
        summarize?: boolean;
        customInstructions?: string;
        replaceInstructions?: boolean;
        label?: string;
        requestId?: string;
      }
    // ── Commands ──
    | { type: "get_commands"; requestId?: string }
    | {
        type: "share_session";
        action?: "prepare" | "publish";
        redactionPolicy?: ShareSessionRedactionPolicy;
        requestId?: string;
      }
    // ── Extension UI dialog responses ──
    | {
        type: "extension_ui_response";
        id: string;
        value?: string;
        confirmed?: boolean;
        cancelled?: boolean;
        requestId?: string;
      }
    /**
     * A composable surface's action. The server answers with `extension_ui_surface`,
     * `extension_ui_patch`, or an error the card shows; idempotent per
     * `(surfaceId, compositeId, actionId, revision)`.
     */
    | ({ type: "extension_ui_action" } & ExtensionUISurfaceActionMessage)
    /**
     * What this client draws, sent once on subscribe. A client that sends none is sent the v1
     * widget projection of each composable surface; one that names
     * `extension-native-ui:v2:composites` is sent the surface itself, and the projections it
     * was handed cleared.
     */
    | { type: "client_capabilities"; capabilities: string[]; requestId?: string }
    // ── Continuous voice control (focused session stream) ──
    | {
        type: "voice_call_start";
        clientCallId: string;
        requestId?: string;
      }
    | {
        type: "voice_call_attach";
        callId: string;
        lastEventSeq?: number;
        requestId?: string;
      }
    | {
        type: "voice_call_keepalive" | "voice_call_end";
        callId: string;
        controllerLeaseEpoch: number;
        requestId?: string;
      }
    /**
     * The phone heard the caller over the agent and stopped playback. The server drops the
     * reply being said and queued, then answers with a `command_result` for `requestId`: call
     * audio after that result is new speech, so the phone drops call audio until it arrives.
     */
    | {
        type: "voice_call_barge_in";
        callId: string;
        controllerLeaseEpoch: number;
        requestId: string;
      }
    // ── Dictation (dedicated ASR stream) ──
    | { type: "dictation_start"; contextualStrings?: string[] }
    | { type: "dictation_stop" }
    | { type: "dictation_cancel" }
  ) & {
    /**
     * Optional target session for split stream routing.
     * Focused session streams bind this in the URL.
     */
    sessionId?: string;
  };

/** Structured option for the ask extension UI. */
export interface AskOption {
  value: string;
  label: string;
  description?: string;
  /** Markdown page that explains the option; clients open it on tap. */
  detail?: string;
}

/** A single question in an ask request, with its own options and selection mode. */
export interface AskQuestion {
  id: string;
  question: string;
  /** Markdown note on what the question is about. */
  context?: string;
  options: AskOption[];
  multiSelect?: boolean;
}

export interface ExtensionUIAccessibility {
  label?: string;
  value?: string;
  hint?: string;
}

export interface ExtensionUITextSpan {
  text: string;
  role?: "primary" | "secondary" | "muted" | "accent" | "success" | "warning" | "danger" | "code";
  traits?: Array<"bold" | "italic" | "monospaced" | "strikethrough" | "underline">;
  link?: string;
}

export interface ExtensionUIActivityRow {
  id: string;
  title: string;
  subtitle?: string;
  detail?: string;
  state?: "queued" | "running" | "success" | "warning" | "error" | "inactive";
  progress?: number;
  /** Epoch milliseconds the row's current state began; clients show the time since, ticking it themselves. */
  since?: number;
  link?: string;
  children?: ExtensionUIActivityRow[];
  /** Disclosure content. Tapping the row shows or hides it; clients render it only while shown. */
  blocks?: ExtensionUINativeBlock[];
}

export type ExtensionUINativeBlock =
  | ({ id?: string; accessibility?: ExtensionUIAccessibility } & {
      type: "text";
      spans: ExtensionUITextSpan[];
    })
  | ({ id?: string; accessibility?: ExtensionUIAccessibility } & {
      type: "markdown";
      markdown: string;
    })
  | ({ id?: string; accessibility?: ExtensionUIAccessibility } & {
      type: "section";
      title?: string;
      subtitle?: string;
      blocks: ExtensionUINativeBlock[];
    })
  | ({ id?: string; accessibility?: ExtensionUIAccessibility } & {
      type: "activityList";
      rows: ExtensionUIActivityRow[];
    })
  | ({ id?: string; accessibility?: ExtensionUIAccessibility } & {
      type: "progress";
      label?: string;
      value?: number;
      indeterminate?: boolean;
    })
  | ({ id?: string; accessibility?: ExtensionUIAccessibility } & {
      type: "terminal";
      /** Styled lines. Required unless `text` is present. */
      lines?: ExtensionUITextSpan[][];
      /** Raw terminal output (ANSI SGR, CR, cursor motion). Clients resolve it like bash output. */
      text?: string;
    })
  | ({ id?: string; accessibility?: ExtensionUIAccessibility } & {
      type: "code";
      language?: string;
      text: string;
    })
  | ({ id?: string; accessibility?: ExtensionUIAccessibility } & { type: "divider" })
  | ({ id?: string; accessibility?: ExtensionUIAccessibility } & {
      type: "spacer";
      size?: "small" | "medium" | "large";
    })
  | ({ id?: string; accessibility?: ExtensionUIAccessibility } & {
      type: "table";
      columns: string[];
      rows: (string | number | null)[][];
      truncated?: boolean;
    })
  | ({ id?: string; accessibility?: ExtensionUIAccessibility } & {
      type: "chart";
      kind: "bar" | "line" | "pie";
      title?: string;
      labels: string[];
      series: Array<{ name?: string; values: number[] }>;
      truncated?: boolean;
    });

/** Pane hints: an allow-listed SF Symbol, and the width that sets only the pane's first width. */
export interface ExtensionUISurfacePanelHints {
  icon?: string;
  size?: "narrow" | "regular" | "wide";
}

export interface ExtensionUINativePresentation extends ExtensionUISurfacePanelHints {
  style: "surfacePanel";
  title?: string;
  subtitle?: string;
}

export interface ExtensionUINativeFallback {
  text?: string;
  lines?: string[];
}

export interface ExtensionUINativeSurface {
  version: 1;
  id: string;
  source: "widget";
  presentation: ExtensionUINativePresentation;
  blocks: ExtensionUINativeBlock[];
  fallback?: ExtensionUINativeFallback;
}

// ─── Composable extension surfaces (v2) ───
//
// An extension declares what a surface is; the host draws it. `statusCard`, `checklist`,
// `dataTable`, and `actionBar` are the closed set of composites; `blocks` is the open one, a tree
// of primitives the same way. Every section carries the same four things — a header, a required
// `state` with the words for empty and failure, the action ids it offers, and `fallback.text` —
// plus an optional `tone`. No colour, font, padding, or size exists on the wire.

export type ExtensionUISurfaceTone = "neutral" | "accent" | "success" | "warning" | "danger";

/** `loading`, `empty`, `failure`, or `content`; the host paints each in its own idiom. */
export type ExtensionUISurfaceStateKind = "loading" | "empty" | "failure" | "content";

export interface ExtensionUISurfaceState {
  kind: ExtensionUISurfaceStateKind;
  /** Required for `empty` and `failure`: the host's heading for what it found. */
  title?: string;
  /** Required for `empty` and `failure`: the sentence the host shows under the heading. */
  message?: string;
}

export interface ExtensionUISurfaceHeader {
  title: string;
  subtitle?: string;
}

export interface ExtensionUISurfaceFallback {
  text: string;
}

/** What an action looks like wherever it is offered. */
export interface ExtensionUISurfaceActionDefinition {
  title: string;
  role?: "primary" | "secondary" | "destructive";
  /**
   * Declared optimistic state, for the round trip only: the client may paint this on the pressed
   * action until an answer arrives. Data never changes locally; the server stays authoritative.
   * Every action that carries a request id ends with `extension_ui_settled` for it, whatever it
   * had to draw, so the client always has that frame to clear the pending state on.
   */
  pending?: { title?: string; disabled?: string[] };
}

/** An atom fills a slot a composite exposes; atoms never sit at a surface's top level. */
export type ExtensionUISurfaceAtom =
  | { type: "text"; spans: ExtensionUITextSpan[] }
  | { type: "markdown"; markdown: string }
  | { type: "progress"; label?: string; value?: number }
  | { type: "divider" }
  | { type: "spacer"; size?: "small" | "medium" | "large" };

/** A row's own state, the vocabulary v1 activity rows already use. */
export type ExtensionUISurfaceItemState =
  "queued" | "running" | "success" | "warning" | "error" | "inactive";

interface ExtensionUISurfaceCompositeBase {
  /** Stable within the surface: patch paths and accessibility ids are built from it. */
  id: string;
  header: ExtensionUISurfaceHeader;
  state: ExtensionUISurfaceState;
  /** Action ids from the surface's action table, in the order the host draws them. */
  actions?: string[];
  fallback: ExtensionUISurfaceFallback;
  tone?: ExtensionUISurfaceTone;
}

export interface ExtensionUIStatusCardComposite extends ExtensionUISurfaceCompositeBase {
  composite: "statusCard";
  phase: ExtensionUISurfaceItemState;
  steps?: Array<{
    id: string;
    title: string;
    state: ExtensionUISurfaceItemState;
    detail?: string;
    extra?: ExtensionUISurfaceAtom[];
  }>;
}

export interface ExtensionUIChecklistComposite extends ExtensionUISurfaceCompositeBase {
  composite: "checklist";
  items: Array<{
    id: string;
    title: string;
    state: ExtensionUISurfaceItemState;
    detail?: string;
  }>;
}

export interface ExtensionUIDataTableComposite extends ExtensionUISurfaceCompositeBase {
  composite: "dataTable";
  columns: Array<{ id: string; title: string; kind?: "text" | "number" }>;
  rows: Array<{
    id: string;
    /** By column id; a missing cell is empty. */
    cells: Record<string, string | number | null>;
    /** Row actions, from the surface's action table. */
    actions?: string[];
  }>;
  sort?: { columnId: string; descending?: boolean };
  selectedRowId?: string;
}

export interface ExtensionUIActionBarComposite extends ExtensionUISurfaceCompositeBase {
  composite: "actionBar";
}

/**
 * A tree of tappable primitives: the composite that lets a surface ship a new design from the
 * server with no app build. It reuses the shared state, fallback, tone, and action fields so
 * loading, empty, and failure work exactly as they do for the closed composites.
 */
export interface ExtensionUIBlocksComposite {
  composite: "blocks";
  id: string;
  /** The host's drawer heading for this region; a bare tree may have none. */
  header?: ExtensionUISurfaceHeader;
  state: ExtensionUISurfaceState;
  /** Action ids from the surface's action table, drawn after the body. */
  actions?: string[];
  fallback: ExtensionUISurfaceFallback;
  tone?: ExtensionUISurfaceTone;
  body: ExtensionUISurfaceNode;
}

export type ExtensionUISurfaceSection =
  | ExtensionUIStatusCardComposite
  | ExtensionUIChecklistComposite
  | ExtensionUIDataTableComposite
  | ExtensionUIActionBarComposite
  | ExtensionUIBlocksComposite;

/** One tap a node offers: an action id from the surface's table, plus the values it sends. */
export interface ExtensionUISurfaceNodeAction {
  id: string;
  /** Collected values the tap carries; the action round trip takes scalars only. */
  values?: Record<string, string | number | boolean>;
  /** Declared optimistic state for the round trip only, as an action's own `pending` is. */
  pending?: { title?: string; disabled?: string[] };
}

export type ExtensionUISurfaceNodeSpacing = "tight" | "normal";
export type ExtensionUISurfaceNodeAlign = "leading" | "center" | "trailing" | "spread";
/** The whole type ramp: a node never names a font, a size, or a colour. */
export type ExtensionUISurfaceTextStyle = "body" | "headline" | "caption" | "mono";
export type ExtensionUISurfaceNodeRole = "primary" | "secondary" | "destructive";
export type ExtensionUISurfaceElapsedFormat = "clock" | "short";

interface ExtensionUISurfaceNodeBase {
  /**
   * Stable within the surface, and unique across all of it: two trees, or a tree and the pill,
   * never share a node id. A patch path carries `sections.N` so per-section scoping would do,
   * but a tap names only the node, and one namespace is the rule this validator enforces.
   * Required wherever the node offers an action.
   */
  id?: string;
  accessibility?: ExtensionUIAccessibility;
}

/**
 * A count the client ticks itself from `since` (epoch milliseconds), so a live timer costs the
 * server no traffic. A time in the future reads 0:00. `clock` is 0:42 / 1:05:10, the default;
 * `short` is 42s / 5m / 1h 5m.
 */
export interface ExtensionUISurfaceElapsedNode extends ExtensionUISurfaceNodeBase {
  type: "elapsed";
  since: number;
  style?: ExtensionUISurfaceTextStyle;
  tone?: ExtensionUISurfaceTone;
  format?: ExtensionUISurfaceElapsedFormat;
}

/**
 * One tile of a `tiles` node: a place the host opens, drawn as the Pinned screen draws a pin. `id`
 * is unique across the surface. `link` is an `oppi://` pane link to a route a pin can name
 * (`protocol/links.json`), on the session's own server. Without `title` the tile shows the target's
 * own name; without `subtitle`, what the host reads of it (a PDF's pages) or where
 * it lives.
 */
export interface ExtensionUISurfaceTile {
  id: string;
  link: string;
  title?: string;
  subtitle?: string;
}

/** A blocks node: a primitive the host draws with views it already ships. */
export type ExtensionUISurfaceNode =
  | (ExtensionUISurfaceNodeBase & {
      type: "row";
      children: ExtensionUISurfaceNode[];
      spacing?: ExtensionUISurfaceNodeSpacing;
      align?: ExtensionUISurfaceNodeAlign;
      /** The active item of a set, drawn the way the host draws a selected row. */
      selected?: boolean;
      disabled?: boolean;
      action?: ExtensionUISurfaceNodeAction;
      /**
       * A URL a tap opens in the app, in place of an `action`: an `oppi://` link, a web page, or an
       * internal URL of the surface's session that the app shows (`proc://bash-3`). A client
       * without links draws the node without the tap.
       */
      link?: string;
    })
  | (ExtensionUISurfaceNodeBase & {
      type: "stack";
      children: ExtensionUISurfaceNode[];
      spacing?: ExtensionUISurfaceNodeSpacing;
      disabled?: boolean;
      action?: ExtensionUISurfaceNodeAction;
      /** As on `row`. */
      link?: string;
    })
  | (ExtensionUISurfaceNodeBase & {
      type: "group";
      title: string;
      /** Start folded; the host remembers the state it was last left in. */
      collapsed?: boolean;
      children: ExtensionUISurfaceNode[];
    })
  | (ExtensionUISurfaceNodeBase & {
      type: "text";
      text: string;
      style?: ExtensionUISurfaceTextStyle;
      tone?: ExtensionUISurfaceTone;
      /** The active item of a segmented filter set. */
      selected?: boolean;
      disabled?: boolean;
      action?: ExtensionUISurfaceNodeAction;
    })
  | ExtensionUISurfaceElapsedNode
  | (ExtensionUISurfaceNodeBase & { type: "markdown"; markdown: string })
  | (ExtensionUISurfaceNodeBase & {
      type: "badge";
      text: string;
      tone?: ExtensionUISurfaceTone;
      /** An SF Symbol name from the server's allow-list, drawn before the text. */
      icon?: string;
      selected?: boolean;
      disabled?: boolean;
      action?: ExtensionUISurfaceNodeAction;
    })
  | (ExtensionUISurfaceNodeBase & {
      type: "icon";
      /** An SF Symbol name from the server's allow-list, or `working`: the host's still working mark. */
      name: string;
      tone?: ExtensionUISurfaceTone;
    })
  | (ExtensionUISurfaceNodeBase & {
      type: "progress";
      /** 0–1; absent means indeterminate. */
      value?: number;
      kind?: "bar" | "ring";
      label?: string;
      tone?: ExtensionUISurfaceTone;
    })
  | (ExtensionUISurfaceNodeBase & {
      type: "keyValue";
      pairs: Array<{ key: string; value: string; tone?: ExtensionUISurfaceTone }>;
    })
  | (ExtensionUISurfaceNodeBase & {
      type: "table";
      columns: string[];
      rows: Array<{
        /** Required when the row offers actions: a tap names the row it belongs to. */
        id?: string;
        cells: Array<string | number | null>;
        actions?: ExtensionUISurfaceNodeAction[];
      }>;
      truncated?: boolean;
    })
  | (ExtensionUISurfaceNodeBase & {
      type: "chart";
      kind: "bar" | "line" | "pie";
      title?: string;
      labels: string[];
      series: Array<{ name?: string; values: number[] }>;
      truncated?: boolean;
    })
  | (ExtensionUISurfaceNodeBase & {
      type: "code";
      language?: string;
      text: string;
      /** Opens with its lines wrapped; the reader can still turn wrapping off. */
      wrap?: boolean;
    })
  | (ExtensionUISurfaceNodeBase & { type: "divider" })
  | (ExtensionUISurfaceNodeBase & {
      type: "spacer";
      size?: "small" | "medium" | "large";
    })
  | (ExtensionUISurfaceNodeBase & {
      type: "button";
      id: string;
      title: string;
      role?: ExtensionUISurfaceNodeRole;
      /** An SF Symbol name from the server's allow-list. */
      icon?: string;
      /** The active item of a set of buttons, drawn the way the host draws a selection. */
      selected?: boolean;
      /** A disabled control sends nothing, and the host refuses a tap that names one. */
      disabled?: boolean;
      action: ExtensionUISurfaceNodeAction;
    })
  | (ExtensionUISurfaceNodeBase & {
      type: "toggle";
      id: string;
      title: string;
      value: boolean;
      disabled?: boolean;
      action: ExtensionUISurfaceNodeAction;
    })
  | (ExtensionUISurfaceNodeBase & {
      type: "menu";
      id: string;
      title?: string;
      icon?: string;
      disabled?: boolean;
      items: Array<{
        id?: string;
        title: string;
        role?: ExtensionUISurfaceNodeRole;
        action: ExtensionUISurfaceNodeAction;
      }>;
    })
  | (ExtensionUISurfaceNodeBase & {
      type: "tiles";
      items: ExtensionUISurfaceTile[];
    });

/** What a pill may hold: inline facts, never a control and never its own tap target. */
export type ExtensionUISurfacePillNode =
  | (ExtensionUISurfaceNodeBase & {
      type: "text";
      text: string;
      style?: ExtensionUISurfaceTextStyle;
      tone?: ExtensionUISurfaceTone;
    })
  | (ExtensionUISurfaceNodeBase & { type: "badge"; text: string; tone?: ExtensionUISurfaceTone })
  | (ExtensionUISurfaceNodeBase & { type: "icon"; name: string; tone?: ExtensionUISurfaceTone })
  | ExtensionUISurfaceElapsedNode
  | (ExtensionUISurfaceNodeBase & {
      type: "progress";
      value?: number;
      kind?: "bar" | "ring";
      label?: string;
    });

/**
 * The strip pill's own content: a row of inline nodes, so a surface can say what it is at a
 * glance. Without one the client derives the pill from the header. `pill` is a reserved composite
 * id: a pill tap names it.
 */
export interface ExtensionUISurfacePill {
  content: ExtensionUISurfaceNodeBase & {
    type: "row";
    children: ExtensionUISurfacePillNode[];
    spacing?: ExtensionUISurfaceNodeSpacing;
    align?: ExtensionUISurfaceNodeAlign;
  };
  tap: "drawer" | { action: ExtensionUISurfaceNodeAction };
}

export type ExtensionUISurfaceCompositeKind = ExtensionUISurfaceSection["composite"];

export interface ExtensionUISurfacePlacement {
  /** `strip`: the pill opens the drawer. `panel`: it opens the pane (older clients get `strip`). */
  kind: "strip" | "panel";
  preferred?: "aboveComposer" | "belowComposer";
}

/**
 * A composable surface, version 2. `persistent` replaces by key and survives turns until cleared
 * or the session ends; `oneShot` needs an absolute `timeoutAt` deadline and settles before it.
 */
export interface ExtensionUISurface {
  version: 2;
  id: string;
  title: string;
  placement: ExtensionUISurfacePlacement;
  panel?: ExtensionUISurfacePanelHints;
  lifecycle: "persistent" | "oneShot";
  /** `oneShot` only, required there: epoch milliseconds the surface settles by. */
  timeoutAt?: number;
  header: ExtensionUISurfaceHeader;
  /** The strip's pill content; without one the client derives the pill from the header. */
  pill?: ExtensionUISurfacePill;
  sections: ExtensionUISurfaceSection[];
  /** Every action id any section offers, with the words and role the host draws. */
  actions: Record<string, ExtensionUISurfaceActionDefinition>;
  fallback: ExtensionUISurfaceFallback;
  /** Server-owned: advances on every published change, and stays above a dismissed surface's. */
  revision: number;
  extensionScopeId?: string;
  extensionDisplayName?: string;
  publishedAt?: number;
}

/** A client's answer to a surface action; `values` are the values the card collected. */
export interface ExtensionUISurfaceActionMessage {
  surfaceId: string;
  compositeId: string;
  actionId: string;
  /** The table row or activity row the action belongs to, for a row action. */
  rowId?: string | null;
  /** The blocks node that offered the action; absent for a section-level action. */
  nodeId?: string | null;
  revision: number;
  values?: Record<string, string | number | boolean>;
  requestId?: string;
}

/**
 * An answer to an action, applied to its own card: a JSON merge by dotted path (validated like a
 * full surface), a whole replacement surface, or an error the card shows.
 */
export type ExtensionUISurfaceActionAnswer =
  | { patch: Record<string, unknown> }
  | { surface: ExtensionUISurface }
  | { error: { compositeId: string; message: string } };

export type ExtensionUINotifyType = "info" | "warning" | "error";
export type ExtensionUIWidgetPlacement = "aboveEditor" | "belowEditor";

export interface ExtensionUIWorkingIndicator {
  frames?: string[];
  intervalMs?: number;
}

// ─── Pairing approval ───

/**
 * A new device waiting for an existing device to approve it (`GET /auth/pairing-approvals`).
 * The approver signs `oppi:pair-approve:v1.<id>.<keyThumbprint>` with its device key.
 */
export interface PendingPairingApproval {
  id: string;
  deviceName: string;
  method: PairingMethod;
  source?: string;
  requestedAt: number;
  expiresAt: number;
  /** RFC 7638 SHA-256 JWK thumbprint of the new device's P-256 key, base64url. */
  keyThumbprint: string;
}

export type PairingApprovalOutcome = "approved" | "denied" | "expired";

// ─── Global App Event Stream Messages ───

export type AppEventSessionLifecycleType =
  "session_created" | "session_imported" | "session_discovered";

export interface AppEventBase {
  type: string;
  emittedAt: number;
}

export interface AppEventSessionBase extends AppEventBase {
  sessionId: string;
  workspaceId?: string;
}

export type AppEventMessage =
  | {
      type: "app_events_connected";
      serverTime: number;
      snapshotRequired: true;
    }
  | (AppEventSessionBase & {
      type: AppEventSessionLifecycleType;
      summary: SessionSummary;
    })
  | (AppEventSessionBase & {
      type: "session_summary";
      summary: SessionSummary;
    })
  | (AppEventSessionBase & {
      type: "session_deleted";
    })
  | (AppEventSessionBase & {
      type: "session_ended";
      reason: string;
    })
  | (AppEventSessionBase & {
      type: "stop_requested" | "stop_confirmed" | "stop_failed";
      source?: string;
      reason?: string;
    })
  | (AppEventSessionBase & {
      type: "session_error";
      message: string;
      code?: string;
      fatal?: boolean;
    })
  | (AppEventSessionBase & {
      type: "extension_ui_request";
      id: string;
      method: string;
      title?: string;
      options?: string[];
      message?: string;
      placeholder?: string;
      prefill?: string;
      timeout?: number;
      timeoutAt?: number;
      questions?: AskQuestion[];
      allowCustom?: boolean;
      /** A confirm's address to open, shown whole with its host named. */
      url?: string;
      extensionScopeId?: string;
      extensionDisplayName?: string;
    })
  | (AppEventSessionBase & {
      type: "extension_ui_notification";
      method: string;
      message?: string;
      notifyType?: ExtensionUINotifyType;
      statusKey?: string;
      statusText?: string;
      title?: string;
      text?: string;
      widgetKey?: string;
      widgetLines?: string[];
      widgetPlacement?: ExtensionUIWidgetPlacement;
      extensionScopeId?: string;
      extensionDisplayName?: string;
      nativeSurface?: ExtensionUINativeSurface;
      workingIndicator?: ExtensionUIWorkingIndicator;
      workingVisible?: boolean;
      hiddenThinkingLabel?: string;
      toolsExpanded?: boolean;
    })
  | (AppEventSessionBase & {
      type: "extension_ui_settled";
      id: string;
    })
  | (AppEventBase & {
      type: "workspace_git_changed";
      workspaceId: string;
      worktreeId?: string;
      sessionId?: string;
      reason?: string;
    })
  | (AppEventBase & {
      /** A layouts folder of this workspace changed: re-read `GET /workspaces/{id}/layouts`. */
      type: "workspace_layouts_changed";
      workspaceId: string;
    })
  | (AppEventBase & { type: "workspaces_changed" }) // a workspace was created, changed or deleted: re-read `GET /workspaces`
  | (AppEventBase & { type: "pins_changed"; revision: number }) // re-read `GET /pins`
  | (AppEventBase & { type: "features_changed" }) // re-read `/server/info`: its `features`, or which views its `serverMenu` lists
  | (AppEventBase & { type: "live_streams_changed" }) // re-read `GET /media/v1/streams`
  | (AppEventBase & { type: "pairing_approval_requested"; approval: PendingPairingApproval })
  | (AppEventBase & {
      type: "pairing_approval_settled";
      approvalId: string;
      outcome: PairingApprovalOutcome;
    })
  // Sent to the chosen device's socket alone, never broadcast: read `GET /render/requests/{id}`.
  | (AppEventBase & { type: "render_requested"; requestId: string; expiresAt: number })
  // The server ended or moved the device's request: drop its prompt or drawing.
  | (AppEventBase & {
      type: "render_settled";
      requestId: string;
      outcome: RenderSettledOutcome;
    });

export type AssistantMessageContentPart =
  | { kind: "text" | "thinking"; content: string; contentIndex: number; id?: string }
  | { kind: "tool"; contentIndex: number; toolCallId?: string; id?: string }
  | { kind: "boundary"; contentIndex: number; id?: string };

// Server → Client
export type ServerMessage =
  // ── Connection ──
  (
    | { type: "connected"; session: Session; currentSeq?: number; runtimeEpoch?: string }
    | {
        type: "stream_connected";
        userName: string;
        /**
         * Server dictation is configured (a dictation manager exists). Informational: the app
         * routes dictation by `/server/info` `capabilities.dictationStream`, which also needs
         * the backend to answer (`VoiceBackendHealth`).
         */
        serverDictationAvailable: boolean;
      }
    | { type: "state"; session: Session }
    | { type: "session_summary"; summary: SessionSummary }
    | { type: "session_ended"; reason: string }
    | { type: "session_deleted"; sessionId: string }
    | { type: "stop_requested"; source: "user" | "timeout" | "server"; reason?: string }
    | { type: "stop_confirmed"; source: "user" | "timeout" | "server"; reason?: string }
    | { type: "stop_failed"; source: "user" | "timeout" | "server"; reason: string }
    | { type: "error"; error: string; code?: string; fatal?: boolean }
    // ── Agent lifecycle ──
    | { type: "agent_start" }
    | { type: "agent_end" }
    | { type: "agent_settled" }
    | {
        type: "message_end";
        role: "user" | "assistant";
        /** Complete text projection retained for older clients. */
        content: string;
        /** Pi SessionEntry.id once the message is persisted. */
        entryId?: string;
        /** User role only: another agent session sent this input; `content` is its displayed text. */
        origin?: MessageOrigin;
        /** User role only: places the message carried, without anchors; `content` is the typed text. */
        context?: PromptContextItem[];
        /** Ordered assistant structure for clients that can render split content. */
        assistantContent?: AssistantMessageContentPart[];
      }
    | {
        /** Pi's cache-miss notice, live only, while `notices.cacheMisses` is on; its history row is a `system` event. */
        type: "cache_miss";
        id: string;
        message: string;
      }
    | {
        /**
         * Live user notice: not transcript, not model context, not cache billing. Also Pi's cache-warming,
         * compaction-cost and reasoning-drop notice while that kind is on; history carries the same text as a
         * `system` event with the same id.
         */
        type: "notice";
        id: string;
        message: string;
      }
    | {
        /** Visible custom message, same card history projects. Not model-only. */
        type: "custom_card";
        id: string;
        text: string;
        presentation: {
          kind: "custom";
          title: string;
          subtitle?: string;
          status?: string;
          body?: string;
          fields?: { label: string; value: string }[];
          accent?: "info" | "success" | "warning" | "error";
        };
      }
    // ── Streaming ──
    | { type: "text_delta"; delta: string; contentIndex?: number }
    | { type: "thinking_delta"; delta: string; contentIndex?: number }
    | {
        type: "audio_stream";
        kind: "audio-stream";
        id: string;
        event: "metadata" | "chunk" | "done" | "error";
        mimeType: "audio/wav" | "audio/pcm; codecs=s16le";
        sampleRate?: number;
        channels?: number;
        chunkIndex?: number;
        audioBase64?: string;
        text?: string;
        durationSeconds?: number;
        metrics?: Record<string, unknown>;
        playbackBehavior?: "tapToPlay" | "playNow";
      }
    // ── Tool execution ──
    | {
        type: "tool_start";
        parentToolCallId?: string;
        outputPresentation?: ToolOutputPresentation;
        inputPresentation?: ToolInputPresentation;
        display?: ToolDisplay;
        tool: string;
        args: Record<string, unknown>;
        toolCallId?: string;
        callSegments?: StyledSegment[];
      }
    | {
        type: "tool_update";
        parentToolCallId?: string;
        outputPresentation?: ToolOutputPresentation;
        inputPresentation?: ToolInputPresentation;
        display?: ToolDisplay;
        tool: string;
        args: Record<string, unknown>;
        toolCallId?: string;
        callSegments?: StyledSegment[];
      }
    | {
        type: "tool_output";
        parentToolCallId?: string;
        output: string;
        outputAvailability?: ToolOutputAvailability;
        isError?: boolean;
        toolCallId?: string;
        /** "append" (default) or "replace" — replace means output is a bounded tail preview. */
        mode?: "append" | "replace";
        /** True when the server truncated output to a tail preview. */
        truncated?: boolean;
        /** Total bytes of full output on the server (hint for UI). */
        totalBytes?: number;
        /** Optional structured details for in-flight tool presentation updates. */
        details?: unknown;
      }
    | {
        type: "tool_end";
        parentToolCallId?: string;
        outputAvailability?: ToolOutputAvailability;
        outputPresentation?: ToolOutputPresentation;
        nestedCalls?: NestedToolCalls;
        tool: string;
        toolCallId?: string;
        details?: unknown;
        isError?: boolean;
        resultSegments?: StyledSegment[];
      }
    // ── Message queue ──
    | { type: "queue_state"; queue: MessageQueueState }
    | {
        type: "queue_item_started";
        kind: MessageQueueKind;
        item: MessageQueueItem;
        queueVersion: number;
      }
    // ── Turn delivery acknowledgements (idempotent send contract) ──
    | {
        type: "turn_ack";
        command: TurnCommand;
        clientTurnId: string;
        stage: TurnAckStage;
        requestId?: string;
        duplicate?: boolean;
      }
    // ── Command responses (keyed by requestId for correlation) ──
    // Lifecycle commands such as abort/stop report request acceptance here.
    // Clients must wait for stop_confirmed/stop_failed to observe settled stop state.
    | {
        type: "command_result";
        command: string;
        requestId?: string;
        success: boolean;
        data?: unknown;
        error?: string;
        /**
         * On a failure a client can act on, a stable name for it beside `error`:
         * `model_provider_required` when a prompt's model has no signed-in provider. A client
         * shows its own words and action for a code it knows, never `error`, which is the
         * runtime's text for the CLI and logs. Absent on every other failure.
         */
        code?: string;
      }
    // ── Compaction ──
    | { type: "compaction_start"; reason: string }
    | {
        type: "compaction_end";
        aborted: boolean;
        willRetry: boolean;
        summary?: string;
        tokensBefore?: number;
        errorMessage?: string;
      }
    // ── Retry ──
    | {
        type: "retry_start";
        attempt: number;
        maxAttempts: number;
        delayMs: number;
        errorMessage: string;
      }
    | { type: "retry_end"; success: boolean; attempt: number; finalError?: string }
    // ── Extension UI forwarding ──
    | {
        type: "extension_ui_request";
        id: string;
        sessionId: string;
        method: string;
        title?: string;
        options?: string[];
        message?: string;
        placeholder?: string;
        prefill?: string;
        timeout?: number;
        timeoutAt?: number;
        // ── Ask extension fields (method: "ask") ──
        questions?: AskQuestion[];
        allowCustom?: boolean;
        /** A confirm's address to open, shown whole with its host named. */
        url?: string;
        extensionScopeId?: string;
        extensionDisplayName?: string;
      }
    | {
        type: "extension_ui_notification";
        method: string;
        message?: string;
        notifyType?: ExtensionUINotifyType;
        statusKey?: string;
        statusText?: string;
        title?: string;
        text?: string;
        widgetKey?: string;
        widgetLines?: string[];
        widgetPlacement?: ExtensionUIWidgetPlacement;
        extensionScopeId?: string;
        extensionDisplayName?: string;
        nativeSurface?: ExtensionUINativeSurface;
        workingIndicator?: ExtensionUIWorkingIndicator;
        workingVisible?: boolean;
        hiddenThinkingLabel?: string;
        toolsExpanded?: boolean;
      }
    | {
        type: "extension_ui_settled";
        id: string;
        sessionId: string;
      }
    // ── Composable extension surfaces (v2, capability `extension-native-ui:v2:composites`) ──
    // A client without it gets the v1 widget projection instead (`projectExtensionUISurfaceToV1`).
    | {
        type: "extension_ui_surface";
        surface: ExtensionUISurface;
        sessionId: string;
      }
    | {
        type: "extension_ui_patch";
        surfaceId: string;
        revision: number;
        /** Dotted paths into the surface, merged; `null` removes the field. */
        patch?: Record<string, unknown>;
        /** The surface is gone: dismissed, settled, or replaced by nothing. */
        removed?: boolean;
        sessionId: string;
      }
    /** Every surface this client was just sent whole; it drops any other surface it holds. */
    | { type: "extension_ui_live_surfaces"; surfaceIds: string[]; sessionId: string }
    // ── Git status (workspace/worktree-level, pushed after file-mutating tool calls) ──
    | {
        type: "git_status";
        workspaceId: string;
        worktreeId?: string;
        status: GitStatus;
      }
    // ── Pane layouts (only to sockets that declared `pane-layouts:v1`) ──
    /** A tracked `write`/`edit` of this session left a file in a layouts folder. */
    | ({ type: "layout_proposal" } & LayoutProposal)
    // ── Continuous voice control ──
    | ({ type: "voice_call_state" } & VoiceCallStateSnapshot)
    | VoiceDelegationUpdateMessage
    // ── Dictation ──
    | {
        type: "dictation_ready";
        sttProvider?: string;
        sttModel?: string;
        contextApplied?: boolean;
      }
    | {
        type: "dictation_result";
        text: string;
        committedText?: string;
        activeText?: string;
        snap?: boolean;
      }
    | {
        type: "dictation_final";
        text: string;
        committedText?: string;
        activeText?: string;
        /** The text may miss part of the take; older apps ignore it and keep the text. */
        incomplete?: true;
      }
    | { type: "dictation_error"; error: string; fatal: boolean }
    | StreamAuthRenewResultMessage
  ) & {
    seq?: number;
    /**
     * Session scope for split stream routing.
     * Bound session streams bind this in the URL but may still echo it on frames.
     */
    sessionId?: string;
  };

/**
 * `GET /sessions/:id/events`, plus the workspace equivalent.
 *
 * `catchUpComplete` describes only a live ring: false is a ring miss (`live` stays
 * true, `events` is empty, and `currentSeq` is the ring cursor). `live: false` means
 * the session exists but has no event ring. That is not a missing session and not a
 * ring miss. `currentSeq` is then 0 and must not be stored as a cursor.
 */
export interface SessionEventsResponse {
  events: ServerMessage[];
  currentSeq: number;
  runtimeEpoch?: string;
  /**
   * `pendingWake` is set only on a live snapshot, and only `true`: a background job or
   * supervised child will start the session's next turn, so `ready` is not a final answer yet.
   * Derived per request from the runtime; never stored.
   */
  session: Session & { pendingWake?: true };
  catchUpComplete: boolean;
  live: boolean;
}

// ── Durable conversation stream (experimental, capabilities.conversationStream v2) ──
//
// A replica of one durable conversation's `{ entries, docs }` on the focused session
// socket. Version 2 adds `attach { mode: "live" }` for the conversations the bound one owns
// (its subagents' live tails, multiplexed by `conversationId`) and `detach`. Frames are sent only after the client sends `attach`; the event frames above
// are unchanged. Frames carry no `seq`: the socket is ordered, and the resume cursor
// across reconnects is the last entry id the client holds.

/** Presentation of one tool call, rendered by the server's mobile renderer registry. */
export interface ConversationToolCallView {
  callSegments?: StyledSegment[];
  display?: ToolDisplay;
  inputPresentation?: ToolInputPresentation;
  outputPresentation?: ToolOutputPresentation;
}

/** Presentation of one tool result, rendered by the server's mobile renderer registry. */
export interface ConversationToolResultView {
  resultSegments?: StyledSegment[];
  outputPresentation?: ToolOutputPresentation;
  outputAvailability?: ToolOutputAvailability;
  /** Display name read from the result's details (MCP server and tool); overrides the call's. */
  display?: ToolDisplay;
  /** Tool calls the call made, from its result's details (`durableNestedCalls`), like classic `tool_end`. */
  nestedCalls?: NestedToolCalls;
}

/** A transcript card, sanitized like trace history (`sanitizeTranscriptCard`). */
export interface ConversationEntryCard {
  kind: "custom";
  title: string;
  subtitle?: string;
  status?: string;
  body?: string;
  fields?: Array<{ label: string; value: string }>;
  accent?: "info" | "success" | "warning" | "error";
  /** UTF-16 range of the card's terminal output in the admitted input (input cards only). */
  output?: {
    kind: "terminal";
    offset: number;
    length: number;
    command?: string;
    truncated?: boolean;
  };
  /** Epoch milliseconds. */
  at: number;
}

/**
 * One committed Durable entry: `EntryRecord` without storage internals (`conversationId`,
 * `byTaskId`, `head`, `edits`), plus server-rendered presentation. Clients upsert by `id`;
 * an id they do not hold goes in id order after the head entry.
 *
 * The content of a committed entry never changes. Its presentation can: an entry the trace
 * hides (`hidden`) is sent again as `{ id, kind, hidden: true }`, and one that stops being
 * hidden is sent again whole.
 */
/**
 * A model message with only the fields clients read (`projectMessage` in
 * `durable-conversation-view.ts`). Roles the projection does not list arrive whole.
 */
export interface ConversationMessageView {
  role: string;
  [field: string]: unknown;
}

export interface ConversationEntryView {
  id: number;
  kind: string;
  /**
   * Model messages with the fields clients read; tool-result `details` are sanitized like
   * trace history. Absent on input cards.
   */
  model?: ConversationMessageView[];
  /** Assistant entries: presentation by tool call id. */
  toolCalls?: Record<string, ConversationToolCallView>;
  /** Tool-result entries: presentation of the result. */
  toolResult?: ConversationToolResultView;
  /**
   * Shown as this card instead of its content: an extension-generated input (`inputCard`),
   * or an entry without model messages whose `data.card` is a valid card.
   */
  card?: ConversationEntryCard;
  /** The card replaces an extension-generated input, whose text is not sent. */
  inputCard?: true;
  /** Never shown: a partial answer from an attempt that was retried. Carries no content. */
  hidden?: true;
  /** User-role input another agent session sent (`oppi.agent-message`), validated like the trace. */
  origin?: MessageOrigin;
  /**
   * With `origin` or `context`: UTF-16 offset where the displayed text starts; the model-only
   * header before it is hidden.
   */
  textOffset?: number;
  /** A user input with places from panes (`oppi.user-input`): the items, without anchors. */
  context?: PromptContextItem[];
  /**
   * Assistant entries: this answer re-billed cached context, shown after it while Pi's
   * `notices.cacheMisses` is on. `id` is the live `cache_miss` frame's id, so a client that holds
   * the live row updates it in place. Usage stays on the server, so clients cannot derive it.
   * Cache warming, compaction costs and reasoning drops reach history as `system` events
   * (`cacheMiss: true`, the marker for any notice row) instead.
   */
  cacheMiss?: { id: string; message: string };
}

/**
 * The client projection of `pi.inbox`: the queued user inputs as the queue shows them
 * (`readQueuedInput`), steers and follow-ups in inbox order. Writes and extension-generated
 * inputs (input cards) stay on the server, and so does each input's model content.
 */
export interface ConversationQueueView {
  steering: MessageQueueItem[];
  followUp: MessageQueueItem[];
}

export type ConversationDocPath = ReadonlyArray<string | number>;

/**
 * Chord delta op (`@earendil-works/chord/delta`), applied in order to the client's copy
 * of one document. `r` replaces the document; `s` sets, `d` deletes; `a` appends to a
 * string; `t` drops that many leading characters of a string; `p` splices an array
 * (index, delete count, inserted items); `m` reorders an array (`new[i] = old[perm[i]]`).
 */
export type ConversationDocOp =
  | readonly ["r", unknown]
  | readonly ["s", ConversationDocPath, unknown]
  | readonly ["d", ConversationDocPath]
  | readonly ["a", ConversationDocPath, string]
  | readonly ["t", ConversationDocPath, number]
  | readonly ["p", ConversationDocPath, number, number, readonly unknown[]]
  | readonly ["m", ConversationDocPath, readonly number[]];

/** Server → client frames of the conversation stream. */
export type ConversationStreamServerMessage =
  | {
      /** Replaces the client's replica. Sent on attach, on an unusable cursor, and when the head moves. */
      type: "snapshot";
      conversationId: number;
      /** Id of the newest head entry (reset or compaction) that starts `entries`, or 0. */
      head: number;
      /** Older entries exist before the first entry sent. */
      hasOlder: boolean;
      /** Active entries in display order: the head entry first, when there is one. */
      entries: ConversationEntryView[];
      /** Client-visible documents by kind. */
      docs: Record<string, Record<string, unknown>>;
    }
  | {
      /** One coalesced batch of whole commits. */
      type: "update";
      conversationId: number;
      /** New entries, in order; upsert by id. */
      entries?: ConversationEntryView[];
      /** Ops per document kind; `null` means the document is gone. */
      docs?: Record<string, ConversationDocOp[] | null>;
    }
  | {
      /** Answer to `ConversationStreamOlder`: entries before `beforeEntryId`, oldest first. */
      type: "older";
      conversationId: number;
      entries: ConversationEntryView[];
      /** Still older entries exist. */
      hasOlder: boolean;
    };

/**
 * Client → server: start (or restart) a conversation stream on a focused session socket. A
 * socket streams each conversation at most once; an attach replaces that conversation's stream.
 */
export interface ConversationStreamAttach {
  type: "attach";
  /**
   * Default: the bound session's conversation. In `live` mode it may name any conversation the
   * bound one owns, directly or through its children (a subagent's).
   */
  conversationId?: number;
  /** Must be the socket's bound session when present. */
  sessionId?: string;
  /**
   * `full` (default): entries and every client document; only for the bound conversation.
   * `live`: the live tail only, the `pi.live` and `pi.inbox` documents and no entries; every
   * frame is a snapshot with `entries: []`, `head: 0`, `hasOlder: false`, then updates of
   * those documents.
   */
  mode?: "full" | "live";
  /** `full` mode: newest entry id the client holds; resumes with an `update` when still usable. */
  afterEntryId?: number;
  requestId?: string;
}

/**
 * Client → server: end this socket's stream of a conversation, answered by
 * `command_result { command: "detach" }` with a `requestId`. Detaching a conversation the socket
 * does not stream succeeds.
 */
export interface ConversationStreamDetach {
  type: "detach";
  conversationId: number;
  requestId?: string;
}

/**
 * Client → server: page entries older than the replica holds, on a socket that attached.
 * Answered by an `older` frame, then `command_result { command: "older" }` with a `requestId`.
 */
export interface ConversationStreamOlder {
  type: "older";
  /** The smallest entry id the client holds. */
  beforeEntryId: number;
  /** Visible entries to return; default 100, at most 500. */
  limit?: number;
  requestId?: string;
}

// ── HTTP model catalog (GET /models) ──

export type ModelAuthKind = "subscription" | "local" | "apiKey";

/** Model row returned by GET /models. */
export interface ModelInfo {
  id: string;
  name: string;
  provider: string;
  contextWindow?: number;
  authKind?: ModelAuthKind;
  thinkingLevels?: ThinkingLevel[];
  isDefault?: boolean;
}

// ── HTTP internal-URL view (GET /…/sessions/{id}/internal-url) ──

/**
 * One internal URL (`proc://bash-3`) as the app's viewer shows it: a status line, facts, the
 * command, and terminal output. The scheme's plugin fills it (`SchemeViewer`); the app reads only
 * these fields, so every scheme with a viewer takes the same screen.
 */
export interface InternalUrlView {
  /** The URL the view is of, with the full id (`proc://bash-3` for `proc://bash`). */
  url: string;
  /** A short name for the bar. */
  title: string;
  status: {
    /** The state in a word or two: `Running`, `Exit 65`, `Done`. */
    text: string;
    tone: "neutral" | "accent" | "success" | "warning" | "danger";
    /** Still changing: the app reads it again while it shows it. */
    live: boolean;
    /** Epoch milliseconds; with `endedAt`, the app shows how long it took, else how long so far. */
    startedAt?: number;
    endedAt?: number;
  };
  /** Label and value rows under the status. A `time` (epoch ms) is shown in the viewer's clock. */
  facts: Array<{ label: string; value?: string; time?: number }>;
  /** The command that made the output, shown whole. */
  command?: string;
  /**
   * The output from UTF-16 offset `start`, after the part the request said it holds (`from`) or,
   * when that is not in the window the server keeps, the whole window. `start` counts output the
   * producer dropped, so an appended read continues where the last one ended.
   */
  output: { start: number; text: string; truncated: boolean };
  /** `POST …/internal-url/stop` stops what the URL names. */
  stoppable: boolean;
}
