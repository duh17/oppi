import type {
  NestedToolCallRecord as PiNestedToolCallRecord,
  NestedToolCalls as PiNestedToolCalls,
} from "@earendil-works/pi-ai";
import type { AskQuestion, ConversationCardAnswer } from "./ask.js";
import type { PairingMethod } from "./device.js";
import type { GitStatus } from "./git.js";
import type { RenderSettledOutcome } from "./render-preview.js";
import type { Session, SessionSummary } from "./session.js";
import type { StyledSegment } from "./shared.js";
import type { StreamAuthRenewResultMessage } from "./stream-auth-renewal.js";
import type { ThinkingLevel } from "../thinking-levels.js";
import type { IconChoice } from "./icon.js";

/** Who sent a user-role input that the user did not type. Protocol shape. */
export type MessageOrigin =
  | {
      kind: "session";
      /** Sending session. */
      sessionId: string;
      name?: string;
      /** task: handed over at spawn; report: a background child's answer; message: `subagent send`. */
      intent: "task" | "report" | "message";
      /** A report only: how the child's run ended. Absent on other intents and older reports. */
      outcome?: "done" | "failed";
    }
  | {
      /** A sender that is no chat: a view, or a plugin of the host by itself (then with `source`). */
      kind: "view";
      /** The chat the message is in (kept so older apps decode `MessageOrigin`): it leads nowhere. */
      sessionId: string;
      /** The view's display title (e.g. "Work"), or the name the plugin's message is shown from. */
      name?: string;
      intent: "message";
      /** The calling view's id (e.g. "acme.work"), or the plugin's name. */
      view: string;
      /**
       * The plugin's title as the host knows it, never what the message claims: the card then says it is a
       * plugin's. Pi Roam only.
       */
      source?: string;
      /** With `source`: the sender's icon. Absent: the app's own for a plugin. */
      icon?: IconChoice;
    };

/** Producer-resolved identity; raw tool names remain separate. */
export interface ToolDisplay {
  /** Absent when only `icon` is known: clients name the call from its raw tool name. */
  title?: string;
  group?: string;
  /** Preserve an actual provider title verbatim rather than humanizing a name. */
  verbatim?: boolean;
  /**
   * The SF Symbol naming what the tool is (`"calendar"`, `"person.2"`), declared by the producer
   * that owns the tool. The app may draw its own art for a symbol it knows.
   */
  icon?: string;
}

export interface NestedToolCallRecord extends Omit<PiNestedToolCallRecord, "status"> {
  /** Future Pi statuses remain inspectable rather than dropping the call. */
  status: string;
  display?: ToolDisplay;
  /**
   * The call's tool details, sanitized like a top-level call's: live, the latest the tool
   * reported; on a result, the call's own result's. Omitted when over 8 KiB as JSON.
   */
  details?: unknown;
  /** Epoch ms the call started running; only on a running call in `pi.live.nestedCalls`. */
  startedAt?: number;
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
  /**
   * False when the item carries links/mentions the phone cannot restore into its composer;
   * omitted or true otherwise. Clients hide per-item Edit and offer only Remove when false.
   */
  carried?: boolean;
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

/** A voice feature that takes a person's audio or text, as `voiceBackends[].feature` names it. */
export type AiVoiceFeature = "dictation" | "liveVoice" | "speech";

/**
 * What the person sending has allowed on this device for this server. An app puts it on every
 * message that carries their words or voice, and on a model switch; the server refuses one it
 * does not cover with `ai_sharing_required`. A message without it is not checked: schedules,
 * agents, the CLI and older apps.
 */
export interface AiSharing {
  /** Model providers, each with the hosts allowed (`endpointHost`); without hosts, any host. */
  providers: { id: string; hosts?: string[] }[];
  /** Voice services by `voiceBackends[].target`. */
  dictation?: string[];
  liveVoice?: string[];
  /** Read aloud (`POST /speech`). */
  speech?: string[];
}

/** A model provider at the host a request would go to. */
export interface ModelRecipient {
  /** The provider id a permission names (`AiSharing.providers[].id`). */
  provider: string;
  name: string;
  /** As `ModelInfo.endpointHost`; absent when unknown. */
  host?: string;
  destination: ModelDestination;
}

/** The voice service that would get a person's audio, or the text to read aloud. */
export interface VoiceRecipient {
  feature: AiVoiceFeature;
  /** As `voiceBackends[].target`. */
  target: string;
  name: string;
  host?: string;
  destination: ModelDestination;
}

/** Who has to be allowed before what is sent goes on. */
export type AiSharingRecipient = ModelRecipient | VoiceRecipient;

/** A model a plugin on the server is set to use beside the chat's own (`GET /models`). */
export interface SideModel extends ModelRecipient {
  /** What it gets the chat's text for. */
  use: "titles" | "suggestions";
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
    // Run a card's action (`ConversationEntryCard.actions`) on conversation entry `entry`. A
    // `pickModel` action carries the picked `model` (`provider/id`).
    | {
        type: "run_card_action";
        entry: number;
        action: string;
        model?: string;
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
        /** For `method: "ask"`, JSON of question id to `AskAnswerValue`. */
        value?: string;
        confirmed?: boolean;
        cancelled?: boolean;
        requestId?: string;
      }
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
    /**
     * On `prompt`, `steer`, `follow_up`, `compact`, a summarizing `navigate_tree`,
     * `run_card_action`, an `extension_ui_response` with a `value`, `voice_call_start`,
     * `voice_call_keepalive` (what the call sends from then on) and `dictation_start`.
     */
    sharing?: AiSharing;
  };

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

export interface ExtensionUINativePresentation {
  style: "surfacePanel";
  title?: string;
  subtitle?: string;
  /** Pane hints: an allow-listed SF Symbol, and the width that sets only the pane's first width. */
  icon?: string;
  size?: "narrow" | "regular" | "wide";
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
  /** On a numbered socket only (see `AppEventMessage`); set as the frame is sent, never by an emitter. */
  cursor?: number;
}

export interface AppEventSessionBase extends AppEventBase {
  sessionId: string;
  workspaceId?: string;
}

/**
 * A socket opened with `resume=1` (capability `appEventStream` v2) gets numbered frames: every
 * broadcast event also carries `cursor`, the server's count of events since it started, and
 * `app_events_connected` names the server boot (`streamEpoch`) and the newest event it had sent
 * (`cursor`). Reopening with `streamEpoch` and `afterCursor` replays every event after that one,
 * in order, under `snapshotRequired: false`, while the server still holds them all; otherwise
 * the answer is `snapshotRequired: true` and the client reads its lists again. Never `seq` or
 * `currentSeq`: the app rejects an app event with either.
 */
export type AppEventMessage =
  | {
      type: "app_events_connected";
      serverTime: number;
      snapshotRequired: boolean;
      streamEpoch?: string;
      cursor?: number;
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
  | (AppEventBase & { type: "render_requested"; requestId: string })
  // The server ended or moved the device's request: drop its drawing.
  | (AppEventBase & {
      type: "render_settled";
      requestId: string;
      outcome: RenderSettledOutcome;
    })
  // Phone tools: one JSON-RPC 2.0 message from the server's MCP client to the phone's MCP server,
  // sent to that phone's socket alone, never broadcast (`types/phone-tools.ts`).
  | (AppEventBase & { type: "phone_mcp"; message: Record<string, unknown> });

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
         * runtime's text for the CLI and logs. `ai_sharing_required` when the message's `sharing`
         * does not cover who would get it (`sharingRequired`): the app asks, then sends it again
         * with the same `clientTurnId`. Absent on every other failure.
         */
        code?: string;
        sharingRequired?: AiSharingRecipient;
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
    // ── Git status (workspace/worktree-level, pushed after file-mutating tool calls) ──
    | {
        type: "git_status";
        workspaceId: string;
        worktreeId?: string;
        status: GitStatus;
      }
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
    | {
        type: "dictation_error";
        error: string;
        fatal: boolean;
        /** As on `command_result`. */
        code?: string;
        sharingRequired?: AiSharingRecipient;
      }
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

// ── Durable conversation stream (experimental, capabilities.conversationStream v3) ──
//
// A replica of one durable conversation's `{ entries, docs }` on the focused session
// socket. Version 2 adds `attach { mode: "live" }` for the conversations the bound one owns
// (its subagents' live tails, multiplexed by `conversationId`) and `detach`. Version 3 adds
// `attach { previewBytes }`: finished tool output in snapshots, resume updates and `older` pages
// leaves as a preview (`ConversationToolResultView.outputTruncated`). Frames are sent only after the client sends `attach`; the event frames above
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
  /**
   * The result's text is only its first `attach.previewBytes` UTF-8 bytes, in one text block;
   * `GET …/tool-output/:toolCallId` answers the whole text. Presentation above is the whole
   * result's. Only on a socket that attached with `previewBytes`.
   */
  outputTruncated?: true;
  /** With `outputTruncated`: UTF-8 bytes of the whole text (text blocks joined by `\n`). */
  outputTotalBytes?: number;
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
  /**
   * Buttons, drawn by `kind`: `pickModel` opens the model picker and sends the choice as
   * `run_card_action` with this entry's id and the action's `id`. Older apps ignore them.
   */
  actions?: Array<{ id: string; title: string; kind: "pickModel" }>;
  /**
   * What was answered, one for each question: the card is an answered question, and a client that
   * draws these leaves out `body`, which says the same.
   */
  answers?: ConversationCardAnswer[];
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
   * trace history. Absent on input cards, context-note cards, and hidden entries.
   */
  model?: ConversationMessageView[];
  /** Assistant entries: presentation by tool call id. */
  toolCalls?: Record<string, ConversationToolCallView>;
  /** Tool-result entries: presentation of the result. */
  toolResult?: ConversationToolResultView;
  /**
   * Shown as this card instead of its content: an extension-generated input (`inputCard`),
   * an entry without model messages whose `data.card` is a valid card, or a context note
   * (`oppi.context-note`) with one, such as an imported Pi custom message or branch summary.
   */
  card?: ConversationEntryCard;
  /** The card replaces an extension-generated input, whose text is not sent. */
  inputCard?: true;
  /**
   * Never shown: a partial answer from an attempt that was retried, or a context note Pi itself
   * hides (`data.display` false). Carries no content.
   */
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
  /**
   * v3, `full` mode: send the text of a finished tool result longer than this many UTF-8 bytes
   * as its first `previewBytes` bytes (`ConversationToolResultView.outputTruncated`) in the
   * snapshot, a resume `update`, and this socket's `older` pages. Entries that land while
   * attached arrive whole. Absent: every result arrives whole.
   */
  previewBytes?: number;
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

export type ModelDestinationKind = "host" | "network" | "cloud";

export type ModelDestinationForwarding = "modelHost";

/**
 * Where text sent to a model or provider goes, carried as structured data so clients
 * own all wording without parsing server-generated English.
 */
export interface ModelDestination {
  kind: ModelDestinationKind;
  /** Host name (for `host`), network host (for `network`), or service name (for `cloud`). */
  name: string;
  /** Present when the service routes requests onward (for example, to the model's host). */
  forwardsTo?: ModelDestinationForwarding;
}

/** Model row returned by GET /models. */
export interface ModelInfo {
  id: string;
  name: string;
  provider: string;
  contextWindow?: number;
  authKind?: ModelAuthKind;
  thinkingLevels?: ThinkingLevel[];
  isDefault?: boolean;
  destination?: ModelDestination;
  /**
   * The host its requests go to, without port or path; `localhost` for the server's own machine.
   * Absent when unknown. An app's permission to send names it (`AiSharing`).
   */
  endpointHost?: string;
}

// ── Server info capabilities (GET /server/info) ──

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
 * The session commands a host runs (`capabilities.sessionCommands` in `GET /server/info`), by
 * client command `type`. A client hides what a command it does not list would do, instead of
 * failing when tapped. Oppi servers leave it out: they run every command. A host that is not a
 * full Oppi server lists the commands it runs.
 * @public
 */
export interface SessionCommandsCapability {
  version: 1;
  commands: (
    | ClientMessage["type"]
    | ConversationStreamAttach["type"]
    | ConversationStreamDetach["type"]
    | ConversationStreamOlder["type"]
    | "get_returned"
    | "take_returned"
  )[];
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
 * `POST /web-pages/open`: signs the app's web view in to the page of an item shown as `web`.
 * @public
 */
export interface WebPageOpenRequest {
  /** An absolute path on the server (`PlaceItemPage`). */
  path: string;
}

/** @public */
export interface WebPageOpenResponse {
  /** A path on the same server; its fragment carries a one-use code that signs the web view in. */
  url: string;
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
