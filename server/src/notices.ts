/**
 * Pi's four transcript notices: which one shows, what each says, and where Oppi derives it.
 *
 * Pi owns the switches (`notices.*` in its settings, `getNotices()`/`setNotice()`), so a change in
 * `pi /settings` reaches Oppi without a copy here: every decision reads Pi's settings as they are
 * now. Pi keeps the notice text in its terminal modes; the formatters below are ports of Pi's own
 * lines (`addCacheMissNotice`, `addCacheWarmingUsage`, `addCompactionCostNotice`,
 * `maybeShowThinkingDropNotice` in `modes/interactive/interactive-mode.ts` at pi 1.6.1), so Oppi's
 * timeline reads the same as Pi's transcript.
 *
 * Cache misses keep their own detector (`cache-miss.ts`), which is the larger port; this module
 * names the kinds, reads the switches, and formats the other three.
 */

import type { CacheMissModelPriceSource } from "./cache-miss.js";

/** Pi's notice switches, by the key each has under `notices` in Pi's settings. */
export const NOTICE_KINDS = [
  "cacheMisses",
  "cacheWarming",
  "compactionCosts",
  "reasoningDrops",
] as const;

export type NoticeKind = (typeof NOTICE_KINDS)[number];

export type NoticeSettings = Record<NoticeKind, boolean>;

/** Every notice off, as a runtime that has not read Pi's settings yet shows nothing. */
export function noticesOff(): NoticeSettings {
  return { cacheMisses: false, cacheWarming: false, compactionCosts: false, reasoningDrops: false };
}

/** Whether any kind is on: without one, history derives and prices no notices. */
export function anyNoticeOn(settings: NoticeSettings): boolean {
  return NOTICE_KINDS.some((kind) => settings[kind]);
}

/**
 * Pi's switches with its defaults (`false`) for anything absent. Reads them at each call: a
 * setting changed in `pi /settings` applies to the next answer, as it does in Pi's own session.
 */
export function noticeSettings(
  manager: { getNotices(): Partial<NoticeSettings> } | undefined,
): NoticeSettings {
  const settings = manager?.getNotices();
  return {
    cacheMisses: settings?.cacheMisses ?? false,
    cacheWarming: settings?.cacheWarming ?? false,
    compactionCosts: settings?.compactionCosts ?? false,
    reasoningDrops: settings?.reasoningDrops ?? false,
  };
}

/** One notice row: `id` reconciles the live row with the row history derives from the same entry. */
export interface SessionNotice {
  id: string;
  kind: NoticeKind;
  message: string;
}

/** Pi's token counts in notices: `999`, `1.2k`, `25k`, `1.5M`. */
export function formatNoticeTokens(count: number): string {
  if (count < 1000) return count.toString();
  if (count < 10_000) return `${(count / 1000).toFixed(1)}k`;
  if (count < 1_000_000) return `${Math.round(count / 1000)}k`;
  if (count < 10_000_000) return `${(count / 1_000_000).toFixed(1)}M`;
  return `${Math.round(count / 1_000_000)}M`;
}

/** A usage total Pi shows as dollars: whole cents from a cent up, else the amount in full. */
function formatNoticeCost(cost: number): string {
  return cost >= 0.01 ? cost.toFixed(2) : cost.toFixed(6).replace(/(\.\d{3}\d*?)0+$/, "$1");
}

/** Usage an entry carries, as the notice lines read it. */
interface NoticeUsage {
  input?: number;
  output?: number;
  cacheRead?: number;
  cacheWrite?: number;
  cost?: { total?: number };
}

function usageFrom(value: unknown): NoticeUsage | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  return value as NoticeUsage;
}

/** `Cache warmed (note): $0.00042`, Pi's line for one cache-warming request. */
export function formatCacheWarmingNotice(entry: {
  id: string;
  usage?: unknown;
  note?: unknown;
}): SessionNotice | undefined {
  const cost = usageFrom(entry.usage)?.cost?.total;
  if (typeof cost !== "number" || !Number.isFinite(cost)) return undefined;
  const note = typeof entry.note === "string" && entry.note.length > 0 ? ` (${entry.note})` : "";
  return {
    id: `cache-warm:${entry.id}`,
    kind: "cacheWarming",
    message: `Cache warmed${note}: $${formatNoticeCost(cost)}`,
  };
}

/**
 * `Compaction: 25k tokens billed (~$1.20)`, Pi's line for a compaction or branch summary. The id
 * comes from what the compaction billed, not from an entry id: the live event names no entry, and
 * the row it adds must reconcile with the row history derives from the entry that same call wrote.
 */
export function formatCompactionCostNotice(notice: {
  kind: "compaction" | "branchSummary";
  tokensBefore?: unknown;
  usage?: unknown;
}): SessionNotice | undefined {
  const usage = usageFrom(notice.usage);
  const total = usage?.cost?.total;
  if (!usage || typeof total !== "number" || !Number.isFinite(total)) return undefined;
  const tokens =
    (usage.input ?? 0) + (usage.output ?? 0) + (usage.cacheRead ?? 0) + (usage.cacheWrite ?? 0);
  const cost = total >= 0.01 ? ` (~$${total.toFixed(2)})` : "";
  const label = notice.kind === "compaction" ? "Compaction" : "Branch summary";
  const before = typeof notice.tokensBefore === "number" ? notice.tokensBefore : 0;
  return {
    id: `compaction-cost:${notice.kind}:${before}:${tokens}:${total.toFixed(6)}`,
    kind: "compactionCosts",
    message: `${label}: ${formatNoticeTokens(tokens)} tokens billed${cost}`,
  };
}

/** The drop a notice was shown for, kept to tell a repeated report from a new loss. */
export interface ReasoningDropSummary {
  droppedType: string;
  count: number;
}

/**
 * Whether a drop is worth a new notice: a provider reports a withheld block again on every later
 * request that replays it, so only a larger count of the same drop is a new loss (Pi's
 * `maybeShowThinkingDropNotice`). `previous` is the answer before this one, or `undefined`.
 */
export function isNewReasoningDrop(
  previous: ReasoningDropSummary | undefined,
  dropped: { diagnostic: ReasoningDrop; count: number },
): boolean {
  if (!previous) return true;
  return previous.droppedType !== dropped.diagnostic.droppedType || dropped.count > previous.count;
}

/** What a provider dropped from a request, as Pi's notice names it. */
export interface ReasoningDrop {
  provider: string;
  droppedType: string;
  /** Singular and plural, as Pi's line uses them. */
  noun: readonly [string, string];
}

/** Pi's diagnostic types that mean reasoning was dropped, with the provider each names. */
const REASONING_DROP_DIAGNOSTICS: Readonly<Record<string, ReasoningDrop>> = {
  anthropic_input_transformations: {
    provider: "Anthropic",
    droppedType: "thinking_dropped",
    noun: ["thinking block", "thinking blocks"],
  },
  openai_input_transformations: {
    provider: "OpenAI",
    droppedType: "reasoning",
    noun: ["reasoning item", "reasoning items"],
  },
};

interface DropDiagnostic {
  type?: unknown;
  details?: { transformations?: unknown };
}

/**
 * The reasoning a provider dropped from one request, read from the answer's own diagnostics, or
 * `undefined` when it kept everything. A port of Pi's `getDroppedReasoning`.
 */
export function detectReasoningDrop(
  message: unknown,
): { diagnostic: ReasoningDrop; count: number; reasons: string[] } | undefined {
  const diagnostics = (message as { diagnostics?: unknown } | undefined)?.diagnostics;
  if (!Array.isArray(diagnostics)) return undefined;
  for (const raw of diagnostics as DropDiagnostic[]) {
    const diagnostic =
      typeof raw?.type === "string" ? REASONING_DROP_DIAGNOSTICS[raw.type] : undefined;
    if (!diagnostic) continue;
    const transformations = raw.details?.transformations;
    if (!Array.isArray(transformations)) continue;
    const dropped = transformations.filter(
      (transformation): transformation is { type?: unknown; reason?: unknown } =>
        typeof transformation === "object" &&
        transformation !== null &&
        (transformation as { type?: unknown }).type === diagnostic.droppedType,
    );
    if (dropped.length === 0) continue;
    const reasons = new Set<string>();
    for (const transformation of dropped)
      if (typeof transformation.reason === "string" && transformation.reason.length > 0)
        reasons.add(transformation.reason);
    return { diagnostic, count: dropped.length, reasons: [...reasons] };
  }
  return undefined;
}

/** `Anthropic dropped 2 thinking blocks: premise (details in session)`, Pi's line. */
export function formatReasoningDropNotice(
  message: unknown,
  answer: { timestamp: number; provider?: string; model?: string },
): SessionNotice | undefined {
  const dropped = detectReasoningDrop(message);
  if (!dropped) return undefined;
  const noun = dropped.diagnostic.noun[dropped.count === 1 ? 0 : 1];
  const reasons = dropped.reasons.length > 0 ? `: ${dropped.reasons.join(", ")}` : "";
  return {
    id: `reasoning-drop:${answer.timestamp}:${answer.provider ?? ""}/${answer.model ?? ""}`,
    kind: "reasoningDrops",
    message: `${dropped.diagnostic.provider} dropped ${dropped.count} ${noun}${reasons} (details in session)`,
  };
}

/**
 * Where history derives notices: the kinds Pi's settings show now, and the model prices a cache
 * miss uses when its own usage carries no cache-read price. Absent while every kind is off, so a
 * session with notices hidden derives nothing.
 */
export interface NoticeSource {
  settings: NoticeSettings;
  models?: CacheMissModelPriceSource;
}

export function noticeSource(
  backend:
    { notices: NoticeSettings; cacheMissModelPriceSource: CacheMissModelPriceSource } | undefined,
): NoticeSource | undefined {
  if (!backend || !anyNoticeOn(backend.notices)) return undefined;
  return { settings: backend.notices, models: backend.cacheMissModelPriceSource };
}
