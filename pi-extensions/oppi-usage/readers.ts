// The providers this plugin reads itself. What their servers answer is taken apart by the code Oppi's own server uses
// (`core/entry.ts`). Where a plan sign-in is renewed is from pi-ai 1.11.0, `dist/auth/oauth/<file>.js`.

import { setTimeout as after } from "node:timers/promises";
import type { Refusal, Report, Reporter } from "./contract.server.ts";
import {
  CHATGPT_QUOTA_UNAVAILABLE,
  CODEX_ACCOUNT_HEADER,
  CODEX_USAGE_URL,
  OPENCODE_GO_USAGE_URL,
  OPENROUTER_CREDITS_URL,
  OPENROUTER_KEY_URL,
  parseCodexUsage,
  parseMaybeJson,
  parseOpenCodeGoUsage,
  parseOpenRouterBalanceCents,
  parseOpenRouterKey,
  parseXaiPlanType,
  type QuotaWindow,
  readXaiBilling,
  XAI_BILLING_CREDITS_URL,
  XAI_BILLING_PLAIN_URL,
  XAI_HEADERS,
  XAI_SETTINGS_URL,
  xaiBillingConfig,
} from "./core/oppi.js";
import type { SignedInit, SignedRequest } from "./request.ts";

/** What the rest can do without is waited for no longer than this. */
const EXTRA_MS = 3_000;

type Answer = { readonly payload: unknown; readonly refusal?: undefined } | { readonly refusal: Refusal };

async function ask(request: SignedRequest, url: string, init: SignedInit = {}): Promise<Answer> {
  const response = await request(url, { ...init, headers: { accept: "application/json", "user-agent": "oppi-usage", ...init.headers } });
  if (!response.ok) return { refusal: { refused: response.status, retryAfter: response.headers.get("retry-after") } };
  return { payload: parseMaybeJson(await response.text()) };
}

/** The payload of an answer the report can do without; `undefined`: there is none. */
const extra = (answer: Promise<Answer>): Promise<unknown> => Promise.race([answer.then((given) => ("payload" in given ? given.payload : undefined), () => undefined), after(EXTRA_MS, undefined, { ref: false })]);

const unknownAnswer = () => new Error("usage: the provider's answer isn't one Oppi knows");

/** `said`: what else is worth a line. A plan's name alone is no usage: the answer has changed. */
function report({ windows, cents = null, plan = null, said = null }: { readonly windows: readonly QuotaWindow[]; readonly cents?: number | null; readonly plan?: string | null; readonly said?: string | null }): Report {
  if (windows.length === 0 && cents === null && said === null) throw unknownAnswer();
  const named = plan !== null && /^[\p{L}\p{N} ._+-]{1,60}$/u.test(plan) ? `Plan: ${plan}` : null;
  return {
    windows: windows.map(({ key, title, usedPercent, limitWindowSeconds, resetAt }) => ({ key, title, usedPercent, seconds: limitWindowSeconds, resetAt: resetAt === null ? null : Math.floor(resetAt) })),
    balance: cents === null ? null : { amount: cents / 100, currency: "USD" },
    note: [named, said].filter((part) => part !== null).join(" · ") || null,
  };
}

const codex: Reporter = {
  providerType: "openai-codex",
  hosts: ["chatgpt.com"],
  // openai-codex.js, TOKEN_URL.
  signInHosts: ["auth.openai.com"],
  read: async ({ request }) => {
    // Without the account an account with several workspaces answers for its default one. pi-ai takes it from the same claim.
    const answer = await ask(request, CODEX_USAGE_URL, { claimHeaders: { [CODEX_ACCOUNT_HEADER]: ["https://api.openai.com/auth", "chatgpt_account_id"] } });
    if (answer.refusal) return answer.refusal;
    const usage = parseCodexUsage(answer.payload);
    if (usage === null) throw unknownAnswer();
    const { windows, planType, credits } = usage;
    const said = credits?.unlimited ? "Unlimited credits" : credits?.hasCredits && /^\d+(\.\d+)?$/.test(credits.balance ?? "") ? `Credits: ${credits.balance}` : null;
    return report({ windows, plan: planType, said });
  },
};

const openai: Reporter = {
  providerType: "openai",
  hosts: ["api.openai.com"],
  // openai-chatgpt.js, TOKEN_URL.
  signInHosts: ["auth.openai.com"],
  planOnly: true,
  read: CHATGPT_QUOTA_UNAVAILABLE,
};

const openCodeGo: Reporter = {
  providerType: "opencode-go",
  hosts: ["opencode.ai"],
  read: async ({ request }) => {
    const answer = await ask(request, OPENCODE_GO_USAGE_URL);
    if (answer.refusal) return answer.refusal;
    return report({ windows: parseOpenCodeGoUsage(answer.payload) ?? [] });
  },
};

const openRouter: Reporter = {
  providerType: "openrouter",
  hosts: ["openrouter.ai"],
  // openrouter.js, TOKEN_URL: signing in there makes a key, which is never renewed.
  signInHosts: ["openrouter.ai"],
  read: async ({ request }) => {
    // Only a key that manages the account may read its balance.
    const credits = extra(ask(request, OPENROUTER_CREDITS_URL));
    const answer = await ask(request, OPENROUTER_KEY_URL);
    if (answer.refusal) return answer.refusal;
    const key = parseOpenRouterKey(answer.payload, Date.now());
    if (key === null) throw unknownAnswer();
    return report({ windows: key.windows, cents: parseOpenRouterBalanceCents(await credits), plan: key.planType, said: key.note });
  },
};

const xai: Reporter = {
  providerType: "xai",
  hosts: ["api.x.ai"],
  usageHosts: { "api.x.ai": ["cli-chat-proxy.grok.com"] },
  // xai.js, XAI_TOKEN_URL.
  signInHosts: ["auth.x.ai"],
  planOnly: true,
  read: async ({ request }) => {
    const init = { headers: XAI_HEADERS };
    const settings = extra(ask(request, XAI_SETTINGS_URL, init));
    // Either of the two may have the limit, and one is enough.
    const answers = await Promise.allSettled([XAI_BILLING_CREDITS_URL, XAI_BILLING_PLAIN_URL].map((url) => ask(request, url, init)));
    const given = answers.map((answer) => (answer.status === "fulfilled" ? answer.value : undefined));
    const [credits = null, plain = null] = given.map((answer) => (answer !== undefined && "payload" in answer ? xaiBillingConfig(answer.payload) : null));
    const refusal = given.find((answer) => answer?.refusal)?.refusal;
    if (credits === null && plain === null && refusal) return refusal;
    const { windows, prepaidBalanceCents } = readXaiBilling(credits, plain);
    // Every plan says 0 here, so that alone is no usage.
    return report({ windows, cents: prepaidBalanceCents || null, plan: parseXaiPlanType(await settings) });
  },
};

export const readers: readonly Reporter[] = [codex, openai, openCodeGo, openRouter, xai];
