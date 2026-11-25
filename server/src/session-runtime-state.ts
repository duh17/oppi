import { ToolOutputSnapshots } from "./tool-output-sidecar.js";
import { randomUUID } from "node:crypto";

import { EventRing } from "./event-ring.js";
import type { CacheMissModelPriceSource, CacheMissTrackerState } from "./cache-miss.js";
import { noticesOff, type NoticeSettings, type ReasoningDropSummary } from "./notices.js";
import type { ExtensionUIState } from "./extension-ui-state.js";
import type { ProgramRunTracker } from "./program-status.js";
import type { SessionMessageSubscriber, SessionSurfaces } from "./session-surfaces.js";
import { TurnDedupeCache } from "./turn-cache.js";
import type { MessageQueueState, Session } from "./types.js";

export interface RuntimeSessionStateScaffold<
  TQueue extends MessageQueueState = MessageQueueState,
> extends ExtensionUIState {
  session: Session;
  /** Event-folded run state behind `session.programStatus`; created on first sync. */
  programRun?: ProgramRunTracker;
  /** Composable surfaces a plugin published here; created on first publish, stopped at teardown. */
  surfaces?: SessionSurfaces;
  subscribers: Set<SessionMessageSubscriber>;
  seq: number;
  runtimeEpoch: string;
  eventRing: EventRing;
  toolOutputSnapshots: ToolOutputSnapshots;
  currentThinkingContentIndex?: number;
  toolNames: Map<string, string>;
  toolArgs: Map<string, Record<string, unknown>>;
  streamingToolUpdatesSeen: Map<string, string>;
  /** Last tail-preview send time per terminal call. Shared with TranslationContext. */
  shellPreviewLastSent: Map<string, number>;
  toolFullOutputPaths: Map<string, string>;
  messageQueue: TQueue;
  turnCache: TurnDedupeCache;
  pendingTurnStarts: string[];
  cacheMissTracker: CacheMissTrackerState;
  notices: NoticeSettings;
  /** The drop the previous answer reported, so a repeated report does not show twice. */
  lastReasoningDrop?: ReasoningDropSummary;
  cacheMissModelPriceSource?: CacheMissModelPriceSource;
}

export function createEmptyRuntimeMessageQueue(): MessageQueueState {
  return {
    version: 0,
    steering: [],
    followUp: [],
  };
}

/** Events each session's ring keeps: `OPPI_SESSION_EVENT_RING_CAPACITY` when a positive integer. */
export function sessionEventRingCapacity(): number {
  const parsed = Number.parseInt(process.env.OPPI_SESSION_EVENT_RING_CAPACITY ?? "", 10);
  return Number.isInteger(parsed) && parsed > 0 ? parsed : 500;
}

export function createRuntimeSessionStateScaffold<
  TQueue extends MessageQueueState = MessageQueueState,
>(
  session: Session,
  eventRingCapacity: number,
  messageQueue: TQueue = createEmptyRuntimeMessageQueue() as TQueue,
): RuntimeSessionStateScaffold<TQueue> {
  return {
    session,
    subscribers: new Set(),
    seq: 0,
    runtimeEpoch: randomUUID(),
    eventRing: new EventRing(eventRingCapacity),
    pendingUIRequests: new Map(),
    persistentExtensionUINotifications: new Map(),
    toolOutputSnapshots: new ToolOutputSnapshots(),
    toolNames: new Map(),
    toolArgs: new Map(),
    streamingToolUpdatesSeen: new Map(),
    shellPreviewLastSent: new Map(),
    toolFullOutputPaths: new Map(),
    messageQueue,
    turnCache: new TurnDedupeCache(),
    pendingTurnStarts: [],
    cacheMissTracker: {},
    notices: noticesOff(),
  };
}
