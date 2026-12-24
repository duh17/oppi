/** Sliding-window counter with bounded keys and periodic idle-key expiry. */

const DEFAULT_MAX_KEYS = 4096;

export class SourceRateLimiter {
  private readonly hits = new Map<string, number[]>();
  private lastPrune = 0;

  constructor(
    private readonly windowMs: number,
    private readonly limit: number,
    private readonly maxKeys = DEFAULT_MAX_KEYS,
  ) {}

  tooMany(key: string, now = Date.now()): boolean {
    const pruneInterval = Math.max(1000, Math.floor(this.windowMs / 4));
    if (now - this.lastPrune >= pruneInterval) {
      this.prune(now);
    }
    const windowStart = now - this.windowMs;
    const recent = (this.hits.get(key) ?? []).filter((timestamp) => timestamp >= windowStart);
    if (recent.length >= this.limit) {
      this.hits.delete(key);
      this.hits.set(key, recent);
      return true;
    }
    recent.push(now);
    this.hits.delete(key);
    while (this.hits.size >= this.maxKeys) {
      const oldest = this.hits.keys().next().value;
      if (oldest === undefined) break;
      this.hits.delete(oldest);
    }
    this.hits.set(key, recent);
    return false;
  }

  prune(now = Date.now()): void {
    this.lastPrune = now;
    const windowStart = now - this.windowMs;
    for (const [key, timestamps] of this.hits) {
      const recent = timestamps.filter((timestamp) => timestamp >= windowStart);
      if (recent.length === 0) this.hits.delete(key);
      else this.hits.set(key, recent);
    }
  }
}
