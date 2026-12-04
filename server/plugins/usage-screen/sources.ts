// Usage as data sources: the server's token and cost usage (`oppiHost().usage()`, what
// `GET /server/stats` aggregates) as the rows a document charts, tables and picks from
// (`document.ts`). A session counts once, on the local day it was created, in the reader's time
// zone (`tz`, which the app sends). A model is named as the app names it, without its provider,
// `claude-` or a date stamp, so one model served by two providers is one bar, and coloured as the
// app's former native Usage page coloured it (`model-colors.ts`); a workspace is named by its name. Nothing here knows the
// page that draws them.
import { defineDataSource, oppiHost, DataSourceError, type OppiUsageHost } from "oppi/v1";
import { int, obj, oneOf, opt, str } from "oppi/v1/schema";
import { modelColor } from "./model-colors.js";

type Stats = ReturnType<OppiUsageHost["stats"]>;
type Day = ReturnType<OppiUsageHost["day"]>;
type Metric = "cost" | "tokens" | "sessions";
type Counts = { readonly sessions: number; readonly cost: number; readonly tokens: number };

/** A running session's cost grows as it works: worth asking again each minute. */
const MAX_AGE = 60;

// ---------------------------------------------------------------------------------------------
// Parameters: one name each across the sources, so a document's control feeds them all.
// ---------------------------------------------------------------------------------------------

const range = opt(
  str({
    default: "7d",
    maxLength: 8,
    description: "How far back, in days or longer: 7d, 30d, 90d, 1y, or all.",
  }),
);
const metric = opt(
  oneOf(["cost", "tokens", "sessions"], {
    default: "cost",
    description: "What `value` and `share` measure.",
  }),
);
const model = opt(
  str({
    maxLength: 128,
    description: "One model, named as usage/models names it; every model without it.",
  }),
);
const workspace = opt(
  str({ maxLength: 128, description: "One workspace, by name; every workspace without it." }),
);
const tz = opt(
  str({
    maxLength: 64,
    description:
      "The IANA time zone days and hours are local to; UTC without it. The app sends its own.",
  }),
);
const day = opt(
  str({
    pattern: "^\\d{4}-\\d{2}-\\d{2}$",
    description: "A local day, YYYY-MM-DD; the newest day with a session without it.",
  }),
);
const top = opt(int({ minimum: 1, maximum: 100, default: 10, description: "How many." }));

// ---------------------------------------------------------------------------------------------
// Reading
// ---------------------------------------------------------------------------------------------

function usage(): OppiUsageHost {
  const host = oppiHost().usage();
  // The words a block shows in place of its chart.
  if (!host) throw new DataSourceError("Usage is not available on this server.");
  return host;
}

const UNIT_DAYS: Readonly<Record<string, number>> = { d: 1, w: 7, mo: 30, y: 365 };
const UNIT_WORDS: Readonly<Record<string, string>> = {
  d: "day",
  w: "week",
  mo: "month",
  y: "year",
};

/** `7d`, `4w`, `3mo`, `1y` as days back from now; `all` as every session. */
function rangeDays(range: string): number {
  if (range === "all") return Number.POSITIVE_INFINITY;
  const match = /^([1-9][0-9]{0,4})(d|w|mo|y)$/.exec(range);
  if (!match)
    throw new DataSourceError(
      `range ${range}: write days, weeks, months or years (7d, 30d, 90d, 1y) or all`,
    );
  return Number(match[1]) * (UNIT_DAYS[match[2] as string] as number);
}

/** `last 7 days`, `last year`, `all time`: what a total is over. */
function rangeWords(range: string): string {
  const match = /^([1-9][0-9]{0,4})(d|w|mo|y)$/.exec(range);
  if (!match) return "all time";
  const unit = UNIT_WORDS[match[2] as string] as string;
  return match[1] === "1" ? `last ${unit}` : `last ${match[1]} ${unit}s`;
}

/**
 * `tz`'s offset from UTC now, in minutes: what the app sends `GET /server/stats` as its own
 * (`TimeZone.current.secondsFromGMT() / 60`), so both count a session on the same day.
 */
function offsetMinutes(tz: string | undefined): number {
  if (!tz) return 0;
  let name: string | undefined;
  try {
    name = new Intl.DateTimeFormat("en-US", { timeZone: tz, timeZoneName: "longOffset" })
      .formatToParts(Date.now())
      .find((part) => part.type === "timeZoneName")?.value;
  } catch {
    throw new DataSourceError(`tz ${tz} is not a time zone: write one like America/Los_Angeles`);
  }
  // `GMT` alone is UTC itself.
  const match = /^GMT([+-])(\d{2}):(\d{2})$/.exec(name ?? "");
  if (!match) return 0;
  const minutes = Number(match[2]) * 60 + Number(match[3]);
  return match[1] === "-" ? -minutes : minutes;
}

/**
 * A model as the app names it (`modelDisplayIdentity`): the id after its provider, without
 * `claude-` or a trailing date stamp. `anthropic/claude-opus-4-6-20260101` → `opus-4-6`.
 */
function modelName(model: string | undefined): string {
  const raw = (model ?? "").trim();
  if (!raw) return "unknown";
  const bare = (raw.split("/").filter(Boolean).at(-1) ?? raw).replaceAll("claude-", "");
  const parts = bare.split("-");
  const tail = parts.at(-1) ?? "";
  if (tail.length >= 8 && /^[0-9]+$/.test(tail)) return parts.slice(0, -1).join("-") || bare;
  return bare;
}

/** The provider a model id names before its first `/`, as the server lists providers. */
function providerOf(model: string): string | undefined {
  const slash = model.indexOf("/");
  const provider = slash > 0 ? model.slice(0, slash).trim().toLowerCase() : "";
  return provider || undefined;
}

/** A session's workspace as the stats name it: its name, else its id. */
const workspaceOf = (session: {
  readonly workspaceId?: string;
  readonly workspaceName?: string;
}): string => session.workspaceName ?? session.workspaceId ?? "unknown";

/** What every read asks the host with: the sessions it counts, and the reader's clock. */
type Scope = Pick<Parameters<OppiUsageHost["stats"]>[0], "keep" | "tzOffsetMin">;

function scope(params: {
  readonly model?: string;
  readonly workspace?: string;
  readonly tz?: string;
}): Scope {
  const { model, workspace } = params;
  return {
    tzOffsetMin: offsetMinutes(params.tz),
    keep:
      model || workspace
        ? (session) =>
            (!model || modelName(session.model) === model) &&
            (!workspace || workspaceOf(session) === workspace)
        : undefined,
  };
}

function statsOf(params: {
  readonly range?: string;
  readonly model?: string;
  readonly workspace?: string;
  readonly tz?: string;
}): Stats {
  return usage().stats({ ...scope(params), rangeDays: rangeDays(params.range ?? "7d") });
}

/** The day a read is of: the one asked, else the newest with a session the filters keep. */
function dayOf(params: {
  readonly day?: string;
  readonly model?: string;
  readonly workspace?: string;
  readonly tz?: string;
}): Day | undefined {
  if (params.day && Number.isNaN(Date.parse(`${params.day}T00:00:00Z`)))
    throw new DataSourceError(`day ${params.day} is not a date: write one like 2026-11-29`);
  const date =
    params.day ??
    usage()
      .stats({ ...scope(params), rangeDays: Number.POSITIVE_INFINITY })
      .daily.at(-1)?.date;
  return date ? usage().day({ ...scope(params), date }) : undefined;
}

// ---------------------------------------------------------------------------------------------
// Words, as the app's former native Usage page wrote them
// ---------------------------------------------------------------------------------------------

/** `$12.30`; under a cent, `$0.004`. */
function cost(value: number): string {
  if (value >= 0.01) return `$${(Math.round(value * 100) / 100).toFixed(2)}`;
  return `$${(Math.round(value * 1000) / 1000).toFixed(3)}`;
}

/** `1.2B`, `45.2M`, `12K`. */
function tokens(value: number): string {
  if (value >= 1e9) return `${(value / 1e9).toFixed(1)}B`;
  if (value >= 1e6) return `${(value / 1e6).toFixed(1)}M`;
  if (value >= 1e3) return `${Math.round(value / 1e3)}K`;
  return String(value);
}

const sessionsWords = (count: number): string => `${count} ${count === 1 ? "session" : "sessions"}`;

const METRIC_TITLES: Readonly<Record<Metric, string>> = {
  cost: "Cost",
  tokens: "Tokens",
  sessions: "Sessions",
};

function formatted(metric: Metric, value: number): string {
  if (metric === "cost") return cost(value);
  if (metric === "tokens") return tokens(value);
  return String(Math.round(value));
}

/** A cost to the cent, as rows carry it. */
const cents = (value: number): number => Math.round(value * 100) / 100;

/** A part of a whole as rows carry a share: %, to a tenth. */
const percent = (part: number, whole: number): number =>
  whole > 0 ? Math.round((part / whole) * 1000) / 10 : 0;

/** A session's name, else the start of its id. */
const sessionName = (session: { readonly id: string; readonly name?: string }): string =>
  session.name ?? `Session ${session.id.slice(0, 8)}`;

/** Costliest first; of two that cost the same, the earlier. */
const costliestFirst = (
  a: { readonly cost: number; readonly createdAt: number },
  b: { readonly cost: number; readonly createdAt: number },
): number => b.cost - a.cost || a.createdAt - b.createdAt;

/** Whether a model is listed by `metric`: the app's own rule (`nonZeroStatsModels`). */
const listed = (metric: Metric, value: number): boolean =>
  metric === "cost" ? value > 0.005 : value > 0;

/**
 * The second half of the range's days against the first, as the app's totals show it: nothing
 * under 5%, with fewer than two days, or from nothing. `delta` is 0 when there is no trend.
 */
function trend(values: readonly number[]): { words: string; delta: number } {
  const none = { words: "", delta: 0 };
  if (values.length < 2) return none;
  const mid = Math.floor(values.length / 2);
  const sum = (part: readonly number[]): number => part.reduce((total, value) => total + value, 0);
  const first = sum(values.slice(0, mid));
  if (first <= 0) return none;
  const delta = (sum(values.slice(mid)) - first) / first;
  if (Math.abs(delta) < 0.05) return none;
  return {
    words: `${delta > 0 ? "↗" : "↘"} ${Math.round(Math.abs(delta) * 100)}% vs. first half`,
    delta,
  };
}

/** Cost's trend as the app tints it: orange while it rises, green while it falls. */
const costTone = (delta: number): string =>
  delta > 0 ? "warning" : delta < 0 ? "success" : "neutral";

const dayTitles = {
  long: new Intl.DateTimeFormat("en-US", {
    timeZone: "UTC",
    weekday: "long",
    month: "short",
    day: "numeric",
  }),
  short: new Intl.DateTimeFormat("en-US", {
    timeZone: "UTC",
    weekday: "short",
    month: "short",
    day: "numeric",
  }),
};

/** `Sunday, Nov 29` for `2026-11-29`. */
const dayTitle = (date: string, length: keyof typeof dayTitles): string =>
  dayTitles[length].format(Date.parse(`${date}T00:00:00Z`));

/** One model's counts over every provider that served it. */
interface ModelCounts {
  /** The first raw id of this name: what its colour is read from. */
  readonly raw: string;
  sessions: number;
  cost: number;
  tokens: number;
  input: number;
  cacheRead: number;
  /** null while no provider of it counts cache writes. */
  cacheWrite: number | null;
  readonly providers: Set<string>;
}

function modelCounts(stats: Stats): Map<string, ModelCounts> {
  const byName = new Map<string, ModelCounts>();
  for (const item of stats.modelBreakdown) {
    const name = modelName(item.model);
    let entry = byName.get(name);
    if (!entry) {
      entry = {
        raw: item.model,
        sessions: 0,
        cost: 0,
        tokens: 0,
        input: 0,
        cacheRead: 0,
        cacheWrite: null,
        providers: new Set(),
      };
      byName.set(name, entry);
    }
    entry.sessions += item.sessions;
    entry.cost += item.cost;
    entry.tokens += item.tokens;
    entry.input += item.inputTokens;
    entry.cacheRead += item.cacheRead;
    if (item.cacheWrite !== null) entry.cacheWrite = (entry.cacheWrite ?? 0) + item.cacheWrite;
    const provider = providerOf(item.model);
    if (provider) entry.providers.add(provider);
  }
  return byName;
}

/** `86% · R 1.2M · W 30K`: the prompt cache's hit rate and what it read and wrote. */
function cacheWords(entry: ModelCounts): string {
  if (entry.cacheRead <= 0 && (entry.cacheWrite ?? 0) <= 0) return "";
  const write = entry.cacheWrite ?? 0;
  const denominator = entry.cacheRead + entry.input + write;
  const rate =
    entry.cacheRead > 0 && denominator > 0
      ? `${Math.round((entry.cacheRead / denominator) * 100)}% · `
      : "";
  const written = entry.cacheWrite === null ? "—" : tokens(entry.cacheWrite);
  return `${rate}R ${tokens(entry.cacheRead)} · W ${written}`;
}

/**
 * Each model's value of `metric` in a day or hour, summed over the raw ids of one name, with its
 * colour and the value in words.
 */
function byModel(
  entries: Readonly<Record<string, Counts>>,
  metric: Metric,
): { model: string; value: number; label: string; color: string }[] {
  const values = new Map<string, { raw: string; value: number }>();
  for (const [raw, entry] of Object.entries(entries)) {
    const name = modelName(raw);
    const known = values.get(name);
    values.set(name, { raw: known?.raw ?? raw, value: (known?.value ?? 0) + entry[metric] });
  }
  return [...values]
    .filter(([, { value }]) => value > 0)
    .sort(([a], [b]) => a.localeCompare(b))
    .map(([model, { raw, value }]) => ({
      model,
      value: metric === "cost" ? cents(value) : value,
      label: formatted(metric, value),
      color: modelColor(raw),
    }));
}

const MODEL_COLOR = "The app's colour for the model, sRGB hex: #db9626";
const VALUE_WORDS = "The value as the app writes it: $12.30, 45.2M, 3";

// ---------------------------------------------------------------------------------------------
// Sources
// ---------------------------------------------------------------------------------------------

const usageTotals = defineDataSource({
  name: "usage/totals",
  description:
    "Sessions, cost and tokens over the range, each with its trend (the range's later days against its earlier ones): a stats block's rows.",
  params: obj({ range, model, workspace, tz }),
  columns: {
    key: "Sessions, Cost or Tokens",
    value: "The range's total",
    detail: "Its trend: ↗ 12% vs. first half",
    tone: "Cost: warning while it rises, success while it falls; else neutral",
  },
  async read(params) {
    const { totals, daily } = statsOf(params);
    const costTrend = trend(daily.map((entry) => entry.cost));
    return {
      rows: [
        {
          key: "Sessions",
          value: String(totals.sessions),
          detail: trend(daily.map((entry) => entry.sessions)).words,
          tone: "neutral",
        },
        {
          key: "Cost",
          value: cost(totals.cost),
          detail: costTrend.words,
          tone: costTone(costTrend.delta),
        },
        {
          key: "Tokens",
          value: tokens(totals.tokens),
          detail: trend(daily.map((entry) => entry.tokens)).words,
          tone: "neutral",
        },
      ],
      maxAge: MAX_AGE,
    };
  },
});

const usageHeadlines = defineDataSource({
  name: "usage/headlines",
  description:
    "The chosen metric's total over the range (key range) and on the chosen day (key day), as stats rows: the charts' headlines.",
  params: obj({ range, metric, model, workspace, day, tz }),
  columns: { key: "range or day", value: "The metric's total", detail: "What it is the total of" },
  async read(params) {
    const chosen = params.metric ?? "cost";
    const words = METRIC_TITLES[chosen];
    const rows = [
      {
        key: "range",
        value: formatted(chosen, statsOf(params).totals[chosen]),
        detail: `${words} · ${rangeWords(params.range ?? "7d")}`,
      },
    ];
    const detail = dayOf(params);
    if (detail) {
      const { totals } = detail;
      const parts = [dayTitle(detail.date, "long")];
      if (chosen !== "sessions") parts.push(sessionsWords(totals.sessions));
      if (chosen !== "cost") parts.push(cost(totals.cost));
      rows.push({
        key: "day",
        value: formatted(chosen, totals[chosen]),
        detail: parts.join(" · "),
      });
    }
    return { rows, maxAge: MAX_AGE };
  },
});

const usageDaily = defineDataSource({
  name: "usage/daily",
  description:
    "The chosen metric per day and model over the range. A day without a session has no rows.",
  params: obj({ range, metric, model, workspace, tz }),
  columns: {
    day: "Local day, YYYY-MM-DD",
    model: "Model, as the app names it",
    value: "The chosen metric: USD, tokens or sessions",
    label: VALUE_WORDS,
    color: MODEL_COLOR,
  },
  async read(params) {
    const chosen = params.metric ?? "cost";
    const rows = statsOf(params).daily.flatMap((entry) =>
      byModel(entry.byModel, chosen).map((item) => ({ day: entry.date, ...item })),
    );
    return { rows, maxAge: MAX_AGE };
  },
});

const usageModels = defineDataSource({
  name: "usage/models",
  description:
    "One row per model over the range, largest share of the chosen metric first; a model with none of it is left out. Also the model picker's options.",
  params: obj({ range, metric, model, workspace, tz }),
  columns: {
    model: "Model, as the app names it",
    provider: "The providers that served it",
    share: "Its share of the chosen metric, %",
    cost: "USD",
    cost_share: "Its share of the listed models' cost, %, whatever the metric",
    tokens: "Tokens: 45.2M",
    sessions: "Sessions",
    cache: "Prompt cache: hit rate, tokens read (R) and written (W)",
    color: MODEL_COLOR,
  },
  async read(params) {
    const chosen = params.metric ?? "cost";
    const models = [...modelCounts(statsOf(params))].filter(([, entry]) =>
      listed(chosen, entry[chosen]),
    );
    const total = models.reduce((sum, [, entry]) => sum + entry[chosen], 0);
    const totalCost = models.reduce((sum, [, entry]) => sum + entry.cost, 0);
    const rows = models
      .sort(
        ([nameA, a], [nameB, b]) =>
          b[chosen] - a[chosen] || b.cost - a.cost || nameA.localeCompare(nameB),
      )
      .map(([name, entry]) => ({
        model: name,
        provider: [...entry.providers].sort().join(", "),
        share: percent(entry[chosen], total),
        cost: cents(entry.cost),
        cost_share: percent(entry.cost, totalCost),
        tokens: tokens(entry.tokens),
        sessions: entry.sessions,
        cache: cacheWords(entry),
        color: modelColor(entry.raw),
      }));
    return { rows, maxAge: MAX_AGE };
  },
});

const usageWorkspaces = defineDataSource({
  name: "usage/workspaces",
  description:
    "One row per workspace over the range, costliest first. Also the workspace picker's options.",
  params: obj({ range, model, tz }),
  columns: {
    workspace: "Its name",
    sessions: "Sessions",
    cost: "USD",
    cost_share: "Its share of the cost, %",
  },
  async read(params) {
    // Two workspaces of one name are one row: a document names a workspace by its name.
    const byName = new Map<string, { sessions: number; cost: number }>();
    for (const item of statsOf(params).workspaceBreakdown) {
      const entry = byName.get(item.name) ?? { sessions: 0, cost: 0 };
      entry.sessions += item.sessions;
      entry.cost += item.cost;
      byName.set(item.name, entry);
    }
    const total = [...byName.values()].reduce((sum, entry) => sum + entry.cost, 0);
    const rows = [...byName]
      .sort(([nameA, a], [nameB, b]) => b.cost - a.cost || nameA.localeCompare(nameB))
      .map(([name, entry]) => ({
        workspace: name,
        sessions: entry.sessions,
        cost: cents(entry.cost),
        cost_share: percent(entry.cost, total),
      }));
    return { rows, maxAge: MAX_AGE };
  },
});

const usageDays = defineDataSource({
  name: "usage/days",
  description:
    "The days with a session in the range, newest first, each titled with its total of the chosen metric (the day picker's options), with its average cost per session.",
  params: obj({ range, metric, model, workspace, tz }),
  columns: {
    day: "Local day, YYYY-MM-DD",
    title: "Sun, Nov 29 · $12.30",
    average: "Its cost over its sessions, USD",
    label: "The average as the app writes it: $1.23",
  },
  async read(params) {
    const chosen = params.metric ?? "cost";
    const rows = statsOf(params)
      .daily.slice()
      .reverse()
      .map((entry) => {
        // A day is listed for its sessions, so it has at least one.
        const average = entry.cost / entry.sessions;
        return {
          day: entry.date,
          title: `${dayTitle(entry.date, "short")} · ${formatted(chosen, entry[chosen])}`,
          average: cents(average),
          label: cost(average),
        };
      });
    return { rows, maxAge: MAX_AGE };
  },
});

const usageHours = defineDataSource({
  name: "usage/hours",
  description: "One day's chosen metric per local hour (0–23) and model.",
  params: obj({ day, metric, model, workspace, tz }),
  columns: {
    hour: "Local hour, 0–23",
    model: "Model, as the app names it",
    value: "The chosen metric: USD, tokens or sessions",
    label: VALUE_WORDS,
    color: MODEL_COLOR,
  },
  async read(params) {
    const chosen = params.metric ?? "cost";
    const rows = (dayOf(params)?.hourly ?? []).flatMap((entry) =>
      byModel(entry.byModel, chosen).map((item) => ({ hour: entry.hour, ...item })),
    );
    return { rows, maxAge: MAX_AGE };
  },
});

const usageSessions = defineDataSource({
  name: "usage/sessions",
  description: "One day's sessions, costliest first.",
  params: obj({ day, model, workspace, tz, top }),
  columns: {
    time: "When it started, local time",
    name: "Its name",
    model: "Model, as the app names it",
    cost: "USD",
    tokens: "Tokens: 45.2M",
    workspace: "Its workspace",
  },
  async read(params) {
    // `dayOf` refuses a `tz` that is not a time zone, in words, before the clock reads it.
    const sessions = dayOf(params)?.sessions ?? [];
    const time = new Intl.DateTimeFormat("en-US", {
      timeZone: params.tz ?? "UTC",
      hour: "numeric",
      minute: "2-digit",
    });
    const rows = sessions
      .slice()
      .sort(costliestFirst)
      .slice(0, params.top ?? 10)
      .map((session) => ({
        time: time.format(session.createdAt),
        name: sessionName(session),
        model: modelName(session.model),
        cost: session.cost,
        tokens: tokens(session.tokens),
        workspace: session.workspaceName ?? "",
      }));
    return { rows, maxAge: MAX_AGE };
  },
});

const usageCostliest = defineDataSource({
  name: "usage/costliest",
  description: "The range's costliest sessions, costliest first.",
  params: obj({ range, model, workspace, tz, top }),
  columns: {
    name: "Its name",
    cost: "USD",
    model: "Model, as the app names it",
    workspace: "Its workspace",
    tokens: "Tokens: 45.2M",
    day: "The local day it started, YYYY-MM-DD",
  },
  async read(params) {
    const { keep, tzOffsetMin } = scope(params);
    const rows = usage()
      .sessions({ keep, rangeDays: rangeDays(params.range ?? "7d") })
      .sort(costliestFirst)
      .slice(0, params.top ?? 10)
      .map((session) => ({
        name: sessionName(session),
        cost: session.cost,
        model: modelName(session.model),
        workspace: session.workspaceName ?? "",
        tokens: tokens(session.tokens),
        // The day the stats count it on: its start at the zone's offset now.
        day: new Date(session.createdAt + tzOffsetMin * 60_000).toISOString().slice(0, 10),
      }));
    return { rows, maxAge: MAX_AGE };
  },
});

/** Every Usage source, as the plugin contributes them. */
export const USAGE_SOURCES = [
  usageTotals,
  usageHeadlines,
  usageDaily,
  usageModels,
  usageWorkspaces,
  usageDays,
  usageHours,
  usageSessions,
  usageCostliest,
];
