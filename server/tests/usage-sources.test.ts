import { execFileSync } from "node:child_process";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { beforeEach, describe, expect, it, vi } from "vitest";

import { bindOppiHost, type OppiDurableHost } from "../src/durable-extension-api.js";
import { serveUsageToPlugins, usageForPlugins } from "../src/server-stats.js";
import { SourceReader, type SourceReply } from "../src/source-reads.js";
import type { HostedSource } from "../src/sources.js";
import type { Session, Workspace } from "../src/types.js";
import { USAGE_DOCUMENT } from "../plugins/usage-screen/document.js";
import { modelColor } from "../plugins/usage-screen/model-colors.js";
import { USAGE_SOURCES } from "../plugins/usage-screen/sources.js";
import { makeTempDir } from "./harness/temp-dir.js";

/** Each model's colour, as `usage-model-colors.test.ts` holds the app to it. */
const OPUS = modelColor("anthropic/claude-opus-4-6");
const GPT = modelColor("openai-codex/gpt-5.5");
const QWEN = modelColor("omlx/qwen-3");

const HOUR = 3_600_000;
const DAY = 24 * HOUR;
/** Sunday, Nov 29 2026, 20:00 UTC: noon in Los Angeles (UTC-8). */
const NOW = Date.UTC(2026, 10, 29, 20);

/** The store the stats routes read, as the server serves it to plugins. */
const store = { sessions: [] as Session[], workspaces: [] as Workspace[] };
serveUsageToPlugins({
  listSessions: () => store.sessions,
  listWorkspaces: () => store.workspaces,
});
bindOppiHost({
  files: { internalUrls: {} },
  usage: usageForPlugins,
} as unknown as OppiDurableHost);

const SOURCES: HostedSource[] = USAGE_SOURCES.map((definition) => ({
  definition: definition as HostedSource["definition"],
  extension: "server-usage",
}));

function session(
  id: string,
  fields: Pick<Session, "model" | "cost" | "createdAt"> &
    Partial<Session> & { tokens: Session["tokens"] },
): Session {
  return {
    id,
    status: "stopped",
    lastActivity: fields.createdAt,
    messageCount: 4,
    ...fields,
  } as Session;
}

const workspace = (id: string, name: string): Workspace =>
  ({ id, name, systemPromptMode: "append", createdAt: 0, updatedAt: 0 }) as Workspace;

function read(path: string): Promise<SourceReply> {
  const url = new URL(`http://localhost${path}`);
  const [, , source = "", file = ""] = url.pathname.split("/");
  return new SourceReader().read(SOURCES, {
    source,
    file,
    query: url.searchParams,
    pathBytes: Buffer.byteLength(path),
  });
}

/** The answer's CSV, header first: RFC 4180, as the server writes it. */
async function table(path: string): Promise<string[][]> {
  const reply = await read(path);
  expect(reply.status, reply.body).toBe(200);
  const rows: string[][] = [];
  let row: string[] = [];
  let cell = "";
  let quoted = false;
  const text = reply.body ?? "";
  for (let i = 0; i < text.length; i += 1) {
    const char = text[i];
    if (quoted) {
      if (char !== '"') cell += char;
      else if (text[i + 1] === '"') cell += text[++i];
      else quoted = false;
    } else if (char === '"') quoted = true;
    else if (char === ",") {
      row.push(cell);
      cell = "";
    } else if (char === "\n") {
      rows.push([...row, cell]);
      row = [];
      cell = "";
    } else if (char !== "\r") cell += char;
  }
  if (cell || row.length > 0) rows.push([...row, cell]);
  return rows;
}

beforeEach(() => {
  vi.useFakeTimers({ toFake: ["Date"], now: NOW });
  store.workspaces = [workspace("w1", "oppi"), workspace("w2", "kypu")];
  store.sessions = [
    // Opus, from two providers, one with a date stamp: one model.
    session("a1111111aaaa", {
      name: "Fix the chart",
      model: "anthropic/claude-opus-4-6-20260101",
      cost: 3,
      createdAt: NOW - HOUR,
      tokens: { input: 100, output: 400, cacheRead: 9000, cacheWrite: 500 },
      workspaceId: "w1",
      workspaceName: "oppi",
    }),
    // 06:00 UTC on the 29th is 22:00 on the 28th in Los Angeles.
    session("b2222222bbbb", {
      model: "openrouter/anthropic/claude-opus-4-6",
      cost: 1,
      createdAt: Date.UTC(2026, 10, 29, 6),
      tokens: { input: 1000, output: 0, cacheRead: 0, cacheWrite: 0 },
      workspaceId: "w1",
      workspaceName: "oppi",
    }),
    session("c3333333cccc", {
      name: "Sync runs",
      model: "openai-codex/gpt-5.5",
      cost: 2,
      createdAt: NOW - 3 * DAY,
      tokens: { input: 300, output: 200, cacheRead: 0, cacheWrite: 0 },
      workspaceId: "w2",
      workspaceName: "kypu",
    }),
    // A local model: tokens, no cost.
    session("d4444444dddd", {
      name: "Local draft",
      model: "omlx/qwen-3",
      cost: 0,
      createdAt: NOW - 2 * HOUR,
      tokens: { input: 150, output: 50, cacheRead: 0, cacheWrite: 0 },
      workspaceId: "w2",
      workspaceName: "kypu",
    }),
    // Before every range but all.
    session("e5555555eeee", {
      model: "anthropic/claude-opus-4-6",
      cost: 10,
      createdAt: NOW - 40 * DAY,
      tokens: { input: 10, output: 10, cacheRead: 0, cacheWrite: 0 },
      workspaceId: "w1",
      workspaceName: "oppi",
    }),
  ];
  return () => vi.useRealTimers();
});

describe("usage sources", () => {
  it("counts a session once, on its local day in the reader's zone, one model across providers", async () => {
    expect(OPUS).not.toBe(GPT);
    expect(await table("/data-sources/usage/daily.csv?tz=America/Los_Angeles")).toEqual([
      ["day", "model", "value", "label", "color"],
      ["2026-11-26", "gpt-5.5", "2", "$2.00", GPT],
      ["2026-11-28", "opus-4-6", "1", "$1.00", OPUS],
      ["2026-11-29", "opus-4-6", "3", "$3.00", OPUS],
    ]);
    // In UTC both Opus sessions fall on the 29th, as one bar of one colour; the free model has
    // no cost.
    expect(await table("/data-sources/usage/daily.csv?tz=UTC")).toEqual([
      ["day", "model", "value", "label", "color"],
      ["2026-11-26", "gpt-5.5", "2", "$2.00", GPT],
      ["2026-11-29", "opus-4-6", "4", "$4.00", OPUS],
    ]);
    // All of time, by sessions: the free model counts, and so does the month-old session.
    expect(await table("/data-sources/usage/daily.csv?range=all&metric=sessions&tz=UTC")).toEqual([
      ["day", "model", "value", "label", "color"],
      ["2026-10-20", "opus-4-6", "1", "1", OPUS],
      ["2026-11-26", "gpt-5.5", "1", "1", GPT],
      ["2026-11-29", "opus-4-6", "2", "2", OPUS],
      ["2026-11-29", "qwen-3", "1", "1", QWEN],
    ]);
    const byTokens = await table("/data-sources/usage/daily.csv?metric=tokens&tz=UTC");
    expect(byTokens.at(-1)).toEqual(["2026-11-29", "qwen-3", "200", "200", QWEN]);
    expect(byTokens.at(-2)).toEqual(["2026-11-29", "opus-4-6", "11000", "11K", OPUS]);
  });

  it("totals the range with the trend of its later days against its earlier ones", async () => {
    // A rising cost is a warning, as the app tints it orange; the other trends stay neutral.
    expect(await table("/data-sources/usage/totals.csv")).toEqual([
      ["key", "value", "detail", "tone"],
      ["Sessions", "4", "↗ 200% vs. first half", "neutral"],
      ["Cost", "$6.00", "↗ 100% vs. first half", "warning"],
      ["Tokens", "12K", "↗ 2140% vs. first half", "neutral"],
    ]);
    // A falling one is a success, as the app tints it green.
    expect((await table("/data-sources/usage/totals.csv?range=all&tz=UTC"))[2]).toEqual([
      "Cost",
      "$16.00",
      "↘ 40% vs. first half",
      "success",
    ]);
    // Every source narrows by model and workspace name alike.
    expect(await table("/data-sources/usage/totals.csv?model=opus-4-6&workspace=oppi")).toEqual([
      ["key", "value", "detail", "tone"],
      ["Sessions", "2", "", "neutral"],
      ["Cost", "$4.00", "", "neutral"],
      ["Tokens", "11K", "", "neutral"],
    ]);
    expect(await table("/data-sources/usage/workspaces.csv?model=gpt-5.5")).toEqual([
      ["workspace", "sessions", "cost", "cost_share"],
      ["kypu", "1", "2", "100"],
    ]);
  });

  it("shares the cost among workspaces, the free ones listed with none of it", async () => {
    expect(await table("/data-sources/usage/workspaces.csv?range=all")).toEqual([
      ["workspace", "sessions", "cost", "cost_share"],
      ["oppi", "3", "14", "87.5"],
      ["kypu", "2", "2", "12.5"],
    ]);
    expect(await table("/data-sources/usage/workspaces.csv?model=qwen-3")).toEqual([
      ["workspace", "sessions", "cost", "cost_share"],
      ["kypu", "1", "0", "0"],
    ]);
  });

  it("lists the range's costliest sessions, the earlier of two alike first, on their local day", async () => {
    // Ten more half-dollar sessions on the 27th, an hour apart: they tie, so the earliest lead.
    for (let index = 0; index < 10; index += 1)
      store.sessions.push(
        session(`f${index}`.padEnd(12, "f"), {
          name: `Half ${index}`,
          model: "openai-codex/gpt-5.5",
          cost: 0.5,
          createdAt: Date.UTC(2026, 10, 27, 20 - index),
          tokens: { input: 1, output: 1, cacheRead: 0, cacheWrite: 0 },
          workspaceId: "w2",
          workspaceName: "kypu",
        }),
      );
    const costliest = await table("/data-sources/usage/costliest.csv?tz=America/Los_Angeles");
    expect(costliest.slice(0, 5)).toEqual([
      ["name", "cost", "model", "workspace", "tokens", "day"],
      ["Fix the chart", "3", "opus-4-6", "oppi", "10K", "2026-11-29"],
      ["Sync runs", "2", "gpt-5.5", "kypu", "500", "2026-11-26"],
      // 06:00 UTC on the 29th, the 28th in Los Angeles.
      ["Session b2222222", "1", "opus-4-6", "oppi", "1K", "2026-11-28"],
      ["Half 9", "0.5", "gpt-5.5", "kypu", "2", "2026-11-27"],
    ]);
    // Ten unless asked: the three latest halves and the free session are left out.
    expect(costliest.slice(1).map((row) => row[0])).toEqual([
      "Fix the chart",
      "Sync runs",
      "Session b2222222",
      ...[9, 8, 7, 6, 5, 4, 3].map((index) => `Half ${index}`),
    ]);
    // A month back, and only the range, model and workspace asked.
    expect(await table("/data-sources/usage/costliest.csv?range=all&top=2&tz=UTC")).toEqual([
      ["name", "cost", "model", "workspace", "tokens", "day"],
      ["Session e5555555", "10", "opus-4-6", "oppi", "20", "2026-10-20"],
      ["Fix the chart", "3", "opus-4-6", "oppi", "10K", "2026-11-29"],
    ]);
    expect(
      (await table("/data-sources/usage/costliest.csv?model=qwen-3&workspace=kypu")).slice(1),
    ).toEqual([["Local draft", "0", "qwen-3", "kypu", "200", "2026-11-29"]]);
    expect(await table("/data-sources/usage/costliest.csv?workspace=none")).toEqual([
      ["name", "cost", "model", "workspace", "tokens", "day"],
    ]);
  });

  it("lists models by their share of the chosen metric, leaving out those with none of it", async () => {
    const byTokens = await table("/data-sources/usage/models.csv?metric=tokens");
    expect(byTokens.map((row) => row.slice(0, 3))).toEqual([
      ["model", "provider", "share"],
      ["opus-4-6", "anthropic, openrouter", "94"],
      ["gpt-5.5", "openai-codex", "4.3"],
      ["qwen-3", "omlx", "1.7"],
    ]);
    expect(byTokens[1]?.slice(3, 7)).toEqual(["4", "66.7", "11K", "2"]);
    expect(byTokens[1]?.[7]).toMatch(/^\d+% · R 9K · W /);
    // The cost's share whatever the metric: a free model is listed by tokens with none of it.
    expect(byTokens.map((row) => row[4])).toEqual(["cost_share", "66.7", "33.3", "0"]);
    const byCost = await table("/data-sources/usage/models.csv");
    expect(byCost.map((row) => row[0])).toEqual(["model", "opus-4-6", "gpt-5.5"]);
    expect(byCost[2]).toEqual([
      "gpt-5.5",
      "openai-codex",
      "33.3",
      "2",
      "33.3",
      "500",
      "1",
      "",
      GPT,
    ]);
    expect(byCost[1]?.at(-1)).toBe(OPUS);
  });

  it("offers the range's days newest first, and draws the chosen day or else the newest", async () => {
    // Each day's average is its cost over every session it had, the free one too: $4 over 3.
    expect(await table("/data-sources/usage/days.csv?tz=UTC")).toEqual([
      ["day", "title", "average", "label"],
      ["2026-11-29", "Sun, Nov 29 · $4.00", "1.33", "$1.33"],
      ["2026-11-26", "Thu, Nov 26 · $2.00", "2", "$2.00"],
    ]);
    // By sessions the title counts them; the average stays a cost, here of Opus alone.
    expect(
      await table("/data-sources/usage/days.csv?metric=sessions&model=opus-4-6&tz=UTC"),
    ).toEqual([
      ["day", "title", "average", "label"],
      ["2026-11-29", "Sun, Nov 29 · 2", "2", "$2.00"],
    ]);
    expect(await table("/data-sources/usage/headlines.csv?metric=tokens&tz=UTC")).toEqual([
      ["key", "value", "detail"],
      ["range", "12K", "Tokens · last 7 days"],
      ["day", "11K", "Sunday, Nov 29 · 3 sessions · $4.00"],
    ]);
    expect(await table("/data-sources/usage/hours.csv?tz=UTC")).toEqual([
      ["hour", "model", "value", "label", "color"],
      ["6", "opus-4-6", "1", "$1.00", OPUS],
      ["19", "opus-4-6", "3", "$3.00", OPUS],
    ]);
    expect(await table("/data-sources/usage/sessions.csv?tz=UTC&top=2")).toEqual([
      ["time", "name", "model", "cost", "tokens", "workspace"],
      ["7:00 PM", "Fix the chart", "opus-4-6", "3", "10K", "oppi"],
      ["6:00 AM", "Session b2222222", "opus-4-6", "1", "1K", "oppi"],
    ]);
    expect(await table("/data-sources/usage/sessions.csv?day=2026-11-26&tz=UTC")).toEqual([
      ["time", "name", "model", "cost", "tokens", "workspace"],
      ["8:00 PM", "Sync runs", "gpt-5.5", "2", "500", "kypu"],
    ]);
  });

  it("refuses in words: a range in hours, a zone or a day that is not one", async () => {
    const error = async (path: string) =>
      (JSON.parse((await read(path)).body ?? "{}") as { error: { code: string; message: string } })
        .error;
    expect(await error("/data-sources/usage/totals.csv?range=24h")).toEqual({
      code: "refused",
      message: "range 24h: write days, weeks, months or years (7d, 30d, 90d, 1y) or all",
    });
    expect(await error("/data-sources/usage/sessions.csv?tz=Mars/Base")).toEqual({
      code: "refused",
      message: "tz Mars/Base is not a time zone: write one like America/Los_Angeles",
    });
    expect(await error("/data-sources/usage/hours.csv?day=2026-13-45")).toEqual({
      code: "refused",
      message: "day 2026-13-45 is not a date: write one like 2026-11-29",
    });
  });
});

describe("Usage as a document", () => {
  /** The `datasource:` paths a text names, by dataset, without their own parameters. */
  const sourceOf = (url: string): (typeof USAGE_SOURCES)[number] => {
    const name = /^datasource:([a-z/]+)\.csv/.exec(url)?.[1];
    const source = USAGE_SOURCES.find((candidate) => candidate.name === name);
    expect(source, url).toBeDefined();
    return source!;
  };

  it("passes check-view: every chart is native, and every field is a column of its source", () => {
    const folder = makeTempDir("oppi-usage-document-");
    const file = join(folder, "usage.view.md");
    writeFileSync(file, USAGE_DOCUMENT);
    const script = fileURLToPath(new URL("../../scripts/vega-lite/check-view.ts", import.meta.url));
    // No server answers here: the checker leaves the source paths unchecked, with a warning.
    const output = execFileSync("bun", [script, file, "--json"], {
      encoding: "utf8",
      env: { ...process.env, OPPI_DATA_DIR: join(folder, "no-server") },
    });
    const report = JSON.parse(output) as { blocks: { verdict?: string }[] };
    // Six charts, the stats table, and four embedded tables, all drawn natively.
    expect(report.blocks.map((block) => block.verdict)).toEqual(Array(11).fill("ok"));
    // Fields against the sources' own declarations (or a transform's), which the checker needs a
    // server for.
    for (const [, spec] of USAGE_DOCUMENT.matchAll(/```vega-lite\n(.+)\n```/g)) {
      const chart = JSON.parse(spec!) as {
        data: { url: string };
        transform?: { as?: string }[];
        encoding: Record<string, { field?: string } | { field?: string }[]>;
      };
      const columns = [
        ...Object.keys(sourceOf(chart.data.url).columns),
        ...(chart.transform ?? []).flatMap((step) => (step.as ? [step.as] : [])),
      ];
      for (const channel of Object.values(chart.encoding).flat())
        if (channel.field)
          expect(columns, `${chart.data.url} ${channel.field}`).toContain(channel.field);
    }
  });

  it("feeds each control to a source that takes it, and reads each picker's columns", () => {
    const params = (source: (typeof USAGE_SOURCES)[number]): string[] =>
      Object.keys((source.params as unknown as { properties: object }).properties);
    const controls = [...USAGE_DOCUMENT.matchAll(/^ {2}([a-z]+): +\{(.+)\}$/gm)];
    expect(controls.map(([, name]) => name)).toEqual([
      "range",
      "metric",
      "model",
      "workspace",
      "day",
    ]);
    for (const [, name, body] of controls) {
      expect(
        USAGE_SOURCES.some((source) => params(source).includes(name!)),
        name,
      ).toBe(true);
      const from = /from: "([^"]+)"/.exec(body!)?.[1];
      if (!from) continue;
      const columns = Object.keys(sourceOf(from).columns);
      for (const [, column] of body!.matchAll(/(?:value|title): ([a-z_]+)/g))
        expect(columns, `${name}: ${column}`).toContain(column);
    }
  });

  it("titles the day and hour charts with rows the headlines source answers", async () => {
    const keys = [...USAGE_DOCUMENT.matchAll(/"headline":\{"url":"([^"]+)","key":"([^"]+)"\}/g)];
    expect(keys.map((match) => match[2])).toEqual(["range", "day"]);
    const answered = (await table("/data-sources/usage/headlines.csv")).map((row) => row[0]);
    for (const [, url, key] of keys) {
      expect(url).toBe("datasource:usage/headlines.csv");
      expect(answered).toContain(key);
    }
  });
});
