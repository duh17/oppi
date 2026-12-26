// The plugin's own readers, with Pi Roam's own kinds of provider. Sign-ins and servers are made up; what the servers
// answer is as in Oppi's own tests (server/tests/provider-quota.test.ts).

import assert from "node:assert/strict";
import { after, afterEach, before, describe, it, mock } from "node:test";
import { inspect } from "node:util";
import type { Reading } from "../contract.ts";
import { wentOut } from "./home.ts";
import { type Asked, asked, servers } from "./net.ts";
import { eventually, roam, type Roam, written } from "./roam.ts";

const DAY = 86_400;
const NONE = (state: string) => ({ state, reading: null });
const at = (iso: string) => Math.floor(Date.parse(iso) / 1000);
const token = (account?: unknown) => ["e30", Buffer.from(JSON.stringify({ "https://api.openai.com/auth": account === undefined ? {} : { chatgpt_account_id: account } })).toString("base64"), "made-up-SECRET"].join(".");
const oauth = (access: string, expires = Date.now() + 90 * DAY * 1000) => ({ type: "oauth", access, refresh: "refresh-SECRET", expires });
const apiKey = (key: string) => ({ type: "api_key", key });
const json = (body: unknown, status = 200, headers: Record<string, string> = {}) => Response.json(body, { status, headers });

const text = written({ mock });
let r: Roam;
const { now } = Date;
let passed = 0;
/** Moves the clock past every wait and every earlier reading. */
const later = (ms = 25 * 3_600_000) => {
  passed += ms;
  Date.now = () => now() + passed;
};
/** Every server of these providers is made up and answers 404, until a test says more: they are all asked in every test. */
const quiet = () => {
  for (const host of ["chatgpt.com", "opencode.ai", "openrouter.ai", "cli-chat-proxy.grok.com", "auth.openai.com", "auth.x.ai"]) servers[host] = () => new Response(null, { status: 404 });
};
before(async () => {
  quiet();
  r = await roam();
});
after(() => r?.close());
afterEach(() => {
  asked.length = 0;
  quiet();
});

/** One of Oppi's payloads, and what of it shows. */
type Case = { readonly answers: Record<string, () => Response>; readonly shows: Omit<Reading, "at"> };
type Provider = {
  readonly type: string;
  readonly credential: Record<string, unknown>;
  /** The addresses it asks, first the one it can't do without. */
  readonly addresses: readonly string[];
  readonly headers: Record<string, string>;
  readonly normal: () => Case;
  /** Answers with less in them. */
  readonly less: () => readonly Case[];
  /** Answers that say nothing Oppi knows. */
  readonly changed: readonly unknown[];
};

const window = (key: string, title: string, usedPercent: number, seconds: number | null, resetAt: number | null) => ({ key, title, usedPercent, seconds, resetAt });
const CODEX = "https://chatgpt.com/backend-api/wham/usage";
const GO = "https://opencode.ai/zen/go/v1/usage";
const KEY = "https://openrouter.ai/api/v1/key";
const CREDITS = "https://openrouter.ai/api/v1/credits";
const BILLING = "https://cli-chat-proxy.grok.com/v1/billing";
const SETTINGS = "https://cli-chat-proxy.grok.com/v1/settings";
const no = (status = 403) => () => json({ error: { message: "no" } }, status);

const PROVIDERS: Provider[] = [
  {
    type: "openai-codex",
    credential: oauth(token("acct_123")),
    addresses: [CODEX],
    headers: { authorization: `Bearer ${token("acct_123")}`, "chatgpt-account-id": "acct_123" },
    normal: () => ({
      answers: {
        [CODEX]: () =>
          json({
            plan_type: "prolite",
            rate_limit: { primary_window: { used_percent: 19, limit_window_seconds: 18_000, reset_at: 1_746_853_708 }, secondary_window: { used_percent: 67, limit_window_seconds: 604_800, reset_at: 1_746_989_363 } },
            credits: { has_credits: false, unlimited: false, balance: "0" },
          }),
      },
      shows: { windows: [window("five_hour", "5-hour", 19, 18_000, 1_746_853_708), window("weekly", "Weekly", 67, 7 * DAY, 1_746_989_363)], balance: null, note: "Plan: prolite" },
    }),
    less: () => [
      { answers: { [CODEX]: () => json({ rate_limit: { primary_window: { used_percent: 19 }, secondary_window: { used_percent: 120, limit_window_seconds: 604_800, reset_at: 1_746_989_363.5 } } }) }, shows: { windows: [window("weekly", "Weekly", 100, 7 * DAY, 1_746_989_363)], balance: null, note: null } },
      { answers: { [CODEX]: () => json({ plan_type: "<b>\n", credits: { has_credits: true, balance: "12.5" } }) }, shows: { windows: [], balance: null, note: "Credits: 12.5" } },
    ],
    changed: [{ plan_type: "plus", limits: [] }, { plan_type: "plus", rate_limit: { primary_window: { used_percent: 1, limit_window_seconds: 18_000, reset_at: 1_746_853_708_000 } } }],
  },
  {
    type: "opencode-go",
    credential: apiKey("sk-go-SECRET"),
    addresses: [GO],
    headers: { authorization: "Bearer sk-go-SECRET" },
    normal: () => ({
      answers: { [GO]: () => json({ usage: { rolling: { status: "ok", percent: 2, resetsAt: "2026-08-15T12:48:46.948Z" }, weekly: { status: "ok", percent: 1, resetsAt: "2026-08-17T00:00:00.948Z" }, monthly: { status: "ok", percent: 0, resetsAt: "2026-09-15T07:35:54.948Z" } } }) },
      shows: {
        windows: [window("five_hour", "5-hour", 2, 18_000, at("2026-08-15T12:48:46Z")), window("weekly", "Weekly", 1, 7 * DAY, at("2026-08-17T00:00:00Z")), window("monthly", "Monthly", 0, 31 * DAY, at("2026-09-15T07:35:54Z"))],
        balance: null,
        note: null,
      },
    }),
    less: () => [{ answers: { [GO]: () => json({ usage: { weekly: { percent: 104, resetsAt: "soon" }, monthly: { status: "ok" } } }) }, shows: { windows: [window("weekly", "Weekly", 100, 7 * DAY, null)], balance: null, note: null } }],
    changed: [{ usage: {} }, { usage: { weekly: { left: 3 } } }],
  },
  {
    type: "openrouter",
    credential: apiKey("sk-or-SECRET"),
    addresses: [KEY, CREDITS],
    headers: { authorization: "Bearer sk-or-SECRET" },
    normal: () => {
      const today = new Date(Date.now());
      const monday = Date.UTC(today.getUTCFullYear(), today.getUTCMonth(), today.getUTCDate() - ((today.getUTCDay() + 6) % 7) + 7) / 1000;
      return {
        answers: {
          [KEY]: () => json({ data: { label: "made up", limit: 50, limit_reset: "weekly", limit_remaining: 12.5, usage: 37.5, usage_daily: 2.5, usage_weekly: 37.5, usage_monthly: 40, is_free_tier: false } }),
          [CREDITS]: () => json({ data: { total_credits: 100, total_usage: 37.5 } }),
        },
        shows: { windows: [window("weekly", "Weekly", 75, 7 * DAY, monday)], balance: { amount: 62.5, currency: "USD" }, note: "Spend: $2.50 today · $37.50 this week · $40.00 this month" },
      };
    },
    less: () => [
      { answers: { [KEY]: () => json({ data: { limit: null, usage_daily: 0, is_free_tier: true } }), [CREDITS]: no() }, shows: { windows: [], balance: null, note: "Plan: Free · Spend: $0.00 today" } },
      { answers: { [KEY]: () => json({ data: { limit: 50, limit_remaining: 40 } }), [CREDITS]: () => json([]) }, shows: { windows: [window("limit", "Spend limit", 20, null, null)], balance: null, note: null } },
    ],
    changed: [{ data: {} }, { key: { limit: 5 } }],
  },
  {
    type: "xai",
    credential: oauth("xai-SECRET"),
    addresses: [`${BILLING}?format=credits`, BILLING, SETTINGS],
    headers: { authorization: "Bearer xai-SECRET", "x-xai-token-auth": "xai-grok-cli" },
    normal: () => ({
      answers: {
        [`${BILLING}?format=credits`]: () => json({ config: { currentPeriod: { type: "USAGE_PERIOD_TYPE_WEEKLY", start: "2026-07-30T23:07:26.243780+00:00", end: "2026-08-06T23:07:26.243780+00:00" }, creditUsagePercent: 30, prepaidBalance: { val: 0 } } }),
        [BILLING]: () => json({ config: { monthlyLimit: { val: 15_000 }, used: { val: 7_277 }, billingPeriodStart: "2026-07-01T00:00:00+00:00", billingPeriodEnd: "2026-08-01T00:00:00+00:00" } }),
        [SETTINGS]: () => json({ subscription_tier_display: "SuperGrok" }),
      },
      shows: { windows: [window("weekly", "Weekly", 30, 7 * DAY, at("2026-08-06T23:07:26Z"))], balance: null, note: "Plan: SuperGrok" },
    }),
    less: () => [
      {
        answers: { [`${BILLING}?format=credits`]: () => json({ config: { isUnifiedBillingUser: true, prepaidBalance: { val: 250 } } }), [BILLING]: () => json({ config: { monthlyLimit: { val: 200 }, used: { val: 50 } } }), [SETTINGS]: no(500) },
        shows: { windows: [window("monthly", "Monthly", 25, null, null)], balance: { amount: 2.5, currency: "USD" }, note: null },
      },
      { answers: { [`${BILLING}?format=credits`]: no(429), [BILLING]: () => json({ config: { monthlyLimit: { val: 200 }, used: { val: 50 } } }), [SETTINGS]: no() }, shows: { windows: [window("monthly", "Monthly", 25, null, null)], balance: null, note: null } },
    ],
    changed: [{ config: { prepaidBalance: { val: 0 } } }, { billing: { used: 3 } }],
  },
];

for (const { type, credential, addresses, headers, normal, less, changed } of PROVIDERS)
  describe(type, () => {
    let provider: string;
    const usage = async () => (await r.read()).find((each) => each.provider === provider)?.usage;
    /** What it was asked for usage; Pi Roam itself asks some of these servers for their models. */
    const mine = () => asked.filter(({ url }) => addresses.includes(url));
    const answer = (answers: Record<string, (each: Asked) => Response>) => {
      asked.length = 0;
      for (const url of addresses) servers[new URL(url).hostname] = (each) => (answers[each.url] ?? (() => new Response(null, { status: 404 })))(each);
    };
    const all = (body: (each: Asked) => Response) => Object.fromEntries(addresses.map((url) => [url, body]));
    /** `of` is asked once the clock has moved: what it expects goes by that. */
    const told = async (of: () => Case) => {
      later();
      const expected = of();
      answer(expected.answers);
      const { state, reading } = (await usage())!;
      assert.equal(state, "ok");
      const { at: _, ...rest } = reading!;
      assert.deepEqual(rest, expected.shows);
    };

    before(async () => {
      answer({});
      provider = await r.signIn(type, `My ${type}`, credential);
      await eventually("it in the readings", async () => (await usage()) !== undefined);
    });

    it("refuses in words, and is asked again when it says", async () => {
      for (const [status, retryAfter, minutes] of [[401, undefined, 10], [403, undefined, 10], [429, "1800", 30]] as const) {
        later();
        answer(all(() => json({ error: { message: `no, ${JSON.stringify(credential)}` } }, status, retryAfter === undefined ? {} : { "retry-after": retryAfter })));
        assert.deepEqual(await usage(), NONE("refused"));
        const first = mine().length;
        assert.equal(first, addresses.length);
        later((minutes - 1) * 60_000);
        assert.deepEqual(await usage(), NONE("refused"));
        assert.equal(mine().length, first);
        later(61_000);
        await usage();
        assert.equal(mine().length, 2 * first);
      }
    });

    it("fails with a changed answer, one that is too large, and a broken server", async () => {
      for (const body of [...changed, [], null, "words"]) {
        later();
        answer(all(() => json(body)));
        assert.deepEqual(await usage(), NONE("failed"), JSON.stringify(body));
      }
      for (const body of [() => new Response("<html>"), () => json({ padding: "x".repeat(300_000), ...Object(changed[0]) }), no(500), (): Response => { throw new TypeError(`fetch failed for ${JSON.stringify(credential)}`); }]) {
        later();
        answer(all(body));
        assert.deepEqual(await usage(), NONE("failed"));
      }
    });

    it("shows what the provider says", async () => {
      await told(normal);
      assert.deepEqual(mine().map(({ url, method }) => [url, method]).sort(), addresses.map((url) => [url, "GET"]).sort());
      for (const each of mine()) assert.deepEqual(Object.fromEntries(each.headers), { accept: "application/json", "user-agent": "oppi-usage", ...headers });
    });

    it("shows what is left of an answer with less in it", async () => {
      for (const which of less().keys()) await told(() => less()[which]!);
    });
  });

it("OpenRouter's balance and either of xAI's billing answers aren't asked for again before they say, while the rest answers", async () => {
  await r.signIn("openrouter", "In parts", apiKey("PARTS-SECRET"));
  await r.signIn("xai", "In parts, too", oauth("PARTS-SECRET"));
  await eventually("both", async () => (await r.usage("In parts")) !== undefined && (await r.usage("In parts, too")) !== undefined);
  const asks = (url: string) => asked.filter((each) => each.url === url && each.headers.get("authorization") === "Bearer PARTS-SECRET").length;
  const later5 = async () => {
    for (let minute = 0; minute < 5; minute += 1) {
      later(61_000);
      await r.read();
    }
  };
  const no429 = () => json({}, 429, { "retry-after": "3600" });
  const key = () => json({ data: { limit: 50, limit_remaining: 40 } });
  const billing = () => json({ config: { monthlyLimit: { val: 200 }, used: { val: 50 } } });
  for (const [host, refused, answers] of [["openrouter.ai", CREDITS, { [KEY]: key }], ["cli-chat-proxy.grok.com", `${BILLING}?format=credits`, { [BILLING]: billing }], ["cli-chat-proxy.grok.com", BILLING, { [`${BILLING}?format=credits`]: billing }]] as const) {
    later();
    asked.length = 0;
    servers[host] = ({ url }) => (url === refused ? no429() : ((answers as Record<string, () => Response>)[url]?.() ?? new Response(null, { status: 404 })));
    await later5();
    assert.deepEqual([asks(refused), asks(Object.keys(answers)[0]!)], [1, 5], refused);
  }
});

it("Codex renews its sign-in and names the account in the new one, or none", async () => {
  servers["auth.openai.com"] = ({ method }) => (method === "HEAD" ? new Response(null, { status: 404 }) : json({ access_token: token("acct_456"), refresh_token: "refresh-SECRET-2", expires_in: 3_600 }));
  servers["chatgpt.com"] = () => json({ rate_limit: { primary_window: { used_percent: 1, limit_window_seconds: 18_000, reset_at: 1_746_853_708 } } });
  const accounts = () => asked.filter(({ url }) => url === CODEX).map(({ headers }) => headers.get("chatgpt-account-id"));
  const due = await r.signIn("openai-codex", "Due", oauth(token("acct_123"), Date.now() - 1));
  await eventually("its usage", async () => (await r.read()).find((each) => each.provider === due)?.usage.state === "ok");
  assert.ok(accounts().includes("acct_456"));
  asked.length = 0;
  await r.signIn("openai-codex", "Nameless", oauth(token()));
  await eventually("its usage", async () => (await r.usage("Nameless"))?.state === "ok");
  assert.ok(accounts().includes(null));
  asked.length = 0;
  await r.signIn("openai-codex", "Odd", oauth(token("a\nb")));
  await eventually("its usage", async () => (await r.usage("Odd"))?.state === "ok");
  assert.deepEqual([...new Set(accounts())], [null]);
});

it("OpenAI's own sign-in says why there is no number, and neither it nor a key is used", async () => {
  await r.signIn("openai", "ChatGPT", oauth("chatgpt-SECRET", Date.now() - 1));
  await r.signIn("openai", "OpenAI key", apiKey("sk-SECRET"));
  await r.signIn("xai", "xAI key", apiKey("xai-SECRET-key"));
  asked.length = 0;
  const usage = await eventually("its usage", () => r.usage("ChatGPT"));
  assert.deepEqual([usage.state, usage.reading?.windows, usage.reading?.note], ["ok", [], "ChatGPT plan usage is unavailable: no supported quota API was identified for Sign in with ChatGPT. Check https://chatgpt.com/settings/usage."]);
  assert.deepEqual([await r.usage("OpenAI key"), await r.usage("xAI key")], [NONE("payAsYouGo"), NONE("payAsYouGo")]);
  assert.deepEqual(asked.filter(({ url }) => /openai|grok|x\.ai/.test(url)), []);
});

it("no key is in a page, an error or a log, and nothing went to a real provider", async () => {
  for (const where of [JSON.stringify(await r.read()), r.errors().map((error) => inspect(error, { depth: 10 })).join("\n"), text()]) assert.doesNotMatch(where, /SECRET|acct_/);
  assert.deepEqual(wentOut.filter((host) => /openai|chatgpt|x\.ai|grok|opencode|openrouter/.test(host)), []);
});
