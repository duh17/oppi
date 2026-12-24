export type CacheMissReason = "model_switch" | "idle" | "other";

export interface CacheMissNotice {
  id: string;
  missedTokens: number;
  missedCost: number;
  idleMs: number;
  reason: CacheMissReason;
}

export function formatCacheMissNotice(notice: CacheMissNotice): string {
  const tokens =
    notice.missedTokens < 10_000
      ? `${(notice.missedTokens / 1_000).toFixed(1)}k`
      : `${Math.round(notice.missedTokens / 1_000)}k`;
  const cost = notice.missedCost >= 0.01 ? ` (~$${notice.missedCost.toFixed(2)})` : "";
  const detail = `${tokens} tokens re-billed${cost}`;
  if (notice.reason === "model_switch") return `Cache miss after model switch: ${detail}`;
  if (notice.reason === "idle") {
    return `Cache miss after ${Math.round(notice.idleMs / 60_000)}m idle: ${detail}`;
  }
  return `Cache miss: ${detail}`;
}
