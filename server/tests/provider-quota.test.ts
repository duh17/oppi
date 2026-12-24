import { describe, expect, it, vi } from "vitest";
import { extensionQuotaAdapter, parseExtensionQuota } from "../src/provider-quota/extension.js";

import {
  defaultProviderQuotaAdapters,
  fetchCodexProviderQuota,
  fetchOpenAIProviderQuota,
  fetchOpenCodeGoProviderQuota,
  fetchOpenRouterProviderQuota,
  fetchProviderQuotas,
  quotaAdaptersForProviders,
  fetchXaiProviderQuota,
  deriveProviderQuotaPacing,
  normalizeProviderQuotaWindows,
  type ProviderQuotaAdapter,
  type ProviderQuotaWindow,
} from "../src/provider-quota/index.js";

describe("extension-provided quotas", () => {
  const source = { providerId: "custom", displayName: "Custom", fetch: vi.fn() };

  it("normalizes a safe quota DTO and drops extra fields", () => {
    const quota = parseExtensionQuota(
      {
        authenticated: true,
        planType: "team",
        windows: [
          {
            key: "weekly",
            shortLabel: "7d",
            title: "Weekly",
            usedPercent: 32,
            limitWindowSeconds: 604800,
            resetAt: 1800000000,
            includeWeekdayInReset: true,
            secret: "not forwarded",
          },
        ],
        credits: { hasCredits: false, unlimited: false, balance: null, secret: "not forwarded" },
        prepaidBalanceCents: null,
        credential: "not forwarded",
      },
      source,
      123,
    );
    expect(quota).toMatchObject({
      providerId: "custom",
      displayName: "Custom",
      fetchedAt: 123,
      windows: [{ usedPercent: 32, remainingPercent: 68 }],
    });
    expect(JSON.stringify(quota)).not.toContain("not forwarded");
    expect(Number.isInteger(quota.windows[0]?.limitWindowSeconds)).toBe(true);
  });

  it.each([
    {
      authenticated: true,
      windows: [
        {
          key: "weekly",
          shortLabel: "7d",
          title: "Weekly",
          usedPercent: NaN,
          limitWindowSeconds: 604800,
          resetAt: 1800000000,
          includeWeekdayInReset: true,
        },
      ],
    },
    {
      authenticated: true,
      windows: [
        {
          key: "weekly",
          shortLabel: "7d",
          title: "Weekly",
          usedPercent: 10,
          limitWindowSeconds: 1.5,
          resetAt: 1800000000,
          includeWeekdayInReset: true,
        },
      ],
    },
    { authenticated: true, windows: Array.from({ length: 13 }, () => ({})) },
    { authenticated: true, planType: "x".repeat(81), windows: [] },
    { authenticated: true, windows: new Array(1) },
  ])("rejects a malformed extension payload instead of breaking iOS decoding", (payload) => {
    expect(() => parseExtensionQuota(payload, source, 123)).toThrow(
      "Invalid extension quota response",
    );
  });

  it("never forwards a custom provider token to the built-in provider endpoint", async () => {
    const adapter = extensionQuotaAdapter(
      {
        providerId: "xai",
        displayName: "Other xAI",
        fetch: async () => ({ authenticated: true, windows: [] }),
      },
      { hasConfiguredAuth: () => true, getAuth: vi.fn() } as never,
      new AbortController().signal,
    );
    const builtins = quotaAdaptersForProviders(["xai"], [adapter]);
    expect(builtins.filter((candidate) => candidate.providerId === "xai")).toEqual([adapter]);
    expect(
      quotaAdaptersForProviders(["xai"], []).some((candidate) => candidate.providerId === "xai"),
    ).toBe(false);
  });

  it("does not expose an extension's error text or unknown fields to clients", () => {
    const result = parseExtensionQuota(
      {
        authenticated: true,
        windows: [],
        error: "upstream body contained arbitrary secret",
        payload: { accessToken: "private" },
      },
      source,
      123,
    );
    expect(result.error).toBe("Extension quota unavailable");
    expect(JSON.stringify(result)).not.toContain("private");
  });

  it("does not call an extension without configured credentials", async () => {
    const fetch = vi.fn();
    const adapter = extensionQuotaAdapter(
      { providerId: "custom", displayName: "Custom", fetch },
      { hasConfiguredAuth: () => false, getAuth: vi.fn() } as never,
      new AbortController().signal,
    );
    const result = await adapter.fetch({ modelRuntime: { getAuth: vi.fn() }, now: () => 123 });
    expect(result.authenticated).toBe(false);
    expect(fetch).not.toHaveBeenCalled();
  });

  it("withholds provider credentials from a quota-only source", async () => {
    const getAuth = vi.fn(async () => ({ auth: { apiKey: "secret" }, source: "stored" }));
    const seen: unknown[] = [];
    const adapter = extensionQuotaAdapter(
      {
        providerId: "anthropic",
        displayName: "Anthropic CLI",
        fetch: async ({ getAuth: sourceGetAuth }) => {
          seen.push(await sourceGetAuth());
          return { authenticated: true, windows: [] };
        },
      },
      { hasConfiguredAuth: () => true, getAuth } as never,
      new AbortController().signal,
      { quotaOnly: true },
    );
    const result = await adapter.fetch({ modelRuntime: { getAuth } as never, now: () => 123 });
    expect(result).toMatchObject({ authenticated: true, windows: [], fetchedAt: 123 });
    expect(seen).toEqual([undefined]);
    expect(getAuth).not.toHaveBeenCalled();
  });

  it("enforces the deadline when an extension ignores its timeout signal", async () => {
    const deadline = new AbortController();
    const timeout = vi.spyOn(AbortSignal, "timeout").mockReturnValue(deadline.signal);
    try {
      const adapter = extensionQuotaAdapter(
        { providerId: "custom", displayName: "Custom", fetch: () => new Promise(() => {}) },
        { hasConfiguredAuth: () => true, getAuth: vi.fn() } as never,
        new AbortController().signal,
      );
      const pending = adapter.fetch({ modelRuntime: { getAuth: vi.fn() } });
      deadline.abort();
      await expect(pending).rejects.toThrow(
        "Extension quota request failed or returned invalid data",
      );
    } finally {
      timeout.mockRestore();
    }
  });

  it("bounds an extension that ignores abort and isolates it from healthy adapters", async () => {
    const controller = new AbortController();
    const adapter = extensionQuotaAdapter(
      { providerId: "custom", displayName: "Custom", fetch: () => new Promise(() => {}) },
      { hasConfiguredAuth: () => true, getAuth: vi.fn() } as never,
      controller.signal,
    );
    const pending = fetchProviderQuotas({
      modelRuntime: { getAuth: vi.fn() },
      now: () => 123,
      adapters: [
        adapter,
        {
          providerId: "healthy",
          displayName: "Healthy",
          fetch: async () => ({
            providerId: "healthy",
            displayName: "Healthy",
            authenticated: true,
            planType: null,
            windows: [],
            credits: null,
            prepaidBalanceCents: null,
            fetchedAt: 123,
          }),
        },
      ],
    });
    controller.abort();
    const result = await pending;
    expect(result.providers[0]).toMatchObject({
      providerId: "custom",
      windows: [],
      error: "Custom quota fetch failed: Extension quota request failed or returned invalid data",
    });
    expect(result.providers[1]).toMatchObject({ providerId: "healthy", authenticated: true });
  });
});

describe("fetchCodexProviderQuota", () => {
  it("returns unauthenticated when no openai-codex credential is stored", async () => {
    const result = await fetchCodexProviderQuota({
      modelRuntime: { getAuth: vi.fn() },
      readCredential: vi.fn(() => undefined),
      fetchImpl: vi.fn() as never,
      now: () => 123,
    });

    expect(result).toEqual({
      providerId: "openai-codex",
      displayName: "Codex",
      authenticated: false,
      planType: null,
      windows: [],
      credits: null,
      prepaidBalanceCents: null,
      fetchedAt: 123,
    });
  });

  it("maps five-hour and weekly windows from the usage payload", async () => {
    const fetchImpl = vi.fn(
      async () =>
        new Response(
          JSON.stringify({
            plan_type: "prolite",
            rate_limit: {
              primary_window: {
                used_percent: 19,
                limit_window_seconds: 18_000,
                reset_at: 1_746_853_708,
              },
              secondary_window: {
                used_percent: 67,
                limit_window_seconds: 604_800,
                reset_at: 1_746_989_363,
              },
            },
            credits: {
              has_credits: false,
              unlimited: false,
              balance: "0",
            },
          }),
          { status: 200 },
        ),
    ) as never;

    const result = await fetchCodexProviderQuota({
      modelRuntime: {
        getAuth: vi.fn(async () => ({ auth: { apiKey: "token_123" }, source: "OAuth" })),
      },
      readCredential: vi.fn(
        () =>
          ({
            type: "oauth",
            refresh: "refresh_123",
            access: "token_123",
            expires: 1_800_000_000_000,
            accountId: "acct_123",
          }) as const,
      ),
      fetchImpl,
      now: () => 999,
    });

    expect(result).toMatchObject({
      providerId: "openai-codex",
      displayName: "Codex",
      authenticated: true,
      planType: "prolite",
      windows: [
        {
          key: "five_hour",
          shortLabel: "5h",
          title: "5-hour",
          usedPercent: 19,
          remainingPercent: 81,
          limitWindowSeconds: 18_000,
          resetAt: 1_746_853_708,
          includeWeekdayInReset: false,
        },
        {
          key: "weekly",
          shortLabel: "7d",
          title: "Weekly",
          usedPercent: 67,
          remainingPercent: 33,
          limitWindowSeconds: 604_800,
          resetAt: 1_746_989_363,
          includeWeekdayInReset: true,
        },
      ],
      credits: {
        hasCredits: false,
        unlimited: false,
        balance: "0",
      },
      fetchedAt: 999,
    });

    expect(fetchImpl).toHaveBeenCalledWith(
      "https://chatgpt.com/backend-api/wham/usage",
      expect.objectContaining({ method: "GET" }),
    );
  });

  it("returns a structured error on non-200 responses", async () => {
    const result = await fetchCodexProviderQuota({
      modelRuntime: {
        getAuth: vi.fn(async () => ({ auth: { apiKey: "token_123" }, source: "OAuth" })),
      },
      readCredential: vi.fn(
        () =>
          ({
            type: "oauth",
            refresh: "refresh_123",
            access: "token_123",
            expires: 1_800_000_000_000,
            accountId: "acct_123",
          }) as const,
      ),
      fetchImpl: vi.fn(
        async () =>
          new Response(JSON.stringify({ error: { message: "rate limited" } }), { status: 429 }),
      ) as never,
      now: () => 456,
    });

    expect(result).toEqual({
      providerId: "openai-codex",
      displayName: "Codex",
      authenticated: true,
      planType: null,
      windows: [],
      credits: null,
      prepaidBalanceCents: null,
      fetchedAt: 456,
      error: "Codex quota fetch failed (429): rate limited",
    });
  });
});

// Official OpenAI "Sign in with ChatGPT" documents no usage API and forbids sending its token to
// chatgpt.com backend-api (developers.openai.com/siwc/token-sharing-open-source/models-and-inference).
describe("fetchOpenAIProviderQuota", () => {
  it("reports official ChatGPT OAuth quota as unknown with guidance, without any network or token use", async () => {
    const fetchImpl = vi.fn();
    const getAuth = vi.fn();
    const readCredential = vi.fn(
      () => ({ type: "oauth", access: "chatgpt-access", refresh: "r", expires: 1 }) as const,
    );

    const result = await fetchOpenAIProviderQuota({
      modelRuntime: { getAuth },
      readCredential,
      fetchImpl: fetchImpl as never,
      now: () => 12,
    });

    expect(result).toEqual({
      providerId: "openai",
      displayName: "OpenAI",
      authenticated: true,
      planType: null,
      windows: [],
      credits: null,
      prepaidBalanceCents: null,
      fetchedAt: 12,
      note: expect.stringContaining("https://chatgpt.com/settings/usage"),
    });
    expect(readCredential).toHaveBeenCalledExactlyOnceWith("openai");
    expect(getAuth).not.toHaveBeenCalled();
    expect(fetchImpl).not.toHaveBeenCalled();
  });

  it("returns unauthenticated when no openai credential is stored", async () => {
    const fetchImpl = vi.fn();
    const result = await fetchOpenAIProviderQuota({
      modelRuntime: { getAuth: vi.fn() },
      readCredential: vi.fn(() => undefined),
      fetchImpl: fetchImpl as never,
      now: () => 13,
    });

    expect(result).toMatchObject({ providerId: "openai", authenticated: false, windows: [] });
    expect(result.error).toBeUndefined();
    expect(fetchImpl).not.toHaveBeenCalled();
  });

  it("does not present an OpenAI API key as subscription quota", async () => {
    const fetchImpl = vi.fn();
    const getAuth = vi.fn();
    const result = await fetchOpenAIProviderQuota({
      modelRuntime: { getAuth },
      readCredential: vi.fn(() => ({ type: "api_key", key: "sk-test" }) as const),
      fetchImpl: fetchImpl as never,
      now: () => 14,
    });

    expect(result).toMatchObject({
      providerId: "openai",
      authenticated: false,
      planType: null,
      windows: [],
    });
    expect(result.error).toBeUndefined();
    expect(getAuth).not.toHaveBeenCalled();
    expect(fetchImpl).not.toHaveBeenCalled();
  });
});

describe("fetchXaiProviderQuota", () => {
  it("returns unauthenticated when no xai credential is stored", async () => {
    const result = await fetchXaiProviderQuota({
      modelRuntime: { getAuth: vi.fn() },
      readCredential: vi.fn(() => undefined),
      fetchImpl: vi.fn() as never,
      now: () => 10,
    });

    expect(result.authenticated).toBe(false);
    expect(result.providerId).toBe("xai");
    expect(result.windows).toEqual([]);
  });

  it("skips api-key credentials because consumer credits require OAuth", async () => {
    const fetchImpl = vi.fn() as never;
    const result = await fetchXaiProviderQuota({
      modelRuntime: { getAuth: vi.fn() },
      readCredential: vi.fn(() => ({ type: "api_key", key: "xai-test" }) as const),
      fetchImpl,
      now: () => 11,
    });

    expect(result).toMatchObject({
      providerId: "xai",
      authenticated: false,
      windows: [],
    });
    expect(fetchImpl).not.toHaveBeenCalled();
  });

  it("maps weekly creditUsagePercent and SuperGrok plan from settings", async () => {
    const fetchImpl = vi.fn(async (url: string) => {
      const href = String(url);
      if (href.includes("format=credits")) {
        return new Response(
          JSON.stringify({
            config: {
              currentPeriod: {
                type: "USAGE_PERIOD_TYPE_WEEKLY",
                start: "2026-07-30T23:07:26.243780+00:00",
                end: "2026-08-06T23:07:26.243780+00:00",
              },
              creditUsagePercent: 30,
              onDemandCap: { val: 0 },
              onDemandUsed: { val: 0 },
              productUsage: [{ product: "GrokBuild", usagePercent: 30 }],
              isUnifiedBillingUser: true,
              prepaidBalance: { val: 0 },
              topUpMethod: "TOP_UP_METHOD_SAVED_PAYMENT_METHOD",
              billingPeriodStart: "2026-07-30T23:07:26.243780+00:00",
              billingPeriodEnd: "2026-08-06T23:07:26.243780+00:00",
            },
          }),
          { status: 200 },
        );
      }
      if (href.includes("/billing")) {
        return new Response(
          JSON.stringify({
            config: {
              monthlyLimit: { val: 15000 },
              used: { val: 7277 },
              onDemandCap: { val: 0 },
              billingPeriodStart: "2026-07-01T00:00:00+00:00",
              billingPeriodEnd: "2026-08-01T00:00:00+00:00",
            },
          }),
          { status: 200 },
        );
      }
      if (href.includes("/settings")) {
        return new Response(
          JSON.stringify({
            subscription_tier_display: "SuperGrok",
          }),
          { status: 200 },
        );
      }
      return new Response("not found", { status: 404 });
    }) as never;

    const result = await fetchXaiProviderQuota({
      modelRuntime: {
        getAuth: vi.fn(async () => ({ auth: { apiKey: "oauth_token" }, source: "OAuth" })),
      },
      readCredential: vi.fn(
        () =>
          ({
            type: "oauth",
            access: "oauth_token",
            refresh: "refresh",
            expires: 1_800_000_000_000,
          }) as const,
      ),
      fetchImpl,
      now: () => 222,
    });

    expect(result).toMatchObject({
      providerId: "xai",
      displayName: "xAI",
      authenticated: true,
      planType: "SuperGrok",
      prepaidBalanceCents: 0,
      fetchedAt: 222,
    });
    expect(result.error).toBeUndefined();
    expect(result.windows).toHaveLength(1);
    expect(result.windows[0]).toMatchObject({
      key: "weekly",
      shortLabel: "7d",
      title: "Weekly",
      usedPercent: 30,
      remainingPercent: 70,
      includeWeekdayInReset: true,
    });
    expect(result.windows[0]?.resetAt).toBe(
      Math.floor(Date.parse("2026-08-06T23:07:26.243780+00:00") / 1000),
    );
    expect(fetchImpl).toHaveBeenCalledWith(
      "https://cli-chat-proxy.grok.com/v1/billing?format=credits",
      expect.objectContaining({ method: "GET" }),
    );
    expect(fetchImpl).toHaveBeenCalledWith(
      "https://cli-chat-proxy.grok.com/v1/billing",
      expect.objectContaining({ method: "GET" }),
    );
  });

  it("falls back to plain monthly billing when credits omits creditUsagePercent", async () => {
    const fetchImpl = vi.fn(async (url: string) => {
      const href = String(url);
      if (href.includes("format=credits")) {
        return new Response(
          JSON.stringify({
            config: {
              currentPeriod: {
                type: "USAGE_PERIOD_TYPE_WEEKLY",
                start: "2026-07-30T23:07:26.243780+00:00",
                end: "2026-08-06T23:07:26.243780+00:00",
              },
              onDemandCap: { val: 0 },
              onDemandUsed: { val: 0 },
              isUnifiedBillingUser: true,
              prepaidBalance: { val: 0 },
              topUpMethod: "TOP_UP_METHOD_SAVED_PAYMENT_METHOD",
              billingPeriodStart: "2026-07-30T23:07:26.243780+00:00",
              billingPeriodEnd: "2026-08-06T23:07:26.243780+00:00",
            },
          }),
          { status: 200 },
        );
      }
      if (href.includes("/billing")) {
        return new Response(
          JSON.stringify({
            config: {
              monthlyLimit: { val: 15000 },
              used: { val: 5846 },
              onDemandCap: { val: 0 },
              billingPeriodStart: "2026-07-01T00:00:00+00:00",
              billingPeriodEnd: "2026-08-01T00:00:00+00:00",
            },
          }),
          { status: 200 },
        );
      }
      if (href.includes("/settings")) {
        return new Response(
          JSON.stringify({
            subscription_tier_display: "SuperGrok",
          }),
          { status: 200 },
        );
      }
      return new Response("not found", { status: 404 });
    }) as never;

    const result = await fetchXaiProviderQuota({
      modelRuntime: {
        getAuth: vi.fn(async () => ({ auth: { apiKey: "oauth_token" }, source: "OAuth" })),
      },
      readCredential: vi.fn(
        () =>
          ({
            type: "oauth",
            access: "oauth_token",
            refresh: "refresh",
            expires: 1_800_000_000_000,
          }) as const,
      ),
      fetchImpl,
      now: () => 555,
    });

    expect(result).toMatchObject({
      providerId: "xai",
      displayName: "xAI",
      authenticated: true,
      planType: "SuperGrok",
      prepaidBalanceCents: 0,
      fetchedAt: 555,
    });
    expect(result.error).toBeUndefined();
    expect(result.windows).toHaveLength(1);
    expect(result.windows[0]).toMatchObject({
      key: "monthly",
      shortLabel: "30d",
      title: "Monthly",
      usedPercent: expect.closeTo((5846 / 15000) * 100, 5),
      remainingPercent: expect.closeTo(100 - (5846 / 15000) * 100, 5),
      includeWeekdayInReset: false,
    });
    expect(result.windows[0]?.resetAt).toBe(
      Math.floor(Date.parse("2026-08-01T00:00:00+00:00") / 1000),
    );
    expect(fetchImpl).toHaveBeenCalledWith(
      "https://cli-chat-proxy.grok.com/v1/billing?format=credits",
      expect.objectContaining({ method: "GET" }),
    );
    expect(fetchImpl).toHaveBeenCalledWith(
      "https://cli-chat-proxy.grok.com/v1/billing",
      expect.objectContaining({ method: "GET" }),
    );
  });

  it("keeps billing quota when optional settings fetch fails", async () => {
    const fetchImpl = vi.fn(async (url: string) => {
      if (String(url).includes("/billing")) {
        return new Response(
          JSON.stringify({
            config: {
              monthlyLimit: { val: 10000 },
              used: { val: 1000 },
              billingPeriodStart: "2026-07-01T00:00:00Z",
              billingPeriodEnd: "2026-08-01T00:00:00Z",
            },
          }),
          { status: 200 },
        );
      }
      if (String(url).includes("/settings")) {
        throw new Error("settings timeout");
      }
      return new Response("nope", { status: 404 });
    }) as never;

    const result = await fetchXaiProviderQuota({
      modelRuntime: {
        getAuth: vi.fn(async () => ({ auth: { apiKey: "oauth_token" }, source: "OAuth" })),
      },
      readCredential: vi.fn(
        () =>
          ({
            type: "oauth",
            access: "oauth_token",
            refresh: "refresh",
            expires: 1_800_000_000_000,
          }) as const,
      ),
      fetchImpl,
      now: () => 444,
    });

    expect(result.authenticated).toBe(true);
    expect(result.planType).toBeNull();
    expect(result.error).toBeUndefined();
    expect(result.windows[0]).toMatchObject({
      remainingPercent: 90,
      shortLabel: "30d",
    });
  });
});

describe("fetchOpenCodeGoProviderQuota", () => {
  it("returns unauthenticated when no opencode-go credential is stored", async () => {
    const result = await fetchOpenCodeGoProviderQuota({
      modelRuntime: { getAuth: vi.fn() },
      readCredential: vi.fn(() => undefined),
      fetchImpl: vi.fn() as never,
      now: () => 20,
    });

    expect(result).toEqual({
      providerId: "opencode-go",
      displayName: "OpenCode Go",
      authenticated: false,
      planType: null,
      windows: [],
      credits: null,
      prepaidBalanceCents: null,
      fetchedAt: 20,
    });
  });

  it("maps rolling, weekly, and monthly windows from the usage payload", async () => {
    const fetchImpl = vi.fn(
      async () =>
        new Response(
          JSON.stringify({
            usage: {
              rolling: { status: "ok", percent: 2, resetsAt: "2026-08-15T12:48:46.948Z" },
              weekly: { status: "ok", percent: 1, resetsAt: "2026-08-17T00:00:00.948Z" },
              monthly: { status: "ok", percent: 0, resetsAt: "2026-09-15T07:35:54.948Z" },
            },
          }),
          { status: 200 },
        ),
    ) as never;

    const result = await fetchOpenCodeGoProviderQuota({
      modelRuntime: { getAuth: vi.fn() },
      readCredential: vi.fn(() => ({ type: "api_key", key: "sk-go-test" }) as const),
      fetchImpl,
      now: () => 321,
    });

    expect(result).toMatchObject({
      providerId: "opencode-go",
      displayName: "OpenCode Go",
      authenticated: true,
      planType: "Go",
      windows: [
        {
          key: "five_hour",
          shortLabel: "5h",
          title: "5-hour",
          usedPercent: 2,
          remainingPercent: 98,
          limitWindowSeconds: 18_000,
          resetAt: Math.floor(Date.parse("2026-08-15T12:48:46.948Z") / 1000),
          includeWeekdayInReset: false,
        },
        {
          key: "weekly",
          shortLabel: "7d",
          title: "Weekly",
          usedPercent: 1,
          remainingPercent: 99,
          limitWindowSeconds: 604_800,
          resetAt: Math.floor(Date.parse("2026-08-17T00:00:00.948Z") / 1000),
          includeWeekdayInReset: true,
        },
        {
          key: "monthly",
          shortLabel: "30d",
          title: "Monthly",
          usedPercent: 0,
          remainingPercent: 100,
          limitWindowSeconds: 31 * 24 * 60 * 60,
          resetAt: Math.floor(Date.parse("2026-09-15T07:35:54.948Z") / 1000),
          includeWeekdayInReset: false,
        },
      ],
      fetchedAt: 321,
    });
    expect(result.error).toBeUndefined();
    expect(fetchImpl).toHaveBeenCalledWith(
      "https://opencode.ai/zen/go/v1/usage",
      expect.objectContaining({ method: "GET", headers: expect.any(Headers) }),
    );
    const [, init] = (fetchImpl as ReturnType<typeof vi.fn>).mock.calls[0] as [
      string,
      { headers: Headers },
    ];
    expect(init.headers.get("Authorization")).toBe("Bearer sk-go-test");
  });

  it("infers monthly length from resetAt so snapshot pacing can be calculated", async () => {
    const fetchedAt = Date.parse("2026-08-25T07:01:00.000Z");
    const fetchImpl = vi.fn(
      async () =>
        new Response(
          JSON.stringify({
            usage: {
              monthly: {
                status: "ok",
                percent: 97,
                resetsAt: "2026-09-15T07:35:54.948Z",
              },
            },
          }),
          { status: 200 },
        ),
    ) as never;

    const result = await fetchOpenCodeGoProviderQuota({
      modelRuntime: { getAuth: vi.fn() },
      readCredential: vi.fn(() => ({ type: "api_key", key: "sk-go-test" }) as const),
      fetchImpl,
      now: () => fetchedAt,
    });

    const monthly = result.windows.find((window) => window.key === "monthly");
    expect(monthly?.limitWindowSeconds).toBe(31 * 24 * 60 * 60);
    expect(monthly?.remainingPercent).toBe(3);
    expect(monthly?.pacing?.source).toBe("snapshot");
    expect(monthly?.pacing?.status).toBe("conserve");
    expect(monthly?.pacing?.supplyRatio).toBeCloseTo(0.044, 2);
  });

  it.each([
    {
      name: "Mar 31",
      resetsAt: "2026-03-31T12:00:00.000Z",
      limitWindowSeconds: 31 * 24 * 60 * 60,
    },
    {
      name: "May 31",
      resetsAt: "2026-05-31T12:00:00.000Z",
      limitWindowSeconds: 31 * 24 * 60 * 60,
    },
    {
      name: "Dec 31",
      resetsAt: "2026-12-31T12:00:00.000Z",
      limitWindowSeconds: 31 * 24 * 60 * 60,
    },
    {
      name: "non-leap Mar 29",
      resetsAt: "2026-03-29T12:00:00.000Z",
      limitWindowSeconds: 29 * 24 * 60 * 60,
    },
    {
      name: "leap Mar 31",
      resetsAt: "2028-03-31T12:00:00.000Z",
      limitWindowSeconds: 31 * 24 * 60 * 60,
    },
  ])(
    "clamps OpenCode Go monthly length at $name instead of overflowing",
    async ({ resetsAt, limitWindowSeconds }) => {
      const fetchedAt = Date.parse(resetsAt) - 24 * 60 * 60 * 1000;
      const fetchImpl = vi.fn(
        async () =>
          new Response(
            JSON.stringify({
              usage: {
                monthly: { status: "ok", percent: 40, resetsAt },
              },
            }),
            { status: 200 },
          ),
      ) as never;

      const result = await fetchOpenCodeGoProviderQuota({
        modelRuntime: { getAuth: vi.fn() },
        readCredential: vi.fn(() => ({ type: "api_key", key: "sk-go-test" }) as const),
        fetchImpl,
        now: () => fetchedAt,
      });

      const monthly = result.windows.find((window) => window.key === "monthly");
      expect(monthly?.limitWindowSeconds).toBe(limitWindowSeconds);
      expect(monthly?.pacing?.source).toBe("snapshot");
      expect(monthly?.pacing?.status).not.toBe("unknown");
    },
  );

  it("clamps percent above 100 and tolerates unparseable resetsAt", async () => {
    const fetchImpl = vi.fn(
      async () =>
        new Response(
          JSON.stringify({
            usage: {
              rolling: { status: "rate-limited", percent: 250, resetsAt: "not-a-date" },
              weekly: { status: "ok" },
            },
          }),
          { status: 200 },
        ),
    ) as never;

    const result = await fetchOpenCodeGoProviderQuota({
      modelRuntime: { getAuth: vi.fn() },
      readCredential: vi.fn(() => ({ type: "api_key", key: "sk-go-test" }) as const),
      fetchImpl,
      now: () => 322,
    });

    expect(result.error).toBeUndefined();
    expect(result.windows).toHaveLength(1);
    expect(result.windows[0]).toMatchObject({
      key: "five_hour",
      usedPercent: 100,
      remainingPercent: 0,
      resetAt: null,
    });
  });

  it("rejects non-api_key credentials with a structured error", async () => {
    const result = await fetchOpenCodeGoProviderQuota({
      modelRuntime: { getAuth: vi.fn() },
      readCredential: vi.fn(
        () => ({ type: "oauth", access: "a", refresh: "r", expires: 1 }) as const,
      ),
      fetchImpl: vi.fn() as never,
      now: () => 323,
    });

    expect(result.authenticated).toBe(true);
    expect(result.windows).toEqual([]);
    expect(result.error).toContain("unexpected credential type");
  });

  it("reports a missing API key on an api_key credential", async () => {
    const result = await fetchOpenCodeGoProviderQuota({
      modelRuntime: { getAuth: vi.fn() },
      readCredential: vi.fn(() => ({ type: "api_key" }) as const),
      fetchImpl: vi.fn() as never,
      now: () => 324,
    });

    expect(result.authenticated).toBe(true);
    expect(result.error).toContain("no API key is available");
  });

  it("returns an invalid-payload error when usage is missing", async () => {
    const result = await fetchOpenCodeGoProviderQuota({
      modelRuntime: { getAuth: vi.fn() },
      readCredential: vi.fn(() => ({ type: "api_key", key: "sk-go-test" }) as const),
      fetchImpl: vi.fn(async () => new Response(JSON.stringify({}), { status: 200 })) as never,
      now: () => 325,
    });

    expect(result.authenticated).toBe(true);
    expect(result.error).toBe("OpenCode Go quota fetch failed: invalid response payload.");
  });

  it("surfaces network failures as structured errors", async () => {
    const result = await fetchOpenCodeGoProviderQuota({
      modelRuntime: { getAuth: vi.fn() },
      readCredential: vi.fn(() => ({ type: "api_key", key: "sk-go-test" }) as const),
      fetchImpl: vi.fn(async () => {
        throw new Error("socket hang up");
      }) as never,
      now: () => 326,
    });

    expect(result.authenticated).toBe(true);
    expect(result.error).toBe("OpenCode Go quota fetch failed: socket hang up");
  });

  it("returns a structured error on upstream 401 (invalid key)", async () => {
    const result = await fetchOpenCodeGoProviderQuota({
      modelRuntime: { getAuth: vi.fn() },
      readCredential: vi.fn(() => ({ type: "api_key", key: "sk-go-test" }) as const),
      fetchImpl: vi.fn(
        async () =>
          new Response(JSON.stringify({ error: "no active subscription" }), { status: 401 }),
      ) as never,
      now: () => 456,
    });

    expect(result).toEqual({
      providerId: "opencode-go",
      displayName: "OpenCode Go",
      authenticated: true,
      planType: null,
      windows: [],
      credits: null,
      prepaidBalanceCents: null,
      fetchedAt: 456,
      error: "OpenCode Go quota fetch failed (401): no active subscription",
    });
  });
});

describe("fetchOpenRouterProviderQuota", () => {
  const KEY_URL = "https://openrouter.ai/api/v1/key";
  const CREDITS_URL = "https://openrouter.ai/api/v1/credits";
  const apiKeyCredential = { type: "api_key", key: "sk-or-test-secret" } as const;

  const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status });
  const keyData = (data: Record<string, unknown>) => json({ data });
  const creditsData = (total_credits: number, total_usage: number) =>
    json({ data: { total_credits, total_usage } });

  const authRuntime = (apiKey = "sk-or-test-secret") => ({
    getAuth: vi.fn(async () => ({ auth: { apiKey }, source: "OAuth" })),
  });

  function fetchByUrl(handlers: {
    key?: () => Response | Promise<Response>;
    credits?: () => Response | Promise<Response>;
  }) {
    return vi.fn(async (input: string | URL | Request, _init?: RequestInit) => {
      const url = String(input);
      if (url === KEY_URL) return handlers.key?.() ?? json({}, 404);
      if (url === CREDITS_URL) return handlers.credits?.() ?? json({}, 404);
      return json({}, 404);
    });
  }

  it("returns unauthenticated when no openrouter credential is stored", async () => {
    const fetchImpl = vi.fn();
    const result = await fetchOpenRouterProviderQuota({
      modelRuntime: authRuntime(),
      readCredential: vi.fn(() => undefined),
      fetchImpl: fetchImpl as never,
      now: () => 30,
    });

    expect(result).toEqual({
      providerId: "openrouter",
      displayName: "OpenRouter",
      authenticated: false,
      planType: null,
      windows: [],
      credits: null,
      prepaidBalanceCents: null,
      fetchedAt: 30,
    });
    expect(fetchImpl).not.toHaveBeenCalled();
  });

  it("maps a weekly key cap to a bar and the /credits balance to cents", async () => {
    const fetchedAt = Date.parse("2026-08-15T12:00:00.000Z");
    const fetchImpl = fetchByUrl({
      key: () =>
        keyData({
          label: "placeholder-key-label",
          limit: 50,
          limit_reset: "weekly",
          limit_remaining: 12.5,
          usage: 37.5,
          usage_daily: 2.5,
          usage_weekly: 37.5,
          usage_monthly: 40,
          is_free_tier: false,
        }),
      credits: () => creditsData(100, 37.5),
    });

    const result = await fetchOpenRouterProviderQuota({
      modelRuntime: authRuntime(),
      readCredential: vi.fn(() => apiKeyCredential),
      fetchImpl: fetchImpl as never,
      now: () => fetchedAt,
    });

    expect(result).toMatchObject({
      providerId: "openrouter",
      displayName: "OpenRouter",
      authenticated: true,
      planType: null,
      prepaidBalanceCents: 6250,
      fetchedAt,
      windows: [
        {
          key: "weekly",
          shortLabel: "7d",
          title: "Weekly",
          usedPercent: 75,
          remainingPercent: 25,
          limitWindowSeconds: 604_800,
          resetAt: Math.floor(Date.parse("2026-08-17T00:00:00.000Z") / 1000),
          includeWeekdayInReset: true,
        },
      ],
    });
    expect(result.error).toBeUndefined();
    expect(result.note).toBe("Spend: $2.50 today · $37.50 this week · $40.00 this month");
    expect(fetchImpl).toHaveBeenCalledTimes(2);
    expect(fetchImpl.mock.calls.map(([url]) => String(url)).sort()).toEqual([CREDITS_URL, KEY_URL]);
    for (const [, init] of fetchImpl.mock.calls as unknown as Array<
      [string, { headers: Headers }]
    >) {
      expect(init.headers.get("Authorization")).toBe("Bearer sk-or-test-secret");
    }
    expect(JSON.stringify(result)).not.toContain("sk-or-test-secret");
  });

  it("surfaces daily, weekly, and monthly spend when the key has no cap", async () => {
    const fetchImpl = fetchByUrl({
      key: () =>
        keyData({
          limit: null,
          limit_reset: null,
          limit_remaining: null,
          usage_daily: 0.12,
          usage_weekly: 1.5,
          usage_monthly: 4.25,
          is_free_tier: false,
        }),
      credits: () => creditsData(10, 4.25),
    });

    const result = await fetchOpenRouterProviderQuota({
      modelRuntime: authRuntime(),
      readCredential: vi.fn(() => apiKeyCredential),
      fetchImpl: fetchImpl as never,
      now: () => 31,
    });

    expect(result).toMatchObject({
      providerId: "openrouter",
      authenticated: true,
      planType: null,
      windows: [],
      prepaidBalanceCents: 575,
      note: "Spend: $0.12 today · $1.50 this week · $4.25 this month",
      fetchedAt: 31,
    });
    expect(result.error).toBeUndefined();
  });

  it("marks a free-tier key and omits the balance when /credits returns 403", async () => {
    const fetchImpl = fetchByUrl({
      key: () =>
        keyData({
          limit: null,
          limit_reset: null,
          limit_remaining: null,
          usage_daily: 0,
          usage_weekly: 0,
          usage_monthly: 0,
          is_free_tier: true,
        }),
      credits: () => json({ error: { message: "forbidden" } }, 403),
    });

    const result = await fetchOpenRouterProviderQuota({
      modelRuntime: authRuntime(),
      readCredential: vi.fn(() => apiKeyCredential),
      fetchImpl: fetchImpl as never,
      now: () => 32,
    });

    expect(result).toMatchObject({
      providerId: "openrouter",
      authenticated: true,
      planType: "Free",
      windows: [],
      prepaidBalanceCents: null,
      note: "Spend: $0.00 today · $0.00 this week · $0.00 this month",
      fetchedAt: 32,
    });
    expect(result.error).toBeUndefined();
  });

  it("prefers effective_budget over the key limit and derives a monthly UTC reset", async () => {
    const fetchedAt = Date.parse("2026-08-15T12:00:00.000Z");
    const fetchImpl = fetchByUrl({
      key: () =>
        keyData({
          limit: 100,
          limit_reset: "daily",
          limit_remaining: 50,
          effective_budget: {
            scope: "member",
            limit_usd: 50,
            spend_usd: 40,
            remaining_usd: 10,
            reset_interval: "monthly",
            resets_at: null,
          },
          is_free_tier: false,
        }),
      credits: () => json({}, 403),
    });

    const result = await fetchOpenRouterProviderQuota({
      modelRuntime: authRuntime(),
      readCredential: vi.fn(() => apiKeyCredential),
      fetchImpl: fetchImpl as never,
      now: () => fetchedAt,
    });

    expect(result.windows).toEqual([
      expect.objectContaining({
        key: "monthly",
        shortLabel: "30d",
        title: "Monthly",
        usedPercent: 80,
        remainingPercent: 20,
        limitWindowSeconds: 31 * 24 * 60 * 60,
        resetAt: Math.floor(Date.parse("2026-09-01T00:00:00.000Z") / 1000),
        includeWeekdayInReset: false,
      }),
    ]);
    expect(result.error).toBeUndefined();
  });

  it("uses a daily UTC reset boundary for a daily cap", async () => {
    const fetchedAt = Date.parse("2026-08-15T23:30:00.000Z");
    const fetchImpl = fetchByUrl({
      key: () =>
        keyData({
          limit: 10,
          limit_reset: "daily",
          limit_remaining: 2.5,
          is_free_tier: false,
        }),
      credits: () => json({}, 403),
    });

    const result = await fetchOpenRouterProviderQuota({
      modelRuntime: authRuntime(),
      readCredential: vi.fn(() => apiKeyCredential),
      fetchImpl: fetchImpl as never,
      now: () => fetchedAt,
    });

    expect(result.windows[0]).toMatchObject({
      key: "daily",
      shortLabel: "1d",
      title: "Daily",
      usedPercent: 75,
      remainingPercent: 25,
      limitWindowSeconds: 86_400,
      resetAt: Math.floor(Date.parse("2026-08-16T00:00:00.000Z") / 1000),
      includeWeekdayInReset: false,
    });
  });

  it("shows a lifetime cap bar with no window length or reset time", async () => {
    const fetchImpl = fetchByUrl({
      key: () =>
        keyData({
          limit: 25,
          limit_reset: null,
          limit_remaining: 5,
          usage: 20,
          is_free_tier: false,
        }),
      credits: () => creditsData(25, 20),
    });

    const result = await fetchOpenRouterProviderQuota({
      modelRuntime: authRuntime(),
      readCredential: vi.fn(() => apiKeyCredential),
      fetchImpl: fetchImpl as never,
      now: () => 39,
    });

    expect(result.error).toBeUndefined();
    expect(result.prepaidBalanceCents).toBe(500);
    expect(result.windows).toEqual([
      expect.objectContaining({
        key: "limit",
        shortLabel: "limit",
        title: "Spend limit",
        usedPercent: 80,
        remainingPercent: 20,
        limitWindowSeconds: null,
        resetAt: null,
        includeWeekdayInReset: false,
      }),
    ]);
  });

  it("starts the key and credits requests in parallel", async () => {
    const urls: string[] = [];
    const releases: Array<() => void> = [];
    const fetchImpl = vi.fn((input: string | URL | Request) => {
      const url = String(input);
      urls.push(url);
      return new Promise<Response>((resolve) => {
        releases.push(() =>
          resolve(
            url === CREDITS_URL
              ? creditsData(10, 0)
              : keyData({ usage_daily: 1, usage_weekly: 1, usage_monthly: 1 }),
          ),
        );
      });
    });
    const pending = fetchOpenRouterProviderQuota({
      modelRuntime: authRuntime(),
      readCredential: vi.fn(() => apiKeyCredential),
      fetchImpl: fetchImpl as never,
      now: () => 33,
    });
    await new Promise<void>((resolve) => setImmediate(resolve));
    expect(urls.sort()).toEqual([CREDITS_URL, KEY_URL]);
    for (const release of releases) release();
    expect((await pending).authenticated).toBe(true);
  });

  it("keeps key usage when /credits fails with a network error", async () => {
    const fetchImpl = fetchByUrl({
      key: () =>
        keyData({
          limit: 50,
          limit_reset: "weekly",
          limit_remaining: 40,
          is_free_tier: false,
        }),
      credits: () => {
        throw new Error("credits socket hang up");
      },
    });

    const result = await fetchOpenRouterProviderQuota({
      modelRuntime: authRuntime(),
      readCredential: vi.fn(() => apiKeyCredential),
      fetchImpl: fetchImpl as never,
      now: () => 34,
    });

    expect(result.authenticated).toBe(true);
    expect(result.error).toBeUndefined();
    expect(result.prepaidBalanceCents).toBeNull();
    expect(result.windows[0]).toMatchObject({ key: "weekly", usedPercent: 20 });
  });

  it("keeps the /credits balance when /key fails with a network error", async () => {
    const fetchImpl = fetchByUrl({
      key: () => {
        throw new Error("socket hang up");
      },
      credits: () => creditsData(20, 5),
    });

    const result = await fetchOpenRouterProviderQuota({
      modelRuntime: authRuntime(),
      readCredential: vi.fn(() => apiKeyCredential),
      fetchImpl: fetchImpl as never,
      now: () => 35,
    });

    expect(result).toMatchObject({
      providerId: "openrouter",
      authenticated: true,
      planType: null,
      windows: [],
      prepaidBalanceCents: 1500,
      fetchedAt: 35,
      error: "OpenRouter quota fetch failed: socket hang up",
    });
  });

  it("surfaces a structured error on a /key HTTP failure without echoing the key", async () => {
    const fetchImpl = fetchByUrl({
      key: () => json({ error: { message: "User not found" } }, 401),
      credits: () => json({}, 403),
    });

    const result = await fetchOpenRouterProviderQuota({
      modelRuntime: authRuntime(),
      readCredential: vi.fn(() => apiKeyCredential),
      fetchImpl: fetchImpl as never,
      now: () => 36,
    });

    expect(result).toEqual({
      providerId: "openrouter",
      displayName: "OpenRouter",
      authenticated: true,
      planType: null,
      windows: [],
      credits: null,
      prepaidBalanceCents: null,
      fetchedAt: 36,
      error: "OpenRouter quota fetch failed (401): User not found",
    });
    expect(JSON.stringify(result)).not.toContain("sk-or-test-secret");
  });

  it("accepts an OAuth credential's access key", async () => {
    const fetchImpl = fetchByUrl({
      key: () => keyData({ usage_daily: 0.5, usage_weekly: 0.5, usage_monthly: 0.5 }),
      credits: () => json({}, 403),
    });

    const result = await fetchOpenRouterProviderQuota({
      modelRuntime: authRuntime("sk-or-oauth-secret"),
      readCredential: vi.fn(
        () =>
          ({
            type: "oauth",
            access: "sk-or-oauth-secret",
            refresh: "",
            expires: Number.MAX_SAFE_INTEGER,
          }) as const,
      ),
      fetchImpl: fetchImpl as never,
      now: () => 37,
    });

    expect(result.authenticated).toBe(true);
    expect(result.note).toBe("Spend: $0.50 today · $0.50 this week · $0.50 this month");
    const [, init] = fetchImpl.mock.calls[0] as unknown as [string, { headers: Headers }];
    expect(init.headers.get("Authorization")).toBe("Bearer sk-or-oauth-secret");
  });

  it("reports an invalid /key payload", async () => {
    const fetchImpl = fetchByUrl({
      key: () => json({}, 200),
      credits: () => json({}, 403),
    });

    const result = await fetchOpenRouterProviderQuota({
      modelRuntime: authRuntime(),
      readCredential: vi.fn(() => apiKeyCredential),
      fetchImpl: fetchImpl as never,
      now: () => 38,
    });

    expect(result.authenticated).toBe(true);
    expect(result.windows).toEqual([]);
    expect(result.error).toBe("OpenRouter quota fetch failed: invalid response payload.");
  });
  it("treats a $0 key limit as a fully used cap", async () => {
    const result = await fetchOpenRouterProviderQuota({
      modelRuntime: authRuntime(),
      readCredential: vi.fn(() => apiKeyCredential),
      fetchImpl: fetchByUrl({
        key: () =>
          keyData({
            limit: 0,
            limit_reset: "daily",
            limit_remaining: 0,
            usage_daily: 0,
            usage_weekly: 0,
            usage_monthly: 0,
            is_free_tier: false,
          }),
        credits: () => json({}, 403),
      }) as never,
      now: () => 40,
    });

    expect(result.windows).toEqual([
      expect.objectContaining({
        key: "daily",
        shortLabel: "1d",
        usedPercent: 100,
        remainingPercent: 0,
      }),
    ]);
    expect(result.note).toBe("Spend: $0.00 today · $0.00 this week · $0.00 this month");
  });

  it("treats a $0 effective budget limit as a fully used cap", async () => {
    const result = await fetchOpenRouterProviderQuota({
      modelRuntime: authRuntime(),
      readCredential: vi.fn(() => apiKeyCredential),
      fetchImpl: fetchByUrl({
        key: () =>
          keyData({
            effective_budget: {
              limit_usd: 0,
              spend_usd: 0,
              remaining_usd: 0,
              reset_interval: "monthly",
            },
            is_free_tier: false,
          }),
        credits: () => json({}, 403),
      }) as never,
      now: () => 41,
    });

    expect(result.windows).toEqual([
      expect.objectContaining({
        key: "monthly",
        shortLabel: "30d",
        usedPercent: 100,
        remainingPercent: 0,
      }),
    ]);
  });

  it("sends the resolved key and never a stored !command reference", async () => {
    const storedReference = "!op read op://Personal/openrouter/api-key";
    const fetchImpl = fetchByUrl({
      key: () => keyData({ usage_daily: 1, usage_weekly: 1, usage_monthly: 1 }),
      credits: () => json({}, 403),
    });

    const result = await fetchOpenRouterProviderQuota({
      modelRuntime: authRuntime("sk-or-resolved-secret"),
      readCredential: vi.fn(() => ({ type: "api_key", key: storedReference }) as const),
      fetchImpl: fetchImpl as never,
      now: () => 42,
    });

    expect(result.authenticated).toBe(true);
    expect(fetchImpl).toHaveBeenCalledTimes(2);
    for (const [, init] of fetchImpl.mock.calls as unknown as Array<
      [string, { headers: Headers }]
    >) {
      expect(init.headers.get("Authorization")).toBe("Bearer sk-or-resolved-secret");
      expect(JSON.stringify([...init.headers.entries()])).not.toContain("op://");
      expect(JSON.stringify([...init.headers.entries()])).not.toContain("op read");
    }
    expect(JSON.stringify(result)).not.toContain("op://");
  });

  it("reports a missing access token when auth resolves no key", async () => {
    const fetchImpl = vi.fn();
    const result = await fetchOpenRouterProviderQuota({
      modelRuntime: { getAuth: vi.fn(async () => ({ auth: {}, source: "OAuth" })) },
      readCredential: vi.fn(() => apiKeyCredential),
      fetchImpl: fetchImpl as never,
      now: () => 43,
    });

    expect(result).toEqual({
      providerId: "openrouter",
      displayName: "OpenRouter",
      authenticated: true,
      planType: null,
      windows: [],
      credits: null,
      prepaidBalanceCents: null,
      fetchedAt: 43,
      error: "OpenRouter credential is present, but no access token is available.",
    });
    expect(fetchImpl).not.toHaveBeenCalled();
  });
});

describe("deriveProviderQuotaPacing", () => {
  const baseWindow: ProviderQuotaWindow = {
    key: "hourly",
    shortLabel: "1h",
    title: "Hourly",
    usedPercent: 35,
    remainingPercent: 65,
    limitWindowSeconds: 3600,
    resetAt: 3_601,
    includeWeekdayInReset: false,
  };

  it.each([
    [1.301, "plenty"],
    [1.201, "plenty"],
    [1.2, "on_pace"],
    [0.801, "on_pace"],
    [0.8, "on_pace"],
    [0.799, "conserve"],
  ] as const)("classifies a supply ratio at the %s boundary", (ratio, status) => {
    const resetAt = 1_000 + (0.65 / ratio) * 3_600;
    const pacing = deriveProviderQuotaPacing({ ...baseWindow, resetAt }, 1_000_000);

    expect(pacing.status).toBe(status);
    expect(pacing.source).toBe("snapshot");
    expect(pacing.supplyRatio).toBeCloseTo(ratio);
  });

  it("derives exact snapshot values and leaves observation fields null", () => {
    const pacing = deriveProviderQuotaPacing(
      { ...baseWindow, remainingPercent: 54, resetAt: 203_309 },
      1_000_000,
    );

    expect(pacing).toEqual({
      source: "snapshot",
      status: "conserve",
      timeRemainingSeconds: 202_309,
      supplyRatio: 0.54 / (202_309 / 3_600),
      targetBurnPercentPerHour: 54 / (202_309 / 3_600),
      recentBurnPercentPerHour: null,
      paceRatio: null,
      projectedExhaustionAt: null,
      projectedRemainingPercent: null,
    });
  });

  it.each([
    { resetAt: null, limitWindowSeconds: 3600, remainingPercent: 50 },
    { resetAt: 999, limitWindowSeconds: 3600, remainingPercent: 50 },
    { resetAt: 3_601, limitWindowSeconds: 0, remainingPercent: 50 },
    { resetAt: 3_601, limitWindowSeconds: Number.NaN, remainingPercent: 50 },
    { resetAt: 3_601, limitWindowSeconds: 3600, remainingPercent: Number.NaN },
  ])("returns unknown for missing, elapsed, invalid, or non-finite inputs", (input) => {
    const pacing = deriveProviderQuotaPacing({ ...baseWindow, ...input }, 1_000_000);

    expect(pacing).toEqual({
      source: "unknown",
      status: "unknown",
      timeRemainingSeconds:
        input.resetAt !== null && input.resetAt > 1_000 ? input.resetAt - 1_000 : null,
      supplyRatio: null,
      targetBurnPercentPerHour: null,
      recentBurnPercentPerHour: null,
      paceRatio: null,
      projectedExhaustionAt: null,
      projectedRemainingPercent: null,
    });
  });

  it("clamps remaining percent before deriving without producing non-finite values", () => {
    const pacing = deriveProviderQuotaPacing(
      { ...baseWindow, remainingPercent: 250, resetAt: 2_800 },
      1_000_000,
    );

    expect(pacing.status).toBe("plenty");
    expect(pacing.supplyRatio).toBe(2);
    expect(Number.isFinite(pacing.targetBurnPercentPerHour)).toBe(true);
  });
});

describe("normalizeProviderQuotaWindows", () => {
  it("dedupes by key and sorts shortest period first", () => {
    const windows: ProviderQuotaWindow[] = [
      {
        key: "monthly",
        shortLabel: "30d",
        title: "Monthly",
        usedPercent: 50,
        remainingPercent: 50,
        limitWindowSeconds: 30 * 24 * 60 * 60,
        resetAt: 3,
        includeWeekdayInReset: false,
      },
      {
        key: "weekly",
        shortLabel: "7d",
        title: "Weekly",
        usedPercent: 40,
        remainingPercent: 60,
        limitWindowSeconds: 7 * 24 * 60 * 60,
        resetAt: 2,
        includeWeekdayInReset: true,
      },
      {
        key: "weekly",
        shortLabel: "dup",
        title: "Dup",
        usedPercent: 99,
        remainingPercent: 1,
        limitWindowSeconds: 7 * 24 * 60 * 60,
        resetAt: 9,
        includeWeekdayInReset: true,
      },
      {
        key: "unknown",
        shortLabel: "?",
        title: "Unknown",
        usedPercent: 10,
        remainingPercent: 90,
        limitWindowSeconds: null,
        resetAt: null,
        includeWeekdayInReset: false,
      },
      {
        key: "five_hour",
        shortLabel: "5h",
        title: "5-hour",
        usedPercent: 20,
        remainingPercent: 80,
        limitWindowSeconds: 18_000,
        resetAt: 1,
        includeWeekdayInReset: false,
      },
    ];

    expect(normalizeProviderQuotaWindows(windows).map((window) => window.key)).toEqual([
      "five_hour",
      "weekly",
      "monthly",
      "unknown",
    ]);
    expect(normalizeProviderQuotaWindows(windows)[1]?.shortLabel).toBe("7d");
  });
});

describe("fetchProviderQuotas", () => {
  it("runs injected adapters without hard-coding provider ids", async () => {
    const adapters: ProviderQuotaAdapter[] = [
      {
        providerId: "example",
        displayName: "Example",
        fetch: async () => ({
          providerId: "example",
          displayName: "Example",
          authenticated: true,
          planType: null,
          windows: [
            {
              key: "monthly",
              shortLabel: "30d",
              title: "Monthly",
              usedPercent: 10,
              remainingPercent: 90,
              limitWindowSeconds: 30 * 24 * 60 * 60,
              resetAt: null,
              includeWeekdayInReset: false,
            },
            {
              key: "hourly",
              shortLabel: "1h",
              title: "Hourly",
              usedPercent: 25,
              remainingPercent: 75,
              limitWindowSeconds: 3600,
              resetAt: 3_601,
              includeWeekdayInReset: false,
            },
          ],
          credits: null,
          prepaidBalanceCents: null,
          fetchedAt: 1,
        }),
      },
    ];

    const result = await fetchProviderQuotas({
      modelRuntime: { getAuth: vi.fn() },
      adapters,
      now: () => 9,
    });

    expect(result.providers).toHaveLength(1);
    expect(result.providers[0]?.providerId).toBe("example");
    expect(result.providers[0]?.windows.map((window) => window.key)).toEqual(["hourly", "monthly"]);
    expect(result.providers[0]?.windows[0]?.pacing?.status).toBe("conserve");
    expect(result.providers[0]?.windows[0]?.pacing?.supplyRatio).toBeCloseTo(0.75, 3);
  });

  it("isolates a throwing adapter and stamps registry identity", async () => {
    const adapters: ProviderQuotaAdapter[] = [
      {
        providerId: "healthy",
        displayName: "Healthy",
        fetch: async () => ({
          // Deliberately wrong identity — aggregator must stamp registry metadata.
          providerId: "wrong",
          displayName: "Wrong",
          authenticated: true,
          planType: null,
          windows: [
            {
              key: "daily",
              shortLabel: "1d",
              title: "Daily",
              usedPercent: 10,
              remainingPercent: 90,
              limitWindowSeconds: 86_400,
              resetAt: null,
              includeWeekdayInReset: false,
            },
          ],
          credits: null,
          prepaidBalanceCents: null,
          fetchedAt: 1,
        }),
      },
      {
        providerId: "broken",
        displayName: "Broken",
        fetch: async () => {
          throw new Error("upstream exploded");
        },
      },
    ];

    const result = await fetchProviderQuotas({
      modelRuntime: { getAuth: vi.fn() },
      adapters,
      now: () => 42,
    });

    expect(result.providers).toHaveLength(2);
    expect(result.providers.map((provider) => provider.providerId)).toEqual(["healthy", "broken"]);
    expect(result.providers[0]).toMatchObject({
      providerId: "healthy",
      displayName: "Healthy",
      authenticated: true,
      windows: [{ key: "daily" }],
    });
    expect(result.providers[1]).toMatchObject({
      providerId: "broken",
      displayName: "Broken",
      authenticated: true,
      windows: [],
      error: "Broken quota fetch failed: upstream exploded",
    });
  });

  it("aggregates codex and xai quotas", async () => {
    const readCredential = vi.fn((providerId: string) => {
      if (providerId === "openai-codex") {
        return {
          type: "oauth",
          refresh: "r",
          access: "a",
          expires: 1_800_000_000_000,
          accountId: "acct",
        } as const;
      }
      if (providerId === "xai") {
        return {
          type: "oauth",
          refresh: "r",
          access: "a",
          expires: 1_800_000_000_000,
        } as const;
      }
      if (providerId === "opencode-go") {
        return { type: "api_key", key: "sk-go" } as const;
      }
      return undefined;
    });

    const fetchImpl = vi.fn(async (url: string) => {
      if (String(url).includes("opencode.ai")) {
        return new Response(
          JSON.stringify({
            usage: {
              rolling: { status: "ok", percent: 5, resetsAt: "2026-08-15T12:00:00Z" },
              weekly: { status: "ok", percent: 3, resetsAt: "2026-08-17T00:00:00Z" },
              monthly: { status: "ok", percent: 1, resetsAt: "2026-09-15T00:00:00Z" },
            },
          }),
          { status: 200 },
        );
      }
      if (String(url).includes("chatgpt.com")) {
        return new Response(
          JSON.stringify({
            plan_type: "plus",
            rate_limit: {
              primary_window: {
                used_percent: 10,
                limit_window_seconds: 18_000,
                reset_at: 100,
              },
              secondary_window: {
                used_percent: 20,
                limit_window_seconds: 604_800,
                reset_at: 200,
              },
            },
          }),
          { status: 200 },
        );
      }
      if (String(url).includes("format=credits")) {
        return new Response(
          JSON.stringify({
            config: {
              currentPeriod: {
                type: "USAGE_PERIOD_TYPE_WEEKLY",
                start: "2026-07-23T00:00:00Z",
                end: "2026-07-30T00:00:00Z",
              },
              creditUsagePercent: 40,
              prepaidBalance: { val: 0 },
            },
          }),
          { status: 200 },
        );
      }
      if (String(url).includes("/billing")) {
        return new Response(
          JSON.stringify({
            config: {
              monthlyLimit: { val: 10000 },
              used: { val: 4000 },
              billingPeriodStart: "2026-07-01T00:00:00Z",
              billingPeriodEnd: "2026-08-01T00:00:00Z",
            },
          }),
          { status: 200 },
        );
      }
      if (String(url).includes("/settings")) {
        return new Response(JSON.stringify({ subscription_tier_display: "SuperGrok" }), {
          status: 200,
        });
      }
      return new Response("nope", { status: 404 });
    }) as never;

    const result = await fetchProviderQuotas({
      modelRuntime: {
        getAuth: vi.fn(async () => ({ auth: { apiKey: "token" }, source: "OAuth" })),
      },
      readCredential,
      fetchImpl,
      now: () => 50,
    });

    expect(result.fetchedAt).toBe(50);
    expect(result.providers.map((p) => p.providerId)).toEqual([
      "openai-codex",
      "openai",
      "opencode-go",
      "xai",
      "openrouter",
    ]);
    expect(result.providers[0]?.windows).toHaveLength(2);
    expect(result.providers[1]).toMatchObject({
      providerId: "openai",
      authenticated: false,
      windows: [],
    });
    expect(result.providers[2]).toMatchObject({
      providerId: "opencode-go",
      planType: "Go",
      authenticated: true,
    });
    expect(result.providers[2]?.windows.map((w) => w.key)).toEqual([
      "five_hour",
      "weekly",
      "monthly",
    ]);
    expect(result.providers[3]?.planType).toBe("SuperGrok");
    expect(result.providers[3]?.windows[0]?.remainingPercent).toBe(60);
  });

  it("keeps official OpenAI and legacy Codex quota rows and tokens separate", async () => {
    const tokens: Record<string, string> = {
      "openai-codex": "legacy-codex-token",
      openai: "official-chatgpt-token",
    };
    const readCredential = vi.fn((providerId: string) =>
      providerId === "openai-codex" || providerId === "openai"
        ? ({
            type: "oauth",
            access: tokens[providerId],
            refresh: "r",
            expires: 1_800_000_000_000,
          } as const)
        : undefined,
    );
    const getAuth = vi.fn(async (providerId: string) => ({
      auth: { apiKey: tokens[providerId] },
      source: "OAuth",
    }));
    const fetchImpl = vi.fn(
      async () =>
        new Response(
          JSON.stringify({
            plan_type: "plus",
            rate_limit: {
              primary_window: { used_percent: 10, limit_window_seconds: 18_000, reset_at: 100 },
            },
          }),
          { status: 200 },
        ),
    );

    const result = await fetchProviderQuotas({
      modelRuntime: { getAuth } as never,
      readCredential,
      fetchImpl: fetchImpl as never,
      now: () => 60,
    });

    // The registry ships exactly one adapter per id, in the order the aggregator reports them.
    expect(defaultProviderQuotaAdapters.map((a) => a.providerId)).toEqual(
      result.providers.map((p) => p.providerId),
    );
    const [legacy, official] = result.providers;
    expect(legacy).toMatchObject({
      providerId: "openai-codex",
      displayName: "Codex",
      planType: "plus",
      windows: [{ key: "five_hour", remainingPercent: 90 }],
    });
    expect(official).toMatchObject({
      providerId: "openai",
      displayName: "OpenAI",
      authenticated: true,
      planType: null,
      windows: [],
      note: expect.stringContaining("https://chatgpt.com/settings/usage"),
    });
    expect(official?.error).toBeUndefined();

    // Only the legacy adapter touched the chatgpt.com endpoint, and only with its own token.
    expect(fetchImpl).toHaveBeenCalledTimes(1);
    const [url, init] = fetchImpl.mock.calls[0] as unknown as [string, RequestInit];
    expect(url).toBe("https://chatgpt.com/backend-api/wham/usage");
    expect(new Headers(init.headers).get("authorization")).toBe("Bearer legacy-codex-token");
    expect(getAuth.mock.calls.map(([providerId]) => providerId)).toEqual(["openai-codex"]);
  });
});

// Opt-in (`providerQuotas.openaiUseCodexPlan`): the operator confirmed the official `openai`
// sign-in and the retained legacy `openai-codex` sign-in are the same ChatGPT account/workspace.
describe("fetchProviderQuotas legacy Codex plan source for official OpenAI", () => {
  const LEGACY_TOKEN = "legacy-codex-token";
  const OFFICIAL_TOKEN = "official-chatgpt-token";
  const NOW_MS = 1_000_000;
  const RESET_5H = NOW_MS / 1000 + 3_600;
  const RESET_7D = NOW_MS / 1000 + 86_400;
  const codexBody = {
    plan_type: "plus",
    rate_limit: {
      primary_window: { used_percent: 10, limit_window_seconds: 18_000, reset_at: RESET_5H },
      secondary_window: { used_percent: 40, limit_window_seconds: 604_800, reset_at: RESET_7D },
    },
    // Non-null on purpose: the plan row must drop credits, and only non-null input proves it.
    credits: { has_credits: true, unlimited: false, balance: "12.50" },
  };
  const legacyCredits = { hasCredits: true, unlimited: false, balance: "12.50" };

  type Creds = Partial<Record<"openai" | "openai-codex", Record<string, unknown>>>;

  function run(
    creds: Creds,
    options: {
      useCodexPlan?: boolean;
      response?: () => Response;
      adapters?: readonly ProviderQuotaAdapter[];
    } = {},
  ) {
    const tokens = { openai: OFFICIAL_TOKEN, "openai-codex": LEGACY_TOKEN } as const;
    const getAuth = vi.fn(async (providerId: keyof typeof tokens) => ({
      auth: { apiKey: tokens[providerId] },
      source: "OAuth",
    }));
    const fetchImpl = vi.fn(
      async () => options.response?.() ?? new Response(JSON.stringify(codexBody), { status: 200 }),
    );
    const result = fetchProviderQuotas({
      modelRuntime: { getAuth } as never,
      readCredential: (providerId) => creds[providerId as keyof Creds] as never,
      fetchImpl: fetchImpl as never,
      now: () => NOW_MS,
      openaiUseCodexPlan: options.useCodexPlan,
      adapters: options.adapters,
    });
    return { result, getAuth, fetchImpl };
  }

  const oauth = (access: string) => ({
    type: "oauth",
    access,
    refresh: "r",
    expires: 1_800_000_000_000,
  });
  const bothSignedIn: Creds = {
    openai: oauth(OFFICIAL_TOKEN),
    "openai-codex": oauth(LEGACY_TOKEN),
  };

  it("leaves official OAuth quota unknown when the opt-in is off, even with Codex signed in", async () => {
    for (const useCodexPlan of [undefined, false]) {
      const { result, fetchImpl } = run(bothSignedIn, { useCodexPlan });
      const official = (await result).providers.find((p) => p.providerId === "openai");
      expect(official).toMatchObject({
        displayName: "OpenAI",
        authenticated: true,
        planType: null,
        windows: [],
      });
      expect(official?.note).toContain("no supported quota API was identified");
      // Only the legacy row's own fetch happens, so the plan is never attributed to `openai`.
      expect(fetchImpl).toHaveBeenCalledTimes(1);
    }
  });

  it("labels the plan-wide legacy source and fetches upstream once with only the legacy token", async () => {
    const { result, getAuth, fetchImpl } = run(bothSignedIn, { useCodexPlan: true });
    const status = await result;

    expect(status.providers.map((p) => p.providerId)).toEqual([
      "openai-codex",
      "openai",
      "opencode-go",
      "xai",
      "openrouter",
    ]);
    const [legacy, official] = status.providers;
    // Legacy adapter identity and behavior are unchanged.
    expect(legacy).toMatchObject({
      providerId: "openai-codex",
      displayName: "Codex",
      planType: "plus",
      credits: legacyCredits,
      windows: [
        { key: "five_hour", shortLabel: "5h", title: "5-hour" },
        { key: "weekly", shortLabel: "7d", title: "Weekly" },
      ],
    });
    expect(official).toMatchObject({
      providerId: "openai",
      displayName: "OpenAI (ChatGPT plan via legacy Codex)",
      authenticated: true,
      planType: "plus",
      credits: null,
      fetchedAt: NOW_MS,
      windows: [
        {
          key: "five_hour",
          shortLabel: "Plan 5h",
          title: "5-hour plan (via legacy Codex)",
          remainingPercent: 90,
          resetAt: RESET_5H,
          pacing: { source: "snapshot" },
        },
        {
          key: "weekly",
          shortLabel: "Plan 7d",
          title: "Weekly plan (via legacy Codex)",
          remainingPercent: 60,
          resetAt: RESET_7D,
          pacing: { source: "snapshot" },
        },
      ],
    });
    expect(official?.error).toBeUndefined();
    expect(official?.windows.map((w) => w.pacing)).toEqual(legacy?.windows.map((w) => w.pacing));

    expect(fetchImpl).toHaveBeenCalledTimes(1);
    const [url, init] = fetchImpl.mock.calls[0] as unknown as [string, RequestInit];
    expect(url).toBe("https://chatgpt.com/backend-api/wham/usage");
    expect(new Headers(init.headers).get("authorization")).toBe(`Bearer ${LEGACY_TOKEN}`);
    expect(getAuth.mock.calls.map(([providerId]) => providerId)).toEqual(["openai-codex"]);
  });

  it("never gives subscription quota to an API key or an absent official credential", async () => {
    for (const openai of [{ type: "api_key", key: "sk-test" }, undefined]) {
      const { result } = run(
        { openai, "openai-codex": oauth(LEGACY_TOKEN) },
        { useCodexPlan: true },
      );
      const official = (await result).providers.find((p) => p.providerId === "openai");
      expect(official).toMatchObject({
        displayName: "OpenAI",
        authenticated: false,
        planType: null,
        windows: [],
      });
      expect(official?.error).toBeUndefined();
    }
  });

  it("surfaces a failed legacy source as an error with no quota", async () => {
    const { result, fetchImpl } = run(bothSignedIn, {
      useCodexPlan: true,
      response: () =>
        new Response(JSON.stringify({ error: { message: "token expired" } }), { status: 401 }),
    });
    const official = (await result).providers.find((p) => p.providerId === "openai");

    expect(official).toMatchObject({
      displayName: "OpenAI (ChatGPT plan via legacy Codex)",
      authenticated: true,
      planType: null,
      windows: [],
    });
    expect(official?.error).toContain("via legacy Codex");
    expect(official?.error).toContain("401");
    expect(official?.error).toContain("token expired");
    expect(fetchImpl).toHaveBeenCalledTimes(1);
  });

  it("keeps a failed official row instead of aliasing Codex quota onto it", async () => {
    // The aggregator marks a thrown adapter as authenticated; that must not pass the OAuth gate.
    const readCredential = (providerId: string) => {
      if (providerId === "openai") throw new Error("auth store unreadable");
      return bothSignedIn[providerId as keyof Creds] as never;
    };
    const fetchImpl = vi.fn(async () => new Response(JSON.stringify(codexBody), { status: 200 }));
    const status = await fetchProviderQuotas({
      modelRuntime: { getAuth: vi.fn(async () => ({ auth: { apiKey: LEGACY_TOKEN } })) } as never,
      readCredential,
      fetchImpl: fetchImpl as never,
      now: () => NOW_MS,
      openaiUseCodexPlan: true,
    });
    const official = status.providers.find((p) => p.providerId === "openai");

    expect(official).toMatchObject({ displayName: "OpenAI", planType: null, windows: [] });
    expect(official?.error).toContain("quota fetch failed");
    expect(official?.error).toContain("auth store unreadable");
  });

  it("shows the plan row loading while Codex loads, and keeps a cached Codex reading's time", async () => {
    const CACHED_AT = NOW_MS - 60_000;
    const cachedCodex = (await run(bothSignedIn).result).providers.find(
      (p) => p.providerId === "openai-codex",
    );
    if (!cachedCodex) throw new Error("expected a Codex row");

    const withCodex = (codex: unknown) =>
      fetchProviderQuotas({
        modelRuntime: { getAuth: vi.fn() } as never,
        readCredential: (providerId) => bothSignedIn[providerId as keyof Creds] as never,
        fetchImpl: vi.fn() as never,
        now: () => NOW_MS,
        openaiUseCodexPlan: true,
        cache: {
          // Codex is past its deadline (undefined) or served from cache; the rest load.
          get: async (providerId: string, load: () => Promise<unknown>) =>
            providerId === "openai-codex" ? codex : load(),
        } as never,
      });

    const loading = (await withCodex(undefined)).providers.find((p) => p.providerId === "openai");
    expect(loading).toMatchObject({
      displayName: "OpenAI (ChatGPT plan via legacy Codex)",
      authenticated: true,
      loading: true,
      windows: [],
    });
    expect(loading?.error).toBeUndefined();

    const status = await withCodex({ ...cachedCodex, fetchedAt: CACHED_AT });
    const official = status.providers.find((p) => p.providerId === "openai");
    expect(official).toMatchObject({ fetchedAt: CACHED_AT, planType: "plus" });
    expect(official?.windows).toHaveLength(2);
    expect(status.fetchedAt).toBe(CACHED_AT);
  });

  it("surfaces a signed-out legacy source without any upstream request", async () => {
    const { result, fetchImpl } = run({ openai: oauth(OFFICIAL_TOKEN) }, { useCodexPlan: true });
    const official = (await result).providers.find((p) => p.providerId === "openai");

    expect(official).toMatchObject({ authenticated: true, planType: null, windows: [] });
    expect(official?.error).toContain("legacy Codex connection is not signed in");
    expect(fetchImpl).not.toHaveBeenCalled();
  });

  it("does not show plan quota when the legacy source returns no usable windows", async () => {
    const { result } = run(bothSignedIn, {
      useCodexPlan: true,
      response: () => new Response(JSON.stringify({ plan_type: "plus" }), { status: 200 }),
    });
    const official = (await result).providers.find((p) => p.providerId === "openai");

    expect(official?.windows).toEqual([]);
    expect(official?.error).toContain("no usage windows");
  });

  it("reports the source missing when the built-in Codex adapter is replaced by a custom provider", async () => {
    const builtInOpenAI = defaultProviderQuotaAdapters.find((a) => a.providerId === "openai");
    if (!builtInOpenAI) throw new Error("expected built-in openai adapter");
    const customCodex: ProviderQuotaAdapter = {
      providerId: "openai-codex",
      displayName: "Custom Codex",
      fetch: vi.fn(async () => ({
        providerId: "openai-codex",
        displayName: "Custom Codex",
        authenticated: true,
        planType: "custom",
        windows: [],
        credits: null,
        prepaidBalanceCents: null,
        fetchedAt: NOW_MS,
      })),
    };
    const { result } = run(bothSignedIn, {
      useCodexPlan: true,
      adapters: [customCodex, builtInOpenAI],
    });
    const official = (await result).providers.find((p) => p.providerId === "openai");

    expect(official?.planType).toBeNull();
    expect(official?.windows).toEqual([]);
    expect(official?.error).toContain("quota source is not available");
  });

  it("does not rewrite a custom provider that owns the openai id", async () => {
    const customOpenAI: ProviderQuotaAdapter = {
      providerId: "openai",
      displayName: "Custom OpenAI",
      fetch: vi.fn(async () => ({
        providerId: "openai",
        displayName: "Custom OpenAI",
        authenticated: true,
        planType: "custom",
        windows: [],
        credits: null,
        prepaidBalanceCents: null,
        fetchedAt: NOW_MS,
      })),
    };
    const { result } = run(bothSignedIn, {
      useCodexPlan: true,
      adapters: [customOpenAI],
    });

    expect((await result).providers).toMatchObject([
      { providerId: "openai", displayName: "Custom OpenAI", planType: "custom" },
    ]);
  });
});

describe("standard-mode credential reads", () => {
  it("reports an unreadable auth store as the adapter's own fetch failure", async () => {
    const status = await fetchProviderQuotas({
      modelRuntime: { getAuth: vi.fn() } as never,
      readCredential: () => {
        throw new Error("auth.json is not valid JSON");
      },
      fetchImpl: vi.fn() as never,
      now: () => 1_800_000_000_000,
      adapters: defaultProviderQuotaAdapters.filter((adapter) =>
        ["xai", "opencode-go", "openai-codex"].includes(adapter.providerId),
      ),
    });
    expect(status.providers).toHaveLength(3);
    for (const provider of status.providers) {
      expect(provider.error).toBe(
        `${provider.displayName} quota fetch failed: auth.json is not valid JSON`,
      );
    }
  });

  it("sends a Codex account id only when the stored credential names one", async () => {
    const payload = Buffer.from(
      JSON.stringify({ "https://api.openai.com/auth": { chatgpt_account_id: "acct-from-jwt" } }),
    ).toString("base64url");
    const access = `eyJhbGciOiJSUzI1NiJ9.${payload}.signature0123456789`;
    const fetchImpl = vi.fn<(url: string, init: RequestInit) => Promise<Response>>(async () =>
      Response.json({ plan_type: "plus", rate_limit: null }),
    );
    await fetchCodexProviderQuota({
      modelRuntime: { getAuth: vi.fn(async () => ({ auth: { apiKey: access } })) } as never,
      readCredential: () => ({ type: "oauth", access, refresh: "r", expires: 1 }),
      fetchImpl: fetchImpl as never,
      now: () => 1_800_000_000_000,
    });
    const headers = new Headers(fetchImpl.mock.calls[0]?.[1]?.headers);
    expect(headers.get("ChatGPT-Account-Id")).toBeNull();
  });
});
