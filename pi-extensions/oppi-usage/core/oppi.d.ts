// The shape of `oppi.js` (`entry.ts`), as far as the plugin uses it.

/** A usage limit as Oppi has it. */
export type QuotaWindow = {
  readonly key: string;
  readonly title: string;
  readonly usedPercent: number;
  readonly limitWindowSeconds: number | null;
  /** Seconds since 1970. */
  readonly resetAt: number | null;
};
/** JSON, or the text as it is. */
export declare function parseMaybeJson(text: string): unknown;

export declare const CODEX_USAGE_URL: string;
export declare const CODEX_ACCOUNT_HEADER: string;
export declare function parseCodexUsage(payload: unknown): {
  readonly planType: string | null;
  readonly windows: readonly QuotaWindow[];
  readonly credits: { readonly hasCredits: boolean; readonly unlimited: boolean; readonly balance: string | null } | null;
} | null;

export declare const CHATGPT_QUOTA_UNAVAILABLE: string;

export declare const OPENCODE_GO_USAGE_URL: string;
export declare function parseOpenCodeGoUsage(payload: unknown): readonly QuotaWindow[] | null;

export declare const OPENROUTER_KEY_URL: string;
export declare const OPENROUTER_CREDITS_URL: string;
export declare function parseOpenRouterKey(payload: unknown, fetchedAtMs: number): { readonly planType: string | null; readonly windows: readonly QuotaWindow[]; readonly note: string | null } | null;
export declare function parseOpenRouterBalanceCents(payload: unknown): number | null;

export declare const XAI_BILLING_CREDITS_URL: string;
export declare const XAI_BILLING_PLAIN_URL: string;
export declare const XAI_SETTINGS_URL: string;
export declare const XAI_HEADERS: Readonly<Record<string, string>>;
export type XaiBilling = Readonly<Record<string, unknown>>;
export declare function xaiBillingConfig(payload: unknown): XaiBilling | null;
export declare function readXaiBilling(credits: XaiBilling | null, plain: XaiBilling | null): { readonly windows: readonly QuotaWindow[]; readonly prepaidBalanceCents: number | null };
export declare function parseXaiPlanType(payload: unknown): string | null;
